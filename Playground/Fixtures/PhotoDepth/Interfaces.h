// Run the same qualification code on three specific public
// consumers, without opening a capture session or modifying class dispatch.
#import "../../../Shared/SGMethodArguments.m"

static NSMutableOrderedSet<NSString *> *observations;
static void recordCall(SGMethodArguments *args, uintptr_t pc, uint32_t op);

static uintptr_t lastStep;
static BOOL observeArgument(SGMethodArguments *args, const struct mach_header_64 *image, uintptr_t pc, uint32_t op) {
    lastStep = pc;
    recordCall(args, pc, op);
    return SGMethodMoveArgument(args, image, pc, op);
}
#define SGMethodMoveArgument observeArgument
#import "../../../Tweak/SGDepthConsumer.m"
#import "../../../Tweak/SGPhotoExportConsumer.m"
#undef SGMethodMoveArgument

static NSString *methodImage(Method method) {
    Dl_info image = {0};
    if (!method || !SGPhotoMethodImage(method, &image) || !image.dli_fname) return @"?";
    return @(image.dli_fname).lastPathComponent;
}

static void backingReport(NSMutableString *report) {
    Class photo = AVCapturePhoto.class, backing = objc_lookUpClass("AVCapturePhotoInternal");
    Dl_info image = {0};
    BOOL owner = backing && SGPhotoNativeBackingClass(photo, &image) == backing;
    [report appendFormat:L(@"\nKVC readers  %d / %d    Depth field  %d\nSame image  %d    Parent  %@"),
        readPhotoKey != NULL, readBackingKey != NULL,
        [SGPhotoBackingReadKinds[@"depthData"] unsignedIntegerValue] == SGPhotoBackingDepth,
        owner, NSStringFromClass(class_getSuperclass(backing))];
    for (Class cls in backing ? @[photo, backing] : @[photo]) {
        Method get = class_getInstanceMethod(cls, @selector(valueForKey:));
        Method direct = class_getClassMethod(cls, @selector(accessInstanceVariablesDirectly));
        BOOL fields = cls == photo ? SGPhotoUsesDirectBackingKVC(photo, class_getInstanceVariable(photo, "_internal")) :
            owner && SGPhotoRetainedBackingFieldMatches(photo, backing, &image, @"depthData", @"DepthData", "@\"AVDepthData\"");
        [report appendFormat:@"\n%@  %d/%d/%d\n%@ %s   %@ %s", NSStringFromClass(cls),
            SGPhotoUsesDefaultKVC(cls), SGPhotoUsesFoundationDirectKVC(cls), fields, methodImage(get),
            get ? method_getTypeEncoding(get) : "-", methodImage(direct), direct ? method_getTypeEncoding(direct) : "-"];
        NSArray *names = cls == photo ? @[@"getInternal", @"internal", @"isInternal", @"_getInternal", @"_internal",
            @"countOfInternal", @"get_internal", @"is_internal", @"_get_internal", @"__internal", @"countOf_internal"] :
            @[@"getDepthData", @"depthData", @"isDepthData", @"_getDepthData", @"_depthData", @"countOfDepthData"];
        for (NSString *name in names) {
            Method accessor = class_getInstanceMethod(cls, NSSelectorFromString(name));
            if (accessor) [report appendFormat:@"\n-%@  %@ %s", name, methodImage(accessor), method_getTypeEncoding(accessor)];
        }
        for (NSString *name in cls == photo ? @[@"__internal", @"_is_internal"] : @[@"_depthData", @"_isDepthData"]) {
            Ivar field = class_getInstanceVariable(cls, name.UTF8String);
            if (field) [report appendFormat:@"\n%@  %s", name, ivar_getTypeEncoding(field)];
        }
    }
}

// Compare only identities used by these three readers. Never format a
// pointer, follow a client object or send a reconstructed selector.
static NSString *selectorName(SEL selector) {
    if (!selector) return @"?";
    if (selector == sel_registerName(SGPhotoExportName)) return @"export";
    for (NSString *name in @[@"_copyPixelBufferRepresentationWithPixelFormatType:", @"initWithPixelBuffer:depthMetadataDictionary:",
            @"copyAuxiliaryMetadata", @"dictionary", @"setObject:forKeyedSubscript:", @"exceptionWithName:reason:userInfo:"])
        if (selector == NSSelectorFromString(name)) return name;
    return @"other";
}

static NSString *receiverName(SGMethodValue value) {
    if (value.kind == SGValueInput) return [NSString stringWithFormat:@"input%lu", (unsigned long)value.value];
    if (value.kind == SGValueReturn) return [NSString stringWithFormat:@"result%lu", (unsigned long)value.value];
    for (Class cls in @[AVDepthData.class, NSMutableDictionary.class, NSException.class])
        if (SGMethodReferencesClass(value, cls)) return NSStringFromClass(cls);
    if (value.kind != SGValueReferenceSlot) return [NSString stringWithFormat:@"kind%d", value.kind];
    Dl_info image = {0};
    vm_address_t start = value.value;
    vm_size_t size = 0;
    vm_region_submap_info_data_64_t region = {0};
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    natural_t depth = 8;
    kern_return_t result = vm_region_recurse_64(mach_task_self(), &start, &size, &depth,
        (vm_region_recurse_info_t)&region, &count);
    NSString *source = dladdr((void *)value.value, &image) && image.dli_fname ?
        @(image.dli_fname).lastPathComponent : @"shared";
    return [NSString stringWithFormat:@"%@(%d)", source, result == KERN_SUCCESS ? region.protection : -1];
}

static NSString *unresolvedDispatch(uintptr_t pc, uint32_t op) {
    uintptr_t target = pc + ((int32_t)(op << 6) >> 4);
    Dl_info image = {0};
    if (dladdr((const void *)target, &image) && image.dli_fname)
        return image.dli_saddr == (void *)target && image.dli_sname ?
            @(image.dli_sname) : @(image.dli_fname).lastPathComponent;
    uint32_t words[8];
    if (!SGMethodStubCode(target, words, sizeof(words))) return @"shared?";
    SGMethodValue registers[32] = {{0}};
    NSMutableArray *changes = [NSMutableArray new];
    for (unsigned i = 0; i < 8; i++, target += 4) {
        uint32_t inst = words[i];
        if ((inst & 0xfc000000) == 0x14000000) {
            NSString *selector = selectorName((SEL)registers[1].value);
            uintptr_t tail = target + ((int32_t)(inst << 6) >> 4);
            NSString *callee = @"shared";
            if (dladdr((const void *)tail, &image) && image.dli_fname)
                callee = image.dli_saddr == (void *)tail && image.dli_sname ?
                    @(image.dli_sname) : @(image.dli_fname).lastPathComponent;
            else if (SGMethodStubCode(tail, words, sizeof(words)))
                callee = [NSString stringWithFormat:@"shared %03x/%03x/%03x",
                          words[0] >> 21, words[1] >> 21, words[2] >> 21];
            Dl_info resolved = {0};
            const void *entry = SGMethodDispatchEntry();
            NSString *provider = entry && dladdr(entry, &resolved) && resolved.dli_fname ?
                @(resolved.dli_fname).lastPathComponent : @"?";
            return [NSString stringWithFormat:@"%@  %@ -> %@/%@  %@/%s %d/%d/%d  cache %d/%d/%d",
                [changes componentsJoinedByString:@","], selector,
                image.dli_fname ? @(image.dli_fname).lastPathComponent : @"?", callee, provider,
                resolved.dli_sname ?: "-", image.dli_saddr == (void *)tail,
                resolved.dli_saddr == entry, SGMethodDispatchesMessage((const void *)tail),
                SGMethodInSharedCache(target, 4), SGMethodInSharedCache(tail, 4),
                SGMethodInSharedCache((uintptr_t)entry, 4)];
        }
        [changes addObject:[NSString stringWithFormat:@"%u", inst & 31]];
        if (!SGMethodAddress(registers, target, inst))
            return [NSString stringWithFormat:@"shared %u %03x %u,%u", i, inst >> 21, inst & 31, inst >> 5 & 31];
    }
    return @"shared";
}

static void recordCall(SGMethodArguments *args, uintptr_t pc, uint32_t op) {
    if (!observations || (op & 0xfc000000) != 0x94000000) return;
    SEL message = SGMethodMessageSelector(pc, op, args->x[1]);
    NSString *call = message ? selectorName(message) : unresolvedDispatch(pc, op);
    if ([call isEqual:@"other"] || [call containsString:@"other -> "]) return;
    NSString *receiver = receiverName(args->x[0]);
    [observations addObject:[NSString stringWithFormat:@"%@  %@", call, receiver]];
}

static NSString *interfaceReport(void) {
    NSMutableString *summary = [NSMutableString stringWithFormat:@"%@\n%@", processKind(),
        L(@"Only checks the interfaces. No camera access.")];
    if (depthIssue) [summary appendFormat:@"\n%@", depthIssue];
    backingReport(summary);
    Class photo = AVCapturePhoto.class, depth = AVDepthData.class;
    SEL exporter = sel_registerName(SGPhotoExportName);
    [summary appendFormat:L(@"\nCombined export  %d    %@"), exports[2] != NULL,
        methodImage(class_getInstanceMethod(photo, exporter))];
    NSArray *titles = @[L(@"Depth conversion"), L(@"Auxiliary metadata"), L(@"Export error")];
    const SEL selectors[] = {@selector(depthDataByConvertingToDepthDataType:),
        @selector(dictionaryRepresentationForAuxiliaryDataType:), sel_registerName(SGPhotoReplacementsName)};
    for (unsigned i = 0; i < 3; i++) {
        Class cls = i == 2 ? photo : depth;
        Method method = class_getInstanceMethod(cls, selectors[i]);
        Dl_info image = {0};
        [summary appendFormat:@"\n\n%@  ", titles[i]];
        if (!SGPhotoSystemClassImage(cls, &image) || !SGPhotoOwnMethodInImage(cls, method, &image)) {
            [summary appendString:methodImage(method)];
            continue;
        }
        const void *entry = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
        entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
        SGFunctionRange range;
        if (!SGResolveFunctionRanges(image.dli_fbase, &entry, &range, 1) ||
            range.end - range.begin > (i == 2 ? 2048 : 4096) || (range.end - range.begin) % 4) {
            [summary appendString:L(@"Method range unavailable")];
            continue;
        }
        observations = [NSMutableOrderedSet new];
        lastStep = 0;
        BOOL ok = i == 2 ? SGPhotoExportUsesLocalReason(image.dli_fbase, range, exporter) :
            SGDepthConsumerReleasesCopy(depth, image.dli_fbase, range, i == 1);
        [summary appendString:ok ? L(@"Pass") : L(@"Not verified")];
        if (!ok) {
            if (lastStep) [summary appendFormat:@"  %lu/%lu", (unsigned long)((lastStep - range.begin) / 4),
                (unsigned long)((range.end - range.begin) / 4)];
            [summary appendFormat:@"\n%@", [observations.array componentsJoinedByString:@"\n"]];
        }
    }
    observations = nil;
    return summary;
}
