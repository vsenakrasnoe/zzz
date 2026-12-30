/*
 * TTCustomMod - SponsorBlock C++17 Core (Engine Facade)
 * Thread-safe, I/O-decoupled engine for both iOS TTCustomMod.dylib and PC CLI.
 */
#include "sb_engine.hpp"
#include "sb_pcm.hpp"

namespace sb {

bool SponsorBlockEngine::loadSnapshotFromMemory(const uint8_t* data, size_t size, std::string* errorOut) {
    SnapshotReadResult parsed = readSnapshot(data, size);
    if (!parsed.ok) {
        if (errorOut) *errorOut = parsed.error;
        return false;
    }

    auto newIndex = std::make_shared<Index>(Index::buildFromSnapshot(parsed.entries, /*includeHidden=*/false));
    EngineStats newStats;
    newStats.loaded = true;
    newStats.snapshotVersion = parsed.version;
    newStats.totalSnapshotEntries = parsed.entries.size();
    newStats.activeSegments = newIndex->segmentCount();
    newStats.indexedHashes = newIndex->entryCount();

    {
        std::lock_guard<std::mutex> lock(mutex_);
        index_ = std::move(newIndex);
        stats_ = newStats;
    }
    return true;
}

void SponsorBlockEngine::loadSegments(const std::vector<Segment>& segments) {
    auto newIndex = std::make_shared<Index>(Index::build(segments));
    EngineStats newStats;
    newStats.loaded = true;
    newStats.snapshotVersion = kSnapshotVersion;
    newStats.totalSnapshotEntries = segments.size();
    newStats.activeSegments = newIndex->segmentCount();
    newStats.indexedHashes = newIndex->entryCount();

    {
        std::lock_guard<std::mutex> lock(mutex_);
        index_ = std::move(newIndex);
        stats_ = newStats;
    }
}

std::vector<SkipInterval> SponsorBlockEngine::analyzePcmInt16(const int16_t* samples,
                                                              size_t frameCount,
                                                              int32_t sampleRate,
                                                              int32_t channels,
                                                              Strictness strictness,
                                                              bool retimed) const {
    auto idx = currentIndex();
    if (!idx || idx->isEmpty() || !samples || frameCount == 0) {
        return {};
    }

    if (sampleRate == kSampleRate && channels == 1) {
        return toIntervals(scanPcm8k(*idx, samples, frameCount, strictness, retimed));
    }

    std::vector<int16_t> mono8k = convertToMono8k(samples, frameCount, sampleRate, channels);
    if (mono8k.empty()) return {};
    return toIntervals(scanPcm8k(*idx, mono8k.data(), mono8k.size(), strictness, retimed));
}

std::vector<SkipInterval> SponsorBlockEngine::analyzePcmFloat(const float* samples,
                                                              size_t frameCount,
                                                              int32_t sampleRate,
                                                              int32_t channels,
                                                              Strictness strictness,
                                                              bool retimed) const {
    auto idx = currentIndex();
    if (!idx || idx->isEmpty() || !samples || frameCount == 0) {
        return {};
    }

    std::vector<int16_t> mono8k = convertToMono8k(samples, frameCount, sampleRate, channels);
    if (mono8k.empty()) return {};
    return toIntervals(scanPcm8k(*idx, mono8k.data(), mono8k.size(), strictness, retimed));
}

EngineStats SponsorBlockEngine::stats() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return stats_;
}

std::shared_ptr<const Index> SponsorBlockEngine::currentIndex() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return index_;
}

std::vector<SkipInterval> SponsorBlockEngine::toIntervals(const std::vector<Match>& matches) {
    std::vector<SkipInterval> out;
    out.reserve(matches.size());
    for (const auto& m : matches) {
        SkipInterval iv;
        iv.startMs = m.startMs;
        iv.endMs = m.endMs;
        iv.startSec = static_cast<double>(m.startMs) / 1000.0;
        iv.endSec = static_cast<double>(m.endMs) / 1000.0;
        iv.segmentId = m.segmentId;
        iv.segmentName = m.segmentName;
        iv.votes = m.votes;
        iv.partial = m.partial;
        out.push_back(std::move(iv));
    }
    return out;
}

} // namespace sb
