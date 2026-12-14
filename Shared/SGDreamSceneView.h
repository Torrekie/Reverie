#import <UIKit/UIKit.h>
#import "Artwork/SGDreamScene.h"

NS_ASSUME_NONNULL_BEGIN

// A noninteractive illustration. Give it a 360:132 banner or a square frame.
// The owner supplies the same protection state that it presents in text.
@interface SGDreamSceneView : UIView
// Supply resolved artwork options when the owning controller refreshes preferences.
// Zero selects the original artwork. Setting this property also redraws paused views.
@property(nonatomic) SGDreamSceneOptions sceneOptions;
- (void)setProtectionEnabled:(BOOL)enabled animated:(BOOL)animated;
@end

NS_ASSUME_NONNULL_END
