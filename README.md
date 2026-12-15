# Check-AppUpdates.ps1

Lists installed Windows apps that have updates available, lets you choose which to install, and handles closing and restarting running apps around each update. PowerShell's own update always runs last.

## Requirements

- Windows 10/11 with **winget** (App Installer from the Microsoft Store)
- Windows PowerShell 5.1 or PowerShell 7+
- Administrator rights (the script requests them once)

## Usage

```powershell
.\Check-AppUpdates.ps1                          # check, pick, update
.\Check-AppUpdates.ps1 -CheckOnly               # list updates only, no elevation, no installs
.\Check-AppUpdates.ps1 -IncludeWindowsUpdate    # also list Windows Update / Microsoft Update (Office etc.)
.\Check-AppUpdates.ps1 -StoreScan               # ask the Microsoft Store to scan for app updates
.\Check-AppUpdates.ps1 -FindWingetMatches       # search winget for packages matching unmanaged software (slower)
.\Check-AppUpdates.ps1 -SkipInventory           # skip the unmanaged-software report
.\Check-AppUpdates.ps1 -CsvPath "$env:USERPROFILE\Desktop\updates.csv"
```

If script execution is blocked:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
```

## What it does

1. **Elevates once.** Relaunches itself as administrator so you approve a single UAC prompt instead of one per installer. Skipped with `-CheckOnly`.
2. **Lists updates.** Checks winget (including Microsoft Store apps), Chocolatey, and Scoop (each only if installed) and shows one numbered table with a Source column. Duplicates across managers are collapsed, and pinned Chocolatey packages are skipped.
3. **Asks what to update.** Enter `A` for all, numbers like `1,3,5` for specific apps, or `N` / Enter to skip.
4. **Updates each selected app:**
   - Finds the app's running processes by matching them to its install folder.
   - Closes them gracefully and waits up to 15 seconds. If something is still running, it asks before force-closing. Declining skips that app.
   - Runs `winget upgrade --id <Id> --exact --silent`.
   - Reopens apps that were open with a window, launched normally (not elevated).
5. **Prints a summary** with the result and whether each app was restarted.
6. **Updates PowerShell last** (see below).

## Beyond winget

| Source | How it's checked | Updated by the script? |
|---|---|---|
| winget / Microsoft Store | `winget upgrade` | Yes |
| Chocolatey | `choco outdated` | Yes (`choco upgrade`) |
| Scoop | `scoop status` | Yes (`scoop update`) |
| Windows Update + Microsoft Update (Office, etc.) | PSWindowsUpdate, with `-IncludeWindowsUpdate` | **List only**, since these can require a restart |
| Everything else | Unmanaged-software report | No |

**Unmanaged-software report:** uses `winget list` to find desktop installs winget can't match to a package, minus anything Chocolatey or Scoop manages. These have no update feed the script can check, so it lists them for you to update with their own updater or the vendor's site. With `-FindWingetMatches` it also searches winget for each one and shows a package ID when there is exactly one exact-name match.

## PowerShell self-update

PowerShell can't replace files it is running from. If `Microsoft.PowerShell` (or Preview) is selected, it is held until all other tasks, including the optional Windows Update check, are finished. The script then asks you to press Enter, closes its window, and a new elevated Windows PowerShell window waits for it to exit, runs the update, and pauses so you can read the result. PowerShell is not reopened afterward.

## Safety

- Never closes or restarts: `powershell`, `pwsh`, Windows Terminal, console host, `cmd`, `winget`, `explorer`.
- Never restarts the computer.
- Never force-closes an app without asking.
- `-CheckOnly` makes no changes.

## Limitations

- **Not everything is checkable.** Software installed from a vendor download with no package-manager entry only appears in the unmanaged report.
- **Unknown versions are skipped.** `winget upgrade` omits apps with an unknown installed version, the same ones `--all` would skip.
- **Per-user installs.** winget refuses to update apps installed for the current user only (for example SQLite) from an administrator window. The script collects these and offers to retry them in a normal (non-admin) window via `runas /trustlevel:0x20000`.
- **Packages winget can't upgrade.** Some publishers block winget upgrades (for example Anaconda). The summary's Detail column shows winget's last message and the exit code so you can see why.
- **Restart notices.** If an installer's output mentions a restart, the summary flags it. The script never restarts the computer.
- **Noisy unmanaged report.** Chrome web apps (Docs, Gmail, Sheets, and so on), Store apps, and games can show up as unmanaged. Add regex patterns to `$InventoryIgnore` near the top of the script to hide them.
- **Scoop under admin.** Scoop may refuse to update apps from an elevated window. If so, run `scoop update *` from a normal PowerShell.
- **Scoop output parsing.** Scoop is read as objects. If your Scoop shim returns plain text, its updates won't be listed.
- **Name-matching heuristics.** The unmanaged report subtracts Chocolatey/Scoop apps by name, and `-FindWingetMatches` strips version text from names, so occasional misses or false matches are possible.
- **Background-only apps** (tray apps with no window) are closed for the update but not restarted.
- **Process detection** depends on the install location in the registry or Store package. Apps it can't match are updated without being closed first.
- **Moved exe paths.** If an app's exe moves with the new version, the script falls back to its Start Menu shortcut.
- **Table parsing.** The script reads winget's text table by column position, so unusual names (very long or non-English characters) may misalign.
- **Remaining UAC prompts.** Some installers (Store apps, user-scope installs, apps that launch their own installer) can still prompt. The script cannot suppress these.
- **Managed devices.** If your organization's policy restricts winget itself, this script won't work around it.

## Troubleshooting

| Problem | Fix |
|---|---|
| `winget not found` | Install or update **App Installer** from the Microsoft Store |
| No updates listed but you expect some | Run `winget upgrade` manually and compare |
| Table columns look wrong | Send the raw `winget upgrade` output so the parsing can be adjusted |
| App update failed (exit code in summary) | Close the app and retry, or run `winget upgrade --id <Id>` manually to see the full error |
| Script blocked from running | `Set-ExecutionPolicy -Scope Process Bypass` |

## Notes

- The script was written without a Windows test environment. Test with one or two apps (for example, enter `1`) before choosing **All**.