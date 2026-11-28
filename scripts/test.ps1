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
try {
    Write-Host "=========================================================="
    Write-Host "Unwind Headless Test Runner"
    Write-Host "Repository: $RepoRoot"
    Write-Host "Isolated State: $env:XDG_STATE_HOME"
    Write-Host "=========================================================="

    $TestFiles = git -c core.fsmonitor=false ls-files --cached --others --exclude-standard 'tests/*_spec.lua' 'tests/**/*_spec.lua' | Sort-Object -Unique

    foreach ($testFile in $TestFiles) {
        if ([string]::IsNullOrWhiteSpace($testFile)) {
            continue
        }
        $Total++
        $luaPath = $testFile -replace '\\', '/'
        Write-Host ""
        Write-Host "--- Running: $testFile ---"

        $ErrorActionPreference = "Continue"
        & nvim --headless -u NONE -i NONE -n -c "set rtp+=." -c "lua local ok, err = pcall(dofile, '$luaPath'); if not ok then print('ERROR: ' .. tostring(err)); vim.cmd('cquit 1') else vim.cmd('qa!') end"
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

    if ($Failed -ne 0) {
        exit 1
    }
    exit 0
} finally {
    Pop-Location
    Remove-Item -Recurse -Force $TempIsolatedDir -ErrorAction SilentlyContinue
}
