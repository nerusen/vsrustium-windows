[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$targetDir = Join-Path $root 'native\target'
$stageRoot = Join-Path $targetDir 'windows-package'
$stage = Join-Path $stageRoot $Architecture
$dist = Join-Path $targetDir 'dist'
$msiName = "vsrustium-windows-$Architecture.msi"
$msi = Join-Path $dist $msiName
$wxs = Join-Path $PSScriptRoot 'windows\package.wxs'

if ($Architecture -eq 'arm64' -and [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::Arm64) {
    throw 'The ARM64 MSI must be built on a native ARM64 Windows runner.'
}
if ($Architecture -eq 'x64' -and [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
    throw 'The x64 MSI must be built on a native x64 Windows runner.'
}

$cargo = Get-Command cargo -ErrorAction Stop
$bun = Get-Command bun -ErrorAction Stop
$wix = Get-Command wix -ErrorAction Stop
$cargoMetadata = & $cargo.Source metadata --format-version 1 --no-deps --manifest-path (Join-Path $root 'native\Cargo.toml') | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) {
    throw 'cargo metadata failed.'
}
$appPackage = $cargoMetadata.packages | Where-Object { $_.name -eq 'app' } | Select-Object -First 1
if (-not $appPackage -or -not ($appPackage.targets | Where-Object { $_.name -eq 'vsrustium' -and $_.kind -contains 'bin' })) {
    throw 'native/Cargo.toml does not declare the expected vsrustium executable.'
}

$upstream = Get-Content (Join-Path $root 'upstream\package.json') -Raw | ConvertFrom-Json
$product = Get-Content (Join-Path $root 'port\product.json') -Raw | ConvertFrom-Json
$versionParts = [regex]::Match($upstream.version, '^(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)')
if (-not $versionParts.Success) {
    throw "Unsupported upstream version: $($upstream.version)"
}
$productRelease = [int]$product.release
if ($productRelease -lt 0 -or $productRelease -ge 1000) {
    throw "Product release must be between 0 and 999 for the MSI version mapping: $productRelease"
}
$channelOffset = if ($env:PRERELEASE -eq '1') { 0 } else { 1 }
$msiPatch = (([int]$versionParts.Groups['patch'].Value * 1000) + $productRelease) * 2 + $channelOffset
if ($msiPatch -gt 65535) {
    throw "The generated MSI version patch component is out of range: $msiPatch"
}
$msiVersion = "$($versionParts.Groups['major'].Value).$($versionParts.Groups['minor'].Value).$msiPatch"

if (Test-Path -LiteralPath $stage) {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null
$env:OUT = $stage
$env:WINDOWS_ARCH = $Architecture
Push-Location $root
try {
    & $bun.Source run port/tools/package-windows.ts
    if ($LASTEXITCODE -ne 0) {
        throw 'Bundled Windows staging failed.'
    }
}
finally {
    Pop-Location
}

$stagedExe = Join-Path $stage 'vsrustium.exe'
$stagedBun = Join-Path $stage 'bun.exe'
$stagedApp = Join-Path $stage 'resources\app'
$requiredFiles = @(
    $stagedExe,
    $stagedBun,
    (Join-Path $stagedApp 'product.json'),
    (Join-Path $stagedApp 'package.json'),
    (Join-Path $stagedApp 'out-exthost\bootstrap-exthost.js'),
    (Join-Path $stagedApp 'ThirdPartyNotices.txt')
)
foreach ($file in $requiredFiles) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Staging is incomplete; missing $file"
    }
}

if (-not (Test-Path -LiteralPath $dist)) {
    New-Item -ItemType Directory -Path $dist -Force | Out-Null
}
if (Test-Path -LiteralPath $msi) {
    Remove-Item -LiteralPath $msi -Force
}

$wixArgs = @(
    'build',
    $wxs,
    '-arch', $Architecture,
    '-d', "PayloadDir=$stage",
    '-d', "ProductName=$($product.nameLong)",
    '-d', "Manufacturer=VSRustium contributors",
    '-d', "InstallFolderName=$($product.nameLong)",
    '-d', "MsiVersion=$msiVersion",
    '-o', $msi
)
& $wix.Source @wixArgs
if ($LASTEXITCODE -ne 0) {
    throw 'WiX failed to build the MSI.'
}
if (-not (Test-Path -LiteralPath $msi -PathType Leaf)) {
    throw "WiX completed without producing $msi"
}

$verifyDir = Join-Path $env:RUNNER_TEMP "vsrustium-msi-verify-$Architecture"
if (Test-Path -LiteralPath $verifyDir) {
    Remove-Item -LiteralPath $verifyDir -Recurse -Force
}
try {
    $installArgs = "/i `"$msi`" /qn /norestart INSTALLFOLDER=`"$verifyDir`" /l*v `"$env:RUNNER_TEMP\vsrustium-msi-install.log`""
    $install = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $installArgs -Wait -PassThru
    if ($install.ExitCode -notin @(0, 3010)) {
        throw "MSI installation failed with exit code $($install.ExitCode)."
    }

    $installedExe = Join-Path $verifyDir 'vsrustium.exe'
    $installedBun = Join-Path $verifyDir 'bun.exe'
    $installedApp = Join-Path $verifyDir 'resources\app'
    foreach ($file in @(
        $installedExe,
        $installedBun,
        (Join-Path $installedApp 'product.json'),
        (Join-Path $installedApp 'out-exthost\bootstrap-exthost.js'),
        (Join-Path $installedApp 'ThirdPartyNotices.txt'),
        (Join-Path $installedApp 'node_modules\@vscode\codicons\package.json')
    )) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "MSI is missing a required installed file: $file"
        }
    }

    & $installedBun --version
    if ($LASTEXITCODE -ne 0) {
        throw 'The installed bun.exe failed its version smoke test.'
    }
    & $installedExe --version
    if ($LASTEXITCODE -ne 0) {
        throw 'The installed VSRustium executable failed its version smoke test.'
    }

    $uninstallArgs = "/x `"$msi`" /qn /norestart"
    $uninstall = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $uninstallArgs -Wait -PassThru
    if ($uninstall.ExitCode -notin @(0, 3010)) {
        throw "MSI uninstall smoke test failed with exit code $($uninstall.ExitCode)."
    }
}
finally {
    if (Test-Path -LiteralPath $verifyDir) {
        Remove-Item -LiteralPath $verifyDir -Recurse -Force
    }
}

Write-Host "Created and verified $msi"
