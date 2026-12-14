#import <AVFoundation/AVFoundation.h>

extern __thread NSUInteger SGCaptureOriginalDepth;

void SGInstallPreviewCaptureHooks(BOOL isolatedGraph,
    BOOL (*matchesMethod)(Class, SEL, const char *, NSUInteger, const char **));
BOOL SGPreviewCaptureManagesConnection(AVCaptureConnection *connection);
BOOL SGPreviewCaptureAllowsConnection(BOOL managed);
void SGPreviewCapturePrepareConnection(AVCaptureConnection *connection);
void SGPreviewCaptureWillIsolateInput(AVCaptureSession *session, AVCaptureInput *input);
void SGPreviewCaptureDidRemoveInput(AVCaptureSession *session, AVCaptureInput *input);
void SGPreviewCaptureDidRemoveConnection(AVCaptureSession *session,
    AVCaptureVideoPreviewLayer *layer, AVCaptureInputPort *port);
void SGPreviewCapturePolicyChanged(void);
void SGPreviewCaptureRestorePending(AVCaptureSession *session);
void SGCaptureSchedulePreviewRestore(AVCaptureSession *session);
