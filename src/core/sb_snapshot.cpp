/*
 * TTCustomMod - SponsorBlock C++17 Core (Snapshot)
 * Binary format compatible with MidTano/tiktok-sponsorblock Snapshot.java ("MADB" v1/v2)
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#include "sb_snapshot.hpp"

#include <cstring>

namespace sb {

namespace {

inline int32_t readLE32(const uint8_t* p) {
    const uint32_t v = static_cast<uint32_t>(p[0]) |
                       (static_cast<uint32_t>(p[1]) << 8) |
                       (static_cast<uint32_t>(p[2]) << 16) |
                       (static_cast<uint32_t>(p[3]) << 24);
    return static_cast<int32_t>(v);
}

inline void appendLE32(std::vector<uint8_t>& out, int32_t value) {
    const uint32_t v = static_cast<uint32_t>(value);
    out.push_back(static_cast<uint8_t>(v & 0xFFu));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFu));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFu));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFu));
}

bool isValidHash(int32_t hash) {
    const uint32_t u = static_cast<uint32_t>(hash);
    const uint32_t f1 = u >> 15;
    const uint32_t f2 = (u >> 6) & 511u;
    const uint32_t dt = u & 63u;
    return f1 < static_cast<uint32_t>(kBins) && f2 < static_cast<uint32_t>(kBins) && dt >= 1u;
}

bool isValidRecord(int32_t number,
                   int32_t durationMs,
                   int32_t frames,
                   const std::vector<int32_t>& hashes,
                   const std::vector<int32_t>& times) {
    if (number < 0 || durationMs < kSnapshotMinDurationMs || durationMs > kSnapshotMaxDurationMs) {
        return false;
    }
    if (frames < 1 || frames > kSnapshotMaxFrames) {
        return false;
    }
    for (size_t k = 0; k < hashes.size(); ++k) {
        if (!isValidHash(hashes[k]) || times[k] < 0 || times[k] > frames + kSnapshotTimeSlack) {
            return false;
        }
    }
    return true;
}

std::string formatUuid(const uint8_t bytes[16]) {
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(36);
    for (int i = 0; i < 16; ++i) {
        if (i == 4 || i == 6 || i == 8 || i == 10) out.push_back('-');
        out.push_back(kHex[(bytes[i] >> 4) & 0x0Fu]);
        out.push_back(kHex[bytes[i] & 0x0Fu]);
    }
    return out;
}

uint8_t hexNibble(char c) {
    if (c >= '0' && c <= '9') return static_cast<uint8_t>(c - '0');
    if (c >= 'a' && c <= 'f') return static_cast<uint8_t>(c - 'a' + 10);
    if (c >= 'A' && c <= 'F') return static_cast<uint8_t>(c - 'A' + 10);
    return 0;
}

} // namespace

SnapshotReadResult readSnapshot(const uint8_t* data, size_t size) {
    SnapshotReadResult res;
    if (!data || size < 12) {
        res.ok = true; // Matches Snapshot.read: data.length < 12 returns empty list
        return res;
    }

    size_t pos = 0;
    const uint32_t magic = static_cast<uint32_t>(readLE32(data + pos));
    pos += 4;
    if (magic != kSnapshotMagic) {
        res.ok = false;
        res.error = "Not a snapshot (bad magic)";
        return res;
    }

    const int32_t version = readLE32(data + pos);
    pos += 4;
    if (version != 1 && version != 2) {
        res.ok = false;
        res.error = "Unsupported snapshot version " + std::to_string(version);
        return res;
    }
    res.version = version;

    const int32_t count = readLE32(data + pos);
    pos += 4;

    int64_t totalHashes = 0;
    const size_t headerBytes = (version == 2) ? 40u : 28u;

    for (int32_t i = 0; i < count && static_cast<int32_t>(res.entries.size()) < kSnapshotMaxSegments; ++i) {
        if (size - pos < headerBytes) break;

        const uint8_t* uuidPtr = data + pos;
        pos += 16;

        int32_t number = 0;
        int32_t flags = 0;
        int32_t frames = 0;
        if (version == 2) {
            number = readLE32(data + pos); pos += 4;
            flags = readLE32(data + pos);  pos += 4;
            frames = readLE32(data + pos); pos += 4;
        }

        const int32_t durationMs = readLE32(data + pos); pos += 4;
        const int32_t score = readLE32(data + pos);      pos += 4;
        const int32_t n = readLE32(data + pos);          pos += 4;

        if (n < 0) break;
        const uint64_t payloadBytes = static_cast<uint64_t>(n) * 8ull;
        if (static_cast<uint64_t>(size - pos) < payloadBytes) break;

        totalHashes += n;
        if (totalHashes > kSnapshotMaxTotalHashes) break;

        if (n > kSnapshotMaxHashes) {
            pos += static_cast<size_t>(payloadBytes);
            continue;
        }

        std::vector<int32_t> hashes(static_cast<size_t>(n));
        std::vector<int32_t> times(static_cast<size_t>(n));
        for (int32_t k = 0; k < n; ++k) {
            hashes[static_cast<size_t>(k)] = readLE32(data + pos);
            pos += 4;
        }
        for (int32_t k = 0; k < n; ++k) {
            times[static_cast<size_t>(k)] = readLE32(data + pos);
            pos += 4;
        }

        if (frames <= 0) {
            frames = msToFrame(durationMs);
        }
        if (!isValidRecord(number, durationMs, frames, hashes, times)) {
            continue;
        }

        SnapshotEntry entry;
        entry.id = formatUuid(uuidPtr);
        entry.number = number;
        entry.hidden = (flags & 1) != 0;
        entry.score = score;

        entry.segment.id = entry.id;
        entry.segment.name = (number > 0) ? ("ad" + std::to_string(number)) : "ad";
        entry.segment.durationMs = durationMs;
        entry.segment.hashes = std::move(hashes);
        entry.segment.times = std::move(times);
        entry.segment.frames = frames;
        entry.segment.enabled = true;

        res.entries.push_back(std::move(entry));
    }

    res.ok = true;
    return res;
}

std::vector<uint8_t> writeSnapshot(const std::vector<SnapshotEntry>& entries) {
    size_t totalSize = 12;
    for (const auto& entry : entries) {
        totalSize += 40 + entry.segment.hashes.size() * 8;
    }
    std::vector<uint8_t> out;
    out.reserve(totalSize);

    appendLE32(out, static_cast<int32_t>(kSnapshotMagic));
    appendLE32(out, kSnapshotVersion);
    appendLE32(out, static_cast<int32_t>(entries.size()));

    for (const auto& entry : entries) {
        std::string hex;
        hex.reserve(32);
        for (char c : entry.id) {
            if (c != '-') hex.push_back(c);
        }
        for (size_t i = 0; i < 16; ++i) {
            uint8_t byte = 0;
            if (i * 2 + 1 < hex.size()) {
                byte = static_cast<uint8_t>((hexNibble(hex[i * 2]) << 4) | hexNibble(hex[i * 2 + 1]));
            }
            out.push_back(byte);
        }
        const Segment& s = entry.segment;
        appendLE32(out, entry.number);
        appendLE32(out, entry.hidden ? 1 : 0);
        appendLE32(out, s.frames);
        appendLE32(out, static_cast<int32_t>(s.durationMs));
        appendLE32(out, entry.score);
        appendLE32(out, static_cast<int32_t>(s.hashes.size()));
        for (int32_t h : s.hashes) appendLE32(out, h);
        for (int32_t t : s.times) appendLE32(out, t);
    }

    return out;
}

} // namespace sb
