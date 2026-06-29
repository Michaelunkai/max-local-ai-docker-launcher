$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$script = Join-Path $root 'Start-MaxLocalAI.ps1'
$cmd = Join-Path $root 'Start-MaxLocalAI.cmd'

if (-not (Test-Path -LiteralPath $script)) {
    throw "Missing script: $script"
}

if (-not (Test-Path -LiteralPath $cmd)) {
    throw "Missing launcher: $cmd"
}

$errors = $null
[System.Management.Automation.PSParser]::Tokenize((Get-Content -Raw -LiteralPath $script), [ref]$errors) | Out-Null
if ($errors) {
    $errors | Format-List * | Out-String | Write-Error
    throw 'PowerShell parser check failed.'
}

$output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -DryRun -NoBrowser 2>&1
if ($LASTEXITCODE -ne 0) {
    $output | Out-String | Write-Error
    throw "Dry run failed with exit code $LASTEXITCODE"
}

$text = $output | Out-String
foreach ($required in @('Selected model:', 'gpt-oss:20b', '--gpus=all', 'ghcr.io/open-webui/open-webui:ollama')) {
    if ($text -notlike "*$required*") {
        throw "Dry run output did not include required text: $required"
    }
}

Write-Host 'Test-MaxLocalAI: OK' -ForegroundColor Green
