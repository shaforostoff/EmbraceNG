// (c) 2026 Nick Shaforostov
// MIT License (or) 1-clause BSD License
//
// Two things a set depends on between one track and the next: how far Declick
// says it is reading ahead, which is what the engine times the end of a track
// by, and what HugAudioSource does with a file that is damaged or cut short.
// See Tests/README.md.

#undef auto

#import <AVFoundation/AVFoundation.h>

#import "RestorationAudioUnit.h"
#import "HugAudioEngine.h"
#import "HugAudioFile.h"
#import "HugAudioSettings.h"
#import "HugAudioSource.h"
#import "HugError.h"

#include <cmath>
#include <vector>

static const double sRate   = 44100;
static const UInt32 sFrames = 2048;

static int sFail = 0;
static int sChecks = 0;

static void ckTrue(const char *what, bool ok)
{
    sChecks++;
    if (!ok) sFail++;
    printf("   %-4s %s\n", ok ? "ok" : "FAIL", what);
}


static NSString *sPath(NSString *name)
{
    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"playback-tests"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];

    return [directory stringByAppendingPathComponent:name];
}


// Twenty seconds of a tone with a little noise on it, long enough that damage
// past the middle falls after the ten seconds HugAudioSource waits for.
static NSData *sWriteFile(NSString *name, AudioFormatID formatID)
{
    NSURL *url = [NSURL fileURLWithPath:sPath(name)];

    @autoreleasepool {
        NSError *error = nil;
        AVAudioFile *file = [[AVAudioFile alloc] initForWriting:url settings:@{
            AVFormatIDKey:         @(formatID),
            AVSampleRateKey:       @(sRate),
            AVNumberOfChannelsKey: @2
        } error:&error];

        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:[file processingFormat] frameCapacity:44100];
        [buffer setFrameLength:44100];

        srandom(1);

        for (int second = 0; second < 20; second++) {
            for (int i = 0; i < 44100; i++) {
                float noise = ((random() % 2001) - 1000) / 40000.0f;
                float value = 0.25f * sinf(i * 2 * M_PI * 440 / sRate) + noise;

                [buffer floatChannelData][0][i] = value;
                [buffer floatChannelData][1][i] = value;
            }

            if (![file writeFromBuffer:buffer error:&error]) printf("   could not write %s\n", [name UTF8String]);
        }
    }

    return [NSData dataWithContentsOfURL:url];
}


#pragma mark - Declick

static void testDeclickReadAhead(void)
{
    printf("\n-- Declick's read-ahead does not grow from track to track --\n");

    sWriteFile(@"track.wav", kAudioFormatLinearPCM);
    NSURL *url = [NSURL fileURLWithPath:sPath(@"track.wav")];

    AudioComponentDescription acd = { kAudioUnitType_Effect, EmbraceDeclickSubType, EmbraceRestorationManufacturer, 0, 0 };

    NSError *error = nil;
    AUAudioUnit *unit = [[AUAudioUnit alloc] initWithComponentDescription:acd options:0 error:&error];

    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sRate channels:2];

    [unit setMaximumFramesToRender:sFrames];
    [[[unit inputBusses]  objectAtIndexedSubscript:0] setFormat:format error:&error];
    [[[unit outputBusses] objectAtIndexedSubscript:0] setFormat:format error:&error];

    BOOL ready = [unit allocateRenderResourcesAndReturnError:&error] &&
                 [unit conformsToProtocol:@protocol(HugReadAheadAudioUnit)];

    ckTrue("the unit reports a read-ahead", ready);
    if (!ready) return;

    HugReadAheadFramesBlock readAhead = [(id<HugReadAheadAudioUnit>)unit readAheadFramesBlock];
    AURenderBlock render = [unit renderBlock];

    __block UInt64 pulled = 0;

    AURenderPullInputBlock pull = ^AUAudioUnitStatus(
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
        AUAudioFrameCount frameCount, NSInteger bus, AudioBufferList *list
    ) {
        for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
            float *data = (float *)list->mBuffers[b].mData;
            for (UInt32 i = 0; i < frameCount; i++) data[i] = 0.2f * sinf((pulled + i) * 0.05f);
        }

        pulled += frameCount;
        return noErr;
    };

    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:sFrames];
    [buffer setFrameLength:sFrames];

    AudioTimeStamp timestamp = {0};
    timestamp.mFlags = kAudioTimeStampSampleTimeValid;

    std::vector<UInt32> atTrack;
    bool rendered = true;
    bool matches  = true;

    for (int track = 0; track < 30; track++) {
        [(id<EmbraceTrackScouting>)unit embrace_scoutFileURL:url];

        // The first render empties the pipeline, so only what was pulled from
        // here on can still be inside it
        UInt64 pulledBefore = pulled;

        for (int i = 0; i < 10; i++) {
            AudioUnitRenderActionFlags flags = 0;
            if (render(&flags, &timestamp, sFrames, 0, [buffer mutableAudioBufferList], pull)) rendered = false;
            timestamp.mSampleTime += sFrames;
        }

        atTrack.push_back(readAhead());
        if ((pulled - pulledBefore) != (10 * sFrames + readAhead())) matches = false;
    }

    printf("        %u frames at the first track, %u at the thirtieth\n", (unsigned)atTrack.front(), (unsigned)atTrack.back());

    ckTrue("every render succeeds", rendered);
    ckTrue("it does read ahead", atTrack.front() > 0);
    ckTrue("the thirtieth track is no further ahead than the first", atTrack.back() == atTrack.front());
    ckTrue("it is what was pulled for this track and not yet heard", matches);

    // Model Order empties the pipeline too, in the middle of a track
    AUParameter *order = nil;
    for (AUParameter *parameter in [[unit parameterTree] allParameters]) {
        if ([[parameter identifier] isEqualToString:@"modelOrder"]) order = parameter;
    }

    [order setValue:0];

    UInt64 pulledBefore = pulled;
    AudioUnitRenderActionFlags flags = 0;
    render(&flags, &timestamp, sFrames, 0, [buffer mutableAudioBufferList], pull);

    ckTrue("it starts over when Model Order changes", order && ((pulled - pulledBefore) == (sFrames + readAhead())));
}


#pragma mark - Damaged files

// Loads a file the way the engine does and reads it to its end.  Returns the
// frames up to HugPlaybackStatusFinished, or -1 on an error.
static NSInteger sPlay(NSString *name, NSData *contents, NSError **outError)
{
    [contents writeToFile:sPath(name) atomically:YES];

    HugAudioFile *file = [[HugAudioFile alloc] initWithFileURL:[NSURL fileURLWithPath:sPath(name)]];
    if (![file open]) {
        *outError = [file error];
        return -1;
    }

    HugAudioSource *source = [[HugAudioSource alloc] initWithAudioFile:file settings:@{
        HugAudioSettingSampleRate: @(sRate),
        HugAudioSettingFrameSize:  @(sFrames)
    }];

    __block BOOL done = NO;
    BOOL ok = [source prepareWithStartTime:0 stopTime:0 padding:0 completionHandler:^(HugAudioSource *inSource) {
        done = YES;
    }];

    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
    while (ok && !done && [limit timeIntervalSinceNow] > 0) {
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }

    *outError = [source error];
    if (!ok || !done || *outError) return -1;

    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sRate channels:2];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:sFrames];
    [buffer setFrameLength:sFrames];

    HugPlaybackInfo info = {};
    NSInteger frames = 0;

    while (info.status != HugPlaybackStatusFinished && frames < (60 * sRate)) {
        [source inputBlock](sFrames, [buffer mutableAudioBufferList], &info);
        frames += sFrames;
    }

    return frames;
}


static void testDamagedFiles(void)
{
    printf("\n-- a file that is damaged or cut short --\n");

    NSError *error = nil;

    NSData   *flac  = sWriteFile(@"whole.flac", kAudioFormatFLAC);
    NSInteger whole = sPlay(@"whole.flac", flac, &error);

    ckTrue("a whole file plays for its twenty seconds", labs(whole - (NSInteger)(20 * sRate)) <= sFrames);

    // The header still promises twenty seconds
    NSData   *half    = [flac subdataWithRange:NSMakeRange(0, [flac length] * 7 / 10)];
    NSInteger cutShort = sPlay(@"cut-short.flac", half, &error);

    printf("        %.1f seconds of a 20 second file cut at 70%%\n", cutShort / sRate);
    ckTrue("one cut short finishes where its audio does", cutShort > (12 * sRate) && cutShort < (16 * sRate));

    // Zeroes in the middle of AAC stop the decoder.  The Player moves on when
    // the engine stops, and the engine stops on this error.
    NSMutableData *aac = [sWriteFile(@"whole.m4a", kAudioFormatMPEG4AAC) mutableCopy];
    [aac resetBytesInRange:NSMakeRange([aac length] * 7 / 10, [aac length] / 5)];

    NSInteger damaged = sPlay(@"damaged.m4a", aac, &error);

    ckTrue("one damaged in the middle reports a read error", damaged < 0 && [error code] == HugErrorReadFailed);
}


int main(int argc, const char *argv[])
{
    @autoreleasepool {
        EmbraceRegisterRestorationAudioUnits();

        testDeclickReadAhead();
        testDamagedFiles();

        [[NSFileManager defaultManager] removeItemAtPath:[sPath(@"x") stringByDeletingLastPathComponent] error:NULL];

        printf("\n%d checks, %d failed\n", sChecks, sFail);
    }

    return sFail ? 1 : 0;
}
