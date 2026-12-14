#import "SGMethodArguments.h"
#if defined(__arm64__)
#import "SGSystemImagePath.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <string.h>

BOOL SGMethodSectionContains(const struct mach_header_64 *image, const char *segment, const char *section,
                             uintptr_t address, size_t length) {
    unsigned long size = 0;
    const uint8_t *base = getsectiondata(image, segment, section, &size);
    return base && length <= size && address - (uintptr_t)base <= size - length;
}

// ADR, ADRP and immediate arithmetic compute literal addresses and stub targets.
static BOOL SGMethodAddress(SGMethodValue *x, uintptr_t pc, uint32_t op) {
    unsigned dest = op & 31;
    if (dest == 31) return NO;
    if ((op & 0x1f000000) == 0x10000000) {
        uint32_t imm = ((op >> 5) & 0x7ffff) << 2 | ((op >> 29) & 3);
        intptr_t offset = (int32_t)(imm << 11) >> 11;
        uintptr_t address = (op >> 31) ? (pc & ~(uintptr_t)4095) + offset * 4096 : pc + offset;
        x[dest] = (SGMethodValue){SGValueNumber, address};
    } else if ((op & 0xbf800000) == 0x91000000) { // ADD / SUB
        SGMethodValue base = x[(op >> 5) & 31];
        if (base.kind != SGValueNumber && base.kind != SGValueFrame) return NO;
        uintptr_t delta = ((op >> 10) & 4095) << ((op & (1u << 22)) ? 12 : 0);
        base.value = (op & (1u << 30)) ? base.value - delta : base.value + delta;
        x[dest] = base;
    } else return NO;
    return YES;
}

// The cache can share stubs and reference slots between images. Qualify
// the leaf mapping in this task, since the containing submap can report
// read-only protection even for a code page.
static BOOL SGMethodReadMapping(uintptr_t address, void *bytes, size_t length, vm_prot_t protection) {
    vm_address_t start = address;
    vm_size_t size = 0;
    vm_region_submap_info_data_64_t region = {0};
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    natural_t depth = 8;
    kern_return_t result = vm_region_recurse_64(mach_task_self(), &start, &size, &depth,
        (vm_region_recurse_info_t)&region, &count);
    if (result != KERN_SUCCESS || region.is_submap || region.protection != protection ||
        size < length || address - start > size - length) return NO;
    vm_size_t read = 0;
    return vm_read_overwrite(mach_task_self(), address, length, (vm_address_t)bytes, &read) == KERN_SUCCESS && read == length;
}

static BOOL SGMethodStubCode(uintptr_t address, uint32_t *words, size_t length) {
    return SGMethodReadMapping(address, words, length, VM_PROT_READ | VM_PROT_EXECUTE);
}

static const char *SGMethodBoundSymbol(Dl_info info, uintptr_t address, const char *path) {
    if ((uintptr_t)info.dli_saddr != address || !info.dli_fname ||
        !SGSystemImagePathMatches(info.dli_fname, path)) return NULL;
    return info.dli_sname;
}

// Plain import stubs have a per-image stride. Never follow a call into the
// middle of an entry or continue interpreting the next import.
static size_t SGMethodPlainStubSize(const struct mach_header_64 *image, uintptr_t address) {
    unsigned long size = 0;
    const uint8_t *base = getsectiondata(image, "__TEXT", "__stubs", &size);
    if (!base || address - (uintptr_t)base >= size) return 0;
    const struct section_64 *stubs = getsectbynamefromheader_64(image, "__TEXT", "__stubs");
    if (!stubs || (stubs->flags & SECTION_TYPE) != S_SYMBOL_STUBS) return 0;
    size_t stride = stubs->reserved2;
    if (!stride || stride % sizeof(uint32_t) || size % stride || (address - (uintptr_t)base) % stride) return 0;
    return stride;
}

const char *SGMethodRuntimeCall(uintptr_t pc, uint32_t op) {
    return SGMethodCallInImage(pc, op, "/usr/lib/libobjc.A.dylib");
}

const char *SGMethodCallInImage(uintptr_t pc, uint32_t op, const char *path) {
    if ((op & 0xfc000000) != 0x94000000) return NULL; // BL
    uintptr_t address = pc + ((int32_t)(op << 6) >> 4);
    Dl_info info = {0};
    uint32_t words[8];
    size_t count = sizeof(words) / sizeof(*words);
    BOOL plain = NO;
    BOOL mapped = dladdr((const void *)address, &info) != 0;
    if (mapped) {
        const char *direct = SGMethodBoundSymbol(info, address, path);
        if (direct) return direct;
        if (!SGMethodSectionContains(info.dli_fbase, "__TEXT", "__auth_stubs", address, sizeof(*words))) {
            size_t size = SGMethodPlainStubSize(info.dli_fbase, address);
            if (!size) return NULL;
            count = MIN(count, size / sizeof(*words));
            plain = YES;
        }
    } else if (!SGMethodStubCode(address, words, sizeof(words))) return NULL;

    SGMethodValue registers[32] = {{0}};
    for (size_t i = 0; i < count; i++, address += sizeof(*words)) {
        if (mapped && !plain && i && !SGMethodSectionContains(info.dli_fbase, "__TEXT", "__auth_stubs",
                                                             address, sizeof(*words))) return NULL;
        uint32_t instruction = mapped ? *(const uint32_t *)address : words[i];
        unsigned dst = instruction & 31, base = (instruction >> 5) & 31;
        SGMethodValue input = registers[base];
        if ((instruction & 0xfffffc1f) == 0xd61f0000) { // BR
            if (input.kind != (plain ? SGValueLazySlot : SGValueNumber)) return NULL;
            // Read only the current binding. An unresolved slot points at
            // a helper and cannot prove a call to the requested export.
            uintptr_t target = plain ? *(const uintptr_t *)input.value : input.value;
            if (!dladdr((const void *)target, &info)) return NULL;
            return SGMethodBoundSymbol(info, target, path);
        }
        if ((instruction & 0xfffffc00) == 0xd71f0800) { // BRAA
            // The modifier must identify the same import slot that supplied
            // the target. Read its current binding without invoking it.
            if (input.kind != SGValueSignedPointer || registers[dst].kind != SGValueNumber ||
                registers[dst].value != input.value) return NULL;
            const void *target = *(const void *const *)input.value;
#if __has_feature(ptrauth_calls)
            target = ptrauth_strip(target, ptrauth_key_function_pointer);
#endif
            if (!dladdr(target, &info)) return NULL;
            return SGMethodBoundSymbol(info, (uintptr_t)target, path);
        }
        // A stub may use IP0/IP1, but must preserve the caller's arguments.
        if (dst != 16 && dst != 17) return NULL;
        if ((instruction & 0xffc00000) == 0xf9400000) { // LDR Xt, [Xn, #offset]
            if (!mapped || input.kind != SGValueNumber) return NULL;
            uintptr_t slot = input.value + ((instruction >> 10) & 4095) * 8;
            if (slot % 8) return NULL;
            if (plain) {
                const struct section_64 *lazy = getsectbynamefromheader_64(info.dli_fbase, "__DATA_CONST", "__la_symbol_ptr");
                if (!lazy || (lazy->flags & SECTION_TYPE) != S_LAZY_SYMBOL_POINTERS ||
                    !SGMethodSectionContains(info.dli_fbase, "__DATA_CONST", "__la_symbol_ptr", slot, 8)) return NULL;
                registers[dst] = (SGMethodValue){SGValueLazySlot, slot};
            } else {
                if (!SGMethodSectionContains(info.dli_fbase, "__AUTH_CONST", "__auth_got", slot, 8) &&
                    !SGMethodSectionContains(info.dli_fbase, "__DATA_CONST", "__auth_got", slot, 8)) return NULL;
                registers[dst] = (SGMethodValue){SGValueSignedPointer, slot};
            }
        } else if (!SGMethodAddress(registers, address, instruction)) return NULL;
    }
    return NULL;
}

static BOOL SGMethodInSharedCache(uintptr_t address, size_t length) {
    static uintptr_t base;
    static size_t size;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const void *(*cacheRange)(size_t *) = dlsym(RTLD_DEFAULT, "_dyld_get_shared_cache_range");
        if (cacheRange) base = (uintptr_t)cacheRange(&size);
    });
    return base && length <= size && address - base <= size - length;
}

// Resolve the runtime's own export without loading a second provider.
static const void *SGMethodDispatchEntry(void) {
    static const void *entry;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *runtime = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOLOAD | RTLD_FIRST | RTLD_LAZY | RTLD_LOCAL);
        if (!runtime) return;
        entry = dlsym(runtime, "objc_msgSend");
#if __has_feature(ptrauth_calls)
        if (entry) entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
        dlclose(runtime);
    });
    return entry;
}

static BOOL SGMethodDispatchesMessage(const void *target) {
    const void *entry = SGMethodDispatchEntry();
    if (!entry) return NO;
    if (target == entry) return YES;

    // The shared cache places copies of the dispatch library within branch
    // range of different callers. Require a numbered sibling of the actual
    // runtime provider, with the exact symbol at the destination in both.
    Dl_info source = {0}, local = {0};
    if (!SGMethodInSharedCache((uintptr_t)entry, 4) || !SGMethodInSharedCache((uintptr_t)target, 4) ||
        !dladdr(entry, &source) || !source.dli_fname || source.dli_saddr != entry || !source.dli_sname ||
        strcmp(source.dli_sname, "objc_msgSend") || !dladdr(target, &local) || !local.dli_fname ||
        local.dli_saddr != target || !local.dli_sname || strcmp(local.dli_sname, source.dli_sname)) return NO;
    const char *suffix = strrchr(source.dli_fname, '.');
    if (!suffix || strcmp(suffix, ".dylib")) return NO;
    size_t prefix = suffix - source.dli_fname;
    if (strncmp(source.dli_fname, local.dli_fname, prefix)) return NO;
    const char *number = local.dli_fname + prefix;
    size_t digits = strspn(number, "0123456789");
    return digits && !strcmp(number + digits, suffix);
}

SEL SGMethodMessageSelector(uintptr_t pc, uint32_t op, SGMethodValue supplied) {
    if ((op & 0xfc000000) != 0x94000000) return NULL;
    const char *name = SGMethodRuntimeCall(pc, op);
    if (name) return !strcmp(name, "objc_msgSend") && supplied.kind == SGValueNumber ? (SEL)supplied.value : NULL;

    // A selector-specific shared stub computes x1, then tail-calls the
    // runtime. All other arguments and the original LR must survive.
    uintptr_t target = pc + ((int32_t)(op << 6) >> 4);
    Dl_info info = {0};
    uint32_t words[8];
    if (!SGMethodInSharedCache(target, sizeof(words)) || dladdr((const void *)target, &info) ||
        !SGMethodStubCode(target, words, sizeof(words))) return NULL;
    SGMethodValue x[32] = {{0}};
    for (size_t i = 0; i < sizeof(words) / sizeof(*words); i++, target += 4) {
        uint32_t instruction = words[i];
        if ((instruction & 0xfc000000) == 0x14000000) {
            const void *tail = (const void *)(target + ((int32_t)(instruction << 6) >> 4));
            return x[1].kind == SGValueNumber && SGMethodDispatchesMessage(tail) ? (SEL)x[1].value : NULL;
        }
        if ((instruction & 31) != 1 || !SGMethodAddress(x, target, instruction)) return NULL;
    }
    return NULL;
}

BOOL SGMethodReferencesClass(SGMethodValue value, Class cls) {
    uintptr_t expected = (uintptr_t)(__bridge void *)cls;
    // The local GOT and the image's classrefs both contain the class itself.
    if (value.kind == SGValueClassReference || value.kind == SGValueNumber) return value.value == expected;
    if (value.kind != SGValueReferenceSlot) return NO;
    // The cache can coalesce a class reference outside the referring image.
    // Restrict the single read to a read-only cache page. DATA_CONST may
    // have a writable maximum protection even when currently read-only.
    uintptr_t pointer = 0;
    return SGMethodInSharedCache(value.value, sizeof(pointer)) &&
        SGMethodReadMapping(value.value, &pointer, sizeof(pointer), VM_PROT_READ) && pointer == expected;
}

// The large descriptor's signature follows its optional copy/dispose pair.
// Validate only the modeled system literal and its immutable metadata. No
// live block or captured object is read.
BOOL SGMethodStackBlock(const struct mach_header_64 *image, const SGMethodValue *stack, size_t bytes,
                        const char *signature, size_t *blockSize, SGFunctionRange *function) {
    enum {
        Small = 1u << 22, Heap = 1u << 24, CopyDispose = 1u << 25,
        Global = 1u << 28, Stret = 1u << 29, HasSignature = 1u << 30
    };
    const void *isa = dlsym(RTLD_DEFAULT, "_NSConcreteStackBlock");
    Dl_info provider = {0};
    if (!isa || !dladdr(isa, &provider) || !provider.dli_fname ||
        strcmp(provider.dli_fname, "/usr/lib/system/libsystem_blocks.dylib")) return NO;
    if (bytes < 4 * sizeof(uintptr_t) ||
        (stack[0].kind != SGValueNumber && stack[0].kind != SGValueSignedPointer) ||
        stack[0].value != (uintptr_t)isa ||
        stack[1].kind != SGValueNumber ||
        (stack[2].kind != SGValueNumber && stack[2].kind != SGValueSignedPointer) ||
        stack[3].kind != SGValueNumber) return NO;
    uint32_t flags = (uint32_t)stack[1].value;
    if ((flags & (Small | Heap | Global | Stret | HasSignature)) != HasSignature) return NO;
    const uintptr_t *descriptor = (const void *)stack[3].value;
    size_t index = 2 + ((flags & CopyDispose) ? 2 : 0);
    size_t length = (index + 1) * sizeof(*descriptor);
    if ((uintptr_t)descriptor % sizeof(*descriptor) ||
        (!SGMethodSectionContains(image, "__AUTH_CONST", "__const", (uintptr_t)descriptor, length) &&
         !SGMethodSectionContains(image, "__DATA_CONST", "__const", (uintptr_t)descriptor, length))) return NO;
    size_t signatureLength = strlen(signature) + 1;
    if (descriptor[0] || descriptor[1] < 4 * sizeof(uintptr_t) || descriptor[1] > bytes ||
        !SGMethodSectionContains(image, "__TEXT", "__cstring", descriptor[index], signatureLength) ||
        memcmp((const void *)descriptor[index], signature, signatureLength)) return NO;
    const void *invoke = (const void *)stack[2].value;
    if (blockSize) *blockSize = descriptor[1];
    return SGResolveFunctionRanges(image, &invoke, function, 1);
}

// Only the caller-side window needs storage. Larger scratch areas can be
// reserved, but accesses outside the modeled window cannot be proved.
BOOL SGMethodMoveInFrame(SGMethodArguments *state, const struct mach_header_64 *image, uintptr_t pc, uint32_t op) {
    if (op == 0xd50323bf || op == 0xd50323ff) return SGMethodFrameRestored(state);
    if ((op & 0xff200000) == 0xca000000 && (op & 31) < 31) { // EOR, e.g. LR integrity check
        state->x[op & 31] = (SGMethodValue){0};
        return YES;
    }
    SGMethodValue *sp = &state->x[31];
    if ((op & 0xbfc003ff) == 0x910003ff) {
        intptr_t amount = (op >> 10) & 4095;
        sp->value += (op & (1u << 30)) ? -amount : amount;
    } else {
        // Paired pre-indexed spill or post-indexed restore at the frame edge.
        BOOL vector = (op & (1u << 26)) != 0;
        uint32_t pair = op & 0xffc003e0;
        BOOL spill = pair == 0x6d8003e0 || pair == 0xa98003e0;
        if (!spill && pair != 0x6cc003e0 && pair != 0xa8c003e0)
            return SGMethodMoveArgument(state, image, pc, op);
        intptr_t delta = ((int32_t)(op << 10) >> 25) * 8;
        if (spill) sp->value += delta;
        if (sp->value > state->frameSize - 16) return NO;
        SGMethodValue *saved = &state->stack[sp->value / 8];
        unsigned first = op & 31, second = (op >> 10) & 31;
        if (first == 31 || second == 31) return NO;
        SGMethodValue *regs = vector ? state->d : state->x;
        if (spill) {
            saved[0] = regs[first];
            saved[1] = regs[second];
        } else {
            regs[first] = saved[0];
            regs[second] = saved[1];
            sp->value += delta;
        }
    }
    return !(sp->value % 16) && (intptr_t)sp->value <= (intptr_t)state->frameSize;
}

BOOL SGMethodGuardFailure(uintptr_t target, SGFunctionRange range) {
    if (target < range.begin || target >= range.end) return NO;
    const char *name = SGMethodCallInImage(target, *(const uint32_t *)target, "/usr/lib/system/libsystem_c.dylib");
    return name && !strcmp(name, "__stack_chk_fail");
}

void SGMethodClearVolatileArguments(SGMethodArguments *args) {
    // Darwin reserves x18. The runtime calls consume only x0 through x17.
    memset(args->x, 0, 18 * sizeof(*args->x));
    args->x[30] = (SGMethodValue){0};
    memset(args->d, 0, sizeof(args->d));
}

BOOL SGMethodMoveArgument(SGMethodArguments *args, const struct mach_header_64 *image, uintptr_t pc, uint32_t op) {
    SGMethodValue *x = args->x, *d = args->d, *stack = args->stack;
    unsigned dest = op & 31, base = (op >> 5) & 31;
    if (op == 0xd503201f || op == 0xd503233f || op == 0xd503237f) return YES; // NOP, sign LR
    if (SGMethodAddress(x, pc, op)) return YES;
    if ((op & 0xffc003ff) == 0xd10003ff) { // Allocate the local frame.
        if (args->frameSize) return NO;
        args->frameSize = (op >> 10) & 4095;
        if (!args->frameSize || args->frameSize % 16 || args->frameSize > sizeof(args->stack) / sizeof(*stack) * 8) return NO;
        x[31] = (SGMethodValue){SGValueFrame, 0};
    } else if ((op & 0xffc003ff) == 0x910003ff) { // Restore the stack pointer.
        if (!args->frameSize || args->frameSize != ((op >> 10) & 4095)) return NO;
        memset(stack, 0, sizeof(args->stack));
        args->frameSize = 0;
        x[31] = (SGMethodValue){0};
    } else if ((op & 0xffe0ffe0) == 0xaa0003e0 && dest != 31) { // MOV Xd, Xm
        unsigned src = (op >> 16) & 31;
        x[dest] = src == 31 ? (SGMethodValue){SGValueNumber, 0} : x[src];
    } else if ((op & 0x7f800000) == 0x52800000 && dest != 31) { // MOVZ
        unsigned shift = ((op >> 21) & 3) * 16;
        if (!(op >> 31) && shift >= 32) return NO;
        x[dest] = (SGMethodValue){SGValueNumber, (uintptr_t)((op >> 5) & 65535) << shift};
    } else if ((op & 0xff800000) == 0xf2800000 && dest != 31) {
        // MOVK can form a signing discriminator. It is not a known address.
        x[dest] = (SGMethodValue){0};
    } else if (((op & 0xfffffc00) == 0xdac10000 || (op & 0xfffffc00) == 0xdac10800) &&
               x[dest].kind == SGValueNumber) {
        // PACIA / PACDA preserve the identity of the pointer being stored.
        x[dest].kind = SGValueSignedPointer;
    } else if ((op & 0xffc00000) == 0xf9400000 || (op & 0xffc00000) == 0xfd400000) {
        BOOL vector = (op & 0x04000000) != 0;
        if (!vector && dest == 31) return NO;
        uintptr_t address = x[base].value + ((op >> 10) & 4095) * 8;
        if (!vector && x[base].kind == SGValueFrame) {
            if (address % 8 || address >= args->frameSize) return NO;
            x[dest] = stack[address / 8];
            return YES;
        }
        if (x[base].kind != SGValueNumber) return NO;
        if (address % 8) return NO;
        SGMethodValueKind kind;
        if (SGMethodSectionContains(image, "__TEXT", "__const", address, 8) ||
            SGMethodSectionContains(image, "__DATA_CONST", "__got", address, 8) ||
            (!vector && SGMethodSectionContains(image, "__DATA", "__objc_selrefs", address, 8))) kind = SGValueNumber;
        else if (SGMethodSectionContains(image, "__DATA", "__objc_superrefs", address, 8)) kind = SGValueSuperClass;
        else if (SGMethodSectionContains(image, "__DATA", "__objc_classrefs", address, 8)) kind = SGValueClassReference;
        else return NO;
        (vector ? d : x)[dest] = (SGMethodValue){kind, *(const uintptr_t *)address};
    } else if ((op & 0xffa00c00) == 0xf8000000) { // STUR / LDUR of a local pointer
        if (x[base].kind != SGValueFrame) return NO;
        size_t offset = x[base].value + ((int32_t)(op << 11) >> 23);
        if (offset % 8 || offset >= args->frameSize) return NO;
        if (op & (1u << 22)) {
            if (dest == 31) return NO;
            x[dest] = stack[offset / 8];
        } else {
            stack[offset / 8] = dest == 31 ? (SGMethodValue){SGValueNumber, 0} : x[dest];
        }
    } else if ((op & 0xffc00000) == 0xf9000000 || (op & 0xffc00000) == 0xfd000000 ||
               (op & 0xff800000) == 0xa9000000) { // 64-bit STR, STP or LDP, no base writeback.
        BOOL pair = (op & 0xff800000) == 0xa9000000;
        BOOL vector = (op & 0x04000000) != 0;
        int units = pair ? (int32_t)(op << 10) >> 25 : (int)((op >> 10) & 4095);
        if (x[base].kind != SGValueFrame) return NO;
        size_t offset = x[base].value + units * 8;
        if (offset % 8 || offset > args->frameSize || args->frameSize - offset < (pair ? 16 : 8)) return NO;
        unsigned other = (op >> 10) & 31;
        if (pair && (op & (1u << 22))) {
            if (dest == 31 || other == 31) return NO;
            x[dest] = stack[offset / 8];
            x[other] = stack[offset / 8 + 1];
        } else {
            // In a general-purpose store, register 31 supplies zero, not SP.
            SGMethodValue zero = {SGValueNumber, 0};
            stack[offset / 8] = vector ? d[dest] : (dest == 31 ? zero : x[dest]);
            if (pair) stack[offset / 8 + 1] = other == 31 ? zero : x[other];
        }
    } else return NO;
    return YES;
}
#endif
