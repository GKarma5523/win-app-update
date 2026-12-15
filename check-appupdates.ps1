<#
.SYNOPSIS
    Lists installed apps with updates available, lets you pick which to install,
    closes and restarts running apps around their update, and updates PowerShell last.

.PARAMETER IncludeWindowsUpdate
    Also check Windows Update (uses the PSWindowsUpdate module).

.PARAMETER CheckOnly
    List updates only. No elevation, no installs.

.PARAMETER CsvPath
    Optional path to export the app update list as CSV.

.EXAMPLE
    .\Check-AppUpdates.ps1
    .\Check-AppUpdates.ps1 -CheckOnly
#>
[CmdletBinding()]
param(
    [switch]$IncludeWindowsUpdate,
    [switch]$CheckOnly,
    [string]$CsvPath
)

# --- Self-elevate once so installers don't each trigger a UAC prompt ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin -and -not $CheckOnly) {
    Write-Host "Relaunching as administrator (approve the UAC prompt once)..." -ForegroundColor Yellow
    $argList = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($IncludeWindowsUpdate) { $argList += '-IncludeWindowsUpdate' }
    if ($CsvPath)              { $argList += '-CsvPath', "`"$CsvPath`"" }
    Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -Verb RunAs
    return
}

# --- Helpers: find, close, and restart an app's running processes ---

# Never touched: PowerShell, terminals, winget itself, and the shell.
$ProtectedProcesses = @('powershell', 'pwsh', 'WindowsTerminal', 'OpenConsole', 'conhost', 'cmd', 'winget', 'explorer')

function Get-AppLocations {
    param($App)
    $name = $App.Name.TrimEnd([char]0x2026).Trim()
    $locs = @()

    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    foreach ($e in (Get-ItemProperty $keys -ErrorAction SilentlyContinue)) {
        if (-not $e.DisplayName -or -not $e.DisplayName.StartsWith($name, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($e.InstallLocation) {
            $locs += $e.InstallLocation.Trim('"')
        }
        elseif ($e.DisplayIcon) {
            $icon = ($e.DisplayIcon -replace ',-?\d+$', '').Trim('"')
            if ($icon -and (Test-Path -LiteralPath $icon)) { $locs += Split-Path $icon -Parent }
        }
    }

    # Microsoft Store (MSIX) apps
    foreach ($p in (Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $App.Id })) {
        $locs += $p.InstallLocation
    }

    # Ignore overly broad folders so we never match unrelated processes
    $generic = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:windir, $env:LOCALAPPDATA,
                 $env:APPDATA, $env:ProgramData, $env:USERPROFILE) | Where-Object { $_ }
    $locs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        ForEach-Object { $_.TrimEnd('\') } |
        Where-Object { $_.Length -gt 3 -and ($generic -notcontains $_) } |
        Select-Object -Unique
}

function Get-AppProcesses {
    param($Locations)
    if (-not $Locations) { return @() }
    $found = foreach ($proc in (Get-Process -ErrorAction SilentlyContinue)) {
        if ($proc.Id -eq $PID -or $ProtectedProcesses -contains $proc.ProcessName) { continue }
        try { $path = $proc.Path } catch { continue }
        if (-not $path) { continue }
        foreach ($loc in $Locations) {
            if ($path.StartsWith($loc + '\', [StringComparison]::OrdinalIgnoreCase)) { $proc; break }
        }
    }
    @($found)
}

function Stop-AppProcesses {
    # Returns $true if everything is closed. Asks before force-closing anything.
    param($Procs)
    foreach ($p in $Procs) {
        if ($p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow() }
    }
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline -and ($Procs | Where-Object { -not $_.HasExited })) {
        Start-Sleep -Milliseconds 500
    }
    $left = @($Procs | Where-Object { -not $_.HasExited })
    if ($left) {
        $names = ($left.ProcessName | Select-Object -Unique) -join ', '
        $ans = Read-Host "  Still running: $names. Force close? (unsaved work may be lost) [y/N]"
        if ($ans -match '^y') {
            $left | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
    }
    return (-not ($Procs | Where-Object { -not $_.HasExited }))
}

function Start-AppAgain {
    # Launches through explorer.exe so the app starts normally, not elevated.
    param($Paths, $AppName)
    foreach ($path in $Paths) {
        $target = $null
        if (Test-Path -LiteralPath $path) {
            $target = $path
        }
        else {
            # Exe path moved with the new version: fall back to the Start Menu shortcut
            $lnk = Get-ChildItem "$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
                                 "$env:APPDATA\Microsoft\Windows\Start Menu\Programs" `
                       -Recurse -Filter *.lnk -ErrorAction SilentlyContinue |
                   Where-Object { $_.BaseName -like "$($AppName.TrimEnd([char]0x2026))*" } |
                   Select-Object -First 1
            if ($lnk) { $target = $lnk.FullName }
        }
        if ($target) {
            Start-Process -FilePath explorer.exe -ArgumentList "`"$target`""
        }
        else {
            Write-Warning "  Couldn't find $AppName to restart it. Open it manually."
        }
    }
}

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

$deferred = @()   # PowerShell's own update, handled last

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
            # PowerShell can't update itself while running: save it for the very end
            if ($app.Id -match '^Microsoft\.PowerShell(\.Preview)?$') {
                $deferred += $app
                continue
            }

            Write-Host "`n[$($app.'#')/$($updates.Count)] $($app.Name) ($($app.InstalledVersion) -> $($app.AvailableVersion))" -ForegroundColor Cyan

            # Remember what was open so we can reopen it afterwards
            $procs     = @(Get-AppProcesses (Get-AppLocations $app))
            $relaunch  = @($procs | Where-Object { $_.MainWindowHandle -ne 0 } |
                           ForEach-Object { $_.Path } | Select-Object -Unique)

            if ($procs) {
                Write-Host "  Closing running app..." -ForegroundColor DarkGray
                if (-not (Stop-AppProcesses $procs)) {
                    [pscustomobject]@{ Name = $app.Name; Result = 'Skipped (still running)'; Restarted = $false }
                    continue
                }
            }

            winget upgrade --id $app.Id --exact --silent `
                --accept-package-agreements --accept-source-agreements | Out-Host
            $ok = ($LASTEXITCODE -eq 0)

            if ($relaunch) {
                Write-Host "  Restarting $($app.Name)..." -ForegroundColor DarkGray
                Start-AppAgain $relaunch $app.Name
            }

            [pscustomobject]@{
                Name      = $app.Name
                Result    = if ($ok) { 'Updated' } else { "Failed (exit $LASTEXITCODE)" }
                Restarted = [bool]$relaunch
            }
        }

        if ($results) {
            Write-Host "`nSummary:" -ForegroundColor Green
            $results | Format-Table -AutoSize
        }
        elseif (-not $deferred) {
            Write-Host "No updates performed."
        }
    }
}
else {
    Write-Host "All winget-managed apps are up to date." -ForegroundColor Green
}

# --- Optional: Windows Update ---
if ($IncludeWindowsUpdate) {
    if (-not $isAdmin) {
        Write-Warning "Windows Update check needs an elevated PowerShell. Skipping."
    }
    else {
        if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
            Install-Module PSWindowsUpdate -Force -Scope CurrentUser
        }
        Import-Module PSWindowsUpdate
        Write-Host "`nChecking Windows Update..." -ForegroundColor Cyan
        Get-WindowsUpdate | Format-Table KB, Size, Title -AutoSize
    }
}

# --- Last task: update PowerShell itself ---
# It can't replace files it is running from, so this window closes and a new
# Windows PowerShell window waits for it to exit, then runs the update.
if ($deferred) {
    Write-Host "`nPowerShell needs this window closed to finish its own update." -ForegroundColor Yellow
    Read-Host "Press Enter to close this window and complete the PowerShell update in a new one"
    $ids = ($deferred.Id | ForEach-Object { "'$_'" }) -join ','
    $cmd = "Wait-Process -Id $PID -ErrorAction SilentlyContinue; " +
           "foreach (`$id in $ids) { winget upgrade --id `$id --exact --silent --accept-package-agreements --accept-source-agreements }; " +
           "Write-Host 'PowerShell update finished.'; Read-Host 'Press Enter to close'"
    Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd)
    Stop-Process -Id $PID
}