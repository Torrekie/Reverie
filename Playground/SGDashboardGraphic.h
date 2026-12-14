#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface SGDashboardGraphic : UIView
@property (nonatomic, copy, readonly, nullable) NSString *readingDescription;
- (instancetype)initWithIdentifier:(NSString *)identifier;
- (void)displaySample:(nullable NSDictionary<NSString *, id> *)sample;
- (void)rotateDepthBy:(CGFloat)degrees;
@end

NS_ASSUME_NONNULL_END
