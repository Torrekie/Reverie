#import "SGWebAppLink.h"
#import "SGAppCaller.h"
#import "../Shared/SGMethodArguments.h"
#if defined(__arm64__)
#import <dlfcn.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// The ObjC policy reads inline storage. The C++ sender receives a reference
// to the same kind of action. Compare the predicates relative to that storage,
// without loading a navigation object or any of the block's captures.
typedef struct {
    NSUInteger byte;
    unsigned value;
    BOOL equal;
} SGWebPredicate;

static SGWebPredicate SGWebComparison(SGMethodValue operand, unsigned value) {
    if (operand.kind != SGValueInput || !operand.value || value > UINT8_MAX) return (SGWebPredicate){0};
    return (SGWebPredicate){operand.value, value, YES};
}

static SGWebPredicate SGWebTakenPredicate(uint32_t op, const SGMethodArguments *args, SGWebPredicate flags) {
    if ((op & 0x7e000000) == 0x34000000) {
        SGWebPredicate zero = SGWebComparison(args->x[op & 31], 0);
        zero.equal = !(op & (1u << 24));
        return zero;
    }
    if ((op & 0xff00001e) != 0x54000000) return (SGWebPredicate){0};
    flags.equal = !(op & 1);
    return flags;
}

static BOOL SGWebPolicyStep(SGMethodArguments *args, uint32_t op, uintptr_t pc, NSUInteger offset,
                            NSUInteger size, SGWebPredicate *flags) {
    // Input zero is the reference, its loaded value is the payload, and
    // subsequent inputs identify single bytes by their one-based offsets.
    unsigned src = (op >> 5) & 31, dest = op & 31;
    SGMethodValue base = args->x[src];
    if ((op & 0xffc00000) == 0x39400000 && dest != 31) { // Byte of the action payload.
        NSUInteger index = ((op >> 10) & 4095) - offset;
        if (base.kind != SGValueReturn || index >= size) return NO;
        args->x[dest] = (SGMethodValue){SGValueInput, index + 1};
    } else if ((op & 0xffc0001f) == 0x7100001f) {
        *flags = SGWebComparison(base, (op >> 10) & 4095);
    } else if ((op & 0xffc00000) == 0xf9400000) {
        if (dest == 31 || base.kind != SGValueInput || base.value || ((op >> 10) & 4095)) return NO;
        args->x[dest] = (SGMethodValue){SGValueReturn, 0};
    } else if ((op & 0xffc00000) == 0xfd400000) {
        return NO;
    } else if (!SGMethodMoveInFrame(args, NULL, pc, op)) {
        // Computing an unrelated argument loses its provenance.
        if (dest == 31 || ((op & 0xbf800000) != 0x91000000 && (op & 0x7f800000) != 0x12000000)) return NO;
        args->x[dest] = (SGMethodValue){0};
    }
    return YES;
}

static BOOL SGWebReturnsFalse(SGFunctionRange getter, uintptr_t pc) {
    SGMethodArguments args = {0};
    for (; pc < getter.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if (op == 0xd65f03c0) return args.x[0].kind == SGValueNumber && !args.x[0].value;
        if ((op & 0x7f800000) != 0x52800000 || !SGMethodMoveArgument(&args, NULL, pc, op)) return NO;
    }
    return NO;
}

static BOOL SGWebReadPolicy(SGFunctionRange getter, NSUInteger offset, NSUInteger size, SGWebPredicate policy[2]) {
    if (getter.end - getter.begin > 128) return NO;
    SGMethodArguments args = {0};
    args.x[0] = (SGMethodValue){SGValueReturn, 0};
    SGWebPredicate flags = {0};
    for (uintptr_t pc = getter.begin; pc < getter.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        SGWebPredicate taken = SGWebTakenPredicate(op, &args, flags);
        if (taken.byte) {
            uintptr_t target = pc + SGMethodConditionalOffset(op);
            if (policy[0].byte || target <= pc || !SGWebReturnsFalse(getter, target)) return NO;
            taken.equal = !taken.equal;
            policy[0] = taken;
        } else if ((op & 0xffffefff) == 0x1a9f07e0) { // CSET W0, EQ / NE
            if (!policy[0].byte || !flags.byte || flags.byte == policy[0].byte ||
                pc + 4 >= getter.end || *(const uint32_t *)(pc + 4) != 0xd65f03c0) return NO;
            flags.equal = (op & (1u << 12)) != 0;
            policy[1] = flags;
            return YES;
        } else if (!SGWebPolicyStep(&args, op, pc, offset, size, &flags)) return NO;
    }
    return NO;
}

// Resolve the possible predecessors of this particular send, including
// forward jumps around unrelated URL handlers and backward edges.
enum { SGWebMaxWords = 512 };
typedef struct {
    uint16_t jump;
    BOOL next;
    BOOL reaches;
} SGWebEdge;

static BOOL SGWebConditionalBranch(uint32_t op) {
    return (op & 0x7e000000) == 0x34000000 || (op & 0x7e000000) == 0x36000000 ||
        (op & 0xff000010) == 0x54000000;
}

static BOOL SGWebRoutes(const uint32_t *code, NSUInteger count, NSUInteger send, SGWebEdge *edges) {
    for (NSUInteger i = 0; i < count; i++) {
        uint32_t op = code[i];
        BOOL branch = (op & 0xfc000000) == 0x14000000;
        BOOL returns = op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff ||
            (op & 0xffc0001f) == 0x5500001f;
        // An indirect jump would leave the predecessor set unknown. Calls
        // through a register still have a normal return edge.
        if (!returns && (op & 0xfe200000) == 0xd6000000) return NO;
        edges[i].next = !returns && !branch;
        edges[i].jump = count;
        if (branch || SGWebConditionalBranch(op)) {
            intptr_t distance = branch ? (int32_t)(op << 6) >> 6 : SGMethodConditionalOffset(op) / 4;
            NSUInteger target = i + distance;
            if (target < count) edges[i].jump = target;
        }
    }
    edges[send].reaches = YES;
    BOOL changed;
    do {
        changed = NO;
        for (NSUInteger i = count; i-- > 0;) {
            if (edges[i].reaches) continue;
            if ((edges[i].next && edges[i + 1].reaches) || edges[edges[i].jump].reaches)
                edges[i].reaches = changed = YES;
        }
    } while (changed);
    return edges[0].reaches;
}

static BOOL SGWebGuardsSend(const uint32_t *code, const SGWebEdge *edges, NSUInteger send,
                            NSUInteger size, const SGWebPredicate policy[2]) {
    SGMethodArguments args = {0};
    SGMethodEnterFrame(&args);
    args.x[0] = (SGMethodValue){SGValueInput, 0};
    SGWebPredicate flags = {0};
    unsigned satisfied = 0;
    for (NSUInteger i = 0; i < send;) {
        uint32_t op = code[i];
        BOOL jump = edges[edges[i].jump].reaches;
        BOOL next = edges[i].next && edges[i + 1].reaches;
        // Until both guards are established there must be a single route
        // to the send. An unrelated scheme check contributes no facts.
        if (next == jump || (jump && edges[i].jump <= i)) return NO;
        if (jump || SGWebConditionalBranch(op)) {
            SGWebPredicate fact = SGWebTakenPredicate(op, &args, flags);
            if (!jump) fact.equal = !fact.equal;
            for (unsigned j = 0; j < 2; j++) {
                if (fact.byte == policy[j].byte && fact.value == policy[j].value && fact.equal == policy[j].equal)
                    satisfied |= 1u << j;
            }
            if (satisfied == 3) return YES;
        } else if ((op & 0xfc000000) == 0x94000000) {
            SGMethodClearVolatileArguments(&args);
            flags = (SGWebPredicate){0};
        } else if (op != 0xdac1a7fe && // PACIBSPPC signs LR only.
                   !SGWebPolicyStep(&args, op, (uintptr_t)&code[i], 0, size, &flags)) return NO;
        i = jump ? edges[i].jump : i + 1;
    }
    return NO;
}

// Follow the literal on the stack into the actual completion argument.
// The runtime supplies the signature, so no descriptor format is assumed.
static BOOL SGWebSendsReply(const uint32_t *code, const SGWebEdge *edges, NSUInteger count,
                            NSUInteger send, BOOL configured, uintptr_t invoke) {
    NSUInteger begin = send;
    while (begin && (code[begin - 1] & 0xfc000000) != 0x94000000) begin--;
    for (NSUInteger i = 0; i < count; i++)
        if (edges[i].jump > begin && edges[i].jump <= send) return NO;

    SGMethodArguments args = {0};
    args.frameSize = sizeof(args.stack) / sizeof(*args.stack) * 8;
    args.x[31] = (SGMethodValue){SGValueFrame, 0};
    for (NSUInteger i = begin; i < send; i++) {
        uint32_t op = code[i], dest = op & 31;
        // Neither the block class nor its flags are evidence of origin.
        if ((op & 0xffc00000) == 0xfd400000) args.d[dest] = (SGMethodValue){0};
        else if (dest < 31 && (((op & 0xffc00000) == 0xf9400000 && args.x[(op >> 5) & 31].kind != SGValueFrame) ||
                              ((op & 0xfffffc00) == 0xdac10800 && args.x[dest].kind == SGValueUnknown)))
            args.x[dest] = (SGMethodValue){0};
        else if (!SGMethodMoveArgument(&args, NULL, (uintptr_t)&code[i], op)) return NO;
    }
    SGMethodValue literal = args.x[configured ? 4 : 3];
    if (literal.kind != SGValueFrame || literal.value % 8 || args.frameSize < 32 || literal.value > args.frameSize - 32) return NO;
    SGMethodValue entry = args.stack[literal.value / 8 + 2];
    return (entry.kind == SGValueSignedPointer || entry.kind == SGValueNumber) && entry.value == invoke;
}

static BOOL SGWebAppLinkCode(SGFunctionRange getter, NSUInteger offset, NSUInteger size, SGFunctionRange issuer,
                             uintptr_t call, BOOL configured, uintptr_t invoke) {
    NSUInteger count = (issuer.end - issuer.begin) / 4, send = (call - issuer.begin) / 4;
    const uint32_t *code = (const uint32_t *)issuer.begin;
    if (send >= count || count > SGWebMaxWords || (code[send] & 0xfc000000) != 0x94000000) return NO;
    SGWebPredicate policy[2] = {{0}};
    SGWebEdge edges[SGWebMaxWords + 1] = {{0}};
    return SGWebReadPolicy(getter, offset, size, policy) && SGWebRoutes(code, count, send, edges) &&
        SGWebGuardsSend(code, edges, send, size, policy) && SGWebSendsReply(code, edges, count, send, configured, invoke);
}

static BOOL SGWebNavigationMatches(const struct mach_header_64 *image, uintptr_t call,
                                   BOOL configured, const void *invoke) {
    Class cls = objc_lookUpClass("WKNavigationAction");
    Dl_info info = {0};
    if (!cls || !dladdr((__bridge void *)cls, &info) || info.dli_fbase != image) return NO;
    SEL selector = sel_registerName("_shouldOpenAppLinks");
    Method getter = class_getInstanceMethod(cls, selector);
    Class parent = class_getSuperclass(cls);
    if (!getter || getter == class_getInstanceMethod(parent, selector) ||
        strcmp(method_getTypeEncoding(getter), "B16@0:8")) return NO;

    Ivar action = class_getInstanceVariable(cls, "_navigationAction");
    const char *encoding = action ? ivar_getTypeEncoding(action) : NULL;
    if (!encoding || *encoding != '{' || !strstr(encoding, "NavigationAction")) return NO;
    NSUInteger offset = ivar_getOffset(action), end = class_getInstanceSize(cls);
    if (offset < class_getInstanceSize(parent) || offset >= end) return NO;
    unsigned count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned i = 0; i < count; i++) {
        NSUInteger next = ivar_getOffset(ivars[i]);
        if (next > offset && next < end) end = next;
    }
    free(ivars);

    const void *implementation = (const void *)method_getImplementation(getter);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    const void *entries[] = { implementation, invoke };
    SGFunctionRange methods[2], issuer;
    return SGResolveFunctionRanges(image, entries, methods, 2) &&
        SGResolveContainingFunctionRange(image, (const void *)call, &issuer) &&
        SGWebAppLinkCode(methods[0], offset, end - offset, issuer, call, configured, methods[1].begin);
}
#endif

BOOL SGWebAppLinkMatches(const void *address, id completion, BOOL configured, BOOL *first) {
    *first = NO;
#if defined(__arm64__)
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_return_address);
#endif
    if (!address || ((uintptr_t)address & 3) || !completion) return NO;
    uintptr_t call = (uintptr_t)address - 4;
    Dl_info info = {0};
    if (!dladdr((const void *)call, &info) || !info.dli_fname ||
        strcmp(info.dli_fname, "/System/Library/Frameworks/WebKit.framework/WebKit")) return NO;

    const char *signature = SGAppBlockTypeEncoding(completion);
    if (!signature || strcmp(signature, "v20@?0B8@\"NSError\"12")) return NO;
    const struct { const void *isa; int32_t flags, reserved; const void *invoke; } *header = (__bridge const void *)completion;
    const void *invoke = header->invoke;
#if __has_feature(ptrauth_calls)
    invoke = ptrauth_strip(invoke, ptrauth_key_block_function);
#endif
    if (!invoke) return NO;

    // Cache the pair, never the block or its request. A different call site
    // must independently satisfy the same navigation and reply contract.
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static struct { uintptr_t call; const void *invoke; } sites[2];
    unsigned index = configured ? 1 : 0;
    os_unfair_lock_lock(&lock);
    BOOL matched = sites[index].call == call && sites[index].invoke == invoke;
    os_unfair_lock_unlock(&lock);
    if (matched) return YES;
    if (!SGWebNavigationMatches(info.dli_fbase, call, configured, invoke)) return NO;
    os_unfair_lock_lock(&lock);
    *first = !sites[index].call;
    sites[index].call = call;
    sites[index].invoke = invoke;
    os_unfair_lock_unlock(&lock);
    return YES;
#else
    return NO;
#endif
}
