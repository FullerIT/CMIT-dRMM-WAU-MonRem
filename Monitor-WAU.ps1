<#
Monitor-WAU.ps1
pellis@cmitsolutions.com
2026.01.30.001

Exit 0 = OK
Exit 1 = Needs remediation

#>
# Detect-WAU.ps1
# Exit 0 => Healthy
# Exit 1 => Missing / Not configured

$ErrorActionPreference = "SilentlyContinue"

$wauDir     = Join-Path $env:ProgramFiles "Winget-AutoUpdate"
$wauMain    = Join-Path $wauDir "Winget-AutoUpdate.ps1"
$allowFile  = Join-Path $wauDir "included_apps.txt"

if (-not (Test-Path $wauDir)) {
  Write-Output "WAU not installed (missing $wauDir)"
  exit 1
}

if (-not (Test-Path $wauMain)) {
  Write-Output "WAU dir exists but missing core script: $wauMain"
  exit 1
}

if (-not (Test-Path $allowFile)) {
  Write-Output "WAU installed but allowlist missing: $allowFile"
  exit 1
}

try {
  $count = (Get-Content $allowFile | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith("#") }).Count
  if ($count -lt 1) {
    Write-Output "Allowlist exists but is empty."
    exit 1
  }
} catch {
  Write-Output "Allowlist read failed."
  exit 1
}

Write-Output "WAU present + allowlist OK."
exit 0