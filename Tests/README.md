# Tests

## AUNBandEQ tests

`NBandEQTests.m` exercises Apple's parametric EQ (`kAudioUnitSubType_NBandEQ`),
which `Source/EffectAdditions.m` registers as `AppleParametricEQ`.

```bash
Tests/run-nbandeq-tests.sh          # full suite, three allocator configurations
Tests/run-nbandeq-tests.sh --quick  # skips the soak, format matrix and churn
```

The runner builds with `clang` directly -- there is no Xcode target -- and runs
the suite three times: plain, under libmalloc's scribble/guard-edge
diagnostics, and under Guard Malloc, which puts every allocation on its own
page so an out-of-bounds access inside AudioToolbox faults immediately instead
of quietly touching neighbouring heap.

## Results on macOS 14.8.8 (AUNBandEQ 1.6.0)

The render and parameter surfaces are clean. 232 assertions pass in every
configuration, including:

- a 46-second render soak with ~1.7M parameter writes racing the render thread
- ~3.4M band-count resizes performed *during* an active render
- all 16 bands active across 4 sample rates x 4 channel counts x 4 slice sizes
- 300 instantiate / configure / render / uninitialize / dispose cycles
- gain accuracy within 0.5 dB of the requested value

No heap canary was ever disturbed, no render call returned an error, and no
allocation overrun was detected under Guard Malloc.

Two behaviours worth recording, neither of them a defect:

- **`kAUNBandEQProperty_NumberOfBands` is settable while initialized**, though
  `AudioUnitProperties.h` says it "can only be set if the unit is
  uninitialized". The unit resizes correctly and survives being resized under a
  live render, but the header and the implementation disagree.
- **Gain parameters are not clamped.** `AudioUnitSetParameter` stores any finite
  value verbatim, so a gain past roughly ±20000 dB overflows `10^(dB/20)` and
  puts infinity in the stream. NaN and infinity are refused outright
  (`kAudioUnitErr_InvalidParameterValue`), and frequency, bandwidth, filter type
  and bypass never destabilise the filter at any value. This is arithmetic, not
  corruption. It is unreachable from the app's own UI, which clamps to the
  parameter's declared range.

## The one real finding: preset deserialization

`testFullStateRecordCountIsValidated` fails, and it should. The opaque `data`
blob inside an audio unit's `fullState` is laid out as:

```
[8-byte header][big-endian uint32 record count][count x 8-byte records]
```

Each record is a big-endian `float` value followed by a big-endian parameter ID.
For a default eight-band unit the count is 81 and the blob is 12 + 81*8 = 660
bytes.

**Nothing cross-checks that count against the blob's actual length.** A blob
declaring more records than it holds walks the parser off the end of the
allocation:

```
CoreAudio  movl 0x4(%rbx), %eax     <-- faults here
           bswapl %esi
           bswapl %eax
AudioToolboxCore  AudioUnitSetProperty          (kAudioUnitProperty_ClassInfo)
AudioToolboxCore  setStateAndNotify(CFDictionary, AUAudioUnitV2Bridge*, uint)
```

It is an out-of-bounds **read**, not a write, so it is a crash rather than an
exploitable corruption primitive. With the normal allocator it only faults once
the walk reaches an unmapped page -- a count of 65536 is silently tolerated
while 1048576 crashes. Under Guard Malloc even a blob truncated to 12 bytes
faults, which is what proves the read is genuinely out of bounds rather than
merely unlucky.

The format is CoreAudio's shared `ClassInfo` representation, not something
AUNBandEQ defines, so `testOtherAppleEffectsShareTheFormat` confirms the same
layout in AUGraphicEQ, AUParametricEQ, AUDynamicsProcessor, AUMultibandCompressor,
AUPeakLimiter, AULowpass, AUHighShelfFilter, AUDelay and AUMatrixReverb.
Feeding `count = 0xFFFFFFFF` crashes AUGraphicEQ, AUDynamicsProcessor,
AUMultibandCompressor and AUPeakLimiter as well.

### Why this matters here

`Source/Effect.m:106` deserializes a property list straight out of a saved set
list and hands it to `-setFullState:` without validation:

```objc
NSDictionary *fullState = [NSPropertyListSerialization propertyListWithData:info ...];
if (fullState) [_audioUnit setFullState:fullState];
```

A truncated or corrupted set list file therefore crashes the app on load, for
any Apple effect, with no way for the user to recover the rest of the file.
These cases are reported as `XFAIL`, not `FAIL`: they document Apple's defect
and will start passing the day it is fixed, but they do not fail the suite,
because the app now screens the blob itself.

## The workaround

`Source/AudioUnitStateValidation.m` validates the blob before it reaches the
audio unit: `data`, if present, must be `NSData`, at least 12 bytes long, and
`12 + count * 8` must equal its length exactly. Non-Apple units are passed
through untouched, since their state is opaque and guessing at the format would
throw away valid presets.

`Source/Effect.m` routes all four of its `-setFullState:` call sites through
`-_applyFullState:toAudioUnit:`, which applies the check and, on rejection, logs
and leaves the unit at its current values:

- the bundled `.aupreset` loaded at construction
- the state stored in a saved set list (`-initWithStateDictionary:`)
- `-loadAudioPresetAtFileURL:`, which takes any file the user picks
- the temporary unit inside `-_setFullState:`

A set list with a malformed effect state now keeps the effect in the chain at
its defaults rather than dropping it, so the signal path does not change shape
underneath the user mid-set.

`testStateValidatorHoldsUnderFuzzing` pins the guarantee that matters, and it is
deliberately one-directional: **anything the validator accepts must not crash.**
Across 250 fuzzed presets it accepts ~181 and none of them crash, in all three
allocator configurations. Of the ~69 it rejects, roughly a third would in fact
have been harmless -- an acceptable trade, since those blobs are corrupt either
way and the cost of being wrong in the other direction is a crash on stage.

---

# AUNBandEQ editor tests

`NBandEQViewTests.m` covers what the headless suite cannot: Apple's *editor*,
`AUNBandEQView`, which `EditSystemEffectController` embeds whenever the user
opens the Parametric EQ window.

```bash
Tests/run-nbandeq-view-tests.sh
```

These need a window server session -- they load the view, host it in an
offscreen window and really draw it -- so they will not run over a plain SSH
login. Each case runs in its own exec'd child, because two of them are known
Apple crashes and would otherwise take the whole run down. `fork` without
`exec` is not usable here: AppKit cannot be used in a forked child, and a bare
fork produces convincing-looking crashes that have nothing to do with the EQ.

## Results on macOS 14.8.8

Fine: parameter edits under a live editor, out-of-range and non-finite values,
200 preset loads with the window open, and audio rendering (4M+ slices) while
the editor is driven. Two crashes, both reachable from the app's UI, both now
mitigated:

### 1. Band count changing under a live editor

Three or four changes are enough. AppKit traps on a rect computed by
`-[CAAppleEQGraphView updateGraphFrame]` via `-[CAFilterControl update]`, from
controls the band-count change has already invalidated. A single change is
always safe; only repetition crashes. Ordinary parameter editing never does.

The obvious repair -- rebuild the editor after the change -- does not work: an
audio unit hands out its view controller once, and a second
`-requestViewControllerWithCompletionHandler:` never completes.

**Mitigation:** `EmbraceAudioUnitFullStateByPreservingBandCount()` holds the
band count at whatever the unit already has, so a preset cannot move it.
`Effect.m` applies this to every state it installs. This costs nothing in
practice: the app never varies the count, and AUNBandEQ exposes all its bands
regardless, leaving unused ones bypassed. Verified at 200 preset loads.

Reachable from **Load Preset…**, a recent preset in the same menu, and
**Restore Default Values**
([EditEffectController.m:265](../Source/EditEffectController.m:265) and
[:332](../Source/EditEffectController.m:332)) with the EQ window open.

### 2. Closing the editor window while releasing the audio unit

Closing the window tears down the backing layer that CoreAudioKit still has a
deferred update queued against; releasing the unit removes what would otherwise
keep it alive. **Either alone is survivable -- together they crash.** That
combination is exactly what `-closeEditControllerForEffect:` did: `[controller
close]`, followed immediately by the caller releasing the effect.

**Mitigation:** order the window out instead of closing it, which leaves the
layer intact for the pending update to land on. Verified over 12 cycles.

Reachable by selecting the Parametric EQ in the Effects window and deleting it
while its editor is open ([EffectsController.m:324](../Source/EffectsController.m:324)).

## What these tests do not cover

No synthesized mouse input. Dragging band handles on the curve runs AppKit
tracking loops, which are difficult to drive deterministically from a test and
easy to hang. If a corruption bug lives in the drag handling specifically,
nothing here would find it.

---

# Synthesized mouse tests

`NBandEQMouseTests.m` posts real `NSEvent`s and dispatches them, so the code
under test is the editor's own mouse handling rather than the audio unit's API.

```bash
Tests/run-nbandeq-mouse-tests.sh
```

The obvious failure mode for a suite like this is passing by doing nothing, so
every interaction is measured against the parameter tree and the band count: an
interaction that changes neither is not counted as exercised, and
`testControlsRespond` fails outright if nothing in the editor reacts.

Mechanically: drag and mouse-up events are posted *before* the mouse-down that
starts a control's tracking loop, because the loop pulls from the same queue,
and the queue is drained between interactions so one cannot poison the next.
Each group runs in an exec'd child under `alarm(90)`, so a wedged tracking loop
is reported as a watchdog kill instead of hanging the run.

`NSPopUpButton` is excluded everywhere. It is an `NSButton` subclass, so a naive
button sweep picks up the per-band filter-type popups, and clicking one opens a
modal menu loop that a synthetic event stream has no way out of -- it wedges
until the watchdog fires.

## What is covered

Slider drags, 391 random drags across and beyond the editor's bounds, and 60
clicks against ~32k rendered audio slices. Parameters stay finite throughout,
the unit stays coherent, and audio never goes non-finite.

## What is not covered, and why

**Dragging band handles on the response curve.** `AUAdvancedEQGraphView`
declines `mouseDown:` -- it returns in 0.0000s, and a 4px-resolution sweep of
the whole curve finds no grabbable point -- unless its window is key. A session
that will not grant key status makes this untestable: `makeKeyWindow`,
`activateIgnoringOtherApps:`, a `canBecomeKeyWindow` override and wrapping the
binary in a `.app` bundle all leave `isKeyWindow` false.

The test detects this and **skips loudly rather than passing**. A plain
`NSSlider` in the same view moves under the identical technique, which is what
establishes that the harness works and the graph view is genuinely gating on
key status. Re-run from a normal GUI login to cover it.

**The editor's own band-count controls.** The ten plain buttons are the add and
remove-band controls: a `+`/`-` pair in the header and a `-` per visible band
row. Neither a synthetic click nor `-performClick:` moves a parameter or the
band count, so their actions are not reachable from this harness and the suite
reports `0 of 10`.

This matters for how the band-count crash is scoped. If those buttons did change
the count, a user could reach that crash by clicking `+`/`-` a few times, and
`EmbraceAudioUnitFullStateByPreservingBandCount()` would not help -- it only
guards state the app installs. **That was not demonstrated**, so the crash
remains scoped to the preset path. It is worth re-checking on a machine where
the editor's controls do respond.

## An unguarded accessor, noted but not filed

Clicking a control inside one of the eight hidden band rows reaches
`-[CAAppleEQGraphView controlAtIndex:]` with an index past the end of its
control array and throws `NSRangeException: index 8 beyond bounds [0 .. 7]`.

A real mouse cannot click a hidden row, so this is not a user-reachable crash
and the app needs no mitigation for it. It is recorded because the accessor is
unguarded: anything else that reaches it with a stale index -- a band count that
moved, say -- throws the same way. `IsReachableByMouse()` keeps the suite to
controls a mouse could actually hit.


## Parametric EQ core

`ParaEQCoreTests.cpp` checks `Source/paraeq_core.{h,cpp}`, the portable core
behind the app's own Parametric Equalizer. Framework-free and headless, because
the core is: it is meant to go upstream beside declick and dehum, so anything it
needed from AudioToolbox would belong in the wrapper instead.

```bash
Tests/run-paraeq-core-tests.sh   # -O2 as shipped, then -O0 with asan + ubsan
```

50 checks. The interesting ones:

- **measured vs predicted.** Sines are run through a real `Channel` and the gain
  it actually applies is compared against `magnitudeDb()`, within 0.06 dB at
  nine frequencies. This is what keeps the curve a host draws honest: without
  it, both sides could agree on the same wrong formula.
- **cookbook sections land where the formulas say.** Peaking gain at its centre,
  shelf gain at DC and Nyquist, half gain at the shelf corner, -3.01 dB at the
  high-pass corner at both 12 and 24 dB/oct, and -12.30 / -24.10 dB an octave
  below it, which is what makes the two-stage version Butterworth rather than
  merely fourth order.
- **interpolated coefficients stay inside the stability triangle.** 49 pairs of
  the most distant settings the controls allow, 1001 interpolants each. The
  glide's safety is an argument rather than a measurement -- the stable region
  is convex, so a straight line between two stable settings cannot leave it --
  and this pins the argument to the code.
- **the drawing path agrees with `magnitudeDb`.** `curveTrig()` / `curveDb()`
  reach the same curve a point at a time by a cheaper route -- one shared trig
  table, and one logarithm of the product of six magnitudes rather than six
  logarithms -- so they are checked against it at 601 points of a sweep that
  runs past Nyquist at both ends, for the whole cascade and for each section on
  its own. Agreement is within 2e-3 dB, which is the float output against double
  arithmetic on a curve reaching -100 dB. The table is also checked to survive a
  control move, since the whole design rests on it depending on nothing a knob
  can change.

One finding came out of writing them. The glide originally stepped the
coefficients once per 32-sample sub-block, and *that is audible*: a jump in `b0`
puts `b0*x` straight into the output, so each boundary left a step about 35 dB
below the signal, which the second difference of the output shows as 2.2e-2
against the 4.1e-4 the tone itself carries. Stepping every sample instead brings
it to 4.6e-4 -- the tone's own curvature -- and costs nothing in the state a
settled equaliser is in for all but 300 ms after a knob stops moving.

The core and the last six checks came back from the foobar2000 port
(`foo_dsp_paraeq`), which is where `paraeq_core.{h,cpp}` is now developed; the
copy under `Source/` is byte-identical to the one there and should be synced in
that direction.

`ParametricEQView.mm` draws with that path: `-_prepareCurveTableForPlot:rate:`
holds a trig table against the plot geometry and the sample rate, and each
redraw is one `curveDb()` over it. Nothing here covers the swap -- the curve the
view builds is internal to `drawRect:` and there is nothing to assert on -- so
it was checked instead by transcribing both loops into a plain C++ program and
comparing them point for point: identical counts and x coordinates at every
plot width tried, including a fractional one, with y agreeing to 2.6e-6 points.
The one deliberate difference is above Nyquist, where `curveTrig()` holds its
last real point and `magnitudeDb()` drew the mirrored response instead; that
region is only reachable below a 40 kHz stream, since the plot stops at 20 kHz.


## Parametric EQ audio unit

`ParametricEQUnitTests.mm` checks the Apple side of the same effect -- the
wiring, which is where this kind of thing actually breaks.

```bash
Tests/run-paraeq-unit-tests.sh   # needs a window server session; it draws the editor
```

47 checks. The 46 that predate the band renaming all pass on macOS 14.8.8;
the forty-seventh measures the section titles against the sections they are
centred in, and was written on Windows alongside the renaming, so it has not
been run. It is the check the renaming needs: the titles are clipped rather
than shrunk, and BRILLIANCE is four times the width of HMF.

- **registration and discovery.** The unit registers under
  `Embrace: EmbraceParametricEQ`, `EffectType.allEffectTypes` finds it, and the
  name it reports is `EmbraceParametricEQ` -- which is what a saved set list
  stores, so a rename here silently drops effects out of saved chains. Apple's
  is checked at the same time, still present under `AppleParametricEQ` and
  showing as "Parametric Equalizer (Apple)".
- **rendered vs drawn.** Sines go through the unit's own
  `AUInternalRenderBlock`, pulled from an upstream block the way Embrace's graph
  does it, and the gain measured is compared against the curve the editor draws
  from `paraeq::magnitudeDb`. Nine frequencies, agreeing to within 0.003 dB.
- **control writes racing the render thread.** ~700k parameter writes from
  another queue across 60 render passes. This is the claim that `update()` may
  run on the render thread: it reads fifteen relaxed atomics, designs
  coefficients and calls `retune()`, which allocates nothing and cannot fail.
  Nothing went non-finite, no render returned an error, and putting the controls
  back leaves it flat again.
- **no band count to corrupt.** The layout is fixed, so no address past the
  fifteenth resolves and the `AUNBandEQView` trap has no analogue here. That,
  rather than a mitigation, is what this unit exists for.
- **the editor.** Builds, has exactly fifteen driveable controls -- one per
  parameter -- tracks its parameters after a change, offers Flatten where it can
  actually be reached, fits every segment label in its segment and every section
  title in its section, and draws in both appearances. The PNGs are written to `$TMPDIR` and the paths printed, because
  looking at the layout is otherwise the one part that needs a person.

Two defects came out of writing them, both invisible until the editor was
rendered to a file. The filter section was one column wide with a three-segment
slope switch, which gave each segment 17 points and drew a row of blank buttons;
there is now a check that every segment label fits in its segment. And the view
painted no background of its own, relying on the window behind it -- which works
in the app and fails anywhere else, because every colour in the view is a
semantic one and white-in-dark-mode text on an unpainted view is invisible.


---

# Recent presets in the effect menu

`PresetMenuTests.m` covers the list of recently used presets each effect
editor's "..." menu shows under **Save Preset…**.

```bash
Tests/run-preset-menu-tests.sh   # needs a window server session; it opens menus
```

35 checks, all passing on macOS 14.8.8. It loads the two real nibs --
`EditSystemEffectWindow` and `EditGraphicEQEffectWindow` -- with stand-in
`EditEffectController` subclasses as File's Owner, so it stays clear of
CoreAudioKit and the window resizing dance while still exercising the
connection the feature added. A nib sets its outlets with `-setValue:forKey:`,
which throws for a key the owner does not have, so loading one at all is what
proves `actionsMenu` resolves. `Could not find image named 'FlattenTemplate'`
on the way past is expected: the asset catalog is not in the harness's bundle.

What the checks pin down:

- **entries land between `Save Preset…` and the separator the xib already has
  there**, so the menu keeps the shape Interface Builder gives it, and a rebuild
  removes only the items it added last time. Menu shapes are compared as whole
  arrays of titles, separators included, which is what catches an item inserted
  one place off.
- **most-recent-first, capped at seven, no duplicates.** Nine presets are
  minted and loaded; seven remain, newest first. Loading one again moves it to
  the front instead of listing it twice.
- **kept apart per effect type.** An `.aupreset` only means anything to the unit
  that wrote it, so the list is keyed on `EffectType.fullName`. A second effect
  does not inherit the first's presets, and a second window onto the *same* type
  shows what the first has been loading.
- **a preset the effect refuses is not remembered.** `-loadAudioPresetAtFileURL:`
  now reports whether the state was actually installed, which is what keeps a
  blob the validator rejects -- or a file that is not a preset at all -- out of
  the list and off the menu.
- **a preset whose file has gone stays in the list but off the menu**, so an
  unmounted volume hides its presets rather than forgetting them.

## Only opening a menu updates it

The one thing worth recording. `-[NSMenu update]` does **not** call
`menuNeedsUpdate:`, and neither does `-performKeyEquivalent:` or
`-numberOfItems`; only a real tracking session does. A test built on `-update`
would have passed against a menu that never refreshed, which is exactly the bug
this feature could have shipped with.

So these checks open the toolbar's `NSPopUpButton` for real, with an Escape
queued through `-[NSApplication postEvent:atStart:]` first -- the modal tracking
session pulls from the same event queue and cancels immediately. `alarm(90)`
guards the run, so a tracking loop that ever stops taking the hint is reported
as a watchdog kill rather than hanging.

The harness writes to a defaults domain named after its own executable, not the
app's, and clears it on the way out; it asserts both.

---

# Tempo and rhythm

`BPMAnalyzerTests.mm` covers `Source/BPMAnalyzer`, the shell around the
vendored `bpmcore` that the worker runs over every track it decodes.

```bash
Tests/run-bpm-analyzer-tests.sh   # headless; writes two WAVs into $TMPDIR
```

50 checks, all passing on macOS 14.8.8. `bpmcore` has its own suite upstream
and is not re-tested here -- what is tested is everything between a file on
disk and an answer, which is the part this project owns.

The two that matter most go through a real file. A synthetic
`AudioBufferList` can be fed to the analyzer all day without proving the layout
is right, because both channels of a test signal are usually the same signal: a
downmix that reads one buffer twice looks perfectly correct. So the suite writes
a WAV whose left channel carries the clicks and whose right is silent, decodes
it with the same `HugAudioFile` the worker uses, and runs the worker's own loop
over it. That is what pins the non-interleaved float32 layout, the short final
buffer, and the frame count `ExtAudioFile` writes back.

The rest: 120 BPM recovered to within 0.7 BPM; the same answer whatever size
the reads happen to be, duplicated to stereo, or with one channel silent; 96 BPM
at 48kHz, which is the resampler path every modern file takes, since 48kHz is
not the rate the model was fitted at times a power of two; silence, half a
second of audio and no audio at all all reporting `Unknown` rather than a
guess; and every entry point surviving a null analyzer, which is what the worker
holds if `BPMAnalyzerCreate` ever fails.

**The length the worker passes** sizes the buffer and must do nothing else, so
each rate is measured four times over: told the exact length, told nothing,
told one frame, and told `SIZE_MAX`. All four have to agree to the last bit on
both the tempo and how much audio was collected. Both rates are there because
they buffer differently -- 44.1kHz is the model rate times a power of two and is
kept as it is, while 48kHz is resampled down first, so the reserve is in samples
at whichever rate that turned out to be.

Two checks are guards rather than measurements, and both exist because this
analysis rides on a decode the app already performs while the DJ waits for a
track to become playable. It has to disappear into that. Three minutes of stereo
takes **0.21s**, about 840x realtime, against a cap of one second. That figure
is worth reading off an idle machine: a build running alongside it moves it to
0.4s, which is still comfortably inside the cap but is measuring the machine
rather than the analysis.

The other reads `ru_maxrss` around a six minute side analysed twice, once told
its length and once not: not being told costs **61MB** more. Six minutes is the
shortest track that shows anything, because the fallback reserve is four
minutes and the unused part of it is pages nothing ever touches. `ru_maxrss`
only ever climbs, which is why the cheap case runs first -- the expensive one
can then only show as a rise -- and why this section runs before the rest of the
suite. The assertion is loose (20MB) and the printed absolutes include the
harness's own copies of the test signal; the difference is the part that is the
analyzer's.

**The worker's gate** is the last section, and it drives the real `Worker` class
rather than a transcription of it -- the protocol is what crosses the process
boundary, not the class, so the suite instantiates it in its own process and
calls it directly. (`WorkerService.m` carries the XPC service's `main()`, which
the runner renames at the preprocessor; `main` appears in that file exactly once
and the suite reaches past the listener anyway.)

What it pins is that a scan told to measure comes back with a tempo and a rhythm
beside the overview, and a scan told not to comes back with the overview and the
loudness and *neither* tempo key -- not `Unknown`. That distinction is the whole
of it: the app cannot tell an `Unknown` that was never looked for from one that
was, so writing it would mark the track answered for good, and turning the BPM
column back on would never bring it back.

The rest of that section is the repeat rule, which is what makes the column a
switch rather than a one-way door. Asking for no more than was already done is
refused silently, as it always was. Asking for the tempo after a scan that
skipped it runs the decode again -- without that, a track scanned while the
column was off could never be measured for the rest of the session. Having
measured, both phrasings of the question are refused. A cancelled track is not
scanned whatever it is asked for.

`testDirectFeed` also asserts that the rhythm name is one of the six
`DanceRhythm.m` maps. That is one end of a contract with no compiler behind it
-- the names cross a process boundary and a state file as strings -- and
`CortinaTests` holds the other.

---

# Cortina switching

`CortinaTests.m` covers the rest of it: how a track's rhythm is read, how the
preset named `cortina` is found, and what `CortinaEffects` does with the two
answers.

```bash
Tests/run-cortina-tests.sh   # headless; instantiates audio units, renders nothing
```

101 checks, all passing on macOS 14.8.8.

**Reading a genre tag** is a table of what collections really hold, and the
compound tags are why it is a table. "Tango Vals" is a vals and "Tango Milonga"
is a milonga; reading either as a tango would be right about the family and
wrong about the dance, so the narrower word wins. Accents, case, separators and
`Neotango` are all folded through. Nothing in the second half of the table --
Rock, Swing, Latin, Instrumental, Jazz Vocal -- may read as anything danceable.

`Waltz` is in that second half deliberately. A Strauss waltz is a cortina at a
milonga, and treating the English spelling as a vals would take the cortina
settings off exactly the track they were meant for.

**Reading a measurement** is exact where the tag is fuzzy, because both ends of
it are ours: the five names are `bpmcore`'s `rhythm_name()` and the sixth is
`BPMAnalyzerRhythmUnknown`. A name outside the set means `bpmcore` changed
underneath us, and reads as `Unknown` rather than being guessed at.

**Whether to measure at all** is the same subject read from the other end, and
`GetWantsTempoMeasurement` is tested here because this is where the rest of that
subject lives. One decode produces two answers and they are read by different
parts of the app, so the checks are a table over every combination of the three
things that can close them: the BPM column, a BPM tag, a genre tag.

The column governs the BPM half alone, and the last two rows of that table are
why it is worth a table. Hidden, a genre-tagged track is left alone -- there is
nowhere for a tempo to appear and the genre already says what the effects need
-- and an untagged one is measured anyway, because the effects switching has
nothing else to go on and goes on switching whatever the track list shows. A
genre naming no dance closes the rhythm half just the same: the `Rock` case
again, from the other side.

The edges are all "is this really an answer": nil and an empty string are both
no genre, a zero BPM is no tag, and a rhythm of `Unknown` *is* a measurement.
That last one is what stops a track that cannot be measured from being decoded
again on every launch, and it is the reason the worker omits the key rather
than writing `Unknown` when it was never asked to look.

**The rule** -- tag first, measurement second -- has one case that is easy to
get wrong, and it has a check of its own. A tag reading "Rock" names none of the
four, and *that is an answer*. Falling through to the measurement there would
put the tango settings back on a cortina that `bpmcore` happened to call a
tango.

There is also a check that an untagged candombe is danced. `bpmcore` has no
candombe class and does not need one: candombes classify as milonga, which
upstream chose for the tempo -- the milonga prior is what puts their BPM on the
level they are tapped at -- and which happens to be exactly right here too.

**The switch** runs against real `AUAudioUnit`s and real preset files, and
measures a parameter after every step rather than trusting that a load
happened, so a `-setFullState:` that quietly does nothing fails the suite. Four
of these are the ones worth having:

- **a second cortina in a row changes nothing.** Saving again on the second
  would overwrite the held settings with the cortina preset, and the tanda
  would never come back.
- **what would be written to disk is the DJ's setting**, measured by loading
  `-persistentAudioPresetForEffect:` into a fresh effect and reading its
  parameter. Without this, quitting during a cortina persists the cortina
  preset as the chain and the tanda settings are gone for good.
- **a track we cannot identify is left alone.** The two ways to be wrong are
  not equal.
- **an effect deleted from the chain mid-cortina is forgotten**, rather than
  leaving a held state claiming a switch that no longer exists.

`CortinaEffects` is handed a stand-in for `Track`. It asks a track exactly one
question, and building a real one drags in the app delegate, the worker
connection and the on-disk state directory to answer it; the rule that answers
it is `GetDanceRhythm()`, tested directly a few checks earlier.

## One thing the suite found about itself

The first run reported two failures that were the harness's own. Both phases
wrote `cortina.aupreset` into one directory, so the second phase's file landed
where the first had registered it *for a different effect type*, and a preset
saved from `AULowpass` was loaded onto `AUDynamicsProcessor`.

That cannot happen in the app -- the recent list is keyed on
`EffectType.fullName`, so a cortina preset is only ever looked up for the type
that saved it -- but it is worth recording that nothing stops it if it ever
does. `EmbraceAudioUnitFullStateIsWellFormed` validates the blob's shape and
deliberately not its provenance, so a state from the wrong unit is installed
rather than refused. That is pre-existing and reachable from **Load Preset…**
already. Each phase now gets its own directory and its own list.

---

# Pasteboard tests

`PasteboardTests.m` covers `com.foobar2000.location`, the only thing foobar2000
writes on Cmd+C.

```bash
Tests/run-pasteboard-tests.sh   # headless; writes small files into $TMPDIR
```

13 checks, all passing on macOS 14.8.8.

A track on the startup disk is `file://` and its path. One on any other volume is
`mac-volume://`, an ID and the path within that volume, as captured from
foobar2000 2.26.5 on macOS 15; Paste used to do nothing with those. The paths are
not escaped, so a name with `#` or `?` in it was cut off when read as a URL.

---

# Tag parsers

`MetadataParserTests.m` covers the two places `MetadataParser` walks raw bytes
out of a file: the AIFF chunk walk that finds an embedded ID3 tag, and the
ID3v2 frame walk that cuts padding off a tag before AVFoundation reads it.

```bash
Tests/run-metadata-parser-tests.sh   # headless; writes small files into $TMPDIR
```

22 checks, all passing on macOS 14.8.8.

Each walk gets a tag that should read -- title, BPM and the composer from
`TCOM`, with and without padding, in ID3v2.3 and 2.4 -- and damaged files that
must return: a frame or a tag claiming more bytes than exist, and AIFF chunk
sizes with the top bit set. Every parse runs on its own thread with a ten
second limit, because the failure that mattered was a hang: a chunk size of
`0xFFFFFFF8` walked back onto its own header forever, on the worker's one
metadata queue. Against the parser from before that fix, that check fails. An
ID3v2.3 frame size of `0xFFFFFFF6` did the same in the frame walk.

---

# Playback tests

`PlaybackTests.mm` covers what a set depends on between one track and the next.

```bash
Tests/run-playback-tests.sh   # headless; writes small files into $TMPDIR
```

9 checks, all passing on macOS 14.8.8.

**Declick's read-ahead.** Thirty tracks are started through the real unit, and
the lead it reports has to be the same at the last as at the first, and equal to
what was pulled for that track and not yet emitted. The engine used to work it
out by counting pulls against renders, which grew by about a quarter of a second
at every track start; from the fourth track on, the end of each was cut off.

**Damaged files.** `HugAudioSource` loads a FLAC cut at 70%, whose header still
promises all of it, and has to finish where the audio does; it used to play
silence for the rest. An AAC file with zeroes in the middle has to report a read
error, because that is what stops the engine and tells the Player to move on.

What the Player itself does next is not covered: it needs the app and an output
device.
