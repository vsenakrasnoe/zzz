<#
.SYNOPSIS
    Injects TTCustomMod.dylib into a decrypted TikTok iOS .ipa and patches
    Payload/TikTok.app/TikTok with a valid 64-bit Mach-O LC_LOAD_DYLIB command
    ready for 1-tap re-signing in E-Sign.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\inject_ipa.ps1
#>

param(
    [string]$DownloadsDir = "C:\Users\f\Downloads",
    [string]$InputIpaPath = "",
    [string]$DylibOrZipPath = "",
    [string]$OutputIpaPath = "C:\Users\f\Downloads\TikTok_48.3.0_TTMod.ipa"
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# 1. Auto-discover decrypted TikTok 48.3.0 IPA in Downloads
if ([string]::IsNullOrWhiteSpace($InputIpaPath)) {
    $ipaCandidate = Get-ChildItem -Path $DownloadsDir -File -Filter "*.ipa" |
        Where-Object { $_.Name -match '(48\.3\.0|musically)' -and $_.FullName -ne $OutputIpaPath } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $ipaCandidate) {
        throw "Could not find decrypted TikTok IPA (*48.3.0*.ipa / *musically*.ipa) in $DownloadsDir"
    }
    $InputIpaPath = $ipaCandidate.FullName
}
if (-not (Test-Path $InputIpaPath)) {
    throw "Input IPA not found: $InputIpaPath"
}

# 2. Auto-discover TTCustomMod.dylib (prefer newest unzipped .dylib or TTCustomMod-ios-arm64*.zip)
$dylibBytes = $null
$dylibSourceDesc = ""

if ([string]::IsNullOrWhiteSpace($DylibOrZipPath)) {
    $candidates = New-Object System.Collections.Generic.List[object]

    Get-ChildItem -Path $DownloadsDir -Recurse -Depth 2 -File -Filter "TTCustomMod.dylib" -ErrorAction SilentlyContinue |
        ForEach-Object { $candidates.Add($_) }
    Get-ChildItem -Path $DownloadsDir -File -Filter "TTCustomMod-ios-arm64*.zip" -ErrorAction SilentlyContinue |
        ForEach-Object { $candidates.Add($_) }

    $picked = $candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $picked) {
        throw "Could not find TTCustomMod.dylib or TTCustomMod-ios-arm64*.zip in $DownloadsDir"
    }
    $DylibOrZipPath = $picked.FullName
}

if ($DylibOrZipPath -match '\.zip$') {
    $z = [System.IO.Compression.ZipFile]::OpenRead($DylibOrZipPath)
    try {
        $entry = $z.Entries | Where-Object { $_.Name -eq "TTCustomMod.dylib" } | Select-Object -First 1
        if (-not $entry) { throw "TTCustomMod.dylib not found inside $DylibOrZipPath" }
        $ms = New-Object System.IO.MemoryStream
        $s = $entry.Open()
        $s.CopyTo($ms)
        $s.Dispose()
        $dylibBytes = $ms.ToArray()
        $ms.Dispose()
        $dylibSourceDesc = "$DylibOrZipPath -> $($entry.FullName)"
    } finally {
        $z.Dispose()
    }
} else {
    $dylibBytes = [System.IO.File]::ReadAllBytes($DylibOrZipPath)
    $dylibSourceDesc = $DylibOrZipPath
}

Write-Host "Input IPA   : $InputIpaPath" -ForegroundColor Cyan
Write-Host "Input Dylib : $dylibSourceDesc ($($dylibBytes.Length) bytes)" -ForegroundColor Cyan
Write-Host "Output IPA  : $OutputIpaPath" -ForegroundColor Cyan

# 3. C# Mach-O 64-bit Injector & ZIP Central Directory Unix-Permission Fixer
$csharp = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public class MachOInjectionResult {
    public byte[] PatchedBytes;
    public string InjectedLoadPath;
    public bool AlreadyInjected;
    public bool HasFrameworksRpath;
    public uint OldNcmds;
    public uint NewNcmds;
    public uint OldSizeofcmds;
    public uint NewSizeofcmds;
    public uint FirstSectionOffset;
    public uint FreePaddingBefore;
    public uint AddedCmdSize;
    public List<string> LoadDylibs = new List<string>();
    public List<string> Rpaths = new List<string>();
}

public static class MachOInjector {
    private const uint MH_MAGIC_64 = 0xFEEDFACF;
    private const uint CPU_TYPE_ARM64 = 0x0100000C;
    private const uint MH_EXECUTE = 2;
    private const uint MH_DYLIB = 6;
    private const uint LC_LOAD_DYLIB = 0x0000000C;
    private const uint LC_ID_DYLIB = 0x0000000D;
    private const uint LC_LOAD_WEAK_DYLIB = 0x80000018;
    private const uint LC_REEXPORT_DYLIB = 0x8000001F;
    private const uint LC_SEGMENT_64 = 0x00000019;
    private const uint LC_RPATH = 0x8000001C;
    private const uint S_ZEROFILL = 0x01;

    public static string ValidateDylib(byte[] dylib) {
        if (dylib == null || dylib.Length < 64)
            throw new InvalidDataException("TTCustomMod.dylib is too small.");
        uint magic = BitConverter.ToUInt32(dylib, 0);
        uint cputype = BitConverter.ToUInt32(dylib, 4);
        uint filetype = BitConverter.ToUInt32(dylib, 12);
        if (magic != MH_MAGIC_64)
            throw new InvalidDataException(string.Format("TTCustomMod.dylib is not 64-bit Mach-O (magic=0x{0:X8}).", magic));
        if (cputype != CPU_TYPE_ARM64)
            throw new InvalidDataException(string.Format("TTCustomMod.dylib is not ARM64 (cputype=0x{0:X8}).", cputype));
        if (filetype != MH_DYLIB)
            throw new InvalidDataException(string.Format("TTCustomMod.dylib filetype={0} (expected MH_DYLIB=6).", filetype));

        uint ncmds = BitConverter.ToUInt32(dylib, 16);
        uint pos = 32;
        string idName = "(none)";
        for (uint i = 0; i < ncmds; i++) {
            uint cmd = BitConverter.ToUInt32(dylib, (int)pos);
            uint cmdsize = BitConverter.ToUInt32(dylib, (int)pos + 4);
            if (cmd == LC_ID_DYLIB) {
                uint strOff = BitConverter.ToUInt32(dylib, (int)pos + 8);
                idName = ReadCStr(dylib, (int)(pos + strOff), (int)(cmdsize - strOff));
                break;
            }
            pos += cmdsize;
        }
        return idName;
    }

    public static MachOInjectionResult InspectOrPatchExecutable(byte[] input, string dylibFileName, bool applyPatch) {
        if (input == null || input.Length < 64)
            throw new InvalidDataException("Executable binary is too small.");

        byte[] buf = (byte[])input.Clone();
        uint magic = BitConverter.ToUInt32(buf, 0);
        uint cputype = BitConverter.ToUInt32(buf, 4);
        uint filetype = BitConverter.ToUInt32(buf, 12);
        uint ncmds = BitConverter.ToUInt32(buf, 16);
        uint sizeofcmds = BitConverter.ToUInt32(buf, 20);

        if (magic != MH_MAGIC_64)
            throw new InvalidDataException(string.Format("Executable is not thin 64-bit Mach-O (magic=0x{0:X8}).", magic));
        if (cputype != CPU_TYPE_ARM64)
            throw new InvalidDataException(string.Format("Executable is not ARM64 (cputype=0x{0:X8}).", cputype));
        if (filetype != MH_EXECUTE)
            throw new InvalidDataException(string.Format("Unexpected executable filetype={0} (expected 2).", filetype));

        var res = new MachOInjectionResult {
            OldNcmds = ncmds,
            NewNcmds = ncmds,
            OldSizeofcmds = sizeofcmds,
            NewSizeofcmds = sizeofcmds
        };

        uint pos = 32;
        uint minSectOff = uint.MaxValue;
        for (uint i = 0; i < ncmds; i++) {
            if (pos + 8 > buf.Length)
                throw new InvalidDataException("Corrupt Mach-O load commands (out of bounds).");
            uint cmd = BitConverter.ToUInt32(buf, (int)pos);
            uint cmdsize = BitConverter.ToUInt32(buf, (int)pos + 4);
            if (cmdsize < 8 || (cmdsize % 8) != 0 || pos + cmdsize > 32 + sizeofcmds)
                throw new InvalidDataException(string.Format("Invalid load command size {0} at index {1}.", cmdsize, i));

            if (cmd == LC_SEGMENT_64) {
                uint nsects = BitConverter.ToUInt32(buf, (int)pos + 64);
                for (uint s = 0; s < nsects; s++) {
                    int sp = (int)pos + 72 + (int)(s * 80);
                    uint soff = BitConverter.ToUInt32(buf, sp + 48);
                    uint sflags = BitConverter.ToUInt32(buf, sp + 64);
                    if (soff > 0 && (sflags & 0xFF) != S_ZEROFILL && soff < minSectOff) {
                        minSectOff = soff;
                    }
                }
            } else if (cmd == LC_RPATH) {
                uint strOff = BitConverter.ToUInt32(buf, (int)pos + 8);
                string rp = ReadCStr(buf, (int)(pos + strOff), (int)(cmdsize - strOff));
                res.Rpaths.Add(rp);
                if (rp == "@executable_path/Frameworks") {
                    res.HasFrameworksRpath = true;
                }
            } else if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_REEXPORT_DYLIB) {
                uint strOff = BitConverter.ToUInt32(buf, (int)pos + 8);
                string lib = ReadCStr(buf, (int)(pos + strOff), (int)(cmdsize - strOff));
                res.LoadDylibs.Add(lib);
                if (lib.EndsWith("/" + dylibFileName, StringComparison.OrdinalIgnoreCase)) {
                    res.AlreadyInjected = true;
                    res.InjectedLoadPath = lib;
                }
            }
            pos += cmdsize;
        }

        if (pos != 32 + sizeofcmds)
            throw new InvalidDataException(string.Format("Mach-O sizeofcmds mismatch: walked {0}, header says {1}.", pos - 32, sizeofcmds));

        if (minSectOff == uint.MaxValue)
            throw new InvalidDataException("Could not locate first Mach-O section offset.");

        uint lcEnd = 32 + sizeofcmds;
        res.FirstSectionOffset = minSectOff;
        res.FreePaddingBefore = (minSectOff > lcEnd) ? (minSectOff - lcEnd) : 0;

        if (!applyPatch || res.AlreadyInjected) {
            res.PatchedBytes = buf;
            return res;
        }

        // Prefer @rpath/TTCustomMod.dylib when @executable_path/Frameworks is already in LC_RPATH
        string loadPath = res.HasFrameworksRpath
            ? ("@rpath/" + dylibFileName)
            : ("@executable_path/Frameworks/" + dylibFileName);

        byte[] pathUtf8 = Encoding.UTF8.GetBytes(loadPath);
        uint rawSize = 24u + (uint)pathUtf8.Length + 1u; // dylib_command header + NUL-terminated path
        uint cmdSize = (rawSize + 7u) & ~7u;             // 8-byte aligned for 64-bit Mach-O

        if (cmdSize > res.FreePaddingBefore)
            throw new InvalidDataException(string.Format("Not enough Mach-O header padding: need {0} bytes, have {1}.", cmdSize, res.FreePaddingBefore));

        // Verify target padding region is strictly zeroed before writing
        for (uint k = 0; k < cmdSize; k++) {
            if (buf[lcEnd + k] != 0)
                throw new InvalidDataException(string.Format("Non-zero byte 0x{0:X2} in Mach-O header padding at 0x{1:X}.", buf[lcEnd + k], lcEnd + k));
        }

        // Write struct dylib_command (LC_LOAD_DYLIB = 0x0C)
        WriteU32(buf, (int)lcEnd + 0,  LC_LOAD_DYLIB); // cmd
        WriteU32(buf, (int)lcEnd + 4,  cmdSize);       // cmdsize (8-byte aligned)
        WriteU32(buf, (int)lcEnd + 8,  24u);           // dylib.name.offset
        WriteU32(buf, (int)lcEnd + 12, 2u);            // dylib.timestamp
        WriteU32(buf, (int)lcEnd + 16, 0x00010000u);   // dylib.current_version (1.0.0)
        WriteU32(buf, (int)lcEnd + 20, 0x00010000u);   // dylib.compatibility_version (1.0.0)
        Buffer.BlockCopy(pathUtf8, 0, buf, (int)lcEnd + 24, pathUtf8.Length);
        // Remaining bytes up to cmdSize are already 0x00 (NUL terminator + alignment padding)

        // Update mach_header_64 ncmds & sizeofcmds
        uint newNcmds = ncmds + 1u;
        uint newSizeofcmds = sizeofcmds + cmdSize;
        WriteU32(buf, 16, newNcmds);
        WriteU32(buf, 20, newSizeofcmds);

        res.PatchedBytes = buf;
        res.InjectedLoadPath = loadPath;
        res.NewNcmds = newNcmds;
        res.NewSizeofcmds = newSizeofcmds;
        res.AddedCmdSize = cmdSize;
        res.LoadDylibs.Add(loadPath);
        return res;
    }

    // Ensures target entries in a ZIP Central Directory carry UNIX version_made_by (0x0314)
    // and valid executable mode (0100755 -> 0x81ED0000) so iOS/E-Sign unpacks them cleanly.
    public static Dictionary<string, string> FixUnixPermissionsInCentralDirectory(string zipPath, Dictionary<string, uint> targetModes) {
        var report = new Dictionary<string, string>();
        using (var fs = new FileStream(zipPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) {
            long len = fs.Length;
            int searchLen = (int)Math.Min(len, 65557);
            byte[] tail = new byte[searchLen];
            fs.Seek(len - searchLen, SeekOrigin.Begin);
            ReadExact(fs, tail, 0, searchLen);

            int eocdOff = -1;
            for (int i = searchLen - 22; i >= 0; i--) {
                if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
                    eocdOff = i;
                    break;
                }
            }
            if (eocdOff < 0) throw new InvalidDataException("ZIP EOCD signature not found.");

            uint cdSize = BitConverter.ToUInt32(tail, eocdOff + 12);
            uint cdOffset = BitConverter.ToUInt32(tail, eocdOff + 16);
            long cdStart = cdOffset;
            long cdEnd = cdStart + cdSize;

            // Handle ZIP64 EOCD if standard fields are 0xFFFFFFFF
            if (cdOffset == 0xFFFFFFFFu || cdSize == 0xFFFFFFFFu) {
                if (eocdOff >= 20 &&
                    tail[eocdOff - 20] == 0x50 && tail[eocdOff - 19] == 0x4B &&
                    tail[eocdOff - 18] == 0x06 && tail[eocdOff - 17] == 0x07) {
                    long z64EocdPos = BitConverter.ToInt64(tail, eocdOff - 12);
                    byte[] z64 = new byte[56];
                    fs.Seek(z64EocdPos, SeekOrigin.Begin);
                    ReadExact(fs, z64, 0, 56);
                    long z64CdSize = BitConverter.ToInt64(z64, 40);
                    long z64CdOffset = BitConverter.ToInt64(z64, 48);
                    cdStart = z64CdOffset;
                    cdEnd = cdStart + z64CdSize;
                }
            }

            long p = cdStart;
            byte[] hdr = new byte[46];
            while (p + 46 <= cdEnd) {
                fs.Seek(p, SeekOrigin.Begin);
                ReadExact(fs, hdr, 0, 46);
                if (hdr[0] != 0x50 || hdr[1] != 0x4B || hdr[2] != 0x01 || hdr[3] != 0x02)
                    break;

                ushort nameLen = BitConverter.ToUInt16(hdr, 28);
                ushort extraLen = BitConverter.ToUInt16(hdr, 30);
                ushort commentLen = BitConverter.ToUInt16(hdr, 32);

                byte[] nameBytes = new byte[nameLen];
                ReadExact(fs, nameBytes, 0, nameLen);
                string entryName = Encoding.UTF8.GetString(nameBytes);

                uint desiredExtAttr;
                if (targetModes.TryGetValue(entryName, out desiredExtAttr)) {
                    byte verLow = hdr[4];
                    if (verLow < 20) verLow = 20;
                    fs.Seek(p + 4, SeekOrigin.Begin);
                    fs.WriteByte(verLow);
                    fs.WriteByte(3); // UNIX

                    byte[] attrBytes = BitConverter.GetBytes(desiredExtAttr);
                    fs.Seek(p + 38, SeekOrigin.Begin);
                    fs.Write(attrBytes, 0, 4);

                    report[entryName] = string.Format("madeBy=0x03{0:X2} extAttr=0x{1:X8}", verLow, desiredExtAttr);
                } else {
                    // Preserve UNIX host-OS byte (0x03) on untouched entries whose upper 16 bits hold POSIX mode
                    uint existingExtAttr = BitConverter.ToUInt32(hdr, 38);
                    if ((existingExtAttr >> 16) != 0 && hdr[5] != 3) {
                        fs.Seek(p + 5, SeekOrigin.Begin);
                        fs.WriteByte(3);
                    }
                }

                p += 46 + nameLen + extraLen + commentLen;
            }
        }
        return report;
    }

    private static void ReadExact(Stream s, byte[] buf, int off, int count) {
        int total = 0;
        while (total < count) {
            int n = s.Read(buf, off + total, count - total);
            if (n <= 0) throw new EndOfStreamException();
            total += n;
        }
    }

    private static void WriteU32(byte[] buf, int off, uint val) {
        buf[off + 0] = (byte)(val & 0xFF);
        buf[off + 1] = (byte)((val >> 8) & 0xFF);
        buf[off + 2] = (byte)((val >> 16) & 0xFF);
        buf[off + 3] = (byte)((val >> 24) & 0xFF);
    }

    private static string ReadCStr(byte[] b, int off, int maxLen) {
        int end = off;
        int limit = Math.Min(b.Length, off + maxLen);
        while (end < limit && b[end] != 0) end++;
        return Encoding.UTF8.GetString(b, off, end - off);
    }
}
'@
Add-Type -TypeDefinition $csharp

# 4. Validate TTCustomMod.dylib before touching the IPA
$dylibId = [MachOInjector]::ValidateDylib($dylibBytes)
Write-Host "Validated TTCustomMod.dylib: ARM64 MH_DYLIB, LC_ID_DYLIB = $dylibId" -ForegroundColor Green

# 5. Copy original IPA to output path (preserves 100% of untouched entries, symlinks & permissions)
$tmpOutPath = "$OutputIpaPath.tmp"
Remove-Item -Force -ErrorAction SilentlyContinue $tmpOutPath
Write-Host "Copying base IPA (preserving all existing files & permissions)..." -ForegroundColor Cyan
[System.IO.File]::Copy($InputIpaPath, $tmpOutPath, $true)

$execEntryName = "Payload/TikTok.app/TikTok"
$dylibEntryName = "Payload/TikTok.app/Frameworks/TTCustomMod.dylib"
$origExecExtAttr = [uint32]0x81ED4000L

try {
    $zip = [System.IO.Compression.ZipFile]::Open($tmpOutPath, [System.IO.Compression.ZipArchiveMode]::Update)
    try {
        # Locate main executable dynamically in case .app folder name ever varies
        $execEntry = $zip.GetEntry($execEntryName)
        if (-not $execEntry) {
            $execEntry = $zip.Entries | Where-Object { $_.FullName -match '^Payload/[^/]+\.app/TikTok$' } | Select-Object -First 1
            if (-not $execEntry) { throw "Could not find Payload/TikTok.app/TikTok inside IPA." }
            $execEntryName = $execEntry.FullName
            $appDir = $execEntryName.Substring(0, $execEntryName.LastIndexOf('/'))
            $dylibEntryName = "$appDir/Frameworks/TTCustomMod.dylib"
        }

        if ($execEntry.ExternalAttributes -ne 0) {
            $origExecExtAttr = [BitConverter]::ToUInt32([BitConverter]::GetBytes($execEntry.ExternalAttributes), 0)
        }
        $origExecTimestamp = $execEntry.LastWriteTime

        # Read executable bytes
        $ms = New-Object System.IO.MemoryStream
        $es = $execEntry.Open()
        $es.CopyTo($ms)
        $es.Dispose()
        $origExecBytes = $ms.ToArray()
        $ms.Dispose()

        # Patch Mach-O header with LC_LOAD_DYLIB
        $patchRes = [MachOInjector]::InspectOrPatchExecutable($origExecBytes, "TTCustomMod.dylib", $true)
        Write-Host ("Mach-O check : rpath_ok={0}, firstSection=0x{1:X}, freePadding={2} B" -f `
            $patchRes.HasFrameworksRpath, $patchRes.FirstSectionOffset, $patchRes.FreePaddingBefore) -ForegroundColor Cyan

        if ($patchRes.AlreadyInjected) {
            Write-Host "Mach-O already had LC_LOAD_DYLIB -> $($patchRes.InjectedLoadPath)" -ForegroundColor Yellow
        } else {
            Write-Host ("Mach-O patched: +LC_LOAD_DYLIB '{0}' ({1} B), ncmds {2}->{3}, sizeofcmds {4}->{5}" -f `
                $patchRes.InjectedLoadPath, $patchRes.AddedCmdSize, `
                $patchRes.OldNcmds, $patchRes.NewNcmds, `
                $patchRes.OldSizeofcmds, $patchRes.NewSizeofcmds) -ForegroundColor Green
        }

        # Replace executable entry cleanly
        $execEntry.Delete()
        $newExec = $zip.CreateEntry($execEntryName, [System.IO.Compression.CompressionLevel]::Optimal)
        $newExec.LastWriteTime = $origExecTimestamp
        $newExec.ExternalAttributes = [BitConverter]::ToInt32([BitConverter]::GetBytes($origExecExtAttr), 0)
        $ws = $newExec.Open()
        $ws.Write($patchRes.PatchedBytes, 0, $patchRes.PatchedBytes.Length)
        $ws.Dispose()

        # Place TTCustomMod.dylib into Payload/TikTok.app/Frameworks/TTCustomMod.dylib
        $existingDylib = $zip.GetEntry($dylibEntryName)
        if ($existingDylib) { $existingDylib.Delete() }
        $newDylib = $zip.CreateEntry($dylibEntryName, [System.IO.Compression.CompressionLevel]::Optimal)
        $newDylib.LastWriteTime = [DateTimeOffset]::Now
        $dylibExtAttr = [uint32]0x81ED0000L # UNIX regular file 0100755 (rwxr-xr-x)
        $newDylib.ExternalAttributes = [BitConverter]::ToInt32([BitConverter]::GetBytes($dylibExtAttr), 0)
        $ds = $newDylib.Open()
        $ds.Write($dylibBytes, 0, $dylibBytes.Length)
        $ds.Dispose()
    } finally {
        $zip.Dispose()
    }

    # Fix Central Directory UNIX version_made_by & external_file_attributes for both entries
    $modeMap = New-Object 'System.Collections.Generic.Dictionary[string,uint32]'
    $modeMap[$execEntryName] = $origExecExtAttr
    $modeMap[$dylibEntryName] = [uint32]0x81ED0000L
    $permReport = [MachOInjector]::FixUnixPermissionsInCentralDirectory($tmpOutPath, $modeMap)
    Write-Host "ZIP Central Directory Unix permissions fixed:" -ForegroundColor Green
    foreach ($kv in $permReport.GetEnumerator()) {
        Write-Host "  $($kv.Key) -> $($kv.Value)"
    }

    # Atomic move to final destination
    if (Test-Path $OutputIpaPath) { Remove-Item -Force $OutputIpaPath }
    Move-Item -Force $tmpOutPath $OutputIpaPath
} catch {
    Remove-Item -Force -ErrorAction SilentlyContinue $tmpOutPath
    throw
}

# 6. Full Readback Verification from the Final Output IPA
Write-Host "`n=== VERIFYING FINAL IPA: $OutputIpaPath ===" -ForegroundColor Cyan
$verifyZip = [System.IO.Compression.ZipFile]::OpenRead($OutputIpaPath)
try {
    $vDylib = $verifyZip.GetEntry($dylibEntryName)
    if (-not $vDylib) { throw "VERIFY FAIL: $dylibEntryName missing from output IPA!" }
    $vExec = $verifyZip.GetEntry($execEntryName)
    if (-not $vExec) { throw "VERIFY FAIL: $execEntryName missing from output IPA!" }

    # Verify dylib integrity inside final IPA
    $dms = New-Object System.IO.MemoryStream
    $dst = $vDylib.Open(); $dst.CopyTo($dms); $dst.Dispose()
    $verifyDylibId = [MachOInjector]::ValidateDylib($dms.ToArray())
    $dms.Dispose()

    # Verify patched executable Mach-O load commands inside final IPA
    $ems = New-Object System.IO.MemoryStream
    $est = $vExec.Open(); $est.CopyTo($ems); $est.Dispose()
    $verifyExec = [MachOInjector]::InspectOrPatchExecutable($ems.ToArray(), "TTCustomMod.dylib", $false)
    $ems.Dispose()

    if (-not $verifyExec.AlreadyInjected) {
        throw "VERIFY FAIL: LC_LOAD_DYLIB for TTCustomMod.dylib not found in final IPA executable!"
    }

    $outSizeMB = [Math]::Round((Get-Item $OutputIpaPath).Length / 1MB, 2)
    Write-Host "VERIFY OK : Output IPA size = $outSizeMB MB" -ForegroundColor Green
    Write-Host "VERIFY OK : $dylibEntryName ($($vDylib.Length) B, LC_ID_DYLIB=$verifyDylibId)" -ForegroundColor Green
    Write-Host ("VERIFY OK : $execEntryName (ncmds={0}, sizeofcmds={1}, freePaddingLeft={2} B)" -f `
        $verifyExec.OldNcmds, $verifyExec.OldSizeofcmds, $verifyExec.FreePaddingBefore) -ForegroundColor Green
    Write-Host "VERIFY OK : LC_RPATH entries:" -ForegroundColor Green
    foreach ($rp in $verifyExec.Rpaths) { Write-Host "  LC_RPATH      -> $rp" }
    Write-Host "VERIFY OK : LC_LOAD_DYLIB entries (last 4):" -ForegroundColor Green
    $verifyExec.LoadDylibs | Select-Object -Last 4 | ForEach-Object { Write-Host "  LC_LOAD_DYLIB -> $_" }
} finally {
    $verifyZip.Dispose()
}
