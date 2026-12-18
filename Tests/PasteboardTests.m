// (c) 2026 Nick Shaforostov
// MIT License (or) 1-clause BSD License
//
// What foobar2000's Cmd+C puts on the pasteboard, and the files it names.
// See Tests/README.md.

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

#import "MusicAppManager.h"

// MusicAppManager asks this for the worker that parses the Music library, which
// nothing here gets as far as doing
AppDelegate *GetAppDelegate(void) { return nil; }


static int sFail = 0;
static int sChecks = 0;

static void ckTrue(const char *what, BOOL ok)
{
    sChecks++;
    if (!ok) sFail++;
    printf("   %-4s %s\n", ok ? "ok" : "FAIL", what);
}


static NSArray<NSURL *> *sParse(NSArray *locations)
{
    // Not -init, which goes looking for the user's Music library
    MusicAppManager *manager = class_createInstance([MusicAppManager class], 0);

    NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
    [item setPropertyList:locations forType:Foobar2000LocationPasteboardType];

    // A pasteboard of its own, so the user's clipboard is left alone
    NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
    [pasteboard clearContents];
    [pasteboard writeObjects:@[ item ]];

    NSArray *result = [manager foobar2000FileURLsFromPasteboard:pasteboard];
    [pasteboard releaseGlobally];

    return result;
}


static BOOL sNames(NSArray<NSURL *> *fileURLs, NSString *path)
{
    NSURL *expected = [[[NSURL fileURLWithPath:path] URLByStandardizingPath] URLByResolvingSymlinksInPath];
    return [fileURLs count] == 1 && [[[fileURLs firstObject] path] isEqualToString:[expected path]];
}


int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSString *directory = [[NSTemporaryDirectory() stringByResolvingSymlinksInPath] stringByAppendingPathComponent:@"pasteboard-tests"];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];

        // The startup volume is a mounted volume too, so a path from its root
        // stands in for one on an external drive
        NSString *volume = @"mac-volume://88F8FFE6-138C-2CCF-B65A-6823C4950C10";

        for (NSString *name in @[ @"plain.mp3", @"013 - Mañana zarpa un barco.flac", @"A#1 50% why?.mp3", @"100%25.mp3" ]) {
            NSString *path = [directory stringByAppendingPathComponent:name];
            [[NSData data] writeToFile:path atomically:YES];

            NSString *fileLabel   = [NSString stringWithFormat:@"file:// and %@", name];
            NSString *volumeLabel = [NSString stringWithFormat:@"mac-volume:// and %@", name];

            ckTrue([fileLabel   UTF8String], sNames(sParse(@[ [@"file://" stringByAppendingString:path], @0 ]), path));
            ckTrue([volumeLabel UTF8String], sNames(sParse(@[ [volume     stringByAppendingString:path], @0 ]), path));
        }

        NSString *plain = [directory stringByAppendingPathComponent:@"plain.mp3"];

        ckTrue("an escaped file URL", sNames(sParse(@[ @"file:///no%20such/file.mp3", @0 ]), @"/no such/file.mp3"));
        ckTrue("a bare path", sNames(sParse(@[ plain, @0 ]), plain));
        ckTrue("a file on a volume that is not mounted", [sParse(@[ [volume stringByAppendingString:@"/no such/file.mp3"], @0 ]) count] == 0);
        ckTrue("a volume and no path", [sParse(@[ volume, @0 ]) count] == 0);
        ckTrue("a stream", [sParse(@[ @"https://example.com/radio", @0 ]) count] == 0);

        [[NSFileManager defaultManager] removeItemAtPath:directory error:NULL];

        printf("\n%d checks, %d failed\n", sChecks, sFail);
    }

    return sFail ? 1 : 0;
}
