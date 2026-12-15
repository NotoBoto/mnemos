# Live tests on Telegram's test servers (docs/LIVE_TESTS.md), one command:
#
#   powershell -File tools/live_tests.ps1 -Account "<label>" [-MirrorAccount "<label>"]
#
# Never logs in and never asks for a code: the accounts must be logged in
# before (`mnemos login`, the user types the code). Refuses accounts that
# are not in the test_dc list of %MNEMOS_SECRETS%\test_accounts.json or
# whose user_id is still 0 (INVARIANTS.md #22). Prints no phone number.
param(
    [Parameter(Mandatory = $true)][string]$Account,
    [string]$MirrorAccount = ''
)
$ErrorActionPreference = 'Stop'

function Stop-Live([string]$why) {
    Write-Host "live tests not run: $why"
    exit 2
}

if (-not $env:MNEMOS_SECRETS) { Stop-Live 'MNEMOS_SECRETS is not set' }
$accountsFile = Join-Path $env:MNEMOS_SECRETS 'test_accounts.json'
if (-not (Test-Path $accountsFile)) { Stop-Live 'no test_accounts.json in MNEMOS_SECRETS' }
if (-not (Test-Path (Join-Path $env:MNEMOS_SECRETS 'telegram.json'))) {
    Stop-Live 'no telegram.json in MNEMOS_SECRETS'
}
$testDc = @((Get-Content -Raw -Encoding UTF8 $accountsFile | ConvertFrom-Json).test_dc)

function Get-Slug([string]$label) {
    $s = ($label.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $s) { $s = 'account' }
    return "test-$s"
}

function Assert-Account([string]$label) {
    $a = $testDc | Where-Object { $_.label -eq $label }
    if (-not $a) { Stop-Live "'$label' is not in the test_dc list" }
    if (-not $a.user_id -or $a.user_id -eq 0) {
        Stop-Live "'$label' has user_id 0: log in first (mnemos login), then write the id"
    }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME '.local/share' }
    $session = Join-Path $base (Join-Path 'mnemos-dev/tdlib-data' (Get-Slug $label))
    if (-not (Test-Path (Join-Path $session 'db'))) {
        Stop-Live "'$label' has no TDLib session: log in first (mnemos login)"
    }
}

Assert-Account $Account
if ($MirrorAccount) { Assert-Account $MirrorAccount }

$repo = Split-Path -Parent $PSScriptRoot
if (-not $env:MNEMOS_TDJSON) {
    $dll = Join-Path $repo 'packages/mnemos_tdlib/windows/lib/tdjson.dll'
    if (-not (Test-Path $dll)) { Stop-Live 'MNEMOS_TDJSON is not set and no tdjson.dll (tools/fetch_tdlib.sh)' }
    $env:MNEMOS_TDJSON = $dll
}
$env:MNEMOS_LIVE_ACCOUNT = $Account
$env:MNEMOS_LIVE_MIRROR_ACCOUNT = $MirrorAccount

Push-Location (Join-Path $repo 'packages/mnemos_tdlib')
try {
    flutter test --tags live --concurrency=1 test/backend
    exit $LASTEXITCODE
} finally {
    Pop-Location
}
