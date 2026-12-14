#pragma once
#import "../Shared/SGDirectPressureSupport.h"

// Called before installing the registration hook. Reads system declarations
// and code only, never a live manager, queue or handler.
__attribute__((visibility("hidden")))
BOOL SGPressureDeliveryMatches(Class manager, BOOL compensated, Method registration,
                               const SGDirectPressureSample *sample);
