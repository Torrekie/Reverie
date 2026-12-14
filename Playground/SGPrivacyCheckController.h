#import <UIKit/UIKit.h>

@interface SGPrivacyCheckController : UITableViewController
+ (NSArray<NSDictionary *> *)examples;
- (instancetype)initWithExample:(NSDictionary *)example;
@end
