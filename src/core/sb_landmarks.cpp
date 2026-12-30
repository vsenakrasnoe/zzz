/*
 * TTCustomMod - SponsorBlock C++17 Core (Landmarks)
 * Bit-exact port of io.github.midtano.tiktoksponsorblock.Landmarks & Segment.cut
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma STDC FP_CONTRACT OFF

#include "sb_landmarks.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <numeric>
#include <vector>

namespace sb {

namespace {

constexpr double kPi = 3.14159265358979323846;

uint32_t reverseBits32(uint32_t x) {
    x = ((x & 0x55555555u) << 1) | ((x >> 1) & 0x55555555u);
    x = ((x & 0x33333333u) << 2) | ((x >> 2) & 0x33333333u);
    x = ((x & 0x0F0F0F0Fu) << 4) | ((x >> 4) & 0x0F0F0F0Fu);
    x = ((x & 0x00FF00FFu) << 8) | ((x >> 8) & 0x00FF00FFu);
    return (x << 16) | (x >> 16);
}

int ctz32(uint32_t n) {
    int bits = 0;
    while ((n & 1u) == 0u) {
        n >>= 1;
        bits++;
    }
    return bits;
}

// Precomputed radix-2 FFT tables + Hann window for kWindow = 1024 (immutable, thread-safe)
struct FftTables {
    int32_t n;
    std::vector<int32_t> reverse;
    std::vector<float> cosTable;
    std::vector<float> sinTable;
    std::vector<float> hann;

    explicit FftTables(int32_t size) : n(size), reverse(size), cosTable(size / 2), sinTable(size / 2), hann(size) {
        const int bits = ctz32(static_cast<uint32_t>(n));
        for (int32_t i = 0; i < n; ++i) {
            reverse[i] = static_cast<int32_t>(reverseBits32(static_cast<uint32_t>(i)) >> (32 - bits));
        }
        for (int32_t i = 0; i < n / 2; ++i) {
            const double angle = -2.0 * kPi * static_cast<double>(i) / static_cast<double>(n);
            cosTable[i] = static_cast<float>(std::cos(angle));
            sinTable[i] = static_cast<float>(std::sin(angle));
        }
        for (int32_t i = 0; i < n; ++i) {
            hann[i] = static_cast<float>(0.5 - 0.5 * std::cos(2.0 * kPi * static_cast<double>(i) / static_cast<double>(n - 1)));
        }
    }

    void transform(float* re, float* im) const {
        for (int32_t i = 0; i < n; ++i) {
            const int32_t j = reverse[i];
            if (j > i) {
                float t = re[i]; re[i] = re[j]; re[j] = t;
                t = im[i]; im[i] = im[j]; im[j] = t;
            }
        }
        for (int32_t size = 2; size <= n; size <<= 1) {
            const int32_t half = size >> 1;
            const int32_t step = n / size;
            for (int32_t start = 0; start < n; start += size) {
                for (int32_t k = 0; k < half; ++k) {
                    const float wr = cosTable[k * step];
                    const float wi = sinTable[k * step];
                    const int32_t a = start + k;
                    const int32_t b = a + half;
                    const float rb_wr = re[b] * wr;
                    const float ib_wi = im[b] * wi;
                    const float xr = rb_wr - ib_wi;
                    const float rb_wi = re[b] * wi;
                    const float ib_wr = im[b] * wr;
                    const float xi = rb_wi + ib_wr;
                    re[b] = re[a] - xr;
                    im[b] = im[a] - xi;
                    re[a] = re[a] + xr;
                    im[a] = im[a] + xi;
                }
            }
        }
    }
};

const FftTables& defaultTables() {
    static const FftTables tables(kWindow);
    return tables;
}

// Matches Java Float.compare(b, a) ordering for descending sort (handles -0.0f / NaN identically)
int javaFloatCompare(float a, float b) {
    if (a < b) return -1;
    if (a > b) return 1;
    const bool aNan = std::isnan(a);
    const bool bNan = std::isnan(b);
    if (aNan && bNan) return 0;
    if (aNan) return 1;
    if (bNan) return -1;
    uint32_t ab = 0, bb = 0;
    static_assert(sizeof(float) == sizeof(uint32_t), "IEEE 754 float required");
    std::memcpy(&ab, &a, sizeof(ab));
    std::memcpy(&bb, &b, sizeof(bb));
    if (ab == bb) return 0;
    return (ab < bb) ? -1 : 1;
}

} // namespace

Print Print::slice(int32_t startFrame, int32_t endFrame) const {
    const int32_t nAll = count();
    int32_t n = 0;
    for (int32_t i = 0; i < nAll; ++i) {
        const int32_t t = times[i];
        if (t >= startFrame && t + dtOf(hashes[i]) < endFrame) {
            ++n;
        }
    }
    Print out;
    out.hashes.reserve(static_cast<size_t>(n));
    out.times.reserve(static_cast<size_t>(n));
    for (int32_t i = 0; i < nAll; ++i) {
        const int32_t at = times[i];
        if (at >= startFrame && at + dtOf(hashes[i]) < endFrame) {
            out.hashes.push_back(hashes[i]);
            out.times.push_back(at - startFrame);
        }
    }
    out.frames = std::max<int32_t>(0, endFrame - startFrame);
    out.peaks = -1;
    return out;
}

Segment Segment::cut(const std::string& id,
                     const std::string& name,
                     const Print& video,
                     int64_t startMs,
                     int64_t endMs) {
    Print cutPrint = video.slice(msToFrame(startMs), msToFrame(endMs));
    Segment seg;
    seg.id = id;
    seg.name = name;
    seg.durationMs = endMs - startMs;
    seg.hashes = std::move(cutPrint.hashes);
    seg.times = std::move(cutPrint.times);
    seg.frames = cutPrint.frames;
    seg.enabled = true;
    return seg;
}

Print computeLandmarks(const int16_t* pcm, size_t length) {
    Print result;
    if (!pcm || length < static_cast<size_t>(kWindow)) {
        return result;
    }
    const int32_t frames = static_cast<int32_t>((length - static_cast<size_t>(kWindow)) / static_cast<size_t>(kHop) + 1);
    if (frames <= 0) {
        return result;
    }

    const FftTables& tables = defaultTables();
    float re[kWindow];
    float im[kWindow];

    constexpr int32_t kRing = 2 * kTimeRadius + 1;
    std::vector<float> spec(static_cast<size_t>(kRing * kBins), 0.0f);
    std::vector<float> fmax(static_cast<size_t>(kRing * kBins), 0.0f);
    float mean[kRing] = {};

    std::vector<int32_t> candT;
    std::vector<int32_t> candF;
    std::vector<float> candV;
    candT.reserve(static_cast<size_t>(frames) * 4);
    candF.reserve(static_cast<size_t>(frames) * 4);
    candV.reserve(static_cast<size_t>(frames) * 4);

    const float negInf = -std::numeric_limits<float>::infinity();
    const float posInf = std::numeric_limits<float>::infinity();

    for (int32_t fi = 0; fi < frames + kTimeRadius; ++fi) {
        const int32_t slot = fi % kRing;
        float* row = spec.data() + static_cast<size_t>(slot * kBins);

        if (fi < frames) {
            const size_t start = static_cast<size_t>(fi) * static_cast<size_t>(kHop);
            for (int32_t i = 0; i < kWindow; ++i) {
                const float norm = static_cast<float>(pcm[start + static_cast<size_t>(i)]) / 32768.0f;
                re[i] = norm * tables.hann[i];
                im[i] = 0.0f;
            }
            tables.transform(re, im);

            double sum = 0.0;
            for (int32_t b = 0; b < kBins; ++b) {
                const int32_t k = b + kLowBin;
                const float rr = re[k] * re[k];
                const float ii = im[k] * im[k];
                const float power = rr + ii;
                const float db = static_cast<float>(10.0 * std::log10(static_cast<double>(power) + 1e-12));
                row[b] = db;
                sum += static_cast<double>(db);
            }
            mean[slot] = static_cast<float>(sum / static_cast<double>(kBins));
        } else {
            std::fill(row, row + kBins, negInf);
            mean[slot] = posInf;
        }

        float* maxRow = fmax.data() + static_cast<size_t>(slot * kBins);
        for (int32_t b = 0; b < kBins; ++b) {
            float best = negInf;
            const int32_t lo = std::max<int32_t>(0, b - kFreqRadius);
            const int32_t hi = std::min<int32_t>(kBins - 1, b + kFreqRadius);
            for (int32_t j = lo; j <= hi; ++j) {
                if (row[j] > best) best = row[j];
            }
            maxRow[b] = best;
        }

        const int32_t center = fi - kTimeRadius;
        if (center < 0) continue;

        const int32_t cSlot = center % kRing;
        const float* cRow = spec.data() + static_cast<size_t>(cSlot * kBins);
        const float threshold = std::max(kFloorDb, mean[cSlot] + kAboveMeanDb);
        const int32_t first = std::max<int32_t>(0, center - kTimeRadius);
        const int32_t last = std::min<int32_t>(frames - 1, center + kTimeRadius);

        for (int32_t b = 0; b < kBins; ++b) {
            const float v = cRow[b];
            if (v < threshold) continue;
            bool peak = true;
            for (int32_t t = first; t <= last && peak; ++t) {
                if (fmax[static_cast<size_t>((t % kRing) * kBins + b)] > v) {
                    peak = false;
                }
            }
            if (!peak) continue;
            candT.push_back(center);
            candF.push_back(b);
            candV.push_back(v);
        }
    }

    // Keep at most kMaxPeaksPerSecond loudest peaks per 1-second block (stable descending sort)
    const size_t n = candT.size();
    std::vector<uint8_t> keep(n, 0);
    std::vector<size_t> order;
    size_t blockStart = 0;
    while (blockStart < n) {
        const int32_t block = candT[blockStart] / kFramesPerSecond;
        size_t blockEnd = blockStart;
        while (blockEnd < n && (candT[blockEnd] / kFramesPerSecond) == block) {
            ++blockEnd;
        }
        const size_t blockSize = blockEnd - blockStart;
        if (blockSize <= static_cast<size_t>(kMaxPeaksPerSecond)) {
            for (size_t i = blockStart; i < blockEnd; ++i) keep[i] = 1;
        } else {
            order.resize(blockSize);
            for (size_t i = 0; i < blockSize; ++i) order[i] = blockStart + i;
            std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
                return javaFloatCompare(candV[b], candV[a]) < 0;
            });
            for (int32_t i = 0; i < kMaxPeaksPerSecond; ++i) {
                keep[order[static_cast<size_t>(i)]] = 1;
            }
        }
        blockStart = blockEnd;
    }

    int32_t peaks = 0;
    for (uint8_t k : keep) {
        if (k) ++peaks;
    }
    std::vector<int32_t> pt;
    std::vector<int32_t> pf;
    pt.reserve(static_cast<size_t>(peaks));
    pf.reserve(static_cast<size_t>(peaks));
    for (size_t i = 0; i < n; ++i) {
        if (!keep[i]) continue;
        pt.push_back(candT[i]);
        pf.push_back(candF[i]);
    }

    result.hashes.reserve(static_cast<size_t>(peaks) * static_cast<size_t>(kFanOut));
    result.times.reserve(static_cast<size_t>(peaks) * static_cast<size_t>(kFanOut));
    for (int32_t i = 0; i < peaks; ++i) {
        int32_t paired = 0;
        for (int32_t j = i + 1; j < peaks && paired < kFanOut; ++j) {
            const int32_t dt = pt[static_cast<size_t>(j)] - pt[static_cast<size_t>(i)];
            if (dt <= 0) continue;
            if (dt > kMaxDt) break;
            if (std::abs(pf[static_cast<size_t>(j)] - pf[static_cast<size_t>(i)]) > kMaxDf) continue;
            result.hashes.push_back(makeHash(pf[static_cast<size_t>(i)], pf[static_cast<size_t>(j)], dt));
            result.times.push_back(pt[static_cast<size_t>(i)]);
            ++paired;
        }
    }
    result.frames = frames;
    result.peaks = peaks;
    return result;
}

} // namespace sb
