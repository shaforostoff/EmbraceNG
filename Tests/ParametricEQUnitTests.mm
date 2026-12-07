// (c) 2026 EmbraceNG contributors
// MIT License (or) 1-clause BSD License
//
// Checks the Apple side of the parametric EQ: that the unit registers under the
// name a saved set list stores, that EffectType finds it, that its parameter
// tree says what the core's ranges say, that rendering through the real
// AUInternalRenderBlock matches the curve the editor draws, and that its editor
// builds.
//
// The core's own maths is checked by ParaEQCoreTests, framework-free.  What is
// here is the wiring, which is where this kind of thing actually breaks.

#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudioKit/CoreAudioKit.h>

#import "ParametricEQAudioUnit.h"
#import "ParametricEQView.h"
#import "ParametricEQEditorView.h"
#import "EffectType.h"
#import "EffectAdditions.h"
#import "AudioUnitStateValidation.h"
#import "ParameterFormView.h"    // ParameterDescribing

#include <cmath>
#include <vector>

static int sFail = 0;
static const double kFs = 44100.0;

static void ckTrue(const char *what, BOOL ok)
{
    if (!ok) sFail++;
    printf("   %-4s %s\n", ok ? "ok" : "FAIL", what);
}

static void ckClose(const char *what, double got, double want, double tol)
{
    BOOL ok = fabs(got - want) <= tol;
    if (!ok) sFail++;
    printf("   %-4s %-52s %10.4f (want %.4f +-%.4f)\n",
           ok ? "ok" : "FAIL", what, got, want, tol);
}

static void ckEqualStrings(const char *what, NSString *got, NSString *want)
{
    BOOL ok = [got isEqualToString:want];
    if (!ok) sFail++;
    printf("   %-4s %-40s %s\n", ok ? "ok" : "FAIL", what,
           ok ? "" : [[NSString stringWithFormat:@"got \"%@\", want \"%@\"", got, want] UTF8String]);
}


static AudioComponentDescription sDescription(void)
{
    AudioComponentDescription acd = {0};

    acd.componentType         = kAudioUnitType_Effect;
    acd.componentSubType      = EmbraceParametricEQSubType;
    acd.componentManufacturer = EmbraceParametricEQManufacturer;

    return acd;
}


static void sSetValue(AUAudioUnit *unit, EmbraceParametricEQParameter address, AUValue value)
{
    [[[unit parameterTree] parameterWithAddress:(AUParameterAddress)address] setValue:value];
}


// Gain the unit actually applies at `hz`, driven through its own render block
// with a sine pulled from upstream -- the same path Embrace's graph uses.
static double sMeasuredDb(AUAudioUnit *unit, double hz)
{
    const AUAudioFrameCount kSlice = 512;
    const int kSlices = 200;
    const int kWarmSlices = 100;

    AUInternalRenderBlock render = [unit internalRenderBlock];
    if (!render) return NAN;

    std::vector<float> left(kSlice), right(kSlice);

    UInt32 listSize = sizeof(AudioBufferList) + sizeof(AudioBuffer);
    AudioBufferList *list = (AudioBufferList *)calloc(1, listSize);

    list->mNumberBuffers = 2;
    list->mBuffers[0].mNumberChannels = 1;
    list->mBuffers[1].mNumberChannels = 1;

    __block UInt64 phase = 0;

    AURenderPullInputBlock pull = ^AUAudioUnitStatus(
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
        AUAudioFrameCount frames, NSInteger bus, AudioBufferList *data)
    {
        for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
            float *samples = (float *)data->mBuffers[b].mData;

            for (AUAudioFrameCount i = 0; i < frames; i++) {
                samples[i] = (float)sin(2.0 * M_PI * hz * (double)(phase + i) / kFs);
            }
        }

        phase += frames;
        return noErr;
    };

    double sumIn = 0, sumOut = 0;
    AudioTimeStamp ts = {0};
    ts.mFlags = kAudioTimeStampSampleTimeValid;

    for (int slice = 0; slice < kSlices; slice++) {
        list->mBuffers[0].mData = left.data();
        list->mBuffers[1].mData = right.data();
        list->mBuffers[0].mDataByteSize = kSlice * sizeof(float);
        list->mBuffers[1].mDataByteSize = kSlice * sizeof(float);

        UInt64 sliceStart = phase;
        AudioUnitRenderActionFlags flags = 0;

        if (render(&flags, &ts, kSlice, 0, list, NULL, pull) != noErr) {
            free(list);
            return NAN;
        }

        if (slice >= kWarmSlices) {
            for (AUAudioFrameCount i = 0; i < kSlice; i++) {
                double in = sin(2.0 * M_PI * hz * (double)(sliceStart + i) / kFs);
                sumIn  += in * in;
                sumOut += (double)left[i] * left[i];
            }
        }

        ts.mSampleTime += kSlice;
    }

    free(list);

    return 10.0 * log10(sumOut / sumIn);
}


int main(int argc, const char *argv[])
{
    @autoreleasepool {
        printf("Embrace parametric EQ unit tests\n");
        printf("macOS %s\n\n", [[[NSProcessInfo processInfo] operatingSystemVersionString] UTF8String]);
        printf("== registration\n");

        EmbraceRegisterParametricEQAudioUnit();

        AudioComponentDescription acd = sDescription();
        AudioComponent component = AudioComponentFindNext(NULL, &acd);
        ckTrue("component is found after registration", component != NULL);

        if (component) {
            CFStringRef cfName = NULL;
            AudioComponentCopyName(component, &cfName);
            NSString *name = CFBridgingRelease(cfName);
            ckEqualStrings("registered name", name, @"Embrace: EmbraceParametricEQ");
        }

        printf("\n== EffectType finds it under the name a set list stores\n");
        {
            EffectType *found = nil;

            for (EffectType *type in [EffectType allEffectTypes]) {
                if ([[type name] isEqualToString:EmbraceEffectParametricEQ]) found = type;
            }

            ckTrue("EffectType.allEffectTypes includes it", found != nil);
            ckEqualStrings("stored name", [found name], @"EmbraceParametricEQ");
            ckEqualStrings("manufacturer", [found manufacturer], @"Embrace");
            ckEqualStrings("menu name", [found friendlyName], @"Parametric Equalizer");
            ckTrue("not a mapped type", ![found isMapped]);
        }

        printf("\n== Apple's N-band EQ is still there, under its own name\n");
        {
            [EffectType embrace_registerMappedEffects];

            EffectType *apple = nil;

            for (EffectType *type in [EffectType allEffectTypes]) {
                if ([[type name] isEqualToString:EmbraceMappedEffectAppleParametricEQ]) apple = type;
            }

            ckTrue("AppleParametricEQ is registered", apple != nil);
            ckEqualStrings("its menu name is qualified", [apple friendlyName],
                           @"Parametric Equalizer (Apple)");
        }

        NSError *error = nil;
        AUAudioUnit *unit = [[AUAudioUnit alloc] initWithComponentDescription:sDescription() error:&error];

        printf("\n== the unit instantiates\n");
        ckTrue("instantiated", unit != nil);
        ckTrue("no error", error == nil);
        if (!unit) { printf("\nFAILED early\n"); return 1; }

        printf("\n== the parameter tree agrees with the core's ranges\n");
        {
            NSArray<AUParameter *> *parameters = [[unit parameterTree] allParameters];

            ckTrue("fifteen parameters", [parameters count] == EmbraceParametricEQParameterCount);

            struct { EmbraceParametricEQParameter address; double min; double max; double def; } expected[] = {
                { EmbraceParametricEQParameterFilterFrequency, paraeq::kHpFreqMin,   paraeq::kHpFreqMax,   16   },
                { EmbraceParametricEQParameterFilterSlope,     0,                    2,                    0    },
                { EmbraceParametricEQParameterLFGain,          -paraeq::kGainMaxDb,  paraeq::kGainMaxDb,   0    },
                { EmbraceParametricEQParameterLFFrequency,     paraeq::kLfFreqMin,   paraeq::kLfFreqMax,   100  },
                { EmbraceParametricEQParameterLMFFrequency,    paraeq::kLmfFreqMin,  paraeq::kLmfFreqMax,  1000 },
                { EmbraceParametricEQParameterLMFQ,            paraeq::kQMin,        paraeq::kQMax,        1    },
                { EmbraceParametricEQParameterHMFFrequency,    paraeq::kHmfFreqMin,  paraeq::kHmfFreqMax,  5000 },
                { EmbraceParametricEQParameterHFFrequency,     paraeq::kHfFreqMin,   paraeq::kHfFreqMax,   8000 },
                { EmbraceParametricEQParameterOutputGain,      -paraeq::kOutputMaxDb, paraeq::kOutputMaxDb, 0   }
            };

            for (int i = 0; i < 9; i++) {
                AUParameter *p = [[unit parameterTree] parameterWithAddress:(AUParameterAddress)expected[i].address];

                char label[128];
                snprintf(label, sizeof(label), "%s range and default",
                         [[p displayName] UTF8String]);

                BOOL ok = p &&
                    fabs([p minValue] - expected[i].min) < 0.001 &&
                    fabs([p maxValue] - expected[i].max) < 0.001 &&
                    fabs([p value]    - expected[i].def) < 0.001;

                ckTrue(label, ok);
            }

            AUParameter *slope = [[unit parameterTree]
                parameterWithAddress:EmbraceParametricEQParameterFilterSlope];
            ckTrue("slope is indexed with three names",
                   [slope unit] == kAudioUnitParameterUnit_Indexed &&
                   [[slope valueStrings] count] == 3);

            AUParameter *shape = [[unit parameterTree]
                parameterWithAddress:EmbraceParametricEQParameterHFBell];
            ckTrue("HF shape names its two positions",
                   [[shape valueStrings] count] == 2 &&
                   [[[shape valueStrings] firstObject] isEqualToString:@"Shelf"]);

            // The whole reason this unit exists: the layout is fixed, so there
            // is no band count for a preset to move underneath an editor and
            // the AUNBandEQ trap has no analogue here.  What that means
            // concretely is that no address past the last one resolves.
            BOOL nothingBeyond = YES;

            for (int i = EmbraceParametricEQParameterCount; i < 64; i++) {
                if ([[unit parameterTree] parameterWithAddress:(AUParameterAddress)i]) {
                    nothingBeyond = NO;
                }
            }

            ckTrue("no parameter exists past the fixed layout", nothingBeyond);
        }

        printf("\n== defaults are flat, and the render path proves it\n");
        {
            AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kFs channels:2];
            [[[unit inputBusses]  objectAtIndexedSubscript:0] setFormat:format error:nil];
            [[[unit outputBusses] objectAtIndexedSubscript:0] setFormat:format error:nil];
            [unit setMaximumFramesToRender:512];

            NSError *allocError = nil;
            ckTrue("render resources allocate", [unit allocateRenderResourcesAndReturnError:&allocError]);

            double worst = 0;
            const double probes[] = { 50, 200, 1000, 5000, 12000 };

            for (int i = 0; i < 5; i++) {
                worst = fmax(worst, fabs(sMeasuredDb(unit, probes[i])));
            }

            ckClose("flat at five frequencies", worst, 0.0, 0.01);
        }

        printf("\n== what it renders matches the curve the editor draws\n");
        {
            sSetValue(unit, EmbraceParametricEQParameterFilterSlope,     2);
            sSetValue(unit, EmbraceParametricEQParameterFilterFrequency, 60);
            sSetValue(unit, EmbraceParametricEQParameterLFGain,          5);
            sSetValue(unit, EmbraceParametricEQParameterLMFGain,        -8);
            sSetValue(unit, EmbraceParametricEQParameterLMFQ,            2);
            sSetValue(unit, EmbraceParametricEQParameterHMFGain,         4);
            sSetValue(unit, EmbraceParametricEQParameterHFGain,        -10);
            sSetValue(unit, EmbraceParametricEQParameterOutputGain,      2);

            paraeq::Params params = EmbraceParametricEQParamsFromTree([unit parameterTree]);
            paraeq::Config config;
            config.compute(params, kFs);

            const double probes[] = { 40, 60, 100, 250, 1000, 2000, 5000, 8000, 12000 };

            for (int i = 0; i < 9; i++) {
                char label[96];
                snprintf(label, sizeof(label), "rendered vs drawn at %.0f Hz", probes[i]);
                ckClose(label, sMeasuredDb(unit, probes[i]),
                        paraeq::magnitudeDb(config, probes[i]), 0.08);
            }
        }

        printf("\n== bypass takes the curve to flat\n");
        {
            [unit setShouldBypassEffect:YES];

            double worst = 0;
            const double probes[] = { 50, 200, 1000, 5000, 12000 };

            for (int i = 0; i < 5; i++) {
                worst = fmax(worst, fabs(sMeasuredDb(unit, probes[i])));
            }

            ckClose("flat while bypassed", worst, 0.0, 0.01);
            [unit setShouldBypassEffect:NO];
        }

        printf("\n== control writes racing the render thread\n");
        {
            // The claim being tested is that update() may run on the render
            // thread: it reads fifteen relaxed atomics, designs coefficients
            // and calls retune(), which allocates nothing and cannot fail.  A
            // soak is the only way to find out.
            __block BOOL   writing  = YES;
            __block UInt64 writes   = 0;

            dispatch_queue_t queue = dispatch_queue_create("paraeq.writer", DISPATCH_QUEUE_SERIAL);

            dispatch_async(queue, ^{
                unsigned seed = 12345;

                while (writing) {
                    for (int i = 0; i < 64; i++) {
                        seed = (seed * 1103515245u) + 12345u;

                        int address = (int)((seed >> 16) % EmbraceParametricEQParameterCount);
                        AUParameter *p = [[unit parameterTree]
                            parameterWithAddress:(AUParameterAddress)address];

                        double t = (double)((seed >> 8) & 0xFFFF) / 65535.0;
                        [p setValue:(AUValue)([p minValue] + (t * ([p maxValue] - [p minValue])))];

                        writes++;
                    }
                }
            });

            double worst = 0;
            BOOL   finite = YES;

            for (int round = 0; round < 60; round++) {
                double db = sMeasuredDb(unit, 1000);

                if (!isfinite(db)) finite = NO;
                worst = fmax(worst, fabs(db));
            }

            writing = NO;
            dispatch_sync(queue, ^{ });

            printf("        %llu parameter writes across 60 render passes\n", writes);

            ckTrue("no render pass failed or went non-finite", finite);

            // Gains are being thrown around within +-20 dB on four bands plus
            // the trim, so the worst case is bounded but not small.  What would
            // show a defect is an unbounded one.
            ckTrue("output stays inside what the ranges allow", worst < 120.0);

            [unit reset];

            for (int i = 0; i < EmbraceParametricEQParameterCount; i++) {
                AUParameter *p = [[unit parameterTree] parameterWithAddress:(AUParameterAddress)i];
                [p setValue:[(id<ParameterDescribing>)unit
                    embrace_defaultValueForParameterAddress:(AUParameterAddress)i]];
            }

            ckClose("and it is flat again once the controls are put back",
                    sMeasuredDb(unit, 1000), 0.0, 0.01);
        }

        printf("\n== a preset round-trips, and passes the app's own screening\n");
        {
            NSDictionary *saved = [unit fullState];
            ckTrue("fullState is a dictionary with content", [saved count] > 0);

            ckTrue("passes EmbraceAudioUnitFullStateIsWellFormed",
                   EmbraceAudioUnitFullStateIsWellFormed(saved, [unit componentDescription]));

            ckTrue("band-count preservation leaves ours alone",
                   EmbraceAudioUnitFullStateByPreservingBandCount(saved, unit) == saved);

            AUAudioUnit *other = [[AUAudioUnit alloc]
                initWithComponentDescription:sDescription() error:nil];

            [other setFullState:saved];

            BOOL allMatch = YES;

            for (int i = 0; i < EmbraceParametricEQParameterCount; i++) {
                AUValue mine  = [[[unit  parameterTree] parameterWithAddress:i] value];
                AUValue theirs = [[[other parameterTree] parameterWithAddress:i] value];

                if (fabs(mine - theirs) > 0.001) {
                    printf("        parameter %d: %.4f vs %.4f\n", i, mine, theirs);
                    allMatch = NO;
                }
            }

            ckTrue("every parameter survives the round trip", allMatch);
        }

        printf("\n== the editor builds\n");
        {
            ckTrue("unit says it provides a UI", [unit providesUserInterface]);

            __block NSViewController *viewController = nil;

            [unit requestViewControllerWithCompletionHandler:^(AUViewControllerBase *vc) {
                viewController = vc;
            }];

            ckTrue("a view controller comes back", viewController != nil);

            ParametricEQView *view = (ParametricEQView *)[viewController view];
            ckTrue("with a view", view != nil);
            ckTrue("of a usable size", view && [view frame].size.width >= 560 &&
                                               [view frame].size.height >= 300);
            ckTrue("which is our own class", [view isKindOfClass:[ParametricEQView class]]);
            ckTrue("and resizable, so the window is",
                   ([view autoresizingMask] & (NSViewWidthSizable | NSViewHeightSizable)) ==
                   (NSViewWidthSizable | NSViewHeightSizable));

            NSView *editor = [view editorView];
            ckTrue("holding upstream's curve editor, filling it", editor &&
                   [NSStringFromClass([editor class]) isEqualToString:@"ParametricEQEditorView"] &&
                   NSContainsRect([view bounds], [editor frame]) &&
                   [editor frame].size.width > [view bounds].size.width - 40);

            // The editor keeps its own copy of the settings and draws from it,
            // so the copy has to follow the tree.
            id editorObject = editor;
            auto editorParams = [&]() -> paraeq::Params {
                return [(ParametricEQEditorView *)editorObject currentParams];
            };

            sSetValue(unit, EmbraceParametricEQParameterLFBell,      0);
            sSetValue(unit, EmbraceParametricEQParameterHFBell,      1);
            sSetValue(unit, EmbraceParametricEQParameterFilterSlope, 2);
            sSetValue(unit, EmbraceParametricEQParameterHMFGain,     3.5f);
            [view reloadData];

            paraeq::Params shown = editorParams();
            ckTrue("the editor follows the tree (shapes, slope, a gain)",
                   !shown.lfBell && shown.hfBell && shown.hpSlope == 2 && fabsf(shown.hmfGain - 3.5f) < 1e-4);

            // A parameter observer, not just -reloadData: what a preset load does
            sSetValue(unit, EmbraceParametricEQParameterHMFGain, -2.0f);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            ckClose("...and catches a change made behind its back", editorParams().hmfGain, -2.0, 1e-4);
            sSetValue(unit, EmbraceParametricEQParameterHMFGain, 0);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

            // Driven the way a person drives it: a window, focus, real key events
            NSWindow *window = [[NSWindow alloc] initWithContentRect:[view frame]
                                                           styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                                             backing:NSBackingStoreBuffered
                                                               defer:NO];
            [[window contentView] addSubview:view];
            [window makeFirstResponder:editor];

            auto key = [&](unichar c, NSEventModifierFlags flags) {
                NSString *chars = [NSString stringWithCharacters:&c length:1];
                for (NSEventType type : { NSEventTypeKeyDown, NSEventTypeKeyUp }) {
                    NSEvent *e = [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags
                                                 timestamp:0 windowNumber:[window windowNumber] context:nil
                                                characters:chars charactersIgnoringModifiers:chars
                                                 isARepeat:NO keyCode:0];
                    if (type == NSEventTypeKeyDown) [editor keyDown:e]; else [editor keyUp:e];
                }
            };

            float lfBefore = [[[unit parameterTree] parameterWithAddress:EmbraceParametricEQParameterLFGain] value];
            key(NSUpArrowFunctionKey, 0);
            ckClose("Up raises the first band's gain by 0.5 dB, on the tree",
                    [[[unit parameterTree] parameterWithAddress:EmbraceParametricEQParameterLFGain] value] - lfBefore, 0.5, 1e-4);

            key(NSRightArrowFunctionKey, NSEventModifierFlagOption);    // to Reverb cut
            float qBefore = [[[unit parameterTree] parameterWithAddress:EmbraceParametricEQParameterLMFQ] value];
            key(NSUpArrowFunctionKey, NSEventModifierFlagOption);
            ckClose("Option-Right then Option-Up narrows Reverb cut by a sixth of an octave",
                    [[[unit parameterTree] parameterWithAddress:EmbraceParametricEQParameterLMFQ] value] / qBefore,
                    pow(2.0, 1.0 / 6.0), 1e-3);

            // The context menu: where Flatten, Bypass and Calibrate live now
            NSEvent *rightClick = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                                     location:[editor convertPoint:NSMakePoint(NSMidX([editor bounds]), 40) toView:nil]
                                                modifierFlags:0 timestamp:0 windowNumber:[window windowNumber]
                                                      context:nil eventNumber:0 clickCount:1 pressure:1];
            NSMenu *menu = [editor menuForEvent:rightClick];
            NSMenuItem *bypassItem    = [menu itemWithTitle:@"Bypass"];
            NSMenuItem *flattenItem   = [menu itemWithTitle:@"Flatten all gains"];
            NSMenuItem *calibrateItem = [menu itemWithTitle:@"Calibrate to the room…"];
            ckTrue("the menu has Bypass, Flatten all gains and Calibrate to the room",
                   bypassItem && flattenItem && calibrateItem);

            if (bypassItem) [NSApp sendAction:[bypassItem action] to:[bypassItem target] from:bypassItem];
            ckTrue("its Bypass is the unit's bypass", [unit shouldBypassEffect]);
            [unit setShouldBypassEffect:NO];
            for (NSDate *until = [NSDate dateWithTimeIntervalSinceNow:2];
                 editorParams().bypass && [until timeIntervalSinceNow] > 0; )
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            ckTrue("...and follows it when the window's menu clears it", !editorParams().bypass);

            sSetValue(unit, EmbraceParametricEQParameterLMFGain, -4);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];

            // Drawing is where a bad frame or a nil colour shows up, and it is
            // the one thing a headless run can still exercise.  Both
            // appearances, because every colour here is a semantic one and the
            // only way to know they all resolve is to resolve them.
            //
            // The PNGs are written out rather than thrown away: looking at the
            // layout is otherwise the one part of this that cannot be checked
            // without a person, and a file is easier to come by than a running
            // app.
            NSString *directory = NSTemporaryDirectory();

            for (NSString *appearanceName in @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]) {
                [view setAppearance:[NSAppearance appearanceNamed:appearanceName]];

                NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:[view bounds]];

                char label[128];
                snprintf(label, sizeof(label), "draws in %s", [appearanceName UTF8String]);

                if (!rep) {
                    ckTrue(label, NO);
                    continue;
                }

                [view cacheDisplayInRect:[view bounds] toBitmapImageRep:rep];

                NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];

                NSString *path = [directory stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"paraeq-editor-%@.png", appearanceName]];

                BOOL wrote = [png writeToFile:path atomically:YES];
                ckTrue(label, wrote && [png length] > 0);

                if (wrote) printf("        %s\n", [path UTF8String]);
            }

            if (flattenItem) [NSApp sendAction:[flattenItem action] to:[flattenItem target] from:flattenItem];

            BOOL flat = YES;
            AUParameterAddress gains[] = {
                EmbraceParametricEQParameterLFGain,
                EmbraceParametricEQParameterLMFGain,
                EmbraceParametricEQParameterHMFGain,
                EmbraceParametricEQParameterHFGain,
                EmbraceParametricEQParameterOutputGain
            };

            for (int i = 0; i < 5; i++) {
                if (fabs([[[unit parameterTree] parameterWithAddress:gains[i]] value]) > 0.001) flat = NO;
            }

            ckTrue("Flatten all gains zeroes the gains", flat);

            ckClose("and the frequencies are left alone",
                    [[[unit parameterTree] parameterWithAddress:
                        EmbraceParametricEQParameterLMFFrequency] value], 1000, 0.001);

            [view removeFromSuperview];
        }

        printf("\n%s  (%d failures)\n", sFail ? "FAILED" : "all checks passed", sFail);
    }

    return sFail ? 1 : 0;
}
