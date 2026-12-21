param(
    [switch]$Mcp,
    [switch]$ReadOnlyMcp,
    [switch]$InitializeOnly,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
$packageRoot = $PSScriptRoot
Set-Location -LiteralPath $packageRoot
. (Join-Path $packageRoot 'Set-Goblin-Eye-Storage.ps1')
$env:PYTHONPATH = Join-Path $packageRoot 'src'
$env:PYTHONUNBUFFERED = '1'
# The ZIP bundles its own interpreter, so a player never installs Python. A source
# checkout without the vendored tree falls back to an accessible system Python.
$bundledPython = Join-Path $packageRoot 'python\python.exe'

function Find-SystemPython {
    # Check candidates rather than accepting the Windows Store execution alias.
    foreach ($candidate in @('py', 'python', 'python3')) {
        $command = Get-Command $candidate -ErrorAction SilentlyContinue
        if (-not $command) { continue }
        $prefix = @()
        if ($candidate -eq 'py') { $prefix = @('-3') }
        try {
            $probe = & $command.Source @prefix -c 'import sys; print(sys.executable) if sys.version_info >= (3, 10) else sys.exit(1)' 2>$null
            if ($LASTEXITCODE -eq 0 -and $probe -and (Test-Path -LiteralPath ([string]$probe))) {
                return [string]$probe
            }
        } catch { continue }
    }
    return $null
}

if (Test-Path -LiteralPath $bundledPython) {
    $pythonPath = $bundledPython
} else {
    $pythonPath = Find-SystemPython
    if (-not $pythonPath) {
        throw 'No Python runtime was found. Extract the complete Goblin Eye ZIP so the bundled python folder is present, or install Python 3.10 or newer.'
    }
    Write-Host 'Bundled runtime not found; using the Python already installed on this computer.'
}

& $pythonPath -c 'import sys, sqlite3; sys.exit(0 if sys.version_info >= (3, 10) else 1)'
if ($LASTEXITCODE -ne 0) { throw 'Goblin Eye requires Python 3.10 or newer.' }

if ($Mcp -or $ReadOnlyMcp) {
    # Stdio belongs to MCP. Do not emit setup messages or initialize a DB here.
    $mode = 'companion-mcp'
    if ($ReadOnlyMcp) { $mode = 'mcp' }
    & $pythonPath -m goblin_eye $mode
    exit $LASTEXITCODE
}

if (-not (Test-Path -LiteralPath 'config.json')) {
    Copy-Item -LiteralPath 'config.example.json' -Destination 'config.json'
}
if ($InitializeOnly) {
    & $pythonPath -m goblin_eye init
    exit $LASTEXITCODE
}

# The server takes ownership before migration and opens the browser only
# after binding. A replaced server exits successfully so its CMD window closes.
$dashboardArgs = @('serve', '--initialize')
if (-not $NoBrowser) { $dashboardArgs += '--open-browser' }
& $pythonPath -m goblin_eye @dashboardArgs
exit $LASTEXITCODE
