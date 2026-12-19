# SpliceKit

[![Release](https://img.shields.io/github/v/release/latenitefilms/SpliceKit)](https://github.com/latenitefilms/SpliceKit/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.md)
[![Discord](https://img.shields.io/badge/Discord-FCP%20Cafe-5865F2?logo=discord&logoColor=white)](https://discord.com/invite/HD3FPc4Azu)
[![Docs](https://img.shields.io/badge/docs-splicekit.fcp.cafe-0A84FF)](https://splicekit.fcp.cafe)

---

This is a **fork** of the official [SpliceKit repository](https://github.com/elliotttate/SpliceKit) created by [elliotttate](https://github.com/elliotttate/) for the FCP Cafe community.

---

**Final Cut Pro, unlocked. A Command Palette, MCP server, and an open plugin framework to do almost anything.**

| 🎹 Command Palette | 🤖 MCP Server | 🧩 Plugin Framework |
|---|---|---|
| Hit `Cmd+Shift+P` to search commands or ask Apple Intelligence for an edit. | Connect an MCP client to edit your timeline and use tools from installed plugins. | Every built-in feature is just an example plugin. You (or an AI) can ship more. |

> **Editor? Start here.** The [official SpliceKit site](https://splicekit.fcp.cafe) and the [FAQ](https://splicekit.fcp.cafe/faq/) are the friendliest way in. Questions, help, or feature requests? Join the SpliceKit channels on the [FCP Cafe Discord](https://discord.com/invite/HD3FPc4Azu). Bug reports: [open a GitHub issue](https://github.com/latenitefilms/SpliceKit/issues).
>
> Can't wait to see what you do with it. 🥳

---

## The Three Pillars

### 🎹 1. The Command Palette

*One keystroke to anything.*

Hit **Cmd+Shift+P** inside the patched FCP. Fuzzy-search 100+ built-in editing actions — blade, trim, color, speed, markers, effects, transitions, export — or type plain English and let **Apple Intelligence** (on-device, private) figure out what you meant.

[![Command Palette Demo](https://img.youtube.com/vi/Q4GjHmmUISw/maxresdefault.jpg)](https://youtu.be/Q4GjHmmUISw)

#### Try saying…

- *"add markers every 5 seconds"*
- *"slow this clip to half speed"*
- *"blade at every scene change"*
- *"remove all the silences"*
- *"add a cross dissolve"*

If a sequence of edits stops, check the timeline and the reported progress before you continue. Earlier steps can already have taken effect. Repeating the whole request can apply them twice.

---

### 🤖 2. The MCP Server

SpliceKit’s Swift MCP server provides 189 built-in tools, 10 resources and seven editing prompts. Connect **Claude Code**, **Claude Desktop**, or another MCP client to request edits like these.

- *"cut this 40-minute interview down to its best moments"*
- *"remove the silences from this podcast, add captions, and export"*
- *"assemble a rough cut from these clips, synced to the beat of this song"*

The server sends commands to the SpliceKit bridge inside Final Cut Pro. It can inspect clips, blade, retime, color-correct, apply effects and render using the editor’s own methods.

#### Reusing an editing workflow

A plugin can register a named editing command with SpliceKit. The Swift server discovers those commands when the client first lists its tools. After you install or update a plugin, call `reload_plugin_tools` to refresh the list for the current session.

---

### 🧩 3. The Plugin Framework

*Everything is a plugin.*

SpliceKit isn't a feature list — it's a platform. Once the SpliceKit dylib is loaded into Final Cut Pro, the entire ObjC runtime (78,000+ classes, including all private APIs) is open for plugins to use.

#### What a plugin can do

- Add new panels and windows inside FCP
- Put buttons on the toolbar, menu, or Enhancements menu
- Register commands in the Command Palette
- Expose new tools over the MCP server
- Hook into timeline events, selection changes, and playback
- Ship custom Motion templates, FxPlug effects, and Workflow Extensions
- Use Lua or a native library for an in-process plugin. External tools can use any language that speaks JSON-RPC.

#### And you can ask an AI to build one

Describe the editing workflow you want and give your coding assistant the project’s [contributor guide](AGENTS.md) and [Editor Toolkit examples](Plugins/EditorToolkit/README.md).

---

## Editing features and optional plug-ins

The enhanced copy includes the built-in editing panels. Some features need extra software, a model download or a separate source install.

### Text-Based Editor
Choose **Splices → Transcript Editor** to transcribe timeline clips. Click a word to jump there. Select a sentence and press Delete to cut the video to match. The release build includes Parakeet and Whisper helpers. They download missing models on first use, and performance and model support depend on your Mac.

**Upgrading a saved transcript.** You can still read format 4 transcripts from any engine. Before deleting or moving words, deleting search results or removing pauses, transcribe the current timeline again. Changing engines or reopening a saved transcript won’t refresh it.

1. Save a separate copy of any custom text and speaker labels you want to keep. A new transcription can replace them.
2. Check that the intended project is open and click **Transcribe**. With MCP, call `open_transcript(force_retranscribe=True)` without a file URL.
3. Wait for transcription to finish. Check the status for clips that couldn’t be transcribed. Gaps in the text may contain speech. Listen to those sections and leave them intact until you’ve checked the [source media](#before-applying-an-edit).
4. Review the new words and select the intended passage again. With MCP, read the new transcript or search results and pass that `revision` as `expected_revision`. Read again after each edit.

[![Text-Based Editor Demo](https://img.youtube.com/vi/JxxDSH4Ly0I/maxresdefault.jpg)](https://www.youtube.com/watch?v=JxxDSH4Ly0I)

### Audio Mixer
Open the built-in **Audio Mixer** to adjust levels, solo and mute by role. The [Roles Based Mixer](Plugins/RolesBasedMixer/) adds a separate workflow with role, subrole and master effect busses. It requires an [optional plug-in install](#optional-plug-ins).

[![Audio Mixer Demo](https://img.youtube.com/vi/k_HL35lXFOA/maxresdefault.jpg)](https://www.youtube.com/watch?v=k_HL35lXFOA)

### Sections
A color-coded section bar above the timeline that shows the shape of your edit at a glance. Name sections, color them, jump between them in one click — perfect for long-form edits, podcasts, multi-chapter projects, or anywhere you want to see structure without scrubbing.

[![Sections Demo](https://img.youtube.com/vi/plirvqHe6o0/maxresdefault.jpg)](https://youtu.be/plirvqHe6o0)

### Silence Remover
Find quiet passages in an interview or podcast recording. Adjust the threshold, minimum duration and padding before choosing **Remove**. Check the reported removals and any skipped clips before trying again.

### Social Media Captions
Generate word-by-word highlighted, animated captions in 13 built-in styles (Bold Pop, Neon Glow, Karaoke, Typewriter, Bounce, and more). Captions land directly on your timeline as editable Motion titles. In **Splices → Social Captions**, use **SRT** or **TXT** to export captions.

### Scene Detection
Find likely shot changes using vImage histogram comparison. Add markers, blade the timeline, or both.

### Beat Detection & Song Cut
Pulls BPM, beats, bars, and song sections from any music file. Hand **Song Cut** a music track and a folder of footage and get back a beat-synced music video on your timeline, with selectable pacing (natural, medium, fast, aggressive) or custom step weights.

### LiveCam
A built-in webcam booth that records straight to your library or active timeline. Live preview with color adjustments, audio meter, and a subject-lift green-screen matte that works on people *and* objects (macOS 14+). Pick "Transparent" as the green-screen color and LiveCam writes ProRes 4444 with a real alpha channel.

### URL Import
Paste a YouTube, Vimeo, or Twitter link and pull it into your library as a real clip. Auto-discovers `yt-dlp` and `ffmpeg` from your shell PATH.

### Batch Export
Submit separate exports for clips using your default share destination. The exported count measures submissions. If `queueConfirmed` is missing or false, check Background Tasks and the output files before retrying. A queue acknowledgement alone cannot confirm completion.

### Recovering a replaced export

When you approve replacing an existing XML or FlexMusic file, SpliceKit keeps the displaced file in a hidden `.splicekit-<UUID>` folder beside the output. For an FCPXML package, only `Info.fcpxml` is replaced. Its previous version is saved beside the entire `.fcpxmld` package. These files take up space until you remove them, even after a successful export.

Look for `recoveryPath` in the export result. For **File → Export OpenTimelineIO...**, look for `Previous file retained at` in `~/Library/Logs/SpliceKit/splicekit.log`. A local converter can use a separate `.splicekit-recovery-…` folder.

If the exchange is uncertain, keep both files. Compare the destination (`path`) and the retained file (`recoveryPath`) named in the error. A new export that cannot be confirmed reports `path` and, if output remains in a hidden staging folder, `stagingPath` instead. Keep both. A lost reply can follow a completed replacement. Check the destination and nearby hidden folders before doing anything else. Never replay the export or swap files back automatically. Finish any pending saves and close the apps writing to either file. Copy the version you want to a new name and verify it before removing a retained copy.

### Native VP9 and MKV/WebM Support
The source checkout includes a VP9 decoder and an MKV/WebM format reader for development. Developers can install these prototypes into an existing enhanced copy with [the developer deployment workflow](#developer-deployment-and-recovery).

For Blackmagic RAW (`.braw`), use [BRAW Toolbox](https://brawtoolbox.io) — SpliceKit no longer includes its own BRAW support.

### Dual Timelines, FlexMusic, Montage Maker, OpenTimelineIO exchange, Lua REPL, in-process debugger…
…and more. Every one of them is code in `Sources/` you can read, fork, or gut for parts.

---

## Install SpliceKit

> **Before opening the enhanced editor after an upgrade**, quit all copies of Final Cut Pro, back up your Lua scripts outside watched folders and move the 4.0.1 `audio_ducking.lua` example out of `auto/`. It can run at launch and silence an entire clip. Updates preserve existing scripts. [Migrate the example and helper together](#updating-lua-examples).

The patcher runs on macOS 14 or later on Apple silicon and Intel. Your Mac must also meet the requirements for your version of Final Cut Pro. Open the original Final Cut Pro once, finish setup and quit it. Back up your libraries before editing.

The SpliceKit patcher requires a paid LateNite app, such as BRAW Toolbox or Marker Toolbox, installed from the Mac App Store. If you need to install one, the patcher shows the list of eligible apps. Return to the patcher after installation or click **Check Again** to continue. [Browse LateNite apps on the Mac App Store](https://apps.apple.com/au/developer/latenite-films-pty-ltd/id1652018641).

[![Installation Guide](https://img.youtube.com/vi/NxbInKlXQVs/maxresdefault.jpg)](https://www.youtube.com/watch?v=NxbInKlXQVs)

1. Download **SpliceKit** from the [latest release](https://github.com/latenitefilms/SpliceKit/releases/latest). Choose the app download. The source code is for building from source and installing [optional plug-ins](#optional-plug-ins).
2. Open the downloaded ZIP, drag **SpliceKit** to **Applications** and open it there. Keep the app there if you use its built-in MCP server.
3. Connect to the internet. Select your original Final Cut Pro or Final Cut Pro Creator Studio app and click **Continue**. Use **Browse for Final Cut Pro…** if necessary.
4. If the patcher asks for [Command Line Tools](#apple-command-line-tools), follow the steps below. Once setup is complete and you’ve checked any [existing Lua scripts](#updating-lua-examples), click **Launch FCP**.

If the patcher finds startup Lua scripts or can’t check the folder, it opens a review before launch. Choose **Cancel** to keep the editor closed while you check the files. **Migration Guide…** shows where to find your scripts and the bundled replacements. The patcher checks filenames only. Opening the enhanced copy in `~/Applications/SpliceKit/` from Finder skips this review.

Press **Cmd+Shift+P** in the enhanced editor to open the Command Palette.

### Before applying an edit

- **Command Palette.** Typing searches without running a command. Use **Tab** to preview a request, check the selected clip and project, then press **Return** to run it. **Escape** dismisses the preview.
- **Transitions.** If a clip lacks handles, decide how to proceed in Final Cut Pro’s prompt. SpliceKit no longer adds a freeze-frame repair or answers the prompt. Final Cut Pro can trim the clips before asking. Check the edit point and project duration before trying another transition.
- **Transcript and scene edits.** SpliceKit checks the original media used by the edit, including move destinations, the words around a pause and any material the cut removes. For scenes it checks the chosen source. These files need local APFS storage and a change timestamp with a nonzero fraction of a second. An unrelated clip on HFS+, exFAT or network storage can stay in the project. A change anywhere in the project can still invalidate the analysis.
- **Whole-project silence removal.** Every primary source in the scan must pass the same checks, even if it contains no pauses. If verification fails, preserve the originals, relink the affected media to a suitable local APFS copy and analyze again. You can also review the material and place cuts manually. The location of the app or library alone does not determine eligibility.

### Apple Command Line Tools

For a **new installation** or **Rebuild**, the release patcher downloads the source for a small setup helper, checks its SHA-256 digest and builds it on your Mac. You need an internet connection and Apple’s free Command Line Tools or a working copy of Xcode. The tools also build optional plug-ins from source.

**Update SpliceKit**, **Repair SpliceKit**, **Restore SpliceKit**, launching an installed copy and setting up the bundled MCP server work without a compiler.

If the standalone Command Line Tools are missing or incomplete, follow these steps.

1. In SpliceKit, click **Open Installer…**. When installing a plug-in in Terminal, type **y** and press Return if asked. To start the same Apple installer manually, open **Terminal** with Spotlight and enter `/usr/bin/xcode-select --install`.
2. In Apple’s window, click **Install**. Review the license and agree if you accept it. Wait for the installation to finish and click **Done**. A message that installation was requested only means macOS received the request.
3. Return to SpliceKit and click **Retry**. For a plug-in, run the same command again. Both check that the tools can build a program before proceeding. If you cancel Apple’s installer, use **Retry** or rerun the plug-in command when you’re ready to resume.

If the installer is already open, finish it first. If no window appears, macOS says the tools are already installed or the SDK needs repair, check **System Settings → General → Software Update**. See [Apple’s installation guide](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools) for other download options.

**If the selected Xcode has moved or was deleted**, check the path in the message. Open your current Xcode, finish setup and choose the installed tools in **Xcode → Settings → Locations → Command Line Tools**. If you removed Xcode, ask your Mac administrator to reset the [developer selection](https://developer.apple.com/documentation/xcode/configuring-command-line-tools-settings). Then click **Retry** or rerun the same command. SpliceKit leaves that system setting unchanged.

If the check can’t create temporary files, check free space and write access to the temporary folder shown in the error. Click **Retry** or rerun the plug-in command once the folder is writable. Reinstalling Command Line Tools won’t fix a storage error.

### Optional plug-ins

[Roles Based Mixer](Plugins/RolesBasedMixer/#build-and-install-from-source) and [Editor Toolkit](Plugins/EditorToolkit/#install) are separate source installs for Apple silicon. Each installer supports `--check-tools` to check readiness without installing a plug-in. Automated runs with no interactive terminal print instructions and exit if tools are unavailable.

**Roles Based Mixer 1.1** by [Brian Cassin](https://github.com/bcassin) of InnerParakeet requires macOS 14 or later and a native Apple silicon editor. The standalone SpliceKit Mixer ships separately inside the patcher. Use the following steps for a first install or an update from 1.0.

1. Save your work and quit **all** original and enhanced copies of Final Cut Pro, including Creator Studio. Keep them closed until the installer reports success. Leave existing preferences, library settings and the mixer’s silent media in place.
2. Download and expand the [full SpliceKit 4.1.0-build-3 source ZIP](https://github.com/latenitefilms/SpliceKit/archive/refs/tags/4.1.0-build-3.zip). Keep the folders together so the installer can find `Scripts/developer-tools.sh`.
3. In Terminal, type `cd` followed by a space, drag the expanded source’s `Plugins/RolesBasedMixer` folder into the window and press Return. Run `tools/install.sh`. If prompted, follow the [Apple installer steps](#apple-command-line-tools), then rerun `tools/install.sh`.
4. Wait for **installed in** and the destination path. After checking any [existing Lua scripts](#updating-lua-examples), open the enhanced editor natively and choose **Splices → Roles Based Mixer**. The latest launch entry in `~/Library/Logs/RolesBasedMixer/rb.log` identifies the loaded version.

On first use, allow time for the mixer to verify its two-hour silent audio file. Keep `BusSilence.m4a` and `BusSilence.m4a.identity` together in `~/Library/Application Support/RoleBus/`.

**Hide Role Mixes** leaves processing active. Turning the mixer off bypasses processing and saves verified mixes as you open each project. If cleanup is incomplete, leave remaining clips in place and check that the library is writable. **Convert to Native Mix** works on a duplicate. Keep the original, read the report and listen to the copy before sharing it. Do not deliver a copy marked **UNVERIFIED**.

Back up the library with its `__RoleBus` folder. Playback or Share can stop if a saved mix becomes unavailable. After a restart, a deleted hidden mix with no recovery record can look like a new project. [Check the saved settings](Plugins/RolesBasedMixer/README.md) and listen to the exported file, especially any roles you muted.

### Updating or removing SpliceKit

Quit both enhanced Final Cut Pro editions and any running SpliceKit tools. [Check for old ducking scripts](#updating-lua-examples) before reopening them. Choose **SpliceKit → View Releases on GitHub**, open the new app ZIP from [GitHub Releases](https://github.com/latenitefilms/SpliceKit/releases), quit the patcher and replace `SpliceKit.app` in Applications. Open it again. Allow space for a temporary app copy and for any new tools and scripts on their destination drives.

- Choose **Update SpliceKit** or **Repair SpliceKit** to keep your existing enhanced editor, even if the original app has changed or its drive is disconnected. These actions work without a compiler.
- Choose **Rebuild** to make a fresh copy from the changed original. This requires internet access and [Command Line Tools or Xcode](#apple-command-line-tools).
- If two editions have the same filename, SpliceKit stops before replacing the other edition. Select the matching original or use distinct filenames. To find an existing enhanced copy while the original is offline, use **Browse for Final Cut Pro…** or **Choose Another Copy…** and select the app inside `~/Applications/SpliceKit/`.

**Uninstall** moves only the selected enhanced Final Cut Pro copy to the Trash. Your original app, other editions, libraries, scripts and shared tools stay in place.

#### If setup stops

For a reported error, fix the issue and click **Retry**. After an unexpected quit, reopen SpliceKit before opening the enhanced editor, including from Finder. Keep any recovery folders shown in a message.

If a transcription or another tool starts during setup, let it finish and quit any enhanced editors. SpliceKit may pause with the previous files saved. Click **Back** or reopen SpliceKit and follow the option below that appears. Leave the saved folders in place until the installation works and you’ve checked for edits.

If setup rolls back a new Lua script, the message lists a **Recovered Scripts** folder, usually in `~/Library/Application Support/SpliceKit/`. Finish saving and close any open script editors. The `.saved` files there can contain changes made even after rollback. Back them up and compare them with your installed scripts before merging edits. SpliceKit leaves those files outside the folders that load scripts automatically.

| What you see | What to do |
| --- | --- |
| **Repair SpliceKit** | The enhanced copy is still in place. Repair the framework and shared tools before launching it. |
| **Restore SpliceKit** | An update or rebuild stopped while moving the app. Choose **Show Recovery Folder** to locate the saved files. **Restore SpliceKit** verifies the prepared copy and finishes setup without the original app or a compiler. The saved files stay in the recovery folder. |
| **Continue** | For an unfinished first install, choose the original and continue. If Restore can’t verify a saved app, go back, browse to the matching original and choose **Continue** to install again. |

If you can’t locate the original or verify a saved copy, keep the hidden `.SpliceKit-…` folders and records in `~/Applications/SpliceKit/` and any other recovery paths shown. In Finder, press Shift-Command-G, enter that path and press Shift-Command-Period to see hidden items. Leave the files in place and contact support before opening or moving anything inside those folders. Older interruptions may have no record that identifies the right app.

### Updating Lua examples

**Before reopening the enhanced editor, check for the 4.0.1 `audio_ducking.lua` example. It can silence the entire clip.** Its 0 dB setting becomes a constant linear gain of zero. Updates preserve existing scripts, including customized copies. Installing only a new `skutil.lua` cannot fix that old example.

1. Quit the enhanced editor. Back up `~/Library/Application Support/SpliceKit/lua/` outside the scripts folder and any watched directories. Move old ducking scripts out of `auto/` before launch. Scripts there can run at startup or when saved.
2. Check renamed copies in `menu/`, plug-in scripts, REPL history, Run File, MCP and bridge commands, and scripts that call `dofile`, `loadfile` or `require`. The 4.1 bridge recognizes the old example’s call pattern, but a modified or compiled copy can escape detection. Update each shortcut or caller.
3. Use [examples/audio_ducking_4_1.lua](Lua%20Scripts/examples/audio_ducking_4_1.lua) with [lib/skducking_4_1.lua](Lua%20Scripts/lib/skducking_4_1.lua). Check both files against `/Applications/SpliceKit.app/Contents/Resources/Scripts/lua/` or the matching source checkout. Merge your lane, dB and fade settings into the new example. It works independently of an older `skutil.lua`.
4. If you must keep the unversioned entry point, merge both [examples/audio_ducking.lua](Lua%20Scripts/examples/audio_ducking.lua) and [lib/skutil.lua](Lua%20Scripts/lib/skutil.lua) with their updated versions and keep the versioned helper. Reopen the enhanced editor to reload modules.

Try this on a disposable project first. Set `MUSIC_LANE` (default `1`), pause over the connected music clip and run `lua_execute_file("examples/audio_ducking_4_1.lua")` in the Python developer server. It treats every primary-storyline clip except gaps and transitions as dialogue. It converts dB settings to linear gain. The updated pair requires a bridge with `duckingSnapshotVerified`, `duckingSeekVerified` and `volumeCurveVerified`. It binds the dialogue list, music selection, seeks and writes to one project revision. After all points are verified it restores the original playhead under that same guard. If the project changes or a receipt is uncertain, the script stops and reports the number of confirmed points. Check any points already written before retrying.

Both MCP servers accept `at_playhead=true` and an optional `clip_handle` for `set_inspector_property` with property `volume`. Select one clip first. A value of `1` is unity and `0.5` is about −6 dB. Omitting `at_playhead` keeps the whole-clip volume operation.

---

### Developer deployment and recovery

Save your edits and close enhanced Final Cut Pro copies and shared tools before using `make -f Scripts/Makefile deploy`. With two enhanced editions installed, pass the exact copy you intend to update. Renamed copies under `~/Applications/SpliceKit` work too.

```sh
make -f Scripts/Makefile deploy MODDED_APP="$HOME/Applications/SpliceKit/Final Cut Pro Creator Studio.app"
```

Use the `launch` target to open the same verified app after deployment. The Python developer server’s `deploy_and_restart()` asks a running enhanced editor to quit normally after checking its bridge PID. For two closed copies, specify `edition="standard"` or `edition="creator"`. Close any save dialog yourself. Existing Lua files and media helpers (`yt-dlp`, `ffmpeg`, `ffprobe`) stay in place. Keep the enhanced app and its companion destinations on the same volume and allow space for a separate copy.

The Patcher and developer commands share a persistent `.splicekit-install.lock`. Leave that file in place. If a command reports contention, wait for the other operation to finish and retry. For a pending Patcher installation, reopen SpliceKit to finish recovery.

If developer deployment reports an incomplete rollback or leaves `~/Applications/SpliceKit/.SpliceKit-deploy-pending`, keep that directory intact. Quit both enhanced editors and shared tools, then run `make -f Scripts/Makefile recover-deploy` from this checkout. This restores only the recorded originals whose identities can be verified. On success the command prints the path of a retained recovery archive. Check the restored installation before retrying. If recovery cannot verify a file, leave the marker and backups in place and contact support with the exact error.

Keep the installed app and its plug-ins unchanged until deployment finishes. Deployment checks files inside both copies of the app. If a resource changes, keep both paths in the error message, including any hidden `.SpliceKit-deploy-…` folder. A conflict during preparation leaves the original in place. Back up any edits and finish saving before you retry. If a recovery record exists, follow the recovery steps above first.

If a newly installed Lua script changes before rollback, deployment reports its path and retains the incoming copy and journal. Preserve the edited script outside the installation, recovery and watched directories, then move it out of the reported public location before running recovery again. Review the retained scripts in the printed archive before merging any edits back. Automatic rollback can also leave a small archive for scripts that were open in another editor.

---

## Connect It to Claude (or any MCP client)

In the patcher, choose **Set Up MCP for a Project…** to create a `.mcp.json` pointing to the bundled Swift server. You can also configure your client directly. The server communicates over standard input and output. Tool discovery works with Final Cut Pro closed. Open the patched copy of Final Cut Pro to use editing tools.

```json
{
  "mcpServers": {
    "splicekit": {
      "command": "/Applications/SpliceKit.app/Contents/Resources/mcp/splicekit-mcp"
    }
  }
}
```

**Building in Xcode.** Build the `SpliceKit` scheme in `Patcher/SpliceKit.xcodeproj`. The build also writes `build/mcp/splicekit-mcp` in the checkout. The included `.mcp.json` uses that executable. For clients started elsewhere, set `command` to its absolute path. From Terminal, `make -f Scripts/Makefile mcp-setup` builds the same server and `make -f Scripts/Makefile mcp-doctor` checks the executable, client configuration, and bridge.

**Editing with MCP.** Update the enhanced editor and client together. [Refresh older transcripts and use the current revision](#text-based-editor) before editing. For a batch, check the receipts for each action before retrying. Blade and marker times are offsets from project start. Seek and range times use the absolute timeline clock.

**Import and export.** An `accepted` import has been handed off. Check the library before trying again. XML and FlexMusic exports create a new file by default. Replacing a supported existing file requires a compatible bridge and `replace_existing=true`. If a reply is missing or incomplete, [check both versions](#recovering-a-replaced-export).

**Optional OpenTimelineIO adapters.** FCPXML import and export and supported single-timeline OTIO JSON imports run natively with a matching bridge. Other interchange operations, including OTIO export, EDL, and AAF, use an external adapter. The checkout includes `MCP/otio-adapter`. Install OpenTimelineIO and the format adapters in `~/.venvs/splicekit-otio`, or set `SPLICEKIT_OTIO_PYTHON` to the interpreter for an existing environment. To use it from the installed app and Final Cut Pro’s menus, link the checkout executable at `~/.local/bin/splicekit-otio-adapter`. An MCP client can also set `SPLICEKIT_OTIO_ADAPTER` to the executable’s absolute path. When **File → Import OpenTimelineIO** passes a file with relative media URLs to the adapter, it writes a temporary hidden copy beside the file. Use a writable folder or absolute media URLs. Older MCP client configurations that point to `server.py` inside the app should use `splicekit-mcp` as shown above.

**Optional Gemma engine.** Start a compatible local Gemma model server at `http://localhost:8080` before selecting Gemma in the command palette. SpliceKit connects over HTTP.

**Developer tools.** The checkout retains the 220-tool Python MCP entry point, including 31 additional developer commands. To use it, install `MCP/requirements.txt` in a Python 3.10 or later virtual environment, launch that interpreter as the MCP command, and pass the absolute path to `MCP/server.py` as its argument. The Swift editing tools accept the same arguments. Some return their results as JSON instead of formatted text.

---

## What the patcher changes

The enhanced copy keeps the original editor’s bundle ID and can share preferences and libraries with it. SpliceKit no longer sets the editor’s Cloud Content preferences during setup or startup. Existing settings stay in place. Both enhanced editions use the same SpliceKit tools, scripts, plug-ins and local bridge port. Run one enhanced editor at a time. Timeline commands and plug-ins perform real edits in the library you have open. SpliceKit uses private Final Cut Pro APIs, so a Final Cut Pro update can require a compatible SpliceKit build.

SpliceKit writes its logs to `~/Library/Logs/SpliceKit/`. macOS keeps Final Cut Pro crash reports in `~/Library/Logs/DiagnosticReports/`. The patcher’s **Share Logs** button uploads the latest reports to filebin.net when you choose to share them.

For a walkthrough with screenshots, see the [SpliceKit installation guide](https://splicekit.fcp.cafe/installation/).

---

## Building Plugins

If you're here to build things, this is the section for you.

### What's actually happening

SpliceKit injects a dynamic library into a re-signed copy of Final Cut Pro. Once loaded:

- The full ObjC runtime is exposed (78,000+ classes including all private APIs)
- A JSON-RPC 2.0 server listens on `127.0.0.1:9876`
- An MCP server translates tool calls into bridge RPCs
- Flexo, Ozone, TimelineKit, LunaKit, Helium, ProCore — all of FCP's internal frameworks — are reachable via direct `objc_msgSend`
- Crash points around CloudKit / ImagePlayground (which need entitlements a re-signed app doesn't have) are swizzled out

```
┌─────────────────────────────────────────────┐
│  Final Cut Pro (patched copy)               │
│  ┌───────────────────────────────────────┐  │
│  │  SpliceKit.framework (LC_LOAD_DYLIB)  │  │
│  │  ├── Command Palette                  │  │
│  │  ├── JSON-RPC bridge on :9876         │  │
│  │  ├── Plugin loader (hot-reload)       │  │
│  │  └── your plugins here                │  │
│  └───────────┬───────────────────────────┘  │
│              │ objc_msgSend                  │
│  ┌───────────▼───────────────────────────┐  │
│  │  Flexo / Ozone / TimelineKit / ...    │  │
│  └───────────────────────────────────────┘  │
└──────────────────────┬──────────────────────┘
                       │ TCP :9876
        ┌──────────────▼──────────────┐
        │  Swift MCP server or other  │
        │  JSON-RPC clients           │
        └─────────────────────────────┘
```

### Ways to build

- **Native plugins** — see [EditorToolkit](Plugins/EditorToolkit/README.md) for Objective-C plugins and their build settings.
- **Lua, inside FCP** — Ctrl+Opt+L opens a REPL with the `sk` module. Browse the [bundled Lua examples](Lua%20Scripts/examples).
- **Direct JSON-RPC** — any language with a TCP socket can use the bridge. To read its version, run `echo '{"jsonrpc":"2.0","method":"system.version","id":1}' | nc 127.0.0.1 9876`.
- **MCP tools** — expose your plugin's capabilities as MCP tools and any AI client can drive them.
- **Open a PR to SpliceKit itself** — if the thing you built is useful to other editors, send it upstream. The bundled "features" (Text-Based Editor, Silence Remover, LiveCam, Song Cut, etc.) all started as plugins. Fork the repo, drop your plugin in `Plugins/` or `Sources/`, and open a [pull request](https://github.com/latenitefilms/SpliceKit/pulls) — community plugins are how SpliceKit grows.

### Key FCP internals worth knowing

| Class | Methods | Purpose |
|-------|---------|---------|
| `FFAnchoredTimelineModule` | 1435 | Primary timeline controller |
| `FFAnchoredSequence` | 1074 | Timeline data model |
| `FFLibrary` / `FFLibraryDocument` | 203 / 231 | Library management |
| `FFEditActionMgr` | 42 | Edit command dispatcher |
| `FFPlayer` | 228 | Playback engine |
| `PEAppController` | 484 | App controller |

| Prefix | Framework | Classes |
|--------|-----------|---------|
| FF | Flexo — core engine, timeline, editing | 2849 |
| OZ | Ozone — effects, compositing, color | 841 |
| PE | ProEditor — app controller, windows | 271 |
| LK | LunaKit — UI framework | 220 |
| TK | TimelineKit — timeline UI | 111 |
| IX | Interchange — FCPXML import/export | 155 |

### Build from source

Install full Xcode and open it once to finish setup. Building the patcher uses Xcode’s project build tools. The [standalone Command Line Tools](#apple-command-line-tools) are enough for the optional source plug-ins.

```bash
git clone https://github.com/latenitefilms/SpliceKit.git
cd SpliceKit
open Patcher/SpliceKit.xcodeproj
```

The first build resolves the Swift packages and downloads Lua 5.4.9. It verifies the Lua archive’s SHA-256 and links Lua into the universal SpliceKit dylib. Subsequent builds reuse the copy under `build/`. To build offline, cache the resolved Swift packages and supply a local Lua archive with the Xcode build setting `LUA_URL=file:///absolute/path/to/lua-5.4.9.tar.gz`.

Build the **SpliceKit** scheme in Xcode. Both Debug and Release build without Python. Release builds the MCP server and both transcription helpers for Apple silicon and Intel. Xcode invokes `Scripts/Makefile` for the bridge and companion executables.

Release builds omit any local `build/insert_dylib` helper, including on incremental builds. A Debug build for local development can still bundle it. New installations and rebuilds from the release app use the [on-demand setup helper](#apple-command-line-tools).

From the checkout root, run the native bridge and standalone mixer client fixtures with `make -f Scripts/Makefile test-native`, the Swift MCP tests with `swift test --package-path MCP` and the optional development suite with `python3 -m unittest discover -s Tests`. For optional timeline conversion coverage, follow the [FCPXML fixture setup](Tests/fixtures/upstream_otio_fcpxml/README.md). Run `lua Tests/audio_ducking.lua` with Lua 5.4 to check the example against a mock bridge. The optional [Roles Based Mixer has a separate test suite](Plugins/RolesBasedMixer/#test-the-mixer-locally).

The programs in `Tests/live/` require a running Final Cut Pro and can change projects and settings. Use a disposable setup. The AI suite requests action plans from the standard engine. A single query using `--engine agentic` or `--engine gemma` requires `--execute` because those engines can perform edits.

Set **Version** and **Build** under the SpliceKit target’s **General → Identity** settings in Xcode. The app and native bridge use Version. Increase Build for each release.

For a public release, choose **Product → Archive** in Xcode and export the app through Organizer. Publish the signed, notarized app in a ZIP archive on GitHub Releases with the version’s notes from the [changelog](CHANGELOG.md).

---

## Community

- **Questions, help, feature requests**: [FCP Cafe Discord](https://discord.com/invite/HD3FPc4Azu) (SpliceKit channels)
- **Bug reports**: [GitHub Issues](https://github.com/latenitefilms/SpliceKit/issues)
- **Features, videos, FAQ**: [splicekit.fcp.cafe](https://splicekit.fcp.cafe)

There's a long tradition of community modding projects getting adopted back into the official products they extend. If SpliceKit helps push Final Cut Pro forward, everyone wins.

---

## License

[MIT](LICENSE.md). Use it, modify it, ship your own plugins with it.

Onwards & upwards 🥳
