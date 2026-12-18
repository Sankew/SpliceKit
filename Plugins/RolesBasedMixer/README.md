# Roles Based Mixer (SpliceKit plugin, "Role Bus")

Per-role and master effect busses for Final Cut Pro without compound clips. Loaded by SpliceKit at launch.

## Requirements
- Final Cut Pro patched by [SpliceKit](https://github.com/elliotttate/SpliceKit) (Elliott Tate's v3.3.9, free) or [latenitefilms/SpliceKit](https://github.com/latenitefilms/SpliceKit) 4.x.
- Apple silicon Mac, macOS 14 or later.
- Earlier builds were tested with Final Cut Pro 12.4 and 13.0. The plugin uses private Final Cut interfaces. Check your version on a disposable project before working in a production library.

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

## Switch it off

Click the sliders button or untick **Splices > Roles Based Mixer > Roles Based Mixer Enabled**. The switch stays off across launches. Playback and export bypass the mixer, and the mixer closes.

For each project you open while the switch is off, the plugin saves any visible mix components in that library before removing them from the timeline. It restores the lane layout and focus recorded before Show. Automatic cleanup and restore run without adding an undo step. If the project is still loading, the library cannot be written or Final Cut only completes part of the change, the plugin retries while that project is open. Leave any remaining mix components in place and check that the library is writable.

Switch on to bring back the mixes in each affected project as you open it. Existing components keep your edits. Projects where you already used **Hide Role Mixes** stay hidden. With the switch on, **Hide Role Mixes** keeps the saved mix active during playback and export.

To stop loading the plugin entirely, quit Final Cut Pro and move the plugin folder to `~/Library/Application Support/SpliceKit/plugins-disabled/`. Move it back to re-enable it at the next launch.

## Convert to Native Mix

Open the source project and choose **Splices > Roles Based Mixer > Convert to Native Mix…**. The plugin works on a duplicate, putting subrole busses on the inner compound’s subrole components and role busses on the outer compound’s role components. The Master bus goes on the outer clip. Read the conversion report and audition the copy before sharing it. The edit comparison cannot verify the sound. If Final Cut cannot complete conversion, keep the original and treat the copy as incomplete.

## Test the mixer locally

Run `bash tests/run.sh` in this directory on an Apple silicon Mac. It compiles the plugin source into a temporary executable and uses in-memory Final Cut stand-ins, disposable library files and audio buffers. It does not install the plugin or open Final Cut. Use `python3 manual/build.py` to regenerate the manual.

## Uninstall
Quit Final Cut Pro, then delete this folder: `rm -rf ~/Library/Application\ Support/SpliceKit/plugins/com.innerparakeet.rolebus`. Saved busses inside libraries stay (harmless); Role Mix clips already in a project then show as ordinary silent clips.

## Install / update (developer)
`tools/install.sh` builds and installs. It refuses while Final Cut Pro is running (never replace a loaded dylib). `tools/install.sh build` only builds.

## License
MIT, Copyright (c) 2026 InnerParakeet LLC. See `LICENSE`.
