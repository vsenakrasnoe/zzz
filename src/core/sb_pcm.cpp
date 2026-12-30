/*
 * TTCustomMod - SponsorBlock C++17 Core (In-Memory PCM Preprocessor)
 * Pure memory-to-memory downmix & anti-aliased resampling to mono 16-bit 8000 Hz PCM.
 */
#include "sb_pcm.hpp"
#include "sb_types.hpp"

#include <algorithm>
#include <cmath>

namespace sb {

namespace {

constexpr double kPi = 3.14159265358979323846;

inline int16_t clampInt16(double v) {
    if (v >= 32767.0) return 32767;
    if (v <= -32768.0) return -32768;
    return static_cast<int16_t>(std::lrint(v));
}

// Resamples mono float buffer (in int16 amplitude domain [-32768, 32767]) to kSampleRate (8000 Hz).
// Uses windowed-sinc anti-aliasing filter when downsampling (cutoff ~3.7 kHz < Nyquist 4 kHz),
// and linear interpolation when upsampling.
std::vector<int16_t> resampleMonoTo8k(const std::vector<float>& mono, int32_t srcRate) {
    if (mono.empty() || srcRate <= 0) return {};

    if (srcRate == kSampleRate) {
        std::vector<int16_t> out(mono.size());
        for (size_t i = 0; i < mono.size(); ++i) {
            out[i] = clampInt16(mono[i]);
        }
        return out;
    }

    const double ratio = static_cast<double>(srcRate) / static_cast<double>(kSampleRate);
    const size_t outFrames = static_cast<size_t>(std::floor(static_cast<double>(mono.size()) / ratio));
    if (outFrames == 0) return {};

    std::vector<int16_t> out(outFrames);

    if (srcRate > kSampleRate) {
        // Windowed-sinc low-pass resampling (Blackman window, half-width = 4 output cycles)
        const double cutoff = 0.92 / ratio; // ~3680 Hz at 8kHz output, covers full 62.5–3500 Hz landmark band
        const int32_t radius = std::min<int32_t>(64, std::max<int32_t>(4, static_cast<int32_t>(std::ceil(4.0 * ratio))));
        const double invRadius = 1.0 / static_cast<double>(radius);
        const int64_t nSrc = static_cast<int64_t>(mono.size());

        for (size_t i = 0; i < outFrames; ++i) {
            const double center = static_cast<double>(i) * ratio;
            const int64_t ic = static_cast<int64_t>(std::floor(center));
            const int64_t lo = std::max<int64_t>(0, ic - radius);
            const int64_t hi = std::min<int64_t>(nSrc - 1, ic + radius);

            double acc = 0.0;
            double wsum = 0.0;
            for (int64_t k = lo; k <= hi; ++k) {
                const double d = static_cast<double>(k) - center;
                const double u = d * invRadius;
                if (std::abs(u) >= 1.0) continue;
                // Hann window on [-radius, radius]
                const double win = 0.5 * (1.0 + std::cos(kPi * u));
                const double x = kPi * cutoff * d;
                const double sinc = (std::abs(x) < 1e-9) ? 1.0 : (std::sin(x) / x);
                const double w = win * sinc;
                acc += static_cast<double>(mono[static_cast<size_t>(k)]) * w;
                wsum += w;
            }
            const double sample = (wsum > 1e-12) ? (acc / wsum) : 0.0;
            out[i] = clampInt16(sample);
        }
    } else {
        // Upsampling (linear interpolation)
        for (size_t i = 0; i < outFrames; ++i) {
            const double pos = static_cast<double>(i) * ratio;
            const size_t a = static_cast<size_t>(pos);
            if (a + 1 >= mono.size()) {
                out[i] = clampInt16(mono.back());
            } else {
                const double frac = pos - static_cast<double>(a);
                const double val = static_cast<double>(mono[a]) * (1.0 - frac) +
                                   static_cast<double>(mono[a + 1]) * frac;
                out[i] = clampInt16(val);
            }
        }
    }

    return out;
}

} // namespace

std::vector<int16_t> convertToMono8k(const int16_t* interleaved,
                                     size_t frameCount,
                                     int32_t sampleRate,
                                     int32_t channels) {
    if (!interleaved || frameCount == 0 || sampleRate <= 0 || channels <= 0) {
        return {};
    }
    if (sampleRate == kSampleRate && channels == 1) {
        return std::vector<int16_t>(interleaved, interleaved + frameCount);
    }

    std::vector<float> mono(frameCount);
    if (channels == 1) {
        for (size_t i = 0; i < frameCount; ++i) {
            mono[i] = static_cast<float>(interleaved[i]);
        }
    } else {
        const float invCh = 1.0f / static_cast<float>(channels);
        for (size_t i = 0; i < frameCount; ++i) {
            float sum = 0.0f;
            const int16_t* frame = interleaved + i * static_cast<size_t>(channels);
            for (int32_t c = 0; c < channels; ++c) {
                sum += static_cast<float>(frame[c]);
            }
            mono[i] = sum * invCh;
        }
    }
    return resampleMonoTo8k(mono, sampleRate);
}

std::vector<int16_t> convertToMono8k(const float* interleaved,
                                     size_t frameCount,
                                     int32_t sampleRate,
                                     int32_t channels) {
    if (!interleaved || frameCount == 0 || sampleRate <= 0 || channels <= 0) {
        return {};
    }
    std::vector<float> mono(frameCount);
    const float scale = 32768.0f / static_cast<float>(channels);
    for (size_t i = 0; i < frameCount; ++i) {
        float sum = 0.0f;
        const float* frame = interleaved + i * static_cast<size_t>(channels);
        for (int32_t c = 0; c < channels; ++c) {
            sum += frame[c];
        }
        mono[i] = sum * scale;
    }
    return resampleMonoTo8k(mono, sampleRate);
}

} // namespace sb
