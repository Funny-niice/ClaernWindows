$ErrorActionPreference = 'Stop'

$scriptPath = (Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..') -Filter '*.ps1' | Select-Object -First 1).FullName
if ([string]::IsNullOrWhiteSpace($scriptPath)) {
    throw 'Cleaner script was not found.'
}

$env:CLEANER_SELF_TEST = '1'
try {
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath
    if ($LASTEXITCODE -ne 0) {
        throw "Self-test process failed with exit code: $LASTEXITCODE"
    }
    if ($output -notcontains 'Quick cleanup v2 self test OK') {
        throw "Quick-cleanup self-test did not pass. Output: $($output -join '; ')"
    }
    Write-Host 'PASS: quick-cleanup self-test'
} finally {
    Remove-Item Env:CLEANER_SELF_TEST -ErrorAction SilentlyContinue
}
