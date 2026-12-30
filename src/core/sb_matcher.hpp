/*
 * TTCustomMod - SponsorBlock C++17 Core (Matcher, Scanner, StreamScanner)
 * Bit-exact port of io.github.midtano.tiktoksponsorblock.{Matcher,Scanner,StreamScanner}
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma once

#include "sb_types.hpp"

#include <cstddef>
#include <cstdint>
#include <vector>

namespace sb {

class Index {
public:
    std::vector<Segment> segments;
    // Packed as (int64_t(hash) << 32) | (int64_t(segIdx) << 16) | time
    std::vector<int64_t> entries;

    static Index build(const std::vector<Segment>& all);
    static Index buildFromSnapshot(const std::vector<SnapshotEntry>& snapshotEntries, bool includeHidden = false);

    bool isEmpty() const { return segments.empty(); }
    size_t segmentCount() const { return segments.size(); }
    size_t entryCount() const { return entries.size(); }

    // First index in `entries` matching `hash`, or -1 if absent.
    int64_t first(int32_t hash) const;
};

// Matches a precomputed landmark Print against an Index.
std::vector<Match> matchPrint(const Index& index, const Print& video, Strictness strictness);

// Linearly resamples mono 16-bit PCM by `rate` (matches Scanner.stretch).
std::vector<int16_t> stretchPcm(const int16_t* pcm, size_t length, float rate);

// Plain pass + optional retimed pass (1.05, 0.95, 1.10, 0.90) on mono 16-bit 8kHz PCM.
std::vector<Match> scanPcm8k(const Index& index,
                             const int16_t* pcm,
                             size_t length,
                             Strictness strictness = Strictness::Normal,
                             bool retimed = true);

// Streaming matcher for chunked mono 16-bit 8kHz PCM (matches StreamScanner.java).
class StreamScanner {
public:
    static constexpr int32_t kWindowSeconds = 12;
    static constexpr int64_t kPollMs = 500;
    static constexpr int32_t kWindowSamples = kWindowSeconds * kSampleRate;
    static constexpr int32_t kPollSamples = static_cast<int32_t>(kPollMs * kSampleRate / 1000);
    static constexpr int64_t kSameStartMs = 1000;

    StreamScanner(const Index& index, Strictness strictness);

    void feed(const int16_t* pcm, size_t length);
    std::vector<Match> poll();

private:
    bool remember(const Match& found);

    const Index& index_;
    Strictness strictness_;
    std::vector<int16_t> ring_;
    std::vector<Match> reported_;
    int64_t written_ = 0;
    int64_t lastPoll_ = 0;
};

} // namespace sb
