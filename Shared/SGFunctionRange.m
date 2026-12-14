#import "SGFunctionRange.h"
#import <TargetConditionals.h>
#import <mach-o/loader.h>
#include <string.h>

static BOOL SGResolveFunctionRangesInternal(const struct mach_header_64 *image, const void *const *starts,
                                           SGFunctionRange *ranges, size_t count, BOOL containing) {
    memset(ranges, 0, count * sizeof(*ranges));
#if TARGET_OS_SIMULATOR && defined(__x86_64__)
    const cpu_type_t cpuType = CPU_TYPE_X86_64;
#else
    const cpu_type_t cpuType = CPU_TYPE_ARM64;
#endif
    if (!image || image->magic != MH_MAGIC_64 || image->cputype != cpuType ||
        (image->filetype != MH_DYLIB && image->filetype != MH_EXECUTE)) return NO;
    const struct segment_command_64 *text = NULL, *linkedit = NULL;
    const struct section_64 *code = NULL;
    const struct linkedit_data_command *functionStarts = NULL;
    const uint8_t *cursor = (const uint8_t *)(image + 1), *limit = cursor + image->sizeofcmds;
    for (uint32_t i = 0; i < image->ncmds; i++) {
        if ((size_t)(limit - cursor) < sizeof(struct load_command)) return NO;
        const struct load_command *command = (const void *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(limit - cursor)) return NO;
        if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment = (const void *)command;
            if (!strncmp(segment->segname, "__LINKEDIT", sizeof(segment->segname))) linkedit = segment;
            if (!strncmp(segment->segname, "__TEXT", sizeof(segment->segname))) {
                text = segment;
                if (segment->nsects > (command->cmdsize - sizeof(*segment)) / sizeof(struct section_64)) return NO;
                const struct section_64 *sections = (const void *)(segment + 1);
                for (uint32_t j = 0; j < segment->nsects; j++)
                    if (!strncmp(sections[j].sectname, "__text", sizeof(sections[j].sectname))) code = &sections[j];
            }
        } else if (command->cmd == LC_FUNCTION_STARTS && command->cmdsize >= sizeof(struct linkedit_data_command)) {
            functionStarts = (const void *)command;
        }
        cursor += command->cmdsize;
    }
    // Cached images use cache-wide file offsets; standalone SDK images start at zero.
    if (cursor != limit || !text || !linkedit || !code || !functionStarts || !functionStarts->datasize ||
        (text->fileoff && !(image->flags & MH_DYLIB_IN_CACHE)) ||
        !(text->initprot & VM_PROT_EXECUTE) || code->addr < text->vmaddr ||
        code->addr - text->vmaddr > text->vmsize || code->size > text->vmsize - (code->addr - text->vmaddr) ||
        functionStarts->dataoff < linkedit->fileoff || functionStarts->dataoff - linkedit->fileoff > linkedit->filesize ||
        functionStarts->datasize > linkedit->filesize - (functionStarts->dataoff - linkedit->fileoff)) return NO;

    uintptr_t codeBegin = (uintptr_t)image + (code->addr - text->vmaddr);
    uintptr_t codeEnd = codeBegin + code->size;
    for (size_t i = 0; i < count; i++)
        if ((uintptr_t)starts[i] < codeBegin || (uintptr_t)starts[i] >= codeEnd) return NO;
    uintptr_t slide = (uintptr_t)image - text->vmaddr;
    cursor = (const void *)(slide + linkedit->vmaddr + (functionStarts->dataoff - linkedit->fileoff));
    limit = cursor + functionStarts->datasize;
    uintptr_t address = (uintptr_t)image;
    while (cursor < limit) {
        uint64_t delta = 0;
        unsigned shift = 0;
        uint8_t byte;
        do {
            if (cursor == limit || shift >= 64) return NO;
            byte = *cursor++;
            if ((uint64_t)(byte & 0x7f) > (UINT64_MAX >> shift)) return NO;
            delta |= (uint64_t)(byte & 0x7f) << shift;
            shift += 7;
        } while (byte & 0x80);
        if (!delta) break;
        if (delta > UINTPTR_MAX - address) return NO;
        address += delta;
        BOOL complete = YES;
        for (size_t i = 0; i < count; i++) {
            if (ranges[i].begin && !ranges[i].end && (!containing || address > (uintptr_t)starts[i]))
                ranges[i].end = address;
            if (!ranges[i].end) complete = NO;
        }
        if (complete) {
            for (size_t i = 0; i < count; i++)
                if (ranges[i].end > codeEnd) return NO;
            return YES;
        }
        for (size_t i = 0; i < count; i++)
            if (address == (uintptr_t)starts[i] ||
                (containing && address >= codeBegin && address < (uintptr_t)starts[i])) ranges[i].begin = address;
    }
    // A final function without a following boundary is not an attributable range.
    return NO;
}

BOOL SGResolveFunctionRanges(const struct mach_header_64 *image, const void *const *starts,
                             SGFunctionRange *ranges, size_t count) {
    BOOL resolved = SGResolveFunctionRangesInternal(image, starts, ranges, count, NO);
    if (!resolved) memset(ranges, 0, count * sizeof(*ranges));
    return resolved;
}

BOOL SGResolveContainingFunctionRange(const struct mach_header_64 *image, const void *address,
                                      SGFunctionRange *range) {
    if (!range) return NO;
    *range = (SGFunctionRange){0};
    SGFunctionRange containing;
    if (!SGResolveFunctionRangesInternal(image, &address, &containing, 1, YES)) return NO;
    *range = containing;
    return YES;
}
