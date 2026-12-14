#import "SGClipboardRepresentation.h"
#import "SGClipboardCapability.h"

SGClipboardRepresentationError SGClipboardErrorsForRepresentationMethod(Method method) {
    SGClipboardRepresentationForm form = SGClipboardRepresentationFormForMethod(method);
    NSInteger denialCode;
    NSString *denialDescription;
    switch (form) {
        case SGClipboardRepresentationWithoutAuthentication:
        case SGClipboardRepresentationWithoutDataOwner:
            denialCode = 20;
            denialDescription = @"Paste not allowed.";
            break;
        case SGClipboardRepresentationWithDataOwner:
            denialCode = 13;
            denialDescription = @"Operation not authorized.";
            break;
        default:
            return nil;
    }
    // These are Reverie's stable compatibility replies. The two newer forms
    // match delivered clients; the older form reuses the reply without
    // dataOwner. Typed metadata does not specify native error codes.
    return ^NSError *(SGClipboardConsentAnswer answer) {
        BOOL denied = answer == SGClipboardConsentDenied;
        return [NSError errorWithDomain:@"PBErrorDomain" code:denied ? denialCode : 14
            userInfo:@{NSLocalizedDescriptionKey: denied ? denialDescription : @"Data transfer has been cancelled."}];
    };
}

dispatch_block_t SGRequestAutomaticClipboardRepresentation(
    BOOL automatic, NSUUID *collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    if (!automatic || !collection || !errorForAnswer || !reply) {
        load(reply);
        return nil;
    }
    return decide(^(SGClipboardConsentAnswer answer) {
        if (answer == SGClipboardConsentAllowed)
            load(reply);
        else
            reply(nil, nil, errorForAnswer(answer));
    });
}

dispatch_block_t SGRequestAutomaticClipboardURLRepresentation(
    SGClipboardURLReadOrigin origin, NSUUID *collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    return SGRequestAutomaticClipboardRepresentation(origin == SGClipboardBranchInstallURLGetter,
        collection, decide, errorForAnswer, load, reply);
}

dispatch_block_t SGRequestClipboardURLRepresentation(
    SGClipboardURLReadOrigin origin, BOOL confirmedOtherLocalWriter, NSUUID *collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    return SGRequestAutomaticClipboardURLRepresentation(origin, collection, decide, errorForAnswer, load, reply);
}
