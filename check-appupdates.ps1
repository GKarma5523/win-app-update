<#
.SYNOPSIS
    Lists installed apps that have updates available (check only, installs nothing).

.PARAMETER IncludeWindowsUpdate
    Also check Windows Update (uses the PSWindowsUpdate module; requires admin).

.PARAMETER CsvPath
    Optional path to export the app update list as CSV.

.EXAMPLE
    .\Check-AppUpdates.ps1
    .\Check-AppUpdates.ps1 -IncludeWindowsUpdate -CsvPath "$env:USERPROFILE\Desktop\updates.csv"
#>
[CmdletBinding()]
param(
    [switch]$IncludeWindowsUpdate,
    [switch]$CheckOnly,
    [string]$CsvPath
)

# --- App updates via the winget CLI ---
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Error "winget not found. Install 'App Installer' from the Microsoft Store."
    exit 1
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Write-Host "Checking installed apps for updates..." -ForegroundColor Cyan
$lines = @(winget upgrade --accept-source-agreements 2>&1 | Out-String -Stream)

# Find the table header, then slice each row by the header's column positions
$hIdx = -1
for ($k = 0; $k -lt $lines.Count; $k++) {
    if ($lines[$k] -match 'Name\s+Id\s+Version\s+Available') { $hIdx = $k; break }
}

$updates = @()
if ($hIdx -ge 0) {
    $h      = $lines[$hIdx]
    $h      = $h.Substring($h.IndexOf('Name'))
    $cId    = $h.IndexOf('Id')
    $cVer   = $h.IndexOf('Version')
    $cAvail = $h.IndexOf('Available')
    $cSrc   = $h.IndexOf('Source')

    $updates = for ($k = $hIdx + 2; $k -lt $lines.Count; $k++) {
        $l = $lines[$k]
        if ($l -match '^\d+ upgrades? available' -or $l -match 'explicit targeting') { break }
        if ($l.Length -le $cAvail) { continue }

        $availEnd = if ($cSrc -gt 0 -and $l.Length -gt $cSrc) { $cSrc } else { $l.Length }
        [pscustomobject]@{
            Name             = $l.Substring(0, $cId).Trim()
            Id               = $l.Substring($cId, $cVer - $cId).Trim()
            InstalledVersion = $l.Substring($cVer, $cAvail - $cVer).Trim()
            AvailableVersion = $l.Substring($cAvail, $availEnd - $cAvail).Trim()
        }
    }
    $updates = @($updates | Sort-Object Name)
}

if ($updates) {
    $n = 0
    $updates = @($updates | ForEach-Object {
        $n++
        $_ | Add-Member -NotePropertyName '#' -NotePropertyValue $n -PassThru
    })

    Write-Host "`n$($updates.Count) app update(s) available:" -ForegroundColor Green
    $updates | Format-Table '#', Name, Id, InstalledVersion, AvailableVersion -AutoSize

    if ($CsvPath) {
        $updates | Export-Csv -Path $CsvPath -NoTypeInformation
        Write-Host "Exported to $CsvPath"
    }

    if (-not $CheckOnly) {
        $choice = (Read-Host "Update which? [A]ll, numbers (e.g. 1,3,5), or [N]one").Trim()

        $selected = @()
        if ($choice -match '^(a|all)$') {
            $selected = $updates
        }
        elseif ($choice -match '^(n|none)?$') {
            $selected = @()
        }
        else {
            $nums = $choice -split '[,\s]+' | Where-Object { $_ }
            if ($nums | Where-Object { $_ -notmatch '^\d+$' }) {
                Write-Warning "Invalid input. Nothing updated."
            }
            else {
                $selected = @($updates | Where-Object { [int]$_.'#' -in [int[]]$nums })
            }
        }

        $results = foreach ($app in $selected) {
            Write-Host "`n[$($app.'#')/$($updates.Count)] Updating $($app.Name) ($($app.InstalledVersion) -> $($app.AvailableVersion))..." -ForegroundColor Cyan
            winget upgrade --id $app.Id --exact --silent `
                --accept-package-agreements --accept-source-agreements
            [pscustomobject]@{
                Name   = $app.Name
                Result = if ($LASTEXITCODE -eq 0) { 'Updated' } else { "Failed (exit $LASTEXITCODE)" }
            }
        }

        if ($results) {
            Write-Host "`nSummary:" -ForegroundColor Green
            $results | Format-Table -AutoSize
            Write-Host "Some installers may need an elevated PowerShell or a restart of the app." -ForegroundColor DarkGray
        }
        else {
            Write-Host "No updates performed."
        }
    }
}
else {
    Write-Host "All winget-managed apps are up to date." -ForegroundColor Green
}

# --- Optional: Windows Update ---
if ($IncludeWindowsUpdate) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
               ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Warning "Windows Update check needs an elevated PowerShell. Skipping."
        return
    }
    if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
        Install-Module PSWindowsUpdate -Force -Scope CurrentUser
    }
    Import-Module PSWindowsUpdate
    Write-Host "`nChecking Windows Update..." -ForegroundColor Cyan
    Get-WindowsUpdate | Format-Table KB, Size, Title -AutoSize
}