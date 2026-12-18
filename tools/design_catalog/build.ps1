# Builds the design catalog: every screen of the app as PNG, the HTML
# gallery, the note for the designer, and a zip of it all.
#   powershell -File tools\design_catalog\build.ps1
#   powershell -File tools\design_catalog\build.ps1 -Only "phone-dark-settings"
# See tools/design_catalog/README.md.
param(
    # Output folder; outside the repository by default.
    [string]$Out = "",
    # Comma-separated parts of file names: re-render only those shots.
    [string]$Only = ""
)
$ErrorActionPreference = 'Stop'

# Zip with forward slashes (Compress-Archive of Windows PowerShell 5.1
# writes backslashes, which phones and macOS unpack as file names).
function New-Zip([string]$dir, [string]$zip) {
    & "$env:SystemRoot\System32\tar.exe" -a -c -f $zip -C $dir *
    if ($LASTEXITCODE -ne 0) { throw "tar failed ($LASTEXITCODE)" }
}

$repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$date = Get-Date -Format 'yyyy-MM-dd'
if ($Out -eq "") { $Out = Join-Path $env:LOCALAPPDATA "mnemos-dev\design-catalog\$date" }
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = (Resolve-Path $Out).Path
if ($Out.StartsWith($repo, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The catalog must not be written inside the repository: $Out"
}

# A full run starts from a clean folder of screens (live shots stay).
$screens = Join-Path $Out 'screens'
if ($Only -eq "" -and (Test-Path $screens)) { Remove-Item -Recurse -Force $screens }

$flutter = if ($env:FLUTTER_ROOT) { Join-Path $env:FLUTTER_ROOT 'bin\flutter.bat' } else { 'flutter' }
$env:MNEMOS_DESIGN_CATALOG = $Out
$env:MNEMOS_DESIGN_CATALOG_ONLY = $Only
$env:MNEMOS_DESIGN_CATALOG_DATE = $date
Push-Location (Join-Path $repo 'app')
try {
    & $flutter test test/design_catalog/design_catalog_test.dart --reporter compact
    if ($LASTEXITCODE -ne 0) { throw "flutter test failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
    Remove-Item Env:MNEMOS_DESIGN_CATALOG, Env:MNEMOS_DESIGN_CATALOG_ONLY, Env:MNEMOS_DESIGN_CATALOG_DATE -ErrorAction SilentlyContinue
}

Copy-Item (Join-Path $PSScriptRoot 'DESIGNER_NOTES.md') (Join-Path $Out 'README.md') -Force

$zip = Join-Path (Split-Path $Out) "mnemos-design-catalog-$(Split-Path $Out -Leaf).zip"
if (Test-Path $zip) { Remove-Item -Force $zip }
New-Zip $Out $zip
# The light version, to send to a phone: index-lite.html and its files.
$liteDir = Join-Path ([IO.Path]::GetTempPath()) "mnemos-design-catalog-lite"
if (Test-Path $liteDir) { Remove-Item -Recurse -Force $liteDir }
New-Item -ItemType Directory -Force $liteDir | Out-Null
Copy-Item (Join-Path $Out 'index-lite.html') (Join-Path $liteDir 'index.html')
Copy-Item (Join-Path $Out 'README.md') $liteDir
foreach ($f in Get-Content (Join-Path $Out 'lite-files.txt')) {
    $dest = Join-Path $liteDir $f
    New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
    Copy-Item (Join-Path $Out $f) $dest
}
$liteZip = Join-Path (Split-Path $Out) "mnemos-design-catalog-$(Split-Path $Out -Leaf)-lite.zip"
if (Test-Path $liteZip) { Remove-Item -Force $liteZip }
New-Zip $liteDir $liteZip
Remove-Item -Recurse -Force $liteDir
$count = (Get-ChildItem $screens -Filter *.png).Count
Write-Output "Catalog: $Out ($count shots)"
Write-Output "Gallery: $(Join-Path $Out 'index.html')"
Write-Output "Zip:     $zip ($([math]::Round((Get-Item $zip).Length / 1MB)) MB)"
Write-Output "Lite:    $liteZip ($([math]::Round((Get-Item $liteZip).Length / 1MB)) MB)"
