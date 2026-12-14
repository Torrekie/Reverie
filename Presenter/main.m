#import <Foundation/Foundation.h>
#import "SGClipboardActivation.h"
#import "SGClipboardCapability.h"
#import "SGClipboardQuestion.h"
#include <string.h>
#include <unistd.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // Installation checks the observed read contract before registering
        // this service; it must not depend on an existing Mach connection.
        if (argc == 2 && !strcmp(argv[1], "--supports-clipboard-prompt"))
            return SGSupportsClipboardConsentPresentation() && SGClipboardQuestionPresentationAvailable() ? 0 : 3;
        BOOL checkOnly = argc == 2 && !strcmp(argv[1], "--connection-check-service");
        if ((argc != 1 && !checkOnly) || geteuid() == 0 || getuid() != geteuid()) return 2;
        return SGRunClipboardActivation(checkOnly);
    }
}
