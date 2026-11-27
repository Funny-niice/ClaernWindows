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
        Assert ($result.Bytes -eq 3 -and $result.Succeeded -eq 1 -and $result.Failed -gt 0) 'Partial deletion statistics incorrect'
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
    $result = Remove-DirectoryContents -Paths @($cache)
    Assert ($result.Failed -gt 0 -and (Test-Path -LiteralPath $outside)) 'Junction was not refused'
    $refused = $false
    try { Assert-SafeCleanupPath -Path (Join-Path $link 'keep.txt') } catch { $refused = $true }
    Assert $refused 'Linked ancestor accepted'
    [IO.Directory]::Delete($link)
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
        function Get-Process { param($Name, $ErrorAction) [pscustomobject]@{ Id = 1 } }
        function Stop-Process { param($Name, [switch]$Force, $ErrorAction) [void]$trace.Events.Add('stop') }
        function Get-SystemDriveSpace { return $null }
        $isAdmin = $false
        $results = @([pscustomobject]@{ Id = 1; Name = 'Chrome 缓存'; Admin = $false; MB = 0;
            Category = [pscustomobject]@{ Quick = $true; Risk = 'Low'; RequiresServiceStop = $false; Preset = 'Safe';
                Clean = { [void]$trace.Events.Add('clean'); New-CleanupResult -Succeeded 1 } } })
        & ([scriptblock]::Create($menu))
        $expected = if ($answer -eq 'y') { 'stop,clean' } else { '' }
        Assert (($trace.Events -join ',') -eq $expected) 'Final confirmation side-effect order incorrect'
    }
}
Write-Host 'PASS: menu cancellation and confirmed execution order'
