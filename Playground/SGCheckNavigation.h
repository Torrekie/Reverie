#import <Foundation/Foundation.h>

@class UIViewController;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT UIViewController *SGMakeCheckCatalog(void);
FOUNDATION_EXPORT UIViewController *SGMakeCheckDetail(NSDictionary *example);
FOUNDATION_EXPORT UIViewController *SGMakeConnection(void);
FOUNDATION_EXPORT NSString *SGCheckConnectionTitle(void);
FOUNDATION_EXPORT BOOL SGCheckDetectsReverie(void);

NS_ASSUME_NONNULL_END
