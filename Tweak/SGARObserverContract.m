#import "SGARObserverContract.h"
#import "../Shared/SGMethodArguments.h"
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const void *SGARObserverLinkedit(const struct segment_command_64 *linkedit, intptr_t slide,
                                      uint32_t offset, uint64_t size) {
    if (offset < linkedit->fileoff) return NULL;
    uint64_t relative = offset - linkedit->fileoff;
    if (relative > linkedit->filesize || size > linkedit->filesize - relative ||
        relative > linkedit->vmsize || size > linkedit->vmsize - relative) return NULL;
    return (const void *)(linkedit->vmaddr + slide + relative);
}

static uintptr_t SGARObserverCallSite(SGFunctionRange producer, const struct section_64 *stubs,
                                      intptr_t slide, const uint32_t *indices, uint32_t count, uint32_t symbol) {
    if (!stubs || (stubs->flags & SECTION_TYPE) != S_SYMBOL_STUBS || !stubs->reserved2 ||
        stubs->size % stubs->reserved2 || stubs->reserved1 > count ||
        stubs->size / stubs->reserved2 > count - stubs->reserved1) return 0;
    uintptr_t begin = stubs->addr + slide;
    uintptr_t found = 0;
    for (const uint32_t *call = (const void *)producer.begin; (uintptr_t)call < producer.end; call++) {
        uint32_t instruction = *call;
        if ((instruction & 0xfc000000) != 0x94000000) continue;
        // Resolve an arm64 BL destination, then use the stub's indirect symbol.
        int64_t displacement = instruction & 0x03ffffff;
        if (displacement & 0x02000000) displacement -= 0x04000000;
        uintptr_t destination = (uintptr_t)call + displacement * 4;
        if (destination < begin || destination - begin >= stubs->size) continue;
        uintptr_t offset = destination - begin;
        if (offset % stubs->reserved2 || indices[stubs->reserved1 + offset / stubs->reserved2] != symbol) continue;
        if (found) return 0;
        found = (uintptr_t)call;
    }
    return found;
}

// A stable import declaration identifies the producer's call even when
// the audio path has already installed its own binding. A caller that
// needs to change the binding must also verify the live slot separately.
SGARObserverImport SGARObserverDispatchImport(const struct mach_header_64 *image, intptr_t slide,
                                              SGFunctionRange producer) {
    SGARObserverImport result = {0};
    const struct symtab_command *symbols = NULL;
    const struct dysymtab_command *dynamic = NULL;
    const struct segment_command_64 *linkedit = NULL;
    const struct section_64 *got = NULL, *stubs = NULL;
    const uint8_t *cursor = (const uint8_t *)(image + 1), *end = cursor + image->sizeofcmds;
    for (uint32_t i = 0; i < image->ncmds; i++) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) return result;
        const struct load_command *command = (const void *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize % sizeof(uint64_t) ||
            command->cmdsize > (size_t)(end - cursor)) return result;
        cursor += command->cmdsize;
        if (command->cmd == LC_SYMTAB && command->cmdsize >= sizeof(*symbols)) symbols = (const void *)command;
        if (command->cmd == LC_DYSYMTAB && command->cmdsize >= sizeof(*dynamic)) dynamic = (const void *)command;
        if (command->cmd != LC_SEGMENT_64 || command->cmdsize < sizeof(struct segment_command_64)) continue;
        const struct segment_command_64 *segment = (const void *)command;
        if (!strncmp(segment->segname, "__LINKEDIT", sizeof(segment->segname))) linkedit = segment;
        BOOL authenticatedData = !strncmp(segment->segname, "__AUTH_CONST", sizeof(segment->segname));
        BOOL text = !strncmp(segment->segname, "__TEXT", sizeof(segment->segname));
        if (!authenticatedData && !text) continue;
        if (segment->nsects > (command->cmdsize - sizeof(*segment)) / sizeof(struct section_64)) return result;
        const struct section_64 *sections = (const void *)(segment + 1);
        for (uint32_t j = 0; j < segment->nsects; j++) {
            const struct section_64 *section = &sections[j];
            BOOL readable = (segment->initprot & VM_PROT_READ) && section->addr >= segment->vmaddr &&
                section->addr - segment->vmaddr <= segment->vmsize &&
                section->size <= segment->vmsize - (section->addr - segment->vmaddr);
            if (authenticatedData && !strncmp(section->sectname, "__auth_got", sizeof(section->sectname))) {
                if (got || !readable || (segment->initprot & VM_PROT_EXECUTE)) return result;
                got = section;
            }
            if (text && readable && (segment->initprot & VM_PROT_EXECUTE) &&
                !strncmp(section->sectname, "__auth_stubs", sizeof(section->sectname))) stubs = section;
        }
    }
    if (cursor != end || !got || !linkedit || !symbols || !dynamic ||
        (got->flags & SECTION_TYPE) != S_NON_LAZY_SYMBOL_POINTERS ||
        (got->addr + slide) % sizeof(uintptr_t) || got->size % sizeof(uintptr_t) ||
        got->reserved1 > dynamic->nindirectsyms ||
        got->size / sizeof(uintptr_t) > dynamic->nindirectsyms - got->reserved1) return result;
    const uint32_t *indices = SGARObserverLinkedit(linkedit, slide, dynamic->indirectsymoff,
                                                    (uint64_t)dynamic->nindirectsyms * sizeof(*indices));
    const struct nlist_64 *entries = SGARObserverLinkedit(linkedit, slide, symbols->symoff,
                                                          (uint64_t)symbols->nsyms * sizeof(*entries));
    const char *names = SGARObserverLinkedit(linkedit, slide, symbols->stroff, symbols->strsize);
    if (!indices || !entries || !names) return result;
    uintptr_t *slots = (void *)(got->addr + slide), *matched = NULL;
    uint32_t matchedSymbol = 0;
    const char name[] = "_dispatch_async";
    for (size_t i = 0; i < got->size / sizeof(*slots); i++) {
        uint32_t index = indices[got->reserved1 + i];
        if (index & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) || index >= symbols->nsyms ||
            (entries[index].n_type & (N_STAB | N_TYPE | N_EXT)) != (N_UNDF | N_EXT)) continue;
        uint32_t offset = entries[index].n_un.n_strx;
        if (offset > symbols->strsize || sizeof(name) > symbols->strsize - offset ||
            memcmp(name, names + offset, sizeof(name))) continue;
        if (matched) return result;
        matched = &slots[i];
        matchedSymbol = index;
    }
    if (matched) {
        result.slot = matched;
        result.call = SGARObserverCallSite(producer, stubs, slide, indices, dynamic->nindirectsyms, matchedSymbol);
    }
    return result;
}

#if defined(__arm64__)
// The producer notifies other observers and chooses a queue before making
// the delegate work item. Treat the whole branching region (including its
// enumeration loops) as a join. Only untouched inputs survive that region.
static BOOL SGARBranch(uintptr_t pc, uint32_t op, uintptr_t *target) {
    if ((op & 0x7e000000) == 0x34000000 || (op & 0xff000010) == 0x54000000 ||
        (op & 0x7e000000) == 0x36000000)
        *target = pc + SGMethodConditionalOffset(op);
    else if ((op & 0xfc000000) == 0x14000000)
        *target = pc + ((int32_t)(op << 6) >> 4);
    else return NO;
    return YES;
}

static BOOL SGARObserverSetup(SGMethodArguments *state, const struct mach_header_64 *image,
                              uintptr_t pc, uint32_t op, BOOL conditional) {
    SGMethodValue *x = state->x;
    unsigned dest = op & 31;
    if ((op & 0xfc000000) == 0x94000000) {
        const char *name = !conditional && x[0].kind == SGValueInput ? SGMethodRuntimeCall(pc, op) : NULL;
        BOOL retain = name && !strcmp(name, "objc_retain");
        SGMethodValue result = retain ? x[0] : (SGMethodValue){0};
        SGMethodClearVolatileArguments(state);
        if (!retain) memset(state->stack, 0, sizeof(state->stack));
        x[0] = result;
        return YES;
    }
    if (conditional) {
        // Within the join, never manufacture a known value from a single
        // alternative. An instruction may destroy a saved input on any arm.
        if ((op & 0x1f000000) == 0x10000000 || (op & 0xffe0ffe0) == 0xaa0003e0 ||
            (op & 0x7f800000) == 0x52800000 || (op & 0xbf800000) == 0x91000000 ||
            (op & 0xffc00000) == 0xf9400000 || (op & 0xffe00c00) == 0xf8600800 ||
            (op & 0x7fe00c00) == 0x1a800400) {
            if (dest == 31) return NO;
            x[dest] = (SGMethodValue){0};
            return YES;
        }
        // CMP register / immediate.
        return (op & 0xffe0fc1f) == 0xeb00001f || (op & 0xffc0001f) == 0xf100001f;
    }
    if (SGMethodMoveArgument(state, image, pc, op)) return YES;
    // Opaque loads, 32-bit arithmetic and floating point conversions do
    // not carry either of the two object identities.
    if (((op & 0xffc00000) == 0xf9400000 || (op & 0xff800000) == 0x72800000 ||
         (op & 0xbf800000) == 0x11000000 || (op & 0xfffffc00) == 0x9e660000) && dest != 31) {
        x[dest] = (SGMethodValue){0};
        return YES;
    }
    if ((op & 0xffc003e0) == 0xad0003e0 || (op & 0xff80fc00) == 0x6f00e400) {
        // SIMD stores to the enumeration buffer and MOVI.
        memset(state->stack, 0, sizeof(state->stack));
        memset(state->d, 0, sizeof(state->d));
        return YES;
    }
    return NO;
}

static BOOL SGARObserverArguments(const struct mach_header_64 *image, SGFunctionRange producer,
                                  uintptr_t call, unsigned payload, SGMethodArguments *args) {
    uintptr_t begin = call, end = producer.begin;
    for (uintptr_t pc = producer.begin; pc < producer.end; pc += 4) {
        uintptr_t target;
        if (!SGARBranch(pc, *(const uint32_t *)pc, &target)) continue;
        if (pc > call) {
            if (target >= producer.begin && target <= call) return NO;
            continue;
        }
        if (target < producer.begin || target >= call) return NO;
        begin = MIN(begin, MIN(pc, target));
        end = MAX(end, MAX(pc + 4, target));
    }
    args->x[0] = (SGMethodValue){SGValueInput, 0};
    args->x[payload] = (SGMethodValue){SGValueInput, payload};
    for (uintptr_t pc = producer.begin; pc < call; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        uintptr_t target;
        if (pc == end && begin < end) {
            SGMethodClearVolatileArguments(args);
            memset(args->stack, 0, sizeof(args->stack));
        }
        if (SGARBranch(pc, op, &target)) continue;
        if (!SGARObserverSetup(args, image, pc, op, pc >= begin && pc < end)) return NO;
    }
    return YES;
}

enum {
    SGARSessionInput = 0, SGARDataInput = 2, SGARWorkInput,
    SGARQueriedDelegate, SGARAnswers, SGARDeliveryDelegate, SGARSampleBuffer
};

static BOOL SGARIsInput(SGMethodValue value, uintptr_t input) {
    return value.kind == SGValueInput && value.value == input;
}

static BOOL SGARIsSelector(SGMethodValue value, SEL selector) {
    return value.kind == SGValueNumber && (SEL)value.value == selector;
}

// Follow the declared captures through the native optional-method check
// and its successful arm. Do not query an App delegate or a live block.
static BOOL SGARObserverSends(const struct mach_header_64 *image, const SGMethodValue *literal,
                              SGFunctionRange function, SEL callback) {
    if (function.end - function.begin > 512 || (function.end - function.begin) % 4) return NO;
    SGMethodArguments state = {0};
    SGMethodValue *x = state.x;
    x[0] = (SGMethodValue){SGValueInput, SGARWorkInput};
    BOOL audio = callback == sel_registerName("session:didOutputAudioSampleBuffer:");
    uintptr_t skip = 0;
    for (uintptr_t pc = function.begin; pc < function.end && (!skip || pc < skip); pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        unsigned base = (op >> 5) & 31, dest = op & 31;
        if ((op & 0xfc000000) == 0x94000000) {
            const char *name = SGMethodRuntimeCall(pc, op);
            if (!name) return NO;
            SGMethodValue result = {0};
            if (!strcmp(name, "objc_msgSend")) {
                if (SGARIsInput(x[0], SGARSessionInput) && SGARIsSelector(x[1], @selector(delegate))) {
                    result = (SGMethodValue){SGValueInput, skip ? SGARDeliveryDelegate : SGARQueriedDelegate};
                } else if (audio && SGARIsInput(x[0], SGARDataInput) &&
                           SGARIsSelector(x[1], sel_registerName("sampleBuffer"))) {
                    result = (SGMethodValue){SGValueInput, SGARSampleBuffer};
                } else {
                    return skip && SGARIsInput(x[0], SGARDeliveryDelegate) && SGARIsSelector(x[1], callback) &&
                        SGARIsInput(x[2], SGARSessionInput) && SGARIsInput(x[3], audio ? SGARSampleBuffer : SGARDataInput);
                }
            } else if (!strcmp(name, "objc_opt_respondsToSelector")) {
                if (!SGARIsInput(x[0], SGARQueriedDelegate) || !SGARIsSelector(x[1], callback)) return NO;
                result = (SGMethodValue){SGValueInput, SGARAnswers};
            } else if (!strcmp(name, "objc_retainAutoreleasedReturnValue")) {
                result = x[0];
            } else if (strcmp(name, "objc_release") || !SGARIsInput(x[0], SGARQueriedDelegate)) return NO;
            SGMethodClearVolatileArguments(&state);
            x[0] = result;
        } else if ((op & 0xfff80000) == 0x36000000 && SGARIsInput(x[dest], SGARAnswers)) {
            if (skip) return NO;
            skip = pc + SGMethodConditionalOffset(op); // TBZ on the returned BOOL
            if (skip <= pc || skip >= function.end) return NO;
        } else if (SGARIsInput(x[base], SGARWorkInput) &&
                   ((op & 0xffc00000) == 0xa9400000 || (op & 0xffc00000) == 0xf9400000)) {
            BOOL pair = (op & 0xffc00000) == 0xa9400000;
            size_t offset = (pair ? ((op >> 15) & 127) : ((op >> 10) & 4095)) * 8;
            unsigned other = (op >> 10) & 31;
            if (dest == 31 || (pair && (other == 31 || other == dest)) ||
                offset < offsetof(SGARObserverBlock, session) ||
                offset + (pair ? 16 : 8) > sizeof(SGARObserverBlock)) return NO;
            x[dest] = literal[offset / 8];
            if (pair) x[other] = literal[offset / 8 + 1];
        } else if ((op & 0xffc003e0) == 0xa98003e0) {
            int delta = ((int32_t)(op << 10) >> 25) * 8;
            if (state.frameSize || delta >= 0 || delta % 16 || -delta > (int)sizeof(state.stack) / (int)sizeof(*x) * 8)
                return NO;
            state.frameSize = -delta;
            x[31] = (SGMethodValue){SGValueFrame, 0};
        } else if (!SGMethodMoveArgument(&state, image, pc, op)) return NO;
    }
    return NO;
}

static BOOL SGARProducerRange(Method method, const struct mach_header_64 *image, SGFunctionRange *producer) {
    const void *entry = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
    return SGResolveFunctionRanges(image, &entry, producer, 1) &&
        !((producer->end - producer->begin) % 4) && producer->end - producer->begin <= 2048;
}

static const SGMethodValue *SGARSubmittedPair(const struct mach_header_64 *image, SGMethodArguments *args,
                                             SGFunctionRange *invoke) {
    SGMethodValue work = args->x[1];
    if (work.kind != SGValueFrame || work.value % 8 || work.value >= args->frameSize) return NULL;
    const SGMethodValue *literal = args->stack + work.value / 8;
    size_t size;
    const uint32_t owned = (1u << 25) | (1u << 31); // copy/dispose and extended layout
    if (!SGMethodStackBlock(image, literal, args->frameSize - work.value, "v8@?0", &size, invoke) ||
        size != sizeof(SGARObserverBlock) || (literal[1].value & owned) != owned) return NULL;
    const SGARObserverBlockDescriptor *descriptor = (const void *)literal[3].value;
    // The compact extended layout has two strong captures and no byrefs
    // or weak captures. Each producer checks its own input identities.
    if ((!SGMethodSectionContains(image, "__AUTH_CONST", "__const", (uintptr_t)descriptor, sizeof(*descriptor)) &&
         !SGMethodSectionContains(image, "__DATA_CONST", "__const", (uintptr_t)descriptor, sizeof(*descriptor))) ||
        descriptor->layout != (2u << 8)) return NULL;
    return literal;
}
#endif

SGARObserverDispatch SGARResolveObserverDispatch(Method method, const struct mach_header_64 *image,
                                                 intptr_t slide, SEL callback) {
    SGARObserverDispatch result = {0};
#if defined(__arm64__)
    SGFunctionRange producer, invoke;
    if (!SGARProducerRange(method, image, &producer)) return result;
    SGARObserverImport binding = SGARObserverDispatchImport(image, slide, producer);
    SGMethodArguments args = {0};
    if (!binding.call || !SGARObserverArguments(image, producer, binding.call, SGARDataInput, &args)) return result;
    const SGMethodValue *literal = SGARSubmittedPair(image, &args, &invoke);
    if (!literal || !SGARIsInput(literal[offsetof(SGARObserverBlock, session) / 8], SGARSessionInput) ||
        !SGARIsInput(literal[offsetof(SGARObserverBlock, payload) / 8], SGARDataInput) ||
        !SGARObserverSends(image, literal, invoke, callback)) return result;
    result.address = invoke.begin;
    result.descriptor = (const void *)literal[3].value;
#endif
    return result;
}

SGFunctionRange SGARSpriteFrameDelivery(Method method, const struct mach_header_64 *image) {
    SGFunctionRange missing = {0};
#if defined(__arm64__)
    SGFunctionRange producer, invoke;
    if (strcmp(method_getTypeEncoding(method), "v32@0:8@16@24") ||
        !SGARProducerRange(method, image, &producer)) return missing;
    uintptr_t call = 0;
    for (uintptr_t pc = producer.begin; pc < producer.end; pc += 4) {
        const char *name = SGMethodCallInImage(pc, *(const uint32_t *)pc, "/usr/lib/system/libdispatch.dylib");
        if (!name || strcmp(name, "dispatch_async")) continue;
        if (call) return missing;
        call = pc;
    }

    // The setter itself verifies the live call site. Only accept the block
    // submitted by this method with self and its frame, in either order.
    SGMethodArguments args = {0};
    if (!call || !SGARObserverArguments(image, producer, call, 3, &args) ||
        args.x[0].kind != SGValueNumber || args.x[0].value != (uintptr_t)(__bridge void *)dispatch_get_main_queue())
        return missing;
    const SGMethodValue *literal = SGARSubmittedPair(image, &args, &invoke);
    if (literal && ((SGARIsInput(literal[4], 0) && SGARIsInput(literal[5], 3)) ||
                    (SGARIsInput(literal[4], 3) && SGARIsInput(literal[5], 0)))) return invoke;
#endif
    return missing;
}
