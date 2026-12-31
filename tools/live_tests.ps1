# Live tests in Telegram (docs/LIVE_TESTS.md), one command, run by hand:
#
#   powershell -File tools/live_tests.ps1 -Account "<label>" -Production
#   powershell -File tools/live_tests.ps1 -Account "<label>" [-SecondAccount "<label>"] [-MirrorAccount "<label>"]
#
# Live checks run on Telegram's test servers ("test_dc" list of test_accounts.json;
# owner's decision 15.12.2026). -Production: a test account of the user on the
# normal servers ("production" list), only by a separate decision of the user;
# then only live_test.dart runs: it creates one channel and deletes it. The mirror
# test (two channels, the mirror deleted by hand afterwards) is test-server only.
# So is live_public_test.dart: it logs a second session of -Account in by QR
# (no code typed; the account must have no cloud password), creates one channel
# and deletes it, logs the second session out and deletes its folder.
# live_container_test.dart (test servers only) uploads and downloads a container
# of 32 MiB in a channel of its own and deletes the channel.
# -SecondAccount: live_rights_test.dart runs too (test servers only): the second
# account creates two channels, takes the rights of -Account away, removes it,
# deletes both channels; neither account is logged out. Not the same as
# -MirrorAccount, whose test logs its account out.
#
# Never logs in and never asks for a code: the accounts must be logged in
# before (`mnemos login`, the user types the code). Refuses to run in CI,
# accounts not in the chosen list, accounts whose user_id is 0 or listed in
# never_user_ids (the user's main account), and accounts without a TDLib
# session (INVARIANTS.md #22). Prints no phone number.
param(
    [Parameter(Mandatory = $true)][string]$Account,
    [string]$MirrorAccount = '',
    [string]$SecondAccount = '',
    [switch]$Production
)
$ErrorActionPreference = 'Stop'

function Stop-Live([string]$why) {
    Write-Host "live tests not run: $why"
    exit 2
}

if ($env:CI -or $env:GITHUB_ACTIONS) { Stop-Live 'live tests run by hand only, never in CI' }
if (-not $env:MNEMOS_SECRETS) { Stop-Live 'MNEMOS_SECRETS is not set' }
$accountsFile = Join-Path $env:MNEMOS_SECRETS 'test_accounts.json'
if (-not (Test-Path $accountsFile)) { Stop-Live 'no test_accounts.json in MNEMOS_SECRETS' }
if (-not (Test-Path (Join-Path $env:MNEMOS_SECRETS 'telegram.json'))) {
    Stop-Live 'no telegram.json in MNEMOS_SECRETS'
}
$whitelist = Get-Content -Raw -Encoding UTF8 $accountsFile | ConvertFrom-Json
$listName = if ($Production) { 'production' } else { 'test_dc' }
$list = @($whitelist.$listName)
$never = @($whitelist.never_user_ids | Where-Object { $_ })
if ($Production -and $never.Count -eq 0) {
    Stop-Live 'never_user_ids is empty: write the id of your main account there first'
}
if ($Production -and $MirrorAccount) {
    Stop-Live 'the mirror test is for test-server accounts only (docs/LIVE_TESTS.md, section 4)'
}

# Same as DevAccount.slug in packages/mnemos_tdlib/lib/src/backend/tdlib_session.dart.
function Get-Slug([string]$label) {
    $s = ($label.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $s) { $s = 'account' }
    $prefix = if ($Production) { 'prod' } else { 'test' }
    return "$prefix-$s"
}

function Assert-Account([string]$label) {
    $a = $list | Where-Object { $_.label -eq $label }
    if (-not $a) { Stop-Live "'$label' is not in the $listName list" }
    if (-not $a.user_id -or $a.user_id -eq 0) {
        Stop-Live "'$label' has user_id 0: log in first (mnemos login), then write the id"
    }
    if ($never -contains $a.user_id) { Stop-Live "'$label' is listed in never_user_ids" }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME '.local/share' }
    $session = Join-Path $base (Join-Path 'mnemos-dev/tdlib-data' (Get-Slug $label))
    if (-not (Test-Path (Join-Path $session 'db'))) {
        Stop-Live "'$label' has no TDLib session: log in first (mnemos login)"
    }
}

Assert-Account $Account
if ($MirrorAccount) { Assert-Account $MirrorAccount }
if ($Production -and $SecondAccount) {
    Stop-Live 'the rights test is for test-server accounts only (docs/LIVE_TESTS.md, section 1)'
}
if ($SecondAccount) {
    if ($SecondAccount -eq $Account) { Stop-Live '-SecondAccount must be another account' }
    Assert-Account $SecondAccount
}

$repo = Split-Path -Parent $PSScriptRoot
if (-not $env:MNEMOS_TDJSON) {
    # Where tools/fetch_tdlib.sh windows puts it.
    $dll = Join-Path $repo 'packages/mnemos_tdlib/windows/bin/tdjson.dll'
    if (-not (Test-Path $dll)) { Stop-Live 'MNEMOS_TDJSON is not set and no tdjson.dll (tools/fetch_tdlib.sh windows)' }
    $env:MNEMOS_TDJSON = $dll
}
$env:MNEMOS_LIVE_ACCOUNT = $Account
$env:MNEMOS_LIVE_MIRROR_ACCOUNT = $MirrorAccount
$env:MNEMOS_LIVE_SECOND_ACCOUNT = $SecondAccount
$env:MNEMOS_LIVE_PRODUCTION = if ($Production) { '1' } else { '' }

if ($Production) {
    Write-Host 'Live run on the normal servers: one channel, deleted at the end.'
    Write-Host 'Do not run it while the long checks of stage 1a are running.'
}

Push-Location (Join-Path $repo 'packages/mnemos_tdlib')
try {
    if ($Production) {
        flutter test --tags live --concurrency=1 test/backend/live_test.dart
    } else {
        flutter test --tags live --concurrency=1 test/backend
    }
    exit $LASTEXITCODE
} finally {
    Pop-Location
}
