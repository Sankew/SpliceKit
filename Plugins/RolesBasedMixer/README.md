# Roles Based Mixer (SpliceKit plugin, "Role Bus")

Per-role and master effect busses for Final Cut Pro without compound clips. Loaded by SpliceKit at launch.

## Requirements
- Final Cut Pro patched by [SpliceKit](https://github.com/elliotttate/SpliceKit) (Elliott Tate's v3.3.9, free) or [latenitefilms/SpliceKit](https://github.com/latenitefilms/SpliceKit) 4.x.
- Apple silicon Mac, macOS 14 or later.
- Tested with Final Cut Pro 12.4 and 13.0. The plugin reaches deep into Final Cut's internals, so a new Final Cut version can break it.

## Build and install from source

1. Download the full [SpliceKit source](https://github.com/latenitefilms/SpliceKit) with **Code → Download ZIP** and open the ZIP. Keep the folders together. Quit Final Cut Pro.
2. Open **Terminal** using Spotlight. Type `cd` followed by a space, drag the **Plugins → RolesBasedMixer** folder from Finder into Terminal, and press Return.
3. Enter `tools/install.sh`. The mixer builds locally using Apple’s free Command Line Tools or the tools included in Xcode.
4. If asked to open Apple’s installer, type **y** and press Return. Click **Install**, review the license, and agree if you accept it. Wait for **Done** and click it. Return to Terminal and run `tools/install.sh` again. Requesting installation doesn’t complete it. You can decline or cancel and try again later.
5. After the script reports that the mixer is installed, launch the SpliceKit copy of Final Cut Pro and open **Splices → Roles Based Mixer**.

To check readiness without installing, run `tools/install.sh --check-tools`. Look for **Developer tools ready**. If no installer appears, run `/usr/bin/xcode-select --install` in Terminal. If the tools are installed but unavailable, see [setup and repair steps](../../README.md#apple-command-line-tools) or [Apple’s installation guide](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools). Noninteractive runs print instructions and exit when tools are unavailable.

This builds `build/release/RoleBus.dylib` and copies it, `plugin.json`, this README and the manual into `~/Library/Application Support/SpliceKit/plugins/com.innerparakeet.rolebus/`. `tools/install.sh build` only builds.

On first launch the plugin writes a 2-hour silent audio file (~3 MB) to `~/Library/Application Support/RoleBus/BusSilence.m4a`; the mix clips are made from it. Only one copy of the plugin runs at a time: if it is installed twice (for example on its own and inside a SpliceKit build), the second copy stays off.

## Where things are
- Manual: `manual/index.html` in this folder, or **Splices > Roles Based Mixer > Roles Based Mixer Help**.
- Menu: **Splices > Roles Based Mixer** > Show/Hide Role Mixes (ctrl-opt-B), Show/Hide Role Mixer (cmd-8), Roles Based Mixer Enabled. The toolbar button (sliders icon) is the same on/off switch.
- Saved busses live inside each library: `<Library>.fcpbundle/__RoleBus/`. Silent media: `~/Library/Application Support/RoleBus/`.
- Log: `~/Library/Logs/RolesBasedMixer/rb.log`.

## Switch it off (without deleting anything)
- Untick **Splices > Roles Based Mixer > Roles Based Mixer Enabled** (or click the toolbar button). Playback and export are then dry, the Role Mix clips stay as they are, and all edit guards are off. The choice persists (NSUserDefaults key `RBEnabled`); tick it again to switch back on.
- Or stop SpliceKit loading the plugin at all: quit Final Cut Pro and move the folder to `~/Library/Application Support/SpliceKit/plugins-disabled/` (move it back to re-enable). Takes effect at the next launch.

## Uninstall
Quit Final Cut Pro, then delete this folder: `rm -rf ~/Library/Application\ Support/SpliceKit/plugins/com.innerparakeet.rolebus`. Saved busses inside libraries stay (harmless); Role Mix clips already in a project then show as ordinary silent clips.

## Install / update (developer)
`tools/install.sh` builds and installs. It refuses while Final Cut Pro is running (never replace a loaded dylib). `tools/install.sh build` only builds.

## License
MIT, Copyright (c) 2026 InnerParakeet LLC. See `LICENSE`.
