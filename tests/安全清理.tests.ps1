$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '..\清理系统垃圾_安全版.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
# Load functions only: never run the cleaner's main program against this machine.
$ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) | ForEach-Object {
    . ([scriptblock]::Create($_.Extent.Text))
}
function Assert($Condition, $Message) { if (-not $Condition) { throw $Message } }
Assert ($null -ne (Get-Command Assert-SafeCleanupPath -ErrorAction Stop)) 'Missing path guard'

$batPath = Join-Path $PSScriptRoot '..\清理系统垃圾_安全版.bat'
$batBytes = [IO.File]::ReadAllBytes($batPath)
Assert (-not ($batBytes[0] -eq 239 -and $batBytes[1] -eq 187 -and $batBytes[2] -eq 191)) 'BAT has UTF-8 BOM'
Assert ([Text.Encoding]::ASCII.GetString($batBytes).StartsWith('@echo off')) 'BAT first command changed'
Assert (@($batBytes | Where-Object { $_ -gt 127 }).Count -eq 0) 'BAT must remain ASCII'
$internetPaths = @(Get-InternetCachePaths)
Assert ($internetPaths.Count -eq 1 -and $internetPaths[0] -eq "$env:LOCALAPPDATA\Microsoft\Windows\INetCache") 'Legacy Internet junction included'
Write-Host 'PASS: BOM-free BAT and INetCache paths'

foreach ($path in @('C:\', $env:USERPROFILE, [Environment]::GetFolderPath('MyDocuments'), 'relative\Temp')) {
    $refused = $false
    try { Assert-SafeCleanupPath -Path $path } catch { $refused = $true }
    Assert $refused "Dangerous path accepted: $path"
}
Write-Host 'PASS: protected paths'

& {
    $trace = @{ Enumerations = 0 }
    function Get-ChildItem { param($Path, [switch]$Force, [switch]$File, $ErrorAction) $trace.Enumerations++ }
    foreach ($leaf in @('MEMORY.DMP', '*.dmp')) {
        $result = Remove-FilePatterns -Patterns @((Join-Path ([Environment]::GetFolderPath('Windows')) $leaf))
        Assert ($result.Failed -eq 0) 'Valid Windows dump pattern refused'
    }
    Assert ($trace.Enumerations -eq 2) 'Dump patterns did not reach enumeration'
    $result = Remove-FilePatterns -Patterns @('C:\*.bin')
    Assert ($result.Failed -gt 0 -and $trace.Enumerations -eq 2) 'Root pattern reached enumeration'
}
Write-Host 'PASS: system dump patterns and root pattern refusal (mock enumeration)'

& {
    $trace = @{ Enumerations = 0; Guards = @() }
    function Get-ChildItem {
        param($Path, [switch]$Force, [switch]$File, $ErrorAction)
        $trace.Enumerations++
        [pscustomobject]@{ FullName = $Path }
    }
    function Remove-CleanupItem {
        param($Item, $Result)
        Assert-SafeCleanupPath -Path $Item.FullName
        $trace.Guards += $Item.FullName
    }
    $iconPath = Join-Path $env:LOCALAPPDATA 'IconCache.db'
    $result = Remove-FilePatterns -Patterns @($iconPath)
    Assert ($result.Failed -eq 0 -and $trace.Enumerations -eq 1 -and $trace.Guards[0] -eq $iconPath) 'IconCache single-file exception or deletion guard failed'
    foreach ($leaf in @('*.db', 'Other.db', 'IconCache.*')) {
        $result = Remove-FilePatterns -Patterns @((Join-Path $env:LOCALAPPDATA $leaf))
        Assert ($result.Failed -eq 1 -and $trace.Enumerations -eq 1) 'IconCache exception allows other patterns'
    }
}
Write-Host 'PASS: exact IconCache exception retains file guard'

& {
    function Get-DownloadsPaths { Join-Path $env:LOCALAPPDATA 'redirected-downloads' }
    foreach ($path in @((Get-DownloadsPaths), (Join-Path (Get-DownloadsPaths) 'private.bin'))) {
        $refused = $false
        try { Assert-SafeCleanupPath -Path $path } catch { $refused = $true }
        Assert $refused 'Redirected Downloads accepted'
    }
}

$originalTemp = $env:TEMP
try {
    $env:TEMP = $env:USERPROFILE
    Assert (@(Get-DevTempCachePaths).Count -eq 0) 'Unsafe developer TEMP accepted'
    Assert (@(Get-AppCrashDumpPaths) -notcontains (Join-Path $env:TEMP 'CrashDumps')) 'Unsafe crash TEMP accepted'
} finally { $env:TEMP = $originalTemp }
$tempFolder = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([Environment]::GetFolderPath('LocalApplicationData') + '\Temp')
if ($tempFolder.ShortPath -match '~') {
    Assert-SafeUserTempPath -Path $tempFolder.ShortPath
    Assert ((Get-LongCleanupPath -Path $tempFolder.ShortPath) -ieq $tempFolder.Path) 'Short TEMP not expanded'
    Write-Host 'PASS: real 8.3 TEMP path'
} else {
    Write-Host 'SKIP: this volume exposes no 8.3 alias for standard TEMP'
}
Write-Host 'PASS: redirected Downloads and unsafe TEMP guards'

& {
    $trace = @{ Polls = 0 }
    $result = Stop-ApplicationProcesses -ProcessNames @('fake') -StopProcessAction {} -ProcessProvider {
        param($Name)
        $trace.Polls++
        if ($trace.Polls -lt 3) { [pscustomobject]@{ Id = 1 } }
    }
    Assert ($trace.Polls -eq 3 -and $result.Stopped.Count -eq 1 -and $result.Failed.Count -eq 0) 'Process exit was not awaited'
    $result = Stop-ApplicationProcesses -ProcessNames @('fake') -StopProcessAction {} -ProcessProvider {
        param($Name) [pscustomobject]@{ Id = 1 }
    } -WaitMilliseconds 0
    Assert ($result.Stopped.Count -eq 0 -and $result.Failed.Count -eq 1) 'Process exit timeout not reported'
}
Write-Host 'PASS: process exit polling and timeout'

& {
    function Dism.exe { $global:LASTEXITCODE = $exitCode; 'DISM-visible-progress' }
    # Out-Host writes directly to the host UI; route it to a capturable host stream in this test.
    function Out-Host { process { Write-Host $_ } }
    foreach ($exitCode in @(0, 5)) {
        $stream = @(Run-DismComponentCleanup 6>&1)
        $results = @($stream | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
        Assert ($results.Count -eq 1) 'DISM output polluted cleanup result'
        Assert (($stream | Out-String) -match 'DISM-visible-progress') 'DISM output was swallowed'
        Assert ($results[0].Failed -eq [int]($exitCode -ne 0)) 'DISM exit status lost'
    }
}
Write-Host 'PASS: DISM streaming output and exit status'

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('cleaner-tests-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($sandbox)
try {
    $cache = Join-Path $sandbox 'cache'
    [void][IO.Directory]::CreateDirectory($cache)
    $outside = Join-Path $sandbox 'keep.txt'
    [IO.File]::WriteAllText($outside, 'keep')
    $result = Remove-DirectoryContents -Paths @($sandbox) -UserTemp
    Assert ($result.Failed -gt 0 -and (Test-Path -LiteralPath $outside)) 'Nonstandard TEMP accepted'
    $nested = Join-Path $cache 'nested'
    [void][IO.Directory]::CreateDirectory($nested)
    [IO.File]::WriteAllBytes((Join-Path $nested 'good.bin'), [byte[]](1,2,3))
    $lockedPath = Join-Path $nested 'locked.bin'
    [IO.File]::WriteAllBytes($lockedPath, [byte[]](4,5))
    $lock = [IO.File]::Open($lockedPath, 'Open', 'ReadWrite', 'None')
    try {
        $result = Remove-DirectoryContents -Paths @($cache)
        Assert ($result.Bytes -eq 3 -and $result.Succeeded -eq 1 -and $result.Failed -eq 1) 'Partial deletion statistics counted parent failure twice'
    } finally { $lock.Dispose() }
    $result = Remove-DirectoryContents -Paths @($cache)
    Assert ($result.Bytes -eq 2 -and $result.Failed -eq 0) 'Successful deletion incorrect'
    Assert (Test-Path -LiteralPath $outside) 'File outside cache removed'
    $patternFile = Join-Path $cache 'locked.bin'
    [IO.File]::WriteAllBytes($patternFile, [byte[]](1,2))
    $lock = [IO.File]::Open($patternFile, 'Open', 'ReadWrite', 'None')
    try {
        $result = Remove-FilePatterns -Patterns @((Join-Path $cache '*.bin'))
        Assert ($result.Succeeded -eq 0 -and $result.Bytes -eq 0 -and $result.Failed -eq 1) 'All-failed pattern statistics incorrect'
    } finally { $lock.Dispose() }
    $result = Remove-FilePatterns -Patterns @((Join-Path $cache '*.bin'))
    Assert ($result.Succeeded -eq 1 -and $result.Bytes -eq 2 -and $result.Failed -eq 0) 'Pattern deletion statistics incorrect'
    $link = Join-Path $cache 'redirect'
    New-Item -ItemType Junction -Path $link -Target $sandbox | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $cache 'scan.bin'), [byte[]](1,2,3))
    $stats = Get-DirectoryStats -Paths @($cache)
    Assert ($stats.Bytes -eq 3 -and $stats.Count -eq 1) 'Scan followed junction or counted external files'
    $stats = Get-DirectoryStats -Paths @($link, (Join-Path $link 'cache'))
    Assert ($stats.Bytes -eq 0 -and $stats.Count -eq 0) 'Scan accepted linked root or ancestor'
    $result = Remove-DirectoryContents -Paths @($cache)
    Assert ($result.Failed -gt 0 -and (Test-Path -LiteralPath $outside)) 'Junction was not refused'
    $refused = $false
    try { Assert-SafeCleanupPath -Path (Join-Path $link 'keep.txt') } catch { $refused = $true }
    Assert $refused 'Linked ancestor accepted'
    [IO.Directory]::Delete($link)
    $tildeDirectory = Join-Path $cache 'literal~directory'
    [void][IO.Directory]::CreateDirectory($tildeDirectory)
    Assert ((Get-LongCleanupPath -Path $tildeDirectory) -ieq $tildeDirectory) 'Native long-path expansion failed'
    $guard = ${function:Assert-SafeCleanupPath}
    & {
        $trace = @{ Guards = 0 }
        function Assert-SafeCleanupPath { param($Path) $trace.Guards++; & $guard -Path $Path }
        $result = Remove-DirectoryContents -Paths @($cache)
        Assert ($result.Failed -eq 0 -and $trace.Guards -eq 1) 'Deletion repeats ancestor validation for children'
    }
    $boundaryResult = New-CleanupResult
    Remove-CleanupItem -Item (Get-Item -LiteralPath $outside) -Result $boundaryResult -RootPath $cache
    Assert ($boundaryResult.Failed -eq 1 -and (Test-Path -LiteralPath $outside)) 'Child deletion escaped validated root'
    $readOnly = Join-Path $cache 'readonly'
    [void][IO.Directory]::CreateDirectory($readOnly)
    (Get-Item -LiteralPath $readOnly).Attributes = [IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReadOnly
    $result = Remove-DirectoryContents -Paths @($cache)
    Assert ($result.Failed -eq 0 -and -not (Test-Path -LiteralPath $readOnly)) 'Readonly directory deletion failed'
    $missingPaths = @(1..5 | ForEach-Object { Join-Path $sandbox "missing-$_" })
    $result = Remove-DirectoryContents -Paths @($missingPaths + $env:USERPROFILE)
    Assert ($result.Messages.Count -eq 1 -and $result.SkipMessages.Count -eq 5) 'Skip messages obscure errors'
    $aggregate = Add-CleanupResult -Target (New-CleanupResult) -Source $result
    Assert ($aggregate.Messages.Count -eq 1 -and $aggregate.SkipMessages.Count -eq 5) 'Message aggregation lost errors or skips'
    $profileCache = Join-Path $sandbox 'browser\Default\Cache'
    [void][IO.Directory]::CreateDirectory($profileCache)
    $paths = @(Get-ChromiumCachePaths -UserDataRoot (Join-Path $sandbox 'browser'))
    Assert ($paths.Count -eq 1 -and $paths[0] -eq $profileCache) 'Chromium includes nonexistent caches'
    & {
        $originalLocal = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = $sandbox
            $uwpCache = Join-Path $sandbox 'Packages\fake\AC\Temp'
            [void][IO.Directory]::CreateDirectory($uwpCache)
            $paths = @(Get-UwpTempPaths)
            Assert ($paths.Count -eq 1 -and $paths[0] -eq $uwpCache) 'UWP includes nonexistent caches'
        } finally { $env:LOCALAPPDATA = $originalLocal }
    }
    Write-Host 'PASS: isolated deletion, partial failure and junction boundary'
} finally {
    # Delete only this generated sandbox, after checking its resolved absolute boundary.
    $resolved = [IO.Path]::GetFullPath($sandbox)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolved) -notlike 'cleaner-tests-*') { throw 'Unsafe test teardown path' }
    # Junctions are removed explicitly; do not recurse through a link after a failed assertion.
    $remainingLink = Join-Path $sandbox 'cache\redirect'
    if ([IO.Directory]::Exists($remainingLink)) { [IO.Directory]::Delete($remainingLink) }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

foreach ($state in @('StartPending', 'StopPending', 'Paused')) {
    $trace = @{ Clean = $false }
    $result = Invoke-ServiceProtectedCleanup -ServiceNames @('mock') -GetServiceState {
        param($name) [pscustomobject]@{ Status = $state }
    } -StopServiceAction { throw 'Must not stop transitional service' } -CleanupAction {
        $trace.Clean = $true; New-CleanupResult -Succeeded 1
    }
    Assert (-not $trace.Clean -and $result.Failed -gt 0) "Unsafe service state accepted: $state"
}
Write-Host 'PASS: transitional services refuse cleanup'

foreach ($scenario in @('stopped', 'cleanup-fails', 'restore-fails', 'stop-unconfirmed')) {
    $trace = @{ Status = 'Running'; Clean = $false; Starts = 0 }
    if ($scenario -eq 'stopped') { $trace.Status = 'Stopped' }
    $result = Invoke-ServiceProtectedCleanup -ServiceNames @('mock') -GetServiceState {
        param($name) [pscustomobject]@{ Status = $trace.Status }
    } -StopServiceAction {
        param($name)
        if ($scenario -ne 'stop-unconfirmed') { $trace.Status = 'Stopped' }
    } -StartServiceAction {
        param($name)
        $trace.Starts++
        if ($scenario -eq 'restore-fails') { throw 'simulated restore failure' }
        $trace.Status = 'Running'
    } -CleanupAction {
        $trace.Clean = $true
        if ($scenario -eq 'cleanup-fails') { throw 'simulated cleanup failure' }
        New-CleanupResult -Succeeded 1
    }
    if ($scenario -eq 'stopped') {
        Assert ($trace.Clean -and $trace.Starts -eq 0 -and $result.Failed -eq 0) 'Originally stopped service changed'
    } else {
        Assert ($trace.Starts -eq 1 -and $result.Failed -gt 0) "Failure was not reported or restoration skipped: $scenario"
        if ($scenario -eq 'stop-unconfirmed') { Assert (-not $trace.Clean) 'Deleted before confirming service stop' }
    }
}
Write-Host 'PASS: service stop verification, cleanup failure and restoration failure'

# Exercise the real menu and cleanup loop with fake categories, processes and input.
$source = Get-Content -LiteralPath $scriptPath -Raw
$menu = $source.Substring($source.IndexOf('$selected = @()'))
foreach ($answer in @('', 'y')) {
    & {
        $trace = @{ Events = New-Object System.Collections.ArrayList }
        $answers = New-Object 'System.Collections.Generic.Queue[string]'
        @('3', '1', 'q', $answer) | ForEach-Object { $answers.Enqueue($_) }
        function Read-Host { param($Prompt) $answers.Dequeue() }
        function Get-Process { param($Name, $ErrorAction) if ($trace.Events -notcontains 'stop') { [pscustomobject]@{ Id = 1 } } }
        function Stop-Process { param($Name, [switch]$Force, $ErrorAction) [void]$trace.Events.Add('stop') }
        function Get-SystemDriveSpace { return $null }
        $isAdmin = $false
        $results = @([pscustomobject]@{ Id = 1; Name = 'Chrome 缓存'; Admin = $false; MB = 0;
            Category = [pscustomobject]@{ Quick = $true; Risk = 'Low'; RequiresServiceStop = $false; Preset = 'Safe';
                Clean = { [void]$trace.Events.Add('clean'); New-CleanupResult -Succeeded 1 -Failed 1 -Messages @('failure-visible') -SkipMessages @('skip1', 'skip2', 'skip3', 'skip4') } } })
        $output = @(& ([scriptblock]::Create($menu)) 6>&1)
        $expected = if ($answer -eq 'y') { 'stop,clean' } else { '' }
        Assert (($trace.Events -join ',') -eq $expected) 'Final confirmation side-effect order incorrect'
        if ($answer -eq 'y') {
            Assert (($output | Out-String) -match 'failure-visible') 'Failure summary omitted real error'
            Assert (($output | Out-String) -notmatch 'skip3') 'Summary did not prioritize errors'
        }
    }
}
Write-Host 'PASS: menu cancellation and confirmed execution order'
