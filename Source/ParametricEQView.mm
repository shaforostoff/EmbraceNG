// (c) 2026 EmbraceNG contributors
// MIT License (or) 1-clause BSD License

// Prefix.pch defines `auto` as __auto_type for the Objective-C sources.  This is
// Objective-C++, where libc++ needs `auto` to mean what C++ says it means.
#undef auto

#import "ParametricEQView.h"
#import "ParametricEQAudioUnit.h"
#import "ParametricEQEditorView.h"
#import "ParametricEQCalibrateWindow.h"

#import <AVFoundation/AVFoundation.h>

#include <cmath>


// Upstream's configuration view is 560 by 330 with a margin round the editor;
// a little wider here, where the window holds nothing else.  The editor sheds
// its readout strip and footer as it gets shorter, and the window is
// resizable, so this is only where it starts.
static const CGFloat sWidth  = 600;
static const CGFloat sHeight = 330;
static const CGFloat sMargin = 12;

static void *sBypassContext = &sBypassContext;


@interface ParametricEQView () <ParametricEQEditorHost, ParametricEQCalibrateHost>
@end


@implementation ParametricEQView {
    AUAudioUnit              *_audioUnit;
    AUParameterTree          *_parameterTree;
    AUParameterObserverToken  _observerToken;

    ParametricEQEditorView      *_editor;
    ParametricEQCalibrateWindow *_calibrateWindow;
}

@synthesize audioUnit = _audioUnit;


- (instancetype) initWithAudioUnit:(AUAudioUnit *)audioUnit
{
    if ((self = [super initWithFrame:NSMakeRect(0, 0, sWidth, sHeight)])) {
        _audioUnit     = audioUnit;
        _parameterTree = [audioUnit parameterTree];

        [self setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];

        _editor = [[ParametricEQEditorView alloc] initWithFrame:NSInsetRect([self bounds], sMargin, sMargin)
                                                         params:[self _paramsFromUnit]
                                                           host:self];
        [_editor setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
        [_editor setSampleRate:[self _sampleRate]];
        [self addSubview:_editor];

        // Catches everything that changes a value from outside this view: a
        // preset load, Restore Defaults, and a host automating a parameter.
        // Values this view sets carry the token as originator, so they do not
        // come back round.
        __weak ParametricEQView *weakSelf = self;

        _observerToken = [_parameterTree tokenByAddingParameterObserver:
            ^(AUParameterAddress address, AUValue value)
        {
            // Called on whatever thread set the value, the render thread
            // included, so nothing here may touch AppKit directly.
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf reloadData];
            });
        }];

        // The window's Bypass menu item, which sets the unit's bypass directly
        [_audioUnit addObserver:self forKeyPath:@"shouldBypassEffect" options:0 context:sBypassContext];
    }

    return self;
}


- (void) dealloc
{
    [_calibrateWindow shutdown];
    [_audioUnit removeObserver:self forKeyPath:@"shouldBypassEffect" context:sBypassContext];

    if (_observerToken) {
        [_parameterTree removeParameterObserver:_observerToken];
    }
}


- (void) observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    if (context != sBypassContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }

    __weak ParametricEQView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf reloadData];
    });
}


- (BOOL) isFlipped { return YES; }


// The editor paints only its own frame, so the margin round it needs a
// background of the same colour.
- (void) drawRect:(NSRect)dirtyRect
{
    [[NSColor windowBackgroundColor] set];
    NSRectFill(dirtyRect);
}


// The calibration window goes with the editor, as upstream's goes with its
// configuration view: it measures through this unit, and Apply lands here.
- (void) viewWillMoveToWindow:(NSWindow *)newWindow
{
    if (!newWindow) {
        [_calibrateWindow shutdown];
        _calibrateWindow = nil;
    }

    [super viewWillMoveToWindow:newWindow];
}


- (NSView *) editorView
{
    return _editor;
}


#pragma mark - Private Methods

- (paraeq::Params) _paramsFromUnit
{
    paraeq::Params params = EmbraceParametricEQParamsFromTree(_parameterTree);
    params.bypass = [_audioUnit shouldBypassEffect] ? true : false;
    return params;
}


// What the curve is drawn for: the rate the unit is running at, or the
// format's default before it has been given one.
- (double) _sampleRate
{
    AUAudioUnitBusArray *busses = [_audioUnit outputBusses];
    double rate = ([busses count] > 0) ? [[[busses objectAtIndexedSubscript:0] format] sampleRate] : 0;
    return (rate > 0) ? rate : 44100;
}


// Every change, from the editor or from Apply, goes out through here
- (void) _applyParams:(const paraeq::Params &)params
{
    EmbraceParametricEQSetTreeFromParams(_parameterTree, params, _observerToken);

    BOOL bypass = params.bypass ? YES : NO;
    if (bypass != [_audioUnit shouldBypassEffect]) {
        [_audioUnit setShouldBypassEffect:bypass];
    }
}


#pragma mark - ParametricEQEditorHost

- (void) editorParamsChanged:(const paraeq::Params &)params
{
    [self _applyParams:params];
}


- (BOOL) editorCanCalibrate
{
    return YES;
}


- (void) editorCalibrate
{
    [self calibrate:nil];
}


#pragma mark - ParametricEQCalibrateHost

- (void) calibrationApplyFrequency:(double)frequency q:(double)q gainDb:(double)gainDb
{
    [_editor flushPush];

    paraeq::Params params = [_editor currentParams];
    params.lmfFrequency = (float)frequency;
    params.lmfQ         = (float)q;
    params.lmfGain      = (float)gainDb;
    params.sanitize();

    [_editor takeParams:params];
    [self _applyParams:params];
}


#pragma mark - Public Methods

- (void) reloadData
{
    [_editor setSampleRate:[self _sampleRate]];
    [_editor takeParams:[self _paramsFromUnit]];
}


- (void) flatten
{
    [_editor flushPush];

    paraeq::Params params = [_editor currentParams];
    params.lfGain = params.lmfGain = params.hmfGain = params.hfGain = 0;
    params.outputGain = 0;

    [_editor takeParams:params];
    [self _applyParams:params];
}


- (IBAction) calibrate:(id)sender
{
    [_editor flushPush];

    if (!_calibrateWindow) {
        _calibrateWindow = [[ParametricEQCalibrateWindow alloc] initWithHost:self];
    }

    [_calibrateWindow showOver:[self window]];
}

@end
