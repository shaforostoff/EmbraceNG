// (c) 2026 EmbraceNG contributors
// MIT License (or) 1-clause BSD License
//
// What the Parametric EQ's room calibration window needs of its host.
//
// The window (calibrate_window_mac.*), its worker (calibrate_worker.h) and the
// captures are airwindows-foobar2000's foo_dsp_paraeq files, copied as they
// are; this file is Embrace's own, as foobar2000 and the ParaEQ Audio Unit
// have one each.  womic_decoder_au.cpp, the Audio Unit's AudioToolbox Opus
// decoder, came from Embrace in the first place.
//
// Objective-C++: only calibrate_window_mac.mm and ParametricEQView.mm get here.

#ifndef EMBRACE_PARAEQ_CALIBRATE_HOST_H
#define EMBRACE_PARAEQ_CALIBRATE_HOST_H

// Prefix.pch defines `auto` as __auto_type for the Objective-C sources.  This is
// Objective-C++, where libc++ needs `auto` to mean what C++ says it means.
#undef auto

#import <Cocoa/Cocoa.h>

#include <string>

#define FooDspParaEQCalibrateHost   ParametricEQCalibrateHost
#define FooDspParaEQCalibrateWindow ParametricEQCalibrateWindow
#define FooDspParaEQCalibratePlot   ParametricEQCalibratePlot

namespace paraeq_calib {

//! Who the texts are about, in UTF-8.
inline std::string host_name() { return "Embrace"; }

//! Where the equaliser has to be for its output to arrive.
static const char kWhereToInsert[] = "in the effects chain";

//! The microphone last used, so that it is preselected next time: a device's
//! UID, or for a phone found on the network kPhoneId and its address, which
//! is looked for again when the window opens.
inline std::string remembered_device()
{
    NSString * s = [[NSUserDefaults standardUserDefaults] stringForKey:@"ParametricEQCalibrationDevice"];
    return s ? std::string([s UTF8String]) : std::string();
}

inline void remember_device(const std::string & id)
{
    [[NSUserDefaults standardUserDefaults] setObject:@(id.c_str()) forKey:@"ParametricEQCalibrationDevice"];
}

//! Whether the noise in the room is left out, see Analyzer::setSeparate().
inline bool remembered_ignore_noise()
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"ParametricEQCalibrationIgnoreNoise"];
}

inline void remember_ignore_noise(bool on)
{
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"ParametricEQCalibrationIgnoreNoise"];
}

//! Embrace's output buffer is a render or two, not foobar2000's seconds: the
//! shortest history, and any delay may match.  What runs ahead of the speakers
//! is declick's read-ahead, well under a second.
inline double output_buffer_sec() { return 0.0; }

} // namespace paraeq_calib

#endif // EMBRACE_PARAEQ_CALIBRATE_HOST_H
