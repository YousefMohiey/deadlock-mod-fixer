#requires -Version 5.1
<#
Deadlock Mod Fixer
Fixes stale CompLock HUD files, missing citadel/addons search path and optionally
quarantines AMD-NR / OptiScaler files. All changes are backed up and can be undone.

Usage:
  Double-click Fix-DeadlockMods.cmd
  or:
  powershell -NoProfile -ExecutionPolicy Bypass -File Fix-DeadlockMods.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File Fix-DeadlockMods.ps1 -Mode RepairCompLock
  powershell -NoProfile -ExecutionPolicy Bypass -File Fix-DeadlockMods.ps1 -Mode RepairSafe
  powershell -NoProfile -ExecutionPolicy Bypass -File Fix-DeadlockMods.ps1 -Mode Diagnose -DryRun
  powershell -NoProfile -ExecutionPolicy Bypass -File Fix-DeadlockMods.ps1 -Mode Restore
#>
[CmdletBinding()]
param(
    [string]$GamePath,
    [ValidateSet('Interactive', 'Diagnose', 'RepairCompLock', 'RepairSafe', 'Restore')]
    [string]$Mode = 'Interactive',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$script:Version = '1.0.2'
$script:DryRun = [bool]$DryRun
$script:BackupRoot = Join-Path $env:LOCALAPPDATA 'DeadlockModFixer\backups'
$script:LogFile = Join-Path $env:LOCALAPPDATA 'DeadlockModFixer\last-run.log'
$script:Session = $null

function New-Session {
    $script:Session = [pscustomobject]@{
        BackupDir = $null
        Moves     = @()
        Modifies  = @()
        Notes     = @()
    }
}

function Initialize-Log {
    $dir = Split-Path -Parent $script:LogFile
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    try {
        Add-Content -LiteralPath $script:LogFile -Value ("`r`n=== Deadlock Mod Fixer {0} ({1}) ===" -f $script:Version, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -Encoding UTF8
    } catch { }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERR', 'STEP', 'PLAN')]
        [string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
    switch ($Level) {
        'OK'   { Write-Host $Message -ForegroundColor Green }
        'WARN' { Write-Host $Message -ForegroundColor Yellow }
        'ERR'  { Write-Host $Message -ForegroundColor Red }
        'STEP' { Write-Host ''; Write-Host $Message -ForegroundColor Cyan }
        'PLAN' { Write-Host $Message -ForegroundColor DarkYellow }
        default { Write-Host $Message }
    }
}

# ---------------------------------------------------------------------------
# Embedded read-only VPK inspector (C# 5 compatible for PowerShell 5.1)
# ---------------------------------------------------------------------------
if (-not ('DeadlockModFixer.VpkReader' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace DeadlockModFixer
{
    public class VpkSummary
    {
        public string Title = "";
        public string BuildDate = "";
        public bool HasHud = false;
        public bool HudHasToken = false;
        public string Error = "";
    }

    public static class VpkReader
    {
        private static uint U32(byte[] b, int o)
        {
            return (uint)(b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24));
        }

        private static ushort U16(byte[] b, int o)
        {
            return (ushort)(b[o] | (b[o + 1] << 8));
        }

        private static string ReadCString(byte[] b, ref int o)
        {
            if (o >= b.Length) return "";
            int start = o;
            while (o < b.Length && b[o] != 0) o++;
            string s = Encoding.UTF8.GetString(b, start, o - start);
            if (o < b.Length) o++;
            return s;
        }

        private static void ReadExact(Stream s, byte[] buffer, int count)
        {
            int got = 0;
            while (got < count)
            {
                int n = s.Read(buffer, got, count - got);
                if (n <= 0) throw new EndOfStreamException("Unexpected end of VPK");
                got += n;
            }
        }

        private static byte[] ReadEntry(Stream s, long dataStart, ushort archive, uint offset, uint length, byte[] preload)
        {
            if (archive != 0x7fff) return preload;
            if (length > 32 * 1024 * 1024) throw new InvalidDataException("VPK entry too large");
            byte[] data = new byte[preload.Length + (int)length];
            if (preload.Length > 0) Buffer.BlockCopy(preload, 0, data, 0, preload.Length);
            s.Position = dataStart + (long)offset;
            int got = preload.Length;
            while (got < data.Length)
            {
                int n = s.Read(data, got, data.Length - got);
                if (n <= 0) throw new EndOfStreamException("Unexpected end of VPK entry");
                got += n;
            }
            return data;
        }

        private static int FindBytes(byte[] data, int dataLength, byte[] pattern)
        {
            if (pattern.Length == 0 || dataLength < pattern.Length) return -1;
            int end = dataLength - pattern.Length;
            for (int i = 0; i <= end; i++)
            {
                bool ok = true;
                for (int j = 0; j < pattern.Length; j++)
                {
                    if (data[i + j] != pattern[j]) { ok = false; break; }
                }
                if (ok) return i;
            }
            return -1;
        }

        private static bool ContainsToken(byte[] data, string token)
        {
            if (data == null) return false;
            byte[] ascii = Encoding.UTF8.GetBytes(token);
            if (FindBytes(data, data.Length, ascii) >= 0) return true;
            byte[] wide = Encoding.Unicode.GetBytes(token);
            return FindBytes(data, data.Length, wide) >= 0;
        }

        public static VpkSummary Inspect(string path)
        {
            VpkSummary result = new VpkSummary();
            try
            {
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    byte[] header = new byte[28];
                    int got = fs.Read(header, 0, 28);
                    if (got < 12) { result.Error = "VPK header too small"; return result; }
                    uint sig = U32(header, 0);
                    uint version = U32(header, 4);
                    uint treeSize = U32(header, 8);
                    if (sig != 0x55aa1234) { result.Error = "Not a VPK file"; return result; }
                    if (version > 2) { result.Error = "Unsupported VPK version " + version; return result; }
                    if (treeSize > 64 * 1024 * 1024) { result.Error = "VPK tree too large"; return result; }
                    int headerSize = (version == 1) ? 12 : 28;
                    fs.Position = headerSize;
                    byte[] tree = new byte[treeSize];
                    ReadExact(fs, tree, (int)treeSize);
                    long dataStart = (long)headerSize + (long)treeSize;

                    byte[] titleBytes = null;
                    byte[] modinfoBytes = null;
                    byte[] hudBytes = null;
                    int o = 0;
                    string ext = ReadCString(tree, ref o);
                    while (ext.Length > 0)
                    {
                        string folder = ReadCString(tree, ref o);
                        while (folder.Length > 0)
                        {
                            string name = ReadCString(tree, ref o);
                            while (name.Length > 0)
                            {
                                if (o + 18 > tree.Length) break;
                                ushort preload = U16(tree, o + 4);
                                ushort archive = U16(tree, o + 6);
                                uint offset = U32(tree, o + 8);
                                uint length = U32(tree, o + 12);
                                o += 18;
                                if (o + preload > tree.Length) break;
                                byte[] pre = new byte[preload];
                                if (preload > 0) Buffer.BlockCopy(tree, o, pre, 0, preload);
                                o += preload;

                                string e = ext.ToLowerInvariant();
                                string n = name.ToLowerInvariant();
                                string f = folder.Trim().ToLowerInvariant().Replace('\\', '/');
                                if (e == "txt" && f.Length == 0 && n == "addoninfo" && titleBytes == null)
                                    titleBytes = ReadEntry(fs, dataStart, archive, offset, length, pre);
                                else if (e == "json" && f.Length == 0 && n == "modinfo" && modinfoBytes == null)
                                    modinfoBytes = ReadEntry(fs, dataStart, archive, offset, length, pre);
                                else if (e == "vxml_c" && f == "panorama/layout" && n == "hud" && hudBytes == null)
                                    hudBytes = ReadEntry(fs, dataStart, archive, offset, length, pre);

                                name = ReadCString(tree, ref o);
                            }
                            folder = ReadCString(tree, ref o);
                        }
                        ext = ReadCString(tree, ref o);
                    }

                    if (titleBytes != null)
                    {
                        string text = Encoding.UTF8.GetString(titleBytes);
                        Match m = Regex.Match(text, "addontitle\\s+\"([^\"]+)\"", RegexOptions.IgnoreCase);
                        if (m.Success) result.Title = m.Groups[1].Value;
                        Match d = Regex.Match(text, "buildDate\\s+\"([^\"]+)\"", RegexOptions.IgnoreCase);
                        if (d.Success) result.BuildDate = d.Groups[1].Value;
                    }
                    if (result.Title.Length == 0 && modinfoBytes != null)
                    {
                        string j = Encoding.UTF8.GetString(modinfoBytes);
                        Match m = Regex.Match(j, "\"(?:title|name)\"\\s*:\\s*\"([^\"]+)\"", RegexOptions.IgnoreCase);
                        if (m.Success) result.Title = m.Groups[1].Value;
                    }
                    result.HasHud = hudBytes != null;
                    if (hudBytes != null) result.HudHasToken = ContainsToken(hudBytes, "HideoutAltInteractProgress");
                }
            }
            catch (Exception ex)
            {
                result.Error = ex.Message;
            }
            return result;
        }

        public static bool FileContains(string path, string token)
        {
            try
            {
                byte[] pattern = Encoding.ASCII.GetBytes(token);
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    byte[] buffer = new byte[1024 * 1024 + pattern.Length];
                    int carry = 0;
                    while (true)
                    {
                        int n = fs.Read(buffer, carry, buffer.Length - carry);
                        if (n <= 0) break;
                        int total = carry + n;
                        if (FindBytes(buffer, total, pattern) >= 0) return true;
                        carry = Math.Min(pattern.Length - 1, total);
                        if (carry > 0) Buffer.BlockCopy(buffer, total - carry, buffer, 0, carry);
                    }
                }
            }
            catch { }
            return false;
        }
    }
}
'@
}

# ---------------------------------------------------------------------------
# Paths and game detection
# ---------------------------------------------------------------------------
function Test-GamePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $p = $Path.Trim().Trim('"')
    $client = [System.IO.Path]::Combine($p, 'game\citadel\bin\win64\client.dll')
    $exe = [System.IO.Path]::Combine($p, 'game\bin\win64\deadlock.exe')
    return (Test-Path -LiteralPath $client -PathType Leaf) -and (Test-Path -LiteralPath $exe -PathType Leaf)
}

function Get-SteamLibraries {
    $libs = @()
    $steam = $null
    try { $steam = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath } catch { }
    if ([string]::IsNullOrWhiteSpace($steam)) {
        try { $steam = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction Stop).InstallPath } catch { }
    }
    if (-not [string]::IsNullOrWhiteSpace($steam)) {
        $libs += $steam
        $vdf = [System.IO.Path]::Combine($steam, 'steamapps\libraryfolders.vdf')
        if (Test-Path -LiteralPath $vdf) {
            try {
                $text = Get-Content -LiteralPath $vdf -Raw -ErrorAction Stop
                foreach ($m in [regex]::Matches($text, '"path"\s+"([^"]+)"')) {
                    $libs += ($m.Groups[1].Value -replace '\\\\', '\')
                }
            } catch { }
        }
    }
    $libs += @(
        'C:\Program Files (x86)\Steam', 'C:\Program Files\Steam', 'C:\SteamLibrary',
        'D:\SteamLibrary', 'E:\SteamLibrary', 'F:\SteamLibrary', 'F:\Steam', 'D:\Steam', 'E:\Steam'
    )
    return @($libs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
}

function Find-DeadlockInstalls {
    $found = @()
    foreach ($lib in Get-SteamLibraries) {
        try {
            if ([string]::IsNullOrWhiteSpace($lib)) { continue }
            $root = [System.IO.Path]::GetPathRoot($lib)
            if ([string]::IsNullOrWhiteSpace($root)) { continue }
            if (-not (Test-Path -LiteralPath $root -ErrorAction SilentlyContinue)) { continue }
            $candidate = [System.IO.Path]::Combine($lib, 'steamapps\common\Deadlock')
            if ((Test-GamePath -Path $candidate) -and ($found -notcontains $candidate)) {
                $found += $candidate
            }
        } catch {
            continue
        }
    }
    return @($found)
}

function Resolve-GamePath {
    param([string]$Requested, [bool]$NonInteractive)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) {
        if (Test-GamePath -Path $Requested) { return $Requested.Trim().Trim('"') }
        throw "That path is not a Deadlock install folder (missing game\bin\win64\deadlock.exe or client.dll): $Requested"
    }
    $found = @(Find-DeadlockInstalls)
    if ($found.Count -eq 1) { return $found[0] }
    if ($found.Count -gt 1) {
        if ($NonInteractive) {
            Write-Log "Multiple Deadlock installs found; pass -GamePath explicitly:" 'WARN'
            foreach ($f in $found) { Write-Log "  $f" 'WARN' }
            return $null
        }
        Write-Host 'Multiple Deadlock installs found:' -ForegroundColor Yellow
        for ($i = 0; $i -lt $found.Count; $i++) { Write-Host ("  [{0}] {1}" -f ($i + 1), $found[$i]) }
        $pick = Read-Host ('Choose 1-{0}' -f $found.Count)
        $n = 0
        if ([int]::TryParse($pick, [ref]$n) -and $n -ge 1 -and $n -le $found.Count) { return $found[$n - 1] }
        return $null
    }
    if ($NonInteractive) { return $null }
    Write-Host 'Deadlock was not found automatically.' -ForegroundColor Yellow
    Write-Host 'Paste the Deadlock folder (the one containing game\ and steam_appid or deadlock.exe).'
    Write-Host 'Example: D:\SteamLibrary\steamapps\common\Deadlock'
    $typed = Read-Host 'Deadlock folder'
    if (-not [string]::IsNullOrWhiteSpace($typed)) {
        $typed = $typed.Trim().Trim('"')
        if (Test-GamePath -Path $typed) { return $typed }
        Write-Host 'That folder does not look like a Deadlock install.' -ForegroundColor Red
    }
    return $null
}

function Test-IsGameRunning {
    return [bool](Get-Process -Name 'deadlock' -ErrorAction SilentlyContinue)
}

function Wait-GameClosed {
    if (-not (Test-IsGameRunning)) { return }
    if ($Mode -ne 'Interactive') {
        throw 'Deadlock is running. Close the game completely, then run the fixer again.'
    }
    while ($true) {
        Write-Host ''
        Write-Host 'Deadlock is running. Close the game completely so files are not locked.' -ForegroundColor Yellow
        $answer = Read-Host 'Press Enter after closing Deadlock, or type Q to cancel'
        if ($answer -match '^\s*[Qq]\s*$') { throw 'Cancelled.' }
        if (-not (Test-IsGameRunning)) { return }
        Write-Host 'deadlock.exe is still running.' -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------------
# Backup helpers
# ---------------------------------------------------------------------------
function Ensure-BackupDir {
    if ($script:Session.BackupDir) { return $script:Session.BackupDir }
    if (-not (Test-Path -LiteralPath $script:BackupRoot)) {
        New-Item -ItemType Directory -Force -Path $script:BackupRoot | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dir = Join-Path $script:BackupRoot $stamp
    $suffix = 1
    while (Test-Path -LiteralPath $dir) {
        $dir = Join-Path $script:BackupRoot ("{0}-{1}" -f $stamp, $suffix)
        $suffix++
    }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:Session.BackupDir = $dir
    Write-Log "Backup folder: $dir" 'INFO'
    return $dir
}

function Move-ToBackup {
    param(
        [string]$Source,
        [string]$RelativePath,
        [string]$Reason
    )
    if ($script:DryRun) {
        Write-Log ("[DRY RUN] Would move: {0} ({1})" -f $Source, $Reason) 'PLAN'
        return
    }
    $backupDir = Ensure-BackupDir
    $dest = Join-Path $backupDir $RelativePath
    if (Test-Path -LiteralPath $dest) {
        $dest = $dest + '.' + (Get-Date -Format 'HHmmssfff')
    }
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    try {
        Move-Item -LiteralPath $Source -Destination $dest -Force -ErrorAction Stop
    }
    catch {
        Copy-Item -LiteralPath $Source -Destination $dest -Recurse -Force -ErrorAction Stop
        Remove-Item -LiteralPath $Source -Recurse -Force -ErrorAction Stop
    }
    $script:Session.Moves += [pscustomobject]@{ From = $Source; To = $dest; Reason = $Reason }
    Write-Log ("Moved: {0}  ({1})" -f (Split-Path -Leaf $Source), $Reason) 'OK'
}

function Backup-ModifiedFile {
    param(
        [string]$Path,
        [string]$RelativeBackupPath,
        [string]$Reason
    )
    if ($script:DryRun) { return }
    $backupDir = Ensure-BackupDir
    $dest = Join-Path $backupDir $RelativeBackupPath
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Copy-Item -LiteralPath $Path -Destination $dest -Force -ErrorAction Stop
    $script:Session.Modifies += [pscustomobject]@{ Original = $Path; Backup = $dest; Reason = $Reason }
}

function Write-ManifestFile {
    if ($script:DryRun) { return }
    if (-not $script:Session.BackupDir) { return }
    $manifest = [pscustomobject]@{
        Tool      = 'DeadlockModFixer'
        Version   = $script:Version
        Created   = (Get-Date).ToString('o')
        GamePath  = $script:GamePath
        Moves     = @($script:Session.Moves)
        Modifies  = @($script:Session.Modifies)
        Notes     = @($script:Session.Notes)
    }
    $path = Join-Path $script:Session.BackupDir 'manifest.json'
    $json = $manifest | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($path, $json + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    Write-Log "Backup manifest: $path" 'INFO'
}

# ---------------------------------------------------------------------------
# CompLock inspection and repair
# ---------------------------------------------------------------------------
function Get-CompLockPlan {
    param([string]$Game)
    $citadel = Join-Path $Game 'game\citadel'
    $addons = Join-Path $citadel 'addons'
    $gameInfo = Join-Path $citadel 'gameinfo.gi'
    $clientDll = Join-Path $citadel 'bin\win64\client.dll'

    $requiresHudToken = $false
    if (Test-Path -LiteralPath $clientDll) {
        try { $requiresHudToken = (Get-Item -LiteralPath $clientDll).LastWriteTime -ge [datetime]'2026-12-23T00:00:00' } catch { }
    }

    $complockPath = Join-Path $addons 'complock.json'
    $currentNames = @{}
    $missingCurrent = @()
    if (Test-Path -LiteralPath $complockPath) {
        try {
            $cj = Get-Content -LiteralPath $complockPath -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($cj.files) {
                foreach ($prop in $cj.files.PSObject.Properties) {
                    $name = [string]$prop.Name
                    $currentNames[$name.ToLowerInvariant()] = $name
                    if (-not (Test-Path -LiteralPath (Join-Path $addons $name))) { $missingCurrent += $name }
                }
            }
        } catch {
            Write-Log "Could not parse complock.json: $($_.Exception.Message)" 'WARN'
        }
    }

    $vpks = @()
    if (Test-Path -LiteralPath $addons) {
        foreach ($f in @(Get-ChildItem -LiteralPath $addons -Filter '*_dir.vpk' -File -ErrorAction SilentlyContinue)) {
            $summary = [DeadlockModFixer.VpkReader]::Inspect($f.FullName)
            $title = ''
            if ($summary.Title) { $title = ([string]$summary.Title).Trim() }
            $vpks += [pscustomobject]@{
                Name       = $f.Name
                Path       = $f.FullName
                Title      = $title
                TitleNorm  = $title.ToLowerInvariant()
                BuildDate  = [string]$summary.BuildDate
                HasHud     = [bool]$summary.HasHud
                HudHasToken = [bool]$summary.HudHasToken
                ParseError = [string]$summary.Error
                IsCurrent  = $currentNames.ContainsKey($f.Name.ToLowerInvariant())
                Modified   = $f.LastWriteTime
            }
        }
    }

    $reasons = @{}
    if ($requiresHudToken) {
        foreach ($v in $vpks) {
            if ($v.HasHud -and -not $v.HudHasToken) {
                $reasons[$v.Name.ToLowerInvariant()] = 'Old HUD layout missing HideoutAltInteractProgress'
            }
        }
    }

    $compTitles = @{}
    foreach ($v in @($vpks | Where-Object { $_.IsCurrent -and $_.TitleNorm })) {
        $compTitles[$v.TitleNorm] = $v.Title
    }
    foreach ($norm in @($compTitles.Keys)) {
        $group = @($vpks | Where-Object { $_.TitleNorm -eq $norm })
        $current = @($group | Where-Object { $_.IsCurrent })
        if ($current.Count -gt 0) {
            foreach ($v in @($group | Where-Object { -not $_.IsCurrent })) {
                $key = $v.Name.ToLowerInvariant()
                if (-not $reasons.ContainsKey($key)) {
                    $reasons[$key] = ("Older duplicate of CompLock mod '{0}'" -f $current[0].Title)
                }
            }
        }
    }

    $quarantine = @()
    foreach ($v in $vpks) {
        $key = $v.Name.ToLowerInvariant()
        if ($reasons.ContainsKey($key)) {
            $quarantine += [pscustomobject]@{ Name = $v.Name; Path = $v.Path; Reason = $reasons[$key]; Title = $v.Title }
        }
    }

    $hasAddonsPath = $false
    $gameInfoExists = Test-Path -LiteralPath $gameInfo
    if ($gameInfoExists) {
        try {
            $text = [System.IO.File]::ReadAllText($gameInfo)
            $hasAddonsPath = [regex]::IsMatch($text, '(?m)^\s*Game\s+citadel/addons\b')
        } catch { }
    }

    return [pscustomobject]@{
        CitadelPath        = $citadel
        AddonsDir          = $addons
        GameInfoPath       = $gameInfo
        GameInfoExists     = $gameInfoExists
        HasAddonsPath      = $hasAddonsPath
        RequiresHudToken   = $requiresHudToken
        Vpks               = $vpks
        CurrentCount       = @($vpks | Where-Object { $_.IsCurrent }).Count
        MissingCurrent     = $missingCurrent
        ToQuarantine       = $quarantine
        ComplockPath       = $complockPath
        ComplockExists     = (Test-Path -LiteralPath $complockPath)
    }
}

function Add-AddonsSearchPath {
    param([string]$Text)
    if ($Text -match '(?m)^\s*Game\s+citadel/addons\b') { return $Text }
    $idx = $Text.IndexOf('SearchPaths')
    if ($idx -lt 0) { throw 'SearchPaths block was not found in gameinfo.gi' }
    $head = $Text.Substring(0, $idx)
    $tail = $Text.Substring($idx)
    $pattern = '(?m)^([ \t]*)Game([ \t]+)citadel[ \t]*(\r?\n)'
    $match = [regex]::Match($tail, $pattern)
    if (-not $match.Success) { throw 'Could not find the citadel search path line in gameinfo.gi' }
    $nl = "`n"
    if ($match.Groups[3].Value -eq "`r`n") { $nl = "`r`n" }
    $indent = $match.Groups[1].Value
    $spacer = $match.Groups[2].Value
    $hasMod = [regex]::IsMatch($Text, '(?m)^\s*Mod\s+citadel\s*$')
    $hasWrite = [regex]::IsMatch($Text, '(?m)^\s*Write\s+citadel\s*$')
    $insert = ''
    if (-not $hasMod) { $insert += ('{0}Mod{1}citadel{2}' -f $indent, $spacer, $nl) }
    if (-not $hasWrite) { $insert += ('{0}Write{1}citadel{2}' -f $indent, $spacer, $nl) }
    $insert += ('{0}Game{1}citadel/addons{2}' -f $indent, $spacer, $nl)
    $newTail = $tail.Substring(0, $match.Index) + $insert + $match.Value + $tail.Substring($match.Index + $match.Length)
    return $head + $newTail
}

function Update-DmmJson {
    param([string]$AddonsDir, [string[]]$MovedNames)
    if ($MovedNames.Count -eq 0) { return }
    $dmmPath = Join-Path $AddonsDir '.dmm.json'
    if (-not (Test-Path -LiteralPath $dmmPath)) { return }
    try {
        $dmm = Get-Content -LiteralPath $dmmPath -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch {
        Write-Log "Could not parse .dmm.json; leaving it untouched: $($_.Exception.Message)" 'WARN'
        return
    }
    if (-not $dmm.mods) { return }
    $removed = @()
    foreach ($prop in @($dmm.mods.PSObject.Properties)) {
        $hit = $false
        foreach ($v in @($prop.Value.currentVpks)) {
            if ($MovedNames -contains ([string]$v).ToLowerInvariant()) { $hit = $true; break }
        }
        if ($hit) {
            $removed += $prop.Name
            $dmm.mods.PSObject.Properties.Remove($prop.Name)
        }
    }
    if ($removed.Count -gt 0) {
        Backup-ModifiedFile -Path $dmmPath -RelativeBackupPath 'files\addons\.dmm.json' -Reason 'Removed old CompLock entries from .dmm.json'
        $json = $dmm | ConvertTo-Json -Depth 12
        [System.IO.File]::WriteAllText($dmmPath, $json + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ("Removed old CompLock entries from .dmm.json: {0}" -f ($removed -join ', ')) 'OK'
    }
}

function Invoke-CompLockRepair {
    param([pscustomobject]$Plan)
    Write-Log 'CompLock' 'STEP'
    if (-not $Plan.ComplockExists) {
        Write-Log 'complock.json not found; if CompLock is installed, open the CompLock app with Deadlock closed and update it.' 'WARN'
    }
    if ($Plan.MissingCurrent.Count -gt 0) {
        Write-Log ("CompLock lists files that are missing: {0}" -f ($Plan.MissingCurrent -join ', ')) 'WARN'
        Write-Log 'Open CompLock with Deadlock closed and press Update to restore them.' 'WARN'
    }

    if ($Plan.ToQuarantine.Count -gt 0) {
        foreach ($q in $Plan.ToQuarantine) {
            Move-ToBackup -Source $q.Path -RelativePath ('quarantine\addons\{0}' -f $q.Name) -Reason $q.Reason
        }
        if (-not $script:DryRun) {
            $movedNames = @($Plan.ToQuarantine | ForEach-Object { $_.Name.ToLowerInvariant() })
            Update-DmmJson -AddonsDir $Plan.AddonsDir -MovedNames $movedNames
        }
    } else {
        Write-Log 'No stale or duplicate CompLock VPK files found.' 'OK'
    }

    if (-not $Plan.GameInfoExists) {
        Write-Log 'gameinfo.gi was not found; cannot enable the addons search path.' 'WARN'
        return
    }
    if ($Plan.HasAddonsPath) {
        Write-Log 'gameinfo.gi already mounts citadel/addons.' 'OK'
        return
    }
    if ($script:DryRun) {
        Write-Log '[DRY RUN] Would add the citadel/addons search path to gameinfo.gi' 'PLAN'
        return
    }
    try {
        $text = [System.IO.File]::ReadAllText($Plan.GameInfoPath)
        $patched = Add-AddonsSearchPath -Text $text
        Backup-ModifiedFile -Path $Plan.GameInfoPath -RelativeBackupPath 'files\gameinfo.gi' -Reason 'Added citadel/addons search path'
        [System.IO.File]::WriteAllText($Plan.GameInfoPath, $patched, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log 'Patched gameinfo.gi: addons search path is now enabled.' 'OK'
    } catch {
        Write-Log ("Could not patch gameinfo.gi: {0}" -f $_.Exception.Message) 'ERR'
        throw
    }
}

# ---------------------------------------------------------------------------
# AMD-NR inspection and optional disable
# ---------------------------------------------------------------------------
function Get-AmdNrInventory {
    param([string]$Game)
    $win64 = Join-Path $Game 'game\bin\win64'
    $items = @()
    $seen = @{}
    if (-not (Test-Path -LiteralPath $win64)) {
        return [pscustomobject]@{ Installed = $false; Proxies = @(); Items = @(); Sidecar = $false }
    }

    $proxies = @()
    $unknownProxies = @()
    $candidateNames = @('dxgi.dll', 'd3d12.dll', 'winmm.dll', 'version.dll', 'dbghelp.dll', 'winhttp.dll', 'dinput8.dll')
    foreach ($name in $candidateNames) {
        $full = Join-Path $win64 $name
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $isAmd = $false
            try {
                $isAmd = [DeadlockModFixer.VpkReader]::FileContains($full, 'OptiScaler') -or [DeadlockModFixer.VpkReader]::FileContains($full, 'AMDNR')
            } catch { }
            $kind = 'Proxy DLL (unconfirmed)'
            if ($isAmd) {
                $proxies += $name
                $kind = 'AMD-NR proxy'
            } else {
                $unknownProxies += $name
            }
            $key = $name.ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                $items += [pscustomobject]@{ Name = $name; FullName = $full; IsDirectory = $false; Kind = $kind }
            }
        }
    }

    $sidecar = $false
    foreach ($marker in @('OptiScaler.ini', 'AMDNRFinalImageFlow.dll', 'OptiScaler', 'FSR4Fast', 'dlssnr-amd')) {
        if (Test-Path -LiteralPath (Join-Path $win64 $marker)) { $sidecar = $true; break }
    }
    if (-not $sidecar) {
        if (@(Get-ChildItem -LiteralPath $win64 -Filter 'AMDNR*' -Force -ErrorAction SilentlyContinue).Count -gt 0) { $sidecar = $true }
    }

    $fixed = @(
        'AMDNRFinalImageFlow.dll', 'OptiScaler.ini', 'OptiScaler', 'FSR4Fast', 'dlssnr-amd',
        'AMDNR-NeuralHub-080', 'AMDNR-NeuralHub-090', 'AMDNR-ModelB', 'DLSS5-AMD',
        'MOCHI-README.txt', 'MOCHI-SOURCE.txt', 'NR-RESOLUTION-NOTES.txt', 'SOURCE-AVAILABILITY.txt'
    )
    if ($sidecar) { $fixed += @('Docs', 'Licenses') }
    $patterns = @('AMDNR*', 'OptiScaler*', 'dlssnr*', 'MOCHI-*', 'mochizuki_nr.log', 'amdnr_crash.log')

    $names = @()
    foreach ($name in $fixed) {
        if (Test-Path -LiteralPath (Join-Path $win64 $name)) { $names += $name }
    }
    foreach ($pat in $patterns) {
        foreach ($f in @(Get-ChildItem -LiteralPath $win64 -Filter $pat -Force -ErrorAction SilentlyContinue)) {
            $names += $f.Name
        }
    }

    foreach ($name in @($names | Select-Object -Unique)) {
        $full = Join-Path $win64 $name
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $key = $name.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $item = Get-Item -LiteralPath $full -Force
        $isDir = $item.PSIsContainer
        $kind = 'AMD-NR file'
        if ($proxies -contains $name) { $kind = 'AMD-NR proxy' }
        elseif ($unknownProxies -contains $name) { $kind = 'Proxy DLL (unconfirmed)' }
        $items += [pscustomobject]@{ Name = $name; FullName = $full; IsDirectory = $isDir; Kind = $kind }
    }

    return [pscustomobject]@{
        Installed      = ($items.Count -gt 0)
        Proxies        = $proxies
        UnknownProxies = $unknownProxies
        Items          = $items
        Sidecar        = $sidecar
    }
}

function Invoke-DisableAmdNr {
    param([pscustomobject]$Inventory)
    if (-not $Inventory.Installed) {
        Write-Log 'No AMD-NR / OptiScaler files were found in game\bin\win64.' 'OK'
        return
    }
    $proxyAll = @()
    $proxyAll += @($Inventory.Proxies)
    $proxyAll += @($Inventory.UnknownProxies)
    $proxyText = 'none'
    if ($proxyAll.Count -gt 0) { $proxyText = $proxyAll -join ', ' }
    Write-Log ("AMD-NR / proxy files detected (proxy: {0})" -f $proxyText)
    if ($script:DryRun) {
        Write-Log ('[DRY RUN] Would move these AMD-NR items to backup: {0}' -f (($Inventory.Items | ForEach-Object { $_.Name }) -join ', ')) 'PLAN'
        return
    }
    foreach ($item in $Inventory.Items) {
        Move-ToBackup -Source $item.FullName -RelativePath ('quarantine\win64\{0}' -f $item.Name) -Reason ('Disable AMD-NR ({0})' -f $item.Kind)
    }
    Write-Log 'AMD-NR disabled. To use it again later: update the official AMDNR Launcher while Deadlock is closed, then reinstall.' 'INFO'
}

# ---------------------------------------------------------------------------
# Diagnose / repair / restore commands
# ---------------------------------------------------------------------------
function Show-Diagnosis {
    param([string]$Game)
    Write-Log ("Deadlock folder: {0}" -f $Game) 'STEP'
    $client = Join-Path $Game 'game\citadel\bin\win64\client.dll'
    if (Test-Path -LiteralPath $client) {
        $ci = Get-Item -LiteralPath $client
        Write-Log ("client.dll: {0} bytes, modified {1}" -f $ci.Length, $ci.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
    }
    if (Test-IsGameRunning) { Write-Log 'Deadlock is currently running.' 'WARN' }

    $renderDll = [System.IO.Path]::Combine($Game, 'game\bin\win64\rendersystemdx11.dll')
    if (-not (Test-Path -LiteralPath $renderDll -PathType Leaf)) {
        Write-Log 'rendersystemdx11.dll is MISSING. Verify Deadlock files in Steam: Properties > Installed Files > Verify integrity.' 'ERR'
    } elseif ((Get-Item -LiteralPath $renderDll).Length -lt 100000) {
        Write-Log ('rendersystemdx11.dll looks damaged ({0} bytes). Verify Deadlock files in Steam.' -f (Get-Item -LiteralPath $renderDll).Length) 'WARN'
    }

    $plan = Get-CompLockPlan -Game $Game
    Write-Log 'CompLock status:' 'INFO'
    Write-Log ("  addons folder: {0}" -f $plan.AddonsDir)
    if ($plan.ComplockExists) {
        Write-Log ("  current CompLock paks: {0}" -f $plan.CurrentCount)
    } else {
        Write-Log '  complock.json: not found'
    }
    if ($plan.MissingCurrent.Count -gt 0) {
        Write-Log ("  missing current paks: {0}" -f ($plan.MissingCurrent -join ', ')) 'WARN'
    }
    if ($plan.ToQuarantine.Count -gt 0) {
        Write-Log ("  conflicts to quarantine: {0}" -f $plan.ToQuarantine.Count) 'WARN'
        foreach ($q in $plan.ToQuarantine) {
            Write-Log ("    - {0}: {1}" -f $q.Name, $q.Reason) 'WARN'
        }
    } else {
        Write-Log '  no stale or duplicate CompLock paks detected.' 'OK'
    }
    if ($plan.HasAddonsPath) {
        Write-Log '  gameinfo.gi mounts citadel/addons: yes' 'OK'
    } else {
        Write-Log '  gameinfo.gi mounts citadel/addons: NO (search path needs patching)' 'WARN'
    }

    $amd = Get-AmdNrInventory -Game $Game
    Write-Log 'AMD-NR status:' 'INFO'
    if (-not $amd.Installed) {
        Write-Log '  no AMD-NR / OptiScaler files found.'
        return [pscustomobject]@{ CompLock = $plan; AmdNr = $amd }
    }
    $proxyAll = @()
    $proxyAll += @($amd.Proxies)
    $proxyAll += @($amd.UnknownProxies)
    $proxyText = 'none'
    if ($proxyAll.Count -gt 0) { $proxyText = $proxyAll -join ', ' }
    Write-Log ("  files found: {0}" -f $amd.Items.Count)
    Write-Log ("  proxy DLL(s): {0}" -f $proxyText)
    if ($amd.UnknownProxies.Count -gt 0) {
        Write-Log ("  unconfirmed proxy DLL(s): {0}  (usually leftover AMD-NR/OptiScaler proxies; can cause rendersystemdx11.dll load errors)" -f ($amd.UnknownProxies -join ', ')) 'WARN'
    }
    Write-Log ("  items: {0}" -f (($amd.Items | ForEach-Object { $_.Name }) -join ', '))
    if ($amd.Sidecar -and $proxyAll.Count -eq 0) {
        Write-Log '  partial install: sidecar files exist but no proxy DLL is present.' 'WARN'
    }
    return [pscustomobject]@{ CompLock = $plan; AmdNr = $amd }
}

function Invoke-Repair {
    param([bool]$DisableAmdNr)
    Write-Log ("Repair mode: {0}{1}" -f $(if ($DisableAmdNr) { 'CompLock + disable AMD-NR' } else { 'CompLock only (keep AMD-NR)' }), $(if ($script:DryRun) { ' (DRY RUN)' } else { '' })) 'STEP'
    if ($script:DryRun) {
        if (Test-IsGameRunning) { Write-Log 'Note: Deadlock is running; a real repair requires closing it first.' 'WARN' }
    } else {
        Wait-GameClosed
    }

    $plan = Get-CompLockPlan -Game $script:GamePath
    Invoke-CompLockRepair -Plan $plan

    $amd = Get-AmdNrInventory -Game $script:GamePath
    Write-Log 'AMD-NR' 'STEP'
    if (-not $amd.Installed) {
        Write-Log 'No AMD-NR files found; nothing to disable.' 'OK'
    } elseif ($DisableAmdNr) {
        Invoke-DisableAmdNr -Inventory $amd
    } else {
        $proxyAll = @()
        $proxyAll += @($amd.Proxies)
        $proxyAll += @($amd.UnknownProxies)
        $proxyText = 'none'
        if ($proxyAll.Count -gt 0) { $proxyText = $proxyAll -join ', ' }
        Write-Log ("AMD-NR / proxy files detected (proxy: {0}); keeping them. If the game still crashes or says rendersystemdx11.dll failed to load, run option 3." -f $proxyText) 'INFO'
        if ($amd.UnknownProxies.Count -gt 0) {
            Write-Log ("Unconfirmed proxy DLL(s) present: {0}. These can cause rendersystemdx11.dll to fail; option 3 moves them to backup." -f ($amd.UnknownProxies -join ', ')) 'WARN'
        }
        if ($amd.Sidecar -and $proxyAll.Count -eq 0) {
            Write-Log 'AMD-NR looks partial (no proxy DLL). Use option 3 to disable its leftovers, then reinstall AMD-NR with Deadlock closed.' 'WARN'
        }
    }

    if (-not $script:DryRun) {
        Write-ManifestFile
        if ($script:Session.BackupDir) {
            Write-Log ("Backup saved to: {0}" -f $script:Session.BackupDir) 'OK'
            Write-Log 'You can restore it with option 4 or -Mode Restore.' 'INFO'
        } else {
            Write-Log 'No files needed changing.' 'OK'
        }
    }
    Write-Log ("Full log: {0}" -f $script:LogFile) 'INFO'
}

function Invoke-Restore {
    if (-not (Test-Path -LiteralPath $script:BackupRoot)) {
        Write-Log 'No backups found.' 'WARN'
        return
    }
    $backup = $null
    foreach ($dir in @(Get-ChildItem -LiteralPath $script:BackupRoot -Directory | Sort-Object Name -Descending)) {
        if (Test-Path -LiteralPath (Join-Path $dir.FullName 'manifest.json')) { $backup = $dir; break }
    }
    if (-not $backup) {
        Write-Log 'No backup manifest found.' 'WARN'
        return
    }
    $manifest = Get-Content -LiteralPath (Join-Path $backup.FullName 'manifest.json') -Raw | ConvertFrom-Json
    Write-Log ("Restoring backup from {0}" -f $backup.FullName) 'STEP'
    Write-Log ("Backup game path: {0}" -f $manifest.GamePath) 'INFO'
    if ($Mode -eq 'Interactive') {
        $answer = Read-Host 'Restore this backup? Type Y to continue'
        if ($answer -notmatch '^\s*[Yy]') { Write-Log 'Restore cancelled.' 'WARN'; return }
    }
    if (-not $script:DryRun) { Wait-GameClosed }
    if ($script:DryRun) {
        foreach ($m in @($manifest.Moves)) { Write-Log ("[DRY RUN] Would restore: {0}" -f $m.From) 'PLAN' }
        foreach ($m in @($manifest.Modifies)) { Write-Log ("[DRY RUN] Would restore: {0}" -f $m.Original) 'PLAN' }
        return
    }
    $restored = 0
    $skipped = 0
    foreach ($m in @($manifest.Moves)) {
        $source = [string]$m.To
        $dest = [string]$m.From
        if (-not (Test-Path -LiteralPath $source)) { Write-Log ("Backup item missing, skipping: {0}" -f $source) 'WARN'; $skipped++; continue }
        if (Test-Path -LiteralPath $dest) { Write-Log ("Destination already exists, skipping: {0}" -f $dest) 'WARN'; $skipped++; continue }
        $parent = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        try { Move-Item -LiteralPath $source -Destination $dest -Force -ErrorAction Stop }
        catch {
            Copy-Item -LiteralPath $source -Destination $dest -Recurse -Force -ErrorAction Stop
            Remove-Item -LiteralPath $source -Recurse -Force -ErrorAction Stop
        }
        $restored++
        Write-Log ("Restored: {0}" -f $dest) 'OK'
    }
    foreach ($m in @($manifest.Modifies)) {
        $source = [string]$m.Backup
        $dest = [string]$m.Original
        if (-not (Test-Path -LiteralPath $source)) { Write-Log ("Backup file missing, skipping: {0}" -f $source) 'WARN'; $skipped++; continue }
        Copy-Item -LiteralPath $source -Destination $dest -Force -ErrorAction Stop
        $restored++
        Write-Log ("Restored: {0}" -f $dest) 'OK'
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    Rename-Item -LiteralPath (Join-Path $backup.FullName 'manifest.json') -NewName ("manifest.restored-{0}.json" -f $stamp)
    Write-Log ("Restore finished: {0} restored, {1} skipped." -f $restored, $skipped) 'OK'
}

# ---------------------------------------------------------------------------
# Interactive menu and entry point
# ---------------------------------------------------------------------------
function Invoke-Interactive {
    if (-not $script:GamePath) {
        $script:GamePath = Resolve-GamePath -Requested $GamePath -NonInteractive $false
    }
    if (-not $script:GamePath) {
        Write-Host 'Deadlock install not found.' -ForegroundColor Red
        return
    }
    while ($true) {
        try { Clear-Host } catch { }
        Write-Host '==============================================================' -ForegroundColor DarkCyan
        Write-Host ("  Deadlock Mod Fixer  v{0}" -f $script:Version) -ForegroundColor White
        Write-Host '  CompLock cleanup, addons search path and AMD-NR quarantine' -ForegroundColor DarkGray
        Write-Host '==============================================================' -ForegroundColor DarkCyan
        Write-Host ("  Game: {0}" -f $script:GamePath) -ForegroundColor Gray
        Write-Host ''
        try { [void](Show-Diagnosis -Game $script:GamePath) } catch { Write-Log $_.Exception.Message 'ERR' }
        Write-Host ''
        Write-Host '  [1] Diagnose only (no changes)'
        Write-Host '  [2] Repair CompLock (keep AMD-NR)'
        Write-Host '  [3] Repair CompLock + disable AMD-NR (safest if still crashing)'
        Write-Host '  [4] Restore last backup'
        Write-Host '  [5] Exit'
        Write-Host ''
        $choice = Read-Host 'Choose 1-5'
        New-Session
        $script:DryRun = $false
        try {
            switch ($choice.Trim()) {
                '1' { Write-Host ''; Write-Host 'Diagnosis complete. Nothing was changed.' -ForegroundColor Green; [void](Read-Host 'Press Enter') }
                '2' { Invoke-Repair -DisableAmdNr $false; [void](Read-Host 'Press Enter') }
                '3' { Invoke-Repair -DisableAmdNr $true; [void](Read-Host 'Press Enter') }
                '4' { Invoke-Restore; [void](Read-Host 'Press Enter') }
                '5' { return }
                default { }
            }
        } catch {
            Write-Log $_.Exception.Message 'ERR'
            [void](Read-Host 'Press Enter')
        }
    }
}

Initialize-Log
New-Session

if ($Mode -eq 'Interactive') {
    Invoke-Interactive
    exit 0
}

try {
    $resolved = Resolve-GamePath -Requested $GamePath -NonInteractive $true
    if (-not $resolved) {
        Write-Log 'Deadlock install not found. Pass -GamePath "D:\SteamLibrary\steamapps\common\Deadlock".' 'ERR'
        exit 1
    }
    $script:GamePath = $resolved
    switch ($Mode) {
        'Diagnose' {
            [void](Show-Diagnosis -Game $script:GamePath)
        }
        'RepairCompLock' {
            Invoke-Repair -DisableAmdNr $false
        }
        'RepairSafe' {
            Invoke-Repair -DisableAmdNr $true
        }
        'Restore' {
            Invoke-Restore
        }
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message 'ERR'
    exit 1
}
