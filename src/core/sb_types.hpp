/*
 * TTCustomMod - SponsorBlock C++17 Core
 * Algorithm and binary snapshot format compatible with MidTano/tiktok-sponsorblock
 * (Copyright 2026 SponsorBlock for TikTok contributors, SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma once

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace sb {

// Audio & landmark constants — MUST remain bit-exact with MidTano Landmarks.java
inline constexpr int32_t kSampleRate = 8000;
inline constexpr int32_t kWindow = 1024;
inline constexpr int32_t kHop = 256;
inline constexpr int32_t kLowBin = 8;
inline constexpr int32_t kHighBin = 448;
inline constexpr int32_t kBins = kHighBin - kLowBin; // 440

inline constexpr int32_t kTimeRadius = 6;
inline constexpr int32_t kFreqRadius = 9;
inline constexpr float kFloorDb = -12.0f;
inline constexpr float kAboveMeanDb = 6.0f;
inline constexpr int32_t kFramesPerSecond = kSampleRate / kHop; // 31
inline constexpr int32_t kMaxPeaksPerSecond = 30;

inline constexpr int32_t kFanOut = 6;
inline constexpr int32_t kMaxDt = 63;
inline constexpr int32_t kMaxDf = 120;

// Java Math.round(double) semantics: floor(x + 0.5) (ties toward +infinity)
inline int64_t javaRoundDouble(double x) {
    if (std::isnan(x)) return 0;
    return static_cast<int64_t>(std::floor(x + 0.5));
}

// Java Math.round(float) semantics: floor(x + 0.5f) (ties toward +infinity)
inline int32_t javaRoundFloat(float x) {
    if (std::isnan(x)) return 0;
    return static_cast<int32_t>(std::floor(static_cast<double>(x) + 0.5));
}

inline double frameMs() {
    return static_cast<double>(kHop) * 1000.0 / static_cast<double>(kSampleRate); // 32.0
}

inline int32_t msToFrame(int64_t ms) {
    return static_cast<int32_t>(javaRoundDouble(static_cast<double>(ms) / frameMs()));
}

inline int64_t frameToMs(int64_t frame) {
    return javaRoundDouble(static_cast<double>(frame) * frameMs());
}

inline int32_t makeHash(int32_t f1, int32_t f2, int32_t dt) {
    return (f1 << 15) | (f2 << 6) | dt;
}

inline int32_t dtOf(int32_t hash) {
    return hash & 63;
}

enum class Strictness {
    Loose,
    Normal,
    Strict
};

struct StrictnessParams {
    int32_t minVotes;
    float ratio;
    int32_t maxVotes;
};

inline StrictnessParams strictnessParams(Strictness s) {
    switch (s) {
        case Strictness::Loose:  return {8, 0.006f, 25};
        case Strictness::Strict: return {20, 0.040f, 80};
        case Strictness::Normal:
        default:                 return {12, 0.015f, 40};
    }
}

struct Print {
    std::vector<int32_t> hashes;
    std::vector<int32_t> times;
    int32_t frames = 0;
    int32_t peaks = 0;

    int32_t count() const { return static_cast<int32_t>(hashes.size()); }
    int64_t durationMs() const { return frameToMs(frames); }

    Print slice(int32_t startFrame, int32_t endFrame) const;
};

struct Segment {
    std::string id;
    std::string name;
    int64_t durationMs = 0;
    std::vector<int32_t> hashes;
    std::vector<int32_t> times;
    int32_t frames = 0;
    bool enabled = true;

    static Segment cut(const std::string& id,
                       const std::string& name,
                       const Print& video,
                       int64_t startMs,
                       int64_t endMs);
};

struct SnapshotEntry {
    std::string id;
    int32_t number = 0;
    bool hidden = false;
    int32_t score = 0;
    Segment segment;
};

struct Match {
    int32_t segmentIndex = -1; // Index into Index::segments
    std::string segmentId;
    std::string segmentName;
    int64_t startMs = 0;
    int64_t endMs = 0;
    int32_t votes = 0;
    bool partial = false;
};

struct SkipInterval {
    double startSec = 0.0;
    double endSec = 0.0;
    int64_t startMs = 0;
    int64_t endMs = 0;
    std::string segmentId;
    std::string segmentName;
    int32_t votes = 0;
    bool partial = false;
};

} // namespace sb
