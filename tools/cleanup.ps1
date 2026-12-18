# Step 8, item 3 of plan/README.md: may this worktree be removed?
# Run inside the worktree. Checks: not the main folder, clean status, the branch's PR
# merged, no commits beyond the merged PR head. Deletes nothing: prints the commands
# (a running session cannot remove the folder it works in).
# Usage: powershell -File tools\cleanup.ps1
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Stop-Cleanup([string]$Message) {
  Write-Host "cleanup: keep the worktree: $Message" -ForegroundColor Yellow
  exit 1
}

$top = (git rev-parse --show-toplevel).Trim()
$branch = (git rev-parse --abbrev-ref HEAD).Trim()
$mainDir = ((git worktree list --porcelain | Select-Object -First 1) -replace '^worktree ', '').Trim()
if ($top -eq $mainDir) { Stop-Cleanup 'this is the main folder' }
if (git status --porcelain) { Stop-Cleanup 'uncommitted changes (git status)' }

$pr = gh pr list --head $branch --state all --json number,state,headRefOid | ConvertFrom-Json | Select-Object -First 1
if (-not $pr) { Stop-Cleanup "no pull request for branch $branch" }
if ($pr.state -ne 'MERGED') { Stop-Cleanup "PR #$($pr.number) is $($pr.state)" }
$head = (git rev-parse HEAD).Trim()
if ($head -ne $pr.headRefOid) {
  $known = $true
  try { git cat-file -e "$($pr.headRefOid)^{commit}" 2>$null; if ($LASTEXITCODE -ne 0) { $known = $false } } catch { $known = $false }
  if (-not $known) { Stop-Cleanup "HEAD differs from the merged PR head and that commit is not here" }
  $extra = git rev-list --count "$($pr.headRefOid)..HEAD"
  if ([int]$extra -gt 0) { Stop-Cleanup "$extra commit(s) after the merged PR head" }
}

Write-Host "cleanup: PR #$($pr.number) merged, nothing unsaved." -ForegroundColor Green
if ($top -match '[\\/]\.claude[\\/]worktrees[\\/]') {
  Write-Host 'This worktree belongs to the app: archiving the session removes it.'
} else {
  Write-Host 'From another folder:'
  Write-Host "  git -C `"$mainDir`" worktree remove `"$top`""
  Write-Host "  git -C `"$mainDir`" branch -D $branch"
}
Write-Host "  git -C `"$mainDir`" pull --ff-only"
