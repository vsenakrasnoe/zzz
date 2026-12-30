/*
 * TTCustomMod - PC CLI & Java Parity Verification Tool
 *
 * Subcommands:
 *   sb_cli scan <db.bin> <audio.wav|video.mp4> [--strictness loose|normal|strict] [--no-retimed]
 *   sb_cli parity <db.bin> <parity_dir>
 *
 * Keeps all file I/O and audio decoding (WAV + Windows Media Foundation MP4/M4A/AAC/MP3)
 * completely outside src/core/, feeding raw in-memory PCM directly into sb::SponsorBlockEngine.
 */
#include "sb_engine.hpp"
#include "sb_landmarks.hpp"
#include "sb_matcher.hpp"
#include "sb_pcm.hpp"
#include "sb_snapshot.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#ifdef _WIN32
#define NOMINMAX
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <propvarutil.h>
#endif

namespace {

bool readFileBytes(const std::string& path, std::vector<uint8_t>& out, std::string& err) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs) {
        err = "Cannot open file: " + path;
        return false;
    }
    const std::streamsize sz = ifs.tellg();
    if (sz < 0) {
        err = "Failed to stat file: " + path;
        return false;
    }
    ifs.seekg(0, std::ios::beg);
    out.resize(static_cast<size_t>(sz));
    if (sz > 0 && !ifs.read(reinterpret_cast<char*>(out.data()), sz)) {
        err = "Failed to read file: " + path;
        return false;
    }
    return true;
}

struct DecodedAudio {
    std::vector<int16_t> int16Samples;
    std::vector<float> floatSamples;
    bool isFloat = false;
    int32_t sampleRate = 0;
    int32_t channels = 0;
    size_t frameCount() const {
        if (channels <= 0) return 0;
        return isFloat ? (floatSamples.size() / static_cast<size_t>(channels))
                       : (int16Samples.size() / static_cast<size_t>(channels));
    }
};

uint16_t rd16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0] | (static_cast<uint16_t>(p[1]) << 8));
}

uint32_t rd32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

bool decodeWav(const std::vector<uint8_t>& data, DecodedAudio& out, std::string& err) {
    if (data.size() < 44 || std::memcmp(data.data(), "RIFF", 4) != 0 || std::memcmp(data.data() + 8, "WAVE", 4) != 0) {
        err = "Not a valid RIFF/WAVE file";
        return false;
    }
    uint16_t audioFormat = 0;
    uint16_t channels = 0;
    uint32_t sampleRate = 0;
    uint16_t bitsPerSample = 0;
    const uint8_t* pcmPtr = nullptr;
    uint32_t pcmSize = 0;

    size_t pos = 12;
    while (pos + 8 <= data.size()) {
        const uint8_t* ch = data.data() + pos;
        const uint32_t chunkSize = rd32(ch + 4);
        pos += 8;
        if (pos + chunkSize > data.size()) break;
        if (std::memcmp(ch, "fmt ", 4) == 0 && chunkSize >= 16) {
            audioFormat = rd16(data.data() + pos);
            channels = rd16(data.data() + pos + 2);
            sampleRate = rd32(data.data() + pos + 4);
            bitsPerSample = rd16(data.data() + pos + 14);
            if (audioFormat == 0xFFFE && chunkSize >= 40) {
                audioFormat = rd16(data.data() + pos + 24);
            }
        } else if (std::memcmp(ch, "data", 4) == 0) {
            pcmPtr = data.data() + pos;
            pcmSize = chunkSize;
        }
        pos += chunkSize + (chunkSize & 1u);
    }

    if (!pcmPtr || channels == 0 || sampleRate == 0) {
        err = "Incomplete WAV headers or missing data chunk";
        return false;
    }
    out.sampleRate = static_cast<int32_t>(sampleRate);
    out.channels = static_cast<int32_t>(channels);

    if (audioFormat == 1 && bitsPerSample == 16) {
        const size_t n = pcmSize / 2;
        out.isFloat = false;
        out.int16Samples.resize(n);
        for (size_t i = 0; i < n; ++i) {
            out.int16Samples[i] = static_cast<int16_t>(rd16(pcmPtr + i * 2));
        }
        return true;
    }
    if (audioFormat == 3 && bitsPerSample == 32) {
        const size_t n = pcmSize / 4;
        out.isFloat = true;
        out.floatSamples.resize(n);
        std::memcpy(out.floatSamples.data(), pcmPtr, n * sizeof(float));
        return true;
    }
    err = "Unsupported WAV format (supported: 16-bit PCM or 32-bit IEEE float)";
    return false;
}

#ifdef _WIN32
std::wstring utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int needed = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, nullptr, 0);
    if (needed <= 0) return {};
    std::wstring w(static_cast<size_t>(needed - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, &w[0], needed);
    return w;
}

bool decodeWithMediaFoundation(const std::string& path, DecodedAudio& out, std::string& err) {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool comInit = SUCCEEDED(hr);
    hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
    if (FAILED(hr)) {
        if (comInit) CoUninitialize();
        err = "MFStartup failed";
        return false;
    }

    IMFSourceReader* reader = nullptr;
    IMFMediaType* partialType = nullptr;
    IMFMediaType* actualType = nullptr;
    bool ok = false;

    do {
        std::wstring wpath = utf8ToWide(path);
        hr = MFCreateSourceReaderFromURL(wpath.c_str(), nullptr, &reader);
        if (FAILED(hr)) { err = "MFCreateSourceReaderFromURL failed"; break; }

        hr = reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
        if (FAILED(hr)) { err = "SetStreamSelection(ALL, FALSE) failed"; break; }
        hr = reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), TRUE);
        if (FAILED(hr)) { err = "No audio stream in media file"; break; }

        hr = MFCreateMediaType(&partialType);
        if (FAILED(hr)) { err = "MFCreateMediaType failed"; break; }
        partialType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
        partialType->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
        partialType->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);

        hr = reader->SetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr, partialType);
        if (FAILED(hr)) { err = "Failed to configure PCM output on Media Foundation reader"; break; }

        hr = reader->GetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), &actualType);
        if (FAILED(hr)) { err = "GetCurrentMediaType failed"; break; }

        UINT32 channels = 0, sampleRate = 0, bits = 0;
        actualType->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &channels);
        actualType->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &sampleRate);
        actualType->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, &bits);
        if (channels == 0 || sampleRate == 0 || bits != 16) {
            err = "Unexpected decoded PCM media type from Media Foundation";
            break;
        }

        out.isFloat = false;
        out.channels = static_cast<int32_t>(channels);
        out.sampleRate = static_cast<int32_t>(sampleRate);
        out.int16Samples.clear();

        while (true) {
            DWORD flags = 0;
            IMFSample* sample = nullptr;
            hr = reader->ReadSample(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, nullptr, &flags, nullptr, &sample);
            if (FAILED(hr)) { err = "ReadSample failed"; break; }
            if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
                if (sample) sample->Release();
                ok = true;
                break;
            }
            if (sample) {
                IMFMediaBuffer* buf = nullptr;
                if (SUCCEEDED(sample->ConvertToContiguousBuffer(&buf)) && buf) {
                    BYTE* raw = nullptr;
                    DWORD curLen = 0;
                    if (SUCCEEDED(buf->Lock(&raw, nullptr, &curLen)) && raw && curLen >= 2) {
                        const size_t n = curLen / 2;
                        const size_t oldSz = out.int16Samples.size();
                        out.int16Samples.resize(oldSz + n);
                        std::memcpy(out.int16Samples.data() + oldSz, raw, n * sizeof(int16_t));
                        buf->Unlock();
                    }
                    buf->Release();
                }
                sample->Release();
            }
        }
    } while (false);

    if (actualType) actualType->Release();
    if (partialType) partialType->Release();
    if (reader) reader->Release();
    MFShutdown();
    if (comInit) CoUninitialize();
    return ok;
}
#endif

bool decodeMediaFile(const std::string& path, DecodedAudio& out, std::string& err) {
    std::string lower = path;
    std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (lower.size() >= 4 && lower.substr(lower.size() - 4) == ".wav") {
        std::vector<uint8_t> bytes;
        if (!readFileBytes(path, bytes, err)) return false;
        return decodeWav(bytes, out, err);
    }
#ifdef _WIN32
    return decodeWithMediaFoundation(path, out, err);
#else
    err = "Only .wav supported on non-Windows platforms in PC CLI";
    return false;
#endif
}

// --- Parity verification helpers ---

uint64_t fnvBytes(uint64_t h, const uint8_t* b, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        h ^= static_cast<uint64_t>(b[i]);
        h *= 0x100000001b3ULL;
    }
    return h;
}

uint64_t fnvInt(uint64_t h, int32_t v) {
    uint32_t u = static_cast<uint32_t>(v);
    for (int s = 0; s < 32; s += 8) {
        h ^= static_cast<uint64_t>((u >> s) & 0xFFu);
        h *= 0x100000001b3ULL;
    }
    return h;
}

uint64_t fnv1aSnapshotEntries(const std::vector<sb::SnapshotEntry>& entries) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const auto& e : entries) {
        h = fnvBytes(h, reinterpret_cast<const uint8_t*>(e.id.data()), e.id.size());
        h = fnvInt(h, e.number);
        h = fnvInt(h, e.hidden ? 1 : 0);
        h = fnvInt(h, e.score);
        h = fnvInt(h, e.segment.frames);
        h = fnvInt(h, static_cast<int32_t>(e.segment.durationMs));
        h = fnvInt(h, static_cast<int32_t>(e.segment.hashes.size()));
        for (int32_t v : e.segment.hashes) h = fnvInt(h, v);
        for (int32_t v : e.segment.times) h = fnvInt(h, v);
    }
    return h;
}

// Minimal SHA-256 (for exact Snapshot.write byte-for-byte comparison with Java)
std::string sha256Hex(const std::vector<uint8_t>& msg) {
    static const uint32_t k[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
    };
    auto rotr = [](uint32_t x, uint32_t n) { return (x >> n) | (x << (32u - n)); };

    uint64_t bitLen = static_cast<uint64_t>(msg.size()) * 8ull;
    std::vector<uint8_t> buf = msg;
    buf.push_back(0x80);
    while ((buf.size() % 64) != 56) buf.push_back(0);
    for (int i = 7; i >= 0; --i) buf.push_back(static_cast<uint8_t>((bitLen >> (i * 8)) & 0xFF));

    uint32_t h[8] = {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    };

    for (size_t off = 0; off < buf.size(); off += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; ++i) {
            w[i] = (static_cast<uint32_t>(buf[off + i * 4]) << 24) |
                   (static_cast<uint32_t>(buf[off + i * 4 + 1]) << 16) |
                   (static_cast<uint32_t>(buf[off + i * 4 + 2]) << 8) |
                   (static_cast<uint32_t>(buf[off + i * 4 + 3]));
        }
        for (int i = 16; i < 64; ++i) {
            uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int i = 0; i < 64; ++i) {
            uint32_t S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            uint32_t ch = (e & f) ^ ((~e) & g);
            uint32_t t1 = hh + S1 + ch + k[i] + w[i];
            uint32_t S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = S0 + maj;
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d;
        h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
    }

    std::ostringstream oss;
    oss << std::hex << std::setfill('0');
    for (int i = 0; i < 8; ++i) oss << std::setw(8) << h[i];
    return oss.str();
}

std::string formatMatches(const std::vector<sb::Match>& matches) {
    std::ostringstream oss;
    oss << matches.size();
    for (const auto& m : matches) {
        oss << '|' << m.segmentId << ',' << m.segmentName << ','
            << m.startMs << ',' << m.endMs << ',' << m.votes << ',' << (m.partial ? 1 : 0);
    }
    return oss.str();
}

std::vector<std::string> split(const std::string& s, char delim) {
    std::vector<std::string> parts;
    std::stringstream ss(s);
    std::string item;
    while (std::getline(ss, item, delim)) parts.push_back(item);
    return parts;
}

std::vector<int16_t> readRawPcm(const std::string& path) {
    std::vector<uint8_t> bytes;
    std::string err;
    if (!readFileBytes(path, bytes, err)) return {};
    const size_t n = bytes.size() / 2;
    std::vector<int16_t> pcm(n);
    for (size_t i = 0; i < n; ++i) {
        pcm[i] = static_cast<int16_t>(rd16(bytes.data() + i * 2));
    }
    return pcm;
}

sb::Strictness parseStrictness(const std::string& s) {
    if (s == "LOOSE" || s == "loose") return sb::Strictness::Loose;
    if (s == "STRICT" || s == "strict") return sb::Strictness::Strict;
    return sb::Strictness::Normal;
}

int runScan(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << "Usage: sb_cli scan <db.bin> <audio.wav|video.mp4> [--strictness loose|normal|strict] [--no-retimed]\n";
        return 1;
    }
    const std::string dbPath = argv[2];
    const std::string mediaPath = argv[3];
    sb::Strictness strict = sb::Strictness::Normal;
    bool retimed = true;

    for (int i = 4; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--strictness" && i + 1 < argc) {
            strict = parseStrictness(argv[++i]);
        } else if (arg == "--no-retimed") {
            retimed = false;
        }
    }

    std::vector<uint8_t> dbBytes;
    std::string err;
    if (!readFileBytes(dbPath, dbBytes, err)) {
        std::cerr << "Error: " << err << "\n";
        return 1;
    }

    sb::SponsorBlockEngine engine;
    auto t0 = std::chrono::steady_clock::now();
    if (!engine.loadSnapshotFromMemory(dbBytes.data(), dbBytes.size(), &err)) {
        std::cerr << "Snapshot load error: " << err << "\n";
        return 1;
    }
    auto t1 = std::chrono::steady_clock::now();
    auto st = engine.stats();

    DecodedAudio audio;
    if (!decodeMediaFile(mediaPath, audio, err)) {
        std::cerr << "Audio decode error: " << err << "\n";
        return 1;
    }
    auto t2 = std::chrono::steady_clock::now();

    std::vector<sb::SkipInterval> intervals = audio.isFloat
        ? engine.analyzePcmFloat(audio.floatSamples.data(), audio.frameCount(), audio.sampleRate, audio.channels, strict, retimed)
        : engine.analyzePcmInt16(audio.int16Samples.data(), audio.frameCount(), audio.sampleRate, audio.channels, strict, retimed);
    auto t3 = std::chrono::steady_clock::now();

    auto ms = [](auto a, auto b) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(b - a).count();
    };

    std::cout << "DB: version=" << st.snapshotVersion
              << " entries=" << st.totalSnapshotEntries
              << " active=" << st.activeSegments
              << " indexedHashes=" << st.indexedHashes
              << " (" << ms(t0, t1) << " ms)\n";
    std::cout << "Audio: " << audio.sampleRate << " Hz, " << audio.channels << " ch, "
              << audio.frameCount() << " frames ("
              << std::fixed << std::setprecision(2)
              << (static_cast<double>(audio.frameCount()) / audio.sampleRate)
              << " s), decode=" << ms(t1, t2) << " ms, match=" << ms(t2, t3) << " ms\n";

    if (intervals.empty()) {
        std::cout << "Matches: 0 (clean)\n";
    } else {
        std::cout << "Matches: " << intervals.size() << "\n";
        for (const auto& iv : intervals) {
            std::cout << "  [" << std::fixed << std::setprecision(3) << iv.startSec
                      << "s, " << iv.endSec << "s]  (" << iv.startMs << ".." << iv.endMs << " ms)  "
                      << iv.segmentName << " id=" << iv.segmentId
                      << " votes=" << iv.votes
                      << (iv.partial ? " [partial]" : "") << "\n";
        }
    }
    return 0;
}

int runParity(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << "Usage: sb_cli parity <db.bin> <parity_dir>\n";
        return 1;
    }
    const std::string dbPath = argv[2];
    const std::string dir = argv[3];

    int passed = 0;
    int failed = 0;
    auto check = [&](bool cond, const std::string& label, const std::string& detail = "") {
        if (cond) {
            ++passed;
            std::cout << "  [PASS] " << label << (detail.empty() ? "" : (" — " + detail)) << "\n";
        } else {
            ++failed;
            std::cout << "  [FAIL] " << label << (detail.empty() ? "" : (" — " + detail)) << "\n";
        }
    };

    // Read live db.bin
    std::vector<uint8_t> dbBytes;
    std::string err;
    if (!readFileBytes(dbPath, dbBytes, err)) {
        std::cerr << err << "\n";
        return 1;
    }
    auto liveParsed = sb::readSnapshot(dbBytes.data(), dbBytes.size());
    check(liveParsed.ok, "Live db.bin readSnapshot ok", "entries=" + std::to_string(liveParsed.entries.size()));
    sb::Index liveIndex = sb::Index::buildFromSnapshot(liveParsed.entries, false);

    // Run C++ unit checks mirroring SnapshotTest.java
    {
        sb::Segment s;
        s.id = "x"; s.name = "x"; s.durationMs = 4200; s.frames = 131;
        s.hashes = {1, 2, 3}; s.times = {0, 5, 9};
        sb::SnapshotEntry e{"839c0a7c-9726-4991-9965-e17917f26124", 12, true, -1, s};
        auto bytes = sb::writeSnapshot({e});
        auto rd = sb::readSnapshot(bytes.data(), bytes.size());
        check(rd.ok && rd.entries.size() == 1 && rd.entries[0].id == e.id &&
              rd.entries[0].number == 12 && rd.entries[0].hidden && rd.entries[0].score == -1 &&
              rd.entries[0].segment.name == "ad12" && rd.entries[0].segment.hashes == s.hashes &&
              rd.entries[0].segment.times == s.times,
              "SnapshotTest: writesAndReadsBack");

        // Truncated tail
        sb::Segment s2; s2.id = "x"; s2.name = "x"; s2.durationMs = 1000; s2.frames = 31;
        s2.hashes = {1, 2}; s2.times = {0, 1};
        auto b2 = sb::writeSnapshot({
            {"00000000-0000-4000-8000-000000000001", 1, false, 0, s2},
            {"00000000-0000-4000-8000-000000000002", 2, false, 0, s2}
        });
        auto rdTrunc = sb::readSnapshot(b2.data(), b2.size() - 4);
        check(rdTrunc.ok && rdTrunc.entries.size() == 1, "SnapshotTest: ignoresATruncatedTail");

        // Impossible hash (-1)
        sb::Segment bad; bad.durationMs = 2000; bad.frames = 62; bad.hashes = {-1, 2}; bad.times = {0, 1};
        sb::Segment good; good.durationMs = 2000; good.frames = 62; good.hashes = {1, 2}; good.times = {0, 1};
        auto b3 = sb::writeSnapshot({
            {"00000000-0000-4000-8000-000000000001", 1, false, 0, bad},
            {"00000000-0000-4000-8000-000000000002", 2, false, 0, good}
        });
        auto rdBad = sb::readSnapshot(b3.data(), b3.size());
        check(rdBad.ok && rdBad.entries.size() == 1 && rdBad.entries[0].number == 2,
              "SnapshotTest: skipsARecordWithAnImpossibleHash");

        // Over hash limit (6001)
        sb::Segment big; big.durationMs = 2000; big.frames = 62;
        big.hashes.assign(6001, 1); big.times.assign(6001, 0);
        auto b4 = sb::writeSnapshot({
            {"00000000-0000-4000-8000-000000000001", 1, false, 0, big},
            {"00000000-0000-4000-8000-000000000002", 2, false, 0, good}
        });
        auto rdBig = sb::readSnapshot(b4.data(), b4.size());
        check(rdBig.ok && rdBig.entries.size() == 1 && rdBig.entries[0].number == 2,
              "SnapshotTest: skipsARecordOverTheHashLimit");

        // Steady tone repeated hash filter (> 8 repeats)
        sb::Segment tone; tone.id = "3"; tone.name = "tone"; tone.durationMs = 29000; tone.frames = 900;
        const int32_t th = sb::makeHash(100, 120, 5);
        tone.hashes.assign(900, th);
        tone.times.resize(900);
        for (int i = 0; i < 900; ++i) tone.times[static_cast<size_t>(i)] = i;
        sb::Print steady; steady.hashes = tone.hashes; steady.times = tone.times; steady.frames = 900;
        sb::Index toneIdx = sb::Index::build({tone});
        check(sb::matchPrint(toneIdx, steady, sb::Strictness::Normal).empty(),
              "MatcherTest: leavesOutAHashRepeatedAcrossTheWholeAd");
    }

    // Parse Java manifest and verify 100% bit-for-bit parity on every single record
    std::ifstream mf(dir + "/manifest.txt");
    if (!mf) {
        std::cerr << "Cannot open manifest.txt in " << dir << "\n";
        return 1;
    }

    std::string line;
    while (std::getline(mf, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) continue;
        auto cols = split(line, '|');
        if (cols[0] == "LIVE_DB") {
            const size_t jEntries = std::stoull(cols[2]);
            const int jHidden = std::stoi(cols[3]);
            const uint64_t jTotalHashes = std::stoull(cols[4]);
            const std::string jFnv = cols[5];
            const std::string jSha = cols[6];
            const size_t jVisible = std::stoull(cols[7]);

            uint64_t cTotalHashes = 0;
            int cHidden = 0;
            for (const auto& e : liveParsed.entries) {
                cTotalHashes += e.segment.hashes.size();
                if (e.hidden) ++cHidden;
            }
            std::ostringstream fnvOss;
            fnvOss << std::hex << std::setfill('0') << std::setw(16) << fnv1aSnapshotEntries(liveParsed.entries);
            std::vector<uint8_t> cRewritten = sb::writeSnapshot(liveParsed.entries);
            std::string cSha = sha256Hex(cRewritten);

            check(liveParsed.entries.size() == jEntries && cHidden == jHidden &&
                  cTotalHashes == jTotalHashes && liveIndex.segmentCount() == jVisible &&
                  fnvOss.str() == jFnv && cSha == jSha,
                  "Parity LIVE db.bin parse + writeSnapshot",
                  "entries=" + std::to_string(liveParsed.entries.size()) +
                  " visible=" + std::to_string(liveIndex.segmentCount()) +
                  " hashes=" + std::to_string(cTotalHashes) +
                  " fnv=" + fnvOss.str() + " sha256=" + cSha.substr(0, 16) + "...");
        } else if (cols[0] == "CASE") {
            const std::string name = cols[1];
            const std::string snapFile = cols[2];
            const sb::Strictness strict = parseStrictness(cols[3]);
            const bool retimed = (cols[4] == "1");
            const int32_t jFrames = std::stoi(cols[5]);
            const int32_t jPeaks = std::stoi(cols[6]);
            const int32_t jCount = std::stoi(cols[7]);
            // Note: matches format itself contains '|' separators, so reconstruct match strings carefully
            // Wait: formatMatches uses '|' inside! Let's re-parse cleanly from cols!
            // Actually count how many items are in matchStr1 and matchStr2:
            const size_t nM1 = (cols[8] == "NONE") ? 0 : std::stoull(cols[8]);
            std::string jMatch1 = cols[8];
            size_t idxCol = 9;
            if (cols[8] != "NONE") {
                for (size_t k = 0; k < nM1; ++k) jMatch1 += "|" + cols[idxCol++];
            }
            const size_t nM2 = std::stoull(cols[idxCol]);
            std::string jMatch2 = cols[idxCol++];
            for (size_t k = 0; k < nM2; ++k) jMatch2 += "|" + cols[idxCol++];

            // 1. Compute C++ landmarks and compare EVERY SINGLE (hash, time) against Java print_<name>.bin
            auto pcm = readRawPcm(dir + "/pcm_" + name + ".raw");
            sb::Print cp = sb::computeLandmarks(pcm.data(), pcm.size());

            std::vector<uint8_t> jpBytes;
            readFileBytes(dir + "/print_" + name + ".bin", jpBytes, err);
            int32_t jpFrames = static_cast<int32_t>(rd32(jpBytes.data()));
            int32_t jpPeaks = static_cast<int32_t>(rd32(jpBytes.data() + 4));
            int32_t jpCount = static_cast<int32_t>(rd32(jpBytes.data() + 8));

            bool printExact = (cp.frames == jFrames && cp.peaks == jPeaks && cp.count() == jCount &&
                               cp.frames == jpFrames && cp.peaks == jpPeaks && cp.count() == jpCount);
            int mismatchCount = 0;
            if (printExact) {
                const uint8_t* hPtr = jpBytes.data() + 12;
                const uint8_t* tPtr = hPtr + static_cast<size_t>(jpCount) * 4;
                for (int32_t i = 0; i < jpCount; ++i) {
                    int32_t jh = static_cast<int32_t>(rd32(hPtr + static_cast<size_t>(i) * 4));
                    int32_t jt = static_cast<int32_t>(rd32(tPtr + static_cast<size_t>(i) * 4));
                    if (cp.hashes[static_cast<size_t>(i)] != jh || cp.times[static_cast<size_t>(i)] != jt) {
                        ++mismatchCount;
                        printExact = false;
                    }
                }
            }
            check(printExact, "Parity Landmarks [" + name + "]",
                  "frames=" + std::to_string(cp.frames) + "/" + std::to_string(jFrames) +
                  " peaks=" + std::to_string(cp.peaks) + "/" + std::to_string(jPeaks) +
                  " hashes=" + std::to_string(cp.count()) + "/" + std::to_string(jCount) +
                  (mismatchCount ? (" mismatches=" + std::to_string(mismatchCount)) : " (100% bit-exact)"));

            // 2. Compare synthetic snapshot scan matches
            if (!snapFile.empty()) {
                std::vector<uint8_t> snapBytes;
                readFileBytes(dir + "/" + snapFile, snapBytes, err);
                auto snapRd = sb::readSnapshot(snapBytes.data(), snapBytes.size());
                sb::Index idx = sb::Index::buildFromSnapshot(snapRd.entries, false);
                auto cMatches = sb::scanPcm8k(idx, pcm.data(), pcm.size(), strict, retimed);
                std::string cMatchStr = formatMatches(cMatches);
                check(cMatchStr == jMatch1, "Parity Scanner.scan [" + name + "]",
                      "C++=" + cMatchStr + (cMatchStr == jMatch1 ? "" : (" vs Java=" + jMatch1)));
            }

            // 3. Compare live db.bin scan matches
            auto cLiveMatches = sb::scanPcm8k(liveIndex, pcm.data(), pcm.size(), sb::Strictness::Normal, false);
            std::string cLiveStr = formatMatches(cLiveMatches);
            check(cLiveStr == jMatch2, "Parity LIVE db.bin scan [" + name + "]", "result=" + cLiveStr);
        } else if (cols[0] == "SLICE_CASE") {
            const int32_t jFrames = std::stoi(cols[1]);
            const size_t jHashes = std::stoull(cols[2]);
            const size_t nM = std::stoull(cols[3]);
            std::string jMatch = cols[3];
            for (size_t k = 0; k < nM; ++k) jMatch += "|" + cols[4 + k];

            auto pcm = readRawPcm(dir + "/pcm_slice_src.raw");
            sb::Print full = sb::computeLandmarks(pcm.data(), pcm.size());
            sb::Segment cut = sb::Segment::cut("cut-id", "cut", full, 8000, 20000);
            sb::Index idx = sb::Index::build({cut});
            auto matches = sb::matchPrint(idx, full, sb::Strictness::Strict);
            std::string cMatch = formatMatches(matches);
            check(cut.frames == jFrames && cut.hashes.size() == jHashes && cMatch == jMatch,
                  "Parity Segment.cut + STRICT match",
                  "frames=" + std::to_string(cut.frames) + " hashes=" + std::to_string(cut.hashes.size()) + " match=" + cMatch);
        } else if (cols[0] == "STREAM_CASE") {
            const size_t nM = std::stoull(cols[1]);
            std::string jMatch = cols[1];
            for (size_t k = 0; k < nM; ++k) jMatch += "|" + cols[2 + k];

            std::vector<uint8_t> snapBytes;
            readFileBytes(dir + "/snap_ad12.bin", snapBytes, err);
            auto snapRd = sb::readSnapshot(snapBytes.data(), snapBytes.size());
            sb::Index idx = sb::Index::buildFromSnapshot(snapRd.entries, false);
            auto pcm = readRawPcm(dir + "/pcm_stream.raw");

            sb::StreamScanner sc(idx, sb::Strictness::Normal);
            const size_t piece = sb::kSampleRate / 50;
            std::vector<sb::Match> found;
            for (size_t at = 0; at < pcm.size(); at += piece) {
                const size_t n = std::min(piece, pcm.size() - at);
                sc.feed(pcm.data() + at, n);
                auto chunk = sc.poll();
                found.insert(found.end(), chunk.begin(), chunk.end());
            }
            std::string cMatch = formatMatches(found);
            check(cMatch == jMatch, "Parity StreamScanner",
                  "C++=" + cMatch + (cMatch == jMatch ? "" : (" vs Java=" + jMatch)));
        } else if (cols[0] == "STRETCH_CASE") {
            const size_t jLen = std::stoull(cols[1]);
            auto src = readRawPcm(dir + "/pcm_sped_up.raw");
            auto jOut = readRawPcm(dir + "/stretch_105.raw");
            auto cOut = sb::stretchPcm(src.data(), src.size(), 1.05f);
            bool exact = (cOut.size() == jLen && cOut == jOut);
            check(exact, "Parity Scanner.stretch(1.05f)",
                  "samples=" + std::to_string(cOut.size()) + "/" + std::to_string(jLen) +
                  (exact ? " (100% bit-exact)" : " MISMATCH"));
        }
    }

    std::cout << "\n=== PARITY SUMMARY: " << passed << " passed, " << failed << " failed ===\n";
    return failed == 0 ? 0 : 2;
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "TTCustomMod SponsorBlock C++17 CLI\n"
                  << "Commands:\n"
                  << "  sb_cli scan   <db.bin> <audio.wav|video.mp4> [--strictness loose|normal|strict] [--no-retimed]\n"
                  << "  sb_cli parity <db.bin> <parity_dir>\n";
        return 1;
    }
    const std::string cmd = argv[1];
    if (cmd == "scan") return runScan(argc, argv);
    if (cmd == "parity") return runParity(argc, argv);
    std::cerr << "Unknown command: " << cmd << "\n";
    return 1;
}
