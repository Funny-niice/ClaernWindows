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

function Get-DirectoryStats {
    param([string[]]$Paths)
    [Int64]$bytes = 0
    [Int64]$count = 0
    [Int64]$existing = 0

    foreach ($path in (Normalize-Paths -Paths $Paths)) {
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }
        $existing++
        Get-ChildItem -LiteralPath $path -Force -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            $bytes += $_.Length
            $count++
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
    param([string[]]$Paths)

    foreach ($path in (Normalize-Paths -Paths $Paths)) {
        if (-not (Test-Path -LiteralPath $path)) {
            Write-Host "  跳过，不存在: $path"
            continue
        }

        Write-Host "  清理: $path"
        Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-FilePatterns {
    param([string[]]$Patterns)

    foreach ($pattern in (Normalize-Paths -Paths $Patterns)) {
        Get-ChildItem -Path $pattern -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host "  删除: $($_.FullName)"
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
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

    return Normalize-Paths -Paths $paths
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
    $roots = @($env:LOCALAPPDATA, $env:TEMP)

    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }

        Get-ChildItem -LiteralPath $root -Directory -Force -Recurse -Filter EBWebView -ErrorAction SilentlyContinue | ForEach-Object {
            $paths += Get-ChromiumCachePaths -UserDataRoot $_.FullName
        }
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

    return Normalize-Paths -Paths $paths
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
        "$env:LOCALAPPDATA\Microsoft\Windows\INetCache",
        "$env:LOCALAPPDATA\Microsoft\Windows\Temporary Internet Files"
    )

    return Normalize-Paths -Paths $paths
}

function Get-AppCrashDumpPaths {
    $paths = @(
        "$env:LOCALAPPDATA\CrashDumps",
        "$env:LOCALAPPDATA\Microsoft\Windows\WER\Temp",
        "$env:TEMP\CrashDumps"
    )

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
    Clear-RecycleBin -Force -ErrorAction SilentlyContinue
}

function Clean-WindowsUpdateDownloadCache {
    Write-Host "  停止 Windows Update 相关服务"
    Stop-Service -Name bits -Force -ErrorAction SilentlyContinue
    Stop-Service -Name wuauserv -Force -ErrorAction SilentlyContinue

    Remove-DirectoryContents -Paths @("$env:WINDIR\SoftwareDistribution\Download")

    Write-Host "  启动 Windows Update 相关服务"
    Start-Service -Name wuauserv -ErrorAction SilentlyContinue
    Start-Service -Name bits -ErrorAction SilentlyContinue
}

function Clean-DeliveryOptimizationCache {
    Write-Host "  停止 Delivery Optimization 服务"
    Stop-Service -Name DoSvc -Force -ErrorAction SilentlyContinue

    Remove-DirectoryContents -Paths (Get-DeliveryOptimizationPaths)

    Write-Host "  启动 Delivery Optimization 服务"
    Start-Service -Name DoSvc -ErrorAction SilentlyContinue
}

function Run-DismComponentCleanup {
    Write-Host "  运行 DISM 组件存储清理"
    Dism.exe /Online /Cleanup-Image /StartComponentCleanup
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
        Scan = { Get-DirectoryStats -Paths @($env:TEMP, $env:TMP) }
        Clean = { Remove-DirectoryContents -Paths @($env:TEMP, $env:TMP) }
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
        Detail = 'AppData/Temp 下常见 EBWebView 缓存；不删登录数据库。扫描可能稍慢。'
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
            Remove-DirectoryContents -Paths (Get-SystemDumpPaths)
            Remove-FilePatterns -Patterns $systemDumpFilePatterns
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

$quickCategoryIds = @(1..17)
for ($index = 0; $index -lt $categories.Count; $index++) {
    $categories[$index] | Add-Member -NotePropertyName Quick -NotePropertyValue ($quickCategoryIds -contains ($index + 1))
}

if ($env:CLEANER_SELF_TEST -eq '1') {
    $actualQuickIds = @()
    for ($index = 0; $index -lt $categories.Count; $index++) {
        if ($categories[$index].Quick) {
            $actualQuickIds += ($index + 1)
        }
    }
    if (($actualQuickIds -join ',') -ne ($quickCategoryIds -join ',')) {
        throw 'Quick cleanup category selection is incorrect.'
    }

    $testItems = @(1..6 | ForEach-Object { [pscustomobject]@{ Id = $_ } })
    $parsedIds = @((Get-SelectedItemsFromInput -Selection '1,3,5-6,99,invalid' -Items $testItems) | ForEach-Object { $_.Id })
    if (($parsedIds -join ',') -ne '1,3,5,6') {
        throw 'Custom selection parsing is incorrect.'
    }

    Write-Host 'Quick cleanup v2 self test OK'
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
Write-Host '      默认进入快速清理：扫描后一次确认即可执行低风险项目。'
Write-Host '      输入 m 可进入自定义模式，按编号选择项目；之后仍需最终确认。'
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
$quickItems = @($results | Where-Object { $_.Category.Quick -and (-not $_.Admin -or $isAdmin) })
$quickTotalMB = [math]::Round((($quickItems | Measure-Object -Property MB -Sum).Sum), 1)

Write-Host ("快速清理默认包含 {0} 项，预计释放 {1:N1} MB。" -f $quickItems.Count, $quickTotalMB)
$mode = Read-Host '输入 y 开始快速清理；输入 m 进入自定义模式；直接回车退出'
if ($mode -match '^(y|Y|yes|YES|是|1)$') {
    $selected = $quickItems
} elseif ($mode -match '^(m|M)$') {
    $availableItems = @($results | Where-Object { -not $_.Admin -or $isAdmin })
    Write-Host '输入要清理的编号，支持逗号和范围，例如: 1,3,5-8。'
    $customInput = Read-Host '编号'
    $selected = @(Get-SelectedItemsFromInput -Selection $customInput -Items $availableItems)
}

if ($selected.Count -eq 0) {
    Write-Host ''
    Write-Host '没有选择任何清理项，已退出。'
    return
}

$totalMB = [math]::Round((($selected | Measure-Object -Property MB -Sum).Sum), 1)
Write-Host ''
Write-Host '将要清理以下项目:'
foreach ($item in $selected) {
    Write-Host (" - {0}: {1:N1} MB / {2:N0} 项" -f $item.Name, $item.MB, $item.Count)
}
Write-Host ("预计合计: {0:N1} MB" -f $totalMB)
Write-Host ''

$finalAnswer = Read-Host '最后确认执行清理? 输入 y 确认，直接回车取消'
if ($finalAnswer -notmatch '^(y|Y|yes|YES|是|1)$') {
    Write-Host '已取消。'
    return
}

Write-Host ''
Write-Host '开始清理...'
foreach ($item in $selected) {
    Write-Host ''
    Write-Host (">>> {0}" -f $item.Name)
    try {
        & $item.Category.Clean
    } catch {
        Write-Host ("  清理失败: {0}" -f $_.Exception.Message)
    }
}

Write-Host ''
Write-Host '清理完成。建议关闭并重新打开相关应用，让缓存重新生成。'
