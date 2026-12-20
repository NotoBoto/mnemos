# Squash-merges a pull request by plan/README.md, step 7, and nothing else.
# Checks: PR open, not a draft, base main, required checks, "PR rules" and "Changes" green.
# Message: "<title> (#N)" and the PR's "## Summary" section, attribution trailers removed.
# Review is NOT checked here: the session merges only after its review is done.
# Usage: powershell -File tools\merge.ps1 <PR number>
param([Parameter(Mandatory = $true)][int]$Number)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8
$attribution = '(?i)co-?authored[- ]by|anthropic|generated with|claude code|(^|[^./a-z_-])claude([^/a-z.]|[.]([^a-z]|$)|$)'

function Stop-Merge([string]$Message) {
  Write-Host "merge: $Message" -ForegroundColor Red
  exit 1
}

$pr = gh pr view $Number --json state,isDraft,headRefOid,title,body,baseRefName | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $pr) { Stop-Merge "gh pr view $Number failed" }
if ($pr.state -ne 'OPEN') { Stop-Merge "PR #$Number is $($pr.state)" }
if ($pr.isDraft) { Stop-Merge "PR #$Number is a draft" }
if ($pr.baseRefName -ne 'main') { Stop-Merge "PR #$Number targets $($pr.baseRefName), not main" }

gh pr checks $Number --required | Out-Host
if ($LASTEXITCODE -ne 0) { Stop-Merge 'required checks are not all green (exit 8 = still running)' }
# "Changes" decides which CI jobs are skipped (a skipped required check counts as passed),
# so it must have passed itself: a run cancelled during it leaves everything skipped.
$checks = gh pr checks $Number --json name,bucket | ConvertFrom-Json
foreach ($name in 'PR rules', 'Changes') {
  $found = @($checks | Where-Object { $_.name -eq $name })
  if ($found.Count -eq 0 -or ($found | Where-Object { $_.bucket -ne 'pass' })) {
    Stop-Merge "'$name' check is missing or not green"
  }
}

$summary = ''
if ($pr.body -match '(?ms)^##+\s*Summary\s*\r?\n(.*?)(?=^##\s|\z)') { $summary = $Matches[1].Trim() }
if (-not $summary) { Stop-Merge "PR #$Number has an empty '## Summary' section" }
$summary = (($summary -split '\r?\n') | Where-Object { $_ -notmatch '(?i)^\s*co-authored-by:' }) -join "`n"
$subject = "$($pr.title) (#$Number)"
if ($subject -match $attribution -or $summary -match $attribution) {
  Stop-Merge 'title or Summary mentions Claude (CLAUDE.md): fix the PR description first'
}

$bodyFile = Join-Path ([IO.Path]::GetTempPath()) "mnemos-merge-$Number.txt"
[IO.File]::WriteAllText($bodyFile, $summary + "`n", (New-Object Text.UTF8Encoding $false))
try {
  gh pr merge $Number --squash --match-head-commit $pr.headRefOid --subject ($subject -replace '(\\*)"', '$1$1\"') --body-file $bodyFile
  if ($LASTEXITCODE -ne 0) { Stop-Merge 'gh pr merge failed (head changed or merge blocked)' }
} finally {
  Remove-Item $bodyFile -ErrorAction SilentlyContinue
}
Write-Host "merge: PR #$Number merged; the repository setting deletes the branch. Next: step 8 (tools\cleanup.ps1)." -ForegroundColor Green
