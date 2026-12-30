/*
 * TTCustomMod - SponsorBlock C++17 Core (Snapshot)
 * Binary format compatible with MidTano/tiktok-sponsorblock Snapshot.java ("MADB" v1/v2)
 * (SPDX-License-Identifier: GPL-3.0-only).
 */
#pragma once

#include "sb_types.hpp"

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace sb {

inline constexpr uint32_t kSnapshotMagic = 0x4244414Du; // "MADB" little-endian
inline constexpr int32_t kSnapshotVersion = 2;

inline constexpr int32_t kSnapshotMaxSegments = 50000;
inline constexpr int32_t kSnapshotMaxHashes = 6000;
inline constexpr int64_t kSnapshotMaxTotalHashes = 3000000;
inline constexpr int32_t kSnapshotMinDurationMs = 1000;
inline constexpr int32_t kSnapshotMaxDurationMs = 30000;
inline constexpr int32_t kSnapshotTimeSlack = 70;
inline constexpr int32_t kSnapshotMaxFrames = 30 * kFramesPerSecond + kSnapshotTimeSlack;

struct SnapshotReadResult {
    bool ok = false;
    int32_t version = 0;
    std::string error;
    std::vector<SnapshotEntry> entries;
};

// Pure in-memory snapshot reader (no file I/O, no exceptions thrown).
// Exact validation and truncation semantics matching Snapshot.java.
SnapshotReadResult readSnapshot(const uint8_t* data, size_t size);

// Pure in-memory snapshot writer (version 2 format, matching Snapshot.write).
std::vector<uint8_t> writeSnapshot(const std::vector<SnapshotEntry>& entries);

} // namespace sb
