param(
    [string]$Python = "python"
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$BackendRoot = Join-Path $ProjectRoot "backend"
$VirtualEnv = Join-Path $BackendRoot ".venv"
$BackendPython = if ($IsWindows -or $env:OS -eq "Windows_NT") {
    Join-Path $VirtualEnv "Scripts\python.exe"
} else {
    Join-Path $VirtualEnv "bin/python"
}

& $Python (Join-Path $PSScriptRoot 'backend_env.py')
if ($LASTEXITCODE -ne 0) { throw 'Unable to sync backend/uv.lock.' }
if ($IsWindows -or $env:OS -eq "Windows_NT") {
    foreach ($name in @('python.exe', 'pythonw.exe')) {
        & (Join-Path $ProjectRoot 'windows\normalise_runtime_integrity.ps1') `
            -Executable (Join-Path $VirtualEnv "Scripts\$name")
    }
}
& $BackendPython -m pytest -q $BackendRoot
if ($LASTEXITCODE -ne 0) { throw 'Backend tests failed.' }

Write-Host "Backend environment ready: $BackendPython"
