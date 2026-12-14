#import <AVFoundation/AVFoundation.h>

void SGInstallMovieCaptureHooks(BOOL isolatedGraph,
    BOOL (*matchesMethod)(Class, SEL, const char *, NSUInteger, const char **));
void SGMovieCapturePolicyChanged(void);
BOOL SGMovieCaptureAllowsConnection(AVCaptureConnection *connection);
