// (c) 2027 EmbraceNG contributors
// MIT License (or) 1-clause BSD License
//
// The Opus decoder womic_capture.h is handed: AudioToolbox's, where upstream
// (foo_dsp_paraeq/womic_decoder.cpp) uses foobar2000's.  WO Mic sends 48 kHz
// mono, one packet of 20 ms at a time.

#ifndef PARAMETRIC_EQ_OPUS_DECODER_H
#define PARAMETRIC_EQ_OPUS_DECODER_H

#include "womic_capture.h"

//! A new decoder, or an empty function with the reason in `error`.
womic_capture::Capture::Decode ParametricEQOpusDecoder(std::wstring & error);

#endif
