import io.github.midtano.tiktoksponsorblock.*;
import io.github.midtano.tiktoksponsorblock.Scanner;

import java.io.*;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.*;
import java.security.MessageDigest;
import java.util.*;

/**
 * Runs the ORIGINAL unmodified MidTano Java core on:
 *  1) The live downloaded db.bin snapshot (parsing + round-trip serialization + index build)
 *  2) All synthetic MatcherTest & SnapshotTest cases
 * Exports raw PCM buffers, snapshots, and exact golden fingerprints/hashes/matches for bit-for-bit C++17 verification.
 */
public class JavaParityHarness {
    private static final int SR = Landmarks.SAMPLE_RATE;

    private static short[] melody(long seed, int seconds, double gain) {
        Random random = new Random(seed);
        int n = seconds * SR;
        double[] out = new double[n];
        int at = 0;
        while (at < n) {
            int len = (int) (SR * (0.12 + random.nextDouble() * 0.35));
            int voices = 1 + random.nextInt(3);
            double[] freqs = new double[voices];
            for (int v = 0; v < voices; v++) freqs[v] = 150 * Math.pow(2, random.nextInt(36) / 12.0);
            for (int i = 0; i < len && at + i < n; i++) {
                double env = Math.min(1, i / 200.0) * Math.exp(-3.0 * i / len);
                double s = 0;
                for (int v = 0; v < voices; v++) {
                    s += Math.sin(2 * Math.PI * freqs[v] * i / SR) + 0.4 * Math.sin(4 * Math.PI * freqs[v] * i / SR);
                }
                out[at + i] += env * s / voices;
            }
            at += len;
        }
        short[] pcm = new short[n];
        for (int i = 0; i < n; i++) pcm[i] = (short) Math.max(-32768, Math.min(32767, out[i] * gain * 9000));
        return pcm;
    }

    private static short[] noise(long seed, int length, double level) {
        Random random = new Random(seed);
        short[] out = new short[length];
        double prev = 0;
        for (int i = 0; i < length; i++) {
            prev = 0.7 * prev + 0.3 * random.nextGaussian();
            out[i] = (short) Math.max(-32768, Math.min(32767, prev * level * 9000));
        }
        return out;
    }

    private static short[] mix(short[] base, short[] add, int offset) {
        short[] out = base.clone();
        for (int i = 0; i < add.length && offset + i < out.length; i++) {
            if (offset + i < 0) continue;
            out[offset + i] = (short) Math.max(-32768, Math.min(32767, out[offset + i] + add[i]));
        }
        return out;
    }

    private static short[] place(short[] content, short[] ad, int offsetSamples) {
        short[] out = new short[Math.max(content.length, offsetSamples + ad.length)];
        System.arraycopy(content, 0, out, 0, content.length);
        System.arraycopy(ad, 0, out, offsetSamples, ad.length);
        return out;
    }

    private static void writePcm(Path path, short[] pcm) throws IOException {
        ByteBuffer bb = ByteBuffer.allocate(pcm.length * 2).order(ByteOrder.LITTLE_ENDIAN);
        for (short s : pcm) bb.putShort(s);
        Files.write(path, bb.array());
    }

    private static void writeWav(Path path, short[] pcm, int sampleRate, int channels) throws IOException {
        int dataBytes = pcm.length * 2;
        ByteBuffer bb = ByteBuffer.allocate(44 + dataBytes).order(ByteOrder.LITTLE_ENDIAN);
        bb.put("RIFF".getBytes("ASCII"));
        bb.putInt(36 + dataBytes);
        bb.put("WAVE".getBytes("ASCII"));
        bb.put("fmt ".getBytes("ASCII"));
        bb.putInt(16);
        bb.putShort((short) 1); // PCM
        bb.putShort((short) channels);
        bb.putInt(sampleRate);
        bb.putInt(sampleRate * channels * 2);
        bb.putShort((short) (channels * 2));
        bb.putShort((short) 16);
        bb.put("data".getBytes("ASCII"));
        bb.putInt(dataBytes);
        for (short s : pcm) bb.putShort(s);
        Files.write(path, bb.array());
    }

    private static void writePrintBinary(Path path, Landmarks.Print print) throws IOException {
        ByteBuffer bb = ByteBuffer.allocate(12 + print.count * 8).order(ByteOrder.LITTLE_ENDIAN);
        bb.putInt(print.frames);
        bb.putInt(print.peaks);
        bb.putInt(print.count);
        for (int i = 0; i < print.count; i++) bb.putInt(print.hashes[i]);
        for (int i = 0; i < print.count; i++) bb.putInt(print.times[i]);
        Files.write(path, bb.array());
    }

    private static String sha256Hex(byte[] data) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        byte[] digest = md.digest(data);
        StringBuilder sb = new StringBuilder(64);
        for (byte b : digest) sb.append(String.format(Locale.ROOT, "%02x", b));
        return sb.toString();
    }

    private static String formatMatches(List<Matcher.Match> matches) {
        StringBuilder sb = new StringBuilder();
        sb.append(matches.size());
        for (Matcher.Match m : matches) {
            sb.append('|')
              .append(m.segment.id).append(',')
              .append(m.segment.name).append(',')
              .append(m.startMs).append(',')
              .append(m.endMs).append(',')
              .append(m.votes).append(',')
              .append(m.partial ? 1 : 0);
        }
        return sb.toString();
    }

    private static long fnv1aSnapshotEntries(List<Snapshot.Entry> entries) {
        long h = 0xcbf29ce484222325L;
        for (Snapshot.Entry e : entries) {
            h = fnvBytes(h, e.id.getBytes());
            h = fnvInt(h, e.number);
            h = fnvInt(h, e.hidden ? 1 : 0);
            h = fnvInt(h, e.score);
            h = fnvInt(h, e.segment.frames);
            h = fnvInt(h, (int) e.segment.durationMs);
            h = fnvInt(h, e.segment.hashes.length);
            for (int v : e.segment.hashes) h = fnvInt(h, v);
            for (int v : e.segment.times) h = fnvInt(h, v);
        }
        return h;
    }

    private static long fnvBytes(long h, byte[] b) {
        for (byte x : b) {
            h ^= (x & 0xFFL);
            h *= 0x100000001b3L;
        }
        return h;
    }

    private static long fnvInt(long h, int v) {
        for (int s = 0; s < 32; s += 8) {
            h ^= ((v >>> s) & 0xFFL);
            h *= 0x100000001b3L;
        }
        return h;
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("Usage: JavaParityHarness <db.bin> <out_dir>");
            System.exit(1);
        }
        Path dbPath = Paths.get(args[0]);
        Path outDir = Paths.get(args[1]);
        Files.createDirectories(outDir);

        List<String> manifest = new ArrayList<>();

        // 1. Live db.bin inspection & parity fingerprint
        byte[] dbBytes = Files.readAllBytes(dbPath);
        List<Snapshot.Entry> liveEntries = Snapshot.read(dbBytes);
        byte[] rewrittenLive = Snapshot.write(liveEntries);
        List<Segment> liveVisible = new ArrayList<>();
        long liveTotalHashes = 0;
        int liveHiddenCount = 0;
        for (Snapshot.Entry e : liveEntries) {
            liveTotalHashes += e.segment.hashes.length;
            if (e.hidden) liveHiddenCount++;
            else liveVisible.add(e.segment);
        }
        Matcher.Index liveIndex = Matcher.Index.build(liveVisible);
        manifest.add(String.format(Locale.ROOT,
            "LIVE_DB|%d|%d|%d|%d|%016x|%s|%d",
            dbBytes.length,
            liveEntries.size(),
            liveHiddenCount,
            liveTotalHashes,
            fnv1aSnapshotEntries(liveEntries),
            sha256Hex(rewrittenLive),
            liveIndex.segments.length));
        System.out.printf(Locale.ROOT,
            "[Java] Live db.bin: bytes=%d entries=%d visible=%d hidden=%d totalHashes=%d fnv=%016x%n",
            dbBytes.length, liveEntries.size(), liveVisible.size(), liveHiddenCount, liveTotalHashes,
            fnv1aSnapshotEntries(liveEntries));

        // 2. Build synthetic ad & test cases matching MatcherTest.java
        short[] ad12 = melody(7, 12, 1.0);
        short[] ad15 = melody(7, 15, 1.0);
        short[] ad8 = melody(7, 8, 1.0);

        Landmarks.Print pAd12 = Landmarks.compute(ad12, ad12.length);
        Landmarks.Print pAd15 = Landmarks.compute(ad15, ad15.length);
        Landmarks.Print pAd8 = Landmarks.compute(ad8, ad8.length);

        Segment seg12 = new Segment("00000000-0000-4000-8000-000000000012", "ad12",
                ad12.length * 1000L / SR,
                Arrays.copyOf(pAd12.hashes, pAd12.count),
                Arrays.copyOf(pAd12.times, pAd12.count),
                pAd12.frames);
        Segment seg15 = new Segment("00000000-0000-4000-8000-000000000015", "ad15",
                ad15.length * 1000L / SR,
                Arrays.copyOf(pAd15.hashes, pAd15.count),
                Arrays.copyOf(pAd15.times, pAd15.count),
                pAd15.frames);
        Segment seg8 = new Segment("00000000-0000-4000-8000-000000000008", "ad8",
                ad8.length * 1000L / SR,
                Arrays.copyOf(pAd8.hashes, pAd8.count),
                Arrays.copyOf(pAd8.times, pAd8.count),
                pAd8.frames);

        // Export synthetic snapshots for each ad + combined snapshot (for CLI demo too)
        List<Snapshot.Entry> synth12Entries = Collections.singletonList(
                new Snapshot.Entry(seg12.id, 12, false, 5, seg12));
        List<Snapshot.Entry> synth15Entries = Collections.singletonList(
                new Snapshot.Entry(seg15.id, 15, false, 3, seg15));
        List<Snapshot.Entry> synth8Entries = Collections.singletonList(
                new Snapshot.Entry(seg8.id, 8, false, 1, seg8));
        Files.write(outDir.resolve("snap_ad12.bin"), Snapshot.write(synth12Entries));
        Files.write(outDir.resolve("snap_ad15.bin"), Snapshot.write(synth15Entries));
        Files.write(outDir.resolve("snap_ad8.bin"), Snapshot.write(synth8Entries));

        // Combined snapshot: all live db.bin entries + synthetic ad12 (for full realistic CLI test!)
        List<Snapshot.Entry> combinedEntries = new ArrayList<>(liveEntries);
        combinedEntries.add(new Snapshot.Entry(seg12.id, 99999, false, 10, seg12));
        Files.write(outDir.resolve("combined_db.bin"), Snapshot.write(combinedEntries));

        // Test Case 1: Clean ad at 17s..29s inside 40s content
        short[] tcClean = place(melody(99, 40, 1.0), ad12, 17 * SR);
        // Test Case 2: Quiet ad (0.35x) at 5s..17s under loud noise (0.45) + speech-like melody (0.5)
        short[] quiet = melody(7, 12, 0.35);
        short[] tcNoisy = place(melody(99, 40, 1.0), quiet, 5 * SR);
        tcNoisy = mix(tcNoisy, noise(3, tcNoisy.length, 0.45), 0);
        tcNoisy = mix(tcNoisy, melody(1234, 40, 0.5), 0);
        // Test Case 3: Partial ad (first 7s of 15s ad) at 10s
        short[] half = Arrays.copyOfRange(ad15, 0, 7 * SR);
        short[] tcPartial = place(melody(99, 30, 1.0), half, 10 * SR);
        // Test Case 4: Two copies of 8s ad at 5s and 40s
        short[] tcTwo = place(place(melody(99, 60, 1.0), ad8, 5 * SR), ad8, 40 * SR);
        // Test Case 5: Sped-up copy (1/1.05x) at 10s -> requires retimed pass!
        short[] fast = Scanner.stretch(ad12, ad12.length, 1 / 1.05f);
        short[] tcSpedUp = place(melody(99, 40, 1.0), fast, 10 * SR);
        // Test Case 6: Unrelated video (false-positive check)
        short[] tcUnrelated = mix(melody(105, 45, 1.0), noise(105, 45 * SR, 0.3), 0);
        // Test Case 7: Slice cut test
        short[] tcSliceSrc = melody(11, 30, 1.0);
        // Test Case 8: StreamScanner test
        short[] tcStream = place(noise(1, 27 * SR, 0.3), ad12, 5 * SR);

        // Also save WAV files for end-to-end CLI scan tests (8kHz mono AND 48kHz stereo upsampled test!)
        writeWav(outDir.resolve("sample_clean_8k_mono.wav"), tcClean, SR, 1);
        writeWav(outDir.resolve("sample_noisy_8k_mono.wav"), tcNoisy, SR, 1);
        writeWav(outDir.resolve("sample_spedup_8k_mono.wav"), tcSpedUp, SR, 1);

        // 48kHz stereo WAV (6x linear upsample of tcClean to exercise C++ anti-aliased resampler & stereo downmixer)
        int n48 = tcClean.length * 6;
        short[] stereo48 = new short[n48 * 2];
        for (int i = 0; i < n48; i++) {
            double pos = i / 6.0;
            int a = (int) pos;
            double frac = pos - a;
            double s = (a + 1 < tcClean.length) ? (tcClean[a] * (1.0 - frac) + tcClean[a + 1] * frac) : tcClean[tcClean.length - 1];
            short v = (short) Math.max(-32768, Math.min(32767, Math.round(s)));
            stereo48[i * 2] = v;
            stereo48[i * 2 + 1] = v;
        }
        writeWav(outDir.resolve("sample_clean_48k_stereo.wav"), stereo48, 48000, 2);

        // Export all PCMs + exact Java prints + exact Java matches
        Object[][] cases = {
            {"ad12", ad12, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, false},
            {"clean", tcClean, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, true},
            {"noisy", tcNoisy, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, true},
            {"partial", tcPartial, "snap_ad15.bin", seg15, Matcher.Strictness.NORMAL, true},
            {"two_copies", tcTwo, "snap_ad8.bin", seg8, Matcher.Strictness.NORMAL, true},
            {"sped_up", tcSpedUp, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, true},
            {"unrelated", tcUnrelated, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, true},
            {"slice_src", tcSliceSrc, "", null, Matcher.Strictness.STRICT, false},
            {"stream", tcStream, "snap_ad12.bin", seg12, Matcher.Strictness.NORMAL, false}
        };

        for (Object[] c : cases) {
            String name = (String) c[0];
            short[] pcm = (short[]) c[1];
            String snapFile = (String) c[2];
            Segment seg = (Segment) c[3];
            Matcher.Strictness strict = (Matcher.Strictness) c[4];
            boolean retimed = (Boolean) c[5];

            writePcm(outDir.resolve("pcm_" + name + ".raw"), pcm);
            Landmarks.Print print = Landmarks.compute(pcm, pcm.length);
            writePrintBinary(outDir.resolve("print_" + name + ".bin"), print);

            String matchStr = "NONE";
            if (seg != null) {
                Matcher.Index idx = Matcher.Index.build(Collections.singletonList(seg));
                List<Matcher.Match> matches = Scanner.scan(idx, pcm, pcm.length, strict, retimed);
                matchStr = formatMatches(matches);
            }
            // Also match against LIVE db.bin!
            List<Matcher.Match> liveMatches = Scanner.scan(liveIndex, pcm, pcm.length, Matcher.Strictness.NORMAL, false);
            manifest.add(String.format(Locale.ROOT,
                "CASE|%s|%s|%s|%d|%d|%d|%d|%s|%s",
                name, snapFile, strict.name(), retimed ? 1 : 0,
                print.frames, print.peaks, print.count, matchStr, formatMatches(liveMatches)));
            System.out.printf(Locale.ROOT,
                "[Java] Case %-10s: frames=%4d peaks=%4d hashes=%5d matches=%s%n",
                name, print.frames, print.peaks, print.count, matchStr);
        }

        // Test Case: Segment.cut + STRICT match
        Landmarks.Print sliceFull = Landmarks.compute(tcSliceSrc, tcSliceSrc.length);
        Segment cutSeg = Segment.cut("cut-id", "cut", sliceFull, 8000, 20000);
        List<Matcher.Match> cutMatches = Matcher.match(
                Matcher.Index.build(Collections.singletonList(cutSeg)), sliceFull, Matcher.Strictness.STRICT);
        manifest.add("SLICE_CASE|" + cutSeg.frames + "|" + cutSeg.hashes.length + "|" + formatMatches(cutMatches));

        // Test Case: StreamScanner exact events
        Matcher.Index idx12 = Matcher.Index.build(Collections.singletonList(seg12));
        StreamScanner streamScanner = new StreamScanner(idx12, Matcher.Strictness.NORMAL);
        int piece = SR / 50;
        List<Matcher.Match> streamFound = new ArrayList<>();
        for (int at = 0; at < tcStream.length; at += piece) {
            int n = Math.min(piece, tcStream.length - at);
            streamScanner.feed(Arrays.copyOfRange(tcStream, at, at + n), n);
            streamFound.addAll(streamScanner.poll());
        }
        manifest.add("STREAM_CASE|" + formatMatches(streamFound));
        System.out.println("[Java] StreamScanner: " + formatMatches(streamFound));

        // Test Case: Scanner.stretch exact PCM parity
        short[] stretched105 = Scanner.stretch(tcSpedUp, tcSpedUp.length, 1.05f);
        writePcm(outDir.resolve("stretch_105.raw"), stretched105);
        manifest.add("STRETCH_CASE|" + stretched105.length);

        Files.write(outDir.resolve("manifest.txt"), manifest);
        System.out.println("[Java] Parity golden data written to " + outDir);
    }
}
