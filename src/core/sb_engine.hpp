/*
 * TTCustomMod - SponsorBlock C++17 Core (Engine Facade)
 * Thread-safe, I/O-decoupled engine for both iOS TTCustomMod.dylib and PC CLI.
 */
#pragma once

#include "sb_matcher.hpp"
#include "sb_snapshot.hpp"
#include "sb_types.hpp"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace sb {

struct EngineStats {
    bool loaded = false;
    int32_t snapshotVersion = 0;
    size_t totalSnapshotEntries = 0;
    size_t activeSegments = 0;
    size_t indexedHashes = 0;
};

class SponsorBlockEngine {
public:
    SponsorBlockEngine() = default;

    // Atomically parses a snapshot from raw memory and replaces the active index.
    // Safe to call concurrently while background threads run analyzePcm*.
    bool loadSnapshotFromMemory(const uint8_t* data, size_t size, std::string* errorOut = nullptr);

    // Atomically loads from an explicit pre-built segment list (e.g., local marks + remote DB).
    void loadSegments(const std::vector<Segment>& segments);

    // Analyzes raw interleaved int16 PCM in memory; returns skip intervals in seconds & milliseconds.
    std::vector<SkipInterval> analyzePcmInt16(const int16_t* samples,
                                              size_t frameCount,
                                              int32_t sampleRate,
                                              int32_t channels,
                                              Strictness strictness = Strictness::Normal,
                                              bool retimed = true) const;

    // Analyzes raw interleaved float PCM [-1, 1] in memory; returns skip intervals.
    std::vector<SkipInterval> analyzePcmFloat(const float* samples,
                                              size_t frameCount,
                                              int32_t sampleRate,
                                              int32_t channels,
                                              Strictness strictness = Strictness::Normal,
                                              bool retimed = true) const;

    EngineStats stats() const;
    std::shared_ptr<const Index> currentIndex() const;

private:
    static std::vector<SkipInterval> toIntervals(const std::vector<Match>& matches);

    mutable std::mutex mutex_;
    std::shared_ptr<const Index> index_;
    EngineStats stats_;
};

} // namespace sb
