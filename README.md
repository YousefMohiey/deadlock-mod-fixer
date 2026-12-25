# Deadlock Mod Fixer

A small Windows repair tool for Deadlock installs that have **CompLock** and/or **AMD-NR / OptiScaler** mods and stopped launching after a game update.

It does not download or run any third-party binaries. It only inspects your game folder, moves conflicting files into a backup, and patches `gameinfo.gi` when the `citadel/addons` search path is missing.

## What it fixes

- **Old CompLock HUD++ breaking updated Deadlock** (`FATAL ERROR: Unable to find child 'HideoutAltInteractProgress' in layout file 'panorama\layout\hud.xml'`). It detects addon VPKs whose HUD layout lacks the new element and quarantines them.
- **Old duplicate CompLock VPK files** left behind after installing a newer CompLock pack. Duplicate mods are matched by their `addontitle`; old copies are moved out and the current `complock.json` files are kept.
- **Stale entries in `addons\.dmm.json`** that point at the removed old CompLock files.
- **CompLock not loading because `gameinfo.gi` does not mount `citadel/addons`** (for example after Steam Verify or after updating CompLock while Deadlock was running). It adds:
  ```
  Mod    citadel
  Write  citadel
  Game   citadel/addons
  ```
  while preserving the rest of `gameinfo.gi`.
- **AMD-NR / OptiScaler files** in `game\bin\win64`. It detects the proxy DLL (`dxgi.dll`, `d3d12.dll`, etc.) and the support folders/files, and can quarantine all of them so the game launches cleanly. You can reinstall AMD-NR afterwards with the official launcher.

Every move and edit is backed up first and can be undone from the tool.

## How to use

1. Download or extract this folder on the PC with Deadlock.
2. Close Deadlock completely.
3. Double-click **`Fix-DeadlockMods.cmd`** (not the `.ps1` file; running the `.ps1` directly can close before you see anything).
4. Pick an option:

   - **1. Diagnose only** shows what is wrong without changing anything.
   - **2. Repair CompLock (keep AMD-NR)** fixes CompLock files and `gameinfo.gi`, leaving AMD-NR installed.
   - **3. Repair CompLock + disable AMD-NR** does the same and moves AMD-NR files to backup. Use this if the game still crashes, or if AMD-NR is only partly installed.
   - **4. Restore last backup** puts the previous files back.
   - **5. Exit**

After option 2 or 3, start Deadlock. If you want AMD-NR back, reinstall the current official AMDNR Launcher (0.3.5.144 / package 0.3.5.8.32 or newer) while Deadlock is closed.

If CompLock's own files are missing, open the CompLock app, choose the pack again and press Update while **Deadlock is closed**, then run this fixer again.

## "Failed to load rendersystemdx11.dll"

This error usually means a proxy DLL (most often `dxgi.dll` from AMD-NR / OptiScaler) is still in `game\bin\win64`, or `rendersystemdx11.dll` itself is missing or damaged.

1. Run `Fix-DeadlockMods.cmd` and choose **3** (repair CompLock + disable AMD-NR). This moves proxy DLLs and AMD-NR files to backup.
2. In Steam: **Deadlock > Properties > Installed Files > Verify integrity of game files**. That restores `rendersystemdx11.dll` if it is missing or damaged.
3. Steam Verify resets `gameinfo.gi`, so run `Fix-DeadlockMods.cmd` again and choose **2** or **3** to re-enable the CompLock addons path.
4. Launch Deadlock. If it starts, you can reinstall the current official AMDNR Launcher later while Deadlock is closed.

## Command line

Works with Windows PowerShell 5.1, which is included with Windows 10 and 11.

```powershell
# Read-only report
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-DeadlockMods.ps1 -Mode Diagnose

# Plan only, no changes
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-DeadlockMods.ps1 -Mode RepairSafe -DryRun

# Repair CompLock, keep AMD-NR
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-DeadlockMods.ps1 -Mode RepairCompLock

# Repair CompLock and quarantine AMD-NR
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-DeadlockMods.ps1 -Mode RepairSafe

# Restore the last backup
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-DeadlockMods.ps1 -Mode Restore
```

Use `-GamePath "D:\SteamLibrary\steamapps\common\Deadlock"` if automatic Steam library detection does not find the game.

## Backups and logs

- Backups: `%LOCALAPPDATA%\DeadlockModFixer\backups\<timestamp>\`
  - `manifest.json` records what was moved/edited.
  - `quarantine\addons\` holds old CompLock VPKs.
  - `quarantine\win64\` holds AMD-NR files.
  - `files\` holds original `gameinfo.gi` and `.dmm.json`.
- Log: `%LOCALAPPDATA%\DeadlockModFixer\last-run.log`

The tool works with Steam libraries on any drive. It needs write access to the Deadlock folder; if the game is in a protected location, run the `.cmd` as administrator.

## License

MIT License. See [LICENSE](LICENSE).
