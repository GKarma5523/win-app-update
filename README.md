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
.\Check-AppUpdates.ps1 -IncludeWindowsUpdate    # also check Windows Update
.\Check-AppUpdates.ps1 -CsvPath "$env:USERPROFILE\Desktop\updates.csv"
```

If script execution is blocked:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
```

## What it does

1. **Elevates once.** Relaunches itself as administrator so you approve a single UAC prompt instead of one per installer. Skipped with `-CheckOnly`.
2. **Lists updates.** Runs `winget upgrade` and shows a numbered table (name, ID, installed version, available version).
3. **Asks what to update.** Enter `A` for all, numbers like `1,3,5` for specific apps, or `N` / Enter to skip.
4. **Updates each selected app:**
   - Finds the app's running processes by matching them to its install folder.
   - Closes them gracefully and waits up to 15 seconds. If something is still running, it asks before force-closing. Declining skips that app.
   - Runs `winget upgrade --id <Id> --exact --silent`.
   - Reopens apps that were open with a window, launched normally (not elevated).
5. **Prints a summary** with the result and whether each app was restarted.
6. **Updates PowerShell last** (see below).

## PowerShell self-update

PowerShell can't replace files it is running from. If `Microsoft.PowerShell` (or Preview) is selected, it is held until all other tasks, including the optional Windows Update check, are finished. The script then asks you to press Enter, closes its window, and a new elevated Windows PowerShell window waits for it to exit, runs the update, and pauses so you can read the result. PowerShell is not reopened afterward.

## Safety

- Never closes or restarts: `powershell`, `pwsh`, Windows Terminal, console host, `cmd`, `winget`, `explorer`.
- Never restarts the computer.
- Never force-closes an app without asking.
- `-CheckOnly` makes no changes.

## Limitations

- **Winget-managed apps only.** Software winget can't match won't appear.
- **Unknown versions are skipped.** `winget upgrade` omits apps with an unknown installed version, the same ones `--all` would skip.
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
