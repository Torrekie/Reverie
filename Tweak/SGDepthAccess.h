#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

CVPixelBufferRef SGCreateMissingDepthMap(OSType format) CF_RETURNS_RETAINED;
void SGInstallDepthReadHooks(void);
void SGRememberDepthData(id depth);
