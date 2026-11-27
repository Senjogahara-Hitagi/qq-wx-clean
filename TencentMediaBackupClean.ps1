#requires -Version 7.0
<#
.SYNOPSIS
  Scan, back up, or safely move visible QQ/WeChat media files.

.DESCRIPTION
  - Auto-detects custom and default QQ, WeChat 4.x, and WeChat 3.x paths.
  - Only processes explicit image/video/audio extensions in whitelisted media folders.
  - Never scans QQ nt_db, WeChat db_storage, or chat database folders.
  - Move mode is two-phase: copy and verify every file first, then delete sources.
  - If any copy or verification fails, no source file is deleted.

.EXAMPLE
  .\TencentMediaBackupClean.ps1 -Mode Scan

.EXAMPLE
  .\TencentMediaBackupClean.ps1 -Mode Move -Destination 'M:\data bak\qq file receive\1？.qq 微信 资料备份'

.EXAMPLE
  .\TencentMediaBackupClean.ps1 -Mode Move -WhatIf
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [ValidateSet('Scan', 'Backup', 'Move')]
    [string]$Mode = 'Scan',

    [string]$Destination = 'M:\data bak\qq file receive\1？.qq 微信 资料备份',

    [ValidateSet('SHA256', 'Size')]
    [string]$Verify = 'SHA256',

    [string[]]$QQRoots = @(),
    [string[]]$WeChat4Roots = @(),
    [string[]]$WeChat3Roots = @(),

    [switch]$NoAutoDetect,
    [switch]$AllowRunningApps
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ImageExtensions = @('.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.heif', '.tif', '.tiff', '.avif', '.jfif')
$VideoExtensions = @('.mp4', '.mov', '.mkv', '.avi', '.flv', '.wmv', '.m4v', '.webm', '.3gp', '.ts')
$AudioExtensions = @('.mp3', '.wav', '.m4a', '.aac', '.ogg', '.opus', '.flac', '.amr', '.wma')
$AllExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($extension in ($ImageExtensions + $VideoExtensions + $AudioExtensions)) {
    [void]$AllExtensions.Add($extension)
}

function Format-ByteSize {
    param([long]$Bytes)
    $units = @('B', 'KiB', 'MiB', 'GiB', 'TiB')
    $value = [double]$Bytes
    $index = 0
    while ($value -ge 1024 -and $index -lt ($units.Count - 1)) {
        $value /= 1024
        $index++
    }
    return ('{0:N2} {1}' -f $value, $units[$index])
}

function Get-NormalizedPath {
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path))
    $root = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        return $full.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    }
    return $full
}

function Test-PathWithin {
    param(
        [Parameter(Mandatory)][string]$Child,
        [Parameter(Mandatory)][string]$Parent
    )
    $childPath = (Get-NormalizedPath $Child) + [IO.Path]::DirectorySeparatorChar
    $parentPath = (Get-NormalizedPath $Parent) + [IO.Path]::DirectorySeparatorChar
    return $childPath.StartsWith($parentPath, [StringComparison]::OrdinalIgnoreCase)
}

function Get-IniValue {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if ($line -match ('^\s*' + [regex]::Escape($Name) + '\s*=\s*(.+?)\s*$')) {
            return $Matches[1]
        }
    }
    return $null
}

function Get-SingleLinePathFiles {
    param([Parameter(Mandatory)][string]$Directory)
    $results = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return $results }
    foreach ($file in Get-ChildItem -LiteralPath $Directory -Filter '*.ini' -File -Force -ErrorAction SilentlyContinue) {
        try {
            $value = ([IO.File]::ReadAllText($file.FullName)).Trim()
            if ($value -and [IO.Path]::IsPathRooted($value)) { $results.Add($value) }
        } catch {
            Write-Warning "Cannot read config: $($file.FullName): $($_.Exception.Message)"
        }
    }
    return $results
}

function Get-RunningTencentApps {
    $pattern = '^(QQ|WeChat|Weixin|WXWork|QQProtect|QQGuild)$'
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $pattern })
}

function Get-FilesRecursiveSafe {
    param([Parameter(Mandatory)][string]$Root)
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        try {
            foreach ($file in [IO.Directory]::EnumerateFiles($directory)) { $file }
        } catch {
            Write-Warning "Cannot enumerate files in $directory`: $($_.Exception.Message)"
        }
        try {
            foreach ($subdirectory in [IO.Directory]::EnumerateDirectories($directory)) {
                try {
                    $attributes = [IO.File]::GetAttributes($subdirectory)
                    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $pending.Push($subdirectory)
                    } else {
                        Write-Warning "Skipped reparse-point directory: $subdirectory"
                    }
                } catch {
                    Write-Warning "Cannot inspect directory $subdirectory`: $($_.Exception.Message)"
                }
            }
        } catch {
            Write-Warning "Cannot enumerate directories in $directory`: $($_.Exception.Message)"
        }
    }
}

function Get-MediaType {
    param([Parameter(Mandatory)][string]$Extension)
    if ($ImageExtensions -contains $Extension) { return 'Image' }
    if ($VideoExtensions -contains $Extension) { return 'Video' }
    return 'Audio'
}

function Get-SafeSegment {
    param([Parameter(Mandatory)][string]$Value)
    $safe = $Value
    foreach ($character in [IO.Path]::GetInvalidFileNameChars()) {
        $safe = $safe.Replace([string]$character, '_')
    }
    if ([string]::IsNullOrWhiteSpace($safe)) { return '_' }
    return $safe
}

$Scopes = [System.Collections.Generic.List[object]]::new()
$ScopePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$DetectedRoots = [System.Collections.Generic.List[object]]::new()

function Add-DetectedRoot {
    param([string]$App, [string]$Path, [string]$Source)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try { $normalized = Get-NormalizedPath $Path } catch { return }
    if (-not (Test-Path -LiteralPath $normalized -PathType Container)) { return }
    if (-not ($DetectedRoots | Where-Object { $_.App -eq $App -and $_.Path -ieq $normalized })) {
        $DetectedRoots.Add([pscustomobject]@{ App = $App; Path = $normalized; Source = $Source })
    }
}

function Add-MediaScope {
    param(
        [Parameter(Mandatory)][string]$App,
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    $normalized = Get-NormalizedPath $Path
    if ($ScopePaths.Add($normalized)) {
        $Scopes.Add([pscustomobject]@{
            App = $App
            Account = $Account
            Category = $Category
            Path = $normalized
        })
    }
}

function Add-QQAccountScopes {
    param([Parameter(Mandatory)][string]$AccountPath)
    $account = Split-Path -Leaf $AccountPath
    $classic = @(
        @{ Category = 'Classic-Image'; Relative = 'Image' },
        @{ Category = 'Classic-Audio'; Relative = 'Audio' },
        @{ Category = 'Classic-Video'; Relative = 'Video' },
        @{ Category = 'Classic-FileRecv'; Relative = 'FileRecv' },
        @{ Category = 'Classic-Photo'; Relative = 'Photo' },
        @{ Category = 'Classic-MyCollection'; Relative = 'MyCollection' },
        @{ Category = 'Classic-GroupCollection'; Relative = 'GroupCollection' }
    )
    $qqnt = @(
        @{ Category = 'QQNT-Pic'; Relative = 'nt_qq\nt_data\Pic' },
        @{ Category = 'QQNT-Video'; Relative = 'nt_qq\nt_data\Video' },
        @{ Category = 'QQNT-Ptt'; Relative = 'nt_qq\nt_data\Ptt' },
        @{ Category = 'QQNT-File'; Relative = 'nt_qq\nt_data\File' },
        @{ Category = 'QQNT-Dataline'; Relative = 'nt_qq\nt_data\dataline' },
        @{ Category = 'QQNT-EmojiRecv'; Relative = 'nt_qq\nt_data\Emoji\emoji-recv' },
        @{ Category = 'QQNT-Temp'; Relative = 'nt_qq\nt_temp' },
        @{ Category = 'QQGuild-Media'; Relative = 'QQGuild\nt_data\Pic' },
        @{ Category = 'QQGuild-Media'; Relative = 'QQGuild\nt_data\Video' },
        @{ Category = 'QQGuild-Media'; Relative = 'QQGuild\nt_data\Ptt' },
        @{ Category = 'QQGuild-Media'; Relative = 'QQGuild\nt_data\File' },
        @{ Category = 'QQGuild-EmojiRecv'; Relative = 'QQGuild\nt_data\Emoji\emoji-recv' }
    )
    foreach ($item in ($classic + $qqnt)) {
        Add-MediaScope -App 'QQ' -Account $account -Category $item.Category -Path (Join-Path $AccountPath $item.Relative)
    }
}

function Add-QQRootScopes {
    param([Parameter(Mandatory)][string]$Root)
    $normalized = Get-NormalizedPath $Root
    $containers = [System.Collections.Generic.List[string]]::new()
    $containers.Add($normalized)
    $dataChild = Join-Path $normalized 'Data'
    if (Test-Path -LiteralPath $dataChild -PathType Container) { $containers.Add($dataChild) }

    foreach ($container in $containers) {
        $leaf = Split-Path -Leaf $container
        if ($leaf -match '^\d+$' -and ((Test-Path (Join-Path $container 'nt_qq')) -or (Test-Path (Join-Path $container 'Image')))) {
            Add-QQAccountScopes -AccountPath $container
        }
        foreach ($directory in Get-ChildItem -LiteralPath $container -Directory -Force -ErrorAction SilentlyContinue) {
            if ($directory.Name -match '^\d+$') { Add-QQAccountScopes -AccountPath $directory.FullName }
        }
    }

    $outerAccount = Split-Path -Leaf $normalized
    if ($outerAccount -notmatch '^\d+$') { $outerAccount = 'OuterDownloads' }
    Add-MediaScope -App 'QQ' -Account $outerAccount -Category 'Outer-FileRecv' -Path (Join-Path $normalized 'FileRecv')
    Add-MediaScope -App 'QQ' -Account $outerAccount -Category 'Outer-Photo' -Path (Join-Path $normalized 'Photo')

    if ((Split-Path -Leaf $normalized) -ieq 'Data') {
        $parent = Split-Path -Parent $normalized
        $parentAccount = Split-Path -Leaf $parent
        if ($parentAccount -notmatch '^\d+$') { $parentAccount = 'OuterDownloads' }
        Add-MediaScope -App 'QQ' -Account $parentAccount -Category 'Outer-FileRecv' -Path (Join-Path $parent 'FileRecv')
        Add-MediaScope -App 'QQ' -Account $parentAccount -Category 'Outer-Photo' -Path (Join-Path $parent 'Photo')
    }
}

function Add-WeChat4RootScopes {
    param([Parameter(Mandatory)][string]$Root)
    foreach ($accountDirectory in Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue) {
        if ($accountDirectory.Name -notmatch '^wxid_') { continue }
        $account = $accountDirectory.Name
        $items = @(
            @{ Category = 'Msg-Attach'; Relative = 'msg\attach' },
            @{ Category = 'Msg-Video'; Relative = 'msg\video' },
            @{ Category = 'Msg-File'; Relative = 'msg\file' },
            @{ Category = 'Cache'; Relative = 'cache' },
            @{ Category = 'Resource'; Relative = 'resource' },
            @{ Category = 'Temp'; Relative = 'temp' },
            @{ Category = 'Migration-Media'; Relative = 'business\migrate\local' }
        )
        foreach ($item in $items) {
            Add-MediaScope -App 'WeChat4' -Account $account -Category $item.Category -Path (Join-Path $accountDirectory.FullName $item.Relative)
        }
    }
}

function Add-WeChat3RootScopes {
    param([Parameter(Mandatory)][string]$Root)
    foreach ($accountDirectory in Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue) {
        if ($accountDirectory.Name -notmatch '^wxid_') { continue }
        $account = $accountDirectory.Name
        $items = @(
            @{ Category = 'FileStorage'; Relative = 'FileStorage' },
            @{ Category = 'Attachment'; Relative = 'Attachment' },
            @{ Category = 'Files'; Relative = 'Files' },
            @{ Category = 'Image'; Relative = 'Image\Image' },
            @{ Category = 'Video'; Relative = 'Video' }
        )
        foreach ($item in $items) {
            Add-MediaScope -App 'WeChat3' -Account $account -Category $item.Category -Path (Join-Path $accountDirectory.FullName $item.Relative)
        }
    }
}

if (-not $NoAutoDetect) {
    $documents = [Environment]::GetFolderPath('MyDocuments')
    Add-DetectedRoot -App 'QQ' -Path (Join-Path $documents 'Tencent Files') -Source 'Documents default'
    Add-DetectedRoot -App 'QQ' -Path (Join-Path $env:USERPROFILE 'Documents\Tencent Files') -Source 'Profile default'
    $qqIni = 'C:\Users\Public\Documents\Tencent\QQ\UserDataInfo.ini'
    $qqConfigured = Get-IniValue -Path $qqIni -Name 'UserDataSavePath'
    if ($qqConfigured) { Add-DetectedRoot -App 'QQ' -Path $qqConfigured -Source $qqIni }

    Add-DetectedRoot -App 'WeChat4' -Path (Join-Path $documents 'xwechat_files') -Source 'Documents default'
    Add-DetectedRoot -App 'WeChat4' -Path (Join-Path $env:USERPROFILE 'Documents\xwechat_files') -Source 'Profile default'
    $xwechatConfig = Join-Path $env:APPDATA 'Tencent\xwechat\config'
    foreach ($base in Get-SingleLinePathFiles $xwechatConfig) {
        $candidate = if ((Split-Path -Leaf $base) -ieq 'xwechat_files') { $base } else { Join-Path $base 'xwechat_files' }
        Add-DetectedRoot -App 'WeChat4' -Path $candidate -Source $xwechatConfig
    }

    Add-DetectedRoot -App 'WeChat3' -Path (Join-Path $documents 'WeChat Files') -Source 'Documents default'
    Add-DetectedRoot -App 'WeChat3' -Path (Join-Path $env:USERPROFILE 'Documents\WeChat Files') -Source 'Profile default'
    $wechatConfig = Join-Path $env:APPDATA 'Tencent\WeChat\All Users\config'
    foreach ($base in Get-SingleLinePathFiles $wechatConfig) {
        $candidate = if ((Split-Path -Leaf $base) -ieq 'WeChat Files') { $base } else { Join-Path $base 'WeChat Files' }
        Add-DetectedRoot -App 'WeChat3' -Path $candidate -Source $wechatConfig
    }
    try {
        $oldPath = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Tencent\Weixin' -ErrorAction Stop).OldFileSavePath
        if ($oldPath) { Add-DetectedRoot -App 'WeChat3' -Path (Join-Path $oldPath 'WeChat Files') -Source 'HKCU:\Software\Tencent\Weixin' }
    } catch { }
}

foreach ($root in $QQRoots) { Add-DetectedRoot -App 'QQ' -Path $root -Source 'Parameter' }
foreach ($root in $WeChat4Roots) { Add-DetectedRoot -App 'WeChat4' -Path $root -Source 'Parameter' }
foreach ($root in $WeChat3Roots) { Add-DetectedRoot -App 'WeChat3' -Path $root -Source 'Parameter' }

foreach ($root in $DetectedRoots) {
    switch ($root.App) {
        'QQ' { Add-QQRootScopes -Root $root.Path }
        'WeChat4' { Add-WeChat4RootScopes -Root $root.Path }
        'WeChat3' { Add-WeChat3RootScopes -Root $root.Path }
    }
}

Write-Host "Detected data roots:" -ForegroundColor Cyan
$DetectedRoots | Sort-Object App, Path | Format-Table App, Path, Source -AutoSize
Write-Host "Whitelisted media folders: $($Scopes.Count)" -ForegroundColor Cyan

$CandidatePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$Candidates = [System.Collections.Generic.List[object]]::new()
foreach ($scope in $Scopes) {
    foreach ($path in Get-FilesRecursiveSafe -Root $scope.Path) {
        $extension = [IO.Path]::GetExtension($path)
        if (-not $AllExtensions.Contains($extension)) { continue }
        $normalizedFile = Get-NormalizedPath $path
        if (-not $CandidatePaths.Add($normalizedFile)) { continue }
        try {
            $fileInfo = [IO.FileInfo]::new($normalizedFile)
            $Candidates.Add([pscustomobject]@{
                App = $scope.App
                Account = $scope.Account
                Category = $scope.Category
                MediaType = Get-MediaType $extension.ToLowerInvariant()
                SourceRoot = $scope.Path
                RelativePath = [IO.Path]::GetRelativePath($scope.Path, $normalizedFile)
                SourcePath = $normalizedFile
                Length = [long]$fileInfo.Length
                LastWriteUtcTicks = [long]$fileInfo.LastWriteTimeUtc.Ticks
            })
        } catch {
            Write-Warning "Cannot inspect file $normalizedFile`: $($_.Exception.Message)"
        }
    }
}

$Candidates = @($Candidates | Sort-Object App, Account, Category, SourcePath)
$totalBytes = 0L
if ($Candidates.Count -gt 0) {
    $totalBytes = [long](($Candidates | Measure-Object -Property Length -Sum).Sum)
}

Write-Host "Visible media candidates: $($Candidates.Count) files, $(Format-ByteSize $totalBytes)" -ForegroundColor Green
if ($Candidates.Count -gt 0) {
    $summary = $Candidates | Group-Object App, Account, Category, MediaType | ForEach-Object {
        [pscustomobject]@{
            App = $_.Group[0].App
            Account = $_.Group[0].Account
            Category = $_.Group[0].Category
            Type = $_.Group[0].MediaType
            Files = $_.Count
            Size = Format-ByteSize ([long](($_.Group | Measure-Object Length -Sum).Sum))
        }
    }
    $summary | Format-Table App, Account, Category, Type, Files, Size -AutoSize
}

Write-Host 'Protected by design: QQ nt_db; WeChat db_storage/Msg databases; .dat and extensionless files; applet/program assets.' -ForegroundColor Yellow

if ($Mode -eq 'Scan') { return }
if ($Candidates.Count -eq 0) { throw 'No visible media candidates were found.' }

$running = @(Get-RunningTencentApps)
if ($running.Count -gt 0 -and -not $AllowRunningApps) {
    $names = ($running | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
    throw "QQ/WeChat processes are running ($names). Close them first, or explicitly use -AllowRunningApps."
}

$destinationRoot = Get-NormalizedPath $Destination
foreach ($scope in $Scopes) {
    if ((Test-PathWithin -Child $destinationRoot -Parent $scope.Path) -or (Test-PathWithin -Child $scope.Path -Parent $destinationRoot)) {
        throw "Destination and source overlap: $destinationRoot <-> $($scope.Path)"
    }
}

$operation = if ($Mode -eq 'Move') { 'copy, verify, then delete sources' } else { 'copy and verify, retaining sources' }
if (-not $PSCmdlet.ShouldProcess("$($Candidates.Count) files ($(Format-ByteSize $totalBytes)) -> $destinationRoot", $operation)) { return }

if (-not (Test-Path -LiteralPath $destinationRoot -PathType Container)) {
    [void][IO.Directory]::CreateDirectory($destinationRoot)
}
$destinationDrive = Get-PSDrive -Name ([IO.Path]::GetPathRoot($destinationRoot).TrimEnd('\').TrimEnd(':')) -PSProvider FileSystem
$requiredBytes = $totalBytes + 536870912L
if ($destinationDrive.Free -lt $requiredBytes) {
    throw "Insufficient free space. Need at least $(Format-ByteSize $requiredBytes); available $(Format-ByteSize $destinationDrive.Free)."
}

$runId = (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
$runRoot = Join-Path $destinationRoot (Join-Path 'VisibleMedia\Runs' $runId)
[void][IO.Directory]::CreateDirectory($runRoot)
$planPath = Join-Path $runRoot 'plan.csv'
$resultPath = Join-Path $runRoot 'results.csv'
$eventPath = Join-Path $runRoot 'operations.jsonl'
$readmePath = Join-Path $runRoot 'README.txt'

$planned = foreach ($candidate in $Candidates) {
    $relativeTarget = Join-Path (Get-SafeSegment $candidate.App) (Join-Path (Get-SafeSegment $candidate.Account) (Join-Path (Get-SafeSegment $candidate.Category) $candidate.RelativePath))
    $target = Join-Path $runRoot $relativeTarget
    $candidate | Add-Member -NotePropertyName TargetPath -NotePropertyValue $target -PassThru
}
$Candidates = @($planned)
$Candidates | Select-Object App, Account, Category, MediaType, SourcePath, TargetPath, Length, LastWriteUtcTicks |
    Export-Csv -LiteralPath $planPath -NoTypeInformation -Encoding utf8

$readme = @"
Tencent visible-media backup/move run
Run: $runId
Mode: $Mode
Verification: $Verify
Created: $([DateTimeOffset]::Now.ToString('o'))
Files planned: $($Candidates.Count)
Bytes planned: $totalBytes

Only explicit image/video/audio extensions from whitelisted media folders are included.
QQ nt_db, WeChat db_storage, database folders, .dat files, extensionless files, and applet/program assets are excluded.
Source deletion occurs only after every planned file has copied and verified successfully.
"@
[IO.File]::WriteAllText($readmePath, $readme, [Text.UTF8Encoding]::new($false))

$Results = [System.Collections.Generic.List[object]]::new()
$eventWriter = [IO.StreamWriter]::new($eventPath, $false, [Text.UTF8Encoding]::new($false))
try {
    Write-Host "Phase 1/2: copying and verifying into $runRoot" -ForegroundColor Cyan
    $index = 0
    foreach ($candidate in $Candidates) {
        $index++
        $status = 'Verified'
        $message = ''
        $sourceHash = ''
        $targetHash = ''
        $partial = $candidate.TargetPath + '.partial-' + [guid]::NewGuid().ToString('N')
        try {
            $sourceInfo = [IO.FileInfo]::new($candidate.SourcePath)
            if (-not $sourceInfo.Exists) { throw 'Source disappeared before copy.' }
            if ($sourceInfo.Length -ne $candidate.Length -or $sourceInfo.LastWriteTimeUtc.Ticks -ne $candidate.LastWriteUtcTicks) {
                throw 'Source changed after scan; refusing to copy this stale plan.'
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $candidate.TargetPath))
            if ($Verify -eq 'SHA256') {
                $sourceHash = (Get-FileHash -LiteralPath $candidate.SourcePath -Algorithm SHA256).Hash
            }
            [IO.File]::Copy($candidate.SourcePath, $partial, $false)
            [IO.File]::SetCreationTimeUtc($partial, $sourceInfo.CreationTimeUtc)
            [IO.File]::SetLastWriteTimeUtc($partial, $sourceInfo.LastWriteTimeUtc)
            $targetInfo = [IO.FileInfo]::new($partial)
            if ($targetInfo.Length -ne $candidate.Length) { throw 'Copied file size differs from source.' }
            if ($Verify -eq 'SHA256') {
                $targetHash = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash
                if ($sourceHash -ne $targetHash) { throw 'SHA-256 verification failed.' }
            }
            [IO.File]::Move($partial, $candidate.TargetPath)
        } catch {
            $status = 'CopyFailed'
            $message = $_.Exception.Message
            if ([IO.File]::Exists($partial)) {
                try { [IO.File]::Delete($partial) } catch { }
            }
        }
        $result = [pscustomobject]@{
            App = $candidate.App
            Account = $candidate.Account
            Category = $candidate.Category
            MediaType = $candidate.MediaType
            SourcePath = $candidate.SourcePath
            TargetPath = $candidate.TargetPath
            Length = $candidate.Length
            LastWriteUtcTicks = $candidate.LastWriteUtcTicks
            SourceHash = $sourceHash
            TargetHash = $targetHash
            Status = $status
            Message = $message
        }
        $Results.Add($result)
        $eventWriter.WriteLine(($result | ConvertTo-Json -Compress))
        if (($index % 250) -eq 0 -or $index -eq $Candidates.Count) {
            $eventWriter.Flush()
            Write-Progress -Activity 'Copying and verifying visible media' -Status "$index / $($Candidates.Count)" -PercentComplete (($index / $Candidates.Count) * 100)
        }
    }
    Write-Progress -Activity 'Copying and verifying visible media' -Completed

    $copyFailures = @($Results | Where-Object Status -eq 'CopyFailed')
    if ($copyFailures.Count -gt 0) {
        $Results | Export-Csv -LiteralPath $resultPath -NoTypeInformation -Encoding utf8
        throw "$($copyFailures.Count) files failed copy/verification. No source files were deleted. See $resultPath"
    }

    if ($Mode -eq 'Backup') {
        foreach ($result in $Results) { $result.Status = 'BackedUp-SourceRetained' }
        $Results | Export-Csv -LiteralPath $resultPath -NoTypeInformation -Encoding utf8
        Write-Host "Backup complete; all sources retained. Run folder: $runRoot" -ForegroundColor Green
        return
    }

    $runningBeforeDelete = @(Get-RunningTencentApps)
    if ($runningBeforeDelete.Count -gt 0 -and -not $AllowRunningApps) {
        $Results | Export-Csv -LiteralPath $resultPath -NoTypeInformation -Encoding utf8
        throw "QQ/WeChat started during backup. All copies are verified, but no source files were deleted. Close the apps and rerun Move."
    }

    Write-Host 'Phase 2/2: all copies verified; deleting unchanged source files.' -ForegroundColor Cyan
    $deleteFailures = 0
    $index = 0
    foreach ($result in $Results) {
        $index++
        try {
            $sourceInfo = [IO.FileInfo]::new($result.SourcePath)
            if (-not $sourceInfo.Exists) { throw 'Source disappeared before delete.' }
            if ($sourceInfo.Length -ne $result.Length -or $sourceInfo.LastWriteTimeUtc.Ticks -ne $result.LastWriteUtcTicks) {
                throw 'Source changed after verification; it was not deleted.'
            }
            $sourceAttributes = [IO.File]::GetAttributes($result.SourcePath)
            if (($sourceAttributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                [IO.File]::SetAttributes($result.SourcePath, ($sourceAttributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
            }
            [IO.File]::Delete($result.SourcePath)
            $result.Status = 'Moved-SourceDeleted'
        } catch {
            $deleteFailures++
            $result.Status = 'DeleteFailed-BackupVerified'
            $result.Message = $_.Exception.Message
        }
        $eventWriter.WriteLine(($result | ConvertTo-Json -Compress))
        if (($index % 250) -eq 0 -or $index -eq $Results.Count) {
            $eventWriter.Flush()
            Write-Progress -Activity 'Deleting verified source media' -Status "$index / $($Results.Count)" -PercentComplete (($index / $Results.Count) * 100)
        }
    }
    Write-Progress -Activity 'Deleting verified source media' -Completed
    $Results | Export-Csv -LiteralPath $resultPath -NoTypeInformation -Encoding utf8
    if ($deleteFailures -gt 0) {
        throw "$deleteFailures source files could not be deleted, but their backups are verified. See $resultPath"
    }
    Write-Host "Move complete: $($Results.Count) files, $(Format-ByteSize $totalBytes). Run folder: $runRoot" -ForegroundColor Green
} finally {
    if ($null -ne $eventWriter) { $eventWriter.Dispose() }
}
