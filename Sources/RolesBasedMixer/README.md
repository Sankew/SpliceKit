# Roles Based Mixer

Roles Based Mixer by [Brian Cassin](https://github.com/bcassin) of InnerParakeet is built into SpliceKit. Mix roles, subroles and the master bus in your project without creating compound clips. The standalone SpliceKit Mixer remains a separate app.

## Getting started

Use the SpliceKit copy of Final Cut Pro running natively on Apple silicon with macOS 14 or later. The mixer relies on private Final Cut Pro interfaces. Try a disposable project before working in a production library.

1. Open a project and choose **Splices → Roles Based Mixer**. **Roles Based Mixer Enabled** is on by default. If you previously installed the plug-in, SpliceKit skips that copy and keeps your on/off preference and saved mixes.
2. Choose **Show Role Mixes** (Control-Option-B) to add the mix components to your timeline.
3. Choose **Show Role Mixer** (Command-8) to adjust levels, pan and effects. While the mixer is enabled, Command-8 opens and closes the mixer in place of Final Cut Pro’s Audio Enhancements command.
4. Choose **Roles Based Mixer Help** for the illustrated manual. In a source checkout, open [the HTML manual](manual/index.html) in a browser.

On first use the mixer creates `~/Library/Application Support/RoleBus/BusSilence.m4a`, a two-hour silent audio file of about 3 MB, for the mix clips. It verifies the audio and keeps a `BusSilence.m4a.identity` file beside it. Leave both files together. Final Cut Pro can use its own copy of the silent audio in the library’s media folder.

**Show Role Mixes** needs the project’s audio lanes to finish loading and a duration of at most two hours. Reserve subrole names such as **Dialogue Mix** for the mixer. If a user clip already uses that name, give its subrole a distinct name before trying Show again.

## Hardware faders

Hardware control is **off by default**. On Apple silicon, the built-in mixer connects only to the DAW Bridge in [CommandPost 3](https://commandpost.io), a separate paid app. You can use the on-screen mixer without CommandPost.

SpliceKit adapts this feature from [InnerParakeet’s Roles Based Mixer 1.2.2](https://github.com/InnerParakeet/roles-based-mixer/tree/v1.2.2). InnerParakeet tested with CommandPost 3.2.3 and simulated surfaces. Physical hardware remains unverified. Try your assignments in a disposable project first.

1. Quit Logic Pro so it won’t share the bridge. Open CommandPost and add your device.
2. In **Settings → Control Surfaces → DAW Bridge**, turn on the bridge and set **Protocol** to **Mackie Control**. In versions that call this **MCU**, choose **Logic Pro** as the MCU host. Either **Logic Control** or **Mackie Control** works for **Logic Pro Unit**.
3. On the device’s page in CommandPost, assign **DAW Bridge** actions such as **Set Track Fader**, **Toggle Track Mute** and **Next Track** under **Final Cut Pro** or **All Applications**. The Starter Layout covers Logic Pro and Pro Tools.
4. In the enhanced Final Cut Pro, choose **Splices → Roles Based Mixer → Control Surface → CommandPost**. Open **CommandPost Setup Help** in the mixer menu to return to these instructions.

| CommandPost 3.2.3 DAW Bridge action | Mixer control |
|---|---|
| Set Track Fader | Adjust one of eight role or subrole strips in mixer order. |
| Adjust Track Pan, Press Strip Encoder | Turn the knob to pan and press it to centre. |
| Toggle Track Record Arm | Arm the strip for level and pan automation in the current project only. |
| Toggle Track Solo, Toggle Track Mute | Solo or mute the strip. |
| Select Track | Choose the strip a single-fader controller follows. Selecting a timeline clip or a strip’s name plate also changes the target. |
| Previous Bank, Next Bank | Move by eight strips. |
| Previous Track, Next Track | Select an adjacent strip. At the edge of the bank the bridge can shift the bank by one strip. |
| Play, Stop | Control playback in Final Cut Pro. |

CommandPost 3.2.3 offers eight strips. SpliceKit also understands Mackie Control messages for the ninth fader (Master) and Undo, but this version of DAW Bridge has no assignments for them. Use the on-screen Master strip and Final Cut Pro’s Undo command.

With playback stopped, move one fader and check the matching strip. Moving a fader reveals hidden role mixes. One continuous fader move counts as one undo step. On supported devices, motorized faders, lights, meters and displays follow the mixer. Read levels in the mixer because the dB markings on the hardware may differ.

If the controls don’t respond, check that CommandPost is running, the DAW Bridge is on and the protocol is **Mackie Control** or **MCU**. Choose **Control Surface → Off** to disconnect the hardware while keeping the mixer enabled.

## Switch it off

Click the sliders button or untick **Splices → Roles Based Mixer → Roles Based Mixer Enabled**. The switch stays off across launches. Playback and export bypass the mixer, and the mixer closes.

When you open a project with the switch off, the mixer saves verified mix components in that library before removing them. It checks the silent source, role and contents again at removal. A familiar name or an old media ID cannot establish ownership. Leave the mixer’s `BusSilence.m4a` file in place and reserve it for the mixer. An unverified source, an extra source or a connected edit can leave a clip visible.

While the mixer is on, a marker on a recognized mix keeps the live gain and mute in effect. The mixer protects that clip from edits through the mixer controls, removal and Native Mix conversion. Move any markers you want to keep to your edit before trying Hide again. If two clips claim the same bus, check their roles and settings before continuing.

If another edit replaces a bus or changes its settings during a fader move, the mixer can refuse the move or its Undo. Check the volume and pan curves before continuing. Undo and Redo for Bypass include the remembered effect switches. If you change the order of effects while they are bypassed, check their switches in the Inspector before restoring the mix.

Automatic cleanup and restore run without adding an undo step. The mixer retries incomplete work as Final Cut loads the project and its audio lanes. It keeps the pre-Show layout and focus settings until Final Cut confirms them. If you used Hide manually, the mixer retries the layout without bringing the clips back. Show waits until the previous restore finishes. Leave remaining clips in place, check library write access and reopen the project if a save was refused. Read `~/Library/Logs/RolesBasedMixer/rb.log` if a change still won’t save.

Switch on to bring back the mixes in each affected project as you open it. Existing components keep your edits. Projects where you already used **Hide Role Mixes** stay hidden. With the switch on, **Hide Role Mixes** keeps the saved mix active during playback and export.

If Final Cut leaves a newly restored component visible before confirming its settings, the mixer keeps its saved mute in effect. Its mute button shows **M!** and that saved mute until the restore is confirmed, and **?** when the saved mix cannot be read. On a Native Mix copy the mute button is dimmed and unavailable because the mix is in the compound clips. Keep its settings file in place. Wait for the project and its lanes to finish loading. Check the affected bus and listen before sharing. If a Single Window Option-click saves the settings but cannot confirm the lanes, check the visible subroles in the Timeline Index before switching again.

## Copying and sharing projects

Duplicate, Snapshot and cross-library transfers can carry the hidden settings saved when the operation started. Final Cut must confirm completion and identify the exact new project. The mixer skips ambiguous transfers and keeps the source file even after a move. Check the new project before removing the original.

Finish any fader or effect adjustments before sharing. If the mixer cannot confirm a current mix or build a required audio stream, the request can fail. Check playback, then try the export again. A detached export that lacks library identity can only use the mix clips it carries. It may lack hidden buses or recent changes. Audition the exported file, including role stems, and check automation after changing the project’s start timecode. If a curve cannot be moved and verified completely, the mixer keeps the previous saved timebase.

Playback or Share can stop if the mixer loses access to a known saved mix, cannot read its effects or detects an unfinished timecode change. Restore access to the original library and its `__RoleBus` folder. For an interrupted shift, restore the previous start timecode. Reopen the project, check the rides and listen for any muted roles before trying Share again.

Back up the library with its mix settings in `<Library>.fcpbundle/__RoleBus/`. After a restart the mixer may treat a project as new if its hidden mix was deleted and no recovery record remains. If settings are missing, preserve the library and restore a known good backup before making further changes. Listen to the exported file to confirm that muted roles stayed silent.

## Convert to Native Mix

To share a project with someone who uses Final Cut Pro without SpliceKit, open the source project and choose **Splices → Roles Based Mixer → Convert to Native Mix…**. The mixer works on a duplicate, putting subrole busses on the inner compound’s subrole components and role busses on the outer compound’s role components. The Master bus goes on the outer clip. Unused buses stay saved in the original. Final Cut must identify the specific Duplicate task and the new project. Keep the duplicate open until conversion finishes. The mixer checks that Audio Lanes and Focus are off on that copy before removing mix clips or creating compounds. If the copy or its layout cannot be confirmed, conversion stops. It also stops before any compound edit if it cannot read the lane or extent of a connected clip, or if a subrole’s saved parent role differs from its current assignment. If connected audio remains outside a compound after Final Cut creates it, conversion stops and leaves the partly converted copy blocked. A copy may still appear in the browser.

The mixer reserves a separate settings file for the identified duplicate. If conversion stops, it tries to reopen the original while the duplicate is still current. An incomplete copy can remain in the browser with playback and Share blocked by the mixer. Leave its settings file in place. Open the original, resolve the reported problem and start a new conversion from there.

The mixer checks the saved role components, mutes, audio enablement, nested sources and effect order. It compares the exported edit, clip settings, duration, start, video format and compound placement, including the audio layout and sample rate of each sequence. Keep the original. If the result says **UNVERIFIED**, do not deliver the copy. For effects or automation on hidden buses, try showing the mixes in the original before converting so the comparison has a reference. A completed copy retains its Native Mix marker even when the comparison fails, so the mixer bypasses the compound effects already in the project. Audition the copy before sharing it. The comparison cannot verify how the mix sounds.

## Test the mixer locally

Run `bash tests/run.sh` in this directory on an Apple silicon Mac. The suite compiles the mixer source into a temporary executable and uses in-memory Final Cut stand-ins, disposable library files and audio buffers. It does not launch Final Cut Pro. Run `python3 manual/build.py` to regenerate the HTML manual.

## License
MIT, Copyright (c) 2026 InnerParakeet LLC. See `LICENSE`.
