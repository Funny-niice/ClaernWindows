$ErrorActionPreference = 'Continue'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch {}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Normalize-Paths {
    param([string[]]$Paths)
    $seen = @{}
    $result = @()
    foreach ($path in $Paths) {
        if ([string]::IsNullOrWhiteSpace($path)) {
            continue
        }
        $key = $path.TrimEnd('\').ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $result += $path
        }
    }
    return $result
}

function Get-SelectedItemsFromInput {
    param(
        [string]$Selection,
        [object[]]$Items
    )

    $selectedIds = @{}
    foreach ($token in ($Selection -split ',')) {
        $value = $token.Trim()
        if ($value -match '^(\d+)$') {
            $selectedIds[$matches[1]] = $true
        } elseif ($value -match '^(\d+)\s*-\s*(\d+)$') {
            [int]$start = $matches[1]
            [int]$end = $matches[2]
            if ($start -le $end) {
                foreach ($id in $start..$end) {
                    $selectedIds[[string]$id] = $true
                }
            }
        }
    }

    return @($Items | Where-Object { $selectedIds.ContainsKey([string]$_.Id) })
}

function Get-RunningApplicationWarnings {
    param(
        [object[]]$Items,
        [hashtable]$CategoryProcessNames,
        [scriptblock]$ProcessProvider = { param($Name) Get-Process -Name $Name -ErrorAction SilentlyContinue }
    )

    $warnings = @()
    foreach ($item in $Items) {
        if (-not $CategoryProcessNames.ContainsKey($item.Name)) {
            continue
        }

        $runningNames = @()
        foreach ($processName in @($CategoryProcessNames[$item.Name])) {
            try {
                if (@(& $ProcessProvider $processName).Count -gt 0) {
                    $runningNames += $processName
                }
            } catch {
                # 进程检测失败不阻止清理；最终删除结果仍会报告被占用文件。
            }
        }
        if ($runningNames.Count -gt 0) {
            $warnings += [pscustomobject]@{
                Item         = $item
                ProcessNames = @($runningNames)
            }
        }
    }
    return @($warnings)
}

function Stop-ApplicationProcesses {
    param(
        [string[]]$ProcessNames,
        [scriptblock]$StopProcessAction = { param($Name) Stop-Process -Name $Name -Force -ErrorAction Stop },
        [scriptblock]$ProcessProvider = { param($Name) Get-Process -Name $Name -ErrorAction SilentlyContinue },
        [int]$WaitMilliseconds = 4000
    )

    $stopped = @()
    $failed = @()
    $messages = @()
    foreach ($processName in @($ProcessNames | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
        try {
            & $StopProcessAction $processName
            $timer = [Diagnostics.Stopwatch]::StartNew()
            while (@(& $ProcessProvider $processName).Count -gt 0) {
                if ($timer.ElapsedMilliseconds -ge $WaitMilliseconds) {
                    throw '等待进程退出超时'
                }
                Start-Sleep -Milliseconds 100
            }
            $stopped += $processName
        } catch {
            $failed += $processName
            $messages += ("无法关闭 {0}: {1}" -f $processName, $_.Exception.Message)
        }
    }
    return [pscustomobject]@{
        Stopped  = @($stopped)
        Failed   = @($failed)
        Messages = @($messages)
    }
}

function Get-RegularModeProcessesToClose {
    param([object[]]$Warnings)

    return @($Warnings |
        Where-Object { $_.Item.Name -in @('Chrome 缓存', 'Edge 缓存') } |
        ForEach-Object { $_.ProcessNames } |
        Select-Object -Unique)
}

function Get-SystemDriveSpace {
    param(
        [string]$SystemDrive = $env:SystemDrive,
        [scriptblock]$DriveProvider = { param($Name) Get-PSDrive -Name $Name -ErrorAction Stop }
    )

    if ([string]::IsNullOrWhiteSpace($SystemDrive)) {
        return $null
    }
    $driveName = $SystemDrive.Trim().TrimEnd('\', ':')
    try {
        $drive = & $DriveProvider $driveName
        return [pscustomobject]@{
            Name = $driveName
            Free = [Int64]$drive.Free
        }
    } catch {
        return $null
    }
}

function Write-SelectedItemsPreview {
    param([object[]]$Items, [string]$Title)

    $totalMB = [math]::Round((($Items | Measure-Object -Property MB -Sum).Sum), 1)
    Write-Host $Title
    foreach ($item in $Items) {
        Write-Host (" - {0}: {1:N1} MB" -f $item.Name, $item.MB)
    }
    Write-Host ("预计合计: {0:N1} MB" -f $totalMB)
}

function New-Stats {
    param(
        [Int64]$Bytes,
        [Int64]$Count,
        [string]$Note = ''
    )
    [pscustomobject]@{
        Bytes = $Bytes
        Count = $Count
        Note  = $Note
    }
}

function New-CleanupResult {
    param(
        [Int64]$Bytes = 0,
        [Int64]$Succeeded = 0,
        [Int64]$Skipped = 0,
        [Int64]$Failed = 0,
        [string[]]$Messages = @(),
        [string[]]$SkipMessages = @()
    )

    return [pscustomobject]@{
        Bytes     = $Bytes
        Succeeded = $Succeeded
        Skipped   = $Skipped
        Failed    = $Failed
        Messages  = @($Messages | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        SkipMessages = @($SkipMessages)
    }
}

function Add-CleanupResult {
    param(
        [object]$Target,
        [object]$Source
    )

    if ($null -eq $Source) {
        return $Target
    }
    $Target.Bytes += [Int64]$Source.Bytes
    $Target.Succeeded += [Int64]$Source.Succeeded
    $Target.Skipped += [Int64]$Source.Skipped
    $Target.Failed += [Int64]$Source.Failed
    $Target.Messages += @($Source.Messages)
    $Target.SkipMessages += @($Source.SkipMessages)
    return $Target
}

function Get-LongCleanupPath {
    param([string]$Path)

    $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($fullPath.Contains('~')) {
        if (-not ('Cleaner.NativePaths' -as [type])) {
            Add-Type -TypeDefinition @'
namespace Cleaner {
    public static class NativePaths {
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        public static extern uint GetLongPathName(string path, System.Text.StringBuilder buffer, uint length);
    }
}
'@
        }
        $buffer = New-Object Text.StringBuilder 32768
        $length = [Cleaner.NativePaths]::GetLongPathName($fullPath, $buffer, $buffer.Capacity)
        if ($length -eq 0 -or $length -ge $buffer.Capacity) { throw "无法展开短路径: $Path" }
        $fullPath = $buffer.ToString().TrimEnd('\')
    }
    return $fullPath
}

function Get-DownloadsPaths {
    if ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'Downloads' }
    try {
        $folders = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop
        $downloads = $folders.'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($downloads) { [Environment]::ExpandEnvironmentVariables($downloads) }
    } catch {
        # Keep the conventional Downloads boundary when the registry is unavailable.
    }
}

function Assert-SafeCleanupPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or $Path -notmatch '^[A-Za-z]:\\' -or $Path -match '[*?]') {
        throw "拒绝非本地绝对路径: $Path"
    }
    $fullPath = Get-LongCleanupPath -Path $Path
    if ($fullPath -eq [IO.Path]::GetPathRoot($fullPath).TrimEnd('\')) { throw "拒绝磁盘根目录: $Path" }
    $protected = @($env:USERPROFILE, $env:WINDIR, $env:LOCALAPPDATA, $env:APPDATA, $env:PROGRAMDATA,
        [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'),
        [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic'),
        [Environment]::GetFolderPath('MyVideos'))
    $downloadsPaths = @(Get-DownloadsPaths)
    $protected += $downloadsPaths
    foreach ($entry in $protected) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $entry = Get-LongCleanupPath -Path $entry
        if ($entry.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase) -or
            $entry.StartsWith($fullPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "拒绝受保护目录或其父目录: $Path"
        }
    }
    foreach ($folder in @('Desktop', 'MyDocuments', 'MyPictures', 'MyMusic', 'MyVideos')) {
        $entry = [Environment]::GetFolderPath($folder)
        if ($entry -and $fullPath.StartsWith($entry.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "拒绝个人文件目录中的内容: $Path"
        }
    }
    foreach ($downloads in $downloadsPaths) {
        if ($fullPath.StartsWith((Get-LongCleanupPath -Path $downloads) + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "拒绝下载目录中的内容: $Path"
        }
    }
    $cursor = $fullPath
    while ($cursor) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "拒绝目录或文件链接: $cursor" }
        }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
}

function Assert-SafeUserTempPath {
    param([string]$Path)

    Assert-SafeCleanupPath -Path $Path
    $fullPath = Get-LongCleanupPath -Path (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName
    $allowed = @(
        (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp'),
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Temp')
    )
    foreach ($entry in $allowed) {
        if ($fullPath.Equals((Get-LongCleanupPath -Path $entry), [StringComparison]::OrdinalIgnoreCase)) { return }
    }
    throw "临时目录不是标准 Windows 临时路径，已跳过: $Path"
}

function Remove-CleanupItem {
    param([object]$Item, [object]$Result, [string]$RootPath)

    try {
        if (-not $RootPath) {
            Assert-SafeCleanupPath -Path $Item.FullName
            $RootPath = Get-LongCleanupPath -Path $Item.FullName
        }
        $itemPath = Get-LongCleanupPath -Path $Item.FullName
        if (-not ($itemPath.Equals($RootPath, [StringComparison]::OrdinalIgnoreCase) -or
            $itemPath.StartsWith($RootPath + '\', [StringComparison]::OrdinalIgnoreCase))) {
            throw "拒绝越界子项: $itemPath"
        }
        $Item = Get-Item -LiteralPath $itemPath -Force -ErrorAction Stop
        if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "拒绝目录或文件链接: $itemPath" }
        if ($Item.PSIsContainer) {
            $failedBefore = $Result.Failed
            foreach ($child in @(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction Stop)) {
                Remove-CleanupItem -Item $child -Result $Result -RootPath $RootPath
            }
            if ($Result.Failed -gt $failedBefore) { return }
            # Do not use recursive deletion: each child needs its own boundary check and result.
            $Item.Attributes = $Item.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly)
            [IO.Directory]::Delete($Item.FullName, $false)
        } else {
            $length = [Int64]$Item.Length
            Remove-Item -LiteralPath $Item.FullName -Force -ErrorAction Stop
            $Result.Bytes += $length
            $Result.Succeeded++
        }
    } catch {
        $Result.Failed++
        $Result.Messages += ("删除失败: {0} ({1})" -f $Item.FullName, $_.Exception.Message)
    }
}

function Get-DirectoryStats {
    param([string[]]$Paths, [switch]$UserTemp)
    [Int64]$bytes = 0
    [Int64]$count = 0
    [Int64]$existing = 0

    foreach ($path in (Normalize-Paths -Paths $Paths)) {
        try { Assert-SafeCleanupPath -Path $path } catch { continue }
        if ($UserTemp) {
            try { Assert-SafeUserTempPath -Path $path } catch { continue }
        }
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }
        $existing++
        $pending = New-Object 'System.Collections.Generic.Stack[string]'
        $pending.Push($path)
        while ($pending.Count -gt 0) {
            $directory = Get-Item -LiteralPath $pending.Pop() -Force -ErrorAction SilentlyContinue
            if ($null -eq $directory -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            foreach ($child in @(Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction SilentlyContinue)) {
                if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($child.PSIsContainer) {
                    $pending.Push($child.FullName)
                } else {
                    $bytes += $child.Length
                    $count++
                }
            }
        }
    }

    return New-Stats -Bytes $bytes -Count $count -Note ("路径 {0} 个" -f $existing)
}

function Get-FilePatternStats {
    param([string[]]$Patterns)
    [Int64]$bytes = 0
    [Int64]$count = 0
    $seen = @{}

    foreach ($pattern in (Normalize-Paths -Paths $Patterns)) {
        Get-ChildItem -Path $pattern -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
            $key = $_.FullName.ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                $bytes += $_.Length
                $count++
            }
        }
    }

    return New-Stats -Bytes $bytes -Count $count
}

function Remove-DirectoryContents {
    param([string[]]$Paths, [switch]$UserTemp)

    $result = New-CleanupResult
    foreach ($path in (Normalize-Paths -Paths $Paths)) {
        try {
            Assert-SafeCleanupPath -Path $path
            if ($UserTemp) { Assert-SafeUserTempPath -Path $path }
            $path = Get-LongCleanupPath -Path $path
        } catch {
            $result.Failed++
            $result.Messages += $_.Exception.Message
            continue
        }
        if (-not (Test-Path -LiteralPath $path)) {
            $result.Skipped++
            $result.SkipMessages += "不存在: $path"
            continue
        }

        Write-Host "  清理: $path"
        try {
            $children = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop)
        } catch {
            $result.Failed++
            $result.Messages += ("无法枚举: {0} ({1})" -f $path, $_.Exception.Message)
            continue
        }
        if ($children.Count -eq 0) {
            $result.Skipped++
            $result.SkipMessages += "没有可删除内容: $path"
            continue
        }
        foreach ($child in $children) {
            Remove-CleanupItem -Item $child -Result $result -RootPath ([IO.Path]::GetFullPath($path).TrimEnd('\'))
        }
    }
    return $result
}

function Remove-FilePatterns {
    param([string[]]$Patterns)

    $result = New-CleanupResult
    foreach ($pattern in (Normalize-Paths -Paths $Patterns)) {
        try {
            $parent = Split-Path -Parent $pattern
            $windows = [Environment]::GetFolderPath('Windows').TrimEnd('\')
            $iconCache = Join-Path $env:LOCALAPPDATA 'IconCache.db'
            # System dump patterns intentionally enumerate Windows itself; deletion still checks each file.
            if (-not (($parent.TrimEnd('\') -ieq $windows -and
                (Split-Path -Leaf $pattern) -in @('MEMORY.DMP', '*.dmp')) -or
                $pattern -ieq $iconCache)) {
                Assert-SafeCleanupPath -Path $parent
            }
            $files = @(Get-ChildItem -Path $pattern -Force -File -ErrorAction Stop)
        } catch {
            $result.Failed++
            $result.Messages += ("无法枚举: {0} ({1})" -f $pattern, $_.Exception.Message)
            continue
        }
        if ($files.Count -eq 0) {
            $result.Skipped++
            $result.SkipMessages += "没有匹配文件: $pattern"
            continue
        }
        foreach ($file in $files) {
            Write-Host "  删除: $($file.FullName)"
            Remove-CleanupItem -Item $file -Result $result
        }
    }
    return $result
}

function Get-ChromiumCachePaths {
    param([string]$UserDataRoot)

    $paths = @()
    if (-not (Test-Path -LiteralPath $UserDataRoot)) {
        return @()
    }

    $topLevelNames = @(
        'GPUCache',
        'ShaderCache',
        'GrShaderCache',
        'DawnCache',
        'DawnGraphiteCache',
        'DawnWebGPUCache'
    )

    foreach ($name in $topLevelNames) {
        $paths += Join-Path $UserDataRoot $name
    }

    $profileCacheNames = @(
        'Cache',
        'Network\Cache',
        'Code Cache',
        'GPUCache',
        'DawnCache',
        'DawnGraphiteCache',
        'DawnWebGPUCache',
        'ShaderCache',
        'Service Worker\CacheStorage',
        'Service Worker\ScriptCache'
    )

    Get-ChildItem -LiteralPath $UserDataRoot -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
        foreach ($name in $profileCacheNames) {
            $paths += Join-Path $_.FullName $name
        }
    }

    return (Normalize-Paths -Paths $paths | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
}

function Get-OtherChromiumCachePaths {
    $roots = @(
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data",
        "$env:LOCALAPPDATA\Vivaldi\User Data",
        "$env:APPDATA\Opera Software\Opera Stable",
        "$env:LOCALAPPDATA\Chromium\User Data",
        "$env:LOCALAPPDATA\360Chrome\Chrome\User Data",
        "$env:LOCALAPPDATA\CentBrowser\User Data"
    )

    $paths = @()
    foreach ($root in $roots) {
        $paths += Get-ChromiumCachePaths -UserDataRoot $root
    }
    return Normalize-Paths -Paths $paths
}

function Get-FirefoxCachePaths {
    $paths = @()
    $roots = @(
        "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles",
        "$env:APPDATA\Mozilla\Firefox\Profiles"
    )

    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }

        Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $paths += Join-Path $_.FullName 'cache2'
            $paths += Join-Path $_.FullName 'startupCache'
            $paths += Join-Path $_.FullName 'shader-cache'
            $paths += Join-Path $_.FullName 'thumbnails'
        }
    }

    return Normalize-Paths -Paths $paths
}

function Get-WebView2CachePaths {
    $paths = @()
    # Deliberately use only known WebView2 roots.  Recursing all of LocalAppData
    # or TEMP is expensive and can inspect unrelated application data.
    $roots = @(
        "$env:LOCALAPPDATA\Microsoft\EdgeWebView\User Data",
        "$env:LOCALAPPDATA\Microsoft\Teams\EBWebView",
        "$env:APPDATA\Microsoft\Teams\EBWebView"
    )

    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }
        $paths += Get-ChromiumCachePaths -UserDataRoot $root
    }

    return Normalize-Paths -Paths $paths
}

function Get-UwpTempPaths {
    $paths = @()
    $root = "$env:LOCALAPPDATA\Packages"
    if (-not (Test-Path -LiteralPath $root)) {
        return @()
    }

    Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $paths += Join-Path $_.FullName 'TempState'
        $paths += Join-Path $_.FullName 'AC\Temp'
        $paths += Join-Path $_.FullName 'LocalCache\Temp'
        $paths += Join-Path $_.FullName 'LocalCache\CrashDumps'
    }

    return (Normalize-Paths -Paths $paths | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
}

function Get-GpuShaderCachePaths {
    $paths = @(
        "$env:LOCALAPPDATA\D3DSCache",
        "$env:LOCALAPPDATA\NVIDIA\DXCache",
        "$env:LOCALAPPDATA\NVIDIA\GLCache",
        "$env:LOCALAPPDATA\AMD\DxCache",
        "$env:LOCALAPPDATA\AMD\GLCache",
        "$env:LOCALAPPDATA\Intel\ShaderCache",
        "$env:PROGRAMDATA\NVIDIA Corporation\NV_Cache"
    )

    return Normalize-Paths -Paths $paths
}

function Get-InternetCachePaths {
    $paths = @(
        "$env:LOCALAPPDATA\Microsoft\Windows\INetCache"
    )

    return Normalize-Paths -Paths $paths
}

function Get-AppCrashDumpPaths {
    $paths = @(
        "$env:LOCALAPPDATA\CrashDumps",
        "$env:LOCALAPPDATA\Microsoft\Windows\WER\Temp"
    )
    try {
        Assert-SafeUserTempPath -Path $env:TEMP
        $paths += Join-Path $env:TEMP 'CrashDumps'
    } catch {
        # A nonstandard TEMP must not add unrelated application data to cleanup.
    }

    return Normalize-Paths -Paths $paths
}

function Get-SystemDumpPaths {
    $paths = @(
        "$env:WINDIR\Minidump",
        "$env:WINDIR\LiveKernelReports",
        "$env:WINDIR\System32\LogFiles\WMI\RtBackup"
    )

    return Normalize-Paths -Paths $paths
}

function Get-DeliveryOptimizationPaths {
    $paths = @(
        "$env:WINDIR\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache",
        "$env:PROGRAMDATA\Microsoft\Windows\DeliveryOptimization\Cache"
    )

    return Normalize-Paths -Paths $paths
}

function Get-DevTempCachePaths {
    try { Assert-SafeUserTempPath -Path $env:TEMP } catch { return @() }
    $patterns = @(
        "$env:TEMP\npm-*",
        "$env:TEMP\pip-*",
        "$env:TEMP\yarn-*",
        "$env:TEMP\pnpm-*",
        "$env:TEMP\codex-*",
        "$env:TEMP\playwright-*",
        "$env:TEMP\puppeteer-*"
    )

    $paths = @()
    foreach ($pattern in $patterns) {
        Get-ChildItem -Path $pattern -Force -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $paths += $_.FullName
        }
    }

    return Normalize-Paths -Paths $paths
}

function Get-RecycleBinPaths {
    $paths = @()
    Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | ForEach-Object {
        $paths += Join-Path $_.Root '$Recycle.Bin'
    }
    return (Normalize-Paths -Paths $paths | Where-Object { Test-Path -LiteralPath $_ })
}

function Clean-RecycleBinSafe {
    Write-Host "  清空回收站"
    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        return New-CleanupResult -Succeeded 1 -Messages @('回收站已请求清空；Windows 不提供可靠的实际释放字节数。')
    } catch {
        return New-CleanupResult -Failed 1 -Messages @("清空回收站失败: $($_.Exception.Message)")
    }
}

function Invoke-ServiceProtectedCleanup {
    param(
        [string[]]$ServiceNames,
        [scriptblock]$CleanupAction,
        [scriptblock]$GetServiceState = { param($Name) Get-Service -Name $Name -ErrorAction Stop },
        [scriptblock]$StopServiceAction = { param($Name) Stop-Service -Name $Name -Force -ErrorAction Stop },
        [scriptblock]$StartServiceAction = { param($Name) Start-Service -Name $Name -ErrorAction Stop }
    )

    $stoppedByUs = @()
    $result = $null
    try {
        foreach ($serviceName in $ServiceNames) {
            try {
                $service = & $GetServiceState $serviceName
            } catch {
                $result = New-CleanupResult -Skipped 1 -Failed 1 -Messages @("无法读取服务 $serviceName 状态，已跳过缓存删除: $($_.Exception.Message)")
                break
            }
            if ($null -eq $service) {
                $result = New-CleanupResult -Skipped 1 -Failed 1 -Messages @("无法读取服务 $serviceName 状态，已跳过缓存删除。")
                break
            }
            if ([string]$service.Status -eq 'Stopped') {
                continue
            }
            if ([string]$service.Status -ne 'Running') {
                $result = New-CleanupResult -Skipped 1 -Failed 1 -Messages @("服务 $serviceName 状态为 $($service.Status)，已跳过缓存删除。")
                break
            }

            Write-Host "  停止服务: $serviceName"
            try {
                & $StopServiceAction $serviceName
                $stoppedByUs += $serviceName
                $service = & $GetServiceState $serviceName
                if ($null -eq $service -or [string]$service.Status -ne 'Stopped') {
                    throw "服务尚未确认停止: $serviceName"
                }
            } catch {
                $result = New-CleanupResult -Skipped 1 -Failed 1 -Messages @("无法停止服务 $serviceName，已跳过缓存删除: $($_.Exception.Message)")
                break
            }
        }

        if ($null -eq $result) {
            try {
                $result = & $CleanupAction
                if ($null -eq $result) {
                    $result = New-CleanupResult -Failed 1 -Messages @('清理操作未返回结果。')
                }
            } catch {
                $result = New-CleanupResult -Failed 1 -Messages @("清理操作失败: $($_.Exception.Message)")
            }
        }
    } finally {
        [array]::Reverse($stoppedByUs)
        foreach ($serviceName in $stoppedByUs) {
            try {
                Write-Host "  恢复原本运行的服务: $serviceName"
                & $StartServiceAction $serviceName
            } catch {
                if ($null -eq $result) { $result = New-CleanupResult }
                $result.Failed++
                $result.Messages += "恢复服务 $serviceName 失败: $($_.Exception.Message)"
            }
        }
    }
    return $result
}

function Clean-WindowsUpdateDownloadCache {
    return Invoke-ServiceProtectedCleanup -ServiceNames @('bits', 'wuauserv') -CleanupAction {
        Remove-DirectoryContents -Paths @("$env:WINDIR\SoftwareDistribution\Download")
    }
}

function Clean-DeliveryOptimizationCache {
    return Invoke-ServiceProtectedCleanup -ServiceNames @('DoSvc') -CleanupAction {
        Remove-DirectoryContents -Paths (Get-DeliveryOptimizationPaths)
    }
}

function Run-DismComponentCleanup {
    Write-Host "  运行 DISM 组件存储清理"
    & Dism.exe /Online /Cleanup-Image /StartComponentCleanup | Out-Host
    if ($LASTEXITCODE -eq 0) {
        return New-CleanupResult -Succeeded 1 -Messages @('DISM 组件存储清理已完成；实际释放空间由 DISM 输出。')
    }
    return New-CleanupResult -Failed 1 -Messages @("DISM 退出码: $LASTEXITCODE")
}

$isAdmin = Test-IsAdmin
$thumbPatterns = @(
    "$env:LOCALAPPDATA\Microsoft\Windows\Explorer\thumbcache_*.db",
    "$env:LOCALAPPDATA\Microsoft\Windows\Explorer\iconcache_*.db",
    "$env:LOCALAPPDATA\IconCache.db"
)

$userWerPaths = @(
    "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportArchive",
    "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportQueue"
)

$systemWerPaths = @(
    "$env:PROGRAMDATA\Microsoft\Windows\WER\ReportArchive",
    "$env:PROGRAMDATA\Microsoft\Windows\WER\ReportQueue"
)

$systemDumpFilePatterns = @(
    "$env:WINDIR\MEMORY.DMP",
    "$env:WINDIR\*.dmp"
)

$prefetchPaths = @(
    "$env:WINDIR\Prefetch"
)

$categories = @(
    [pscustomobject]@{
        Name = '用户临时目录'
        Admin = $false
        Purpose = '应用安装、解压、编辑、更新时产生的临时中转文件。'
        Detail = 'TEMP / TMP。通常安全，正在使用的文件会自动跳过。'
        Impact = '一般无明显影响；少数应用下次启动或打开最近任务时会重新生成临时文件。'
        Scan = { Get-DirectoryStats -Paths @($env:TEMP, $env:TMP) -UserTemp }
        Clean = { Remove-DirectoryContents -Paths @($env:TEMP, $env:TMP) -UserTemp }
    },
    [pscustomobject]@{
        Name = 'Windows 临时目录'
        Admin = $true
        Purpose = '系统服务、驱动安装、更新安装过程使用的临时中转目录。'
        Detail = 'C:\Windows\Temp。需要管理员权限。'
        Impact = '通常安全；如果正在安装软件、驱动或系统更新，建议暂时跳过。'
        Scan = { Get-DirectoryStats -Paths @("$env:WINDIR\Temp") }
        Clean = { Remove-DirectoryContents -Paths @("$env:WINDIR\Temp") }
    },
    [pscustomobject]@{
        Name = '用户错误报告'
        Admin = $false
        Purpose = '保存当前用户应用崩溃、卡死、错误上报的诊断记录。'
        Detail = '当前用户的 Windows 错误报告。'
        Impact = '清理后不能用这些旧报告追查历史崩溃；不影响应用正常运行。'
        Scan = { Get-DirectoryStats -Paths $userWerPaths }
        Clean = { Remove-DirectoryContents -Paths $userWerPaths }
    },
    [pscustomobject]@{
        Name = '系统错误报告'
        Admin = $true
        Purpose = '保存系统服务、驱动、后台组件的崩溃和错误诊断记录。'
        Detail = '系统级 Windows 错误报告。需要管理员权限。'
        Impact = '清理后会少一些历史故障证据；不修复也不破坏系统组件。'
        Scan = { Get-DirectoryStats -Paths $systemWerPaths }
        Clean = { Remove-DirectoryContents -Paths $systemWerPaths }
    },
    [pscustomobject]@{
        Name = '缩略图/图标缓存'
        Admin = $false
        Purpose = '资源管理器用来快速显示图片缩略图、文件夹图标和文件图标。'
        Detail = '只删除 Windows Explorer 可重建的缓存数据库。'
        Impact = '首次打开图片/视频较多的文件夹会重新生成缩略图，短时间内可能变慢。'
        Scan = { Get-FilePatternStats -Patterns $thumbPatterns }
        Clean = { Remove-FilePatterns -Patterns $thumbPatterns }
    },
    [pscustomobject]@{
        Name = '回收站'
        Admin = $false
        Purpose = '保存你删除但还可以恢复的文件。'
        Detail = '清空回收站。'
        Impact = '清理后回收站内文件不能直接恢复，请确认没有要找回的文件。'
        Scan = { Get-DirectoryStats -Paths (Get-RecycleBinPaths) }
        Clean = { Clean-RecycleBinSafe }
    },
    [pscustomobject]@{
        Name = 'Chrome 缓存'
        Admin = $false
        Purpose = 'Chrome 保存网页资源、脚本缓存、GPU 缓存和 Service Worker 缓存，用于加快访问。'
        Detail = '只清 Cache / Code Cache / GPUCache / Service Worker 缓存，不删 Cookie、密码、历史记录。'
        Impact = '网站登录状态通常保留；部分网站首次加载变慢，离线缓存内容可能失效。'
        Scan = { Get-DirectoryStats -Paths (Get-ChromiumCachePaths -UserDataRoot "$env:LOCALAPPDATA\Google\Chrome\User Data") }
        Clean = { Remove-DirectoryContents -Paths (Get-ChromiumCachePaths -UserDataRoot "$env:LOCALAPPDATA\Google\Chrome\User Data") }
    },
    [pscustomobject]@{
        Name = 'Edge 缓存'
        Admin = $false
        Purpose = 'Edge 保存网页资源、脚本缓存、GPU 缓存和 Service Worker 缓存，用于加快访问。'
        Detail = '只清 Cache / Code Cache / GPUCache / Service Worker 缓存，不删 Cookie、密码、历史记录。'
        Impact = '网站登录状态通常保留；部分网站首次加载变慢，离线缓存内容可能失效。'
        Scan = { Get-DirectoryStats -Paths (Get-ChromiumCachePaths -UserDataRoot "$env:LOCALAPPDATA\Microsoft\Edge\User Data") }
        Clean = { Remove-DirectoryContents -Paths (Get-ChromiumCachePaths -UserDataRoot "$env:LOCALAPPDATA\Microsoft\Edge\User Data") }
    },
    [pscustomobject]@{
        Name = 'Windows Update 下载缓存'
        Admin = $true
        Purpose = 'Windows Update 已下载或下载中的更新安装包缓存。'
        Detail = 'C:\Windows\SoftwareDistribution\Download。需要管理员权限。'
        Impact = '正在下载的更新会重新下载；不卸载已安装更新。'
        Scan = { Get-DirectoryStats -Paths @("$env:WINDIR\SoftwareDistribution\Download") }
        Clean = { Clean-WindowsUpdateDownloadCache }
    },
    [pscustomobject]@{
        Name = '传递优化缓存'
        Admin = $true
        Purpose = 'Windows 用于更新分发和局域网共享下载的 Delivery Optimization 缓存。'
        Detail = 'Windows Delivery Optimization 下载缓存。需要管理员权限。'
        Impact = '后续更新可能重新下载部分内容；不影响已安装程序。'
        Scan = { Get-DirectoryStats -Paths (Get-DeliveryOptimizationPaths) }
        Clean = { Clean-DeliveryOptimizationCache }
    },
    [pscustomobject]@{
        Name = 'DirectX/GPU 缓存'
        Admin = $false
        Purpose = '显卡驱动和游戏/3D 软件保存的 shader 编译缓存，用于减少卡顿和加载时间。'
        Detail = 'DirectX、NVIDIA、AMD、Intel shader 缓存。会自动重建。'
        Impact = '游戏、剪辑、3D 软件首次启动或首次进入场景可能变慢、短暂卡顿。'
        Scan = { Get-DirectoryStats -Paths (Get-GpuShaderCachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-GpuShaderCachePaths) }
    },
    [pscustomobject]@{
        Name = 'INetCache'
        Admin = $false
        Purpose = 'Windows 旧版网络组件、WebBrowser 控件和部分应用保存的 Internet 临时缓存。'
        Detail = 'Windows/旧版组件的 Internet 临时缓存，不删浏览器账号数据。'
        Impact = '部分内嵌网页控件首次加载变慢；不影响主流浏览器账号和密码。'
        Scan = { Get-DirectoryStats -Paths (Get-InternetCachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-InternetCachePaths) }
    },
    [pscustomobject]@{
        Name = '其他 Chromium 缓存'
        Admin = $false
        Purpose = 'Brave、Vivaldi、Opera、Chromium 等浏览器保存的网页、脚本和 GPU 缓存。'
        Detail = 'Brave、Vivaldi、Opera、Chromium 等缓存；不删 Cookie、密码、历史记录。'
        Impact = '网站登录状态通常保留；首次访问常用网站可能变慢。'
        Scan = { Get-DirectoryStats -Paths (Get-OtherChromiumCachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-OtherChromiumCachePaths) }
    },
    [pscustomobject]@{
        Name = 'Firefox 缓存'
        Admin = $false
        Purpose = 'Firefox 保存网页缓存、启动缓存、shader 缓存和页面缩略图。'
        Detail = 'Firefox cache2、startupCache、shader-cache、thumbnails。'
        Impact = 'Firefox 首次启动或打开常用网站可能变慢；不删账号、密码、历史记录。'
        Scan = { Get-DirectoryStats -Paths (Get-FirefoxCachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-FirefoxCachePaths) }
    },
    [pscustomobject]@{
        Name = 'WebView2 缓存'
        Admin = $false
        Purpose = '使用 Edge WebView2 的桌面应用保存的网页、脚本、GPU 和 Service Worker 缓存。'
        Detail = '仅检查已知的 EdgeWebView 和 Teams EBWebView 根目录；不删登录数据库，不递归深扫整个 AppData/TEMP。'
        Impact = 'Teams、钉钉、微信小程序、部分启动器等内嵌网页首次加载可能变慢。'
        Scan = { Get-DirectoryStats -Paths (Get-WebView2CachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-WebView2CachePaths) }
    },
    [pscustomobject]@{
        Name = 'UWP 应用临时目录'
        Admin = $false
        Purpose = 'Microsoft Store 应用和 UWP 应用保存的临时文件、临时下载和崩溃缓存。'
        Detail = 'Microsoft Store 应用的 TempState、AC\Temp、LocalCache\Temp。'
        Impact = '部分商店应用首次打开会重新生成缓存；不清理应用正式数据目录。'
        Scan = { Get-DirectoryStats -Paths (Get-UwpTempPaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-UwpTempPaths) }
    },
    [pscustomobject]@{
        Name = '应用崩溃转储'
        Admin = $false
        Purpose = '应用崩溃时生成的 dump 文件，用于开发者或你自己排查崩溃原因。'
        Detail = '当前用户 CrashDumps 和 WER Temp。'
        Impact = '清理后不能分析这些旧崩溃；不影响应用继续运行。'
        Scan = { Get-DirectoryStats -Paths (Get-AppCrashDumpPaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-AppCrashDumpPaths) }
    },
    [pscustomobject]@{
        Name = '系统转储/Minidump'
        Admin = $true
        Purpose = '蓝屏、驱动崩溃、内核错误时生成的 MEMORY.DMP、Minidump、LiveKernelReports。'
        Detail = 'C:\Windows\MEMORY.DMP、Minidump、LiveKernelReports。需要管理员权限。'
        Impact = '清理后无法用这些旧 dump 分析蓝屏/驱动问题；近期频繁蓝屏时建议保留。'
        Scan = {
            $dirStats = Get-DirectoryStats -Paths (Get-SystemDumpPaths)
            $fileStats = Get-FilePatternStats -Patterns $systemDumpFilePatterns
            New-Stats -Bytes ($dirStats.Bytes + $fileStats.Bytes) -Count ($dirStats.Count + $fileStats.Count) -Note '系统 dump 文件'
        }
        Clean = {
            $result = Remove-DirectoryContents -Paths (Get-SystemDumpPaths)
            $result = Add-CleanupResult -Target $result -Source (Remove-FilePatterns -Patterns $systemDumpFilePatterns)
            return $result
        }
    },
    [pscustomobject]@{
        Name = '开发工具临时缓存'
        Admin = $false
        Purpose = 'npm、pip、yarn、pnpm、Codex、Playwright、Puppeteer 在临时目录留下的工作缓存。'
        Detail = 'Temp 下 npm/pip/yarn/pnpm/codex/playwright/puppeteer 临时目录。'
        Impact = '正在运行的开发任务可能受影响；关闭相关工具后清理更稳，后续会重新下载/生成。'
        Scan = { Get-DirectoryStats -Paths (Get-DevTempCachePaths) }
        Clean = { Remove-DirectoryContents -Paths (Get-DevTempCachePaths) }
    },
    [pscustomobject]@{
        Name = 'Windows Prefetch'
        Admin = $true
        Purpose = 'Windows 记录程序启动路径和预读取数据，用来加快常用程序启动。'
        Detail = '启动预读取缓存。能重建，但不建议频繁清理。需要管理员权限。'
        Impact = '常用软件和系统启动在短期内可能变慢；通常只有排查问题时才清理。'
        Scan = { Get-DirectoryStats -Paths $prefetchPaths }
        Clean = { Remove-DirectoryContents -Paths $prefetchPaths }
    },
    [pscustomobject]@{
        Name = 'DISM 组件存储清理'
        Admin = $true
        Purpose = '清理 Windows 组件存储里已被替代的旧组件版本，减少 WinSxS 占用。'
        Detail = '运行 DISM /StartComponentCleanup。无法快速估算大小，可能需要几分钟。'
        Impact = '通常安全；执行期间占用 CPU/磁盘，完成后部分旧组件版本不再作为回滚来源。'
        Scan = { New-Stats -Bytes 0 -Count 1 -Note '无法快速估算，需执行后释放空间' }
        Clean = { Run-DismComponentCleanup }
    }
)

$categoryPolicies = @{
    '用户临时目录'             = @{ Risk = 'Medium'; Quick = $false; Preset = 'Regular'; Type = 'TemporaryFiles'; RequiresServiceStop = $false }
    'Windows 临时目录'          = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'TemporaryFiles'; RequiresServiceStop = $false }
    '用户错误报告'             = @{ Risk = 'Medium'; Quick = $false; Preset = 'Regular'; Type = 'DiagnosticData'; RequiresServiceStop = $false }
    '系统错误报告'             = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'DiagnosticData'; RequiresServiceStop = $false }
    '缩略图/图标缓存'          = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    '回收站'                   = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'RecoverableUserData'; RequiresServiceStop = $false }
    'Chrome 缓存'              = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    'Edge 缓存'                = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    'Windows Update 下载缓存'  = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'ServiceCache'; RequiresServiceStop = $true }
    '传递优化缓存'             = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'ServiceCache'; RequiresServiceStop = $true }
    'DirectX/GPU 缓存'         = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    'INetCache'                = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    '其他 Chromium 缓存'       = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    'Firefox 缓存'             = @{ Risk = 'Low';    Quick = $true;  Preset = 'Safe';    Type = 'RebuildableCache'; RequiresServiceStop = $false }
    'WebView2 缓存'            = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'ApplicationCache'; RequiresServiceStop = $false }
    'UWP 应用临时目录'         = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'ApplicationTemporaryFiles'; RequiresServiceStop = $false }
    '应用崩溃转储'             = @{ Risk = 'Medium'; Quick = $false; Preset = 'Regular'; Type = 'DiagnosticData'; RequiresServiceStop = $false }
    '系统转储/Minidump'        = @{ Risk = 'High';   Quick = $false; Preset = 'Custom';  Type = 'DiagnosticData'; RequiresServiceStop = $false }
    '开发工具临时缓存'         = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'DeveloperTemporaryFiles'; RequiresServiceStop = $false }
    'Windows Prefetch'         = @{ Risk = 'Medium'; Quick = $false; Preset = 'Custom';  Type = 'SystemPerformanceCache'; RequiresServiceStop = $false }
    'DISM 组件存储清理'        = @{ Risk = 'High';   Quick = $false; Preset = 'Custom';  Type = 'ComponentStoreMaintenance'; RequiresServiceStop = $false }
}

foreach ($category in $categories) {
    if (-not $categoryPolicies.ContainsKey($category.Name)) {
        throw "缺少类别策略元数据: $($category.Name)"
    }
    $policy = $categoryPolicies[$category.Name]
    $category | Add-Member -NotePropertyName Risk -NotePropertyValue $policy.Risk
    $category | Add-Member -NotePropertyName Quick -NotePropertyValue $policy.Quick
    $category | Add-Member -NotePropertyName Preset -NotePropertyValue $policy.Preset
    $category | Add-Member -NotePropertyName CleanupType -NotePropertyValue $policy.Type
    $category | Add-Member -NotePropertyName RequiresServiceStop -NotePropertyValue $policy.RequiresServiceStop
}

function Get-AvailableItems {
    param([object[]]$Items, [bool]$IsAdmin)
    return @($Items | Where-Object { -not $_.Admin -or $IsAdmin })
}

function Get-QuickItems {
    param([object[]]$Items, [bool]$IsAdmin)
    return @(Get-AvailableItems -Items $Items -IsAdmin $IsAdmin | Where-Object {
        $_.Category.Quick -and $_.Category.Risk -eq 'Low' -and -not $_.Category.RequiresServiceStop
    })
}

function Get-RegularItems {
    param([object[]]$Items, [bool]$IsAdmin)
    return @(Get-AvailableItems -Items $Items -IsAdmin $IsAdmin | Where-Object {
        $_.Category.Preset -in @('Safe', 'Regular')
    })
}

if ($env:CLEANER_SELF_TEST -eq '1') {
    function Assert-Condition {
        param([bool]$Condition, [string]$Message)
        if (-not $Condition) { throw $Message }
    }

    $expectedQuickNames = @('缩略图/图标缓存', 'Chrome 缓存', 'Edge 缓存', 'DirectX/GPU 缓存', 'INetCache', '其他 Chromium 缓存', 'Firefox 缓存')
    $actualQuickNames = @($categories | Where-Object { $_.Quick } | ForEach-Object { $_.Name })
    if (($actualQuickNames -join '|') -ne ($expectedQuickNames -join '|')) {
        throw 'Quick cleanup category selection is incorrect.'
    }
    Assert-Condition -Condition (@($categories | Where-Object { $_.Quick -and ($_.Admin -or $_.Risk -ne 'Low' -or $_.RequiresServiceStop) }).Count -eq 0) -Message 'Quick cleanup includes an unsafe category.'

    $testItems = @(1..6 | ForEach-Object { [pscustomobject]@{ Id = $_ } })
    $parsedIds = @((Get-SelectedItemsFromInput -Selection '1,3,5-6,99,invalid' -Items $testItems) | ForEach-Object { $_.Id })
    if (($parsedIds -join ',') -ne '1,3,5,6') {
        throw 'Custom selection parsing is incorrect.'
    }
    Assert-Condition -Condition (@(Get-SelectedItemsFromInput -Selection '6-3,abc,-1' -Items $testItems).Count -eq 0) -Message 'Reverse or invalid ranges must not select items.'

    $permissionItems = @(
        [pscustomobject]@{ Id = 1; Admin = $false; Category = [pscustomobject]@{ Quick = $true; Risk = 'Low'; RequiresServiceStop = $false } },
        [pscustomobject]@{ Id = 2; Admin = $true; Category = [pscustomobject]@{ Quick = $true; Risk = 'Low'; RequiresServiceStop = $false } }
    )
    Assert-Condition -Condition (@(Get-AvailableItems -Items $permissionItems -IsAdmin $false).Count -eq 1) -Message 'Non-admin filter is incorrect.'
    Assert-Condition -Condition (@(Get-QuickItems -Items $permissionItems -IsAdmin $false).Count -eq 1) -Message 'Quick-mode admin filter is incorrect.'

    $presetItems = @(
        [pscustomobject]@{ Id = 1; Admin = $false; Category = [pscustomobject]@{ Preset = 'Safe' } },
        [pscustomobject]@{ Id = 2; Admin = $false; Category = [pscustomobject]@{ Preset = 'Regular' } },
        [pscustomobject]@{ Id = 3; Admin = $false; Category = [pscustomobject]@{ Preset = 'Custom' } },
        [pscustomobject]@{ Id = 4; Admin = $true;  Category = [pscustomobject]@{ Preset = 'Regular' } }
    )
    Assert-Condition -Condition ((@(Get-RegularItems -Items $presetItems -IsAdmin $false).Id -join ',') -eq '1,2') -Message 'Regular-mode selection is incorrect.'

    $processItems = @(
        [pscustomobject]@{ Name = 'Chrome 缓存' },
        [pscustomobject]@{ Name = 'Firefox 缓存' }
    )
    $processWarnings = @(Get-RunningApplicationWarnings -Items $processItems -CategoryProcessNames @{ 'Chrome 缓存' = @('chrome'); 'Firefox 缓存' = @('firefox') } -ProcessProvider {
        param($name) if ($name -eq 'chrome') { [pscustomobject]@{ Id = 1 } }
    })
    Assert-Condition -Condition ($processWarnings.Count -eq 1 -and $processWarnings[0].Item.Name -eq 'Chrome 缓存') -Message 'Running application detection is incorrect.'

    $stopTrace = [pscustomobject]@{ Names = New-Object System.Collections.ArrayList }
    $stopResult = Stop-ApplicationProcesses -ProcessNames @('chrome', 'firefox', 'chrome') -StopProcessAction {
        param($name)
        if ($name -eq 'firefox') { throw 'simulated stop failure' }
        [void]$stopTrace.Names.Add($name)
    } -ProcessProvider { param($name) @() }
    Assert-Condition -Condition (($stopTrace.Names -join ',') -eq 'chrome' -and ($stopResult.Failed -join ',') -eq 'firefox') -Message 'Application close handling is incorrect.'

    $regularCloseNames = @(Get-RegularModeProcessesToClose -Warnings @(
        [pscustomobject]@{ Item = [pscustomobject]@{ Name = 'Chrome 缓存' }; ProcessNames = @('chrome') },
        [pscustomobject]@{ Item = [pscustomobject]@{ Name = 'Firefox 缓存' }; ProcessNames = @('firefox') },
        [pscustomobject]@{ Item = [pscustomobject]@{ Name = 'Edge 缓存' }; ProcessNames = @('msedge') }
    ))
    Assert-Condition -Condition (($regularCloseNames -join ',') -eq 'chrome,msedge') -Message 'Regular-mode browser close selection is incorrect.'

    $systemDrive = Get-SystemDriveSpace -SystemDrive 'C:' -DriveProvider { param($name) [pscustomobject]@{ Free = 123456 } }
    Assert-Condition -Condition ($systemDrive.Name -eq 'C' -and $systemDrive.Free -eq 123456) -Message 'System-drive space lookup is incorrect.'

    $states = @{ bits = 'Running'; wuauserv = 'Stopped' }
    $trace = [pscustomobject]@{ Stops = New-Object System.Collections.ArrayList; Starts = New-Object System.Collections.ArrayList; CleanCalled = $false }
    $serviceResult = Invoke-ServiceProtectedCleanup -ServiceNames @('bits', 'wuauserv') -GetServiceState {
        param($name) [pscustomobject]@{ Status = $states[$name] }
    } -StopServiceAction {
        param($name) [void]$trace.Stops.Add($name); $states[$name] = 'Stopped'
    } -StartServiceAction {
        param($name) [void]$trace.Starts.Add($name); $states[$name] = 'Running'
    } -CleanupAction {
        $trace.CleanCalled = $true; New-CleanupResult -Bytes 42 -Succeeded 2 -Skipped 1
    }
    Assert-Condition -Condition (($trace.Stops -join ',') -eq 'bits') -Message 'Only originally running services should be stopped.'
    Assert-Condition -Condition (($trace.Starts -join ',') -eq 'bits') -Message 'Only originally running services should be restored.'
    Assert-Condition -Condition ($trace.CleanCalled -and $serviceResult.Bytes -eq 42 -and $serviceResult.Succeeded -eq 2 -and $serviceResult.Skipped -eq 1) -Message 'Cleanup result statistics are incorrect.'

    $summaryResult = Add-CleanupResult -Target (New-CleanupResult -Bytes 8 -Succeeded 1 -Skipped 1) -Source (New-CleanupResult -Bytes 34 -Succeeded 2 -Failed 1)
    Assert-Condition -Condition ($summaryResult.Bytes -eq 42 -and $summaryResult.Succeeded -eq 3 -and $summaryResult.Skipped -eq 1 -and $summaryResult.Failed -eq 1) -Message 'Cleanup result aggregation is incorrect.'

    $states = @{ bits = 'Running'; wuauserv = 'Running' }
    $trace = [pscustomobject]@{ Stops = New-Object System.Collections.ArrayList; Starts = New-Object System.Collections.ArrayList; CleanCalled = $false }
    $failedServiceResult = Invoke-ServiceProtectedCleanup -ServiceNames @('bits', 'wuauserv') -GetServiceState {
        param($name) [pscustomobject]@{ Status = $states[$name] }
    } -StopServiceAction {
        param($name) [void]$trace.Stops.Add($name); if ($name -eq 'wuauserv') { throw 'simulated stop failure' }; $states[$name] = 'Stopped'
    } -StartServiceAction {
        param($name) [void]$trace.Starts.Add($name); $states[$name] = 'Running'
    } -CleanupAction {
        $trace.CleanCalled = $true; New-CleanupResult -Succeeded 1
    }
    Assert-Condition -Condition ((-not $trace.CleanCalled) -and $failedServiceResult.Failed -gt 0 -and $failedServiceResult.Skipped -gt 0 -and ($trace.Starts -join ',') -eq 'bits') -Message 'A service-stop failure must skip deletion and restore prior services.'

    Write-Host 'Quick cleanup v3 self test OK'
    return
}

Clear-Host
Write-Host ''
Write-Host '============================================================'
Write-Host ' 清理系统垃圾 - 扫描确认版'
Write-Host '============================================================'
Write-Host ''
if ($isAdmin) {
    Write-Host '[权限] 当前是管理员模式。'
} else {
    Write-Host '[权限] 当前不是管理员模式，需要管理员的项目会跳过。'
}
Write-Host ''
Write-Host '说明: 本脚本不清理文档、下载、桌面、浏览器 Cookie、密码和历史记录。'
Write-Host '      日常清理只清理可重建缓存；常规清理会额外清理当前用户的临时文件和错误报告。'
Write-Host '      WebView2 缓存仅在高级自定义模式提供。'
Write-Host '      高级自定义模式可选择回收站、更新缓存、DISM 等项目；之后仍需最终确认。'
Write-Host ''
Write-Host '开始扫描可清理项目，文件多时可能需要一会儿...'
Write-Host ''

$results = @()
$id = 1
foreach ($category in $categories) {
    Write-Host ("[{0}/{1}] 扫描: {2}" -f $id, $categories.Count, $category.Name)
    if ($category.Admin -and -not $isAdmin) {
        $stats = New-Stats -Bytes 0 -Count 0 -Note '需要管理员权限，未扫描'
    } else {
        try {
            $stats = & $category.Scan
        } catch {
            $stats = New-Stats -Bytes 0 -Count 0 -Note ("扫描失败: {0}" -f $_.Exception.Message)
        }
    }

    $results += [pscustomobject]@{
        Id       = $id
        Category = $category
        Name     = $category.Name
        MB       = [math]::Round(($stats.Bytes / 1MB), 1)
        Count    = $stats.Count
        Note     = $stats.Note
        Purpose  = $category.Purpose
        Detail   = $category.Detail
        Impact   = $category.Impact
        Admin    = $category.Admin
        Risk     = $category.Risk
        Quick    = $category.Quick
    }
    $id++
}

Write-Host ''
Write-Host '扫描结果:'
Write-Host '------------------------------------------------------------'
foreach ($item in $results) {
    $extra = ''
    if ($item.Admin -and -not $isAdmin) {
        $extra = '需要管理员权限'
    } elseif (-not [string]::IsNullOrWhiteSpace($item.Note)) {
        $extra = $item.Note
    }

    Write-Host ("{0,2}. {1,-22} {2,10:N1} MB  {3,8:N0} 项  {4}" -f $item.Id, $item.Name, $item.MB, $item.Count, $extra)
}
Write-Host '------------------------------------------------------------'
Write-Host ''

$selected = @()
$isAdvancedCustom = $false
$isRegularMode = $false
$pendingProcessNames = @()
$quickItems = @(Get-QuickItems -Items $results -IsAdmin $isAdmin)
$regularItems = @(Get-RegularItems -Items $results -IsAdmin $isAdmin)

Write-Host ("1. 日常清理：{0} 项低风险缓存，预计 {1:N1} MB" -f $quickItems.Count, (($quickItems | Measure-Object -Property MB -Sum).Sum))
Write-Host ("2. 常规清理：{0} 项（日常 + 用户临时文件/错误报告），预计 {1:N1} MB" -f $regularItems.Count, (($regularItems | Measure-Object -Property MB -Sum).Sum))
Write-Host '3. 高级自定义：手动选择回收站、更新缓存、DISM 等项目'
$mode = Read-Host '输入 1 立即日常清理；输入 2 立即常规清理；输入 3 进入高级自定义；直接回车退出'
if ($mode -eq '1') {
    $selected = $quickItems
} elseif ($mode -eq '2') {
    $isRegularMode = $true
    $selected = $regularItems
} elseif ($mode -eq '3') {
    $isAdvancedCustom = $true
    $availableItems = @(Get-AvailableItems -Items $results -IsAdmin $isAdmin)
    Write-Host '高级自定义模式：回收站、更新缓存、DISM 等项目仅在这里可选。'
    Write-Host '输入要清理的编号，支持逗号和范围，例如: 1,3,5-8。'
    $customInput = Read-Host '编号'
    $selected = @(Get-SelectedItemsFromInput -Selection $customInput -Items $availableItems)
}

if ($selected.Count -eq 0) {
    Write-Host ''
    Write-Host '没有选择任何清理项，已退出。'
    return
}

Write-Host ''
$applicationCacheProcesses = @{
    'Chrome 缓存'        = @('chrome')
    'Edge 缓存'          = @('msedge')
    'Firefox 缓存'       = @('firefox')
    '其他 Chromium 缓存' = @('brave', 'vivaldi', 'opera', 'chromium', '360chrome', 'centbrowser')
    'WebView2 缓存'      = @('ms-teams', 'teams')
}
$runningWarnings = @(Get-RunningApplicationWarnings -Items $selected -CategoryProcessNames $applicationCacheProcesses)
if ($runningWarnings.Count -gt 0) {
    if (-not $isAdvancedCustom) {
        if ($isRegularMode) {
            $processNamesToClose = @(Get-RegularModeProcessesToClose -Warnings $runningWarnings)
            if ($processNamesToClose.Count -gt 0) {
                Write-Host ("常规清理正在关闭 Chrome/Edge: {0}" -f ($processNamesToClose -join ', '))
                $closeResult = Stop-ApplicationProcesses -ProcessNames $processNamesToClose
                if ($closeResult.Stopped.Count -gt 0) {
                    Write-Host ("已请求关闭: {0}" -f ($closeResult.Stopped -join ', '))
                }
                foreach ($message in $closeResult.Messages) {
                    Write-Host "提示: $message"
                }
                $runningWarnings = @(Get-RunningApplicationWarnings -Items $selected -CategoryProcessNames $applicationCacheProcesses)
            }
        }
        $occupiedNames = @($runningWarnings | ForEach-Object { $_.Item.Name })
        if ($occupiedNames.Count -gt 0) {
            $selected = @($selected | Where-Object { $occupiedNames -notcontains $_.Name })
            Write-Host ("已自动跳过仍在运行应用的缓存: {0}" -f ($occupiedNames -join '、'))
        }
    } else {
        Write-Host '检测到以下相关应用正在运行，关闭后可清理得更完整:'
        foreach ($warning in $runningWarnings) {
            Write-Host (" - {0}: {1}" -f $warning.Item.Name, ($warning.ProcessNames -join ', '))
        }
        $occupiedChoice = Read-Host '输入 s 跳过；输入 c 继续；输入 q 强制关闭相关应用后继续（未保存内容会丢失）；直接回车取消'
        if ($occupiedChoice -match '^(s|S|skip|SKIP)$') {
            $occupiedNames = @($runningWarnings | ForEach-Object { $_.Item.Name })
            $selected = @($selected | Where-Object { $occupiedNames -notcontains $_.Name })
            Write-Host '已跳过正在运行应用对应的缓存项目。'
        } elseif ($occupiedChoice -match '^(q|Q|quit|QUIT)$') {
            $pendingProcessNames = @($runningWarnings | ForEach-Object { $_.ProcessNames } | Select-Object -Unique)
            Write-Host ("最终确认后将强制关闭以下进程: {0}" -f ($pendingProcessNames -join ', '))
        } elseif ($occupiedChoice -notmatch '^(c|C|continue|CONTINUE)$') {
            Write-Host '已取消。'
            return
        }
    }
}

if ($selected.Count -eq 0) {
    Write-Host '没有剩余可清理项目，已退出。'
    return
}

if ($isAdvancedCustom) {
    Write-SelectedItemsPreview -Items $selected -Title '将要清理以下项目:'
    Write-Host ''
    $finalAnswer = Read-Host '最后确认执行清理? 输入 y 确认，直接回车取消'
    if ($finalAnswer -notmatch '^(y|Y|yes|YES|是|1)$') {
        Write-Host '已取消。'
        return
    }
}

if ($pendingProcessNames.Count -gt 0) {
    $closeResult = Stop-ApplicationProcesses -ProcessNames $pendingProcessNames
    foreach ($message in $closeResult.Messages) { Write-Host "提示: $message" }
}

Write-Host ''
Write-Host '开始清理...'
$systemDriveBefore = Get-SystemDriveSpace
$allCleanup = New-CleanupResult
foreach ($item in $selected) {
    Write-Host ''
    Write-Host (">>> {0}" -f $item.Name)
    try {
        $cleanupResult = & $item.Category.Clean
        if ($null -eq $cleanupResult -or $cleanupResult -is [array]) {
            $cleanupResult = New-CleanupResult -Failed 1 -Messages @('清理操作没有返回有效的结果统计。')
        }
    } catch {
        $cleanupResult = New-CleanupResult -Failed 1 -Messages @("清理失败: $($_.Exception.Message)")
    }
    $allCleanup = Add-CleanupResult -Target $allCleanup -Source $cleanupResult
    Write-Host ("  已删除文件大小: {0:N1} MB；成功 {1}，跳过 {2}，失败 {3}" -f ($cleanupResult.Bytes / 1MB), $cleanupResult.Succeeded, $cleanupResult.Skipped, $cleanupResult.Failed)
    foreach ($message in @(($cleanupResult.Messages + $cleanupResult.SkipMessages) | Select-Object -First 3)) {
        Write-Host "  提示: $message"
    }
}

Write-Host ''
Write-Host ("清理汇总: 已删除文件大小 {0:N1} MB；成功 {1}，跳过 {2}，失败 {3}" -f ($allCleanup.Bytes / 1MB), $allCleanup.Succeeded, $allCleanup.Skipped, $allCleanup.Failed)
$systemDriveAfter = Get-SystemDriveSpace
if ($null -ne $systemDriveBefore -and $null -ne $systemDriveAfter -and $systemDriveBefore.Name -eq $systemDriveAfter.Name) {
    $freeDelta = $systemDriveAfter.Free - $systemDriveBefore.Free
    Write-Host ("{0} 盘可用空间: {1:N2} GB -> {2:N2} GB（变化 {3:+0.00;-0.00;0.00} GB）" -f $systemDriveAfter.Name, ($systemDriveBefore.Free / 1GB), ($systemDriveAfter.Free / 1GB), ($freeDelta / 1GB))
} else {
    Write-Host '未能读取系统盘可用空间，已跳过磁盘空间对比。'
}
if ($allCleanup.Failed -gt 0 -and $allCleanup.Succeeded -eq 0) {
    Write-Host '没有项目成功清理。请查看上方失败摘要，关闭占用程序或以管理员身份重试。'
} elseif ($allCleanup.Failed -gt 0) {
    Write-Host '清理已结束，但部分项目失败；请查看上方失败摘要。'
} else {
    Write-Host '清理完成。建议关闭并重新打开相关应用，让缓存重新生成。'
}
