#pragma once
#import <AVFoundation/AVCaptureOutput.h>

// Validate the empty-port path on first use and recheck the selected
// implementations before handing an output to the public factory.
__attribute__((visibility("hidden")))
BOOL SGMetadataEmptyConnectionAllowed(AVCaptureOutput *output);
