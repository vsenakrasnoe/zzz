/*
 * TTCustomMod - SponsorBlock C++17 Core (Matcher, Scanner, StreamScanner)
 * Bit-exact port of io.github.midtano.tiktoksponsorblock.{Matcher,Scanner,StreamScanner}
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma STDC FP_CONTRACT OFF

#include "sb_matcher.hpp"
#include "sb_landmarks.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <unordered_map>

namespace sb {

namespace {

constexpr int32_t kSecondFrames = kFramesPerSecond; // 31
constexpr int32_t kMaxRepeats = 8;
constexpr float kRetimedRates[4] = {1.05f, 0.95f, 1.10f, 0.90f};

bool describeMatch(const Segment& segment,
                   int32_t s,
                   const Index& index,
                   const Print& video,
                   int32_t offset,
                   int32_t votes,
                   Match& outMatch) {
    int32_t coverStart = std::numeric_limits<int32_t>::max();
    int32_t coverEnd = std::numeric_limits<int32_t>::min();
    int32_t count = 0;
    int64_t weighted = 0;

    const auto& entries = index.entries;
    const size_t entryCount = entries.size();
    const size_t qCount = video.hashes.size();

    for (size_t q = 0; q < qCount; ++q) {
        const int32_t hash = video.hashes[q];
        const int64_t at = index.first(hash);
        if (at < 0) continue;
        const int32_t tq = video.times[q];
        for (size_t e = static_cast<size_t>(at);
             e < entryCount && static_cast<int32_t>(static_cast<uint64_t>(entries[e]) >> 32) == hash;
             ++e) {
            const uint64_t entryU = static_cast<uint64_t>(entries[e]);
            if (static_cast<int32_t>((entryU >> 16) & 0xFFFFu) != s) continue;
            const int32_t ts = static_cast<int32_t>(entryU & 0xFFFFu);
            const int32_t delta = tq - ts - offset;
            if (delta < -1 || delta > 1) continue;
            ++count;
            weighted += delta;
            coverStart = std::min(coverStart, ts);
            coverEnd = std::max(coverEnd, ts + dtOf(hash));
        }
    }

    if (count == 0) return false;

    const double exactOffset = static_cast<double>(offset) + static_cast<double>(weighted) / static_cast<double>(count);
    const int32_t frames = segment.frames;
    const bool partialStart = coverStart > std::max<int32_t>(kSecondFrames, frames / 4);
    const bool partialEnd = coverEnd < frames - std::max<int32_t>(kSecondFrames, frames / 4);

    double startFrame = exactOffset + (partialStart ? std::max<int32_t>(0, coverStart - kSecondFrames / 2) : 0);
    double endFrame = exactOffset + (partialEnd ? (coverEnd + kSecondFrames) : frames);
    startFrame = std::max(0.0, startFrame);
    endFrame = std::min(static_cast<double>(video.frames) + static_cast<double>(kWindow) / static_cast<double>(kHop),
                        endFrame);
    if (endFrame - startFrame < static_cast<double>(kSecondFrames) / 2.0) {
        return false;
    }

    outMatch.segmentIndex = s;
    outMatch.segmentId = segment.id;
    outMatch.segmentName = segment.name;
    outMatch.startMs = frameToMs(javaRoundDouble(startFrame));
    outMatch.endMs = frameToMs(javaRoundDouble(endFrame));
    outMatch.votes = votes;
    outMatch.partial = partialStart || partialEnd;
    return true;
}

std::vector<Match> mergeMatches(const std::vector<Match>& sorted) {
    if (sorted.size() < 2) return sorted;
    std::vector<Match> merged;
    merged.reserve(sorted.size());
    Match current = sorted[0];
    for (size_t i = 1; i < sorted.size(); ++i) {
        const Match& next = sorted[i];
        if (next.startMs <= current.endMs + 300) {
            const int64_t nextSpan = next.endMs - next.startMs;
            const int64_t currentSpan = current.endMs - current.startMs;
            const bool chooseNext = (nextSpan > currentSpan) ||
                                    (nextSpan == currentSpan && next.votes > current.votes);
            Match combined;
            combined.segmentIndex = chooseNext ? next.segmentIndex : current.segmentIndex;
            combined.segmentId = chooseNext ? next.segmentId : current.segmentId;
            combined.segmentName = chooseNext ? next.segmentName : current.segmentName;
            combined.startMs = current.startMs;
            combined.endMs = std::max(current.endMs, next.endMs);
            combined.votes = std::max(current.votes, next.votes);
            combined.partial = current.partial && next.partial;
            current = std::move(combined);
        } else {
            merged.push_back(std::move(current));
            current = next;
        }
    }
    merged.push_back(std::move(current));
    return merged;
}

} // namespace

Index Index::build(const std::vector<Segment>& all) {
    Index idx;
    size_t total = 0;
    for (const auto& segment : all) {
        if (!segment.enabled || segment.hashes.empty()) continue;
        if (idx.segments.size() >= 0xFFFFu) break;
        idx.segments.push_back(segment);
        total += segment.hashes.size();
    }

    idx.entries.reserve(total);
    std::unordered_map<int32_t, int32_t> repeats;

    for (size_t s = 0; s < idx.segments.size(); ++s) {
        const Segment& segment = idx.segments[s];
        repeats.clear();
        repeats.reserve(segment.hashes.size());
        for (int32_t h : segment.hashes) {
            repeats[h]++;
        }
        for (size_t i = 0; i < segment.hashes.size(); ++i) {
            const int32_t hash = segment.hashes[i];
            if (repeats[hash] > kMaxRepeats) continue;
            const int32_t time = std::min<int32_t>(0xFFFF, segment.times[i]);
            const int64_t packed = (static_cast<int64_t>(hash) << 32) |
                                   (static_cast<int64_t>(s) << 16) |
                                   static_cast<int64_t>(time);
            idx.entries.push_back(packed);
        }
    }

    std::sort(idx.entries.begin(), idx.entries.end());
    return idx;
}

Index Index::buildFromSnapshot(const std::vector<SnapshotEntry>& snapshotEntries, bool includeHidden) {
    std::vector<Segment> segments;
    segments.reserve(snapshotEntries.size());
    for (const auto& entry : snapshotEntries) {
        if (!includeHidden && entry.hidden) continue;
        segments.push_back(entry.segment);
    }
    return build(segments);
}

int64_t Index::first(int32_t hash) const {
    const int64_t key = static_cast<int64_t>(hash) << 32;
    size_t lo = 0;
    size_t hi = entries.size();
    while (lo < hi) {
        const size_t mid = (lo + hi) >> 1;
        if (entries[mid] < key) lo = mid + 1;
        else hi = mid;
    }
    if (lo < entries.size() && static_cast<int32_t>(static_cast<uint64_t>(entries[lo]) >> 32) == hash) {
        return static_cast<int64_t>(lo);
    }
    return -1;
}

std::vector<Match> matchPrint(const Index& index, const Print& video, Strictness strictness) {
    if (index.isEmpty() || video.hashes.empty()) {
        return {};
    }

    const size_t segmentCount = index.segments.size();
    std::vector<std::vector<int32_t>> votes(segmentCount);
    std::vector<int32_t> base(segmentCount);
    for (size_t s = 0; s < segmentCount; ++s) {
        base[s] = index.segments[s].frames + 1;
    }

    const auto& entries = index.entries;
    const size_t entryCount = entries.size();
    const size_t qCount = video.hashes.size();

    for (size_t q = 0; q < qCount; ++q) {
        const int32_t hash = video.hashes[q];
        const int64_t at = index.first(hash);
        if (at < 0) continue;
        const int32_t tq = video.times[q];
        for (size_t e = static_cast<size_t>(at);
             e < entryCount && static_cast<int32_t>(static_cast<uint64_t>(entries[e]) >> 32) == hash;
             ++e) {
            const uint64_t entryU = static_cast<uint64_t>(entries[e]);
            const size_t s = static_cast<size_t>((entryU >> 16) & 0xFFFFu);
            const int32_t ts = static_cast<int32_t>(entryU & 0xFFFFu);
            auto& histogram = votes[s];
            if (histogram.empty()) {
                histogram.assign(static_cast<size_t>(video.frames + base[s] + 2), 0);
            }
            const int32_t slot = tq - ts + base[s];
            if (slot >= 0 && static_cast<size_t>(slot) < histogram.size()) {
                histogram[static_cast<size_t>(slot)]++;
            }
        }
    }

    const StrictnessParams sp = strictnessParams(strictness);
    std::vector<Match> found;
    std::vector<int32_t> smooth;

    for (size_t s = 0; s < segmentCount; ++s) {
        const auto& histogram = votes[s];
        if (histogram.empty()) continue;

        const Segment& segment = index.segments[s];
        const int32_t required = std::max(
            sp.minVotes,
            std::min(sp.maxVotes, javaRoundFloat(sp.ratio * static_cast<float>(segment.hashes.size()))));

        const size_t n = histogram.size();
        smooth.resize(n);
        for (size_t i = 0; i < n; ++i) {
            smooth[i] = histogram[i] + (i > 0 ? histogram[i - 1] : 0) + (i + 1 < n ? histogram[i + 1] : 0);
        }

        const int32_t suppress = std::max<int32_t>(kSecondFrames, segment.frames / 2);
        for (int32_t occurrence = 0; occurrence < 4; ++occurrence) {
            int32_t best = -1;
            int32_t bestVotes = 0;
            for (size_t i = 0; i < n; ++i) {
                if (smooth[i] > bestVotes) {
                    bestVotes = smooth[i];
                    best = static_cast<int32_t>(i);
                }
            }
            if (best < 0 || bestVotes < required) break;

            Match m;
            if (describeMatch(segment, static_cast<int32_t>(s), index, video, best - base[s], bestVotes, m)) {
                found.push_back(std::move(m));
            }
            const int32_t from = std::max<int32_t>(0, best - suppress);
            const int32_t to = std::min<int32_t>(static_cast<int32_t>(n) - 1, best + suppress);
            for (int32_t i = from; i <= to; ++i) {
                smooth[static_cast<size_t>(i)] = 0;
            }
        }
    }

    std::stable_sort(found.begin(), found.end(), [](const Match& a, const Match& b) {
        return a.startMs < b.startMs;
    });
    return mergeMatches(found);
}

std::vector<int16_t> stretchPcm(const int16_t* pcm, size_t length, float rate) {
    if (!pcm || length == 0 || rate <= 0.0f) return {};
    const int32_t outLen = std::max<int32_t>(0, static_cast<int32_t>(static_cast<double>(length) * static_cast<double>(rate)));
    std::vector<int16_t> out(static_cast<size_t>(outLen));
    const double rateD = static_cast<double>(rate);
    const int32_t lenI = static_cast<int32_t>(length);
    for (int32_t i = 0; i < outLen; ++i) {
        const double at = static_cast<double>(i) / rateD;
        const int32_t a = static_cast<int32_t>(at);
        if (a + 1 >= lenI) {
            const int32_t clamped = std::max<int32_t>(0, std::min<int32_t>(lenI - 1, a));
            out[static_cast<size_t>(i)] = pcm[static_cast<size_t>(clamped)];
            continue;
        }
        const double t = at - static_cast<double>(a);
        const double val = static_cast<double>(pcm[static_cast<size_t>(a)]) * (1.0 - t) +
                           static_cast<double>(pcm[static_cast<size_t>(a + 1)]) * t;
        out[static_cast<size_t>(i)] = static_cast<int16_t>(javaRoundDouble(val));
    }
    return out;
}

std::vector<Match> scanPcm8k(const Index& index,
                             const int16_t* pcm,
                             size_t length,
                             Strictness strictness,
                             bool retimed) {
    std::vector<Match> found = matchPrint(index, computeLandmarks(pcm, length), strictness);
    if (!found.empty() || !retimed) {
        return found;
    }
    for (float rate : kRetimedRates) {
        std::vector<int16_t> stretched = stretchPcm(pcm, length, rate);
        std::vector<Match> matches = matchPrint(index, computeLandmarks(stretched.data(), stretched.size()), strictness);
        if (matches.empty()) continue;
        std::vector<Match> mapped;
        mapped.reserve(matches.size());
        for (const auto& m : matches) {
            Match item = m;
            // Matches Java: Math.round(m.startMs / rate) where long / float -> float -> Math.round(float)
            item.startMs = static_cast<int64_t>(javaRoundFloat(static_cast<float>(m.startMs) / rate));
            item.endMs = static_cast<int64_t>(javaRoundFloat(static_cast<float>(m.endMs) / rate));
            mapped.push_back(std::move(item));
        }
        return mapped;
    }
    return found;
}

StreamScanner::StreamScanner(const Index& index, Strictness strictness)
    : index_(index), strictness_(strictness), ring_(static_cast<size_t>(kWindowSamples), 0) {}

void StreamScanner::feed(const int16_t* pcm, size_t length) {
    if (!pcm) return;
    for (size_t i = 0; i < length; ++i) {
        ring_[static_cast<size_t>(written_ % kWindowSamples)] = pcm[i];
        ++written_;
    }
}

std::vector<Match> StreamScanner::poll() {
    if (written_ - lastPoll_ < kPollSamples) {
        return {};
    }
    lastPoll_ = written_;
    const int32_t length = static_cast<int32_t>(std::min<int64_t>(written_, kWindowSamples));
    const int64_t windowStart = written_ - length;
    std::vector<int16_t> window(static_cast<size_t>(length));
    for (int32_t i = 0; i < length; ++i) {
        window[static_cast<size_t>(i)] = ring_[static_cast<size_t>((windowStart + i) % kWindowSamples)];
    }
    const int64_t offsetMs = windowStart * 1000 / kSampleRate;
    std::vector<Match> fresh;
    for (const auto& m : matchPrint(index_, computeLandmarks(window.data(), window.size()), strictness_)) {
        if (m.startMs == 0 && windowStart > 0) continue;
        Match shifted = m;
        shifted.startMs = m.startMs + offsetMs;
        shifted.endMs = m.endMs + offsetMs;
        if (remember(shifted)) {
            fresh.push_back(std::move(shifted));
        }
    }
    return fresh;
}

bool StreamScanner::remember(const Match& found) {
    for (size_t i = 0; i < reported_.size(); ++i) {
        const Match& known = reported_[i];
        if (known.segmentIndex != found.segmentIndex || std::abs(known.startMs - found.startMs) > kSameStartMs) {
            continue;
        }
        if (found.endMs < known.endMs + kSameStartMs) {
            return false;
        }
        reported_[i] = found;
        return true;
    }
    reported_.push_back(found);
    return true;
}

} // namespace sb
