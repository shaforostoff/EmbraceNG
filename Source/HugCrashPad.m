// (c) 2018-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import "HugCrashPad.h"

#include <spawn.h>

volatile mach_port_t _HugCrashPadIgnoredThread = 0;
volatile BOOL _HugCrashPadEnabled = NO;

static char *sHelperPathBytes = nil;


mach_port_t HugCrashPadGetIgnoredThread()
{
    return _HugCrashPadIgnoredThread;
}


void HugCrashPadSignalHandler(int signal, siginfo_t *info, ucontext_t *uap)
{
    if (!_HugCrashPadEnabled) {
        return;
    }

    static volatile BOOL sDidLaunchPod = NO;
    
    if (!sDidLaunchPod && sHelperPathBytes) {
        sDidLaunchPod = YES;

        int pid = -1;
        char *args[2] = { sHelperPathBytes, NULL };

        if (posix_spawn(&pid, sHelperPathBytes, NULL, NULL, args, NULL)) {
            return;
        }
    }

    while (1) {
        sleep(1);
    }
}


extern void HugCrashPadSetHelperPath(NSString *helperPath)
{
    free(sHelperPathBytes);
    sHelperPathBytes = NULL;
    
    const char *cString = [helperPath UTF8String];

    if (cString) {
        size_t len = strlen(cString);
        sHelperPathBytes = malloc(len + 1);
        
        memcpy(sHelperPathBytes, cString, len);
        sHelperPathBytes[len] = 0;
    }
}
