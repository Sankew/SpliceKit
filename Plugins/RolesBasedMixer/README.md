# Roles Based Mixer (SpliceKit plugin, "Role Bus")

**Role Bus 1.1** adds role and Master effects inside Final Cut Pro. This optional native plug-in loads when the editor launches. The standalone SpliceKit Mixer included with SpliceKit is a separate application.

## Requirements

- Use an Apple silicon Mac running macOS 14 or later. Run the SpliceKit copy of Final Cut Pro natively on Apple silicon. The plug-in builds for arm64 only. Intel Macs and editors running under Rosetta cannot load it.
- These instructions pair the plug-in with [SpliceKit 4.1.0 Build 3](https://github.com/latenitefilms/SpliceKit/releases/tag/4.1.0-build-3). The installer uses Apple’s Command Line Tools or Xcode.
- The plug-in uses private Final Cut interfaces. Earlier builds were tested with Final Cut Pro 12.4 and 13.0. Check your configuration in a disposable library before working in a production library.

## Build and install from source

1. Download and expand the [complete SpliceKit 4.1.0-build-3 source ZIP](https://github.com/latenitefilms/SpliceKit/archive/refs/tags/4.1.0-build-3.zip). Keep `Plugins` and `Scripts` together under the extracted source folder. If you see **Missing ../../Scripts/developer-tools.sh** or the installer cannot find `Plugins/RolesBasedMixer/manual/index.html`, extract the complete ZIP again. Keep the manual folder intact.
2. Save your work and quit **every copy of Final Cut Pro** before installing or updating. Use the same steps to update an earlier version. Leave existing library settings, plug-in preferences and silent media in place.
3. In Terminal, type `cd` followed by a space. Drag the extracted **Plugins → RolesBasedMixer** folder into Terminal and press Return. Run `tools/install.sh`.
4. If asked to open Apple’s installer, type **y** and press Return. Click **Install**, review the license and accept it if you agree. Wait for **Done**, click it, then run `tools/install.sh` again. You can decline or cancel and try again later.
5. Wait for **installed in** followed by the destination path. The installer stages and verifies `RoleBus.dylib`, `plugin.json`, this README and the manual for `~/Library/Application Support/SpliceKit/plugins/com.innerparakeet.rolebus/`. The plug-in ID and API version are unchanged. Existing settings in your libraries and the editor’s enabled or disabled state carry over.
6. Open the SpliceKit copy of Final Cut Pro. Check **Splices → Roles Based Mixer**. For an update, confirm the installed `plugin.json` shows version `1.1` and the latest launch in `~/Library/Logs/RolesBasedMixer/rb.log` says `Role Bus 1.1 (SpliceKit 4.1.0-build-3)`. The log identifies the version that actually loaded. If another copy loaded first, quit every editor and move the older copy outside the plug-ins folder before relaunching.

A first install can proceed with an editor open. Quit every editor anyway so it can load the plug-in on the next launch. An update stops if the installer detects a running editor or cannot check for one. If the check fails, quit all editors, check that `pgrep` is available and retry.

If installation fails, keep all editors closed and follow the message in Terminal. If the installer says it restored the previous files, correct the reported problem and run `tools/install.sh` again. If it says **Keep the recovery folder**, leave both the installed files and the `.RoleBus-install-pending` folder at the printed path. Contact support before retrying.

Use `tools/install.sh --check-tools` to check readiness without installing. Look for **Developer tools ready**. If the tools are missing, run `/usr/bin/xcode-select --install` in Terminal. If they are installed but unavailable, see the [setup and repair steps](https://github.com/latenitefilms/SpliceKit/blob/4.1.0-build-3/README.md#apple-command-line-tools) or [Apple’s installation guide](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools). Noninteractive runs print instructions and exit when tools are unavailable. To build only, use `tools/install.sh build`. The output stays in `build/release/RoleBus.dylib`.

On first launch the plugin creates `~/Library/Application Support/RoleBus/BusSilence.m4a`, a two-hour silent audio file of about 3 MB, for the mix clips. The mixer verifies the audio and keeps a `BusSilence.m4a.identity` file beside it. Leave both files together. Only one copy of the plugin runs at a time. If it is installed twice, the second copy stays off.

**Show Role Mixes** needs the project’s audio lanes to finish loading and a duration of at most two hours. Reserve subrole names such as **Dialogue Mix** for the mixer. If a user clip already uses that name, give its subrole a distinct name before trying Show again.

## Where things are
- Manual: `manual/index.html` in this folder, or **Splices > Roles Based Mixer > Roles Based Mixer Help**.
- Menu: **Splices > Roles Based Mixer** > Show/Hide Role Mixes (ctrl-opt-B), Show/Hide Role Mixer (cmd-8), Roles Based Mixer Enabled. The toolbar button (sliders icon) is the same on/off switch.
- Saved busses live inside each library: `<Library>.fcpbundle/__RoleBus/`. Silent media: `~/Library/Application Support/RoleBus/`.
- Log: `~/Library/Logs/RolesBasedMixer/rb.log`.

## Switch it off

Click the sliders button or untick **Splices > Roles Based Mixer > Roles Based Mixer Enabled**. The switch stays off across launches. Playback and export bypass the mixer, and the mixer closes.

When you open a project with the switch off, the plugin saves verified mix components in that library before removing them. It checks the silent source, role and contents again at removal. A familiar name or an old media ID cannot establish ownership. Leave the plugin’s `BusSilence.m4a` file in place and reserve it for the mixer. A replaced or linked source, an extra source or a connected edit can leave a clip visible.

While the mixer is on, a marker on a recognized mix keeps the live gain and mute in effect. The mixer protects that clip from edits through the mixer controls, removal and Native Mix conversion. Move any markers you want to keep to your edit before trying Hide again. If two clips claim the same bus, check their roles and settings before continuing.

If another edit replaces a bus or changes its settings during a fader move, the mixer can refuse the move or its Undo. Check the volume and pan curves before continuing. Undo and Redo for Bypass include the remembered effect switches. If you change the order of effects while they are bypassed, check their switches in the Inspector before restoring the mix.

Automatic cleanup and restore run without adding an undo step. The plugin retries incomplete work as Final Cut loads the project and its audio lanes. It keeps the pre-Show layout and focus settings until Final Cut confirms them. If you used Hide manually, the mixer retries the layout without bringing the clips back. Show waits until the previous restore finishes. Leave remaining clips in place, check library write access and reopen the project if a save was refused. Read `~/Library/Logs/RolesBasedMixer/rb.log` if a change still won’t save.

Switch on to bring back the mixes in each affected project as you open it. Existing components keep your edits. Projects where you already used **Hide Role Mixes** stay hidden. With the switch on, **Hide Role Mixes** keeps the saved mix active during playback and export.

If Final Cut leaves a newly restored component visible before confirming its settings, the mixer keeps its saved mute in effect. Its mute button shows **M!** and that saved mute until the restore is confirmed, and **?** when the saved mix cannot be read. On a Native Mix copy the mute button is dimmed and unavailable because the mix is in the compound clips. Keep its settings file in place. Wait for the project and its lanes to finish loading. Check the affected bus and listen before sharing. If a Single Window Option-click saves the settings but cannot confirm the lanes, check the visible subroles in the Timeline Index before switching again.

To stop loading the plugin entirely, quit all copies of Final Cut Pro and move the plugin folder to `~/Library/Application Support/SpliceKit/plugins-disabled/`. Move it back to re-enable it at the next launch.

## Copying and sharing projects

Duplicate, Snapshot and cross-library transfers can carry the hidden settings saved when the operation started. Final Cut must confirm completion and identify the exact new project. The mixer skips ambiguous transfers and keeps the source file even after a move. Check the new project before removing the original.

Finish any fader or effect adjustments before sharing. If the mixer cannot confirm a current mix or build a required audio stream, the request can fail. Check playback, then try the export again. A detached export that lacks library identity can only use the mix clips it carries. It may lack hidden buses or recent changes. Audition the exported file, including role stems, and check automation after changing the project’s start timecode. If a curve cannot be moved and verified completely, the mixer keeps the previous saved timebase.

Playback or Share can stop if the mixer loses access to a known saved mix, cannot read its effects or detects an unfinished timecode change. Restore access to the original library and its `__RoleBus` folder. For an interrupted shift, restore the previous start timecode. Reopen the project, check the rides and listen for any muted roles before trying Share again.

Back up the library with its mix settings. After a restart the mixer may treat a project as new if its hidden mix was deleted and no recovery record remains. If settings are missing, preserve the library and restore a known good backup before making further changes. Listen to the exported file to confirm that muted roles stayed silent.

## Convert to Native Mix

Open the source project and choose **Splices > Roles Based Mixer > Convert to Native Mix…**. The plugin works on a duplicate, putting subrole busses on the inner compound’s subrole components and role busses on the outer compound’s role components. The Master bus goes on the outer clip. Unused buses stay saved in the original. Final Cut must identify the specific Duplicate task and the new project. Keep the duplicate open until conversion finishes. The plugin checks that Audio Lanes and Focus are off on that copy before removing mix clips or creating compounds. If the copy or its layout cannot be confirmed, conversion stops. It also stops before any compound edit if it cannot read the lane or extent of a connected clip, or if a subrole’s saved parent role differs from its current assignment. If connected audio remains outside a compound after Final Cut creates it, conversion stops and leaves the partly converted copy blocked. A copy may still appear in the browser.

The mixer reserves a separate settings file for the identified duplicate. If conversion stops, it tries to reopen the original while the duplicate is still current. An incomplete copy can remain in the browser with playback and Share blocked by the mixer. Leave its settings file in place. Open the original, resolve the reported problem and start a new conversion from there.

The plugin checks the saved role components, mutes, audio enablement, nested sources and effect order. It compares the exported edit, clip settings, duration, start, video format and compound placement, including the audio layout and sample rate of each sequence. Keep the original. If the result says **UNVERIFIED**, do not deliver the copy. For effects or automation on hidden buses, try showing the mixes in the original before converting so the comparison has a reference. A completed copy retains its Native Mix marker even when the comparison fails, so the mixer bypasses the compound effects already in the project. Audition the copy before sharing it. The comparison cannot verify how the mix sounds.

## Test the mixer locally

Run `bash tests/run.sh` in this directory on an Apple silicon Mac. It compiles the plugin source into a temporary executable and uses in-memory Final Cut stand-ins, disposable library files and audio buffers. It does not install the plugin or open Final Cut. Run `python3 tests/test_installer.py` for the installer cases. These use a temporary home folder and stand-ins for the Apple tools and editor process check. Use `python3 manual/build.py` to regenerate the manual.

## Uninstall

Quit every copy of Final Cut Pro. Move `~/Library/Application Support/SpliceKit/plugins/com.innerparakeet.rolebus/` to the Trash. Keep the saved buses in your libraries and the silent media in Application Support. Without the plug-in, mix components in a project appear as ordinary silent clips.

## License
MIT, Copyright (c) 2026 InnerParakeet LLC. See `LICENSE`.
