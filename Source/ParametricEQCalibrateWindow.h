// (c) 2026 EmbraceNG contributors
// MIT License (or) 1-clause BSD License
//
// Room calibration for the Parametric EQ's Reverb Cut band, from
// airwindows-foobar2000's foo_dsp_paraeq: music plays through the EQ, a
// microphone - a USB one, or a phone streaming through a virtual input device
// - is carried slowly through the room for a minute or two, and the two are
// compared.  The room's main resonance comes back as a Reverb Cut frequency,
// Q and gain.  See paraeq_calibrate.h for what is measured and why.
//
// A window of its own rather than a sheet, so the curve stays in view while
// the suggestion is applied; the EQ's editor closes it when it goes.

#import <Cocoa/Cocoa.h>

// Where Apply goes.
@protocol ParametricEQCalibrateHost <NSObject>
- (void) calibrationApplyFrequency:(double)frequency q:(double)q gainDb:(double)gainDb;
@end


@interface ParametricEQCalibrateWindow : NSWindowController <NSWindowDelegate>

- (instancetype) initWithHost:(id<ParametricEQCalibrateHost>)host;

// Shows it, over `parent` the first time.  The output tap opens with it.
- (void) showOver:(NSWindow *)parent;

// Stops the measurement, closes the tap and the window.
- (void) shutdown;

@end
