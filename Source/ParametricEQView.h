// (c) 2026 EmbraceNG contributors
// MIT License (or) 1-clause BSD License

#import <Cocoa/Cocoa.h>

@class AUAudioUnit;


// The editor for ParametricEQAudioUnit: upstream's curve editor
// (ParametricEQEditorView, from airwindows-foobar2000) and what it needs from
// Embrace.  The editor works in the core's own parameters and says nothing
// about where they live; this view is the host that puts them on the unit's
// parameter tree, takes them back off it when a preset load, Restore Defaults
// or automation moves them, and opens the room measurement.
//
// The bands are read left to right as low cut, bass, reverb cut, brilliance,
// hiss cut and output, named for the job rather than for the console.  The
// shorthand a strip would have used, HP LF LMF HMF HF, survives in the
// parameter identifiers, which is where it has to stay.
//
// Bypass in the editor's footer and menu is the effect's own bypass, the one
// the window's Bypass menu item toggles, so the two cannot disagree.
//
@interface ParametricEQView : NSView

- (instancetype) initWithAudioUnit:(AUAudioUnit *)audioUnit;

// Picks the values back up after something outside the view changed them.  Not
// normally needed -- a parameter observer catches preset loads and Restore
// Defaults on its own -- but harmless, and the editor protocol allows for it.
- (void) reloadData;

// Every gain and the output trim to 0 dB, leaving frequencies and Q where they
// are: the editor's Flatten, for callers outside it.
- (void) flatten;

// Opens the room measurement for the Reverb Cut band.  See
// ParametricEQCalibrateWindow.h.
- (IBAction) calibrate:(id)sender;

@property (nonatomic, readonly) AUAudioUnit *audioUnit;

// The curve editor itself, for tests.
@property (nonatomic, readonly) NSView *editorView;

@end
