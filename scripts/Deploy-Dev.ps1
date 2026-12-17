<#
.SYNOPSIS
  Builds Furminal and deploys it as an unsigned, loose-layout development
  package, then launches it.

.DESCRIPTION
  This is the command-line equivalent of Visual Studio's "Deploy" for the
  packaged app, minus the parts that fail silently. It:

    1. Builds the solution with Visual Studio's MSBuild and produces an MSIX.
    2. Expands the MSIX into out\dev\layout (a stable, git-ignored folder).
    3. Removes any previously installed Furminal package.
    4. Registers the layout (requires Developer Mode; no certificate needed).
    5. Prints the deployed version and launches the app.

  Debug builds are unsigned by design (see Furminal.csproj), so an expired or
  missing signing certificate does not block this workflow.

.PARAMETER Platform
  x64 or ARM64. Defaults to the host architecture.

.PARAMETER Configuration
  Debug (default) or Release.

.PARAMETER NoBuild
  Skip the build and redeploy the most recent package from out\dev\pkg.

.PARAMETER NoLaunch
  Register the package but do not launch it.

.EXAMPLE
  pwsh scripts\Deploy-Dev.ps1
#>
[CmdletBinding()]
param(
  [ValidateSet("x64", "ARM64")]
  [string]$Platform = $(if ($Env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "ARM64" } else { "x64" }),

  [ValidateSet("Debug", "Release")]
  [string]$Configuration = "Debug",

  [switch]$NoBuild,

  [switch]$NoLaunch
)

$ErrorActionPreference = "Stop"

# Configuration
$RepoRoot = Split-Path -Parent $PSScriptRoot
$Solution = Join-Path $RepoRoot "Furminal.sln"
$DevRoot = Join-Path $RepoRoot "out\dev"
$PackageDir = Join-Path $DevRoot "pkg\"
$LayoutDir = Join-Path $DevRoot "layout"
$PackageName = "Furminal"

# Check for Developer Mode, which is required to register unsigned layouts
$appModelUnlock = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -ErrorAction SilentlyContinue
if ($appModelUnlock.AllowDevelopmentWithoutDevLicense -ne 1) {
  Write-Error "Error: Developer Mode is not enabled. Enable it in Settings → System → For developers."
  exit 1
}

if (-not $NoBuild) {
  # Find MSBuild via vswhere
  $vswhere = Get-Command "vswhere" -ErrorAction SilentlyContinue
  if (-not $vswhere) {
    $vswhere = Join-Path ${Env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -Path $vswhere)) {
      Write-Error "Error: 'vswhere' not found. Install it via 'winget install vswhere'."
      exit 1
    }
  }

  $vsInstallPath = & $vswhere -latest -requires Microsoft.Component.MSBuild -property installationPath
  if (-not $vsInstallPath) {
    Write-Error "Error: 'vswhere' did not locate a Visual Studio installation with MSBuild."
    exit 1
  }

  $msbuildBin = Join-Path $vsInstallPath "MSBuild\Current\Bin"
  $msbuild = Join-Path $msbuildBin "$($Env:PROCESSOR_ARCHITECTURE.ToLower())\MSBuild.exe"
  if (-not (Test-Path -Path $msbuild)) {
    $msbuild = Join-Path $msbuildBin "MSBuild.exe"
  }

  # Start from a clean package directory so we never pick up a stale MSIX
  if (Test-Path -Path $PackageDir) {
    Remove-Item -Path $PackageDir -Recurse -Force
  }

  Write-Host "▶ Building $Configuration|$Platform" -ForegroundColor Blue
  & $msbuild $Solution `
    /restore `
    /m `
    /nologo `
    /v:minimal `
    "/p:Configuration=$Configuration" `
    "/p:Platform=$Platform" `
    /p:GenerateAppxPackageOnBuild=true `
    /p:AppxBundle=Never `
    "/p:AppxPackageDir=$PackageDir"

  if ($LASTEXITCODE -ne 0) {
    Write-Error "Error: build failed."
    exit 1
  }
}

# Locate the package
$msix = Get-ChildItem -Path $PackageDir -Recurse -Filter "*.msix" -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -like "*_$($Platform.ToLower())_*" } |
  Sort-Object LastWriteTime -Descending |
  Select-Object -First 1

if (-not $msix) {
  Write-Error "Error: no $Platform MSIX found under '$PackageDir'."
  exit 1
}

Write-Host "✓ $($msix.FullName)" -ForegroundColor Green

# Stop any running instance deployed from the layout so it can be replaced
Get-Process -Name $PackageName -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -and $_.Path.StartsWith($LayoutDir, [System.StringComparison]::OrdinalIgnoreCase) } |
  ForEach-Object {
    Write-Host "■ Stopping running dev instance (PID $($_.Id))" -ForegroundColor Yellow
    Stop-Process -Id $_.Id -Force
  }

# Remove any installed package (dev or otherwise); versions may go backward
Get-AppxPackage -Name $PackageName | ForEach-Object {
  Write-Host "✗ Removing $($_.PackageFullName)" -ForegroundColor DarkRed
  Remove-AppxPackage -Package $_.PackageFullName
}

# Expand the MSIX into the layout directory
if (Test-Path -Path $LayoutDir) {
  Remove-Item -Path $LayoutDir -Recurse -Force
}

$zip = Join-Path $DevRoot "package.zip"
Copy-Item -Path $msix.FullName -Destination $zip -Force
Expand-Archive -Path $zip -DestinationPath $LayoutDir
Remove-Item -Path $zip

# Packaging metadata that must not be present in a loose layout
foreach ($file in @("AppxSignature.p7x", "AppxBlockMap.xml", "[Content_Types].xml")) {
  $path = Join-Path $LayoutDir $file
  if (Test-Path -LiteralPath $path) {
    Remove-Item -LiteralPath $path
  }
}

# Register
$manifestPath = Join-Path $LayoutDir "AppxManifest.xml"
Add-AppxPackage -Register $manifestPath

$package = Get-AppxPackage -Name $PackageName
if (-not $package) {
  Write-Error "Error: registration reported success, but '$PackageName' is not installed."
  exit 1
}

Write-Host "✓ Registered $($package.PackageFullName)" -ForegroundColor Green
Write-Host "  from $($package.InstallLocation)"

# Launch
if (-not $NoLaunch) {
  [xml]$manifest = Get-Content -Path $manifestPath
  $appId = $manifest.Package.Applications.Application.Id
  Write-Host "▶ Launching $($package.PackageFamilyName)!$appId" -ForegroundColor Blue
  Start-Process "shell:AppsFolder\$($package.PackageFamilyName)!$appId"
}
