#import "SGAppListCollector.h"
#include <dlfcn.h>
#import "../Shared/SGMethodArguments.h"
#include <string.h>

const char SGAppListCollectorSignature[] = "v24@?0@\"LSBundleProxy\"8^B16";

BOOL SGAppListCollectorDeclaresEnumeration(SGFunctionRange range, SEL selector) {
#if defined(__arm64__)
    Dl_info owner = {0};
    if (!range.begin || (range.end - range.begin) % 4 || range.end - range.begin > 1024 ||
        !dladdr((const void *)range.begin, &owner)) return NO;
    const struct mach_header_64 *image = owner.dli_fbase;
    SGMethodArguments args = {0};
    SGMethodValue *x = args.x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    x[2] = (SGMethodValue){SGValueInput, 2};
    for (uintptr_t pc = range.begin; pc < range.end; pc += sizeof(uint32_t)) {
        uint32_t op = *(const uint32_t *)pc;
        if (SGMethodMoveArgument(&args, image, pc, op)) continue;
        const char *callee = SGMethodRuntimeCall(pc, op);
        if (!callee) return NO;
        if (!strcmp(callee, "objc_msgSend")) {
            if (x[1].kind == SGValueNumber && (SEL)x[1].value == selector) {
                if (x[0].kind != SGValueInput || x[0].value != 0 ||
                    x[2].kind != SGValueInput || x[2].value != 2 ||
                    x[3].kind != SGValueNumber || x[3].value != YES || x[4].kind != SGValueFrame ||
                    x[4].value % 8 || x[4].value >= args.frameSize) return NO;
                SGFunctionRange invoke;
                return SGMethodStackBlock(image, args.stack + x[4].value / 8, args.frameSize - x[4].value,
                                          SGAppListCollectorSignature, NULL, &invoke);
            }
            memset(args.stack, 0, sizeof(args.stack));
        } else if (strcmp(callee, "objc_retain") && strcmp(callee, "objc_retainAutoreleasedReturnValue")) return NO;
        SGMethodClearVolatileArguments(&args);
    }
#endif
    return NO;
}
