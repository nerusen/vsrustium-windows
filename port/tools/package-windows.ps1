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
$shortRoot = Join-Path ([IO.Path]::GetPathRoot($stage)) 'vsr-pkg'
$shortStage = Join-Path $shortRoot $Architecture

function Remove-ReparsePoint {
    param([string]$Path, [bool]$IsDirectory)

    if ($IsDirectory) {
        [IO.Directory]::Delete($Path, $false)
    }
    else {
        [IO.File]::Delete($Path)
    }
}

function Remove-StagingTree {
    param([string]$Directory)

    if (-not (Test-Path -LiteralPath $Directory)) {
        return
    }
    foreach ($entry in Get-ChildItem -LiteralPath $Directory -Force) {
        $attributes = $entry.Attributes
        $isDirectory = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            Remove-ReparsePoint $entry.FullName $isDirectory
        }
        elseif ($isDirectory) {
            Remove-StagingTree $entry.FullName
        }
        else {
            Remove-Item -LiteralPath $entry.FullName -Force
        }
    }
    [IO.Directory]::Delete($Directory, $false)
}

function Resolve-ReparseTarget {
    param([System.IO.FileSystemInfo]$Entry)

    try {
        $target = $Entry.ResolveLinkTarget($true)
        if ($null -eq $target) {
            return $null
        }
        return [pscustomobject]@{
            Target = $target
            Attributes = [IO.File]::GetAttributes($target.FullName)
        }
    }
    catch {
        Write-Host "Could not resolve or inspect reparse point $($Entry.FullName): $($_.Exception.Message)"
        return $null
    }
}

function Copy-PhysicalFile {
    param([string]$Source, [string]$Destination, [bool]$PreferHardLink)

    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Destination)) | Out-Null
    if ($PreferHardLink) {
        # Materialized pnpm directory aliases get regular file entries without duplicating the staged payload.
        try {
            New-Item -ItemType HardLink -Path $Destination -Target $Source -ErrorAction Stop | Out-Null
            return
        }
        catch {
            Write-Host "Hard-link optimization unavailable for $Source; copying the file instead."
        }
    }
    [IO.File]::Copy($Source, $Destination, $false)
}

function Copy-PhysicalEntry {
    param(
        [System.IO.FileSystemInfo]$Entry,
        [string]$Destination,
        [System.Collections.Generic.HashSet[string]]$ActiveDirectories,
        [string]$StagingRoot
    )

    $attributes = $Entry.Attributes
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
        $resolvedTarget = Resolve-ReparseTarget $Entry
        if ($null -eq $resolvedTarget) {
            $script:removedReparsePoints++
            return
        }
        $target = $resolvedTarget.Target
        $targetAttributes = $resolvedTarget.Attributes
        if ($targetAttributes -band [IO.FileAttributes]::Directory) {
            $targetPath = [IO.Path]::GetFullPath($target.FullName)
            $rootPrefix = [IO.Path]::GetFullPath($StagingRoot).TrimEnd([char]'\') + '\'
            if (-not $targetPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                $script:removedReparsePoints++
                return
            }
            if ($ActiveDirectories.Contains($targetPath)) {
                $script:removedReparsePoints++
                return
            }
            Copy-PhysicalDirectory $targetPath $Destination $ActiveDirectories $StagingRoot
        }
        else {
            Copy-PhysicalFile $target.FullName $Destination $false
        }
    }
    elseif ($attributes -band [IO.FileAttributes]::Directory) {
        Copy-PhysicalDirectory $Entry.FullName $Destination $ActiveDirectories $StagingRoot
    }
    else {
        Copy-PhysicalFile $Entry.FullName $Destination $true
    }
}

function Copy-PhysicalDirectory {
    param(
        [string]$Source,
        [string]$Destination,
        [System.Collections.Generic.HashSet[string]]$ActiveDirectories,
        [string]$StagingRoot
    )

    $sourcePath = [IO.Path]::GetFullPath($Source)
    if (-not $ActiveDirectories.Add($sourcePath)) {
        $script:removedReparsePoints++
        return
    }
    try {
        [IO.Directory]::CreateDirectory($Destination) | Out-Null
        foreach ($entry in Get-ChildItem -LiteralPath $sourcePath -Force) {
            Copy-PhysicalEntry $entry (Join-Path $Destination $entry.Name) $ActiveDirectories $StagingRoot
        }
    }
    finally {
        $null = $ActiveDirectories.Remove($sourcePath)
    }
}

function Materialize-StagingReparsePoints {
    param([string]$Directory, [string]$StagingRoot)

    $rootPrefix = [IO.Path]::GetFullPath($StagingRoot).TrimEnd([char]'\') + '\'
    foreach ($entry in Get-ChildItem -LiteralPath $Directory -Force) {
        $attributes = $entry.Attributes
        $isDirectory = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            $resolvedTarget = Resolve-ReparseTarget $entry
            if ($null -eq $resolvedTarget) {
                Remove-ReparsePoint $entry.FullName $isDirectory
                $script:removedReparsePoints++
                continue
            }
            $target = $resolvedTarget.Target
            $targetAttributes = $resolvedTarget.Attributes
            if ($targetAttributes -band [IO.FileAttributes]::Directory) {
                $targetPath = [IO.Path]::GetFullPath($target.FullName)
                if (-not $targetPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                    Write-Host "Removed directory reparse point outside the app tree: $($entry.FullName)"
                    Remove-ReparsePoint $entry.FullName $true
                    $script:removedReparsePoints++
                    continue
                }
                $entryPath = [IO.Path]::GetFullPath($entry.FullName)
                $targetPrefix = $targetPath.TrimEnd([char]'\') + '\'
                if ($entryPath.Equals($targetPath, [StringComparison]::OrdinalIgnoreCase) -or
                    $entryPath.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                    Write-Host "Removed cyclic directory reparse point: $($entry.FullName)"
                    Remove-ReparsePoint $entry.FullName $true
                    $script:removedReparsePoints++
                    continue
                }

                # Remove the junction but keep pnpm package resolution by materializing its target as a regular tree.
                Remove-ReparsePoint $entry.FullName $true
                $activeDirectories = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                Copy-PhysicalDirectory $targetPath $entry.FullName $activeDirectories $StagingRoot
            }
            else {
                Remove-ReparsePoint $entry.FullName $false
                Copy-PhysicalFile $target.FullName $entry.FullName $false
            }
            $script:materializedReparsePoints++
        }
        elseif ($isDirectory) {
            Materialize-StagingReparsePoints $entry.FullName $StagingRoot
        }
    }
}

function Measure-PhysicalTree {
    param([string]$Directory, [hashtable]$Stats)

    foreach ($entry in Get-ChildItem -LiteralPath $Directory -Force) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Staging still contains a reparse point: $($entry.FullName)"
        }
        $Stats.MaxPathLength = [Math]::Max($Stats.MaxPathLength, $entry.FullName.Length)
        if ($entry.Attributes -band [IO.FileAttributes]::Directory) {
            Measure-PhysicalTree $entry.FullName $Stats
        }
        else {
            $Stats.FileCount++
            $Stats.Bytes += [long]$entry.Length
        }
    }
}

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
    Remove-StagingTree $stage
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

$script:materializedReparsePoints = 0
$script:removedReparsePoints = 0
try {
    if (Test-Path -LiteralPath $shortStage) {
        Remove-StagingTree $shortStage
    }
    New-Item -ItemType Directory -Path $shortRoot -Force | Out-Null
    [IO.Directory]::Move($stage, $shortStage)
    Materialize-StagingReparsePoints (Join-Path $shortStage 'resources\app') (Join-Path $shortStage 'resources\app')
    Write-Host "Materialized $script:materializedReparsePoints reparse points; removed $script:removedReparsePoints unresolved or cyclic links."

    $postSanitizeRequired = @(
        (Join-Path $shortStage 'vsrustium.exe'),
        (Join-Path $shortStage 'bun.exe'),
        (Join-Path $shortStage 'resources\app\product.json'),
        (Join-Path $shortStage 'resources\app\out-exthost\bootstrap-exthost.js'),
        (Join-Path $shortStage 'resources\app\ThirdPartyNotices.txt'),
        (Join-Path $shortStage 'resources\app\node_modules\@vscode\codicons\package.json')
    )
    foreach ($file in $postSanitizeRequired) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Sanitized staging is incomplete; missing $file"
        }
    }
    $appIconPath = Join-Path $shortStage 'vsrustium.exe'

    $stats = @{ FileCount = 0; Bytes = [long]0; MaxPathLength = $shortStage.Length }
    Measure-PhysicalTree $shortStage $stats
    $sizeMb = [Math]::Round($stats.Bytes / 1MB, 1)
    Write-Host ("WiX payload: {0:N0} files, {1:N1} MB; longest path {2} characters." -f $stats.FileCount, $sizeMb, $stats.MaxPathLength)
    if ($stats.MaxPathLength -ge 260) {
        throw "WiX staging still exceeds MAX_PATH: $($stats.MaxPathLength) characters."
    }

    $wixArgs = @(
        'build',
        $wxs,
        '-arch', $Architecture,
        '-d', "PayloadDir=$shortStage",
        '-d', "AppIconPath=$appIconPath",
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
}
finally {
    Remove-StagingTree $shortStage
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
    $desktopShortcut = Join-Path $env:PUBLIC "Desktop\$($product.nameLong).lnk"
    if (-not (Test-Path -LiteralPath $desktopShortcut -PathType Leaf)) {
        throw "MSI did not create its Desktop shortcut: $desktopShortcut"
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
