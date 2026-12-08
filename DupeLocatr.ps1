

param(
    [string]$Path = (Get-Location).Path,
    [Alias('h','?')][switch]$Help
)

# ======================================================================
#  CONFIG / STATE
# ======================================================================
try {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "The target path is empty."
    }

    $resolvedRoot = Resolve-Path -LiteralPath $Path -ErrorAction Stop
    if ($resolvedRoot.Provider.Name -ne 'FileSystem') {
        throw "The target path must be a filesystem folder."
    }

    $Script:RootPath = $resolvedRoot.ProviderPath
    if (-not [System.IO.Directory]::Exists($Script:RootPath)) {
        throw "The target path is not an existing folder."
    }
}
catch {
    Write-Error "Unable to scan target folder '$Path': $($_.Exception.Message)"
    exit 1
}
$Script:DupeFolderName = "encounted_duplicates"
$Script:HashAlgo = "MD5"          # MD5 (fast, default) or SHA256 (slower/stronger)
$Script:KeepStrategy = "First"        # First | Oldest | Newest | ShortestPath
$Script:CategoryFilter = "All"          # All | Images | Videos | Music | Text | Documents | Archives
$Script:MinFileSizeBytes = 1            # ignore 0-byte files by default
$Script:SmallFileLimitBytes = 10MB      # < 10 MB  → direct full hash (no sampling needed)
$Script:LargeFileLimitBytes = 500MB     # > 500 MB → 5-point sampling before full hash
$Script:SampleBytes = 65536             # 64 KB per sample window
$Script:ExcludeFolders = @(
    $Script:DupeFolderName, '.git', '.svn', 'node_modules',
    '$RECYCLE.BIN', 'System Volume Information', '.vs', '.vscode', '__pycache__'
)
$Script:LogPath = Join-Path $Script:RootPath "dupeLocatr_log.txt"
$Script:StatePath = Join-Path $Script:RootPath ".dupelocatr.json"
$Script:CachePath = Join-Path $Script:RootPath ".dupelocatr.cache"
$Script:ScriptSelf = $PSCommandPath
$Script:LastResults = $null
$Script:MaxThreads = 0            # 0 = Auto (min(8, ProcessorCount)); 1 disables parallelism
$Script:ExcludeSet = $null        # built by Update-ExcludeSet
$Script:CopySuffixCandidateFiles = 0 # informational only; exact detection always uses size + full hash
$Script:LastScanDuration = [timespan]::Zero
$Script:LastProgressLength = 0
$Script:ProbeFileCap = 2000
$Script:ProbeTimeCapMs = 120
$Script:LargeFolderPromptThreshold = 1000
$Script:FolderState = [System.Collections.Generic.Dictionary[string, psobject]]::new([System.StringComparer]::OrdinalIgnoreCase)
$Script:FileCache = [System.Collections.Generic.Dictionary[string, psobject]]::new([System.StringComparer]::OrdinalIgnoreCase)
$Script:CacheDirty = $false
$Script:NotRecommendedFolderSet = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', 'AppData',
        '$WinREAgent', 'Recovery', 'MSOCache', 'PerfLogs',
        'SteamLibrary', 'XboxGames', 'Epic Games', 'Riot Games', 'Games',
        'venv', '.venv', 'env', 'dist', 'build', 'target', 'bin', 'obj',
        'packages', 'vendor', '.cache', 'Cache', 'Temp', 'tmp'
    ),
    [System.StringComparer]::OrdinalIgnoreCase
)

$Script:Categories = @{
    'Images'    = @('.jpg', '.jpeg', '.png', '.gif', '.bmp', '.tiff', '.tif', '.webp', '.heic', '.heif', '.svg', '.ico', '.raw', '.cr2', '.nef', '.arw', '.dng')
    'Videos'    = @('.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.m4v', '.mpg', '.mpeg', '.3gp', '.ts', '.vob')
    'Music'     = @('.mp3', '.wav', '.flac', '.aac', '.ogg', '.wma', '.m4a', '.opus', '.aiff', '.mid')
    'Text'      = @('.txt', '.md', '.log', '.csv', '.json', '.xml', '.yaml', '.yml', '.ini', '.cfg')
    'Documents' = @('.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.odt', '.rtf')
    'Archives'  = @('.zip', '.rar', '.7z', '.tar', '.gz', '.bz2')
}

try { $Host.UI.RawUI.WindowTitle = "DupeLocatr" } catch {}

# ======================================================================
#  HELPERS
# ======================================================================
function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    elseif ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB) }
    else { return "$Bytes bytes" }
}

function Format-Duration {
    param([timespan]$Elapsed)
    if ($Elapsed.TotalSeconds -lt 1) { return "{0:N0} ms" -f $Elapsed.TotalMilliseconds }
    elseif ($Elapsed.TotalMinutes -lt 1) { return "{0:N2}s" -f $Elapsed.TotalSeconds }
    else { return "{0}m {1:N0}s" -f [int][Math]::Floor($Elapsed.TotalMinutes), $Elapsed.Seconds }
}

function Get-DisplayPath {
    param([string]$FullPath)
    $root = $Script:RootPath.TrimEnd('\') + '\'
    if ($FullPath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return '.\' + $FullPath.Substring($root.Length)
    }
    return $FullPath
}

function Write-InlineProgress {
    param(
        [string]$Text,
        [int]$Current = -1,
        [int]$Total = 0
    )
    if ([Console]::IsOutputRedirected) { return }
    if ($Total -gt 0 -and $Current -ge 0) {
        $pct = [Math]::Min(100, [Math]::Round(($Current / $Total) * 100))
        $filled = [Math]::Floor($pct / 5)
        $bar = ('#' * $filled) + ('-' * (20 - $filled))
        $line = "  [$bar] $pct% ($Current/$Total) $Text"
    }
    else {
        $line = "  $Text"
    }
    try {
        $maxWidth = [Math]::Max(20, [Console]::WindowWidth - 1)
        if ($line.Length -gt $maxWidth) { $line = $line.Substring(0, $maxWidth - 3) + '...' }
    } catch {}
    $pad = [Math]::Max(0, $Script:LastProgressLength - $line.Length)
    [Console]::Write("`r$line" + (' ' * $pad))
    $Script:LastProgressLength = $line.Length
}

function Complete-InlineProgress {
    if ([Console]::IsOutputRedirected -or $Script:LastProgressLength -le 0) {
        $Script:LastProgressLength = 0
        return
    }
    [Console]::Write("`r" + (' ' * $Script:LastProgressLength) + "`r")
    $Script:LastProgressLength = 0
}

function Write-Banner {
    Clear-Host
    $art = @'
       __                 __                 __
  ____/ /_  ______  ___  / /___  _________ _/ /______
 / __  / / / / __ \/ _ \/ / __ \/ ___/ __ `/ __/ ___/
/ /_/ / /_/ / /_/ /  __/ / /_/ / /__/ /_/ / /_/ /
\__,_/\__,_/ .___/\___/_/\____/\___/\__,_/\__/_/
          /_/
'@
    Write-Host $art -ForegroundColor Gray
}

function Update-ExcludeSet {
    $Script:ExcludeSet = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]($Script:ExcludeFolders | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }),
        [System.StringComparer]::OrdinalIgnoreCase
    )
}

function Test-IsExcludedDirName {
    param([string]$Name)
    if (-not $Script:ExcludeSet) { Update-ExcludeSet }
    if ($Script:ExcludeSet.Contains($Name)) { return $true }

    # Do not re-scan copies of our own staging folder.  If a user copies
    # "encounted_duplicates", Windows creates names such as
    # "encounted_duplicates - Copy (2)"; processing those files again causes
    # repeat moves into the original staging folder on the next scan.
    $normalizedName = Get-NormalizedWindowsCopyName -Name $Name
    $normalizedDupeFolder = Get-NormalizedWindowsCopyName -Name $Script:DupeFolderName
    return $normalizedName -eq $normalizedDupeFolder
}

function Test-IsExcludedFile {
    param([string]$FullPath)
    if ($Script:ScriptSelf -and $FullPath -eq $Script:ScriptSelf) { return $true }
    if ($FullPath -eq $Script:LogPath) { return $true }
    if ($FullPath -eq $Script:StatePath -or $FullPath -eq $Script:CachePath) { return $true }
    $fileName = [System.IO.Path]::GetFileName($FullPath)
    if ($fileName -eq '.dupelocatr.json' -or $fileName -eq '.dupelocatr.cache') { return $true }
    if ($FullPath -like "*dupeLocatr_*") { return $true }
    return $false
}

function Get-RelativeRootPath {
    param([string]$FullPath)
    $root = $Script:RootPath.TrimEnd('\') + '\'
    if ($FullPath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $FullPath.Substring($root.Length)
    }
    return $FullPath
}

function Get-TopFolderKey {
    param([string]$RelPath)
    $idx = $RelPath.IndexOf('\')
    if ($idx -lt 0) { return '.' }
    return $RelPath.Substring(0, $idx)
}

function Write-HiddenUtf8Lines {
    param([string]$Path, [string[]]$Lines)
    try {
        if ([System.IO.File]::Exists($Path)) {
            $attrs = [System.IO.File]::GetAttributes($Path)
            if (($attrs -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                [System.IO.File]::SetAttributes($Path, ($attrs -band (-bnot [System.IO.FileAttributes]::Hidden)))
            }
        }
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllLines($Path, $Lines, $utf8NoBom)
        $attrs = [System.IO.File]::GetAttributes($Path)
        [System.IO.File]::SetAttributes($Path, ($attrs -bor [System.IO.FileAttributes]::Hidden))
    }
    catch {
        # Best-effort persistence: read-only locations must not fail a scan.
    }
}

function Load-DlrState {
    $Script:FolderState = [System.Collections.Generic.Dictionary[string, psobject]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not [System.IO.File]::Exists($Script:StatePath)) { return $false }
    try {
        $raw = [System.IO.File]::ReadAllText($Script:StatePath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $false }
        $parsed = $raw | ConvertFrom-Json
        if ($parsed -and $parsed.folders) {
            foreach ($prop in $parsed.folders.PSObject.Properties) {
                $Script:FolderState[$prop.Name] = [PSCustomObject]@{
                    status         = [string]$prop.Value.status
                    fileCount      = [int]$prop.Value.fileCount
                    capHit         = [bool]$prop.Value.capHit
                    lastScannedUtc = [string]$prop.Value.lastScannedUtc
                }
            }
        }
        return $true
    }
    catch {
        return $false
    }
}

function Save-DlrState {
    $foldersObj = [ordered]@{}
    foreach ($key in ($Script:FolderState.Keys | Sort-Object)) {
        $v = $Script:FolderState[$key]
        $foldersObj[$key] = [ordered]@{
            status         = $v.status
            fileCount      = $v.fileCount
            capHit         = $v.capHit
            lastScannedUtc = $v.lastScannedUtc
        }
    }
    $payload = [ordered]@{
        version    = 1
        root       = $Script:RootPath
        updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        folders    = $foldersObj
    } | ConvertTo-Json -Depth 5
    Write-HiddenUtf8Lines -Path $Script:StatePath -Lines @($payload)
}

function Load-DlrCache {
    $Script:FileCache = [System.Collections.Generic.Dictionary[string, psobject]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $Script:CacheDirty = $false
    if (-not [System.IO.File]::Exists($Script:StatePath) -or -not [System.IO.File]::Exists($Script:CachePath)) {
        return
    }
    try {
        foreach ($line in [System.IO.File]::ReadLines($Script:CachePath, [System.Text.Encoding]::UTF8)) {
            if ([string]::IsNullOrEmpty($line)) { continue }
            $parts = $line -split "`t", 6
            if ($parts.Count -lt 6) { continue }
            [long]$len = 0
            [long]$ticks = 0
            if (-not [long]::TryParse($parts[1], [ref]$len)) { continue }
            if (-not [long]::TryParse($parts[2], [ref]$ticks)) { continue }
            $Script:FileCache[$parts[0]] = [PSCustomObject]@{
                RelPath        = $parts[0]
                Length         = $len
                LastWriteTicks = $ticks
                SampleKey      = $parts[3]
                HashAlgo       = $parts[4]
                FullHash       = $parts[5]
            }
        }
    }
    catch {
        # Corrupted or unreadable cache falls back cleanly to fresh hashing.
    }
}

function Save-DlrCache {
    if (-not $Script:CacheDirty) { return }
    try {
        if ([System.IO.File]::Exists($Script:CachePath)) {
            $attrs = [System.IO.File]::GetAttributes($Script:CachePath)
            if (($attrs -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                [System.IO.File]::SetAttributes($Script:CachePath, ($attrs -band (-bnot [System.IO.FileAttributes]::Hidden)))
            }
        }
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $writer = [System.IO.StreamWriter]::new($Script:CachePath, $false, $utf8NoBom, 65536)
        try {
            foreach ($entry in $Script:FileCache.Values) {
                if ($entry.RelPath -match '[\t\r\n]') { continue }
                $writer.WriteLine("$($entry.RelPath)`t$($entry.Length)`t$($entry.LastWriteTicks)`t$($entry.SampleKey)`t$($entry.HashAlgo)`t$($entry.FullHash)")
            }
        }
        finally {
            $writer.Dispose()
        }
        $attrs = [System.IO.File]::GetAttributes($Script:CachePath)
        [System.IO.File]::SetAttributes($Script:CachePath, ($attrs -bor [System.IO.FileAttributes]::Hidden))
        $Script:CacheDirty = $false
    }
    catch {
        # Best-effort persistence on read-only paths.
    }
}

function Reset-DlrStateAndCache {
    foreach ($p in @($Script:StatePath, $Script:CachePath)) {
        try {
            if ([System.IO.File]::Exists($p)) {
                $attrs = [System.IO.File]::GetAttributes($p)
                if (($attrs -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                    [System.IO.File]::SetAttributes($p, ($attrs -band (-bnot [System.IO.FileAttributes]::Hidden)))
                }
                [System.IO.File]::Delete($p)
            }
        }
        catch {}
    }
    $Script:FolderState.Clear()
    $Script:FileCache.Clear()
    $Script:CacheDirty = $false
}

function Get-CachedFileEntry {
    param([System.IO.FileInfo]$File)
    $rel = Get-RelativeRootPath -FullPath $File.FullName
    $entry = $null
    if ($Script:FileCache.TryGetValue($rel, [ref]$entry)) {
        if ($entry.Length -eq $File.Length -and $entry.LastWriteTicks -eq $File.LastWriteTimeUtc.Ticks) {
            return $entry
        }
    }
    return $null
}

function Set-CachedSampleKey {
    param([System.IO.FileInfo]$File, [string]$SampleKey)
    $rel = Get-RelativeRootPath -FullPath $File.FullName
    $ticks = $File.LastWriteTimeUtc.Ticks
    $entry = $null
    if ($Script:FileCache.TryGetValue($rel, [ref]$entry) -and $entry.Length -eq $File.Length -and $entry.LastWriteTicks -eq $ticks) {
        $entry.SampleKey = $SampleKey
    }
    else {
        $Script:FileCache[$rel] = [PSCustomObject]@{
            RelPath        = $rel
            Length         = $File.Length
            LastWriteTicks = $ticks
            SampleKey      = $SampleKey
            HashAlgo       = ''
            FullHash       = ''
        }
    }
    $Script:CacheDirty = $true
}

function Set-CachedFullHash {
    param([System.IO.FileInfo]$File, [string]$Algorithm, [string]$FullHash)
    $rel = Get-RelativeRootPath -FullPath $File.FullName
    $ticks = $File.LastWriteTimeUtc.Ticks
    $entry = $null
    if ($Script:FileCache.TryGetValue($rel, [ref]$entry) -and $entry.Length -eq $File.Length -and $entry.LastWriteTicks -eq $ticks) {
        $entry.HashAlgo = $Algorithm
        $entry.FullHash = $FullHash
    }
    else {
        $Script:FileCache[$rel] = [PSCustomObject]@{
            RelPath        = $rel
            Length         = $File.Length
            LastWriteTicks = $ticks
            SampleKey      = ''
            HashAlgo       = $Algorithm
            FullHash       = $FullHash
        }
    }
    $Script:CacheDirty = $true
}

function Test-CategoryMatch {
    param([string]$Extension)
    if ($Script:CategoryFilter -eq 'All') { return $true }
    if (-not $Extension) { return $false }
    $ext = $Extension.ToLower()
    return ($Script:Categories[$Script:CategoryFilter] -contains $ext)
}

# Read exactly $Count bytes from $Stream starting at $Offset, padding with zeros if near EOF.
function Read-SampleBlock {
    param([System.IO.FileStream]$Stream, [long]$Offset, [int]$Count)
    $buf = New-Object byte[] $Count
    $stream.Seek($Offset, [System.IO.SeekOrigin]::Begin) | Out-Null
    $read = 0
    while ($read -lt $Count) {
        $n = $stream.Read($buf, $read, $Count - $read)
        if ($n -le 0) { break }
        $read += $n
    }
    return $buf
}

# Returns a short MD5-based key string built from sampled bytes, or $null on error.
# Tier logic:
#   < SmallFileLimitBytes  → returns sentinel "SMALL" (caller routes to direct full hash)
#   SmallFileLimitBytes..LargeFileLimitBytes → first + last sample
#   > LargeFileLimitBytes  → first + middle + last + 2 deterministic-random samples
function Get-SampledKey {
    param(
        [string]$Path,
        [long]$FileLength,
        [long]$SmallFileLimitBytes = $Script:SmallFileLimitBytes,
        [long]$LargeFileLimitBytes = $Script:LargeFileLimitBytes,
        [int]$SampleBytes = $Script:SampleBytes
    )

    # Tier 1: small file – signal to skip sampling entirely
    if ($FileLength -lt $SmallFileLimitBytes) { return "SMALL" }

    $s = $SampleBytes
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $md5 = [System.Security.Cryptography.MD5]::Create()

            if ($FileLength -le $LargeFileLimitBytes) {
                # Tier 2: medium file – first + last blocks
                $first = Read-SampleBlock -Stream $stream -Offset 0                           -Count $s
                $last  = Read-SampleBlock -Stream $stream -Offset ([Math]::Max(0, $FileLength - $s)) -Count $s
                $md5.TransformBlock($first, 0, $first.Length, $null, 0) | Out-Null
                $md5.TransformFinalBlock($last,  0, $last.Length)        | Out-Null
            }
            else {
                # Tier 3: large file – first + middle + last + 2 deterministic random offsets
                $mid     = [Math]::Max(0, ($FileLength / 2) - ($s / 2))
                # Seed two pseudo-random offsets from file length so same-size files hit same spots
                $rng     = [System.Random]::new([int]($FileLength % [int]::MaxValue))
                $rand1   = [long]($rng.NextDouble() * ($FileLength - $s))
                $rand2   = [long]($rng.NextDouble() * ($FileLength - $s))

                $blocks = @(
                    (Read-SampleBlock -Stream $stream -Offset 0                                   -Count $s),
                    (Read-SampleBlock -Stream $stream -Offset $mid                                -Count $s),
                    (Read-SampleBlock -Stream $stream -Offset ([Math]::Max(0,$FileLength - $s))   -Count $s),
                    (Read-SampleBlock -Stream $stream -Offset $rand1                              -Count $s),
                    (Read-SampleBlock -Stream $stream -Offset $rand2                              -Count $s)
                )
                for ($bi = 0; $bi -lt $blocks.Count - 1; $bi++) {
                    $md5.TransformBlock($blocks[$bi], 0, $blocks[$bi].Length, $null, 0) | Out-Null
                }
                $last = $blocks[$blocks.Count - 1]
                $md5.TransformFinalBlock($last, 0, $last.Length) | Out-Null
            }

            return [System.BitConverter]::ToString($md5.Hash) -replace '-', ''
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        return $null
    }
}

# Direct streaming hash of an entire file (replaces the Get-FileHash cmdlet for Stage 3).
# Takes no $Script: dependencies so it can run unchanged inside a worker runspace.
function Get-FullFileHash {
    param([string]$Path, [string]$Algorithm = 'MD5')

    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $hasher = if ($Algorithm -eq 'SHA256') {
                [System.Security.Cryptography.SHA256]::Create()
            } else {
                [System.Security.Cryptography.MD5]::Create()
            }
            try {
                $bufSize = if ($stream.Length -gt 1MB) { 262144 } else { 4096 }
                $buffered = [System.IO.BufferedStream]::new($stream, $bufSize)
                try {
                    $hashBytes = $hasher.ComputeHash($buffered)
                    return [System.BitConverter]::ToString($hashBytes) -replace '-', ''
                }
                finally {
                    $buffered.Dispose()
                }
            }
            finally {
                $hasher.Dispose()
            }
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        return $null
    }
}

# ======================================================================
#  SCANNING ENGINE
# ======================================================================
function Get-NormalizedWindowsCopyName {
    <#
      Produces a candidate key for names Windows commonly creates while copying.
      It deliberately removes only trailing parenthesized numbers, so names such as
      "Chapter 1.txt" remain distinct from "Chapter 2.txt".  The result is never
      used to declare a duplicate: it only identifies cheap, likely-copy candidates.
    #>
    param([string]$Name)

    $extension = [System.IO.Path]::GetExtension($Name)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($Name)

    # Handle any combination of Windows suffixes, e.g. "file (1) (999999)",
    # "file - Copy (2)", and "file - Copy (2) - Copy".
    do {
        $before = $baseName
        $baseName = $baseName -replace '\s+\(\d+\)$', ''
        $baseName = $baseName -replace '\s+-\s+Copy$', ''
    } while ($baseName -ne $before)
    return "$baseName$extension"
}

function Get-WindowsCopyCandidateFileCount {
    <#
      Groups files already obtained from the current DirectoryInfo; it never invokes
      an ls/Get-ChildItem subprocess.  The count is telemetry only because a name
      heuristic must not exclude exact duplicates with unrelated names.
    #>
    param([System.Collections.Generic.List[System.IO.FileInfo]]$Files)

    $groups = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[System.IO.FileInfo]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $Files) {
        $key = Get-NormalizedWindowsCopyName -Name $file.Name
        $group = $null
        if (-not $groups.TryGetValue($key, [ref]$group)) {
            $group = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
            $groups[$key] = $group
        }
        $group.Add($file)
    }

    $count = 0
    foreach ($group in $groups.Values) {
        if ($group.Count -gt 1) { $count += $group.Count }
    }
    return $count
}

function Get-FolderProbeList {
    Update-ExcludeSet
    $cachedCounts = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rel in $Script:FileCache.Keys) {
        $top = Get-TopFolderKey -RelPath $rel
        if ($cachedCounts.ContainsKey($top)) { $cachedCounts[$top]++ } else { $cachedCounts[$top] = 1 }
    }

    $rootDir = [System.IO.DirectoryInfo]::new($Script:RootPath)
    $items = New-Object System.Collections.Generic.List[psobject]

    # Immediate root files ('.')
    $rootFileCount = 0
    $rootBytes = [long]0
    try {
        foreach ($f in $rootDir.GetFiles()) {
            if (-not (Test-IsExcludedFile $f.FullName)) {
                if ($f.Length -ge $Script:MinFileSizeBytes -and (Test-CategoryMatch $f.Extension)) {
                    $rootFileCount++
                    $rootBytes += $f.Length
                }
            }
        }
    } catch {}

    if ($rootFileCount -gt 0 -or $Script:FolderState.ContainsKey('.')) {
        $st = if ($Script:FolderState.ContainsKey('.')) { $Script:FolderState['.'] } else { $null }
        $cached = if ($cachedCounts.ContainsKey('.')) { $cachedCounts['.'] } else { 0 }
        $rec = if ($rootFileCount -ge $Script:ProbeFileCap) { 'Heavy' } else { 'Recommended' }
        $selected = if ($st) {
            $st.status -eq 'in_progress'
        } else {
            $rec -eq 'Recommended'
        }
        $items.Add([PSCustomObject]@{
            Key         = '.'
            DisplayName = '. (root files)'
            FileCount   = $rootFileCount
            CapHit      = $false
            Bytes       = $rootBytes
            CachedCount = $cached
            PrevStatus  = if ($st) { $st.status } else { '' }
            Rec         = $rec
            Selected    = $selected
        })
    }

    try { $topDirs = @($rootDir.GetDirectories() | Where-Object { -not (Test-IsExcludedDirName $_.Name) } | Sort-Object Name) } catch { $topDirs = @() }
    $probeSw = [System.Diagnostics.Stopwatch]::StartNew()
    $subIdx = 0
    foreach ($sub in $topDirs) {
        $subIdx++
        if ($probeSw.ElapsedMilliseconds -ge 150) {
            Write-InlineProgress -Text "Inspecting folders ($subIdx/$($topDirs.Count)): $($sub.Name)"
            $probeSw.Restart()
        }

        $count = 0
        $bytes = [long]0
        $capHit = $false
        $subSw = [System.Diagnostics.Stopwatch]::StartNew()
        $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
        $stack.Push($sub)

        while ($stack.Count -gt 0) {
            $d = $stack.Pop()
            try {
                foreach ($childDir in $d.GetDirectories()) {
                    if (-not (Test-IsExcludedDirName $childDir.Name)) {
                        $stack.Push($childDir)
                    }
                }
            } catch {}

            try {
                foreach ($f in $d.GetFiles()) {
                    if (-not (Test-IsExcludedFile $f.FullName)) {
                        if ($f.Length -ge $Script:MinFileSizeBytes -and (Test-CategoryMatch $f.Extension)) {
                            $count++
                            $bytes += $f.Length
                            if ($count -ge $Script:ProbeFileCap) {
                                $capHit = $true
                                break
                            }
                        }
                    }
                }
            } catch {}

            if ($capHit -or $subSw.ElapsedMilliseconds -ge $Script:ProbeTimeCapMs) {
                if ($stack.Count -gt 0) { $capHit = $true }
                break
            }
        }

        $st = if ($Script:FolderState.ContainsKey($sub.Name)) { $Script:FolderState[$sub.Name] } else { $null }
        $cached = if ($cachedCounts.ContainsKey($sub.Name)) { $cachedCounts[$sub.Name] } else { 0 }

        $rec = if ($Script:NotRecommendedFolderSet.Contains($sub.Name)) {
            'NotRecommended'
        }
        elseif ($capHit -or $count -ge $Script:ProbeFileCap) {
            'Heavy'
        }
        else {
            'Recommended'
        }

        $selected = if ($st) {
            $st.status -eq 'in_progress'
        }
        else {
            $rec -eq 'Recommended'
        }

        $items.Add([PSCustomObject]@{
            Key         = $sub.Name
            DisplayName = $sub.Name
            FileCount   = $count
            CapHit      = $capHit
            Bytes       = $bytes
            CachedCount = $cached
            PrevStatus  = if ($st) { $st.status } else { '' }
            Rec         = $rec
            Selected    = $selected
        })
    }
    Complete-InlineProgress
    return $items
}

function Get-FolderBadgeInfo {
    param($Item)
    switch ($Item.PrevStatus) {
        'in_progress' { return @{ Label = '[RESUME]'; Color = 'Magenta' } }
        'done'        { return @{ Label = '[DONE]'; Color = 'Cyan' } }
        'skipped'     { return @{ Label = '[SKIPPED]'; Color = 'DarkYellow' } }
    }
    switch ($Item.Rec) {
        'NotRecommended' { return @{ Label = '[SKIP REC]'; Color = 'Red' } }
        'Heavy'          { return @{ Label = '[HEAVY]'; Color = 'Yellow' } }
        default          { return @{ Label = '[RECOMMENDED]'; Color = 'Green' } }
    }
}

function Select-ScanFolders {
    param(
        [System.Collections.Generic.List[psobject]]$Items,
        [string]$ReasonText = ''
    )

    if (-not $Items -or $Items.Count -eq 0) { return $null }

    $cursor = 0
    $scrollTop = 0
    $notice = $ReasonText
    $noticeColor = 'Yellow'

    $renderItemLine = {
        param($idx, $item, $isCursor)
        $badge = Get-FolderBadgeInfo -Item $item
        $prefix = if ($isCursor) { ' > ' } else { '   ' }
        $box = if ($item.Selected) { '[x]' } else { '[ ]' }
        $countStr = if ($item.CapHit) { "$($item.FileCount)+ files" } else { "$($item.FileCount) files" }
        $nameClip = $item.DisplayName
        if ($nameClip.Length -gt 28) { $nameClip = $nameClip.Substring(0, 25) + '...' }
        $cacheNote = if ($item.CachedCount -gt 0) { " ($($item.CachedCount) cached)" } else { '' }

        Write-Host -NoNewline $prefix -ForegroundColor $(if ($isCursor) { 'Cyan' } else { 'Gray' })
        Write-Host -NoNewline "$box " -ForegroundColor $(if ($item.Selected) { 'Green' } else { 'DarkGray' })
        Write-Host -NoNewline ("{0,-28} " -f $nameClip) -ForegroundColor $(if ($isCursor) { 'White' } else { 'Gray' })
        Write-Host -NoNewline ("{0,12} " -f $countStr) -ForegroundColor Gray
        Write-Host -NoNewline ("{0,-13}" -f $badge.Label) -ForegroundColor $badge.Color
        if ($cacheNote) { Write-Host -NoNewline $cacheNote -ForegroundColor Cyan }
        Write-Host ""
    }

    if ([Console]::IsInputRedirected) {
        while ($true) {
            Clear-Host
            Write-Host "  ---- Select Folders to Scan ----" -ForegroundColor Magenta
            Write-Host "  Target: $Script:RootPath" -ForegroundColor Gray
            Write-Host "  Legend: " -NoNewline -ForegroundColor Gray
            Write-Host "Recommended  " -NoNewline -ForegroundColor Green
            Write-Host "Heavy  " -NoNewline -ForegroundColor Yellow
            Write-Host "System/App  " -NoNewline -ForegroundColor Red
            Write-Host "Done  " -NoNewline -ForegroundColor Cyan
            Write-Host "Resume" -ForegroundColor Magenta
            Write-Host ""
            for ($i = 0; $i -lt $Items.Count; $i++) {
                Write-Host -NoNewline (" {0,2}. " -f ($i + 1)) -ForegroundColor DarkGray
                & $renderItemLine $i $Items[$i] $false
            }
            Write-Host ""
            if ($notice) { Write-Host "  $notice" -ForegroundColor $noticeColor; Write-Host ""; $notice = $null }
            Write-Host "  Commands: <num> toggle | r=recommended | p=not-done | a=all | n=none | x=reset | Enter=start | q=cancel" -ForegroundColor Gray
            $cmd = Read-Host "  Action"
            if ($null -eq $cmd -or $cmd -eq 'q') { return 'CANCEL' }
            elseif ($cmd -eq '' -or $cmd -eq 'go') {
                $chosen = @($Items | Where-Object { $_.Selected })
                if ($chosen.Count -eq 0) { $notice = "Select at least one folder first."; $noticeColor = 'Red'; continue }
                break
            }
            elseif ($cmd -eq 'a') { foreach ($it in $Items) { $it.Selected = $true } }
            elseif ($cmd -eq 'n') { foreach ($it in $Items) { $it.Selected = $false } }
            elseif ($cmd -eq 'r') { foreach ($it in $Items) { $it.Selected = ($it.Rec -eq 'Recommended' -and $it.PrevStatus -ne 'done') } }
            elseif ($cmd -eq 'p') { foreach ($it in $Items) { $it.Selected = ($it.PrevStatus -ne 'done' -and $it.Rec -ne 'NotRecommended') } }
            elseif ($cmd -eq 'x') {
                Reset-DlrStateAndCache
                foreach ($it in $Items) {
                    $it.PrevStatus = ''
                    $it.CachedCount = 0
                    $it.Selected = ($it.Rec -eq 'Recommended')
                }
                $notice = "Saved progress and cache cleared."
                $noticeColor = 'Green'
            }
            elseif ($cmd -match '^\d+$') {
                $num = [int]$cmd - 1
                if ($num -ge 0 -and $num -lt $Items.Count) { $Items[$num].Selected = -not $Items[$num].Selected }
            }
        }
    }
    else {
        $confirmed = $false
        $prevVis = $true
        try { $prevVis = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch {}
        try {
            while (-not $confirmed) {
                $viewHeight = 14
                try { $viewHeight = [Math]::Max(6, [Console]::WindowHeight - 13) } catch {}
                if ($cursor -lt $scrollTop) { $scrollTop = $cursor }
                if ($cursor -ge ($scrollTop + $viewHeight)) { $scrollTop = $cursor - $viewHeight + 1 }
                $endIdx = [Math]::Min($Items.Count - 1, $scrollTop + $viewHeight - 1)

                Clear-Host
                Write-Host "  ---- Select Folders to Scan ----" -ForegroundColor Magenta
                Write-Host "  Target: $Script:RootPath" -ForegroundColor Gray
                Write-Host "  Legend: " -NoNewline -ForegroundColor Gray
                Write-Host "Recommended  " -NoNewline -ForegroundColor Green
                Write-Host "Heavy (many files)  " -NoNewline -ForegroundColor Yellow
                Write-Host "System/App  " -NoNewline -ForegroundColor Red
                Write-Host "Done (cached)  " -NoNewline -ForegroundColor Cyan
                Write-Host "Resume" -ForegroundColor Magenta
                Write-Host ""

                if ($scrollTop -gt 0) {
                    Write-Host "   ... ($scrollTop more above)" -ForegroundColor DarkGray
                }
                for ($i = $scrollTop; $i -le $endIdx; $i++) {
                    & $renderItemLine $i $Items[$i] ($i -eq $cursor)
                }
                $below = $Items.Count - 1 - $endIdx
                if ($below -gt 0) {
                    Write-Host "   ... ($below more below)" -ForegroundColor DarkGray
                }

                $selCount = @($Items | Where-Object { $_.Selected }).Count
                Write-Host ""
                Write-Host "  Selected: $selCount / $($Items.Count) folder(s)  |  Cached entries: $($Script:FileCache.Count)" -ForegroundColor White
                if ($notice) {
                    Write-Host "  $notice" -ForegroundColor $noticeColor
                    $notice = $null
                }
                else {
                    Write-Host "  Tip: Include [DONE] folders to catch cross-folder dupes (their hashes are cached)." -ForegroundColor DarkGray
                }
                Write-Host "  [Up/Down] Move  [Space] Toggle  [R] Recommended  [P] Not-Done  [A] All  [N] None" -ForegroundColor Gray
                Write-Host "  [Enter] Start scan   [X] Reset saved state   [Q/Esc] Back" -ForegroundColor Gray

                $key = [Console]::ReadKey($true)
                switch ($key.Key) {
                    'UpArrow'   { if ($cursor -gt 0) { $cursor-- } else { $cursor = $Items.Count - 1 } }
                    'W'         { if ($cursor -gt 0) { $cursor-- } else { $cursor = $Items.Count - 1 } }
                    'K'         { if ($cursor -gt 0) { $cursor-- } else { $cursor = $Items.Count - 1 } }
                    'DownArrow' { if ($cursor -lt $Items.Count - 1) { $cursor++ } else { $cursor = 0 } }
                    'S'         { if ($cursor -lt $Items.Count - 1) { $cursor++ } else { $cursor = 0 } }
                    'J'         { if ($cursor -lt $Items.Count - 1) { $cursor++ } else { $cursor = 0 } }
                    'Spacebar'  { $Items[$cursor].Selected = -not $Items[$cursor].Selected }
                    'A'         { foreach ($it in $Items) { $it.Selected = $true } }
                    'N'         { foreach ($it in $Items) { $it.Selected = $false } }
                    'R'         { foreach ($it in $Items) { $it.Selected = ($it.Rec -eq 'Recommended' -and $it.PrevStatus -ne 'done') } }
                    'P'         { foreach ($it in $Items) { $it.Selected = ($it.PrevStatus -ne 'done' -and $it.Rec -ne 'NotRecommended') } }
                    'X'         {
                        Reset-DlrStateAndCache
                        foreach ($it in $Items) {
                            $it.PrevStatus = ''
                            $it.CachedCount = 0
                            $it.Selected = ($it.Rec -eq 'Recommended')
                        }
                        $notice = "Reset saved folder state and hash cache."
                        $noticeColor = 'Green'
                    }
                    'Escape'    { return 'CANCEL' }
                    'Q'         { return 'CANCEL' }
                    'Enter'     {
                        $chosen = @($Items | Where-Object { $_.Selected })
                        if ($chosen.Count -eq 0) {
                            $notice = "Select at least one folder first (Space to toggle, Q to cancel)."
                            $noticeColor = 'Red'
                        }
                        else {
                            $confirmed = $true
                        }
                    }
                }
            }
        }
        finally {
            try { [Console]::CursorVisible = $prevVis } catch {}
        }
    }

    $selectedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($it in $Items) {
        if ($it.Selected) {
            [void]$selectedSet.Add($it.Key)
            $Script:FolderState[$it.Key] = [PSCustomObject]@{
                status         = 'in_progress'
                fileCount      = $it.FileCount
                capHit         = $it.CapHit
                lastScannedUtc = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        else {
            if (-not ($Script:FolderState.ContainsKey($it.Key) -and $Script:FolderState[$it.Key].status -eq 'done')) {
                $Script:FolderState[$it.Key] = [PSCustomObject]@{
                    status         = 'skipped'
                    fileCount      = $it.FileCount
                    capHit         = $it.CapHit
                    lastScannedUtc = (Get-Date).ToUniversalTime().ToString('o')
                }
            }
        }
    }
    Save-DlrState
    return $selectedSet
}

function Get-CandidateFiles {
    param([System.Collections.Generic.HashSet[string]]$SelectedTopFolders = $null)

    Write-Host "  Scanning folders under: $Script:RootPath" -ForegroundColor Cyan
    Update-ExcludeSet
    $found = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $counter = 0
    $Script:CopySuffixCandidateFiles = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $rootDir = [System.IO.DirectoryInfo]::new($Script:RootPath)
    $includeRootFiles = ($null -eq $SelectedTopFolders) -or ($SelectedTopFolders.Contains('.'))

    if ($includeRootFiles) {
        try { $rootFiles = $rootDir.GetFiles() } catch { $rootFiles = @() }
        $eligibleRoot = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        foreach ($file in $rootFiles) {
            $counter++
            if (($counter % 100 -eq 0) -and $sw.ElapsedMilliseconds -ge 150) {
                Write-InlineProgress -Text "Enumerating files... $counter found"
                $sw.Restart()
            }
            if (-not (Test-IsExcludedFile $file.FullName)) {
                if ($file.Length -ge $Script:MinFileSizeBytes -and (Test-CategoryMatch $file.Extension)) {
                    $found.Add($file)
                    $eligibleRoot.Add($file)
                }
            }
        }
        $Script:CopySuffixCandidateFiles += Get-WindowsCopyCandidateFileCount -Files $eligibleRoot
    }

    $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    try { $topSubDirs = $rootDir.GetDirectories() } catch { $topSubDirs = @() }
    foreach ($subDir in $topSubDirs) {
        if (-not (Test-IsExcludedDirName $subDir.Name)) {
            if ($null -eq $SelectedTopFolders -or $SelectedTopFolders.Contains($subDir.Name)) {
                $stack.Push($subDir)
            }
        }
    }

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()

        try { $subDirs = $dir.GetDirectories() } catch { $subDirs = @() }
        foreach ($subDir in $subDirs) {
            if (-not (Test-IsExcludedDirName $subDir.Name)) {
                $stack.Push($subDir)
            }
        }

        try { $files = $dir.GetFiles() } catch { $files = @() }
        $eligibleInDirectory = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        foreach ($file in $files) {
            $counter++
            if (($counter % 100 -eq 0) -and $sw.ElapsedMilliseconds -ge 150) {
                Write-InlineProgress -Text "Enumerating files... $counter found"
                $sw.Restart()
            }
            if (-not (Test-IsExcludedFile $file.FullName)) {
                if ($file.Length -ge $Script:MinFileSizeBytes) {
                    if (Test-CategoryMatch $file.Extension) {
                        $found.Add($file)
                        $eligibleInDirectory.Add($file)
                    }
                }
            }
        }
        $Script:CopySuffixCandidateFiles += Get-WindowsCopyCandidateFileCount -Files $eligibleInDirectory
    }

    Complete-InlineProgress
    Write-Host "  Total files considered: $($found.Count)" -ForegroundColor Gray
    return $found
}

function Group-FilesBySize {
    param([System.Collections.Generic.List[System.IO.FileInfo]]$Files)
    $buckets = New-Object 'System.Collections.Generic.Dictionary[long,System.Collections.Generic.List[System.IO.FileInfo]]'
    foreach ($f in $Files) {
        $list = $null
        if (-not $buckets.TryGetValue($f.Length, [ref]$list)) {
            $list = New-Object System.Collections.Generic.List[System.IO.FileInfo]
            $buckets[$f.Length] = $list
        }
        $list.Add($f)
    }
    $candidates = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    foreach ($list in $buckets.Values) {
        if ($list.Count -gt 1) {
            foreach ($item in $list) { $candidates.Add($item) }
        }
    }
    return $candidates
}

# Builds a RunspacePool whose worker runspaces have Read-SampleBlock / Get-SampledKey /
# Get-FullFileHash predefined, so parallel workers can call them without re-declaring them.
function New-DlrRunspacePool {
    param([int]$MaxThreads)
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Read-SampleBlock', ${function:Read-SampleBlock}))
    $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Get-SampledKey', ${function:Get-SampledKey}))
    $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Get-FullFileHash', ${function:Get-FullFileHash}))
    $pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $MaxThreads), $iss, $Host)
    $pool.ApartmentState = 'MTA'
    $pool.Open()
    return $pool
}

# Runs $Worker (a scriptblock taking one FileInfo positional arg and returning a result
# object) over $Files, either sequentially (small file counts, or MaxThreads<=1) or in
# parallel via a RunspacePool. Aggregation always happens back on the calling thread.
function Invoke-DlrParallelStage {
    param(
        [System.Collections.Generic.List[System.IO.FileInfo]]$Files,
        [scriptblock]$Worker,
        [string]$ActivityName,
        [int]$MaxThreads,
        [int]$MinParallelThreshold = 32,
        [scriptblock]$OnBatch = $null
    )

    $total = $Files.Count
    $results = New-Object System.Collections.Generic.List[psobject]
    if ($total -eq 0) { return $results }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if ($total -lt $MinParallelThreshold -or $MaxThreads -le 1) {
        $i = 0
        $batch = New-Object System.Collections.Generic.List[psobject]
        foreach ($f in $Files) {
            $i++
            $res = & $Worker $f
            $results.Add($res)
            $batch.Add($res)
            if ($OnBatch -and ($batch.Count -ge 200 -or $i -eq $total)) {
                & $OnBatch $batch
                $batch.Clear()
            }
            if ($sw.ElapsedMilliseconds -ge 150 -or $i -eq $total) {
                Write-InlineProgress -Text $f.Name -Current $i -Total $total
                $sw.Restart()
            }
        }
        Complete-InlineProgress
        return $results
    }

    $pool = New-DlrRunspacePool -MaxThreads $MaxThreads
    $workers = New-Object System.Collections.Generic.List[psobject]
    try {
        $inQueue = [System.Collections.Concurrent.ConcurrentQueue[System.IO.FileInfo]]::new()
        foreach ($f in $Files) { $inQueue.Enqueue($f) }
        $outQueue = [System.Collections.Concurrent.ConcurrentQueue[psobject]]::new()

        $workerLoopText = @"
param(`$inQueue, `$outQueue)
`$fn = { $($Worker.ToString()) }
`$f = `$null
while (`$inQueue.TryDequeue([ref]`$f)) {
    try {
        `$res = & `$fn `$f
        if (`$null -ne `$res) { `$outQueue.Enqueue(`$res) }
    }
    catch {
        `$outQueue.Enqueue([PSCustomObject]@{ File = `$f; Result = `$null })
    }
}
"@
        $workerCount = [Math]::Min([Math]::Max(1, $MaxThreads), $total)
        for ($w = 0; $w -lt $workerCount; $w++) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($workerLoopText).AddArgument($inQueue).AddArgument($outQueue)
            $handle = $ps.BeginInvoke()
            $workers.Add([PSCustomObject]@{ PS = $ps; Handle = $handle })
        }

        $completedCount = 0
        $batch = New-Object System.Collections.Generic.List[psobject]
        while ($true) {
            $item = $null
            while ($outQueue.TryDequeue([ref]$item)) {
                $results.Add($item)
                $batch.Add($item)
                $completedCount++
            }
            if ($OnBatch -and $batch.Count -ge 200) {
                & $OnBatch $batch
                $batch.Clear()
            }

            $allDone = $true
            for ($idx = $workers.Count - 1; $idx -ge 0; $idx--) {
                $wk = $workers[$idx]
                if ($wk.Handle.IsCompleted) {
                    try { [void]$wk.PS.EndInvoke($wk.Handle) } catch {}
                    $wk.PS.Dispose()
                    $workers.RemoveAt($idx)
                }
                else {
                    $allDone = $false
                }
            }

            if ($sw.ElapsedMilliseconds -ge 150 -or $allDone) {
                Write-InlineProgress -Text $ActivityName -Current $completedCount -Total $total
                $sw.Restart()
            }
            if ($allDone -and $outQueue.IsEmpty) { break }
            Start-Sleep -Milliseconds 25
        }
        if ($OnBatch -and $batch.Count -gt 0) {
            & $OnBatch $batch
            $batch.Clear()
        }
        Complete-InlineProgress
    }
    finally {
        foreach ($wk in $workers) {
            try { $wk.PS.Stop() } catch {}
            try { $wk.PS.Dispose() } catch {}
        }
        $pool.Close()
        $pool.Dispose()
    }
    return $results
}

function Prune-WalkedFolderCache {
    param(
        [System.Collections.Generic.List[System.IO.FileInfo]]$SeenFiles,
        [System.Collections.Generic.HashSet[string]]$WalkedTopFolders
    )
    if ($Script:FileCache.Count -eq 0) { return }
    $seenRel = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $SeenFiles) { [void]$seenRel.Add((Get-RelativeRootPath -FullPath $f.FullName)) }

    $toRemove = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $Script:FileCache.Keys) {
        if ($seenRel.Contains($rel)) { continue }
        $top = Get-TopFolderKey -RelPath $rel
        if ($null -eq $WalkedTopFolders -or $WalkedTopFolders.Contains($top)) {
            $toRemove.Add($rel)
        }
    }
    foreach ($r in $toRemove) {
        [void]$Script:FileCache.Remove($r)
        $Script:CacheDirty = $true
    }
}

function Complete-WalkedFolderStates {
    param(
        [System.Collections.Generic.List[System.IO.FileInfo]]$AllFiles,
        [System.Collections.Generic.HashSet[string]]$SelectedTopFolders
    )
    $countsByTop = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $AllFiles) {
        $top = Get-TopFolderKey -RelPath (Get-RelativeRootPath -FullPath $f.FullName)
        if ($countsByTop.ContainsKey($top)) { $countsByTop[$top]++ } else { $countsByTop[$top] = 1 }
    }
    $nowUtc = (Get-Date).ToUniversalTime().ToString('o')
    if ($null -ne $SelectedTopFolders) {
        foreach ($k in $SelectedTopFolders) {
            $c = if ($countsByTop.ContainsKey($k)) { $countsByTop[$k] } else { 0 }
            $Script:FolderState[$k] = [PSCustomObject]@{ status = 'done'; fileCount = $c; capHit = $false; lastScannedUtc = $nowUtc }
        }
    }
    else {
        foreach ($k in $countsByTop.Keys) {
            $Script:FolderState[$k] = [PSCustomObject]@{ status = 'done'; fileCount = $countsByTop[$k]; capHit = $false; lastScannedUtc = $nowUtc }
        }
    }
    Save-DlrState
}

function Find-Duplicates {
    param(
        [System.Collections.Generic.HashSet[string]]$SelectedTopFolders = $null,
        [switch]$AutoSelectOnLarge
    )

    $hasState = Load-DlrState
    Load-DlrCache

    if ($null -eq $SelectedTopFolders -and $AutoSelectOnLarge) {
        $probeList = Get-FolderProbeList
        $totalProbed = 0
        $anyCap = $false
        foreach ($p in $probeList) {
            $totalProbed += $p.FileCount
            if ($p.CapHit) { $anyCap = $true }
        }
        if ($probeList.Count -ge 2 -and ($hasState -or $anyCap -or $totalProbed -ge $Script:LargeFolderPromptThreshold)) {
            $reason = if ($hasState) {
                "Loaded saved progress from .dupelocatr.json. Reselect folders or press Enter to continue."
            }
            else {
                "Large folder tree detected ($totalProbed+ files). Uncheck heavy/unwanted folders to avoid freezing."
            }
            $choice = Select-ScanFolders -Items $probeList -ReasonText $reason
            if ($choice -is [string] -and $choice -eq 'CANCEL') { return 'CANCELLED' }
            $SelectedTopFolders = $choice
            Write-Banner
        }
    }

    $scanSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $allFiles = Get-CandidateFiles -SelectedTopFolders $SelectedTopFolders
        if ($allFiles.Count -eq 0) {
            Complete-WalkedFolderStates -AllFiles $allFiles -SelectedTopFolders $SelectedTopFolders
            $Script:LastScanDuration = $scanSw.Elapsed
            Write-Host "  No files found to compare." -ForegroundColor Yellow
            return $null
        }

        Prune-WalkedFolderCache -SeenFiles $allFiles -WalkedTopFolders $SelectedTopFolders

        # ---- Stage 1: group by size (instant) ----
        Write-Host "  Stage 1/3: grouping by file size..." -ForegroundColor Cyan
        $sizeCandidates = Group-FilesBySize -Files $allFiles

        if ($Script:CopySuffixCandidateFiles -gt 0) {
            Write-Host "  $($Script:CopySuffixCandidateFiles) file(s) share a Windows copy-style name in the same folder; content will still be verified by hash." -ForegroundColor Gray
        }

        if ($sizeCandidates.Count -eq 0) {
            Complete-WalkedFolderStates -AllFiles $allFiles -SelectedTopFolders $SelectedTopFolders
            $Script:LastScanDuration = $scanSw.Elapsed
            Write-Host "  Every file has a unique size - nothing to compare further." -ForegroundColor Yellow
            return $null
        }
        Write-Host "  $($sizeCandidates.Count) file(s) share a size with at least one other file." -ForegroundColor Gray

        $resolvedMaxThreads = if ($Script:MaxThreads -gt 0) { $Script:MaxThreads } else { [Math]::Min(8, [Environment]::ProcessorCount) }

        # ---- Stage 2: tiered sampling (small files bypass directly to Stage 3; reuse cached sample keys) ----
        Write-Host "  Stage 2/3: tiered content sampling..." -ForegroundColor Cyan
        $directQueue = New-Object System.Collections.Generic.List[System.IO.FileInfo]  # < 10 MB
        $sampleMap   = @{}                                                              # >= 10 MB
        $toSample    = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        $sampleCachedHits = 0

        foreach ($f in $sizeCandidates) {
            if ($f.Length -lt $Script:SmallFileLimitBytes) {
                $directQueue.Add($f)
                continue
            }
            $cached = Get-CachedFileEntry -File $f
            if ($cached -and -not [string]::IsNullOrEmpty($cached.SampleKey)) {
                $sampleCachedHits++
                $key = "$($f.Length)_$($cached.SampleKey)"
                if (-not $sampleMap.ContainsKey($key)) {
                    $sampleMap[$key] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                }
                $sampleMap[$key].Add($f)
            }
            else {
                $toSample.Add($f)
            }
        }

        if ($toSample.Count -gt 0) {
            $stage2Worker = [scriptblock]::Create(@"
param(`$f)
`$key = Get-SampledKey -Path `$f.FullName -FileLength `$f.Length -SmallFileLimitBytes $($Script:SmallFileLimitBytes) -LargeFileLimitBytes $($Script:LargeFileLimitBytes) -SampleBytes $($Script:SampleBytes)
[PSCustomObject]@{ File = `$f; Result = `$key }
"@)
            $Script:SampleBatchCount = 0
            $onSampleBatch = {
                param($items)
                foreach ($it in $items) {
                    if ($it.Result -and $it.Result -ne 'SMALL') {
                        Set-CachedSampleKey -File $it.File -SampleKey $it.Result
                        $Script:SampleBatchCount++
                    }
                }
                if ($Script:SampleBatchCount -ge 200) {
                    Save-DlrCache
                    $Script:SampleBatchCount = 0
                }
            }
            $sampleResults = Invoke-DlrParallelStage -Files $toSample -Worker $stage2Worker -ActivityName "Sampling" -MaxThreads $resolvedMaxThreads -OnBatch $onSampleBatch

            foreach ($r in $sampleResults) {
                $f = $r.File
                $sampleKey = $r.Result
                if ($null -ne $sampleKey -and $sampleKey -ne 'SMALL') {
                    $key = "$($f.Length)_$sampleKey"
                    if (-not $sampleMap.ContainsKey($key)) {
                        $sampleMap[$key] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                    }
                    $sampleMap[$key].Add($f)
                }
            }
        }
        if ($sampleCachedHits -gt 0) {
            Write-Host "  Reused $sampleCachedHits cached sample(s); sampled $($toSample.Count) file(s)." -ForegroundColor Gray
        }

        $fullCandidates = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        foreach ($item in $directQueue) { $fullCandidates.Add($item) }
        foreach ($key in $sampleMap.Keys) {
            if ($sampleMap[$key].Count -gt 1) {
                foreach ($item in $sampleMap[$key]) { $fullCandidates.Add($item) }
            }
        }

        if ($fullCandidates.Count -eq 0) {
            Complete-WalkedFolderStates -AllFiles $allFiles -SelectedTopFolders $SelectedTopFolders
            $Script:LastScanDuration = $scanSw.Elapsed
            Write-Host "  Sampling found no content matches." -ForegroundColor Yellow
            return $null
        }
        $smallCount  = $directQueue.Count
        $sampleCount = $fullCandidates.Count - $smallCount
        Write-Host "  $smallCount small file(s) queued for direct hash; $sampleCount larger file(s) passed sample check." -ForegroundColor Gray

        # ---- Stage 3: full hash confirmation (reuses cached full hashes) ----
        Write-Host "  Stage 3/3: confirming with a full $Script:HashAlgo hash..." -ForegroundColor Cyan
        $fullMap = @{}
        $toHash = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        $hashCachedHits = 0

        foreach ($f in $fullCandidates) {
            $cached = Get-CachedFileEntry -File $f
            if ($cached -and $cached.HashAlgo -eq $Script:HashAlgo -and -not [string]::IsNullOrEmpty($cached.FullHash)) {
                $hashCachedHits++
                $key = "$($f.Length)_$($cached.FullHash)"
                if (-not $fullMap.ContainsKey($key)) {
                    $fullMap[$key] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                }
                $fullMap[$key].Add($f)
            }
            else {
                $toHash.Add($f)
            }
        }

        if ($toHash.Count -gt 0) {
            $hashAlgoLiteral = $Script:HashAlgo
            $stage3Worker = [scriptblock]::Create(
                "param(`$f) `$h = Get-FullFileHash -Path `$f.FullName -Algorithm '$hashAlgoLiteral'; [PSCustomObject]@{ File = `$f; Result = `$h }"
            )
            $Script:HashBatchCount = 0
            $onHashBatch = {
                param($items)
                foreach ($it in $items) {
                    if ($it.Result) {
                        Set-CachedFullHash -File $it.File -Algorithm $Script:HashAlgo -FullHash $it.Result
                        $Script:HashBatchCount++
                    }
                }
                if ($Script:HashBatchCount -ge 200) {
                    Save-DlrCache
                    $Script:HashBatchCount = 0
                }
            }
            $hashResults = Invoke-DlrParallelStage -Files $toHash -Worker $stage3Worker -ActivityName "Hashing" -MaxThreads $resolvedMaxThreads -OnBatch $onHashBatch

            foreach ($r in $hashResults) {
                $f = $r.File
                $h = $r.Result
                if ($h) {
                    $key = "$($f.Length)_$h"
                    if (-not $fullMap.ContainsKey($key)) {
                        $fullMap[$key] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                    }
                    $fullMap[$key].Add($f)
                }
            }
        }
        if ($hashCachedHits -gt 0) {
            Write-Host "  Reused $hashCachedHits cached hash(es); hashed $($toHash.Count) file(s)." -ForegroundColor Gray
        }

        # ---- Build result groups ----
        $results = @()
        foreach ($key in $fullMap.Keys) {
            $group = $fullMap[$key]
            if ($group.Count -gt 1) {
                $sorted = switch ($Script:KeepStrategy) {
                    'Oldest' { $group | Sort-Object LastWriteTime }
                    'Newest' { $group | Sort-Object LastWriteTime -Descending }
                    'ShortestPath' { $group | Sort-Object { $_.FullName.Length } }
                    default { $group | Sort-Object FullName }
                }
                $keep = $sorted[0]
                $dupes = @($sorted | Select-Object -Skip 1)
                $results += [PSCustomObject]@{
                    Hash           = $key
                    SizeEach       = $keep.Length
                    KeepFile       = $keep
                    DuplicateFiles = $dupes
                }
            }
        }

        # Mark walked top-level folders as done in .dupelocatr.json
        Complete-WalkedFolderStates -AllFiles $allFiles -SelectedTopFolders $SelectedTopFolders

        $Script:LastScanDuration = $scanSw.Elapsed
        return $results
    }
    finally {
        Save-DlrCache
    }
}

# ======================================================================
#  REPORTING
# ======================================================================
function Write-DuplicateLog {
    param($Results)
    $lines = @()
    $lines += "DupeLocatr scan log - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    $lines += "Root: $Script:RootPath"
    $lines += "Hash algorithm: $Script:HashAlgo | Keep strategy: $Script:KeepStrategy | Category filter: $Script:CategoryFilter"
    $lines += "-----------------------------------------------------------"
    $n = 1
    foreach ($grp in $Results) {
        $lines += "Group $n (size each: $(Format-Size $grp.SizeEach))"
        $lines += "  KEEP: $($grp.KeepFile.FullName)"
        foreach ($d in $grp.DuplicateFiles) { $lines += "  DUPE: $($d.FullName)" }
        $n++
    }
    $lines += ""
    Add-Content -LiteralPath $Script:LogPath -Value $lines -Encoding UTF8
}

function Show-DetailedList {
    param($Results)
    $Results = @($Results)
    Clear-Host
    Write-Host "  ---- Duplicate Details ($($Results.Count) group(s)) ----" -ForegroundColor Magenta
    $n = 1
    foreach ($grp in $Results) {
        Write-Host ""
        Write-Host "  Group $n  (size each: $(Format-Size $grp.SizeEach))" -ForegroundColor Cyan
        Write-Host "    KEEP  -> $(Get-DisplayPath $grp.KeepFile.FullName)" -ForegroundColor Green
        foreach ($d in $grp.DuplicateFiles) {
            Write-Host "    DUPE  -> $(Get-DisplayPath $d.FullName)" -ForegroundColor Yellow
        }
        if (($n % 10 -eq 0) -and ($n -lt $Results.Count)) {
            Write-Host ""
            $nav = Read-Host "  Showing $n of $($Results.Count) groups - press Enter for next 10, or 'q' to go back"
            if ($nav -eq 'q') { return }
        }
        $n++
    }
    Write-Host ""
    Read-Host "  Press Enter to go back" | Out-Null
}

function Export-DuplicateReport {
    param($Results)
    $csvPath = Join-Path $Script:RootPath ("dupeLocatr_report_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    $rows = @()
    $n = 1
    foreach ($grp in $Results) {
        $rows += [PSCustomObject]@{ Group = $n; Role = 'KEEP'; Path = $grp.KeepFile.FullName; SizeBytes = $grp.SizeEach }
        foreach ($d in $grp.DuplicateFiles) {
            $rows += [PSCustomObject]@{ Group = $n; Role = 'DUPLICATE'; Path = $d.FullName; SizeBytes = $grp.SizeEach }
        }
        $n++
    }
    $rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    return $csvPath
}

# ======================================================================
#  ACTIONS  (both ask for confirmation before touching anything)
# ======================================================================
function Invoke-MoveDuplicates {
    param($Results)

    $allDupes = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    foreach ($grp in $Results) { foreach ($d in $grp.DuplicateFiles) { $allDupes.Add($d) } }
    $count = $allDupes.Count
    $totalSize = ($allDupes | Measure-Object Length -Sum).Sum

    Write-Host ""
    Write-Host "  This will MOVE $count duplicate file(s) ($(Format-Size $totalSize)) into:" -ForegroundColor Yellow
    Write-Host "    $(Join-Path $Script:RootPath $Script:DupeFolderName)" -ForegroundColor Yellow
    $confirm = Read-Host "  Type Y to continue, anything else to cancel"
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Host "  Cancelled. No files were moved." -ForegroundColor Gray
        return
    }

    $destFolder = Join-Path $Script:RootPath $Script:DupeFolderName
    if (-not (Test-Path -LiteralPath $destFolder)) {
        New-Item -ItemType Directory -Path $destFolder | Out-Null
    }

    $i = 0
    $moved = 0
    $errors = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($f in $allDupes) {
        $i++
        if ($sw.ElapsedMilliseconds -ge 150 -or $i -eq $count) {
            Write-InlineProgress -Text "Moving $($f.Name)" -Current $i -Total $count
            $sw.Restart()
        }

        $destName = $f.Name
        $destPath = Join-Path $destFolder $destName
        if (Test-Path -LiteralPath $destPath) {
            $parentTag = ($f.Directory.Name -replace '[^\w\-]', '_')
            $destName = "{0}__{1}" -f $parentTag, $f.Name
            $destPath = Join-Path $destFolder $destName
            $dupCounter = 1
            while (Test-Path -LiteralPath $destPath) {
                $destName = "{0}__{1}__{2}" -f $parentTag, $dupCounter, $f.Name
                $destPath = Join-Path $destFolder $destName
                $dupCounter++
            }
        }

        try {
            robocopy $f.DirectoryName $destFolder $f.Name /MOV /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
            $movedRaw = Join-Path $destFolder $f.Name
            if ((Test-Path -LiteralPath $movedRaw) -and ($destName -ne $f.Name)) {
                Rename-Item -LiteralPath $movedRaw -NewName $destName -ErrorAction SilentlyContinue
            }
            if ((Test-Path -LiteralPath $movedRaw) -or (Test-Path -LiteralPath $destPath)) {
                $moved++
            }
            else {
                $errors++
            }
        }
        catch {
            $errors++
        }
    }
    Complete-InlineProgress

    Write-Host ""
    Write-Host "  Done. Moved $moved file(s), $errors error(s)." -ForegroundColor Green
    Add-Content -LiteralPath $Script:LogPath -Value "Action: MOVE - $moved moved, $errors errors - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    Read-Host "  Press Enter to continue" | Out-Null
}

function Invoke-DeleteDuplicates {
    param($Results)

    $hasVB = $true
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop } catch { $hasVB = $false }

    $allDupes = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    foreach ($grp in $Results) { foreach ($d in $grp.DuplicateFiles) { $allDupes.Add($d) } }
    $count = $allDupes.Count
    $totalSize = ($allDupes | Measure-Object Length -Sum).Sum

    Write-Host ""
    Write-Host "  This will send $count duplicate file(s) ($(Format-Size $totalSize)) to the Recycle Bin." -ForegroundColor Red
    Write-Host "  They can be restored from the Recycle Bin afterward if you change your mind." -ForegroundColor Gray
    $confirm = Read-Host "  Type YES (all caps) to confirm, anything else cancels"
    if ($confirm -cne 'YES') {
        Write-Host "  Cancelled. No files were deleted." -ForegroundColor Gray
        return
    }

    $i = 0
    $deleted = 0
    $errors = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($f in $allDupes) {
        $i++
        if ($sw.ElapsedMilliseconds -ge 150 -or $i -eq $count) {
            Write-InlineProgress -Text "Deleting $($f.Name)" -Current $i -Total $count
            $sw.Restart()
        }
        try {
            if ($hasVB) {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                    $f.FullName,
                    [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                    [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
                )
            }
            else {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            }
            $deleted++
        }
        catch {
            $errors++
        }
    }
    Complete-InlineProgress

    Write-Host ""
    Write-Host "  Done. Deleted $deleted file(s), $errors error(s)." -ForegroundColor Green
    Add-Content -LiteralPath $Script:LogPath -Value "Action: DELETE - $deleted deleted, $errors errors - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    Read-Host "  Press Enter to continue" | Out-Null
}

# ======================================================================
#  MENUS
# ======================================================================
function Show-ScanResults {
    param($Results)

    if ($null -eq $Results) { $Results = @() } else { $Results = @($Results) }
    if ($Results.Count -eq 0) {
        Write-Host ""
        Write-Host "  No duplicate files found. This folder looks clean." -ForegroundColor Green
        Read-Host "  Press Enter to return to the menu" | Out-Null
        return
    }

    $Script:LastResults = $Results
    $totalDupeFiles = ($Results | ForEach-Object { $_.DuplicateFiles.Count } | Measure-Object -Sum).Sum
    $totalDupeSize = ($Results | ForEach-Object { $_.DuplicateFiles.Count * $_.SizeEach } | Measure-Object -Sum).Sum
    Write-DuplicateLog -Results $Results

    $done = $false
    $scanNotice = $null
    $scanNoticeColor = 'Green'
    while (-not $done) {
        Write-Host ""
        Write-Host "  ===================== SCAN COMPLETE =====================" -ForegroundColor Magenta
        Write-Host "   Duplicate groups found : $($Results.Count)" -ForegroundColor White
        Write-Host "   Duplicate files found  : $totalDupeFiles" -ForegroundColor Yellow
        Write-Host "   Space that can be freed: $(Format-Size $totalDupeSize)" -ForegroundColor Yellow
        Write-Host "   Scan duration          : $(Format-Duration $Script:LastScanDuration)" -ForegroundColor Gray
        Write-Host "  ===========================================================" -ForegroundColor Magenta
        Write-Host ""
        if ($scanNotice) {
            Write-Host "  $scanNotice" -ForegroundColor $scanNoticeColor
            Write-Host ""
            $scanNotice = $null
        }
        Write-Host "  What would you like to do?" -ForegroundColor Cyan
        Write-Host "   [1] View the detailed list"
        Write-Host "   [2] Move duplicates to '$Script:DupeFolderName' folder (safe, undoable)"
        Write-Host "   [3] Delete duplicates (sent to Recycle Bin, recoverable)"
        Write-Host "   [4] Export report to CSV"
        Write-Host "   [5] Return to main menu"
        $choice = Read-Host "  Choose an option (1-5)"
        switch ($choice) {
            '1' { Show-DetailedList -Results $Results }
            '2' { Invoke-MoveDuplicates -Results $Results; $done = $true }
            '3' { Invoke-DeleteDuplicates -Results $Results; $done = $true }
            '4' {
                $csvPath = Export-DuplicateReport -Results $Results
                $scanNotice = "Report saved to: $csvPath"
                $scanNoticeColor = 'Green'
            }
            '5' { $done = $true }
            default {
                $scanNotice = "Invalid choice. Please enter 1-5."
                $scanNoticeColor = 'Red'
            }
        }
    }
}

function Show-SettingsMenu {
    $back = $false
    $notice = $null
    $noticeColor = 'Red'
    while (-not $back) {
        Clear-Host
        Write-Host "  ---- Settings ----" -ForegroundColor Magenta
        Write-Host "   [1] Hash algorithm        : $Script:HashAlgo"
        Write-Host "   [2] Keep strategy         : $Script:KeepStrategy"
        Write-Host "   [3] Category filter       : $Script:CategoryFilter"
        Write-Host "   [4] Excluded folders      : $($Script:ExcludeFolders -join ', ')"
        Write-Host "   [5] Duplicate folder name : $Script:DupeFolderName"
        $threadLabel = if ($Script:MaxThreads -gt 0) { "$Script:MaxThreads" } else { "Auto (min(8, $([Environment]::ProcessorCount)))" }
        Write-Host "   [6] Parallel threads      : $threadLabel"
        Write-Host "   [7] Back to main menu"
        Write-Host ""
        if ($notice) {
            Write-Host "  $notice" -ForegroundColor $noticeColor
            Write-Host ""
            $notice = $null
        }
        $c = Read-Host "  Choose an option (1-7)"
        switch ($c) {
            '1' {
                Write-Host "   a) MD5 (fast, default)"
                Write-Host "   b) SHA256 (slower, stronger)"
                $h = Read-Host "  Choose"
                if ($h -eq 'b') { $Script:HashAlgo = 'SHA256' } else { $Script:HashAlgo = 'MD5' }
            }
            '2' {
                Write-Host "   a) First (alphabetically first path) - default"
                Write-Host "   b) Oldest (earliest modified date kept)"
                Write-Host "   c) Newest (latest modified date kept)"
                Write-Host "   d) ShortestPath (keep the shallowest copy)"
                $k = Read-Host "  Choose"
                switch ($k) {
                    'b' { $Script:KeepStrategy = 'Oldest' }
                    'c' { $Script:KeepStrategy = 'Newest' }
                    'd' { $Script:KeepStrategy = 'ShortestPath' }
                    default { $Script:KeepStrategy = 'First' }
                }
            }
            '3' {
                Write-Host "   Categories: All, Images, Videos, Music, Text, Documents, Archives"
                $cat = Read-Host "  Type a category"
                if ($cat -eq 'All' -or $Script:Categories.ContainsKey($cat)) {
                    $Script:CategoryFilter = $cat
                }
                else {
                    $notice = "Unknown category '$cat', keeping '$Script:CategoryFilter'."
                    $noticeColor = 'Red'
                }
            }
            '4' {
                $newList = Read-Host "  Enter comma-separated folder names to exclude (replaces current list)"
                if ($newList) {
                    $Script:ExcludeFolders = @(($newList -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    $Script:ExcludeFolders += $Script:DupeFolderName
                    Update-ExcludeSet
                }
            }
            '5' {
                $newName = Read-Host "  Enter new duplicate folder name"
                if ($newName) { $Script:DupeFolderName = $newName }
            }
            '6' {
                Write-Host "   Enter a thread count, or leave blank / type 'auto' for automatic (min(8, CPU cores))."
                Write-Host "   Enter 1 to disable parallelism entirely."
                $t = Read-Host "  Choose"
                if ([string]::IsNullOrWhiteSpace($t) -or $t -eq 'auto') {
                    $Script:MaxThreads = 0
                }
                elseif ($t -match '^\d+$' -and [int]$t -gt 0) {
                    $Script:MaxThreads = [int]$t
                }
                else {
                    $notice = "Invalid thread count '$t', keeping current setting."
                    $noticeColor = 'Red'
                }
            }
            '7' { $back = $true }
            default { $notice = "Invalid choice. Please enter 1-7."; $noticeColor = 'Red' }
        }
    }
}

function Show-Help {
    Write-Host "  COMMANDS" -ForegroundColor Magenta
    Write-Host "   dlr                  Scan the current directory" -ForegroundColor White
    Write-Host "   dlr <folder>         Scan a specific folder, e.g. dlr D:\Photos" -ForegroundColor White
    Write-Host "   dlr help | -h | /?   Show this help" -ForegroundColor White
    Write-Host ""
    Write-Host "  Without the shim:  powershell -File DupeLocatr.ps1 [-Path <folder>] [-Help]" -ForegroundColor Gray
    Write-Host ""
    Write-Host "  MENU" -ForegroundColor Magenta
    Write-Host "   [1] Scan   [2] Choose folders / resume   [3] Settings   [4] View log   [5] Help   [6] Exit" -ForegroundColor White
    Write-Host ""
}

function Show-MainMenu {
    $exit = $false
    $menuNotice = $null
    while (-not $exit) {
        Write-Banner
        $threadSummary = if ($Script:MaxThreads -gt 0) { "$Script:MaxThreads" } else { "Auto" }
        $hasSavedState = [System.IO.File]::Exists($Script:StatePath)
        $stateLabel = if ($hasSavedState) { " | State: Saved (.dupelocatr.json)" } else { "" }
        Write-Host "  Target : $Script:RootPath (includes subfolders)" -ForegroundColor Gray
        Write-Host "  Config : $Script:HashAlgo | Keep: $Script:KeepStrategy | Filter: $Script:CategoryFilter | Threads: $threadSummary$stateLabel" -ForegroundColor Gray
        Write-Host ""
        if ($menuNotice) {
            Write-Host "  $menuNotice" -ForegroundColor Red
            Write-Host ""
            $menuNotice = $null
        }
        $folderOptLabel = if ($hasSavedState) { "   [2] Choose folders / resume saved progress" } else { "   [2] Choose folders to scan" }
        Write-Host "   [1] Start duplicate scan"
        Write-Host $folderOptLabel
        Write-Host "   [3] Settings"
        Write-Host "   [4] View log file"
        Write-Host "   [5] About / help"
        Write-Host "   [6] Exit"
        Write-Host ""
        $choice = Read-Host "  Choose an option (1-6)"
        switch ($choice) {
            '1' {
                Write-Banner
                $results = Find-Duplicates -AutoSelectOnLarge
                if (-not ($results -is [string] -and $results -eq 'CANCELLED')) {
                    Show-ScanResults -Results $results
                }
            }
            '2' {
                Write-Banner
                $hasState = Load-DlrState
                Load-DlrCache
                $probeList = Get-FolderProbeList
                if (-not $probeList -or $probeList.Count -eq 0) {
                    $menuNotice = "No scannable files or subfolders found under $Script:RootPath."
                    continue
                }
                $reason = if ($hasState) {
                    "Loaded saved progress from .dupelocatr.json. Toggle folders or press Enter to scan."
                } else {
                    "Choose which folders to include or skip for this run."
                }
                $chosen = Select-ScanFolders -Items $probeList -ReasonText $reason
                if (-not ($chosen -is [string] -and $chosen -eq 'CANCEL')) {
                    Write-Banner
                    $results = Find-Duplicates -SelectedTopFolders $chosen
                    if (-not ($results -is [string] -and $results -eq 'CANCELLED')) {
                        Show-ScanResults -Results $results
                    }
                }
            }
            '3' { Show-SettingsMenu }
            '4' {
                Clear-Host
                Write-Host "  ---- Log File ----" -ForegroundColor Magenta
                if (Test-Path -LiteralPath $Script:LogPath) {
                    Get-Content -LiteralPath $Script:LogPath | ForEach-Object { Write-Host $_ }
                }
                else {
                    Write-Host "  No log file yet. Run a scan first." -ForegroundColor Yellow
                }
                Write-Host ""
                Read-Host "  Press Enter to go back" | Out-Null
            }
            '5' {
                Write-Banner
                Write-Host "  DupeLocatr finds duplicates in three stages:" -ForegroundColor White
                Write-Host "   1. Group by file size (instant - no I/O)" -ForegroundColor White
                Write-Host "   2. Tiered content sampling:" -ForegroundColor White
                Write-Host "       < 10 MB   : skip sampling, direct full hash" -ForegroundColor White
                Write-Host "      10-500 MB  : first + last 64 KB sample" -ForegroundColor White
                Write-Host "      > 500 MB   : first + middle + last + 2 random 64 KB samples" -ForegroundColor White
                Write-Host "   3. Full hash only on files that passed stage 2" -ForegroundColor White
                Write-Host ""
                Write-Host "  Large folder trees open an interactive color-coded folder selector so you" -ForegroundColor White
                Write-Host "  can skip heavy/system folders. Progress & hashes are saved incrementally" -ForegroundColor White
                Write-Host "  to hidden .dupelocatr.json / .dupelocatr.cache files for instant resume." -ForegroundColor White
                Write-Host ""
                Write-Host "  It never deletes or moves anything without asking first." -ForegroundColor White
                Write-Host "  Deletions go to the Recycle Bin, not permanent removal." -ForegroundColor White
                Write-Host "  Moves use robocopy and land in the '$Script:DupeFolderName' folder." -ForegroundColor White
                Write-Host ""
                Show-Help
                Read-Host "  Press Enter to go back" | Out-Null
            }
            '6' { $exit = $true }
            default { $menuNotice = "Invalid choice. Please enter 1-6." }
        }
    }
    Write-Host ""
    Write-Host "  Goodbye!" -ForegroundColor Cyan
}

# ======================================================================
#  ENTRY POINT
# ======================================================================
if ($Help) { Show-Help; return }
Show-MainMenu
