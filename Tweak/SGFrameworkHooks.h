#pragma once
#import "../Shared/SGScreenCaptureSupport.h"

typedef void (*SGClassInitializationObserver)(void (*callback)(void *, Class), void *context);
SGClassInitializationObserver SGGetClassInitializationObserver(void);

struct mach_header;
typedef void (*SGImageLoadObserver)(void (*callback)(const struct mach_header *));
SGImageLoadObserver SGGetImageLoadObserver(void);
const char *SGFrameworkInstallName(const struct mach_header *header);

#define SGPhotosImage "/System/Library/Frameworks/Photos.framework/Photos"
#define SGVPNImage "/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension"

void SGInstallOptionalFrameworkHooks(void);
void SGInstallScreenCaptureKitClassHooks(Class cls);
