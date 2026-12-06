# scripts/test.ps1 - Headless test runner for Windows PowerShell executing in an isolated environment
$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ScriptDir "..")).Path

$TempIsolatedDir = Join-Path ([System.IO.Path]::GetTempPath()) ("unwind_runner_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
$env:XDG_STATE_HOME = Join-Path $TempIsolatedDir "state"
$env:XDG_DATA_HOME = Join-Path $TempIsolatedDir "data"
$env:XDG_CONFIG_HOME = Join-Path $TempIsolatedDir "config"
$env:XDG_CACHE_HOME = Join-Path $TempIsolatedDir "cache"
$env:NVIM_LOG_FILE = Join-Path $TempIsolatedDir "nvim.log"

New-Item -ItemType Directory -Force -Path $env:XDG_STATE_HOME, $env:XDG_DATA_HOME, $env:XDG_CONFIG_HOME, $env:XDG_CACHE_HOME | Out-Null

$Failed = 0
$Total = 0
$Passed = 0

Push-Location $RepoRoot
$PreviousCommandCase = $env:UNWIND_COMMAND_CASE
try {
    $env:UNWIND_COMMAND_CASE = $null
    Write-Host "=========================================================="
    Write-Host "Unwind Headless Test Runner"
    Write-Host "Repository: $RepoRoot"
    Write-Host "Isolated State: $env:XDG_STATE_HOME"
    Write-Host "=========================================================="

    $TestFiles = git -c core.fsmonitor=false ls-files --cached --others --exclude-standard 'tests/*_spec.lua' 'tests/**/*_spec.lua' | Sort-Object -Unique
    if ($LASTEXITCODE -ne 0) {
        throw "Could not discover test suites."
    }

    foreach ($testFile in $TestFiles) {
        if ([string]::IsNullOrWhiteSpace($testFile)) {
            continue
        }
        $Total++
        Write-Host ""
        Write-Host "--- Running: $testFile ---"

        $ErrorActionPreference = "Continue"
        & nvim --headless -u NONE -i NONE -n --cmd 'set runtimepath^=.' -l scripts/run-spec.lua $testFile
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = "Stop"

        if ($exitCode -eq 0) {
            Write-Host "PASS: $testFile"
            $Passed++
        } else {
            Write-Host "FAIL: $testFile" -ForegroundColor Red
            $Failed++
        }
    }

    Write-Host ""
    Write-Host "=========================================================="
    Write-Host "Summary: $Passed/$Total suites passed ($Failed failed)"
    Write-Host "=========================================================="

    if ($Total -eq 0 -or $Failed -ne 0) {
        exit 1
    }
    exit 0
} finally {
    $env:UNWIND_COMMAND_CASE = $PreviousCommandCase
    Pop-Location
    Remove-Item -Recurse -Force $TempIsolatedDir -ErrorAction SilentlyContinue
}
