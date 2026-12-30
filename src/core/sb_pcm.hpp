/*
 * TTCustomMod - SponsorBlock C++17 Core (In-Memory PCM Preprocessor)
 * Pure memory-to-memory downmix & anti-aliased resampling to mono 16-bit 8000 Hz PCM.
 * Zero file I/O and zero platform dependencies (reused directly by iOS AVAssetReader and PC CLI).
 */
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace sb {

// Converts interleaved int16 PCM (arbitrary sample rate & channel count) to mono 16-bit 8000 Hz PCM.
// When sampleRate == 8000 and channels == 1, copies directly without distortion.
std::vector<int16_t> convertToMono8k(const int16_t* interleaved,
                                     size_t frameCount,
                                     int32_t sampleRate,
                                     int32_t channels);

// Converts interleaved float PCM in [-1.0, 1.0] to mono 16-bit 8000 Hz PCM.
std::vector<int16_t> convertToMono8k(const float* interleaved,
                                     size_t frameCount,
                                     int32_t sampleRate,
                                     int32_t channels);

} // namespace sb
