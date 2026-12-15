<#
.SYNOPSIS
    Checks installed software for updates across winget, Chocolatey, Scoop, the
    Microsoft Store and (optionally) Microsoft Update, lets you pick what to install,
    closes/restarts running apps around updates, and updates PowerShell last.
    Also reports installed software that has no update source this script can check.

.PARAMETER IncludeWindowsUpdate
    Also list pending Windows Update / Microsoft Update items (Office etc.). List only.

.PARAMETER CheckOnly
    List updates only. No elevation, no installs.

.PARAMETER StoreScan
    Ask the Microsoft Store to scan for app updates.

.PARAMETER SkipInventory
    Skip the "unmanaged software" report.

.PARAMETER FindWingetMatches
    For unmanaged software, search winget for a matching package (slower).

.PARAMETER CsvPath
    Optional path to export the update list as CSV.

.EXAMPLE
    .\Check-AppUpdates.ps1
    .\Check-AppUpdates.ps1 -CheckOnly -FindWingetMatches
#>
[CmdletBinding()]
param(
    [switch]$IncludeWindowsUpdate,
    [switch]$CheckOnly,
    [switch]$StoreScan,
    [switch]$SkipInventory,
    [switch]$FindWingetMatches,
    [string]$CsvPath
)

# --- Self-elevate once so installers don't each trigger a UAC prompt ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin -and -not $CheckOnly) {
    Write-Host "Relaunching as administrator (approve the UAC prompt once)..." -ForegroundColor Yellow
    $argList = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($sw in 'IncludeWindowsUpdate', 'StoreScan', 'SkipInventory', 'FindWingetMatches') {
        if ($PSBoundParameters[$sw]) { $argList += "-$sw" }
    }
    if ($CsvPath) { $argList += '-CsvPath', "`"$CsvPath`"" }
    Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -Verb RunAs
    return
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ============================ Helpers ============================

# Never touched: PowerShell, terminals, winget, and the shell.
$ProtectedProcesses = @('powershell', 'pwsh', 'WindowsTerminal', 'OpenConsole', 'conhost', 'cmd', 'winget', 'explorer')

function Get-Key { param([string]$s) ($s -replace '[^a-zA-Z0-9]', '').ToLower() }

function Short {
    param([string]$s, [int]$n = 40)
    if ($s.Length -gt $n) { $s.Substring(0, $n - 3) + '...' } else { $s }
}

# Regex patterns for entries to hide from the "unmanaged software" report. Add your own.
$InventoryIgnore = @(
    '^Use the entry named',
    '^Microsoft Windows Application Compatibility'
)

function Read-WingetTable {
    # Parses winget's text table (upgrade / list / search) by header column positions.
    param([string[]]$Lines)
    $hIdx = -1
    for ($k = 0; $k -lt $Lines.Count; $k++) {
        if ($Lines[$k] -match 'Name\s+Id\s+Version') { $hIdx = $k; break }
    }
    if ($hIdx -lt 0) { return @() }

    $h = $Lines[$hIdx]
    $h = $h.Substring($h.IndexOf('Name'))
    $cols = [ordered]@{}
    foreach ($c in 'Name', 'Id', 'Version', 'Available', 'Source') {
        $p = $h.IndexOf($c, [StringComparison]::Ordinal)
        if ($p -ge 0) { $cols[$c] = $p }
    }
    $names = @($cols.Keys)

    $out = for ($k = $hIdx + 2; $k -lt $Lines.Count; $k++) {
        $l = $Lines[$k]
        if ($l -match '^\d+ (upgrades?|package\(s\))' -or $l -match 'explicit targeting') { break }
        if ($l.Trim().Length -eq 0 -or $l.Length -le $cols['Id']) { continue }

        $o = [ordered]@{ Name = ''; Id = ''; Version = ''; Available = ''; Source = '' }
        for ($i = 0; $i -lt $names.Count; $i++) {
            $start = $cols[$names[$i]]
            $end   = if ($i + 1 -lt $names.Count) { $cols[$names[$i + 1]] } else { $l.Length }
            if ($start -ge $l.Length) { continue }
            if ($end -gt $l.Length) { $end = $l.Length }
            $o[$names[$i]] = $l.Substring($start, $end - $start).Trim()
        }
        [pscustomobject]$o
    }
    if ($out) { @($out) } else { @() }
}

function Get-AppLocations {
    param($App)
    $name = $App.Name.TrimEnd([char]0x2026).Trim()
    $locs = @()

    switch ($App.Source) {
        'choco' {
            if ($env:ChocolateyInstall) { $locs += Join-Path $env:ChocolateyInstall "lib\$($App.Id)" }
        }
        'scoop' {
            $root = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
            $locs += Join-Path $root "apps\$($App.Id)"
        }
        default {
            $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
            $entries = @(Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName })
            $match = @($entries | Where-Object { $_.DisplayName -eq $name })
            if (-not $match) {
                $match = @($entries | Where-Object { $_.DisplayName.StartsWith($name, [StringComparison]::OrdinalIgnoreCase) })
            }
            foreach ($e in $match) {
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
        }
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
            $lnk = Get-ChildItem "$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
                                 "$env:APPDATA\Microsoft\Windows\Start Menu\Programs" `
                       -Recurse -Filter *.lnk -ErrorAction SilentlyContinue |
                   Where-Object { $_.BaseName -like "$($AppName.TrimEnd([char]0x2026))*" } |
                   Select-Object -First 1
            if ($lnk) { $target = $lnk.FullName }
        }
        if ($target) { Start-Process -FilePath explorer.exe -ArgumentList "`"$target`"" }
        else { Write-Warning "  Couldn't find $AppName to restart it. Open it manually." }
    }
}

function Get-UnmanagedApps {
    # Desktop installs winget can't match to a package, minus anything choco/scoop manages.
    $rows = @(Read-WingetTable @(winget list --accept-source-agreements 2>&1 | Out-String -Stream))
    $managed = @()
    if (Get-Command choco -ErrorAction SilentlyContinue) {
        try { $managed += @(choco list --local-only -r 2>$null | ForEach-Object { ($_ -split '\|')[0] }) } catch {}
    }
    if (Get-Command scoop -ErrorAction SilentlyContinue) {
        try { $managed += @(scoop list 6>$null | Where-Object { $_ -isnot [string] } | ForEach-Object { $_.Name }) } catch {}
    }
    $managed = @($managed | Where-Object { $_ -and $_.Length -ge 4 })

    foreach ($r in $rows) {
        if ($r.Source -or $r.Id -notlike 'ARP\*') { continue }
        $n = $r.Name
        if ($InventoryIgnore | Where-Object { $n -match $_ }) { continue }
        if ($managed | Where-Object { $n -like "*$_*" }) { continue }
        [pscustomobject]@{ Name = $n; Version = $r.Version; WingetMatch = '' }
    }
}

function Find-WingetMatch {
    param([string]$Name)
    $clean = ($Name -replace '\(.*?\)', '' -replace '\s+v?\d+(\.\d+)*.*$', '').Trim()
    if ($clean.Length -lt 3) { return '' }
    $r = @(Read-WingetTable @(winget search --name "$clean" --exact --accept-source-agreements 2>&1 | Out-String -Stream))
    if ($r.Count -eq 1) { return $r[0].Id }
    return ''
}

# ============================ Gather updates ============================

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Error "winget not found. Install 'App Installer' from the Microsoft Store."
    exit 1
}

if ($StoreScan -and $isAdmin) {
    Write-Host "Triggering Microsoft Store update scan..." -ForegroundColor Cyan
    try {
        Get-CimInstance -Namespace 'root\cimv2\mdm\dmmap' -ClassName 'MDM_EnterpriseModernAppManagement_AppManagement01' -ErrorAction Stop |
            Invoke-CimMethod -MethodName UpdateScanMethod | Out-Null
    }
    catch { Write-Warning "Store scan couldn't be triggered: $($_.Exception.Message)" }
}

$updates = @()

Write-Host "Checking winget (includes Microsoft Store apps)..." -ForegroundColor Cyan
foreach ($r in @(Read-WingetTable @(winget upgrade --accept-source-agreements 2>&1 | Out-String -Stream))) {
    if (-not $r.Available) { continue }
    $updates += [pscustomobject]@{
        Source = 'winget'; Name = $r.Name; Id = $r.Id
        InstalledVersion = $r.Version; AvailableVersion = $r.Available
    }
}
$wingetKeys = @($updates | ForEach-Object { Get-Key $_.Name; Get-Key ($_.Id -split '\.')[-1] })

if (Get-Command choco -ErrorAction SilentlyContinue) {
    Write-Host "Checking Chocolatey..." -ForegroundColor Cyan
    foreach ($line in @(choco outdated -r 2>$null)) {
        $p = "$line" -split '\|'
        if ($p.Count -lt 4 -or $p[3] -eq 'true') { continue }   # skip malformed or pinned
        if ($wingetKeys -contains (Get-Key $p[0])) { continue }  # already listed via winget
        $updates += [pscustomobject]@{
            Source = 'choco'; Name = $p[0]; Id = $p[0]
            InstalledVersion = $p[1]; AvailableVersion = $p[2]
        }
    }
}

if (Get-Command scoop -ErrorAction SilentlyContinue) {
    Write-Host "Checking Scoop..." -ForegroundColor Cyan
    try {
        $status = @(scoop status 6>$null | Where-Object { $_ -isnot [string] -and $_.'Latest Version' })
        foreach ($s in $status) {
            if ($wingetKeys -contains (Get-Key $s.Name)) { continue }
            $updates += [pscustomobject]@{
                Source = 'scoop'; Name = $s.Name; Id = $s.Name
                InstalledVersion = $s.'Installed Version'; AvailableVersion = $s.'Latest Version'
            }
        }
    }
    catch { Write-Warning "Scoop check failed: $($_.Exception.Message)" }
}

$deferred = @()          # PowerShell's own update, handled last
$userScopeFailed = @()   # per-user installs winget refuses to update from an admin window

if ($updates) {
    $n = 0
    $updates = @($updates | Sort-Object Name | ForEach-Object {
        $n++
        $_ | Add-Member -NotePropertyName '#' -NotePropertyValue $n -PassThru
    })

    Write-Host "`n$($updates.Count) update(s) available:" -ForegroundColor Green
    $updates | Select-Object '#', Source, @{ n = 'Name'; e = { Short $_.Name 38 } },
        InstalledVersion, AvailableVersion, Id | Format-Table -Wrap -AutoSize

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
            if ($app.Source -eq 'winget' -and $app.Id -match '^Microsoft\.PowerShell(\.Preview)?$') {
                $deferred += $app
                continue
            }

            Write-Host "`n[$($app.'#')/$($updates.Count)] $($app.Name) [$($app.Source)] ($($app.InstalledVersion) -> $($app.AvailableVersion))" -ForegroundColor Cyan

            # Remember what was open so we can reopen it afterwards
            $procs    = @(Get-AppProcesses (Get-AppLocations $app))
            $relaunch = @($procs | Where-Object { $_.MainWindowHandle -ne 0 } |
                          ForEach-Object { $_.Path } | Select-Object -Unique)

            if ($procs) {
                Write-Host "  Running: $(($procs.ProcessName | Select-Object -Unique) -join ', '). Closing..." -ForegroundColor DarkGray
                if (-not (Stop-AppProcesses $procs)) {
                    [pscustomobject]@{ Name = (Short $app.Name 40); Source = $app.Source; Result = 'Skipped'; Restarted = $false; Detail = 'App still running' }
                    continue
                }
            }
            else {
                Write-Host "  No running processes detected." -ForegroundColor DarkGray
            }

            $code = 0
            $cmdOut = @()
            switch ($app.Source) {
                'winget' {
                    winget upgrade --id $app.Id --exact --silent `
                        --accept-package-agreements --accept-source-agreements | Tee-Object -Variable cmdOut | Out-Host
                    $code = $LASTEXITCODE; $ok = ($code -eq 0)
                }
                'choco' {
                    choco upgrade $app.Id -y --no-progress | Tee-Object -Variable cmdOut | Out-Host
                    $code = $LASTEXITCODE; $ok = ($code -in 0, 1641, 3010)
                }
                'scoop' {
                    $global:LASTEXITCODE = 0
                    scoop update $app.Id *>&1 | Tee-Object -Variable cmdOut | Out-Host
                    $code = $LASTEXITCODE; $ok = ($code -eq 0)
                }
            }

            # Keep the meaningful output lines (drop blanks and spinner characters)
            $text = @($cmdOut | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -notmatch '^[\-\\|/\s]+$' })
            $reason = ''
            if (-not $ok) {
                $last = if ($text) { Short $text[-1] 60 } else { '' }
                $reason = '[0x{0:X8}] {1}' -f $code, $last
                if ($text -match 'administrator context') { $userScopeFailed += $app }
            }
            elseif ($text -match 'restart') {
                $reason = 'Restart may be needed'
            }

            if ($relaunch) {
                Write-Host "  Restarting $($app.Name)..." -ForegroundColor DarkGray
                Start-AppAgain $relaunch $app.Name
            }

            [pscustomobject]@{
                Name      = Short $app.Name 40
                Source    = $app.Source
                Result    = if ($ok) { 'Updated' } else { 'Failed' }
                Restarted = [bool]$relaunch
                Detail    = $reason
            }
        }

        if ($results) {
            Write-Host "`nSummary:" -ForegroundColor Green
            $results | Format-Table -Wrap -AutoSize

            $restartNote = @($results | Where-Object { $_.Detail -eq 'Restart may be needed' })
            if ($restartNote) {
                Write-Host "A restart may be needed to finish: $(($restartNote.Name) -join ', ')" -ForegroundColor Yellow
            }

            # winget refuses to touch per-user installs from an elevated window
            if ($userScopeFailed) {
                Write-Host "`n$($userScopeFailed.Count) app(s) are installed per-user, and winget won't update those from an administrator window:" -ForegroundColor Yellow
                $userScopeFailed | ForEach-Object { Write-Host "  - $($_.Name) [$($_.Id)]" }
                $ans = Read-Host "Retry them now in a normal (non-admin) window? [y/N]"
                if ($ans -match '^y') {
                    $cmds  = ($userScopeFailed | ForEach-Object {
                        "winget upgrade --id '$($_.Id)' --exact --silent --accept-package-agreements --accept-source-agreements"
                    }) -join '; '
                    # Launch through Explorer so the new window runs as the normal (non-elevated) user
                    $ps1 = Join-Path $env:TEMP 'userscope-update.ps1'
                    $cmd = Join-Path $env:TEMP 'userscope-update.cmd'
                    $body = @(
                        "`$elev = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)",
                        "if (`$elev) { Write-Host 'This window is still elevated, so winget will refuse per-user packages. Run the commands below from a normal PowerShell instead:' -ForegroundColor Yellow; Write-Host '$($cmds -replace "'", "''")' }",
                        "else { $cmds }",
                        "Write-Host 'Done.'",
                        "Read-Host 'Press Enter to close'"
                    )
                    Set-Content -Path $ps1 -Value $body
                    Set-Content -Path $cmd -Value "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$ps1`"" -Encoding ASCII
                    Start-Process -FilePath explorer.exe -ArgumentList "`"$cmd`""
                    Write-Host "Opened a normal-user window. Check it for the update result." -ForegroundColor Cyan
                }
            }
        }
        elseif (-not $deferred) {
            Write-Host "No updates performed."
        }
    }
}
else {
    Write-Host "No updates found from winget, Chocolatey or Scoop." -ForegroundColor Green
}

# ============================ Windows / Microsoft Update (list only) ============================

if ($IncludeWindowsUpdate) {
    if (-not $isAdmin) {
        Write-Warning "Windows Update check needs an elevated PowerShell. Skipping."
    }
    else {
        if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
            Install-Module PSWindowsUpdate -Force -Scope CurrentUser -Repository PSGallery
        }
        Import-Module PSWindowsUpdate
        Write-Host "`nChecking Windows Update + Microsoft Update (Office, etc.)..." -ForegroundColor Cyan
        try { Add-WUServiceManager -MicrosoftUpdate -Confirm:$false | Out-Null } catch {}
        $wu = @(Get-WindowsUpdate -MicrosoftUpdate)
        if ($wu) {
            $wu | Format-Table KB, Size, Title -AutoSize
            Write-Host "Install with: Install-WindowsUpdate -MicrosoftUpdate  (may require a restart)" -ForegroundColor DarkGray
        }
        else {
            Write-Host "No pending Windows/Microsoft updates." -ForegroundColor Green
        }
    }
}

# ============================ Unmanaged software report ============================

if (-not $SkipInventory) {
    Write-Host "`nScanning for software with no update source this script can check..." -ForegroundColor Cyan
    $unmanaged = @(Get-UnmanagedApps | Sort-Object Name)
    if ($unmanaged) {
        if ($FindWingetMatches) {
            $i = 0
            foreach ($u in $unmanaged) {
                $i++
                Write-Progress -Activity 'Searching winget for matches' -Status $u.Name -PercentComplete (100 * $i / $unmanaged.Count)
                $u.WingetMatch = Find-WingetMatch $u.Name
            }
            Write-Progress -Activity 'Searching winget for matches' -Completed
        }
        Write-Host "$($unmanaged.Count) installed app(s) aren't covered:" -ForegroundColor Yellow
        if ($FindWingetMatches) { $unmanaged | Format-Table Name, Version, WingetMatch -AutoSize }
        else                    { $unmanaged | Format-Table Name, Version -AutoSize }
        Write-Host "Update these with their built-in updater or the vendor's site." -ForegroundColor DarkGray
        if ($FindWingetMatches) {
            Write-Host "A WingetMatch means winget has a package for it; reinstalling through winget would put it under winget management." -ForegroundColor DarkGray
        }
        else {
            Write-Host "Re-run with -FindWingetMatches to check whether winget has packages for them." -ForegroundColor DarkGray
        }
    }
    else {
        Write-Host "Everything installed is covered by a package manager." -ForegroundColor Green
    }
}

# ============================ Last task: update PowerShell itself ============================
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