#import <Foundation/Foundation.h>

FOUNDATION_EXPORT BOOL SGConfirmedStandaloneProcess(NSString *path);
FOUNDATION_EXPORT NSString *SGClipboardPolicyTitle(NSString *mode);

@interface SGReadingPresentation : NSObject
- (instancetype)initWithConfiguration:(NSDictionary *)configuration scope:(NSString *)kind
                           identifier:(NSString *)identifier processBundle:(NSBundle *)bundle;
@property(nonatomic, readonly) NSDictionary *configuration;
@property(nonatomic, readonly) NSString *protectionSummary;
- (NSDictionary *)presetForModule:(NSString *)module;
- (NSString *)summaryForModule:(NSString *)module;
- (NSString *)detailForModule:(NSString *)module;
@end
