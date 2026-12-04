#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Downloads the azurecustom repo and runs installers from directories
    listed in C:\temp\aib-install-config.json, then runs any common scripts.
#>

$ErrorActionPreference = 'Stop'
$Destination = "C:\ProgramData\SDL\scripts\image-apps"
$TempPath = "C:\Temp\SoftwareInstall"
$RepoZipUrl = "https://github.com/isg187/image-apps/archive/refs/heads/main.zip"
$InstallDir = Join-Path $Destination "install"
$LogDir = Join-Path $Destination "logs"
$ConfigPath = "C:\temp\aib-install-config.json"

function Write-Log {
    param(
        [Parameter(Position = 0)]
        [AllowEmptyString()]
        [string]$Message = '',
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS', 'DEBUG')]
        [string]$Level = 'INFO'
    )

    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    if ([string]::IsNullOrEmpty($Message)) {
        $entry = ''
    }
    else {
        $entry = "[$ts] [$Level] $Message"
    }

    switch ($Level) {
        'ERROR' { Write-Host $entry -ForegroundColor Red }
        'WARN' { Write-Host $entry -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $entry -ForegroundColor Green }
        default { Write-Host $entry }
    }

    if ($script:LogPath) {
        try {
            $dir = Split-Path $script:LogPath -Parent
            if ($dir -and -not (Test-Path $dir)) {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
            }
            Add-Content -Path $script:LogPath -Value $entry -ErrorAction SilentlyContinue
        }
        catch { }
    }
}
# Before extracting, clear the destination
if (Test-Path $Destination) {
    Remove-Item $Destination -Recurse -Force
}
try {
    if (Test-Path $TempPath) {
        Remove-Item -Path $TempPath -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $TempPath -Force | Out-Null
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

    $script:LogPath = Join-Path $LogDir ("Bootstrap-And-Install_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

    Write-Log "===== Bootstrap And Install (Master) ====="
    Write-Log "Destination : $Destination"
    Write-Log "InstallDir  : $InstallDir"
    Write-Log "TempPath    : $TempPath"
    Write-Log "Zip URL     : $RepoZipUrl"
    Write-Log "Config      : $ConfigPath"
    Write-Log "Log         : $script:LogPath"

    # Download repo zip
    $zipPath = Join-Path $TempPath "azurecustom.zip"
    Write-Log "Downloading repository zip..."
    Invoke-WebRequest -Uri $RepoZipUrl -OutFile $zipPath -UseBasicParsing

    if (-not (Test-Path $zipPath) -or (Get-Item $zipPath).Length -lt 1KB) {
        throw "Download failed or zip file is empty."
    }
    Write-Log "Download complete ($([math]::Round((Get-Item $zipPath).Length / 1KB, 1)) KB)" -Level SUCCESS

    # Extract
    Write-Log "Extracting zip to $Destination ..."
    Expand-Archive -Path $zipPath -DestinationPath $Destination -Force

    # Flatten root folder
    $rootFolder = Get-ChildItem -Path $Destination -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like "azurecustom-*" -or $_.Name -like "*-main" -or $_.Name -like "*-master" } |
    Select-Object -First 1

    if (-not $rootFolder) {
        $dirs = @(Get-ChildItem -Path $Destination -Directory -ErrorAction SilentlyContinue)
        if ($dirs.Count -eq 1 -and (Test-Path (Join-Path $dirs[0].FullName "install"))) {
            $rootFolder = $dirs[0]
        }
    }

    if ($rootFolder) {
        Write-Log "Flattening extracted folder: $($rootFolder.Name)"
        Get-ChildItem -Path $rootFolder.FullName -Force | Move-Item -Destination $Destination -Force
        Remove-Item -Path $rootFolder.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) {
        throw "Install directory missing: $InstallDir"
    }

    # Read config
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Config not found: $ConfigPath"
    }
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    $installDirs = @($config.installDirs)

    if ($installDirs.Count -eq 0) {
        throw "No installDirs listed in config."
    }

    Write-Log "Install directories from config: $($installDirs -join ', ')"

    # Collect scripts from requested directories only
    $installerScripts = @()
    foreach ($dirName in $installDirs) {
        $dirPath = Join-Path $InstallDir $dirName
        if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) {
            Write-Log "Directory not found, skipping: $dirPath" -Level WARN
            continue
        }

        $scripts = @(
            Get-ChildItem -Path $dirPath -Filter "install-*.ps1" -File -ErrorAction SilentlyContinue |
            Sort-Object Name
        )
        Write-Log "Found $($scripts.Count) script(s) in $dirName"
        $installerScripts += $scripts
    }

    if ($installerScripts.Count -eq 0) {
        throw "No install-*.ps1 files found in the requested directories."
    }

    Write-Log "Total installer script(s) to run: $($installerScripts.Count)"
    $installerScripts | ForEach-Object { Write-Log "  - $($_.FullName)" }

    # Run each installer
    $results = @()
    $overallSuccess = $true

    foreach ($scriptFile in $installerScripts) {
        $scriptPath = $scriptFile.FullName
        $name = $scriptFile.BaseName

        Write-Log "--------------------------------------------------"
        Write-Log "Starting: $name"
        Write-Log "Script  : $scriptPath"

        try {
            $argList = @(
                "-NoProfile"
                "-ExecutionPolicy", "Bypass"
                "-File", $scriptPath
                "-Force"
            )

            $startParams = @{
                FilePath     = "powershell.exe"
                ArgumentList = $argList
                Wait         = $true
                PassThru     = $true
                NoNewWindow  = $true
            }
            $proc = Start-Process @startParams

            if ($proc.ExitCode -eq 0) {
                Write-Log "$name completed successfully." -Level SUCCESS
                $results += [pscustomobject]@{ Name = $name; Success = $true; Message = "OK" }
            }
            else {
                Write-Log "$name failed with exit code $($proc.ExitCode)." -Level ERROR
                $results += [pscustomobject]@{ Name = $name; Success = $false; Message = "Exit code $($proc.ExitCode)" }
                $overallSuccess = $false
            }
        }
        catch {
            Write-Log "Exception while running $name : $($_.Exception.Message)" -Level ERROR
            $results += [pscustomobject]@{ Name = $name; Success = $false; Message = $_.Exception.Message }
            $overallSuccess = $false
        }
    }

    # Run common scripts listed in config
    $commonDir = Join-Path $Destination "common"
    $commonScripts = @($config.commonScripts)

    if ($commonScripts.Count -gt 0) {
        Write-Log "Running common scripts: $($commonScripts -join ', ')"

        foreach ($scriptName in $commonScripts) {
            $scriptPath = Join-Path $commonDir $scriptName

            if (-not (Test-Path -LiteralPath $scriptPath)) {
                Write-Log "Common script not found, skipping: $scriptPath" -Level WARN
                continue
            }

            Write-Log "Starting common: $scriptName"

            try {
                $argList = @(
                    "-NoProfile"
                    "-ExecutionPolicy", "Bypass"
                    "-File", $scriptPath
                    "-Force"
                )

                $startParams = @{
                    FilePath     = "powershell.exe"
                    ArgumentList = $argList
                    Wait         = $true
                    PassThru     = $true
                    NoNewWindow  = $true
                }
                $proc = Start-Process @startParams

                if ($proc.ExitCode -eq 0) {
                    Write-Log "$scriptName completed successfully." -Level SUCCESS
                    $results += [pscustomobject]@{ Name = $scriptName; Success = $true; Message = "OK" }
                }
                else {
                    Write-Log "$scriptName failed with exit code $($proc.ExitCode)." -Level ERROR
                    $results += [pscustomobject]@{ Name = $scriptName; Success = $false; Message = "Exit code $($proc.ExitCode)" }
                    $overallSuccess = $false
                }
            }
            catch {
                Write-Log "Exception while running $scriptName : $($_.Exception.Message)" -Level ERROR
                $results += [pscustomobject]@{ Name = $scriptName; Success = $false; Message = $_.Exception.Message }
                $overallSuccess = $false
            }
        }
    }

    # Summary
    Write-Log "=============================================="
    Write-Log "  Summary"
    Write-Log "=============================================="
    $results | ForEach-Object {
        $status = if ($_.Success) { "SUCCESS" } else { "FAILED" }
        Write-Log ("{0,-40} {1}" -f $_.Name, $status)
    }

    Remove-Item -Path $TempPath -Recurse -Force -ErrorAction SilentlyContinue

    if ($overallSuccess) {
        Write-Log "All installers completed successfully." -Level SUCCESS
        Write-Log "===== Finished =====" -Level SUCCESS
        exit 0
    }
    else {
        Write-Log "One or more installations failed. Review the log: $script:LogPath" -Level ERROR
        exit 1
    }
}
catch {
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        Write-Log "MASTER SCRIPT FAILED: $($_.Exception.Message)" -Level ERROR
    }
    else {
        Write-Host "[ERROR] MASTER SCRIPT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    }
    exit 1
}