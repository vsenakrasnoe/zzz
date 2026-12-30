/*
 * TTCustomMod - SponsorBlock C++17 Core (Landmarks)
 * Bit-exact port of io.github.midtano.tiktoksponsorblock.Landmarks & Segment.cut
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma once

#include "sb_types.hpp"

#include <cstddef>
#include <cstdint>

namespace sb {

// Computes audio landmarks from mono 16-bit PCM at 8000 Hz.
Print computeLandmarks(const int16_t* pcm, size_t length);

} // namespace sb
