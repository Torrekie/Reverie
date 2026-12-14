#import <UIKit/UIKit.h>
#import "Artwork/SGArtworkDrawing.h"

NS_ASSUME_NONNULL_BEGIN

// Transparent, aspect-fitted artwork at the requested UIKit point size.
FOUNDATION_EXPORT UIImage *SGArtworkImage(SGArtwork artwork, CGSize size);

FOUNDATION_EXPORT UIImage * _Nullable SGReadingModeImage(NSString *module, NSString * _Nullable mode, CGSize size);

NS_ASSUME_NONNULL_END
