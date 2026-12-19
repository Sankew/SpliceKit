#!/usr/bin/env python3
"""
SpliceKit's optional Python MCP server for development and runtime inspection.

This is the MCP (Model Context Protocol) server that Claude and other AI tools
talk to. It exposes FCP's entire editing API as MCP tools. Under the hood, each
tool just sends a JSON-RPC request to the SpliceKit dylib running inside FCP's
process (127.0.0.1:9876) and returns the result.

The tools are intentionally verbose in their docstrings because that's what the
AI model sees when deciding which tool to use and how to call it.
"""

from __future__ import annotations

import socket
import json
import sys
import time
import functools
import math
import os
import re
import stat
import tempfile
import threading
import uuid
import xml.etree.ElementTree as ET
from fractions import Fraction
from pathlib import Path
import shlex

try:
    from mcp.server.fastmcp import FastMCP
except ModuleNotFoundError as exc:
    if exc.name and exc.name.split(".")[0] == "mcp":
        sys.stderr.write(
            "\n[splicekit-mcp] The `mcp` Python package is not installed for "
            f"this interpreter ({sys.executable}).\n"
            "To use the Python developer server, install its dependencies:\n\n"
            "    python3 -m venv ~/.venvs/splicekit-mcp\n"
            "    ~/.venvs/splicekit-mcp/bin/python -m pip install -r "
            f"{shlex.quote(str(Path(__file__).resolve().with_name('requirements.txt')))}\n"
            "Then point your MCP config `command` at "
            "~/.venvs/splicekit-mcp/bin/python.\n\n"
        )
        sys.exit(1)
    raise

try:
    from pydantic import StrictBool
except ImportError:  # Offline callers without the MCP SDK
    StrictBool = bool

SPLICEKIT_HOST = "127.0.0.1"
SPLICEKIT_PORT = 9876

class FailedResult(str):
    """A failure report that can include counts and details of partial edits."""


class SpliceKitMCP(FastMCP):
    async def call_tool(self, name, arguments, **kwargs):
        # Check before the SDK projects arguments onto the function signature.
        # An ignored sibling such as "start" could turn a range into a delete
        # of the entire selection. Only these edit entry points are closed.
        if name in _EDIT_INPUTS and isinstance(arguments, dict):
            if set(arguments) - _EDIT_INPUTS[name]:
                raise BridgeError(f"Unsupported fields for {name}. No action submitted.")
            for field in ("dry_run", "freeze_extend"):
                if field in arguments and type(arguments[field]) is not bool:
                    raise BridgeError(f"{field} must be a Boolean")
        return await super().call_tool(name, arguments, **kwargs)

    def tool(self, *args, **kwargs):
        """Preserve Python callers' text results and signal failures to MCP clients."""
        register = super().tool(*args, **kwargs)

        def decorator(fn):
            @functools.wraps(fn)
            def checked(*args, **kwargs):
                result = fn(*args, **kwargs)
                # The SDK turns exceptions into CallToolResult(isError=True).
                # These prefixes are the developer server's existing error responses.
                if isinstance(result, FailedResult) or (
                        isinstance(result, str) and result.startswith(
                            ("Error:", "Invalid JSON:", "Invalid JSON params:", "SpliceKit NOT connected:"))):
                    raise BridgeError(result)
                return result

            register(checked)
            return fn

        return decorator


_EDIT_INPUTS = {
    "timeline_action": {"action", "dry_run", "freeze_extend"},
    "timeline_navigation_action": {"action"},
    "timeline_edit_action": {"action"},
    "timeline_destructive_action": {"action", "dry_run"},
    "history_action": {"action"},
    "execute_command": {"type", "action", "dry_run", "freeze_extend"},
    "batch_timeline_actions": {"actions"},
    "raw_call": {"method", "params"},
}


mcp = SpliceKitMCP(
    "splicekit",
    instructions="""Direct in-process control of Final Cut Pro via injected SpliceKit dylib.
Connects to a JSON-RPC server running INSIDE the FCP process with access to 78,000+ ObjC classes.
All operations are fully programmatic - no AppleScript, no UI automation.

## Standard Workflow
Use a single batch_timeline_actions request for a selection and its dependent edit.
Blade and marker times are relative to project start. Seek and range use absolute project seconds.
Inspect a failed or uncertain edit before continuing. Never replay it automatically.
1. bridge_status() -- verify FCP is running and connected
2. open_project("My Project") -- load a project by name
3. get_timeline_clips() -- see what's in the timeline (items, handles, durations)
4. Perform actions using timeline_action() and playback_action()
5. verify_action() -- confirm the edit took effect by comparing state snapshots
6. capture_timeline() -- screenshot the timeline to visually verify clip layout
7. capture_viewer() -- screenshot the viewer to visually verify canvas output

## Visual Verification
Use capture_viewer() and capture_timeline() to take PNG screenshots of FCP.
These capture GPU/Metal content directly — FCP does not need to be in the foreground.
- After effects, color, titles, captions → capture_viewer() to check the canvas
- After blade cuts, markers, rearrangement → capture_timeline() to check layout
Read the saved PNG to visually confirm the result.

## IMPORTANT: Opening a Project
Use open_project(name, event) to find and load a project by name:
  open_project("My Project")                 -- find by name
  open_project("Edit v2", event="4-5-26")    -- filter by event too

Or manually if needed:
  1. call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
  2. Navigate: array -> library -> _deepLoadedSequences -> allObjects
  3. Find a sequence with hasContainedItems == true
  4. Get editor container via NSApp -> delegate -> activeEditorContainer
  5. Call loadEditorForSequence: on the container with the sequence handle

## Dual Timeline
Use the dual_timeline_* tools to open a floating second editor window:
  - dual_timeline_open() -- load the primary sequence into the secondary window
  - dual_timeline_sync_root() -- match the primary editor's current root
  - dual_timeline_open_selected_in_secondary() -- open the selected compound/multicam on the other side
  - dual_timeline_focus("primary"/"secondary") -- route commands to a specific editor
  - dual_timeline_close() -- close the floating secondary window

## Positioning the Playhead
Use playback_action() to navigate before performing edits:
  - goToStart, goToEnd -- jump to boundaries
  - nextFrame, prevFrame -- single frame steps (1/24s at 24fps)
  - nextFrame10, prevFrame10 -- 10-frame jumps
  - For precise positioning, use seek_to_time(seconds). Repeated frame moves use a single seek.
    (72 frames = 3 seconds at 24fps)

## Timeline Actions (timeline_action)
Blade: blade, bladeAll
Markers: addMarker, addTodoMarker, addChapterMarker, deleteMarker, nextMarker, previousMarker
Transitions: addTransition
Navigation: nextEdit, previousEdit, selectClipAtPlayhead, selectToPlayhead
Selection: selectAll, deselectAll
Edit: delete, cut, copy, paste, undo, redo
Insert: insertGap
Trim: trimToPlayhead
Color: addColorBoard, addColorWheels, addColorCurves, addColorAdjustment,
       addHueSaturation, addEnhanceLightAndColor
Volume: adjustVolumeUp, adjustVolumeDown
Titles: addBasicTitle, addBasicLowerThird
Speed: retimeNormal, retimeFast2x, retimeFast4x, retimeFast8x, retimeFast20x,
       retimeSlow50, retimeSlow25, retimeSlow10, retimeReverse, retimeHold,
       freezeFrame, retimeBladeSpeed
Keyframes: addKeyframe, deleteKeyframes, removeAllKeyframesFromClip, nextKeyframe, previousKeyframe
Other: solo, disable, createCompoundClip, autoReframe, exportXML, shareSelection

## IMPORTANT: Selection Before Actions
Many actions require a clip to be selected first:
  1. Navigate to position: playback_action("goToStart") then step frames
  2. Select: timeline_action("selectClipAtPlayhead")
  3. Then apply: timeline_action("addColorBoard") or timeline_action("retimeSlow50")
  Undo with: timeline_action("undo")

## Playback (playback_action)
playPause, goToStart, goToEnd, nextFrame, prevFrame, nextFrame10, prevFrame10

## Batch Operations
Use batch_timeline_actions() for multi-step sequences:
  '[{"type":"playback","action":"goToStart"},
    {"type":"playback","action":"nextFrame","repeat":72},
    {"type":"timeline","action":"blade"},
    {"type":"playback","action":"nextFrame","repeat":48},
    {"type":"timeline","action":"blade"}]'

## Timeline Data Model
FCP uses a spine model: sequence -> primaryObject (collection) -> items
Items are FFAnchoredMediaComponent (clips), FFAnchoredTransition, etc.
get_timeline_clips() handles this automatically and returns handles for each item.

## Useful Findings
- Transition requests at a cut often target the right-hand clip with before=YES and after=NO.
  That still means "apply the transition on the cut before this clip", not "apply it to the
  clip's leading edge as a one-sided effect".
- The UI trim actions trimToPlayhead, trimStart, and trimEnd are coarse and mode-dependent.
  They are fine for interactive edits but poor for building exact repro cases.
- For model-level selection work, create NSArray handles explicitly. Example:
  arr = call_method_with_args("NSArray", "arrayWithObject:",
      '[{"type":"handle","value":"obj_7"}]', class_method=True, return_handle=True)
  call_method_with_args("obj_timeline", "setSelectedItems:",
      f'[{{"type":"handle","value":"{arr_handle}"}}]', class_method=False)
- Be careful with selectors that expose out-pointers such as error:, askedRetry:, or similar.
  call_method_with_args() passes raw pointers through NSInvocation. Passing nil is only safe if
  the target selector tolerates a null out pointer.
- Known hazard: FFAnchoredSequence actionTrimDuration:forEdits:isDelta:error: can crash Final Cut
  when the trim is rejected and error: is null. Do not use it as a probing tool through
  call_method_with_args() unless you have a safe wrapper that owns the NSError** path.

## FCPXML for Complex Edits
For creating entire projects with gaps, titles, markers:
  xml = generate_fcpxml(items='[{"type":"gap","duration":5},{"type":"title","text":"Hello","duration":3}]')
  import_fcpxml(xml, internal=True)  # imports without restart

## Object Handles for Deep Access
  call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
  # Returns {"handle": "obj_1", "class": "..."} -- pass handle to subsequent calls
  call_method_with_args("obj_1", "objectAtIndex:", '[{"type":"int","value":0}]', false, true)
  # Always release when done: manage_handles(action="release_all")

## FlexMusic (Dynamic Soundtrack)
flexmusic_list_songs() -- browse available songs
flexmusic_get_song(song_uid) -- detailed song info
flexmusic_get_timing(song_uid, duration_seconds) -- beat/bar/section timestamps
flexmusic_render_to_file(song_uid, duration_seconds, output_path) -- render to audio
flexmusic_add_to_timeline(song_uid) -- add music to timeline

## Montage Maker
montage_analyze_clips() -- score clips for montage
montage_plan_edit(beats, clips, style) -- create edit plan from timing + clips
montage_assemble(edit_plan, project_name, song_file) -- build timeline from plan
montage_auto(song_uid, event_name, style) -- one-shot auto-montage
sync_clips_to_song_beats() -- selected-song beat sync for current timeline clips
assemble_random_clips_to_song_beats() -- build a random browser-clip cut to a selected song beat map
build_song_cut() -- one-shot song-based random primary-storyline cut with pacing presets
"""
)


READ_ONLY = {
    "readOnlyHint": True,
    "destructiveHint": False,
    "idempotentHint": True,
    "openWorldHint": False,
}

LOCAL_WRITE = {
    "readOnlyHint": False,
    "destructiveHint": False,
    "idempotentHint": False,
    "openWorldHint": False,
}

DESTRUCTIVE_LOCAL_WRITE = {
    "readOnlyHint": False,
    "destructiveHint": True,
    "idempotentHint": False,
    "openWorldHint": False,
}

READ_ONLY_TOOLS = {
    "bridge_status",
    "background_render_status",
    "dual_timeline_status",
    "get_timeline_clips",
    "get_selected_clips",
    "verify_action",
    "get_object_property",
    "generate_fcpxml",
    "get_clip_effects",
    "analyze_timeline",
    "get_active_libraries",
    "is_library_updating",
    "get_classes",
    "get_methods",
    "get_properties",
    "get_ivars",
    "get_protocols",
    "get_superchain",
    "explore_class",
    "search_methods",
    "get_transcript",
    "search_transcript",
    "list_effects",
    "list_transitions",
    "search_commands",
    "get_livecam_status",
    "visionpro_status",
    "visionpro_list_clients",
    "list_menus",
    "get_inspector_properties",
    "get_title_text",
    "verify_captions",
    "get_playhead_position",
    "detect_dialog",
    "get_viewer_zoom",
    "get_bridge_options",
    "detect_scene_changes",
    "detect_beats",
    "analyze_song_structure",
    "toggle_structure_blocks",
    "get_sections",
    "flexmusic_list_songs",
    "flexmusic_get_song",
    "flexmusic_get_timing",
    "montage_analyze_clips",
    "montage_plan_edit",
    "debug_get_config",
    "dump_runtime_metadata",
    "list_loaded_images",
    "get_image_sections",
    "get_image_symbols",
    "get_notification_names",
    "debug_threads",
    "debug_eval",
    "browser_list_clips",
    "get_caption_state",
    "get_caption_styles",
    "verify_native_captions",
    "list_handles",
    "inspect_handle",
    "plugin_list",
    "plugin_list_methods",
    "reload_plugin_tools",
    "mixer_get_state",
    "import_url_status",
    "bridge_alive",
    "bridge_describe",
    "bridge_safety_tags",
    "events_subscribe",
    "events_unsubscribe",
    "events_status",
    "async_status",
}

DESTRUCTIVE_TOOLS = {
    "timeline_action",
    "timeline_destructive_action",
    "history_action",
    "batch_export",
    "call_method",
    "call_method_with_args",
    "set_object_property",
    "import_fcpxml",
    "import_otio",
    "export_xml",
    "export_otio",
    "batch_timeline_actions",
    "delete_transcript_words",
    "move_transcript_words",
    "delete_transcript_silences",
    "blade_at_times",
    "trim_clips_to_beats",
    "sync_clips_to_song_beats",
    "assemble_random_clips_to_song_beats",
    "build_song_cut",
    "apply_effect",
    "apply_transition",
    "apply_transition_to_all_clips",
    "batch_apply_effect",
    "batch_color_correct",
    "execute_command",
    "ai_command",
    "execute_menu_command",
    "set_inspector_property",
    "share_project",
    "create_project",
    "create_event",
    "create_library",
    "click_dialog_button",
    "fill_dialog_field",
    "toggle_dialog_checkbox",
    "select_dialog_popup",
    "dismiss_dialog",
    "flexmusic_render_to_file",
    "flexmusic_add_to_timeline",
    "montage_assemble",
    "montage_auto",
    "debug_set_config",
    "debug_reset_config",
    "debug_enable_preset",
    "debug_load_plugin",
    "direct_timeline_action",
    "browser_append_clip",
    "import_media",
    "paste_fcpxml",
    "stabilize_subject",
    "insert_title",
    "generate_captions",
    "export_captions_srt",
    "export_captions_txt",
    "generate_native_captions",
    "blade_scene_changes",
    "beat_sync_blade",
    "song_structure_blocks",
    "song_structure_sections",
    "remove_structure_blocks",
    "hide_sections",
    "ai_command_gemma",
    "deploy_and_restart",
    "lua_execute",
    "lua_execute_file",
    "lua_reset",
    "lua_watch",
    "raw_call",
    "mixer_set_volume",
    "mixer_set_all_volumes",
    "mixer_apply_bus_effect",
    "mixer_set_bus_effect_enabled",
    "mixer_remove_bus_effect",
    "import_url",
    "cancel_import_url",
}

IDEMPOTENT_LOCAL_WRITE_TOOLS = {
    "seek_to_time",
    "set_timeline_range",
    "set_silence_threshold",
    "set_viewer_zoom",
    "set_bridge_option",
    "set_bridge_option_value",
    "set_workspace",
    "select_tool",
    "assign_role",
    "set_transcript_engine",
    "open_project",
    "select_clip_in_lane",
    "mixer_volume_begin",
    "mixer_volume_end",
    "open_livecam",
    "close_livecam",
}

CUSTOM_TOOL_TITLES = {
    "bridge_status": "Bridge Status",
    "background_render_status": "Background Render Status",
    "background_render_control": "Background Render Control",
    "get_timeline_clips": "Get Timeline Clips",
    "get_selected_clips": "Get Selected Clips",
    "set_timeline_range": "Set Timeline Range",
    "batch_export": "Batch Export Clips",
    "verify_action": "Verify Timeline Action",
    "call_method_with_args": "Call Method With Args",
    "manage_handles": "Manage Object Handles",
    "list_handles": "List Object Handles",
    "inspect_handle": "Inspect Object Handle",
    "release_handle": "Release Object Handle",
    "release_all_handles": "Release All Handles",
    "get_object_property": "Get Object Property",
    "set_object_property": "Set Object Property",
    "import_fcpxml": "Import FCPXML",
    "generate_fcpxml": "Generate FCPXML",
    "batch_timeline_actions": "Batch Timeline Actions",
    "import_srt_as_markers": "Import SRT As Markers",
    "blade_at_times": "Blade At Times",
    "trim_clips_to_beats": "Trim Clips To Beats",
    "sync_clips_to_song_beats": "Sync Clips To Song Beats",
    "assemble_random_clips_to_song_beats": "Assemble Random Clips To Song Beats",
    "build_song_cut": "Build Song Cut",
    "open_project": "Open Project",
    "select_clip_in_lane": "Select Clip In Lane",
    "capture_viewer": "Capture Viewer",
    "capture_timeline": "Capture Timeline",
    "capture_inspector": "Capture Inspector",
    "export_xml": "Export FCPXML",
    "export_otio": "Export OpenTimelineIO",
    "import_otio": "Import OpenTimelineIO",
    "is_library_updating": "Check Library Updating",
    "search_methods": "Search Methods",
    "raw_call": "Raw JSON-RPC Call",
    "ai_command_gemma": "AI Command Gemma",
    "delete_transcript_words": "Delete Transcript Words",
    "move_transcript_words": "Move Transcript Words",
    "close_transcript": "Close Transcript Panel",
    "search_transcript": "Search Transcript",
    "open_livecam": "Open LiveCam",
    "close_livecam": "Close LiveCam",
    "get_livecam_status": "Get LiveCam Status",
    "visionpro_status": "Vision Pro Status",
    "visionpro_open_panel": "Open Vision Pro Panel",
    "visionpro_close_panel": "Close Vision Pro Panel",
    "visionpro_start": "Start Vision Pro Discovery",
    "visionpro_stop": "Stop Vision Pro Discovery",
    "visionpro_list_clients": "List Vision Pro Clients",
    "visionpro_connect": "Connect to Vision Pro",
    "visionpro_disconnect": "Disconnect Vision Pro",
    "visionpro_load_aime": "Load Vision Pro AIME Metadata",
    "visionpro_send_aime": "Send AIME to Vision Pro",
    "visionpro_export_aime": "Export Vision Pro AIME",
    "visionpro_set_camera": "Set Vision Pro Camera",
    "visionpro_set_camera_calibration": "Set Vision Pro Camera Calibration",
    "visionpro_remove_camera": "Remove Vision Pro Camera",
    "visionpro_send_mask": "Send Vision Pro Camera Mask",
    "visionpro_set_max_clients": "Set Vision Pro Max Clients",
    "delete_transcript_silences": "Delete Transcript Silences",
    "set_silence_threshold": "Set Silence Threshold",
    "show_command_palette": "Show Command Palette",
    "hide_command_palette": "Hide Command Palette",
    "ai_command": "AI Command",
    "execute_menu_command": "Execute Menu Command",
    "get_inspector_properties": "Get Inspector Properties",
    "set_inspector_property": "Set Inspector Property",
    "get_title_text": "Get Title Text",
    "toggle_panel": "Toggle Panel",
    "get_playhead_position": "Get Playhead Position",
    "detect_dialog": "Detect Dialog",
    "click_dialog_button": "Click Dialog Button",
    "fill_dialog_field": "Fill Dialog Field",
    "toggle_dialog_checkbox": "Toggle Dialog Checkbox",
    "select_dialog_popup": "Select Dialog Popup",
    "dismiss_dialog": "Dismiss Dialog",
    "get_viewer_zoom": "Get Viewer Zoom",
    "set_viewer_zoom": "Set Viewer Zoom",
    "get_bridge_options": "Get Bridge Options",
    "set_bridge_option": "Set Bridge Option",
    "set_bridge_option_value": "Set Bridge Option Value",
    "apply_transition_to_all_clips": "Apply Transition To All Clips",
    "batch_apply_effect": "Batch Apply Effect",
    "batch_color_correct": "Batch Color Correct",
    "detect_beats": "Detect Beats",
    "analyze_song_structure": "Analyze Song Structure",
    "beat_sync_blade": "Beat Sync Blade",
    "song_structure_blocks": "Song Structure Blocks",
    "song_structure_sections": "Song Structure Sections",
    "toggle_structure_blocks": "Toggle Structure Blocks",
    "remove_structure_blocks": "Remove Structure Blocks",
    "get_sections": "Get Sections",
    "hide_sections": "Hide Sections",
    "flexmusic_list_songs": "List FlexMusic Songs",
    "flexmusic_get_song": "Get FlexMusic Song",
    "flexmusic_get_timing": "Get FlexMusic Timing",
    "flexmusic_render_to_file": "Render FlexMusic To File",
    "flexmusic_add_to_timeline": "Add FlexMusic To Timeline",
    "montage_analyze_clips": "Analyze Montage Clips",
    "montage_plan_edit": "Plan Montage Edit",
    "montage_assemble": "Assemble Montage",
    "montage_auto": "Auto Montage",
    "debug_get_config": "Get Debug Config",
    "debug_set_config": "Set Debug Config",
    "debug_reset_config": "Reset Debug Config",
    "debug_enable_preset": "Enable Debug Preset",
    "debug_start_framerate_monitor": "Start Framerate Monitor",
    "debug_stop_framerate_monitor": "Stop Framerate Monitor",
    "dump_runtime_metadata": "Dump Runtime Metadata",
    "list_loaded_images": "List Loaded Images",
    "get_image_sections": "Get Image Sections",
    "get_image_symbols": "Get Image Symbols",
    "get_notification_names": "Get Notification Names",
    "debug_trace_method": "Trace Method",
    "debug_watch": "Watch Property Changes",
    "debug_crash_handler": "Crash Handler",
    "debug_eval": "Evaluate Debug Expression",
    "debug_load_plugin": "Load Debug Plugin",
    "debug_observe_notification": "Observe Notifications",
    "direct_timeline_action": "Direct Timeline Action",
    "browser_list_clips": "List Browser Clips",
    "browser_append_clip": "Append Browser Clip",
    "import_media": "Import Media Files",
    "paste_fcpxml": "Paste FCPXML",
    "stabilize_subject": "Stabilize Subject",
    "insert_title": "Insert Title",
    "set_transcript_engine": "Set Transcript Engine",
    "import_url": "Import Media URL",
    "import_url_status": "URL Import Status",
    "cancel_import_url": "Cancel URL Import",
    "open_captions": "Open Captions Panel",
    "close_captions": "Close Captions Panel",
    "get_caption_state": "Get Caption State",
    "get_caption_styles": "Get Caption Styles",
    "set_caption_style": "Set Caption Style",
    "set_caption_grouping": "Set Caption Grouping",
    "generate_captions": "Generate Captions",
    "export_captions_srt": "Export Captions SRT",
    "export_captions_txt": "Export Captions Text",
    "set_caption_words": "Set Caption Words",
    "generate_native_captions": "Generate Native Captions",
    "verify_native_captions": "Verify Native Captions",
    "mark_scene_changes": "Mark Scene Changes",
    "blade_scene_changes": "Blade Scene Changes",
    "timeline_navigation_action": "Timeline Navigation Action",
    "timeline_edit_action": "Timeline Edit Action",
    "timeline_destructive_action": "Timeline Destructive Action",
    "history_action": "Timeline History Action",
    "deploy_and_restart": "Deploy And Restart FCP",
    "lua_execute": "Execute Lua Code",
    "lua_execute_file": "Execute Lua File",
    "lua_reset": "Reset Lua VM",
    "lua_watch": "Watch Lua Files",
    "lua_state": "Get Lua State",
}

TIMELINE_NAVIGATION_ACTIONS = {
    "nextEdit", "previousEdit", "nextMarker", "previousMarker",
    "nextKeyframe", "previousKeyframe",
    "selectClipAtPlayhead", "selectToPlayhead", "selectAll", "deselectAll",
    "showVideoAnimation", "showAudioAnimation", "soloAnimation",
    "showTrackingEditor", "showCinematicEditor", "showMagneticMaskEditor",
    "enableBeatDetection",
    "showPrecisionEditor", "showAudioLanes", "expandSubroles",
    "showDuplicateRanges", "showKeywordEditor", "togglePrecisionEditor",
    "toggleSnapping", "toggleSkimming", "toggleClipSkimming",
    "toggleAudioSkimming", "toggleInspector", "toggleTimeline",
    "toggleTimelineIndex", "toggleInspectorHeight", "beatDetectionGrid",
    "timelineScrolling", "enterFullScreen", "timelineHistoryBack",
    "timelineHistoryForward", "zoomToFit", "zoomIn", "zoomOut",
    "verticalZoomToFit", "zoomToSamples", "goToInspector", "goToTimeline",
    "goToViewer", "goToColorBoard", "selectNextItem", "selectUpperItem",
}

TIMELINE_EDIT_ACTIONS = {
    "addMarker", "addTodoMarker", "addChapterMarker", "addTransition",
    "copy", "paste", "pasteAsConnected", "pasteEffects",
    "pasteAttributes", "removeAttributes", "copyAttributes", "copyTimecode",
    "connectToPrimaryStoryline", "insertEdit", "appendEdit", "insertGap",
    "insertPlaceholder", "addAdjustmentClip", "addColorBoard", "addColorWheels",
    "addColorCurves", "addColorAdjustment", "addHueSaturation",
    "addEnhanceLightAndColor", "balanceColor", "matchColor",
    "addMagneticMask", "smartConform", "adjustVolumeUp", "adjustVolumeDown",
    "expandAudio", "expandAudioComponents", "addChannelEQ", "enhanceAudio",
    "matchAudio", "detachAudio", "addBasicTitle", "addBasicLowerThird",
    "addKeyframe",
    "favorite", "reject", "unrate", "setRangeStart", "setRangeEnd",
    "clearRange", "setClipRange", "solo", "disable", "createCompoundClip",
    "autoReframe", "synchronizeClips", "openClip", "renameClip",
    "addToSoloedClips", "referenceNewParentClip", "changeDuration",
    "createStoryline", "liftFromPrimaryStoryline", "createAudition",
    "finalizeAudition", "nextAuditionPick", "previousAuditionPick",
    "addCaption", "createMulticamClip", "addKeywordGroup1", "addKeywordGroup2",
    "addKeywordGroup3", "addKeywordGroup4", "addKeywordGroup5",
    "addKeywordGroup6", "addKeywordGroup7", "nextColorEffect",
    "previousColorEffect", "resetColorBoard", "toggleAllColorOff",
    "alignAudioToVideo", "volumeMute", "addDefaultAudioEffect",
    "addDefaultVideoEffect", "applyAudioFades", "makeClipsUnique",
    "enableDisable", "transcodeMedia", "pasteAllAttributes", "duplicateProject", "snapshotProject",
    "projectProperties", "libraryProperties", "consolidateEventMedia",
    "mergeEvents", "renderSelection", "renderAll", "exportXML",
    "shareSelection", "find", "findAndReplaceTitle", "revealInBrowser",
    "revealProjectInBrowser", "revealInFinder", "analyzeAndFix",
    "backgroundTasks", "recordVoiceover", "editRoles", "addVideoGenerator",
}

TIMELINE_DESTRUCTIVE_ACTIONS = {
    "blade", "bladeAll", "deleteMarker", "deleteMarkersInSelection",
    "delete", "cut", "replaceWithGap", "overwriteEdit", "trimToPlayhead",
    "extendEditToPlayhead", "trimStart", "trimEnd", "joinClips", "nudgeLeft",
    "nudgeRight", "nudgeUp", "nudgeDown", "retimeNormal", "retimeFast2x",
    "retimeFast4x", "retimeFast8x", "retimeFast20x", "retimeSlow50",
    "retimeSlow25", "retimeSlow10", "retimeReverse", "retimeHold",
    "freezeFrame", "retimeBladeSpeed", "retimeSpeedRampToZero",
    "retimeSpeedRampFromZero", "deleteKeyframes", "removeAllKeyframesFromClip",
    "breakApartClipItems",
    "removeEffects", "overwriteToPrimaryStoryline", "collapseToConnectedStoryline",
    "splitCaption", "resolveOverlaps", "toggleSelectedEffectsOff",
    "toggleDuplicateDetection", "insertEditAudio", "insertEditVideo",
    "appendEditAudio", "appendEditVideo", "overwriteEditAudio",
    "overwriteEditVideo", "connectEditAudio", "connectEditVideo",
    "connectEditBacktimed", "avEditModeAudio", "avEditModeVideo",
    "avEditModeBoth", "replaceFromStart", "replaceFromEnd", "replaceWhole",
    "retimeCustomSpeed", "retimeInstantReplayHalf", "retimeInstantReplayQuarter",
    "retimeReset", "retimeOpticalFlow", "retimeFrameBlending",
    "retimeFloorFrame", "removeAllKeywords", "removeAnalysisKeywords",
    "closeLibrary", "deleteGeneratedFiles", "moveToTrash", "hideClip",
}

TIMELINE_HISTORY_ACTIONS = {
    "undo", "redo",
}


def _titleize_tool_name(name: str) -> str:
    return " ".join(part.upper() if part in {"ai", "fcpxml", "srt"} else part.capitalize()
                    for part in name.split("_"))


def _tool_annotations(name: str) -> dict:
    if name in READ_ONLY_TOOLS:
        annotations = dict(READ_ONLY)
    elif name in DESTRUCTIVE_TOOLS:
        annotations = dict(DESTRUCTIVE_LOCAL_WRITE)
    else:
        annotations = dict(LOCAL_WRITE)

    if name in IDEMPOTENT_LOCAL_WRITE_TOOLS:
        annotations["idempotentHint"] = True

    annotations["title"] = CUSTOM_TOOL_TITLES.get(name, _titleize_tool_name(name))
    return annotations


def _handle_management_response(action: str, handle: str = "") -> str:
    if action == "list":
        r = bridge.call("object.list")
    elif action == "inspect" and handle:
        r = bridge.call("object.get", handle=handle)
    elif action == "release" and handle:
        r = bridge.call("object.release", handle=handle)
    elif action == "release_all":
        r = bridge.call("object.release", all=True)
    else:
        return "Usage: manage_handles(action='list|inspect|release|release_all', handle='obj_N')"

    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


class BridgeConnection:
    """Persistent TCP connection to the SpliceKit JSON-RPC server inside FCP.

    Keeps the socket open between calls so we don't pay the connect overhead
    on every tool invocation. Auto-reconnects if the connection drops (FCP
    restarted, socket timed out, etc).
    """

    def __init__(self):
        self._lock = threading.RLock()
        self.sock = None
        self._buf = b""  # leftover bytes from previous recv (newline-delimited protocol)
        self._id = 0     # monotonically increasing JSON-RPC request ID

    def ensure_connected(self):
        if self.sock is None:
            # Publish only connected sockets. A failed startup probe must not
            # leave the first real tool call writing to an unconnected socket.
            self.sock = socket.create_connection((SPLICEKIT_HOST, SPLICEKIT_PORT), timeout=30)
            self._buf = b""

    def close(self):
        with self._lock:
            sock, self.sock = self.sock, None
            self._buf = b""
            if sock is not None:
                sock.close()

    def call(self, method: str, params_dict=None, /, **params) -> dict:
        """Send a JSON-RPC request and wait for the response.

        Accepts params as keyword args OR as a single dict positional arg:
            bridge.call("method", key="value")       # kwargs
            bridge.call("method", {"key": "value"})  # dict

        Returns the result dict on success, or {"error": "..."} on failure.
        Handles connection errors gracefully — the next call will auto-reconnect.
        """
        if params_dict is not None and not isinstance(params_dict, dict):
            return {"error": "Expected a JSON object for bridge parameters"}
        # The persistent connection owns one receive buffer. Serialize the
        # entire exchange so two callers cannot discard one another's replies.
        with self._lock:
            return self._exchange(method, {**(params_dict or {}), **params})

    def guarded_call(self, method, required, **params):
        """Probe on the same connection. A later request must probe again after reconnect."""
        with self._lock:
            version = self.call("system.version")
            capabilities = version.get("capabilities") if not _unconfirmed(version) else None
            if not isinstance(capabilities, dict) or not all(capabilities.get(key) is True for key in required):
                return {"error": f"Update the SpliceKit bridge before {method}. Requires {', '.join(required)}.",
                        "probe": version}
            return self.call(method, **params)

    def _exchange(self, method, params):
        try:
            self.ensure_connected()
        except (ConnectionRefusedError, OSError) as e:
            return {"error": f"Cannot connect to SpliceKit at {SPLICEKIT_HOST}:{SPLICEKIT_PORT}. "
                    f"Is the modded FCP running? Error: {e}"}

        self._id += 1
        expected_id = self._id
        req = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": expected_id})
        try:
            # Protocol: newline-delimited JSON, one request/response per line.
            # The server may also emit unsolicited `method:"event"` frames
            # (JSON-RPC notifications) on the same socket. Those must NOT be
            # consumed as the response. Loop until we see a frame with a
            # matching `id`; drop anything else.
            self.sock.sendall(req.encode() + b"\n")
            while True:
                while b"\n" not in self._buf:
                    chunk = self.sock.recv(16777216)  # 16MB — FCPXML responses can be large
                    if not chunk:
                        self.close()
                        return {"error": "Connection closed by SpliceKit"}
                    self._buf += chunk
                line, self._buf = self._buf.split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    resp = json.loads(line)
                except (UnicodeDecodeError, json.JSONDecodeError):
                    # Corrupt frame — skip it and keep reading
                    continue
                # Skip notifications (no id, or has a method field)
                if not isinstance(resp, dict) or "method" in resp or "id" not in resp:
                    continue
                # Skip responses whose id doesn't match (stale from a prior
                # call that timed out or got interrupted)
                if type(resp["id"]) is not int or resp["id"] != expected_id:
                    continue
                if "error" in resp:
                    error = resp["error"]
                    if method == "inspector.set" and isinstance(error, dict):
                        # Even partial=false means the write failed and the curve was restored.
                        # Keep recovery details separate from the RPC failure they describe.
                        failure = {"error": error.get("message") or "Inspector operation failed"}
                        if "code" in error:
                            failure["code"] = error["code"]
                        if error.get("data") is not None:
                            failure["data"] = error["data"]
                        return failure
                    if method.startswith("mixer.") and isinstance(error, dict):
                        message = error.get("message") or "Mixer operation failed"
                        if error.get("data") is not None:
                            return {"error": message, "data": error["data"]}
                        return {"error": message}
                    return {"error": error}
                if "result" not in resp:
                    return {"error": "Missing bridge result"}
                result = resp["result"]
                if (isinstance(result, dict) and method.startswith(("scene.", "transcript."))
                        and result.get("status") in ("partial", "error")):
                    return {**result, "error": _fmt(result)}
                if isinstance(result, dict) and result.get("status") == "failed" and "error" not in result:
                    return {**result, "error": result.get("message") or "Bridge request failed"}
                return result
        except Exception as e:
            # Never retry here. An edit may already have taken effect.
            self.close()
            return {"error": f"Bridge communication error: {e}"}


bridge = BridgeConnection()  # singleton -- shared by all tool functions below


# -- Helpers used by every tool function --

def _err(r):
    """Check if a bridge response contains an error."""
    return "error" in r


def _fmt(r):
    """Pretty-print a bridge response as indented JSON."""
    return json.dumps(r, indent=2, default=str)


def _unconfirmed(reply):
    return (not isinstance(reply, dict) or "error" in reply
            or reply.get("status") in ("partial", "error", "failed", "cancelled", "canceled")
            or any(reply.get(k) for k in ("warning", "lastError", "partial", "uncertain", "cancelled", "canceled", "failed"))
            or any(k in reply and reply[k] is not True for k in ("ok", "success", "confirmed"))
            or reply.get("failedIndex") is not None or reply.get("failedRepetition") is not None)


def _edit_failure(reply):
    details = dict(reply) if isinstance(reply, dict) else {"reply": reply}
    details["recovery"] = "Edit unconfirmed. Inspect the timeline and read fresh state before any further edit. Do not replay."
    return FailedResult(_fmt(details))


def _call_or_error(method: str, /, **params) -> str:
    """Call the bridge and return formatted JSON, or an error string.

    This is the common pattern used by most tools — call the bridge,
    check for errors, format the result. Having it in one place means
    we don't repeat the same 4 lines in every tool function.
    """
    if method == "timeline.action":
        return _single_action(method, params)
    r = bridge.call(method, **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


class BridgeError(Exception):
    """Raised when a bridge call returns an error."""
    pass


def _call(method: str, /, **params) -> dict:
    """Call the bridge and return the result dict. Raises BridgeError on failure."""
    r = bridge.call(method, **params)
    if _err(r):
        raise BridgeError(r.get("error", str(r)))
    return r


def bridge_tool(fn):
    """Decorator: catches BridgeError and returns 'Error: ...' string.

    Use with _call() to eliminate the repetitive if-_err-return pattern:
        @mcp.tool(annotations=_tool_annotations("my_tool"))
        @bridge_tool
        def my_tool() -> str:
            r = _call("my.method")
            return _fmt(r)
    """
    @functools.wraps(fn)
    def wrapper(*args, **kwargs):
        try:
            return fn(*args, **kwargs)
        except BridgeError as e:
            return f"Error: {e}"
    return wrapper


# ============================================================
# Core Connection & Status
# ============================================================
# The first thing any client should do is call bridge_status() to
# verify FCP is running and the bridge is responsive.

@mcp.tool(annotations=_tool_annotations("bridge_status"))
def bridge_status() -> str:
    """Check if SpliceKit is running and get FCP version info."""
    r = bridge.call("system.version")
    if _err(r):
        return f"SpliceKit NOT connected: {r.get('error', r)}"  # special error message for status
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("bridge_alive"))
def bridge_alive() -> str:
    """Cheap liveness probe that does not touch the main thread.

    Returns {alive, version, pid, timestamp} without any FCP API calls. Use
    this when you want to verify the bridge is responsive without risking a
    hang on a stuck main thread.
    """
    return _call_or_error("bridge.alive")


@mcp.tool(annotations=_tool_annotations("bridge_describe"))
def bridge_describe(method: str = "", safety: str = "") -> str:
    """Return self-describing metadata for every known RPC method.

    - method: optional — return metadata for a single method only
    - safety: optional — filter by classification
      ("safe", "state_dependent", "modal", "destructive", "system", "unclassified")

    Each entry includes: name, safety classification, one-line summary, source
    (builtin/plugin). Use this to discover what's safe to call autonomously,
    what requires selection/project state, and what may open modals.
    """
    params = {}
    if method:
        params["method"] = method
    if safety:
        params["safety"] = safety
    return _call_or_error("bridge.describe", **params)


@mcp.tool(annotations=_tool_annotations("bridge_safety_tags"))
def bridge_safety_tags() -> str:
    """List the safety classifications used by bridge_describe with meanings."""
    return _call_or_error("bridge.safetyTags")


@mcp.tool(annotations=_tool_annotations("events_subscribe"))
def events_subscribe(patterns: list[str] | None = None) -> str:
    """Subscribe this connection to bridge events matching patterns.

    Patterns: exact event type (e.g. "command.completed"), "prefix.*" wildcard,
    or "*" for everything. Without a subscription, all events are delivered.

    Events arrive as JSON-RPC notifications with method="event" and params
    carrying {type, ...}. Relevant types include:
      - command.completed — when async=true RPCs finish (carries correlation_id)
      - crash             — when the in-process crash handler catches a signal
      - trace             — from debug.traceMethod installed traces

    Example: events_subscribe(patterns=["command.*", "crash"])
    """
    return _call_or_error("events.subscribe", patterns=patterns or ["*"])


@mcp.tool(annotations=_tool_annotations("events_unsubscribe"))
def events_unsubscribe() -> str:
    """Remove this connection's event pattern allowlist."""
    return _call_or_error("events.unsubscribe")


@mcp.tool(annotations=_tool_annotations("events_status"))
def events_status() -> str:
    """Report this connection's current event subscription state."""
    return _call_or_error("events.status")


@mcp.tool(annotations=_tool_annotations("async_status"))
def async_status() -> str:
    """List in-flight async operations with elapsed time.

    Long-running RPCs dispatched with async=true are tracked here. Each entry
    has a correlation_id, method name, and elapsed_ms since dispatch. When
    they finish, a `command.completed` event is broadcast with the result.
    """
    return _call_or_error("async.status")


@mcp.tool(annotations=_tool_annotations("background_render_status"))
def background_render_status() -> str:
    """Inspect Final Cut Pro's live background-render state.

    Returns queue and manager state pulled from the running process, including:
    - Whether background render is currently in low-overhead mode
    - The current Background Render run-group queue concurrency
    - Auto-start delay and related background-render defaults
    - Active GPU/render preference defaults used for background render

    Use this before and after background_render_control() to see whether FCP
    accepted the requested throttle window.
    """
    r = bridge.call("backgroundRender.status")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("background_render_control"))
def background_render_control(action: str, seconds: float) -> str:
    """Temporarily reduce background-render impact while editing.

    Args:
        action: One of:
          - "hold_off": Delay background-render auto-start for `seconds`
          - "low_overhead": Enter FCP's internal low-overhead mode for `seconds`
        seconds: Duration in seconds. Must be > 0.

    This tool intentionally exposes only short-lived, reversible throttles.
    It does not change persistent preferences or attempt CPU affinity control.
    """
    normalized = action.strip().lower()
    if normalized not in {"hold_off", "low_overhead"}:
        return "Error: action must be 'hold_off' or 'low_overhead'."
    if seconds <= 0:
        return "Error: seconds must be > 0."

    r = bridge.call("backgroundRender.control", action=normalized, seconds=seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Timeline Actions
# ============================================================
# These map directly to FCP's IBAction methods on the timeline module.
# Most require a clip to be selected first (selectClipAtPlayhead).

@mcp.tool(annotations=_tool_annotations("timeline_action"))
def timeline_action(action: str, dry_run: StrictBool = False, freeze_extend: StrictBool | None = None) -> str:
    """Use this legacy catch-all tool when a timeline action does not fit the narrower action tools.

    Actions:
      Blade: blade, bladeAll
      Markers: addMarker, addTodoMarker, addChapterMarker, deleteMarker, nextMarker,
               previousMarker, deleteMarkersInSelection
      Transitions: addTransition
      Navigation: nextEdit, previousEdit, selectClipAtPlayhead, selectToPlayhead
      Selection: selectAll, deselectAll
      Edit: delete, cut, copy, paste, undo, redo, pasteAsConnected, replaceWithGap,
            pasteEffects, pasteAttributes, removeAttributes, copyAttributes, copyTimecode
      Edit Modes: connectToPrimaryStoryline, insertEdit, appendEdit, overwriteEdit
      Insert: insertGap, insertPlaceholder, addAdjustmentClip
      Trim: trimToPlayhead, extendEditToPlayhead, trimStart, trimEnd, joinClips,
            nudgeLeft, nudgeRight, nudgeUp, nudgeDown
      Color: addColorBoard, addColorWheels, addColorCurves, addColorAdjustment,
             addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor,
             addMagneticMask, smartConform
      Volume: adjustVolumeUp, adjustVolumeDown
      Audio: expandAudio, expandAudioComponents, addChannelEQ, enhanceAudio,
             matchAudio, detachAudio
      Titles: addBasicTitle, addBasicLowerThird
      Speed: retimeNormal, retimeFast2x/4x/8x/20x, retimeSlow50/25/10,
             retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed,
             retimeSpeedRampToZero, retimeSpeedRampFromZero
      Keyframes: addKeyframe, deleteKeyframes, removeAllKeyframesFromClip,
                 nextKeyframe, previousKeyframe
      Rating: favorite, reject, unrate
      Range: setRangeStart, setRangeEnd, clearRange, setClipRange
      Clip Ops: solo, disable, createCompoundClip, autoReframe, detachAudio,
                breakApartClipItems, removeEffects, synchronizeClips, openClip,
                renameClip, addToSoloedClips, referenceNewParentClip, changeDuration
      Storyline: createStoryline, liftFromPrimaryStoryline,
                 overwriteToPrimaryStoryline, collapseToConnectedStoryline
      Audition: createAudition, finalizeAudition, nextAuditionPick, previousAuditionPick
      Captions: addCaption, splitCaption, resolveOverlaps
      Multicam: createMulticamClip
      Show/Hide: showVideoAnimation, showAudioAnimation, soloAnimation,
                 showTrackingEditor, showCinematicEditor, showMagneticMaskEditor,
                 enableBeatDetection, showPrecisionEditor, showAudioLanes,
                 expandSubroles, showDuplicateRanges, showKeywordEditor,
                 togglePrecisionEditor, toggleSelectedEffectsOff, toggleDuplicateDetection
      Edit Modes AV: insertEditAudio, insertEditVideo, appendEditAudio, appendEditVideo,
                     overwriteEditAudio, overwriteEditVideo, connectEditAudio,
                     connectEditVideo, connectEditBacktimed, avEditModeAudio,
                     avEditModeVideo, avEditModeBoth
      Replace: replaceFromStart, replaceFromEnd, replaceWhole
      Speed Extra: retimeCustomSpeed, retimeInstantReplayHalf, retimeInstantReplayQuarter,
                   retimeReset, retimeOpticalFlow, retimeFrameBlending, retimeFloorFrame
      Keywords: addKeywordGroup1..7
      Color Nav: nextColorEffect, previousColorEffect, resetColorBoard, toggleAllColorOff
      Audio Extra: alignAudioToVideo, volumeMute, toggleMuteAudio, addDefaultAudioEffect,
                   addDefaultVideoEffect, applyAudioFades
      Clip Extra: makeClipsUnique, enableDisable, transcodeMedia, pasteAllAttributes
      Navigate: goToInspector, goToTimeline, goToViewer, goToColorBoard,
                selectNextItem, selectUpperItem
      View: zoomToFit, zoomIn, zoomOut, verticalZoomToFit, zoomToSamples,
            toggleSnapping, toggleSkimming, toggleClipSkimming, toggleAudioSkimming,
            toggleInspector, toggleTimeline, toggleTimelineIndex, toggleInspectorHeight,
            beatDetectionGrid, timelineScrolling, enterFullScreen,
            timelineHistoryBack, timelineHistoryForward
      Project: duplicateProject, snapshotProject, projectProperties
      Library: closeLibrary, libraryProperties, consolidateEventMedia, mergeEvents,
               deleteGeneratedFiles
      Render: renderSelection, renderAll
      Export: exportXML, shareSelection
      Find: find, findAndReplaceTitle
      Reveal: revealInBrowser, revealProjectInBrowser, revealInFinder, moveToTrash
      Other: analyzeAndFix, backgroundTasks, recordVoiceover, editRoles,
             hideClip, removeAllKeywords, removeAnalysisKeywords, addVideoGenerator

    You can also pass any raw ObjC selector name.

    Pass dry_run=True to see what would fire without firing it — useful when
    you want to verify a project is loaded and a clip is selected before a
    destructive action. Delete acts on the selection and accepts no range.
    Only addTransition and addTransitionToAll accept freeze_extend.
    """
    params = {"action": action, "dry_run": dry_run}
    if freeze_extend is not None:
        params["freezeExtend"] = freeze_extend
    return _single_action("timeline.action", params)


@mcp.tool(annotations=_tool_annotations("timeline_navigation_action"))
def timeline_navigation_action(action: str) -> str:
    """Use this tool for non-destructive timeline navigation, selection, and view-state actions."""
    if action not in TIMELINE_NAVIGATION_ACTIONS:
        return (
            f"Error: '{action}' is not a supported navigation action. "
            "Use timeline_edit_action(), timeline_destructive_action(), history_action(), or legacy timeline_action()."
        )
    return _call_or_error("timeline.action", action=action)


@mcp.tool(annotations=_tool_annotations("timeline_edit_action"))
def timeline_edit_action(action: str) -> str:
    """Use this tool for non-destructive timeline edits like markers, effects, titles, and range changes."""
    if action not in TIMELINE_EDIT_ACTIONS:
        return (
            f"Error: '{action}' is not a supported non-destructive edit action. "
            "Use timeline_navigation_action(), timeline_destructive_action(), history_action(), or legacy timeline_action()."
        )
    return _call_or_error("timeline.action", action=action)


@mcp.tool(annotations=_tool_annotations("timeline_destructive_action"))
def timeline_destructive_action(action: str, dry_run: StrictBool = False) -> str:
    """Edit the current selection. Use dry_run to preview. Delete accepts no range."""
    if action not in TIMELINE_DESTRUCTIVE_ACTIONS:
        return (
            f"Error: '{action}' is not a supported destructive action. "
            "Use timeline_navigation_action(), timeline_edit_action(), history_action(), or legacy timeline_action()."
        )
    params = {"action": action}
    if dry_run is not False:
        params["dry_run"] = dry_run
    return _single_action("timeline.action", params)


@mcp.tool(annotations=_tool_annotations("history_action"))
def history_action(action: str) -> str:
    """Use this tool for timeline history operations that can undo or reapply prior edits."""
    if action not in TIMELINE_HISTORY_ACTIONS:
        return (
            f"Error: '{action}' is not a supported history action. "
            "Valid actions are: undo, redo."
        )
    return _call_or_error("timeline.action", action=action)


@mcp.tool(annotations=_tool_annotations("playback_action"))
def playback_action(action: str) -> str:
    """Use this tool to move playback state without changing timeline content.

    Actions: playPause, goToStart, goToEnd, nextFrame, prevFrame,
             nextFrame10, prevFrame10, playAroundCurrent, playFromStart,
             playInToOut, playReverse, stopPlaying, loop,
             fastForward, rewind,
             playRate1X, playRate2X, playRate4X, playRate8X,
             playRate16X, playRate32X, playRateHalf, playRateMinusHalf,
             playRateMinus1X, playRateMinus2X, playRateMinus32X

    For precise speed control, use set_playback_speed() instead.
    """
    return _call_or_error("playback.action", action=action)


@mcp.tool(annotations=_tool_annotations("set_playback_speed"))
def set_playback_speed(rate: float = None, action: str = None) -> str:
    """Set playback speed to an exact rate, or use shuttle actions.

    Args:
        rate: Exact playback rate as float. Examples:
              0.5 = half speed, 1.0 = normal, 1.5, 1.8,
              2.0 = double speed, -1.0 = reverse normal.
              Supports any float value.
        action: Named speed action. One of:
              "faster" - play forward at configured L speed
              "slower" - play reverse at configured J speed
              "stop" - stop playback

    L/J speed ladders are configurable via Enhancements > Playback Speed menu,
    or via set_bridge_option("lLadder", value=[1, 1.5, 2, 4, 8]).
    Default ladders: [1, 2, 4, 8, 16, 32].
    "faster"/"slower" trigger the swizzled fastForward/rewind which walk
    the configured ladder progressively (like pressing L/J on keyboard).

    Provide either rate OR action, not both.
    """
    if rate is not None and action is not None:
        return "Error: provide either rate or action, not both"

    if rate is not None:
        return _call_or_error("playback.setRate", rate=rate)

    if action is not None:
        if action in ("faster", "slower", "stop"):
            return _call_or_error("playback.shuttle", direction=action)
        return f"Error: unknown action '{action}'. Valid: faster, slower, stop"

    return "Error: provide either rate (float) or action (string)"


@mcp.tool(annotations=_tool_annotations("detect_scene_changes"))
def detect_scene_changes(threshold: float = 0.35, action: str = "detect", sample_interval: float = 0.1) -> str:
    """Use this read-only tool to inspect scene changes before deciding whether to mark or blade them.

    Args:
        threshold: Sensitivity (0.0-1.0). Lower = more sensitive. Default 0.35.
        action: Deprecated compatibility argument. Only "detect" is accepted here.
        sample_interval: Seconds between sampled frames. Default 0.1.

    Returns source-file seconds and confidence scores. Use the scene edit tools to account for trims and project start time.
    Uses GPU-style histogram comparison (same approach as FCP internally).
    """
    if action != "detect":
        return "Error: detect_scene_changes() is read-only. Use mark_scene_changes() or blade_scene_changes()."

    try:
        r = _scene_request(action, threshold, sample_interval)
    except BridgeError as exc:
        return f"Error: {exc}"

    changes = r.get("sceneChanges", [])
    lines = [f"Scene changes: {r.get('count', 0)} (threshold={r.get('threshold', 0)}, file={r.get('mediaFile', '?')})"]
    lines.append("Times are in source-file seconds.")
    lines.append("")
    for sc in changes:
        lines.append(f"  {sc['time']:.2f}s  (score: {sc.get('score', 0):.3f})")
    return "\n".join(lines)


def _scene_request(action, threshold, sample_interval, **guards):
    if not _finite(threshold) or not 0 <= threshold <= 1 or not _finite(sample_interval) or sample_interval <= 0:
        raise BridgeError("Expected threshold between 0 and 1 and a positive sample interval")
    guarded = threshold == 0 or bool(guards)
    send = _guarded_timeline if guarded else bridge.call
    r = send("scene.detect", threshold=threshold, action=action, sampleInterval=sample_interval, **guards)
    if (_unconfirmed(r) or (guarded and (r.get("status") != "ok" or not _finite(r.get("threshold"))
                                       or abs(r["threshold"] - threshold) > 1e-6))):
        raise BridgeError(f"Unconfirmed scene request: {_fmt(r)}")
    changes = r.get("sceneChanges")
    if action == "detect":
        if (not isinstance(changes, list) or type(r.get("count")) is not int or r["count"] != len(changes)
                or any(not isinstance(c, dict) or not _finite(c.get("time")) for c in changes)):
            raise BridgeError(f"Incomplete scene detection: {_fmt(r)}")
        return r
    if (_err(r) or r.get("status") != "ok" or r.get("warning") or r.get("failedIndex") is not None
            or not isinstance(changes, list)
            or any(type(r.get(key)) is not int or r[key] < 0 for key in ("detectedCount", "excludedCount", "count", "applied"))
            or r["applied"] != r["count"] or len(changes) != r["count"]
            or r["detectedCount"] != r["count"] + r["excludedCount"]
            or any(not isinstance(c, dict) or not _finite(c.get("time")) or not _finite(c.get("timelineTime"))
                   for c in changes)):
        raise BridgeError(f"Incomplete scene edits: {_fmt(r)}")
    return r


@mcp.tool(annotations=_tool_annotations("mark_scene_changes"))
@bridge_tool
def mark_scene_changes(threshold: float = 0.35, sample_interval: float = 0.1) -> str:
    """Add markers at scene changes. Each time is file-relative and timelineTime is absolute project time. count covers unique in-range frames. detectedCount and excludedCount include source detections and exclusions."""
    return _fmt(_scene_request("markers", threshold, sample_interval))


@mcp.tool(annotations=_tool_annotations("blade_scene_changes"))
@bridge_tool
def blade_scene_changes(threshold: float = 0.35, sample_interval: float = 0.1) -> str:
    """Blade at scene changes. Each time is file-relative and timelineTime is absolute project time. count covers unique in-range frames. detectedCount and excludedCount include source detections and exclusions."""
    return _fmt(_scene_request("blade", threshold, sample_interval))


@mcp.tool(annotations=_tool_annotations("seek_to_time"))
def seek_to_time(seconds: float) -> str:
    """Use this tool to jump the playhead to an exact time before another operation.

    Args:
        seconds: Time in seconds (e.g. 3.5 = 3 seconds 500ms)

    This is much faster than stepping frames. Use this for all
    time-based positioning before blade, marker, or other operations.
    """
    try:
        return _fmt(_seek(seconds))
    except BridgeError as exc:
        return f"Error: {exc}"


# ============================================================
# Timeline State (structured)
# ============================================================
# Read the timeline's current contents as structured data.
# This is how the AI "sees" what's in the project.

@mcp.tool(annotations=_tool_annotations("get_timeline_clips"))
def get_timeline_clips(limit: int = 100) -> str:
    """Get structured list of all clips in the current timeline.
    Returns: sequence name, playhead time, duration, and for each item:
    index, class, name, duration (seconds), lane, mediaType, selected, handle.
    Handles can be used with get_object_property() for deeper inspection.
    """
    r = bridge.call("timeline.getDetailedState", limit=limit)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    # Build a human-readable table -- the AI reads this to understand the timeline
    lines = []
    lines.append(f"Sequence: {r.get('sequenceName', '?')}")
    pt = r.get("playheadTime", {})
    lines.append(f"Playhead: {pt.get('seconds', 0):.3f}s")
    dur = r.get("duration", {})
    lines.append(f"Duration: {dur.get('seconds', 0):.3f}s")
    lines.append(f"Items: {r.get('itemCount', 0)}")
    lines.append(f"Selected: {r.get('selectedCount', 0)}")

    items = r.get("items", [])
    if items:
        # Two table formats: with start/end times if available, otherwise just duration + lane
        has_pos = any("startTime" in i for i in items)
        if has_pos:
            lines.append(f"\n{'Idx':<4} {'Class':<30} {'Name':<20} {'Start':>8} {'End':>8} {'Duration':>10} {'Sel':>4} {'Handle'}")
            lines.append("-" * 110)
        else:
            lines.append(f"\n{'Idx':<4} {'Class':<30} {'Name':<20} {'Duration':>10} {'Lane':>5} {'Sel':>4} {'Handle'}")
            lines.append("-" * 95)
        for item in items:
            dur_s = item.get("duration", {}).get("seconds", 0)
            if has_pos:
                start_s = item.get("startTime", {}).get("seconds", 0)
                end_s = item.get("endTime", {}).get("seconds", 0)
                lines.append(
                    f"{item.get('index', '?'):<4} "
                    f"{item.get('class', '?'):<30} "
                    f"{str(item.get('name', ''))[:20]:<20} "
                    f"{start_s:>7.2f}s "
                    f"{end_s:>7.2f}s "
                    f"{dur_s:>9.3f}s "
                    f"{'*' if item.get('selected') else ' ':>4} "
                    f"{item.get('handle', '')}"
                )
            else:
                lines.append(
                    f"{item.get('index', '?'):<4} "
                    f"{item.get('class', '?'):<30} "
                    f"{str(item.get('name', ''))[:20]:<20} "
                    f"{dur_s:>9.3f}s "
                    f"{item.get('lane', 0):>5} "
                    f"{'*' if item.get('selected') else ' ':>4} "
                    f"{item.get('handle', '')}"
                )

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_selected_clips"))
def get_selected_clips() -> str:
    """Get only the currently selected clips in the timeline."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    items = [i for i in r.get("items", []) if i.get("selected")]
    if not items:
        return "No clips selected"
    return _fmt({"selectedCount": len(items), "items": items})


@mcp.tool(annotations=_tool_annotations("set_timeline_range"))
def set_timeline_range(start_seconds: float, end_seconds: float) -> str:
    """Set the timeline in/out range (mark in/out) to specific times in seconds.
    Requires a verified range with live startSeconds and endSeconds in project time.
    Useful for defining export ranges or reviewing specific sections.
    """
    r = bridge.call("timeline.setRange", startSeconds=start_seconds, endSeconds=end_seconds)
    if (not isinstance(r, dict) or _err(r) or r.get("verified") is not True
            or r.get("status") != "ok" or r.get("warning") or r.get("rangeStartSet") is not True or r.get("rangeEndSet") is not True
            or not _finite(r.get("startSeconds")) or not _finite(r.get("endSeconds"))
            or r["endSeconds"] <= r["startSeconds"]):
        return FailedResult(_fmt(r))
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("batch_export"))
def batch_export(scope: str = "all", folder: str = "") -> str:
    """Batch export every clip from the active timeline as individual files.
    A folder picker appears once. exported counts submissions only. Verify output in
    Final Cut Pro. Missing or false queueConfirmed means submission was unconfirmed.
    Check attemptedIndices, uncertainIndices and attemptedChange. Do not retry automatically.

    Args:
        scope: "all" exports every clip, "selected" exports only selected clips
        folder: Optional output folder path. If empty, a folder picker dialog appears.
    """
    params = {"scope": scope}
    if folder:
        params["folder"] = folder
    return _batch_result(bridge.call("timeline.batchExport", **params), "clips")


@mcp.tool(annotations=_tool_annotations("verify_action"))
def verify_action(description: str = "") -> str:
    """Capture timeline state for before/after verification.
    Call before an action, then after, and compare the snapshots.
    Returns: playhead_seconds, item_count, selected_count, timestamp.
    """
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        # Fallback to basic state
        r = bridge.call("timeline.getState")
        if _err(r):
            return f"Error: {r.get('error', r)}"
    return _fmt({
        "playhead_seconds": r.get("playheadTime", {}).get("seconds", 0),
        "item_count": r.get("itemCount", 0),
        "selected_count": r.get("selectedCount", 0),
        "sequence_name": r.get("sequenceName", ""),
        "description": description,
        "timestamp": time.time()
    })


# ============================================================
# Advanced Method Calling (with arguments)
# ============================================================
# The swiss army knife — call any ObjC method on any object.
# Use this when a specific tool doesn't exist for what you need.

@mcp.tool(annotations=_tool_annotations("call_method_with_args"))
def call_method_with_args(target: str, selector: str, args: str | list = "[]",
                          class_method: bool = True, return_handle: bool = False) -> str:
    """Call any ObjC method with typed arguments via NSInvocation.

    target: class name (e.g. "FFLibraryDocument") or handle ID (e.g. "obj_3")
    selector: method selector (e.g. "copyActiveLibraries" or "openProjectAtURL:")
    args: JSON array of typed arguments (as string or list). Each arg is {"type": "...", "value": ...}
      Types: string, int, double, float, bool, nil, sender, handle, cmtime, selector
      cmtime value: {"value": 30000, "timescale": 600}
    return_handle: if true, store the returned object and return its handle ID

    Warnings:
      - Selectors with out-parameters (error:, askedRetry:, etc.) are invoked with the raw pointer
        bytes you pass in args. Passing [{"type":"nil"}] only works when the selector explicitly
        tolerates a null out pointer.
      - FFAnchoredSequence actionTrimDuration:forEdits:isDelta:error: is known to crash Final Cut
        on a constrained trim if error: is null.
      - If you need an NSArray argument, build it first via NSArray arrayWithObject: and pass the
        returned handle into the real call.

    Examples:
      call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
      call_method_with_args("obj_3", "displayName", "[]", false)
      call_method_with_args("obj_1", "objectAtIndex:", [{"type":"int","value":0}], false, true)
    """
    # Accept args as either a JSON string or a direct list
    if isinstance(args, list):
        parsed_args = args
    else:
        try:
            parsed_args = json.loads(args)
        except json.JSONDecodeError as e:
            return f"Invalid args JSON: {e}"

    # Safety rail: these selectors crash FCP when the error: out-pointer is nil
    unsafe_nil_error_selectors = {
        "actionTrimDuration:forEdits:isDelta:error:",
        "operationTrimDuration:forEdits:isDelta:error:",
    }
    if selector in unsafe_nil_error_selectors and parsed_args:
        last_arg = parsed_args[-1] if isinstance(parsed_args[-1], dict) else {}
        last_arg_type = last_arg.get("type", "nil")
        if last_arg_type == "nil":
            return (
                f"Refusing {selector} with a nil error: pointer. "
                "This selector is known to crash Final Cut when the trim is constrained. "
                "Use a dedicated safe wrapper instead."
            )

    r = bridge.call("system.callMethodWithArgs",
                    target=target, selector=selector, args=parsed_args,
                    classMethod=class_method, returnHandle=return_handle)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Object Handles
# ============================================================
# The handle system lets you hold references to live ObjC objects
# across multiple tool calls. Think of handles as pointers that
# survive between requests. Always release_all when you're done.

@mcp.tool(annotations=_tool_annotations("manage_handles"))
def manage_handles(action: str = "list", handle: str = "") -> str:
    """Use this legacy handle-management tool when you need both inspection and release operations in one interface.

    Actions:
      list - show all active handles with class names
      inspect <handle> - get details about a handle
      release <handle> - release a specific handle
      release_all - release all handles
    """
    return _handle_management_response(action, handle)


@mcp.tool(annotations=_tool_annotations("list_handles"))
def list_handles() -> str:
    """Use this tool to inspect the currently retained bridge object handles."""
    return _handle_management_response("list")


@mcp.tool(annotations=_tool_annotations("inspect_handle"))
def inspect_handle(handle: str) -> str:
    """Use this tool to inspect one retained bridge object handle."""
    return _handle_management_response("inspect", handle)


@mcp.tool(annotations=_tool_annotations("release_handle"))
def release_handle(handle: str) -> str:
    """Use this tool to release one retained bridge object handle when it is no longer needed."""
    return _handle_management_response("release", handle)


@mcp.tool(annotations=_tool_annotations("release_all_handles"))
def release_all_handles() -> str:
    """Use this tool to release every retained bridge object handle."""
    return _handle_management_response("release_all")


@mcp.tool(annotations=_tool_annotations("get_object_property"))
def get_object_property(handle: str, key: str, return_handle: bool = False) -> str:
    """Use this tool to inspect one property on a retained Objective-C object handle.

    handle: object handle ID (e.g. "obj_3")
    key: property name (e.g. "displayName", "duration", "containedItems")
    return_handle: if true, store the returned value as a new handle

    Example: get_object_property("obj_3", "displayName")
    """
    r = bridge.call("object.getProperty", handle=handle, key=key, returnHandle=return_handle)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_object_property"))
def set_object_property(handle: str, key: str, value: str, value_type: str = "string") -> str:
    """Set a property on an object handle using Key-Value Coding.

    WARNING: Direct KVC bypasses undo. For undoable edits, use timeline_action() instead.

    handle: object handle ID
    key: property name
    value: the value to set (as string, will be converted based on value_type)
    value_type: string, int, double, bool, nil
    """
    # Convert the string value to the correct Python type before sending to the bridge
    val_spec = {"type": value_type, "value": value}
    if value_type == "int":
        val_spec["value"] = int(value)
    elif value_type == "double":
        val_spec["value"] = float(value)
    elif value_type == "bool":
        val_spec["value"] = value.lower() in ("true", "1", "yes")
    r = bridge.call("object.setProperty", handle=handle, key=key, value=val_spec)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# FCPXML Import & Generation
# ============================================================
# FCPXML is Apple's interchange format for FCP projects. We can
# generate it programmatically and import it to create complex
# timelines without clicking through FCP's UI.

def _xml_kind(xml):
    if not isinstance(xml, (str, bytes)):
        raise ValueError("Expected FCPXML")
    try:
        root = ET.fromstring(xml)
    except ET.ParseError as exc:
        raise ValueError(f"Invalid FCPXML: {exc}") from exc
    if root.tag != "fcpxml":
        raise ValueError("Expected FCPXML")
    projects = list(root.iter("project"))
    if projects:
        valid = root.findall("project") + root.findall("event/project") + root.findall("library/event/project")
        if len(valid) != len(projects) or any(len(project.findall("sequence")) != 1
                                             or len(project.findall("sequence/spine")) != 1 for project in projects):
            raise ValueError("Each FCPXML project requires a sequence and spine")
        return "project"
    containers = [root] + root.findall("event") + root.findall("library") + root.findall("library/event")
    tags = {child.tag for parent in containers for child in parent} - {
        "resources", "import-options", "library", "event", "smart-collection", "keyword-collection", "collection-folder"}
    if tags and tags <= {"asset-clip", "clip", "ref-clip", "sync-clip", "mc-clip", "audition",
                         "video", "audio", "title", "gap"}:
        return "clips"
    raise ValueError("FCPXML has no project or browser items")


_BOUND_IMPORT_FLAGS = ("fcpxmlImportAcknowledgement", "fcpxmlProjectReceiptVerified",
                       "fcpxmlImportDestinationVerified", "fcpxmlImportDestinationCapture")


def _insert_xml(xml, internal=True, *, require_project=None, allow_file_fallback=None,
                collection=False, expected_token=None):
    if type(internal) is not bool or (allow_file_fallback is not None and type(allow_file_fallback) is not bool):
        raise ValueError("Import mode and fallback must be Boolean")
    kind = _xml_kind(xml)
    if require_project is None:
        # A direct document import deliberately accepts browser clips. A raw
        # bound request has already resolved its stricter default at ingress.
        require_project = kind == "project"
    if require_project and kind != "project":
        raise ValueError("Timeline conversion did not produce a project")
    params = {"xml": xml, "internal": internal, "requireProject": require_project}
    if allow_file_fallback is not None:
        params["allowFileFallback"] = allow_file_fallback
    project_count = len(list(ET.fromstring(xml).iter("project")))
    collection = collection or project_count > 1 or expected_token is not None
    verified = False
    if expected_token is not None:
        if not (internal and isinstance(expected_token, str) and expected_token.strip()):
            raise ValueError("Expected an internal import and a nonempty destination token")
        params["expectedDestinationToken"] = expected_token
        params["allowFileFallback"] = False
        r = bridge.guarded_call("fcpxml.import", _BOUND_IMPORT_FLAGS, **params)
        verified = True
    elif internal and kind == "project":
        if collection:
            params["allowFileFallback"] = False
        with bridge._lock:
            version = bridge.call("system.version")
            caps = version.get("capabilities") if not _unconfirmed(version) else None
            if not isinstance(caps, dict) or not all(caps.get(key) is True for key in
                    ("fcpxmlImportAcknowledgement", "fcpxmlProjectReceiptVerified")):
                raise BridgeError("Update the SpliceKit bridge before internal project import")
            verified = caps.get("fcpxmlImportDestinationVerified") is True
            if collection and not verified:
                raise BridgeError("Update the SpliceKit bridge to keep all projects in one destination")
            r = bridge.call("fcpxml.import", **params)
    else:
        r = bridge.call("fcpxml.import", **params)
    if (_unconfirmed(r) or r.get("importOK") is not True or r.get("importKind") != kind
            or (r.get("status") == "imported" and "imported" in r and r["imported"] is not True)
            or any(key in r and r[key] is not True for key in ("accepted", "parseOK"))
            or r.get("status") not in (("accepted", "imported") if internal else ("accepted",))
            or (kind == "project" and r["status"] == "imported"
                and (type(r.get("verifiedProjectCount")) is not int
                     or r["verifiedProjectCount"] != project_count))
            or (r["status"] == "accepted" and ("verifiedProjectCount" in r or r.get("imported")))
            or (verified and not (allow_file_fallback and not collection and r["status"] == "accepted")
                and (not isinstance(r.get("destinationToken"), str) or not r["destinationToken"].strip()
                     or (expected_token is not None and r["destinationToken"] != expected_token)))):
        raise BridgeError(f"Unconfirmed {kind} import. Check Final Cut Pro before retrying: {_fmt(r)}")
    if internal and kind == "project" and not verified:
        # Older hosts could promote pending evidence to completion.
        r = dict(r, status="accepted", imported=False)
        r.pop("verifiedProjectCount", None)
    return r


@mcp.tool(annotations=_tool_annotations("import_fcpxml"))
def import_fcpxml(xml: str, internal: bool = True) -> str:
    """Import FCPXML into FCP. If internal=True, uses PEAppController's import method
    (imports into the running instance without restart). If internal=False, opens via NSWorkspace.
    Provide valid FCPXML as a string. An accepted handoff does not prove completion.
    Confirmed internal imports and collections require fcpxmlImportDestinationVerified.
    """
    try:
        return _fmt(_insert_xml(xml, internal))
    except (BridgeError, OSError, ValueError) as exc:
        return f"Error: {exc}"


@mcp.tool(annotations=_tool_annotations("import_url"))
def import_url(url: str, mode: str = "import_only", target_event: str = "",
               title: str = "", highest_quality: bool = False,
               wait_until_complete: bool = True) -> str:
    """Download a remote media URL, import it into Final Cut Pro, and optionally
    place it into the active timeline.

    Args:
        url: Direct media URL (.mp4, .mov, .m4v, .webm) or a supported provider URL
            like YouTube or Vimeo.
        mode: "import_only", "insert_at_playhead", or "append_to_timeline".
        target_event: Optional event name override.
        title: Optional clip title override.
        highest_quality: If True, fetch the highest available resolution from
            YouTube/Vimeo (1080p/1440p/4K via VP9/AV1 when needed). Default False
            downloads the best progressive mp4 (typically 720p) for faster imports.
        wait_until_complete: If False, returns immediately with a job_id that can
            be polled via import_url_status().

    Notes:
        Provider URLs rely on yt-dlp + ffmpeg being available to the modded app.
    """
    params = {"url": url, "mode": mode}
    if target_event:
        params["target_event"] = target_event
    if title:
        params["title"] = title
    if highest_quality:
        params["highest_quality"] = True

    method = "urlImport.import" if wait_until_complete else "urlImport.start"
    r = bridge.call(method, **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("import_url_status"))
def import_url_status(job_id: str) -> str:
    """Check the current status of a URL import job."""
    r = bridge.call("urlImport.status", job_id=job_id)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("cancel_import_url"))
def cancel_import_url(job_id: str) -> str:
    """Cancel an in-flight URL import job."""
    r = bridge.call("urlImport.cancel", job_id=job_id)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("generate_fcpxml"))
def generate_fcpxml(event_name: str = "SpliceKit Event", project_name: str = "SpliceKit Project",
                    frame_rate: str = "24", width: int = 1920, height: int = 1080,
                    items: str = "[]") -> str:
    """Generate FCPXML 1.14 from gaps, titles, transitions and markers.

    Durations and marker times are seconds. A dissolve overlaps the edit
    between its neighbours without adding time to the sequence.
    items: JSON array of timeline items. Each item:
      {"type": "gap", "duration": 5.0}
      {"type": "gap", "duration": 5.0, "name": "My Gap"}
      {"type": "title", "text": "Hello World", "duration": 5.0}
      {"type": "title", "text": "Lower Third", "duration": 3.0, "position": "lower-third"}
      {"type": "marker", "time": 2.5, "name": "Review Here", "kind": "standard"}
      {"type": "marker", "time": 5.0, "name": "Chapter 1", "kind": "chapter"}
      {"type": "transition", "duration": 1.0}

    Pass the returned XML string to import_fcpxml() to load it into FCP.

    Example:
      xml = generate_fcpxml(project_name="Test", items='[
        {"type":"gap","duration":5},
        {"type":"transition","duration":1},
        {"type":"title","text":"Hello","duration":3},
        {"type":"gap","duration":5},
        {"type":"marker","time":2,"name":"Start","kind":"chapter"}
      ]')
      import_fcpxml(xml, internal=True)
    """
    import math
    import xml.etree.ElementTree as ET

    rates = {
        "23.976": (1001, 24000), "24": (100, 2400), "25": (100, 2500),
        "29.97": (1001, 30000), "30": (100, 3000), "48": (100, 4800),
        "50": (100, 5000), "59.94": (1001, 60000), "60": (100, 6000),
    }
    if frame_rate not in rates or width <= 0 or height <= 0:
        raise ValueError("Unsupported frame rate or dimensions")
    num, scale = rates[frame_rate]

    def frames(seconds):
        if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < 0:
            raise ValueError("Times must be finite non-negative numbers")
        count = round(seconds * scale / num)
        if count * num + 3600 * scale >= 2 ** 63:
            raise ValueError("Time is outside the supported FCPXML range")
        return count

    def time(count, origin=0):
        return f"{count * num + origin * scale}/{scale}s"

    parsed = json.loads(items)
    if not isinstance(parsed, list) or any(
        not isinstance(item, dict) or item.get("type", "gap") not in ("gap", "title", "transition", "marker")
        for item in parsed
    ):
        raise ValueError("Expected an array of gaps, titles, transitions or markers")
    content = [item for item in parsed if item.get("type") != "marker"] or [{"duration": 10}]
    root = ET.Element("fcpxml", version="1.14")
    resources = ET.SubElement(root, "resources")
    ET.SubElement(resources, "format", id="r1", name=f"FFVideoFormat{width}x{height}p{frame_rate}",
                  frameDuration=time(1), width=str(width), height=str(height))
    if any(item.get("type") == "title" for item in content):
        ET.SubElement(resources, "effect", id="title", name="Basic Title",
                      uid=".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti")
    if any(item.get("type") == "transition" for item in content):
        ET.SubElement(resources, "effect", id="dissolve", name="Cross Dissolve",
                      uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265")
    event = ET.SubElement(ET.SubElement(root, "library"), "event", name=event_name)
    project = ET.SubElement(event, "project", name=project_name)
    sequence = ET.SubElement(project, "sequence", format="r1", tcStart="0s", tcFormat="NDF")
    spine = ET.SubElement(sequence, "spine")
    anchors = []
    offset = 0
    seconds = 0
    transition_end = 0
    for index, item in enumerate(content):
        kind = item.get("type", "gap")
        duration = item.get("duration", 5)
        length = frames(duration)
        if length == 0:
            raise ValueError("Items must last at least one frame")
        if kind == "transition":
            start = offset - length // 2
            if (not anchors or index == len(content) - 1 or content[index + 1].get("type") == "transition"
                    or start < max(anchors[-1][0], transition_end)):
                raise ValueError("A dissolve must fit between two clips or gaps")
            transition_end = start + length
            transition = ET.SubElement(spine, "transition", name="Cross Dissolve", offset=time(start), duration=time(length))
            ET.SubElement(transition, "filter-video", ref="dissolve")
            continue

        # Quantize cumulative boundaries once so adjacent items always meet.
        seconds += duration
        end = frames(seconds)
        if end <= offset or end < transition_end:
            raise ValueError("Item is too short for the edit")
        attrs = {"offset": time(offset), "duration": time(end - offset), "start": "3600s"}
        if kind == "title":
            text = item.get("text", "Title")
            node = ET.SubElement(spine, "title", attrs, name=item.get("name", text), ref="title")
            style_id = f"ts{index + 1}"
            ET.SubElement(ET.SubElement(node, "text"), "text-style", ref=style_id).text = text
            style = ET.SubElement(node, "text-style-def", id=style_id)
            ET.SubElement(style, "text-style", font="Helvetica", fontColor="1 1 1 1",
                          fontSize="42" if item.get("position") == "lower-third" else "63")
        else:
            node = ET.SubElement(spine, "gap", attrs, name=item.get("name", "Gap"))
        anchors.append((offset, end, node))
        offset = end
    sequence.set("duration", time(offset))

    for marker in (item for item in parsed if item.get("type") == "marker"):
        start = frames(marker.get("time", 0))
        anchor = next((entry for entry in anchors if entry[0] <= start < entry[1]), None)
        if not anchor:
            raise ValueError("Marker is outside a clip or gap")
        chapter = marker.get("kind") == "chapter"
        attrs = {"start": time(start - anchor[0], origin=3600),
                 "duration": time(max(1, frames(marker.get("duration", 0)))),
                 "value": marker.get("name", "Marker")}
        if chapter:
            attrs["posterOffset"] = "0s"
        elif marker.get("kind") == "todo":
            attrs["completed"] = "0"
        ET.SubElement(anchor[2], "chapter-marker" if chapter else "marker", attrs)

    return '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n' + ET.tostring(root, encoding="unicode")


# ============================================================
# Effects & Color Correction
# ============================================================
# Tools for inspecting and applying effects on clips.

@mcp.tool(annotations=_tool_annotations("get_clip_effects"))
def get_clip_effects(handle: str = "") -> str:
    """Get the effects applied to a clip. If no handle provided, uses the first selected clip.
    Returns effect names, IDs, classes, and handles for further inspection.
    """
    params = {}
    if handle:
        params["handle"] = handle
    r = bridge.call("effects.getClipEffects", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Clip: {r.get('clipName', '?')} ({r.get('clipClass', '?')})"]
    effects = r.get("effects", [])
    lines.append(f"Effects: {r.get('effectCount', len(effects))}")
    for ef in effects:
        lines.append(f"  {ef.get('name', '?')} ({ef.get('class', '?')}) ID={ef.get('effectID', '')} handle={ef.get('handle', '')}")

    if r.get("effectStackHandle"):
        lines.append(f"\nEffect stack handle: {r['effectStackHandle']}")

    return "\n".join(lines)


# ============================================================
# Batch Operations
# ============================================================
# Lets the AI chain many small edits in one round-trip instead
# of making a separate tool call for each step.

def _finite(value):
    return type(value) in (float, int) and math.isfinite(value)


def _confirmed_object(method, **params):
    r = bridge.call(method, **params)
    if not isinstance(r, dict):
        raise BridgeError(f"Unconfirmed {method}: {_fmt(r)}")
    if _err(r):
        raise BridgeError(r["error"])
    return r


def _seek(seconds):
    if not _finite(seconds):
        raise BridgeError("Expected finite seconds")
    r = _confirmed_object("playback.seekToTime", seconds=seconds)
    actual = r.get("actualTime")
    live = r.get("time")
    if (r.get("status") != "ok" or r.get("verified") is not True or not _finite(actual)
            or not _finite(r.get("seconds")) or abs(r["seconds"] - seconds) > 1e-6
            or not isinstance(live, dict) or not _finite(live.get("seconds"))
            or abs(actual - live["seconds"]) > 1e-6):
        raise BridgeError(f"Unconfirmed playhead position: {_fmt(r)}")
    return r


_DEFAULT_TRANSITIONS = ("addTransition", "addTransitionToAll")


def _single_action(method, params):
    """Validate the whole request before even probing the editor."""
    action = params.get("action")
    kind = params.get("type", "timeline")
    if not isinstance(action, str) or not action.strip() or not isinstance(kind, str) or not kind.strip():
        return "Error: Expected a nonempty action and command type"
    allowed = {"action", "type", "async"}
    if kind == "timeline":
        # Older command palettes forward only the action, even on a preview.
        method = "timeline.action"
        allowed.update(("dry_run", "repeat"))
        if action in _DEFAULT_TRANSITIONS:
            allowed.add("freezeExtend")
    elif method != "command.execute":
        return "Error: Expected a timeline action"
    repeat = params.get("repeat", 1)
    if (set(params) - allowed or type(repeat) not in (int, float) or repeat != 1
            or any(key in params and type(params[key]) is not bool for key in ("async", "dry_run", "freezeExtend"))):
        return "Error: Unsupported action fields. No action submitted."

    preview = params.get("dry_run", False)
    deferred = params.get("async", False)
    guarded = kind == "timeline" and not preview and (action == "selectClipAtPlayhead" or action in _DEFAULT_TRANSITIONS)
    if guarded and not deferred:
        if action == "selectClipAtPlayhead":
            return _selection(**params)
        return _apply_transition(method, **params)
    reply = _guarded_timeline(method, **params) if guarded else bridge.call(method, **params)
    if _unconfirmed(reply):
        return _edit_failure(reply)
    if deferred:
        # This acknowledges submission only. The actual result arrives later.
        if (reply.get("status") != "dispatched" or reply.get("method") != method
                or not isinstance(reply.get("correlation_id"), str) or not reply["correlation_id"].strip()):
            return _edit_failure(reply)
    elif preview:
        if reply.get("status") == "dispatched" or reply.get("dry_run") is not True or type(reply.get("would_fire")) is not bool:
            return _edit_failure(reply)
    elif (reply.get("status") == "dispatched" or reply.get("dry_run")
          or (kind == "timeline" and reply.get("status") != "ok" and reply.get("ok") is not True)):
        return _edit_failure(reply)
    return _fmt(reply)


def _guarded_timeline(method, **params):
    required = ["guardedTimelineActions"]
    if (method in ("command.ai", "command.aiGemma", "transitions.apply", "timeline.captureBladeTarget")
            or "expectedPlanToken" in params or "expectedRevision" in params or params.get("action") in _DEFAULT_TRANSITIONS
            or (method == "timeline.batchActions" and _needs_current_actions(params["actions"]))):
        required.append("guardedTimelineActionsV2")
    return bridge.guarded_call(method, required, **params)


def _needs_current_actions(actions):
    """V1 can use the selection left behind after moving the playhead."""
    moved = False
    for entry in actions:
        kind, action = entry.get("type", "timeline"), entry.get("action")
        if kind == "transition" or action in _DEFAULT_TRANSITIONS:
            return True
        if kind in ("seek", "playback") or action in ("blade", "nextEdit", "previousEdit", "nextMarker", "previousMarker",
                                                       "nextKeyframe", "previousKeyframe"):
            moved = True
        elif moved and kind != "wait" and action not in ("selectClipAtPlayhead", "addMarker", "addTodoMarker", "addChapterMarker"):
            return True
    return False


def _transition_verified(receipt, requested):
    return (not _unconfirmed(receipt) and receipt.get("freezeExtendRequested") is requested
            and type(receipt.get("freezeExtended")) is bool and (requested or not receipt["freezeExtended"])
            and not receipt.get("promptObserved") and receipt.get("rippleTrimmed") is False and receipt.get("timingChanged") is False
            and _finite(receipt.get("durationBefore")) and _finite(receipt.get("durationAfter"))
            and receipt["durationBefore"] == receipt["durationAfter"])


def _apply_transition(method="transitions.apply", /, **params):
    requested = params.setdefault("freezeExtend", method == "transitions.apply")
    if type(requested) is not bool or "freeze_extend" in params:
        return "Error: freeze_extend must be a Boolean"
    reply = _guarded_timeline(method, **params)
    if not _transition_verified(reply, requested) or reply.get("status") != "ok":
        return _edit_failure(reply)
    return _fmt(reply)


def _selection(**params):
    r = _guarded_timeline("timeline.action", **params)
    if _unconfirmed(r) or r.get("status") != "ok" or r.get("verified") is not True:
        return _edit_failure(r)
    return _fmt(r)


def _complete_attempts(reply, count):
    """Legacy successes lack both arrays. Current successes must account for every entry."""
    if "attemptedIndices" not in reply and "uncertainIndices" not in reply:
        return True
    attempts = reply.get("attemptedIndices")
    return (reply.get("uncertainIndices") == [] and isinstance(attempts, list) and len(attempts) == count
            and all(type(i) is int for i in attempts) and sorted(attempts) == list(range(count)))


def _batch_result(r, key, expected=None):
    """Keep per-item diagnostics intact, including applied but unnamed markers."""
    share = key == "clips"
    if not isinstance(r, dict):
        return FailedResult(f"Unconfirmed batch: {_fmt(r)}")
    total = r.get("total" if share else "count")
    applied = r.get("exported" if share else "applied")
    items = r.get(key)
    completed = r.get("completedIndices")
    # Older provisional share replies copied the pre-queue skipped list.
    pending = r.get("attemptedIndex")
    if (share and type(pending) is int and r.get("uncertain") is True and "attemptedIndices" not in r
            and isinstance(r.get("skippedIndices"), list) and pending in r["skippedIndices"]):
        r = dict(r, attemptedIndices=[*(completed if isinstance(completed, list) else []), pending],
                 uncertainIndices=[pending], skippedIndices=[i for i in r["skippedIndices"] if i != pending])
    if share and type(applied) is int and applied > 0 and (
            r.get("queueConfirmed") is not True or not isinstance(items, list)
            or any(isinstance(item, dict) and item.get("status") == "queued" and item.get("queueConfirmed") is not True
                   for item in items)):
        return FailedResult(_fmt({**r, "submission": f"{applied} submitted and unconfirmed. Check Final Cut Pro before retrying."}))
    if (_unconfirmed(r) or r.get("status") != ("queued" if share else "ok")
            or r.get("failedIndex") is not None or r.get("skippedIndices") != []
            or type(total) is not int or total <= 0 or type(applied) is not int or applied != total
            or (expected is not None and total != expected) or not isinstance(items, list) or len(items) != total
            or not _complete_attempts(r, total) or not isinstance(completed, list) or len(completed) != total
            or not all(type(i) is int for i in completed) or sorted(completed) != list(range(total))
            or any(_unconfirmed(item)
                   or item.get("success") is not True or (share and item.get("status") != "queued")
                   or (not share and not _finite(item.get("timelineTime")))
                   for item in items)):
        return FailedResult(_fmt(r))
    return _fmt(r)


def _unique_members(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Duplicate JSON field")
    return result


def _action_fields(entry, *, patterns=True):
    """Reject scope, target or timing fields that this step cannot honor."""
    if not isinstance(entry, dict):
        raise ValueError("Invalid action")
    kind = entry.get("type", "timeline")
    if kind in ("timeline", "playback"):
        allowed = {"type", "action", "repeat"}
        if kind == "timeline" and entry.get("action") in _DEFAULT_TRANSITIONS:
            allowed.add("freezeExtend")
    elif kind in ("wait", "seek"):
        allowed = {"type", "seconds", "repeat"}
    elif kind in ("effect", "transition"):
        if ("name" in entry) == ("effectID" in entry):
            raise ValueError("Provide exactly one effect name or effectID")
        allowed = {"type", "repeat", "name", "effectID"}
        if kind == "transition":
            allowed.add("freezeExtend")
    elif kind == "repeat_pattern" and patterns:
        allowed = {"type", "count", "actions"}
    else:
        raise ValueError("Unsupported action type")
    if set(entry) - allowed:
        raise ValueError(f"Unexpected field in {kind} action")
    if "freezeExtend" in entry and type(entry["freezeExtend"]) is not bool:
        raise ValueError("Use the Boolean freezeExtend field on transition steps")
    return kind


def _planned_actions(entries):
    """Preflight the entire plan before submitting one native request."""
    actions = []
    repetitions = 0
    wait = 0.0

    def append(items, depth=0):
        nonlocal repetitions, wait
        if not isinstance(items, list) or not items or len(items) > 1000 or depth > 12:
            raise ValueError("Expected a nonempty bounded array of actions")
        for entry in items:
            kind = _action_fields(entry)
            repeat = entry.get("repeat", 1)
            if type(repeat) is not int or repeat < 1 or repeat > 10000:
                raise ValueError("Invalid action repeat")
            if kind == "repeat_pattern":
                count = entry.get("count", 1)
                if type(count) is not int or not 1 <= count <= 1000 or repeat != 1:
                    raise ValueError("Invalid pattern count")
                for _ in range(count):
                    append(entry.get("actions"), depth + 1)
                continue
            repetitions += repeat
            if repetitions > 10000 or len(actions) >= 1000:
                raise ValueError("Too many actions or repetitions")
            if kind in ("timeline", "playback"):
                name = entry.get("action")
                if not isinstance(name, str) or not name.strip():
                    raise ValueError("Missing action name")
                actions.append({"type": kind, "action": name, "repeat": repeat})
                if name in _DEFAULT_TRANSITIONS and "freezeExtend" in entry:
                    actions[-1]["freezeExtend"] = entry["freezeExtend"]
            elif kind in ("wait", "seek"):
                seconds = entry.get("seconds", 0.5 if kind == "wait" else None)
                if not _finite(seconds) or (kind == "wait" and seconds < 0) or (kind == "seek" and repeat != 1):
                    raise ValueError("Invalid action time")
                if kind == "wait":
                    wait += seconds * repeat
                    if wait > 10:
                        raise ValueError("Waits cannot exceed ten seconds")
                actions.append({"type": kind, "seconds": seconds, **({"repeat": repeat} if repeat > 1 else {})})
            elif kind in ("effect", "transition") and repeat == 1:
                key = "name" if "name" in entry else "effectID"
                name = entry[key]
                if not isinstance(name, str) or not name.strip():
                    raise ValueError("Missing effect or transition name or ID")
                step = {"type": kind, key: name}
                if kind == "transition" and "freezeExtend" in entry:
                    step["freezeExtend"] = entry["freezeExtend"]
                actions.append(step)
            else:
                raise ValueError("Unsupported action or repeat")
    append(entries)
    return actions


def _guarded_actions(actions, *, token=None, clip_count=None):
    params = {"actions": actions}
    if token is not None:
        params["expectedPlanToken"] = token
    if clip_count is not None:
        params["clipCount"] = clip_count
    r = _guarded_timeline("timeline.batchActions", **params)
    return _action_report(r, actions, clip_count, token=token)


def _action_report(r, actions, clip_count, *, token=None, raw=False):
    if _unconfirmed(r) or r.get("guarded") is not True or r.get("status") != "ok":
        return _edit_failure(r)
    n = len(actions) if clip_count is None else r.get("count")
    completed = r.get("completedIndices")
    if (type(n) is not int or not 1 <= n <= 1000 or (clip_count and clip_count != n)
            or not _complete_attempts(r, n)
            or type(r.get("executed")) is not int or r["executed"] != n or r.get("skippedIndices") != []
            or not isinstance(completed, list) or any(type(i) is not int for i in completed)
            or completed != list(range(n)) or not isinstance(r.get("receipts"), list) or len(r["receipts"]) != n
            or not isinstance(r.get("results"), list) or len(r["results"]) != n
            or not all(isinstance(item, str) for item in r["results"])):
        return _edit_failure(r)
    for i, receipt in enumerate(r["receipts"]):
        step = actions[i] if clip_count is None else actions[0]
        expected = step.get("repeat", 1) if clip_count is None else 1
        named = step.get("type") == "transition"
        if (named or step.get("action") in _DEFAULT_TRANSITIONS) and not _transition_verified(receipt, step.get("freezeExtend", named)):
            return _edit_failure(r)
        if (_unconfirmed(receipt) or receipt.get("confirmed") is not True or receipt.get("uncertain") is not False
                or any(type(receipt.get(k)) is not int or receipt[k] != v
                       for k, v in (("index", i), ("attempted", expected), ("completed", expected)))):
            return _edit_failure(r)
    if raw or any(a.get("type") == "transition" or a.get("action") in _DEFAULT_TRANSITIONS for a in actions):
        return _fmt(r)
    if clip_count is not None:
        entry = actions[0]
        report = dict(r, applied=n, total=n, errors=0)
        if "action" in entry:
            report["correction"] = entry["action"]
        return _fmt(report)
    return ("AI executed" if token else "Executed") + f" {n} actions:\n" + "\n".join(r["results"])


@mcp.tool(annotations=_tool_annotations("batch_timeline_actions"))
def batch_timeline_actions(actions: str) -> str:
    """Execute multiple timeline/playback actions in sequence.
    Submit one guarded batch. Use up to 1000 entries, 10000 repetitions and ten seconds of waits.
    Check completed and uncertain repetitions before continuing after a partial result.
    Use guardedTimelineActionsV2 for dependent edits after navigation. Select the intended clip again.
    Set freezeExtend to a Boolean for a transition and inspect any trim or timing changes.
    Delete acts on the selection. Unsupported fields such as start and end, or duplicate
    keys anywhere in the batch, reject the whole request. Use exactly one name or effectID.

    actions: JSON array of action objects. Each action:
      {"type": "timeline", "action": "blade"}
      {"type": "playback", "action": "nextFrame"}
      {"type": "wait", "seconds": 0.5}

    Use blade_at_times() for cuts at specific times and
    add_markers_at_times() for timed markers.
    """
    try:
        action_list = json.loads(actions, object_pairs_hook=_unique_members)
        plan = _planned_actions(action_list)
    except json.JSONDecodeError as exc:
        return f"Invalid JSON: {exc}"
    except (ValueError, OverflowError, RecursionError) as exc:
        return f"Error: {exc}"
    return _guarded_actions(plan)


# ============================================================
# Timeline Analysis
# ============================================================
# Computes statistics the AI can use to understand the timeline
# before suggesting edits (pacing, flash frames, etc).

@mcp.tool(annotations=_tool_annotations("analyze_timeline"))
def analyze_timeline() -> str:
    """Analyze the current timeline: duration, clip count, pacing stats,
    potential issues (short clips, gaps). Returns a structured report.
    """
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return f"Error: {r.get('error', r)}"

    items = r.get("items", [])
    total_dur = r.get("duration", {}).get("seconds", 0)
    playhead = r.get("playheadTime", {}).get("seconds", 0)

    # Split items into clips vs transitions for separate stats
    clips = [i for i in items if "Transition" not in i.get("class", "")]
    transitions = [i for i in items if "Transition" in i.get("class", "")]
    durations = [i.get("duration", {}).get("seconds", 0) for i in clips]

    # Flag potential problems: flash frames (<0.5s) and overly long shots (>30s)
    short_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) < 0.5]
    long_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) > 30]

    avg_dur = sum(durations) / len(durations) if durations else 0
    min_dur = min(durations) if durations else 0
    max_dur = max(durations) if durations else 0

    # Pacing: compare average clip length in the first vs last quarter
    # to detect if the edit is accelerating or decelerating over time
    pacing = ""
    if len(durations) >= 4:
        q = len(durations) // 4
        q1_avg = sum(durations[:q]) / q if q else 0
        q4_avg = sum(durations[-q:]) / q if q else 0
        if q4_avg < q1_avg * 0.7:
            pacing = "Accelerating (cuts getting faster)"
        elif q4_avg > q1_avg * 1.3:
            pacing = "Decelerating (cuts getting slower)"
        else:
            pacing = "Steady"

    lines = [
        f"=== Timeline Analysis ===",
        f"Sequence: {r.get('sequenceName', '?')}",
        f"Duration: {total_dur:.1f}s ({total_dur/60:.1f}min)",
        f"Playhead: {playhead:.1f}s",
        f"",
        f"Clips: {len(clips)}",
        f"Transitions: {len(transitions)}",
        f"Avg clip duration: {avg_dur:.2f}s",
        f"Shortest clip: {min_dur:.2f}s",
        f"Longest clip: {max_dur:.2f}s",
    ]

    if pacing:
        lines.append(f"Pacing: {pacing}")

    # Issues
    issues = []
    if short_clips:
        issues.append(f"Flash frames: {len(short_clips)} clips < 0.5s")
    if long_clips:
        issues.append(f"Long clips: {len(long_clips)} clips > 30s")

    if issues:
        lines.append(f"\nPotential issues:")
        for issue in issues:
            lines.append(f"  - {issue}")
    else:
        lines.append(f"\nNo issues detected")

    return "\n".join(lines)


# ============================================================
# SRT/Transcript to Markers
# ============================================================
# Bulk marker placement. The bridge handles seeking internally
# so we don't have to move the playhead for each marker.

@mcp.tool(annotations=_tool_annotations("add_markers_at_times"))
def add_markers_at_times(markers: str) -> str:
    """Add multiple markers at specific times in a single batch call.
    Times are seconds relative to project start. Results include absolute timelineTime.

    markers: JSON array of marker objects. Each marker:
      {"time": 5.0, "name": "Scene 1", "kind": "standard"}
      {"time": 15.5, "name": "Chapter 1", "kind": "chapter"}
      {"time": 30.0, "name": "Review", "kind": "todo"}

    kind: "standard" (default), "chapter", or "todo"

    Returns count of markers successfully added.
    """
    try:
        marker_list = json.loads(markers)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    if not isinstance(marker_list, list) or not marker_list:
        return "Error: expected a nonempty array of markers"
    return _batch_result(_guarded_timeline("timeline.addMarkers", markers=marker_list), "markers", len(marker_list))


@mcp.tool(annotations=_tool_annotations("blade_at_times"))
def blade_at_times(times: str) -> str:
    """Blade (cut) the timeline at multiple specific times in a single batch call.
    Times are seconds relative to project start. Results include absolute timelineTime.

    times: JSON array of times in seconds. Example:
      [3.0, 6.0, 9.0, 12.0, 15.0]

    For regular intervals, compute all times first:
      To cut every 3 seconds across a 30-second timeline:
      [3.0, 6.0, 9.0, 12.0, 15.0, 18.0, 21.0, 24.0, 27.0]

    Returns count of cuts successfully applied.
    """
    try:
        time_list = json.loads(times)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    if not isinstance(time_list, list) or not time_list or not all(_finite(t) for t in time_list):
        return "Error: expected a nonempty array of finite cut times"
    return _batch_result(_guarded_timeline("timeline.bladeAtTimes", times=time_list), "cuts", len(time_list))


@mcp.tool(annotations=_tool_annotations("trim_clips_to_beats"))
def trim_clips_to_beats(
    grid: str = "beat",
    randomize: bool = False,
    random_min_step: int = 1,
    random_max_step: int = 4,
    random_seed: int = 1337,
    min_trim_seconds: float = 0.0,
    min_result_duration: float = 0.0,
    source_handle: str = "",
    target_handles: str = "",
    target_mode: str = "auto",
    dry_run: bool = False,
) -> str:
    """Trim video clips so they end on Apple beat-map boundaries from a music clip in the timeline.

    Uses Apple's timing metadata from a beat-detected audio clip already on the timeline.
    It preserves each target clip's start time and shortens the tail so the clip ends on:
      - the nearest valid beat before the current clip end (`grid="beat"`)
      - the nearest valid half-beat before the current clip end (`grid="half_beat"`)
      - the nearest valid bar before the current clip end (`grid="bar"`)

    If `randomize=True`, each clip picks a random valid boundary near its tail within the
    `random_min_step..random_max_step` window counted backward from the clip end.
    For example, with beat grid and `random_min_step=1`, `random_max_step=4`, each clip ends
    on one of the last 1-4 beat boundaries before its current end.

    Source selection:
      - If `source_handle` is provided, use that beat-detected clip.
      - Else prefer a selected beat-detected audio clip.
      - Else auto-discover the first beat-detected audio clip in the active timeline.

    Target selection:
      - If `target_handles` is provided, trim exactly those clips.
      - Else if non-source clips are selected, trim the selected video clips.
      - Else prefer connected/overlay video clips above the source lane.
      - Else trim all visible video clips except the source.

    Args:
        grid: "beat", "half_beat", "quarter_beat", "bar", "section", "random", "random_half_beat", or "random_quarter_beat"
        randomize: When true, pick a random tail-near grid point per clip
        random_min_step: Minimum step backward from the clip end when randomizing
        random_max_step: Maximum step backward from the clip end when randomizing
        random_seed: Seed for deterministic random trims
        min_trim_seconds: Skip trims smaller than this many seconds (0 = auto)
        min_result_duration: Skip trims that would leave a shorter clip than this (0 = auto)
        source_handle: Optional handle of the beat-detected audio clip in the active timeline
        target_handles: Optional JSON array of clip handles to trim
        target_mode: "auto", "selected", "overlay", or "all" when target_handles is omitted
        dry_run: When true, preview the trim plan without modifying the timeline

    Returns a preview or apply summary with the chosen source, grid preview, and per-clip plan.
    """
    parsed_target_handles = []
    if target_handles:
        try:
            parsed_target_handles = json.loads(target_handles)
        except json.JSONDecodeError as e:
            return f"Invalid target_handles JSON: {e}"
        if not isinstance(parsed_target_handles, list):
            return "target_handles must decode to a JSON array of clip handles"

    params = {
        "grid": grid,
        "randomize": randomize,
        "randomMinStep": random_min_step,
        "randomMaxStep": random_max_step,
        "randomSeed": random_seed,
        "dryRun": dry_run,
    }
    if target_mode:
        params["targetMode"] = target_mode
    if min_trim_seconds > 0:
        params["minTrimSeconds"] = min_trim_seconds
    if min_result_duration > 0:
        params["minResultDuration"] = min_result_duration
    if source_handle:
        params["sourceHandle"] = source_handle
    if parsed_target_handles:
        params["targetHandles"] = parsed_target_handles

    r = bridge.call("timeline.trimClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return _format_trim_to_beats_result(r, random_min_step, random_max_step, random_seed)


def _format_trim_to_beats_result(
    response: dict,
    random_min_step: int,
    random_max_step: int,
    random_seed: int,
) -> str:
    source = response.get("source", {})
    lines = [
        f"{'Previewing' if response.get('dryRun') else 'Applied'} {response.get('applied', 0)}/{response.get('planned', 0)} planned trims",
        f"Source: {source.get('name', '<unknown>')}  grid={response.get('grid')}  gridPoints={response.get('gridPointCount', 0)}",
    ]
    tempo = source.get("tempo")
    if tempo:
        lines[-1] += f"  tempo={tempo:.2f}"
    if response.get("targetMode"):
        lines[-1] += f"  targets={response.get('targetMode')}"
    if response.get("randomize"):
        lines.append(
            f"Random window: {random_min_step}-{random_max_step} steps  seed={response.get('randomSeed', random_seed)}"
        )

    preview = response.get("gridPreview", [])
    if preview:
        lines.append("Grid preview: " + ", ".join(f"{float(v):.2f}s" for v in preview))

    for entry in response.get("plan", []):
        status = entry.get("status", "?")
        name = entry.get("name", "")
        if status in {"planned", "applied"}:
            lines.append(
                f"  {name}: {entry['start']:.2f}s -> {entry['targetEnd']:.2f}s "
                f"(trim {entry['trimAmount']:.2f}s, new {entry['newDuration']:.2f}s) [{status}]"
            )
        else:
            lines.append(f"  {name}: {entry.get('reason', 'skipped')} [{status}]")

    return "\n".join(lines)


def _song_cut_preset(pace: str) -> dict | None:
    presets = {
        "natural": {
            "grid": "half_beat",
            "segment_min_step": 1,
            "segment_max_step": 4,
            "step_weights": {"1": 1, "2": 8, "4": 3},
            "label": "mostly whole-beat cuts, sometimes two beats, rarely paired half-beats",
        },
        "medium": {
            "grid": "half_beat",
            "segment_min_step": 2,
            "segment_max_step": 4,
            "label": "1-2 beat cuts on a half-beat grid",
        },
        "fast": {
            "grid": "half_beat",
            "segment_min_step": 1,
            "segment_max_step": 2,
            "step_weights": {"1": 1, "2": 4},
            "label": "half- to full-beat cuts, half-beats always paired",
        },
        "aggressive": {
            "grid": "quarter_beat",
            "segment_min_step": 1,
            "segment_max_step": 4,
            "label": "quarter- to full-beat cuts",
        },
    }
    return presets.get((pace or "").lower())


@mcp.tool(annotations=_tool_annotations("sync_clips_to_song_beats"))
def sync_clips_to_song_beats(
    mode: str = "beat",
    target_mode: str = "auto",
    overlay_only: bool = False,
    source_handle: str = "",
    dry_run: bool = False,
    random_min_step: int = 1,
    random_max_step: int = 4,
    random_seed: int = 1337,
    min_trim_seconds: float = 0.0,
    min_result_duration: float = 0.0,
) -> str:
    """Sync timeline clips to a selected song's Apple beat map with editor-friendly defaults.

    This is the simpler wrapper over `trim_clips_to_beats()`:
      - source clip: selected beat-detected song, or the first detected song in the timeline
      - targets: selected video clips, overlay clips, or all visible clips depending on `target_mode`

    Args:
        mode: "beat", "half_beat", "quarter_beat", "bar", "section", "random", "random_half_beat", or "random_quarter_beat"
        target_mode: "auto", "selected", "overlay", or "all"
        overlay_only: Shortcut for target_mode="overlay"
        source_handle: Optional handle of the beat-detected song clip
        dry_run: Preview the trim plan without changing the timeline
        random_min_step: Random tail-window minimum when mode is random
        random_max_step: Random tail-window maximum when mode is random
        random_seed: Seed for deterministic random trims
        min_trim_seconds: Skip trims below this size (0 = auto)
        min_result_duration: Skip trims that would leave a shorter result (0 = auto)
    """
    effective_target_mode = "overlay" if overlay_only else target_mode
    randomize = mode in {"random", "random_half", "random_half_beat", "random_quarter", "random_quarter_beat"}
    params = {
        "grid": mode,
        "targetMode": effective_target_mode,
        "randomize": randomize,
        "randomMinStep": random_min_step,
        "randomMaxStep": random_max_step,
        "randomSeed": random_seed,
        "dryRun": dry_run,
    }
    if source_handle:
        params["sourceHandle"] = source_handle
    if min_trim_seconds > 0:
        params["minTrimSeconds"] = min_trim_seconds
    if min_result_duration > 0:
        params["minResultDuration"] = min_result_duration

    r = bridge.call("timeline.trimClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return _format_trim_to_beats_result(r, random_min_step, random_max_step, random_seed)


@mcp.tool(annotations=_tool_annotations("build_song_cut"))
def build_song_cut(
    pace: str = "natural",
    project_name: str = "Song Beat Cut",
    event_name: str = "",
    clip_handles: str = "",
    source_handle: str = "",
    source_project_name: str = "",
    clip_source_project_name: str = "",
    max_segments: int = 0,
    random_seed: int = 1337,
    allow_clip_reuse: bool = True,
    include_audio: bool = True,
    build_mode: str = "native",
    target_current_timeline: bool = False,
    dry_run: bool = False,
) -> str:
    """Build a no-gap main-timeline cut against a selected song using simple pacing presets.

    This is the simplified wrapper over `assemble_random_clips_to_song_beats()`:
      - it always creates a contiguous primary-storyline cut
      - it keeps the selected song attached underneath as the timing bed
      - it chooses the beat subdivision and cut length spread from `pace`

    Pace presets:
      - `natural`: mostly whole-beat cuts, sometimes two beats, rarely half-beats
      - `medium`: half-beat grid, random cuts of 1-2 beats
      - `fast`: half-beat grid, random cuts of 0.5-1 beat
      - `aggressive`: quarter-beat grid, random cuts of 0.25-1 beat

    Args:
        pace: "natural", "medium", "fast", or "aggressive"
        project_name: Name of the generated project
        event_name: Optional browser event filter for the clip pool
        clip_handles: Optional JSON array of browser clip handles
        source_handle: Optional handle of the beat-detected song clip in the timeline
        source_project_name: Optional sequence name containing the beat-detected song clip
        clip_source_project_name: Optional sequence name whose timeline clips should form the reusable video pool
        max_segments: Optional hard limit on generated cuts (0 = full song)
        random_seed: Seed for deterministic assembly
        allow_clip_reuse: Reuse browser clips when the pool is smaller than the song
        include_audio: Include the selected song as the audio track in the generated sequence
        build_mode: "native" for direct in-app assembly, or "fcpxml" for the XML import variant
        target_current_timeline: For native builds only, append directly into the active empty timeline instead of creating a new project
        dry_run: Preview the assembly plan without creating the native sequence
    """
    preset = _song_cut_preset(pace)
    if not preset:
        return 'pace must be one of: "natural", "medium", "fast", "aggressive"'

    result = assemble_random_clips_to_song_beats(
        grid=preset["grid"],
        project_name=project_name,
        event_name=event_name,
        clip_handles=clip_handles,
        source_handle=source_handle,
        source_project_name=source_project_name,
        clip_source_project_name=clip_source_project_name,
        segment_min_step=preset["segment_min_step"],
        segment_max_step=preset["segment_max_step"],
        step_weights=json.dumps(preset["step_weights"]) if preset.get("step_weights") else "",
        max_segments=max_segments,
        random_seed=random_seed,
        allow_clip_reuse=allow_clip_reuse,
        include_audio=include_audio,
        build_mode=build_mode,
        target_current_timeline=target_current_timeline,
        dry_run=dry_run,
    )

    prefix = (
        f"Preset: {pace.lower()}  {preset['label']}\n"
        f"Build mode: {build_mode.lower()}\n"
        f"Song attached underneath generated primary storyline"
    )
    return f"{prefix}\n{result}"


@mcp.tool(annotations=_tool_annotations("assemble_random_clips_to_song_beats"))
def assemble_random_clips_to_song_beats(
    grid: str = "half_beat",
    project_name: str = "Beat Random Cut",
    event_name: str = "",
    clip_handles: str = "",
    source_handle: str = "",
    source_project_name: str = "",
    clip_source_project_name: str = "",
    segment_min_step: int = 1,
    segment_max_step: int = 4,
    step_weights: str = "",
    max_segments: int = 0,
    random_seed: int = 1337,
    allow_clip_reuse: bool = True,
    include_audio: bool = True,
    build_mode: str = "native",
    target_current_timeline: bool = False,
    dry_run: bool = False,
) -> str:
    """Build a new sequence by randomly assigning browser clips to a selected song's Apple beat map.

    Uses the Apple beat-detected song already on the active timeline as the timing source,
    or from `source_project_name` when the active timeline is just the target container.
    The generated video clips are placed contiguously on the primary storyline with no gaps;
    the song audio is attached underneath as the timing bed.
    The video pool comes from either:
      - timeline clips in `clip_source_project_name`, or
      - browser clips in the active library:
      - if `clip_handles` is provided, use exactly those browser clips
      - else if `event_name` is provided, pull clips from matching events
      - else use all browser video clips in the active library

    Segment timing:
      - `grid` chooses the beat map: beat, half_beat, quarter_beat, bar, or section
      - `segment_min_step..segment_max_step` controls how many grid intervals each cut spans
      - `step_weights` can bias specific step sizes, for example `{"1": 1, "2": 8, "4": 3}`
      - clips are chosen randomly for each segment, with optional reuse

    Args:
        grid: "beat", "half_beat", "quarter_beat", "bar", or "section"
        project_name: Name of the generated random-cut project
        event_name: Optional browser event filter for the clip pool
        clip_handles: Optional JSON array of browser clip handles
        source_handle: Optional handle of the beat-detected song clip in the timeline
        source_project_name: Optional sequence name containing the beat-detected song clip
        clip_source_project_name: Optional sequence name whose timeline clips form the reusable video pool
        segment_min_step: Minimum number of grid intervals per cut
        segment_max_step: Maximum number of grid intervals per cut
          For example, quarter_beat with 1..4 gives random quarter-, half-, three-quarter-, and full-beat cut lengths.
        step_weights: Optional JSON object mapping step size to relative weight
        max_segments: Optional hard limit on generated cuts (0 = full song)
        random_seed: Seed for deterministic assembly
        allow_clip_reuse: Reuse browser clips when the pool is smaller than the song
        include_audio: Include the selected song as the audio track in the generated sequence
        build_mode: "native" for direct in-app assembly, or "fcpxml" for the XML import variant
        target_current_timeline: For native builds only, append directly into the active empty timeline instead of creating a new project
        dry_run: Preview the assembly plan without creating the native sequence
    """
    parsed_clip_handles = []
    if clip_handles:
        try:
            parsed_clip_handles = json.loads(clip_handles)
        except json.JSONDecodeError as e:
            return f"Invalid clip_handles JSON: {e}"
        if not isinstance(parsed_clip_handles, list):
            return "clip_handles must decode to a JSON array of browser clip handles"

    parsed_step_weights = {}
    if step_weights:
        try:
            parsed_step_weights = json.loads(step_weights)
        except json.JSONDecodeError as e:
            return f"Invalid step_weights JSON: {e}"
        if not isinstance(parsed_step_weights, dict):
            return "step_weights must decode to a JSON object of step -> weight"

    params = {
        "grid": grid,
        "projectName": project_name,
        "segmentMinStep": segment_min_step,
        "segmentMaxStep": segment_max_step,
        "randomSeed": random_seed,
        "allowClipReuse": allow_clip_reuse,
        "includeAudio": include_audio,
        "buildMode": build_mode,
        "targetCurrentTimeline": target_current_timeline,
        "dryRun": dry_run,
    }
    if parsed_step_weights:
        params["stepWeights"] = parsed_step_weights
    if event_name:
        params["eventName"] = event_name
    if parsed_clip_handles:
        params["clipHandles"] = parsed_clip_handles
    if source_handle:
        params["sourceHandle"] = source_handle
    if source_project_name:
        params["sourceProjectName"] = source_project_name
    if clip_source_project_name:
        params["clipSourceProjectName"] = clip_source_project_name
    if max_segments > 0:
        params["maxSegments"] = max_segments

    r = bridge.call("timeline.assembleRandomClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    source = r.get("source", {})
    lines = [
        f"{'Previewing' if r.get('dryRun') else 'Built'} {r.get('assignedClipCount', 0)}/{r.get('segmentCount', 0)} beat segments",
        f"Source: {source.get('name', '<unknown>')}  grid={r.get('grid')}  tempo={source.get('tempo', 0):.2f}  pool={r.get('clipPoolCount', 0)}",
        f"Project: {r.get('projectName', project_name)}  build={r.get('buildMethod', 'native')}  gaps={r.get('gapCount', 0)}  seed={r.get('randomSeed', random_seed)}",
    ]
    if not r.get("dryRun"):
        lines.append(
            f"Song attached: {'yes' if r.get('songAudioInserted') else 'no'}"
        )
    for entry in r.get("plan", [])[:12]:
        if entry.get("status") == "gap":
            lines.append(
                f"  gap: {entry.get('timelineStartSeconds', 0):.2f}s +{entry.get('durationSeconds', 0):.2f}s"
            )
        else:
            lines.append(
                f"  {entry.get('clipName', 'Clip')}: {entry.get('timelineStartSeconds', 0):.2f}s "
                f"+{entry.get('durationSeconds', 0):.2f}s from {entry.get('clipEvent', '')}"
            )
    if len(r.get("plan", [])) > 12:
        lines.append(f"  ... {len(r['plan']) - 12} more")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("import_srt_as_markers"))
def import_srt_as_markers(srt_content: str) -> str:
    """Import SRT subtitle content as markers in the current timeline.
    Each subtitle becomes a standard marker at the corresponding timecode.

    srt_content: SRT file content as string. Example:
      1
      00:00:05,000 --> 00:00:10,000
      Hello world

      2
      00:01:30,500 --> 00:01:35,000
      Second subtitle
    """
    import re

    # Parse SRT format: sequential blocks of "index / timestamp / text"
    blocks = re.split(r'\n\n+', srt_content.strip())
    marker_list = []

    for block in blocks:
        lines = block.strip().split('\n')
        if len(lines) < 3:  # need at least: index line, timestamp line, text line
            continue

        # We only use the start time -- FCP markers are points, not ranges
        ts_match = re.match(r'(\d{2}):(\d{2}):(\d{2})[,.](\d{3})', lines[1])
        if not ts_match:
            continue

        h, m, s, ms = int(ts_match.group(1)), int(ts_match.group(2)), int(ts_match.group(3)), int(ts_match.group(4))
        total_seconds = h * 3600 + m * 60 + s + ms / 1000.0
        text = ' '.join(lines[2:]).strip()

        marker_list.append({"time": total_seconds, "name": text, "kind": "standard"})

    if not marker_list:
        return "Error: No valid SRT entries found"

    result = _batch_result(_guarded_timeline("timeline.addMarkers", markers=marker_list), "markers", len(marker_list))
    if isinstance(result, FailedResult):
        return result
    return f"Imported {len(marker_list)}/{len(marker_list)} markers from SRT"


# ============================================================
# Library & Project Management
# ============================================================
# Thin wrappers around FCP's FFLibraryDocument class methods.

@mcp.tool(annotations=_tool_annotations("get_active_libraries"))
def get_active_libraries() -> str:
    """Get list of currently open libraries in FCP."""
    r = bridge.call("system.callMethodWithArgs", target="FFLibraryDocument",
                    selector="copyActiveLibraries", args=[], classMethod=True, returnHandle=True)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("is_library_updating"))
def is_library_updating() -> str:
    """Check if any library is currently being updated/saved."""
    r = bridge.call("system.callMethod", className="FFLibraryDocument",
                    selector="isAnyLibraryUpdating", classMethod=True)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Runtime Introspection
# ============================================================
# Reverse-engineering tools — enumerate classes, explore methods,
# inspect the class hierarchy. Use these to discover new APIs.

@mcp.tool(annotations=_tool_annotations("get_classes"))
def get_classes(filter: str = "") -> str:
    """List ObjC classes loaded in FCP's process.
    Common prefixes: FF (Flexo), OZ (Ozone), PE (ProEditor), LK (LunaKit), TK (TimelineKit), IX (Interchange).
    """
    r = bridge.call("system.getClasses", filter=filter) if filter else bridge.call("system.getClasses")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    classes = r.get("classes", [])
    count = r.get("count", len(classes))
    if count > 200:
        return f"Found {count} classes matching '{filter}'. Showing first 200:\n" + "\n".join(classes[:200])
    return f"Found {count} classes:\n" + "\n".join(classes)


@mcp.tool(annotations=_tool_annotations("get_methods"))
def get_methods(class_name: str, include_super: bool = False) -> str:
    """List all methods on an ObjC class with type encodings."""
    r = bridge.call("system.getMethods", className=class_name, includeSuper=include_super)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    lines = [f"=== {class_name} ==="]
    lines.append(f"\nInstance methods ({r.get('instanceMethodCount', 0)}):")
    for name in sorted(r.get("instanceMethods", {}).keys()):
        info = r["instanceMethods"][name]
        lines.append(f"  - {name}  ({info.get('typeEncoding', '')})")
    lines.append(f"\nClass methods ({r.get('classMethodCount', 0)}):")
    for name in sorted(r.get("classMethods", {}).keys()):
        info = r["classMethods"][name]
        lines.append(f"  + {name}  ({info.get('typeEncoding', '')})")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_properties"))
def get_properties(class_name: str) -> str:
    """List declared @property definitions on an ObjC class."""
    r = bridge.call("system.getProperties", className=class_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    lines = [f"{class_name}: {r.get('count', 0)} properties"]
    for p in r.get("properties", []):
        lines.append(f"  {p['name']}: {p['attributes']}")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_ivars"))
def get_ivars(class_name: str) -> str:
    """List instance variables of an ObjC class with their types."""
    r = bridge.call("system.getIvars", className=class_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    lines = [f"{class_name}: {r.get('count', 0)} ivars"]
    for iv in r.get("ivars", []):
        lines.append(f"  {iv['name']}: {iv['type']}")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_protocols"))
def get_protocols(class_name: str) -> str:
    """List protocols adopted by an ObjC class."""
    r = bridge.call("system.getProtocols", className=class_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return f"{class_name}: {r.get('count', 0)} protocols\n" + "\n".join(f"  {p}" for p in r.get("protocols", []))


@mcp.tool(annotations=_tool_annotations("get_superchain"))
def get_superchain(class_name: str) -> str:
    """Get the inheritance chain for an ObjC class."""
    r = bridge.call("system.getSuperchain", className=class_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return " -> ".join(r.get("superchain", []))


@mcp.tool(annotations=_tool_annotations("explore_class"))
def explore_class(class_name: str) -> str:
    """Comprehensive overview of an ObjC class: inheritance, protocols, properties, ivars, key methods."""
    lines = [f"=== {class_name} ===\n"]
    r = bridge.call("system.getSuperchain", className=class_name)
    if not _err(r):
        lines.append("Inheritance: " + " -> ".join(r.get("superchain", [])))
    r = bridge.call("system.getProtocols", className=class_name)
    if not _err(r) and r.get("count", 0) > 0:
        lines.append(f"\nProtocols ({r['count']}): " + ", ".join(r.get("protocols", [])))
    r = bridge.call("system.getProperties", className=class_name)
    if not _err(r) and r.get("count", 0) > 0:
        lines.append(f"\nProperties ({r['count']}):")
        for p in r.get("properties", [])[:30]:
            lines.append(f"  {p['name']}")
    r = bridge.call("system.getIvars", className=class_name)
    if not _err(r) and r.get("count", 0) > 0:
        lines.append(f"\nIvars ({r['count']}):")
        for iv in r.get("ivars", [])[:15]:
            lines.append(f"  {iv['name']}: {iv['type']}")
    r = bridge.call("system.getMethods", className=class_name)
    if not _err(r):
        im = r.get("instanceMethodCount", 0)
        cm = r.get("classMethodCount", 0)
        lines.append(f"\nMethods: {im} instance, {cm} class")
        if cm > 0:
            lines.append(f"\nClass methods:")
            for name in sorted(r.get("classMethods", {}).keys()):
                lines.append(f"  + {name}")
        # Surface the most interesting methods -- the ones an AI is likely to want to call
        keywords = ['get', 'set', 'current', 'active', 'selected', 'add', 'remove',
                    'create', 'delete', 'open', 'close', 'name', 'items', 'clip', 'effect', 'marker']
        notable = [m for m in sorted(r.get("instanceMethods", {}).keys()) if any(k in m.lower() for k in keywords)]
        if notable:
            lines.append(f"\nNotable instance methods ({len(notable)} of {im}):")
            for m in notable[:50]:
                lines.append(f"  - {m}")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("search_methods"))
def search_methods(class_name: str, keyword: str) -> str:
    """Search for methods on a class by keyword."""
    r = bridge.call("system.getMethods", className=class_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    lines = []
    for name in sorted(r.get("instanceMethods", {}).keys()):
        if keyword.lower() in name.lower():
            lines.append(f"  - {name}  ({r['instanceMethods'][name].get('typeEncoding', '')})")
    for name in sorted(r.get("classMethods", {}).keys()):
        if keyword.lower() in name.lower():
            lines.append(f"  + {name}  ({r['classMethods'][name].get('typeEncoding', '')})")
    if not lines:
        return f"No methods matching '{keyword}' on {class_name}"
    return f"Methods matching '{keyword}' on {class_name} ({len(lines)}):\n" + "\n".join(lines)


# -- Low-level escape hatches for arbitrary ObjC calls --

@mcp.tool(annotations=_tool_annotations("call_method"))
def call_method(class_name: str, selector: str, class_method: bool = True) -> str:
    """Call a zero-argument ObjC method. For methods WITH arguments, use call_method_with_args instead."""
    r = bridge.call("system.callMethod", className=class_name, selector=selector, classMethod=class_method)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("raw_call"))
def raw_call(method: str, params: str = "{}") -> str:
    """Send a raw JSON-RPC call to SpliceKit. Last resort when no other tool fits."""
    try:
        strict = method in ("timeline.action", "command.execute", "timeline.batchActions", "fcpxml.import")
        p = json.loads(params, object_pairs_hook=_unique_members if strict else None)
    except (ValueError, RecursionError) as e:
        return f"Invalid JSON params: {e}"
    if not isinstance(p, dict):
        return "Error: params must be a JSON object"
    if method in ("timeline.action", "command.execute"):
        return _single_action(method, p)
    if method in ("fcpxml.export", "flexmusic.renderToFile") and "expectedDestination" in p:
        target = p.get("path" if method == "fcpxml.export" else "outputPath")
        if not target or p.get("replaceExisting") is not True:
            return "Error: expectedDestination requires a named output and explicit replacement."
        try:
            path = _output_path(target, "")
            if method == "fcpxml.export" and path.suffix.lower() == ".fcpxmld":
                path = path / "Info.fcpxml"
            before = _destination_stamp(path)
            if not _same_revision(p["expectedDestination"], before):
                return "Error: Destination changed before export."
            if method == "fcpxml.export":
                return _fmt(_native_output(path, True, expected=before))
            return _fmt(_native_output(path, True, expected=before, songUID=p.get("songUID"),
                                       durationSeconds=p.get("durationSeconds"), format=p.get("format", "m4a")))
        except (BridgeError, OSError, ValueError) as exc:
            return f"Error: export failed: {exc}"
    if method == "fcpxml.export":
        return export_xml(p.get("path", ""), p.get("replaceExisting", False))
    if method == "flexmusic.renderToFile":
        return flexmusic_render_to_file(p.get("songUID"), p.get("durationSeconds"), p.get("outputPath"),
                                        p.get("format", "m4a"), p.get("replaceExisting", False))
    if method == "fcpxml.import":
        bound = "expectedDestinationToken" in p
        if bound and not isinstance(p["expectedDestinationToken"], str):
            return "Error: Expected a nonempty destination token"
        if "requireProject" in p and type(p["requireProject"]) is not bool:
            return "Error: requireProject must be a Boolean"
        try:
            return _fmt(_insert_xml(p.get("xml"), p.get("internal", False),
                                    require_project=p.get("requireProject", True if bound else None),
                                    allow_file_fallback=p.get("allowFileFallback"),
                                    expected_token=p.get("expectedDestinationToken")))
        except (BridgeError, ValueError) as exc:
            return f"Error: {exc}"
    if method in _TRANSCRIPT_EDITS:
        return _transcript_edit(method, **p)
    if method == "inspector.set" and p.get("atPlayhead"):
        r = bridge.guarded_call(method, ["volumeAtPlayhead", "volumeKeyframeVerified", "volumeCurveVerified"], **p)
        if (_unconfirmed(r) or r.get("status") != "ok" or r.get("keyframeVerified") is not True
                or r.get("volumeCurveVerified") is not True or r.get("atPlayhead") is not True):
            return FailedResult(_fmt(r))
        return _fmt(r)
    if method == "transitions.apply":
        return _apply_transition(**p)
    if method in ("command.ai", "command.aiGemma", "timeline.captureBladeTarget") or (
            method == "scene.detect" and "expectedPlanToken" in p):
        reply = _guarded_timeline(method, **p)
        return _edit_failure(reply) if _unconfirmed(reply) else _fmt(reply)
    if method == "timeline.batchExport":
        return _batch_result(bridge.call(method, **p), "clips")
    if method == "timeline.batchActions":
        actions = p.get("actions")
        if (not isinstance(actions, list) or not actions or set(p) - {"actions", "clipCount", "expectedPlanToken"}
                or ("clipCount" in p and "expectedPlanToken" in p)):
            return "Error: Expected actions with an optional clipCount or expectedPlanToken"
        try:
            for step in actions:
                _action_fields(step, patterns=False)
        except ValueError as exc:
            return f"Error: {exc}"
        r = _guarded_timeline(method, **p)
        return _action_report(r, actions, p.get("clipCount"), raw=True)
    if method in ("timeline.bladeAtTimes", "timeline.addMarkers"):
        key, field = ("cuts", "times") if method == "timeline.bladeAtTimes" else ("markers", "markers")
        if not isinstance(p.get(field), list):
            return f"Error: Expected an array of {field}"
        return _batch_result(_guarded_timeline(method, **p), key, len(p[field]))
    r = bridge.call(method, p)
    if method == "inspector.set" and isinstance(r, dict) and _err(r):
        return FailedResult(_fmt(r))
    return _fmt(r)


# ============================================================
# Transcript-Based Editing
# ============================================================
# Text-based editing: transcribe clips, then edit the video by
# editing the text. Delete words to remove video segments,
# drag words to reorder clips.

@mcp.tool(annotations=_tool_annotations("open_transcript"))
def open_transcript(file_url: str = "", force_retranscribe: bool = False) -> str:
    """Open the transcript panel and start transcribing.

    If no file_url is provided, transcribes all clips on the current timeline.
    If file_url is provided, transcribes that specific audio/video file.

    By default, if a persisted transcript exists it will be restored without
    re-running analysis. Set force_retranscribe=True to discard the cache
    and run a fresh transcription.

    The transcript panel allows text-based editing:
    - Clicking a word jumps the playhead to that time
    - Deleting words removes those segments from the timeline
    - Dragging words reorders clips on the timeline

    Transcription is async - use get_transcript() to check progress and results.
    """
    params = {}
    if file_url:
        params["fileURL"] = file_url
    if force_retranscribe:
        params["forceRetranscribe"] = True
    r = bridge.call("transcript.open", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_transcript"))
def get_transcript() -> str:
    """Get the current transcript state, including all words with timestamps, speakers, and silences.

    Returns:
    - status: idle/transcribing/ready/error
    - revision: pass as expected_revision for word, silence and speaker edits
    - wordCount: number of transcribed words
    - silenceCount: number of detected pauses/silences
    - text: full transcript text (with segment headers and silence markers)
    - words: array of {index, text, startTime, endTime, duration, confidence, speaker}
    - silences: array of {startTime, endTime, duration, startTimecode, endTimecode}
    - progress: {completed, total} when transcribing

    Use this after open_transcript() to check when transcription is complete
    and to get the word list for editing operations.
    """
    r = bridge.call("transcript.getState")
    if _err(r):
        return f"Error: {r.get('error', r)}"

    # Format nicely
    lines = [f"Status: {r.get('status', 'unknown')}"]
    if r.get("revision"):
        lines.append(f"Revision: {r['revision']}")
    lines.append(f"Words: {r.get('wordCount', 0)}")
    lines.append(f"Silences: {r.get('silenceCount', 0)}")
    lines.append(f"Silence threshold: {r.get('silenceThreshold', 0.3):.1f}s")

    if r.get('gapBuckets'):
        gb = r['gapBuckets']
        buckets = ' | '.join(f">={k}: {gb[k]}" for k in sorted(gb.keys()))
        lines.append(f"Gap histogram: {buckets}")

    if r.get('progress'):
        p = r['progress']
        lines.append(f"Progress: {p.get('completed', 0)}/{p.get('total', 0)} clips")

    if r.get('text'):
        text = r['text']
        if len(text) > 2000:
            text = text[:2000] + "..."
        lines.append(f"\nTranscript:\n{text}")

    if r.get('silences'):
        lines.append(f"\nSilences ({len(r['silences'])} pauses):")
        for s in r['silences']:
            lines.append(f"  {s.get('startTimecode', '?')} - {s.get('endTimecode', '?')} "
                         f"({s['duration']:.1f}s) after word [{s.get('afterWordIndex', '?')}]")

    if r.get('words'):
        lines.append(f"\nWord list ({len(r['words'])} words):")
        for w in r['words']:
            conf = w.get('confidence', 0) * 100
            speaker = w.get('speaker', 'Unknown')
            lines.append(f"  [{w['index']:3d}] {w['startTime']:7.2f}s - {w['endTime']:7.2f}s "
                         f"({conf:3.0f}%) [{speaker}] \"{w['text']}\"")

    if r.get('error'):
        lines.append(f"\nError: {r['error']}")

    return "\n".join(lines)


_TRANSCRIPT_EDITS = {"transcript.deleteWords", "transcript.moveWords", "transcript.setSpeaker",
                     "transcript.deleteSilences"}


def _transcript_edit(method, expectedRevision="", **params):
    # Never fetch a newer generation to satisfy indices chosen from an earlier read.
    if not isinstance(expectedRevision, str) or not expectedRevision.strip():
        return "Error: Pass expected_revision from the transcript or search result you reviewed."
    if method != "transcript.deleteSilences" and (
            type(params.get("count")) is not int or params["count"] <= 0
            or type(params.get("startIndex")) is not int or params["startIndex"] < 0):
        return "Error: Expected a nonnegative word index and positive count."
    r = bridge.guarded_call(method, ["transcriptRevision"], expectedRevision=expectedRevision, **params)
    if _unconfirmed(r) or r.get("status") != "ok":
        return _edit_failure(r)
    if method == "transcript.deleteSilences":
        total = r.get("totalSilences")
        valid = (type(total) is int and total >= 0 and type(r.get("deletedCount")) is int
                 and r["deletedCount"] == total)
    elif method == "transcript.setSpeaker":
        valid = all(type(r.get(key)) is type(params.get(key)) and r.get(key) == params.get(key)
                    for key in ("speaker", "startIndex", "count"))
    else:
        key = "deletedWords" if method == "transcript.deleteWords" else "movedWords"
        valid = type(r.get(key)) is int and r[key] == params["count"]
    return _fmt(r) if valid else _edit_failure(r)


@mcp.tool(annotations=_tool_annotations("delete_transcript_words"))
def delete_transcript_words(start_index: int, count: int, expected_revision: str) -> str:
    """Delete words from the transcript, which removes the corresponding video segments.

    This performs a ripple delete on the timeline:
    1. Blades at the start time of the first word
    2. Blades at the end time of the last word
    3. Selects and deletes the segment between the blades

    Args:
        expected_revision: Revision from get_transcript or search_transcript. Read again after each edit.
        start_index: Index of the first word to delete (from get_transcript word list)
        count: Number of consecutive words to delete

    The timeline gap closes automatically (ripple delete).
    Use timeline_action("undo") to reverse.
    """
    return _transcript_edit("transcript.deleteWords", expected_revision,
                            startIndex=start_index, count=count)


@mcp.tool(annotations=_tool_annotations("move_transcript_words"))
def move_transcript_words(start_index: int, count: int, dest_index: int, expected_revision: str) -> str:
    """Move words in the transcript to a new position, which reorders clips on the timeline.

    This performs a cut-and-paste on the timeline:
    1. Blades at source start/end to isolate the segment
    2. Cuts the segment
    3. Moves playhead to the destination position
    4. Pastes the segment

    Args:
        expected_revision: Revision from get_transcript or search_transcript. Read again after each edit.
        start_index: Index of the first word to move
        count: Number of consecutive words to move
        dest_index: Target position in the word list (the words will be inserted before this index)

    Use timeline_action("undo") to reverse.
    """
    return _transcript_edit("transcript.moveWords", expected_revision,
                            startIndex=start_index, count=count, destIndex=dest_index)


@mcp.tool(annotations=_tool_annotations("close_transcript"))
def close_transcript() -> str:
    """Close the transcript panel."""
    r = bridge.call("transcript.close")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Transcript panel closed."


@mcp.tool(annotations=_tool_annotations("search_transcript"))
def search_transcript(query: str) -> str:
    """Search the transcript for text or special keywords.

    Args:
        query: Search text to find in the transcript.
               Special keywords: "pauses" or "silences" to find all detected pauses.

    Returns matching words or silences with timestamps and the revision to use as expected_revision.
    Also updates the UI to highlight matches.
    """
    r = bridge.call("transcript.search", query=query)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Query: {r.get('query', query)}"]
    if r.get("revision"):
        lines.append(f"Revision: {r['revision']}")
    lines.append(f"Results: {r.get('resultCount', 0)}")

    results = r.get("results", [])
    for res in results:
        if res.get("type") == "silence":
            lines.append(f"  [Pause] {res['startTime']:.2f}s - {res['endTime']:.2f}s ({res['duration']:.1f}s)")
        else:
            lines.append(f"  [{res.get('index', '?'):3d}] {res['startTime']:.2f}s - {res['endTime']:.2f}s "
                         f"({res.get('confidence', 0)*100:.0f}%) \"{res.get('text', '')}\"")

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("delete_transcript_silences"))
def delete_transcript_silences(min_duration: float = 0.0, *, expected_revision: str) -> str:
    """Delete all detected silences/pauses from the timeline.

    This performs batch ripple-deletes on all silence gaps, removing dead air
    from the video. Silences are deleted from end to start to maintain accuracy.

    Args:
        expected_revision: Revision from get_transcript or search_transcript. Read again after each edit.
        min_duration: Minimum silence duration in seconds to delete. Default 0 = all silences.
                      Use 0.5 to only delete pauses longer than half a second, etc.

    Use timeline_action("undo") repeatedly to reverse.
    """
    return _transcript_edit("transcript.deleteSilences", expected_revision,
                            minDuration=min_duration)


@mcp.tool(annotations=_tool_annotations("set_transcript_speaker"))
def set_transcript_speaker(start_index: int, count: int, speaker: str, expected_revision: str) -> str:
    """Assign a speaker name to a range of words in the transcript.

    Args:
        expected_revision: Revision from get_transcript or search_transcript. Read again after each edit.
        start_index: Index of the first word to label
        count: Number of consecutive words to label
        speaker: Speaker name (e.g., "Host", "Guest", "Speaker 1")

    This updates the speaker labels in the transcript display.
    """
    return _transcript_edit("transcript.setSpeaker", expected_revision,
                            speaker=speaker, startIndex=start_index, count=count)


@mcp.tool(annotations=_tool_annotations("set_silence_threshold"))
def set_silence_threshold(threshold: float) -> str:
    """Set the minimum gap duration (seconds) to detect as a silence/pause.

    Args:
        threshold: Duration in seconds. Default is 0.3 (300ms).
                   Lower values detect shorter pauses, higher values only long ones.

    Takes effect immediately — silences are recomputed from existing word
    timings without re-transcription. Returns the updated silence count.
    """
    r = bridge.call("transcript.setSilenceThreshold", threshold=threshold)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Effects (video filters, generators, titles, audio)
# ============================================================
# Enumerate FCP's installed effects and apply them to clips.
# FCP organizes effects by type (filter, generator, title, audio).

@mcp.tool(annotations=_tool_annotations("list_effects"))
def list_effects(type: str = "filter", filter: str = "") -> str:
    """List available effects in FCP by type.

    Args:
        type: "filter" (video effects), "generator", "title", "audio", or "all"
        filter: Optional search string to filter by name or category.

    Returns effect name, effectID, category, and type for each.
    Use the effectID or name with apply_effect() to add one.
    """
    params = {"type": type}
    if filter:
        params["filter"] = filter
    r = bridge.call("effects.listAvailable", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    effects = r.get("effects", [])
    lines = [f"Available {type} effects: {r.get('count', len(effects))}"]
    lines.append("")

    if effects:
        lines.append(f"{'Name':<30} {'Category':<25} {'Type':<12} {'Effect ID'}")
        lines.append("-" * 100)
        for e in effects:
            lines.append(
                f"{e['name']:<30} {e.get('category', ''):<25} "
                f"{e.get('type', ''):<12} {e['effectID'][:40]}"
            )
    else:
        lines.append("No effects found.")

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("apply_effect"))
def apply_effect(name: str = "", effectID: str = "") -> str:
    """Apply a video effect, generator, or title to the selected clip(s).

    Select a clip first with timeline_action("selectClipAtPlayhead").
    Use list_effects() to see available effects.

    Args:
        name: Display name of the effect (e.g. "Gaussian Blur", "Vignette")
        effectID: The effect ID string

    Supports undo via timeline_action("undo").
    """
    if not name and not effectID:
        return "Error: provide either name or effectID"

    params = {}
    if effectID:
        params["effectID"] = effectID
    if name:
        params["name"] = name

    r = bridge.call("effects.apply", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return f"Applied effect: {r.get('effect', '?')} ({r.get('effectID', '')})"


# ============================================================
# Transitions
# ============================================================
# FCP has 376+ built-in transitions. These tools enumerate them
# and apply them at edit points (between adjacent clips).

@mcp.tool(annotations=_tool_annotations("list_transitions"))
def list_transitions(filter: str = "") -> str:
    """List all available video transitions installed in FCP.

    Returns transition name, effectID, and category for each.
    Use the effectID or name with apply_transition() to add one.

    Args:
        filter: Optional search string to filter by name or category.
    """
    params = {}
    if filter:
        params["filter"] = filter
    r = bridge.call("transitions.list", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    transitions = r.get("transitions", [])
    default = r.get("defaultTransition", {})

    lines = [f"Available transitions: {r.get('count', len(transitions))}"]
    lines.append(f"Default: {default.get('name', '?')} ({default.get('effectID', '?')})")
    lines.append("")

    if transitions:
        lines.append(f"{'Name':<30} {'Category':<30} {'Effect ID'}")
        lines.append("-" * 90)
        for t in transitions:
            lines.append(
                f"{t['name']:<30} {t.get('category', ''):<30} {t['effectID'][:50]}"
            )
    else:
        lines.append("No transitions found.")

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("apply_transition"))
def apply_transition(name: str = "", effectID: str = "", freeze_extend: StrictBool = True) -> str:
    """Apply a specific transition at the current edit point.

    You can specify the transition by display name or effectID.
    Use list_transitions() to see available transitions.

    Args:
        name: Display name of the transition (e.g. "Cross Dissolve", "Flow")
        effectID: The effect ID (e.g. "FxPlug:4731E73A-...")
        freeze_extend: Request freeze frames if possible. Final Cut Pro leaves
            insufficient-media and trim decisions to the editor. Inspect partial
            results and both durations before continuing. Never replay a trim.

    The transition is applied at the selected edit point (between clips).
    Select an edit point first with timeline_action("nextEdit") or
    timeline_action("previousEdit").
    """
    if not name and not effectID:
        return "Error: provide either name or effectID"

    params = {}
    if effectID:
        params["effectID"] = effectID
    if name:
        params["name"] = name
    return _apply_transition(freezeExtend=freeze_extend, **params)


@mcp.tool(annotations=_tool_annotations("apply_transition_to_all_clips"))
def apply_transition_to_all_clips() -> str:
    """Apply the default transition (Cross Dissolve) between every clip on the timeline.

    This selects all clips and adds the default transition at every edit point
    in a single operation. Much faster than applying transitions one at a time.

    Use list_transitions() to see which transition is currently set as default.
    """
    return _apply_transition("timeline.action", action="addTransitionToAll")


# ============================================================
# Command Palette
# ============================================================
# A floating search palette (like VS Code's Cmd+Shift+P) that
# can also pipe queries through Apple Intelligence for natural
# language editing commands.

@mcp.tool(annotations=_tool_annotations("show_command_palette"))
def show_command_palette() -> str:
    """Open the command palette inside FCP.
    The palette provides quick access to all FCP actions via fuzzy search,
    and supports natural language commands via Apple Intelligence.
    Shortcut: Cmd+Shift+P
    """
    r = bridge.call("command.show")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Command palette opened."


@mcp.tool(annotations=_tool_annotations("hide_command_palette"))
def hide_command_palette() -> str:
    """Close the command palette."""
    r = bridge.call("command.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Command palette closed."


@mcp.tool(annotations=_tool_annotations("open_livecam"))
def open_livecam() -> str:
    """Open the LiveCam panel inside Final Cut Pro."""
    r = bridge.call("liveCam.show")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("close_livecam"))
def close_livecam() -> str:
    """Close the LiveCam panel."""
    r = bridge.call("liveCam.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_livecam_status"))
def get_livecam_status() -> str:
    """Get the current LiveCam panel state, selected devices, recording flags, and destination."""
    r = bridge.call("liveCam.status")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("search_commands"))
def search_commands(query: str, limit: int = 20) -> str:
    """Search available FCP commands by name, keyword, or category.

    Returns matching commands sorted by relevance. Each result includes:
    name, action, type (timeline/playback/transcript), category, detail, shortcut.

    Use execute_command() to run one of the results.
    """
    r = bridge.call("command.search", query=query, limit=limit)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    commands = r.get("commands", [])
    if not commands:
        return f"No commands match '{query}'"

    lines = [f"Found {r.get('total', len(commands))} matches:"]
    for cmd in commands:
        shortcut = f"  [{cmd['shortcut']}]" if cmd.get("shortcut") else ""
        lines.append(f"  {cmd['name']:<30} {cmd['category']:<12} {cmd['type']}/{cmd['action']}{shortcut}")
        if cmd.get("detail"):
            lines.append(f"    {cmd['detail']}")

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("execute_command"))
def execute_command(action: str, type: str = "timeline", dry_run: StrictBool = False,
                    freeze_extend: StrictBool | None = None) -> str:
    """Execute a command from the palette by action name.

    Args:
        action: The action ID (e.g. "blade", "addColorBoard", "retimeSlow50")
        type: "timeline", "playback", or "transcript"
        dry_run: Preview a timeline action without dispatching the edit.
        freeze_extend: Only for addTransition and addTransitionToAll.

    This is equivalent to selecting a command in the palette and pressing Enter.
    """
    params = {"action": action, "type": type}
    if dry_run is not False:
        params["dry_run"] = dry_run
    if freeze_extend is not None:
        params["freezeExtend"] = freeze_extend
    return _single_action("command.execute", params)


@mcp.tool(annotations=_tool_annotations("ai_command"))
def ai_command(query: str) -> str:
    """Use Apple Intelligence (on-device LLM) to interpret a natural language
    editing instruction and execute the appropriate FCP actions.

    Examples:
      "cut at 3 seconds"
      "slow this clip to half speed"
      "add color correction"
      "go to the beginning and play"
      "add a chapter marker"

    Uses the standard engine and a single-use plan bound to the current project,
    selection and playhead. A rejected or uncertain plan is never replayed.
    Requires guardedTimelineActionsV2. Seek offsets in a standard plan are relative to project start.
    """
    r = _guarded_timeline("command.ai", engine="standard", query=query)
    if _unconfirmed(r) or not isinstance(r.get("actions"), list):
        return _edit_failure(r)
    actions = r["actions"]
    if not actions:
        return "No actions determined from query."
    token = r.get("planToken")
    if not isinstance(token, str) or not token.strip() or r.get("seekTimebase") != "project":
        return "Error: Missing guarded AI plan token or project timebase. No actions submitted."
    if len(actions) == 1 and isinstance(actions[0], dict) and actions[0].get("type") in ("scene_detect", "scene_markers"):
        if (set(actions[0]) - {"type", "repeat"} or type(actions[0].get("repeat", 1)) is not int
                or actions[0].get("repeat", 1) != 1):
            return "Error: Scene plans require one action."
        action = "detect" if actions[0]["type"] == "scene_detect" else "markers"
        try:
            return _fmt(_scene_request(action, 0.35, 0.1, expectedPlanToken=token))
        except BridgeError as exc:
            return FailedResult(str(exc))
    try:
        plan = _planned_actions(actions)
    except (ValueError, OverflowError) as exc:
        return f"Error: {exc}"
    return _guarded_actions(plan, token=token)


@mcp.tool(annotations=_tool_annotations("ai_command_gemma"))
def ai_command_gemma(query: str, model: str = "unsloth/gemma-4-E4B-it-UD-MLX-4bit") -> str:
    """Use Gemma 4 (via MLX on Apple Silicon) for agentic natural language editing.
    This tool runs a separate multi-turn loop with native target checks and
    requires guardedTimelineActionsV2. It has no standard plan token.
    Inspect progress in Final Cut Pro before any further edits on failure.
    Requires a running local Gemma model server with a compatible chat API at http://localhost:8080.

    Args:
        query: Natural language editing instruction
        model: HuggingFace model ID (default: unsloth/gemma-4-E4B-it-UD-MLX-4bit)
    """
    r = _guarded_timeline("command.aiGemma", query=query, model=model)
    if _unconfirmed(r) or not isinstance(r.get("summary"), str) or not r["summary"].strip():
        return _edit_failure(r)
    return r["summary"]


# ============================================================
# Menu Execute (universal menu access)
# ============================================================
# Fallback for anything that doesn't have a dedicated tool.
# Walks FCP's NSMenu hierarchy by title to reach any menu item.

@mcp.tool(annotations=_tool_annotations("execute_menu_command"))
def execute_menu_command(menu_path: list[str], dry_run: bool = False) -> str:
    """Execute ANY FCP menu command by navigating the menu bar hierarchy.

    Args:
        menu_path: List of menu item names from top to bottom.
                   e.g. ["File", "New", "Project"] or ["Edit", "Paste as Connected Clip"]
        dry_run: If True, report what would fire without firing it. Returns
                 {menuItem, enabled, validates, action, target_class,
                  likely_modal, would_fire} — useful for checking whether a
                 menu item is available in the current state and whether
                 it is likely to open a modal dialog before committing.

    This gives you access to every single menu item in FCP, including items
    that don't have dedicated SpliceKit actions. Menu items are matched
    case-insensitively and trailing ellipsis (...) is ignored.
    """
    r = bridge.call("menu.execute", menuPath=menu_path, dry_run=dry_run)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("list_menus"))
def list_menus(menu: str = "", depth: int = 2) -> str:
    """List FCP menu items to discover available commands.

    Args:
        menu: Optional top-level menu name (e.g. "File", "Edit", "Modify").
              If empty, lists all top-level menus.
        depth: How deep to recurse into submenus (default 2).

    Returns structured list of menu items with shortcuts and enabled status.
    """
    params = {"depth": depth}
    if menu:
        params["menu"] = menu
    r = bridge.call("menu.list", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Inspector Properties (read/write clip properties)
# ============================================================
# Reads/writes FCP's internal effect parameter channels directly,
# bypassing the inspector UI. Works on transform, compositing, audio, crop.

@mcp.tool(annotations=_tool_annotations("get_inspector_properties"))
def get_inspector_properties(property: str = "all") -> str:
    """Read properties of the selected clip from the inspector.

    Args:
        property: Which properties to read. Options:
                  "all" - transform, compositing, audio, crop values
                  "transform" - positionX/Y/Z, rotation, scaleX/Y, anchorX/Y
                  "compositing" - opacity (0.0-1.0), blend mode handle
                  "audio" - volume level (linear gain)
                  "crop" - left, right, top, bottom crop values
                  "info" - clip name, class, effect stack presence
                  "channels" - ALL effect channels with handles for direct access

    Returns actual numeric values from FCP's internal effect parameter channels.
    Requires a clip to be selected first (use timeline_action("selectClipAtPlayhead")).
    """
    r = bridge.call("inspector.get", property=property)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_inspector_property"))
def set_inspector_property(property: str, value: float | str | bool,
                           at_playhead: StrictBool = False, clip_handle: str = "") -> str:
    """Set a property on the selected clip's effect parameters.

    Args:
        property: Property name to set:
                  "opacity" - 0.0 to 1.0 (0% to 100%)
                  "positionX" - horizontal position in pixels (0 = center)
                  "positionY" - vertical position in pixels (0 = center)
                  "positionZ" - Z depth
                  "rotation" - rotation in degrees
                  "scaleX" - horizontal scale (100 = 100%)
                  "scaleY" - vertical scale (100 = 100%)
                  "anchorX" - anchor point X
                  "anchorY" - anchor point Y
                  "volume" - audio volume (linear gain, 1.0 = 0dB)
                  "handle:<handle_id>" - set any channel directly by handle
        value: New numeric value to set
        at_playhead: For volume only, write one keyframe at the playhead using
            non-negative linear gain. Requires volumeAtPlayhead,
            volumeKeyframeVerified and volumeCurveVerified capabilities.
            The default is a constant write.
        clip_handle: Optional selected clip handle to verify for a timed write.

    Changes are undoable (Cmd+Z). Creates the transform effect if it doesn't exist yet.
    Requires a clip to be selected first.
    """
    import math
    params = {"property": property, "value": value}
    if type(at_playhead) is not bool:
        return "Error: at_playhead must be a Boolean"
    if clip_handle and not at_playhead:
        return "Error: clip_handle requires at_playhead=True"
    if at_playhead:
        if property != "volume" or type(value) not in (float, int) or not math.isfinite(value) or value < 0:
            return "Error: timed volume writes require non-negative linear gain"
        params["atPlayhead"] = True
        if clip_handle:
            params["clipHandle"] = clip_handle
        r = bridge.guarded_call("inspector.set", ["volumeAtPlayhead", "volumeKeyframeVerified",
                                                  "volumeCurveVerified"], **params)
        if not isinstance(r, dict):
            return "Error: timed gain write unconfirmed. Verify the edit before retrying."
    else:
        r = bridge.call("inspector.set", **params)
    if _err(r):
        if r.get("data") is not None:
            return FailedResult(_fmt(r))
        return f"Error: {r.get('error', r)}"
    if at_playhead:
        values = [r.get("value")]
        for key in ("playheadTime", "localTime"):
            values.append(r[key].get("seconds") if isinstance(r.get(key), dict) else None)
        if (r.get("status") != "ok" or r.get("property") != "volume" or r.get("warning") or r.get("atPlayhead") is not True
                or r.get("keyframeVerified") is not True or r.get("volumeCurveVerified") is not True
                or _unconfirmed(r)
                or not isinstance(r.get("clipHandle"), str) or not r["clipHandle"]
                or (clip_handle and r.get("clipHandle") != clip_handle)
                or not all(type(v) in (int, float) and math.isfinite(v) for v in values)
                or not math.isclose(values[0], value, rel_tol=0, abs_tol=1e-6)):
            return "Error: timed gain write unconfirmed. Verify the edit before retrying."
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_title_text"))
def get_title_text() -> str:
    """Read text content, font, and size from the selected Motion title clip.

    Inspects the selected clip's effect channel tree to find CHChannelText nodes.
    Returns the rendered text string, font family, font name, and point size as
    stored in the NSAttributedString on the text channel.

    This is useful for verifying that title text imported via FCPXML actually
    rendered with the correct content and font size.

    Requires a title clip to be selected first (use timeline_action("selectClipAtPlayhead")).
    """
    r = bridge.call("inspector.getTitle")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("verify_captions"))
def verify_captions() -> str:
    """Verify that generated captions rendered correctly on the timeline.

    Checks the most recently generated captions by inspecting their text channels.
    Returns verification results: text content, font size, font family for each
    title that can be found. Reports any mismatches from the expected style.

    Run this after generate_captions() to confirm titles have visible text at
    the correct font size, without needing to ask the user to check manually.
    """
    r = bridge.call("captions.verify")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# View/Panel Toggles
# ============================================================
# Show/hide FCP's various panels and viewers.

@mcp.tool(annotations=_tool_annotations("toggle_panel"))
def toggle_panel(panel: str) -> str:
    """Show or hide a panel/viewer in the FCP interface.

    Args:
        panel: Panel to toggle. Options:
               inspector, timeline, browser, eventViewer,
               effectsBrowser, transitionsBrowser,
               videoScopes, histogram, vectorscope, waveform, audioMeter,
               keywordEditor, timelineIndex, precisionEditor, retimeEditor,
               audioCurves, videoAnimation, audioAnimation,
               multicamViewer, 360viewer, fullscreenViewer,
               backgroundTasks, voiceover, comparisonViewer
    """
    r = bridge.call("view.toggle", panel=panel)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_workspace"))
def set_workspace(workspace: str) -> str:
    """Switch to a predefined workspace layout.

    Args:
        workspace: "default", "organize", "colorEffects", or "dualDisplays"
    """
    r = bridge.call("view.workspace", workspace=workspace)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Tool Selection
# ============================================================
# Switch the active editing tool (blade, trim, range, etc).

@mcp.tool(annotations=_tool_annotations("select_tool"))
def select_tool(tool: str) -> str:
    """Switch to a specific editing tool.

    Args:
        tool: "select", "trim", "blade", "position", "hand", "zoom",
              "range", "crop", "distort", "transform"
    """
    r = bridge.call("tool.select", tool=tool)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Roles Management
# ============================================================
# Roles control how clips appear in the timeline index and
# how they're grouped during export (e.g. separate Dialogue/Music stems).

@mcp.tool(annotations=_tool_annotations("assign_role"))
def assign_role(type: str, role: str) -> str:
    """Assign a role to the selected clip.

    Args:
        type: "audio", "video", or "caption"
        role: Role name (e.g. "Dialogue", "Music", "Effects", "Titles", "Video")
    """
    r = bridge.call("roles.assign", type=type, role=role)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Mixer (Audio Faders)
# ============================================================
# Real-time audio mixer with per-clip volume faders.
# Returns clips overlapping the playhead with volume levels.

def _mixer_acknowledged(result):
    return (isinstance(result, dict) and result.get("ok") is True and not _err(result)
            and not result.get("partial") and not result.get("warning")
            and result.get("status", "ok") == "ok")


def _mixer_failure(result):
    if isinstance(result, dict) and set(result) == {"error"} and isinstance(result["error"], str):
        return f"Error: {result['error']}"
    return FailedResult(_fmt(result))


@mcp.tool(annotations=_tool_annotations("mixer_get_state"))
def mixer_get_state() -> str:
    """Get current mixer state: all clips overlapping the playhead with their volumes.

    Returns up to 12 faders, sorted by lane (highest/topmost clip = fader 0).
    Each fader includes clipHandle, volumeChannelHandle, effectStackHandle,
    volumeDB, volumeLinear, lane, role, and clip name.
    """
    r = bridge.call("mixer.getState")
    if not isinstance(r, dict) or _err(r) or not isinstance(r.get("faders"), list):
        return _mixer_failure(r)
    faders = r.get("faders", [])
    if not faders:
        return f"No clips at playhead (time: {r.get('playheadSeconds', 0):.3f}s)"
    lines = [f"Mixer State (playhead: {r.get('playheadSeconds', 0):.3f}s, {len(faders)} faders):"]
    lines.append("")
    for f in faders:
        db = f.get("volumeDB")
        gain = f"{db:.1f} dB" if _finite(db) and f.get("volumeAvailable") is not False else "gain unavailable"
        role_str = f" [{f['role']}]" if f.get("role") else ""
        flags = []
        if f.get("soloed"):
            flags.append("SOLO")
        if f.get("soloMuted"):
            flags.append("solo-muted")
        if f.get("muted"):
            flags.append("MUTE")
        elif f.get("muteMixed"):
            flags.append("mute-mixed")
        flag_str = f" ({', '.join(flags)})" if flags else ""
        lines.append(f"  Fader {f['index']}: {f.get('name', '?')} (lane {f['lane']})"
                     f"  {gain}{role_str}{flag_str}")
        lines.append(f"    handles: clip={f.get('clipHandle','?')}"
                     f" vol={f.get('volumeChannelHandle','?')}"
                     f" es={f.get('effectStackHandle','?')}"
                     f" bus={f.get('busEffectStackHandle','?')}")
        if f.get("busKind") and f.get("busKind") != "none":
            lines.append(f"    bus: {f.get('busKind')} ({f.get('busObjectCount', 0)} object(s),"
                         f" {f.get('busEffectCount', 0)} effect(s))")
    if r.get("totalClipsAtPlayhead", 0) > len(faders):
        lines.append(f"\n  ({r['totalClipsAtPlayhead']} total clips, showing {len(faders)} faders)")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("mixer_set_volume"))
def mixer_set_volume(handle: str, volume_db: float = None,
                     volume_linear: float = None) -> str:
    """Set volume on a specific clip via its volumeChannelHandle.

    Use mixer_get_state() first to get handles. For proper undo support,
    call mixer_volume_begin() before a series of changes, then mixer_volume_end() after.

    Args:
        handle: The volumeChannelHandle from mixer_get_state()
        volume_db: Volume in dB (0 = unity, -6 = half, -inf = silent). Use this OR volume_linear.
        volume_linear: Volume as linear gain (1.0 = 0dB, 0.5 = -6dB, 0 = silent)
    """
    params = {"handle": handle}
    if volume_db is not None:
        params["volumeDB"] = volume_db
    elif volume_linear is not None:
        params["volumeLinear"] = volume_linear
    else:
        return "Error: provide either volume_db or volume_linear"
    r = bridge.call("mixer.setVolume", **params)
    if not _mixer_acknowledged(r) or not _finite(r.get("volumeLinear")) or not _finite(r.get("volumeDB")):
        return _mixer_failure(r)
    db = r.get("volumeDB", 0)
    db_str = f"-inf" if db == float("-inf") else f"{db:.1f}"
    return f"Volume set: {db_str} dB (linear: {r.get('volumeLinear', 0):.3f})"


@mcp.tool(annotations=_tool_annotations("mixer_set_solo"))
def mixer_set_solo(index: int = -1, role: str = "", mode: str = "toggle",
                   solo: bool = None) -> str:
    """Solo, unsolo, or clear solo for a mixer role fader.

    Args:
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role or clearing.
        role: Role name from mixer_get_state, used when index is not provided.
        mode: "toggle", "exclusive", "add", "remove", or "clear".
        solo: Optional explicit state. If omitted, toggle/exclusive behavior is used.
    """
    params = {"mode": mode}
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role
    if solo is not None:
        params["solo"] = solo

    r = bridge.call("mixer.setSolo", **params)
    if _err(r):
        return _mixer_failure(r)
    if mode == "clear":
        return "Mixer solo cleared"
    state = "soloed" if r.get("soloed") else "not soloed"
    target = r.get("role") or f"fader {r.get('index', index)}"
    return f"Mixer role {target}: {state} ({r.get('soloObjectCount', 0)} soloed objects)"


@mcp.tool(annotations=_tool_annotations("mixer_set_mute"))
def mixer_set_mute(index: int = -1, role: str = "", mode: str = "toggle",
                   muted: bool = None) -> str:
    """Mute, unmute, or clear mute for a mixer role fader.

    This uses Final Cut Pro's disabled audio-role playback map, so it does not
    change clip gain or insert mute effects.

    Args:
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role or clearing.
        role: Role name from mixer_get_state, used when index is not provided.
        mode: "toggle", "mute", "unmute", or "clear".
        muted: Optional explicit mute state. If omitted, toggle/mode behavior is used.
    """
    params = {"mode": mode}
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role
    if muted is not None:
        params["muted"] = muted

    r = bridge.call("mixer.setMute", **params)
    if _err(r):
        return _mixer_failure(r)
    if mode == "clear":
        return "Mixer role mutes cleared"
    state = "muted" if r.get("muted") else "unmuted"
    target = r.get("role") or f"fader {r.get('index', index)}"
    return f"Mixer role {target}: {state} ({r.get('roleUIDCount', 0)} role UIDs)"


@mcp.tool(annotations=_tool_annotations("mixer_apply_bus_effect"))
def mixer_apply_bus_effect(effect_id: str = "", name: str = "",
                           index: int = -1, role: str = "",
                           dry_run: bool = False,
                           allow_object_fallback: bool = False) -> str:
    """Apply an audio effect to a mixer role's collection-backed bus.

    The true bus path targets role-bearing compound/collection objects, so the
    effect is inserted on the parent audio stack that all contained audio flows through.

    Args:
        effect_id: Exact FCP audio effect ID. Use this or name.
        name: Audio effect display name, e.g. "Channel EQ". Used when effect_id is empty.
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role.
        role: Role name from mixer_get_state, used when index is not provided.
        dry_run: Preview the bus targets without applying the effect.
        allow_object_fallback: If true, target per-object audio stacks when no collection bus exists.
    """
    params = {"dryRun": dry_run, "allowObjectFallback": allow_object_fallback}
    if effect_id:
        params["effectID"] = effect_id
    if name:
        params["name"] = name
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role

    r = bridge.call("mixer.applyBusEffect", **params)
    if _err(r):
        return _mixer_failure(r)

    effect = r.get("effect", {})
    effect_name = effect.get("name") or effect.get("effectID") or name or effect_id
    target = r.get("role") or f"fader {r.get('index', index)}"
    count = r.get("busObjectCount", 0)
    if dry_run:
        return f"Mixer bus preview: {effect_name} -> {target} ({count} bus object{'s' if count != 1 else ''})"
    return f"Applied {effect_name} to mixer role {target} ({count} bus object{'s' if count != 1 else ''})"


@mcp.tool(annotations=_tool_annotations("mixer_open_bus_effect"))
def mixer_open_bus_effect(effect_index: int = -1, index: int = -1, role: str = "",
                          effect_handle: str = "", effect_stack_handle: str = "",
                          allow_object_fallback: bool = False) -> str:
    """Open the native FCP editor window for an effect on a mixer role bus.

    Args:
        effect_index: Zero-based effect index from mixer_get_state busEffects.
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role.
        role: Role name from mixer_get_state, used when index is not provided.
        effect_handle: Exact effect handle from mixer_get_state busEffects. Preferred when available.
        effect_stack_handle: Exact effect stack handle from mixer_get_state busEffects.
        allow_object_fallback: If true, target per-object audio stacks when no collection bus exists.
    """
    params = {"allowObjectFallback": allow_object_fallback}
    if effect_index >= 0:
        params["effectIndex"] = effect_index
    if effect_handle:
        params["effectHandle"] = effect_handle
    if effect_stack_handle:
        params["effectStackHandle"] = effect_stack_handle
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role

    r = bridge.call("mixer.openBusEffect", **params)
    if _err(r):
        return _mixer_failure(r)

    effect = r.get("effect", {})
    effect_name = effect.get("name") or effect.get("effectID") or f"effect {effect_index}"
    target = r.get("role") or f"fader {r.get('index', index)}"
    return f"Opened {effect_name} editor for mixer role {target}"


@mcp.tool(annotations=_tool_annotations("mixer_set_bus_effect_enabled"))
def mixer_set_bus_effect_enabled(effect_index: int = -1, enabled: bool = True,
                                 index: int = -1, role: str = "",
                                 effect_handle: str = "", effect_stack_handle: str = "",
                                 allow_object_fallback: bool = False) -> str:
    """Enable or disable an effect on a mixer role's collection-backed bus.

    Args:
        effect_index: Zero-based effect index from mixer_get_state busEffects.
        enabled: True to enable the effect, false to disable it.
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role.
        role: Role name from mixer_get_state, used when index is not provided.
        effect_handle: Exact effect handle from mixer_get_state busEffects. Preferred when available.
        effect_stack_handle: Exact effect stack handle from mixer_get_state busEffects.
        allow_object_fallback: If true, target per-object audio stacks when no collection bus exists.
    """
    params = {
        "enabled": enabled,
        "allowObjectFallback": allow_object_fallback,
    }
    if effect_index >= 0:
        params["effectIndex"] = effect_index
    if effect_handle:
        params["effectHandle"] = effect_handle
    if effect_stack_handle:
        params["effectStackHandle"] = effect_stack_handle
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role

    r = bridge.call("mixer.setBusEffectEnabled", **params)
    if _err(r):
        return _mixer_failure(r)

    target = r.get("role") or f"fader {r.get('index', index)}"
    state = "enabled" if r.get("enabled") else "disabled"
    return f"Mixer bus effect {effect_index} on {target}: {state}"


@mcp.tool(annotations=_tool_annotations("mixer_remove_bus_effect"))
def mixer_remove_bus_effect(effect_index: int = -1, index: int = -1, role: str = "",
                            effect_handle: str = "", effect_stack_handle: str = "",
                            allow_object_fallback: bool = False) -> str:
    """Remove an effect from a mixer role's collection-backed bus.

    Args:
        effect_index: Zero-based effect index from mixer_get_state busEffects.
        index: Mixer fader index from mixer_get_state. Use -1 when addressing by role.
        role: Role name from mixer_get_state, used when index is not provided.
        effect_handle: Exact effect handle from mixer_get_state busEffects. Preferred when available.
        effect_stack_handle: Exact effect stack handle from mixer_get_state busEffects.
        allow_object_fallback: If true, target per-object audio stacks when no collection bus exists.
    """
    params = {"allowObjectFallback": allow_object_fallback}
    if effect_index >= 0:
        params["effectIndex"] = effect_index
    if effect_handle:
        params["effectHandle"] = effect_handle
    if effect_stack_handle:
        params["effectStackHandle"] = effect_stack_handle
    if index >= 0:
        params["index"] = index
    if role:
        params["role"] = role

    r = bridge.call("mixer.removeBusEffect", **params)
    if _err(r):
        return _mixer_failure(r)

    target = r.get("role") or f"fader {r.get('index', index)}"
    count = r.get("busObjectCount", 0)
    return f"Removed mixer bus effect {effect_index} from {target} ({count} bus object{'s' if count != 1 else ''})"


@mcp.tool(annotations=_tool_annotations("mixer_volume_begin"))
def mixer_volume_begin(effect_stack_handle: str) -> str:
    """Begin an undo-batched volume change (call before a series of mixer_set_volume).

    Opens an undo transaction so all volume changes until mixer_volume_end()
    are grouped as a single undo action.

    Args:
        effect_stack_handle: The effectStackHandle from mixer_get_state()
    """
    r = bridge.call("mixer.volumeBegin", effectStackHandle=effect_stack_handle)
    if not _mixer_acknowledged(r):
        return _mixer_failure(r)
    return "Undo transaction opened for volume adjustment"


@mcp.tool(annotations=_tool_annotations("mixer_volume_end"))
def mixer_volume_end(effect_stack_handle: str) -> str:
    """End an undo-batched volume change (call after mixer_set_volume series).

    Closes the undo transaction. The entire series of changes becomes one undo action.

    Args:
        effect_stack_handle: The effectStackHandle used in mixer_volume_begin()
    """
    r = bridge.call("mixer.volumeEnd", effectStackHandle=effect_stack_handle)
    if not _mixer_acknowledged(r):
        return _mixer_failure(r)
    return "Undo transaction closed"


@mcp.tool(annotations=_tool_annotations("mixer_set_all_volumes"))
def mixer_set_all_volumes(volumes: list) -> str:
    """Set volumes for multiple faders at once.

    Args:
        volumes: List of dicts with 'handle' (volumeChannelHandle) and
                 'volumeDB' or 'volumeLinear'. Example:
                 [{"handle": "obj_42", "volumeDB": -6.0},
                  {"handle": "obj_43", "volumeDB": -3.0}]
    """
    r = bridge.call("mixer.setAllVolumes", volumes=volumes)
    results = r.get("results") if isinstance(r, dict) else None
    if (not _mixer_acknowledged(r) or not isinstance(results, list) or len(results) != len(volumes)
            or any(not _mixer_acknowledged(item) or not _finite(item.get("volumeDB")) for item in results)):
        return _mixer_failure(r)
    lines = [f"Set {len(results)} volumes:"]
    for res in results:
        if res.get("ok"):
            db = res.get("volumeDB", 0)
            db_str = f"-inf" if db == float("-inf") else f"{db:.1f}"
            lines.append(f"  {res.get('handle', '?')}: {db_str} dB")
        else:
            lines.append(f"  {res.get('handle', '?')}: ERROR - {res.get('error', '?')}")
    return "\n".join(lines)


# ============================================================
# Share/Export
# ============================================================
# Triggers FCP's share destinations (Export File, YouTube, etc).

@mcp.tool(annotations=_tool_annotations("share_project"))
def share_project(destination: str = "") -> str:
    """Share/export the project using a specific or default destination.

    Args:
        destination: Share destination name (e.g. "Export File", "Apple Devices 1080p",
                     "YouTube & Facebook"). Leave empty for default destination.
                     Use list_menus(menu="File") to see available Share destinations.
    """
    params = {}
    if destination:
        params["destination"] = destination
    r = bridge.call("share.export", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Project/Library/Event Management
# ============================================================
# Create new projects, events, and libraries via FCP's internal APIs.

@mcp.tool(annotations=_tool_annotations("create_project"))
def create_project() -> str:
    """Open the New Project dialog in FCP."""
    r = bridge.call("project.create")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("create_event"))
def create_event() -> str:
    """Create a new event in the current library."""
    r = bridge.call("project.createEvent")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("create_library"))
def create_library() -> str:
    """Open the New Library dialog."""
    r = bridge.call("project.createLibrary")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Open Project by Name
# ============================================================
# Find a sequence by name (and optionally event) and load it
# into the editor — no manual handle navigation required.

@mcp.tool(annotations=_tool_annotations("open_project"))
def open_project(name: str, event: str = "") -> str:
    """Open a project/sequence by name, loading it into the timeline editor.

    Searches all active libraries for a sequence matching the given name,
    and optionally filters by event name. Much faster than manually navigating
    the library -> sequences -> loadEditorForSequence: chain.

    Args:
        name: Project/sequence name to find (case-insensitive substring match).
              e.g. "My Project", "Edit v2", "Interview"
        event: Optional event name filter (case-insensitive substring match).
               e.g. "4-5-26", "Wedding", "Interview"

    Returns the matched project name, event, and library on success.
    If no match is found, returns a list of all available sequences.
    """
    params = {"name": name}
    if event:
        params["event"] = event
    r = bridge.call("project.open", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Dual Timeline
# ============================================================
# Floating secondary timeline window backed by a second
# PEEditorContainerModule. Commands route to the focused pane.

@mcp.tool(annotations=_tool_annotations("dual_timeline_status"))
def dual_timeline_status() -> str:
    """Inspect the primary/secondary timeline panes and current focused pane."""
    return _call_or_error("dualTimeline.status")


@mcp.tool(annotations=_tool_annotations("dual_timeline_open"))
def dual_timeline_open(source: str = "primary", focus: bool = False) -> str:
    """Open a floating secondary timeline window with a sequence loaded.

    Args:
        source: Which pane to copy the sequence from.
                "primary" (default), "focused", or "secondary"
        focus: When true, move keyboard focus to the secondary timeline after opening.
               When false, restore focus back to the primary timeline after loading.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.open", **params)


@mcp.tool(annotations=_tool_annotations("dual_timeline_sync_root"))
def dual_timeline_sync_root(source: str = "primary", focus: bool = False) -> str:
    """Clone the source pane's current root into the secondary timeline.

    Useful for matching a primary pane that has drilled into a compound clip
    or multicam angle while keeping the two playheads independent afterward.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.syncRoot", **params)


@mcp.tool(annotations=_tool_annotations("dual_timeline_open_selected_in_secondary"))
def dual_timeline_open_selected_in_secondary(source: str = "primary", focus: bool = True) -> str:
    """Open the selected compound clip / multicam item in the secondary timeline.

    The selection is taken from the source pane. This is the fastest way to keep
    the main timeline on one side while drilling into a nested item on the other.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.openSelectedInSecondary", **params)


@mcp.tool(annotations=_tool_annotations("dual_timeline_focus"))
def dual_timeline_focus(pane: str) -> str:
    """Focus a specific timeline pane so subsequent commands target it.

    Args:
        pane: "primary" or "secondary"
    """
    return _call_or_error("dualTimeline.focus", pane=pane)


@mcp.tool(annotations=_tool_annotations("dual_timeline_close"))
def dual_timeline_close(focus_primary: bool = True) -> str:
    """Close the floating secondary timeline window.

    Args:
        focus_primary: When true, move focus back to the primary timeline after closing.
    """
    return _call_or_error("dualTimeline.close", focusPrimary=focus_primary)


@mcp.tool(annotations=_tool_annotations("dual_timeline_toggle_panel"))
def dual_timeline_toggle_panel(panel: str, pane: str = "secondary") -> str:
    """Toggle a container-local panel on a specific timeline pane.

    Supported panels:
        "browser", "timelineIndex", "audioMeters",
        "effectsBrowser", "transitionsBrowser"

    Args:
        panel: Panel identifier to toggle.
        pane: "primary" or "secondary". Defaults to "secondary".
    """
    return _call_or_error("dualTimeline.togglePanel", pane=pane, panel=panel)


# ============================================================
# Select Connected Clip at Playhead (Lane Selection)
# ============================================================
# The standard selectClipAtPlayhead only selects the primary
# storyline clip. This tool selects clips in any lane.

@mcp.tool(annotations=_tool_annotations("select_clip_in_lane"))
def select_clip_in_lane(lane: int = 1) -> str:
    """Select the clip at the playhead in a specific lane (connected storyline).

    The standard timeline_action("selectClipAtPlayhead") only selects clips in
    the primary storyline (lane 0). This tool can select connected clips in any
    lane — essential for inspecting or modifying connected titles, B-roll, etc.

    Args:
        lane: Lane number to select from.
              0 = primary storyline (same as selectClipAtPlayhead)
              1 = first connected lane above (captions, titles, B-roll)
              -1 = first connected lane below
              2, 3, etc. = higher connected lanes

    Returns the selected clip's name, class, and handle for further inspection.
    """
    r = bridge.call("timeline.selectClipInLane", lane=lane)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Capture Viewer Screenshot
# ============================================================
# Captures the viewer/canvas contents directly — no external
# screencapture tool needed, no other windows in the way.

@mcp.tool(annotations=_tool_annotations("capture_viewer"))
def capture_viewer(path: str = "/tmp/splicekit_viewer.png") -> str:
    """Capture the FCP viewer/canvas as a PNG screenshot.

    Screenshots the viewer area only (cropped from the FCP window, not the
    whole screen). Captures GPU/Metal content directly — FCP does not need
    to be in the foreground.

    Use after: applying effects, color correction, titles, captions, or
    any change visible in the canvas. Read the resulting PNG to visually
    verify text rendering, font/size, position, color, and compositing.

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_viewer.png

    Returns the file path, image dimensions, and file size.
    The saved PNG can be read by Claude to visually verify viewer output.
    """
    r = bridge.call("viewer.capture", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        return (f"Viewer captured: {r.get('path')}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Capture Timeline Screenshot
# ============================================================

@mcp.tool(annotations=_tool_annotations("capture_timeline"))
def capture_timeline(path: str = "/tmp/splicekit_timeline.png") -> str:
    """Capture the FCP timeline as a PNG screenshot.

    Screenshots the timeline area only (cropped from the FCP window, not the
    whole screen). Captures GPU/Metal content directly — FCP does not need
    to be in the foreground.

    Use after: blade cuts, clip rearrangement, adding/removing markers,
    transitions, trim edits, or any structural timeline change. Read the
    resulting PNG to visually verify clip layout, edit points, gaps,
    markers, transitions, and overall timeline structure.

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_timeline.png

    Returns the file path, image dimensions, and file size.
    The saved PNG can be read by Claude to visually verify timeline state.
    """
    r = bridge.call("timeline.capture", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        return (f"Timeline captured: {r.get('path')}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Capture Inspector Screenshot
# ============================================================

@mcp.tool(annotations=_tool_annotations("capture_inspector"))
def capture_inspector(path: str = "/tmp/splicekit_inspector.png", class_name: str = "") -> str:
    """Capture the FCP Inspector pane as a PNG screenshot.

    Crops the Inspector area from the FCP window. Searches the view hierarchy
    for one of FCP's known inspector root view classes (FFInspectorRootStackView,
    FFInspectorRootOutlineView, FFInspectorOutlineView, etc.) and captures the
    largest matching view.

    Use after applying or modifying an effect on the selected clip to visually
    verify what parameters appear, their values, and custom UI views (e.g.
    FxPlug 4 custom parameter views).

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_inspector.png
        class_name: Optional override — search for a specific NSView subclass
              instead of the default candidate list.

    Returns the file path, image dimensions, file size, and the matched class.
    The saved PNG can be read by Claude to visually verify Inspector contents.
    """
    kwargs = {"path": path}
    if class_name:
        kwargs["class_name"] = class_name
    r = bridge.call("inspector.capture", **kwargs)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        matched = r.get("matchedClass", "(full window fallback)")
        return (f"Inspector captured: {r.get('path')}\n"
                f"Matched class: {matched}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Export FCPXML (Programmatic, No Dialog)
# ============================================================
# Export the current project to FCPXML without the save dialog.

def _output_path(path, suffix):
    if not path:
        return Path(tempfile.gettempdir()) / f"splicekit-{uuid.uuid4()}{suffix}"
    return Path(path).expanduser().absolute()


def _destination_stamp(path):
    """Capture exactly the identity that the protected native publisher compares."""
    return otio_adapter.file_identity(path)


def _same_revision(receipt, actual):
    return (isinstance(receipt, dict) and actual is not None and receipt == actual
            and all(type(receipt[key]) is type(value) for key, value in actual.items()))


def _output_parent(path, *, xml):
    # Check both spellings, including a parent symlink pointing into a package.
    parent = path.parent.resolve(strict=True)
    for directory in (path.parent, parent):
        for ancestor in (directory, *directory.parents):
            if ancestor.suffix.lower() == ".fcpxmld" and (
                    not xml or ancestor != directory or path.name != "Info.fcpxml" or directory.is_symlink()):
                raise ValueError("Only Info.fcpxml may be exported inside an FCPXML package")
    info = parent.stat()
    if not stat.S_ISDIR(info.st_mode):
        raise ValueError("Expected an output directory")
    return info.st_dev, info.st_ino


def _verify_export_xml(path, expected):
    xml = path.read_bytes()
    if _xml_kind(xml) != "project":
        raise BridgeError("Missing project in FCPXML export")
    root = ET.fromstring(xml)
    projects = list(root.iter("project"))
    if len(projects) != 1:
        raise BridgeError("Expected a single exported project")
    project = projects[0]
    sequence = project.find("sequence")
    name = project.get("name", "")
    duration = sequence.get("duration", "")
    if (not name.strip() or name != expected.get("projectName")
            or (expected.get("projectUID") and expected["projectUID"] != project.get("uid"))
            or not re.fullmatch(r"[0-9]+(?:/[0-9]+)?s", duration)):
        raise BridgeError("Missing or mismatched exported project name, identity or duration")
    try:
        exact = Fraction(duration[:-1])
        seconds = float(exact)
    except (ValueError, OverflowError, ZeroDivisionError) as exc:
        raise BridgeError("Invalid sequence duration") from exc
    if (not _finite(expected.get("durationSeconds")) or abs(seconds - expected["durationSeconds"]) > 1e-9
            or (seconds == 0) != (len(sequence.find("spine")) == 0)):
        raise BridgeError("Exported duration does not match the project")
    if "durationValue" in expected or "durationTimescale" in expected:
        value, scale = expected.get("durationValue"), expected.get("durationTimescale")
        if type(value) is not int or type(scale) is not int or scale <= 0 or Fraction(value, scale) != exact:
            raise BridgeError("Exported duration does not match project time")

    # FCPXML text style definitions may be local to titles, outside resources.
    resources = {}
    for node in root.findall("resources/*") + list(root.iter("text-style-def")):
        identifier = node.get("id", "")
        if not identifier.strip() or identifier in resources:
            raise BridgeError("Missing or duplicate FCPXML resource ID")
        resources[identifier] = node.tag
    required = {"asset-clip": {"asset"}, "ref-clip": {"media"}, "mc-clip": {"media"},
                "video": {"asset", "effect"}, "audio": {"asset", "effect"},
                "title": {"effect"}, "filter-video": {"effect"}, "filter-audio": {"effect"}}
    optional = {"text-style": {"text-style-def"}, "filter-video-mask": {"effect"}}
    timing = {"start", "offset", "duration", "audioStart", "audioDuration", "tcStart", "posterOffset",
              "frameDuration", "srcStart", "srcDuration", "startOffset", "endOffset"}
    for node in root.iter():
        required_times = {"gap": ("duration",), "transition": ("duration",),
                          "keyframe": ("time",), "timept": ("time", "value")}.get(node.tag, ())
        for key in (timing & node.attrib.keys()).union(required_times):
            value = node.get(key, "")
            match = re.fullmatch(r"(-?[0-9]+)(?:/([1-9][0-9]*))?s", value)
            if (not match or not -(1 << 63) <= int(match[1]) < (1 << 63) or int(match[2] or 1) >= (1 << 31)
                    or (key in ("duration", "audioDuration", "srcDuration") and int(match[1]) < 0)
                    or (key == "frameDuration" and int(match[1]) <= 0)):
                raise BridgeError(f"Invalid or missing {node.tag} {key}")
        if "format" in node.attrib and resources.get(node.get("format")) != "format":
            raise BridgeError("Unresolved FCPXML format")
        if "ref" in node.attrib or node.tag in required:
            kind = resources.get(node.get("ref"))
            allowed = required.get(node.tag, optional.get(node.tag))
            if not kind or (allowed is not None and kind not in allowed):
                raise BridgeError(f"Unresolved or mistyped {node.tag} reference")

    # Only a back edge on the current expansion path is a cycle. Two clips
    # may independently reference the same compound, even at overlapping times.
    def media_refs(parent):
        return {n.get("ref") for n in parent.iter() if resources.get(n.get("ref")) == "media"}

    edges = {m.get("id"): media_refs(m) for m in root.findall("resources/media")}
    pending = [(ref, False) for child in root if child.tag != "resources" for ref in media_refs(child)]
    active, done = set(), set()
    while pending:
        ref, leaving = pending.pop()
        if leaving:
            active.remove(ref)
            done.add(ref)
        elif ref in active:
            raise BridgeError("Cyclic FCPXML media reference")
        elif ref not in done:
            active.add(ref)
            pending.append((ref, True))
            pending.extend((child, False) for child in edges[ref])


def _legacy_audio_seconds(path, fmt):
    """Decode the old renderer's output before it can acquire a public name."""
    import wave

    if fmt == "m4a":
        import subprocess
        with path.open("rb") as stream:
            if stream.read(8)[4:] != b"ftyp":
                raise BridgeError("Invalid M4A container")
        decoded = path.parent / "decoded.wav"
        try:
            subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", str(path), str(decoded)],
                           capture_output=True, check=True, timeout=30)
        except (OSError, subprocess.SubprocessError) as exc:
            raise BridgeError("Cannot verify staged audio. Update the SpliceKit bridge.") from exc
        path = decoded
    try:
        with wave.open(str(path), "rb") as stream:
            count, rate = stream.getnframes(), stream.getframerate()
            if count <= 0 or rate <= 0:
                raise BridgeError("Empty audio")
            frame_size = stream.getnchannels() * stream.getsampwidth()
            remaining = count
            while remaining:
                n = min(remaining, 65536)
                if len(stream.readframes(n)) != n * frame_size:
                    raise BridgeError("Truncated audio")
                remaining -= n
            return count / rate
    except (EOFError, wave.Error) as exc:
        raise BridgeError("Cannot decode staged audio") from exc


def _validate_output(reply, actual, params, *, legacy=False, project=None, approved=None):
    audio = "format" in params
    if _unconfirmed(reply) or reply.get("status") != "ok" or reply.get("path") != str(actual):
        error = reply.get("error") if isinstance(reply, dict) else None
        details = error.get("data") if isinstance(error, dict) else reply
        if isinstance(details, dict) and (details.get("uncertain") or details.get("stagingPath")):
            raise otio_adapter.RetainedOutput(_fmt(reply))
        raise BridgeError(f"Unconfirmed export to {actual}: {_fmt(reply)}")
    if approved is not None:
        recovery = reply.get("recoveryPath")
        if (reply.get("fileExchangeVerified") is not True or not isinstance(recovery, str)
                or not Path(recovery).is_absolute() or Path(recovery) == actual
                or not otio_adapter.matches_exchanged_file(Path(recovery), approved)):
            raise BridgeError(f"Unconfirmed replacement. Inspect both paths before continuing: {_fmt(reply)}")
    stamp = _destination_stamp(actual)
    size = reply.get("fileSizeBytes" if audio else "bytes")
    if type(size) is not int or size <= 0 or not stamp or stamp["size"] != size:
        raise BridgeError(f"Missing or incomplete export to {actual}")
    if not legacy or "fileIdentity" in reply:
        receipt = reply.get("fileIdentity")
        recorded = stamp
        if legacy and isinstance(receipt, dict) and "sha256" not in receipt:
            recorded = {k: v for k, v in stamp.items() if k != "sha256"}
        if not _same_revision(receipt, recorded):
            raise BridgeError("Unconfirmed export. The published file identity is missing or changed.")
    result = dict(reply)
    if audio:
        requested = params["durationSeconds"]
        if (reply.get("format") != params["format"] or not _finite(reply.get("durationSeconds"))
                or reply["durationSeconds"] != requested):
            raise BridgeError("Unconfirmed audio format or requested duration")
        if legacy:
            result["actualDurationSeconds"] = _legacy_audio_seconds(actual, params["format"])
            result.setdefault("requestedDurationSeconds", requested)
        lengths = [result.get(k) for k in ("requestedDurationSeconds", "actualDurationSeconds")]
        if not legacy or "fittedDurationSeconds" in result:
            lengths.append(result.get("fittedDurationSeconds"))
        if (not all(_finite(t) and t > 0 for t in lengths) or lengths[0] != requested
                or (not legacy and result.get("durationToleranceSeconds") != 0.1)
                or max(lengths) - min(lengths) > 0.1 + 1e-9):
            raise BridgeError(f"Unconfirmed audio fit or measured duration: {_fmt(result)}")
    else:
        if not legacy and ("durationValue" not in result or "durationTimescale" not in result):
            raise BridgeError("Missing exact project duration")
        _verify_export_xml(actual, project if legacy else result)
    if _destination_stamp(actual) != stamp:
        raise BridgeError("Export changed during verification")
    if legacy:
        # Preserve the revision we verified even if an older host omitted it.
        result["fileIdentity"] = stamp
    return result


def _native_output(destination, replace, *, expected=None, **params):
    """Only a publisher that knows the original media may replace an existing file."""
    audio = "format" in params
    if type(replace) is not bool:
        raise ValueError("replace_existing must be a Boolean")
    if audio:
        if destination.suffix and destination.suffix.lower() != "." + params["format"]:
            raise ValueError("Output filename extension must match the audio format")
    elif destination.suffix.lower() not in (".fcpxml", ".xml"):
        raise ValueError("Use .fcpxml, .xml or an FCPXML package for project export")
    parent = _output_parent(destination, xml=not audio)
    before = _destination_stamp(destination)
    if expected is not None and before != expected:
        raise BridgeError("Destination changed before export")
    if before and not replace:
        raise FileExistsError(f"Output already exists: {destination}")
    if before and not audio and _xml_kind(destination.read_bytes()) != "project":
        raise ValueError("Only an existing FCPXML project can be replaced")
    required = (("flexMusicSafePublication", "flexMusicVerifiedDuration", "fileRevisionVerified") if audio else
                ("fcpxmlVerifiedPublication", "fcpxmlStructureVerified", "fileRevisionVerified"))
    if before:
        required += ("fileExchangeVerified",)
    method = "flexmusic.renderToFile" if audio else "fcpxml.export"
    key = "outputPath" if audio else "path"
    with bridge._lock:
        version = bridge.call("system.version")
        if _unconfirmed(version):
            raise BridgeError(f"Cannot verify export support: {_fmt(version)}")
        caps = version.get("capabilities")
        if (_output_parent(destination, xml=not audio) != parent or _destination_stamp(destination) != before):
            raise BridgeError("Destination changed before export")
        if isinstance(caps, dict) and all(caps.get(flag) is True for flag in required):
            publish = {key: str(destination), "replaceExisting": before is not None}
            if before:
                publish["expectedDestination"] = before
            reply = bridge.call(method, **publish, **params)
            try:
                result = _validate_output(reply, destination, params, approved=before)
                if (_output_parent(destination, xml=not audio) != parent or before == reply["fileIdentity"]
                        or not _same_revision(reply["fileIdentity"], _destination_stamp(destination))):
                    raise BridgeError("Unconfirmed publication. Inspect the destination before retrying.")
                return result
            except (BridgeError, OSError, ValueError) as exc:
                # Even a positive bridge reply can be overtaken by another save.
                if not before or not isinstance(reply, dict) or reply.get("status") != "ok":
                    raise
                raise BridgeError(_fmt({"status": "error", "uncertain": True, "fileExchangeVerified": False,
                                        "path": str(destination), "recoveryPath": reply.get("recoveryPath"),
                                        "error": str(exc)})) from exc

    if before:
        raise BridgeError("Update the SpliceKit bridge for safe replacement or choose a new filename")
    project = None
    if not audio:
        state = bridge.call("timeline.getDetailedState")
        if _unconfirmed(state):
            raise BridgeError(f"Cannot verify the source project: {_fmt(state)}")
        duration = state.get("duration")
        seconds = duration.get("seconds") if isinstance(duration, dict) else None
        if seconds is None and type(state.get("itemCount")) is int and state["itemCount"] == 0:
            seconds = 0
        if not state.get("sequenceName") or not _finite(seconds) or seconds < 0:
            raise BridgeError("Cannot verify the source project name and duration")
        project = {"projectName": state["sequenceName"], "durationSeconds": seconds}
    # Older protected writers reject every nested path inside an FCPXML package.
    # The private directory must be a sibling of the package in that case.
    directory = destination.parent.resolve(strict=True)
    if directory.suffix.lower() == ".fcpxmld":
        directory = directory.parent
    folder = Path(tempfile.mkdtemp(prefix=".splicekit-", dir=directory))
    private = folder.lstat()
    staged = folder / destination.name
    try:
        reply = bridge.call(method, **{key: str(staged)}, replaceExisting=False, **params)
        result = _validate_output(reply, staged, params, legacy=True, project=project)
        if _output_parent(destination, xml=not audio) != parent:
            raise BridgeError("Destination directory changed during export")
        # Exclusive creation also protects an absent Info.fcpxml inside an existing package.
        otio_adapter.publish_new_file(staged, destination, result.pop("fileIdentity"))
        return {**result, "path": str(destination)}
    finally:
        # An unverified legacy file or a new occupant at the old stage name
        # cannot safely be removed by the client.
        try:
            if os.path.samestat(private, folder.lstat()):
                folder.rmdir()
        except OSError:
            pass


def _export_project(destination, replace):
    package = destination.suffix.lower() == ".fcpxmld"
    created = None
    if package:
        if destination.is_symlink():
            raise ValueError("The FCPXML package must not be a symbolic link")
        if not destination.exists():
            destination.mkdir(parents=True)
            created = destination.lstat()
    try:
        target = destination / "Info.fcpxml" if package else destination
        return _native_output(target, False if created else replace)
    except BaseException:
        if created:
            try:
                if os.path.samestat(created, destination.lstat()):
                    destination.rmdir()  # Only remove our new package if still empty.
            except OSError:
                pass
        raise


@mcp.tool(annotations=_tool_annotations("export_xml"))
def export_xml(path: str = "", replace_existing: StrictBool = False) -> str:
    """Export the current project/sequence as FCPXML to a file — no save dialog.

    Programmatically serializes the active timeline's sequence to FCPXML format
    and writes it to the specified path. Unlike timeline_action("exportXML")
    which opens FCP's save dialog, this writes directly.

    Args:
        path: Output file path for the FCPXML.
              Omit for a unique temporary file.
        replace_existing: Set true only to replace an existing FCPXML project.
            Requires fcpxmlVerifiedPublication, fcpxmlStructureVerified, fileRevisionVerified
            and fileExchangeVerified. The previous version remains at recoveryPath.
            Inspect both paths on uncertainty. Use a fresh name if exchange is unavailable.

    The exported FCPXML contains the full project structure including clips,
    effects, titles, markers, and timing. Useful for:
    - Inspecting the project structure (e.g. finding Custom Speed keyframes)
    - Backing up before destructive edits
    - Transferring projects between systems
    """
    try:
        return _fmt(_export_project(_output_path(path, ".fcpxml"), replace_existing if path else False))
    except (BridgeError, OSError, ValueError) as exc:
        return f"Error: export failed: {exc}"


# ============================================================
# OpenTimelineIO Import & Export
# ============================================================
# Universal timeline interchange via OpenTimelineIO. Handles all
# OTIO-supported formats (.otio, .otioz, .otiod) AND .fcpxml via
# the otio-fcpx-xml-adapter. Replaces import_fcpxml / export_xml
# as the primary format tools.

# The developer server may be launched by path, outside a Python package.
import importlib.util

_adapter_spec = importlib.util.spec_from_file_location("splicekit_otio", Path(__file__).with_name("otio_adapter.py"))
otio_adapter = importlib.util.module_from_spec(_adapter_spec)
_adapter_spec.loader.exec_module(otio_adapter)


@mcp.tool(annotations=_tool_annotations("export_otio"))
def export_otio(path: str = "", rate: float = 0, replace_existing: StrictBool = False) -> str:
    """Export the current project/sequence via OpenTimelineIO.

    Universal export that handles all OTIO-supported formats including FCPXML.
    Enables timeline interchange with DaVinci Resolve, Premiere Pro, Avid Media
    Composer, and any NLE that supports OTIO or FCPXML.

    Supported output formats (determined by file extension):
      .otio   — OpenTimelineIO native JSON (default, most compatible for NLE exchange)
      .otioz  — OpenTimelineIO bundled with media references (zipped)
      .otiod  — OpenTimelineIO directory bundle
      .fcpxml — Final Cut Pro XML (uses FCP's native exporter for full fidelity)
      .fcpxmld — Final Cut Pro XML package (writes native export to `Info.fcpxml`)
      .edl    — CMX 3600 EDL (Premiere, Resolve, Avid compatible)
      .aaf    — Advanced Authoring Format (Avid Media Composer)

    Args:
        path: Output file path. Extension determines format.
              Omit for a unique temporary .otio file.
        replace_existing: Allow replacement of an existing .otio, .edl or .aaf file,
            or an existing XML project on a bridge with fileExchangeVerified. Bundles need a new name.
            The previous version remains at recoveryPath. Inspect both paths on uncertainty.
            Choose a fresh name if the volume lacks atomic exchange.
        rate: Frame rate for EDL export (e.g. 23.98, 24, 29.97, 30).
              A value of 0 uses the timeline's frame rate.

    Returns:
        JSON with status, output path, timeline name, track/clip counts, and duration.
    """
    named = bool(path)
    path = str(_output_path(path, ".otio"))
    ext = Path(path).suffix.lower()
    try:
        if ext in (".fcpxml", ".xml", ".fcpxmld"):
            receipt = _export_project(Path(path), replace_existing if named else False)
            destination = Path(receipt["path"])
            summary = {}
            try:
                result = otio_adapter._otio_read_fcpx_string(destination.read_text(encoding="utf-8"))
                summary = otio_adapter._otio_timeline_summary(otio_adapter._otio_first_timeline(result))
            except Exception:
                pass  # Native exchange works even without the optional metadata reader.
            return _fmt({**summary, **receipt, "path": path, "format": ext[1:]})

        _output_parent(Path(path), xml=False)
        # Capture approval before the bridge call. Even an older converter that
        # ignores replaceExisting only receives a private, unused output name.
        publication = {}
        with otio_adapter.staged_output(path, replace_existing if named else False, receipt=publication) as staged:
            source = staged.parent / "timeline.fcpxml"
            _native_output(source, False)
            captured = _destination_stamp(source)
            result = otio_adapter.convert({"operation": "export", "source": str(source), "path": str(staged),
                                           "rate": rate, "replaceExisting": False})
            if isinstance(result, dict) and (result.get("uncertain") or result.get("stagingPath")):
                raise otio_adapter.RetainedOutput(_fmt(result))
            try:
                if not captured or _destination_stamp(source) != captured:
                    raise ValueError("Captured timeline changed during conversion")
                source.unlink()
            except (ValueError, OSError) as exc:
                raise otio_adapter.RetainedOutput(f"Inspect {source}: {exc}") from exc
            if (_unconfirmed(result) or result.get("status") != "ok" or result.get("path") != str(staged)
                    or type(result.get("bytes")) is not int or result["bytes"] <= 0
                    or (ext != ".otiod" and staged.lstat().st_size != result["bytes"])):
                raise BridgeError(f"Invalid OpenTimelineIO export receipt: {_fmt(result)}")
            if ext == ".otiod":
                publication["bytes"] = result["bytes"]
        return _fmt({**result, "path": path, **publication})
    except ImportError as exc:
        return f"Error: install opentimelineio and the required format adapters: {exc}"
    except Exception as exc:
        hint = ""
        if ext == ".aaf" and "mob" in str(exc).lower():
            hint = " (AAF requires Avid-specific metadata on clips — try .edl or .otio instead)"
        elif ext in (".otioz", ".otiod") and "NotAFileOnDisk" in type(exc).__name__:
            hint = " (bundle media files must exist on disk)"
        return f"Error: export failed: {exc}{hint}"


@mcp.tool(annotations=_tool_annotations("import_otio"))
def import_otio(path: str = "", otio_json: str = "", rate: float = 0) -> str:
    """Import a timeline file into FCP via OpenTimelineIO.

    Universal import that handles all OTIO-supported formats including FCPXML.
    Enables importing timelines from DaVinci Resolve, Premiere Pro, Avid Media
    Composer, and any NLE that exports OTIO or FCPXML.

    Requires fcpxmlImportAcknowledgement, fcpxmlProjectReceiptVerified,
    fcpxmlImportDestinationVerified and fcpxmlImportDestinationCapture. The library
    and event are captured before conversion for every document, including the first.
    Native conversion requires otioTimelineConversionV4. Move markers off non-title
    generators before import. Check details for completed or accepted projects
    after a failure. Never replay the collection.

    Supported input formats (determined by file extension):
      .otio   — OpenTimelineIO native JSON (DaVinci Resolve, universal)
      .otioz  — OpenTimelineIO bundle (zipped)
      .otiod  — OpenTimelineIO directory bundle
      .fcpxml — Final Cut Pro XML (sent directly to FCP's native importer
                for full fidelity — effects, transitions, titles all preserved)
      .fcpxmld — Final Cut Pro XML package (loads `Info.fcpxml` for native import)
      .edl    — CMX 3600 EDL (Premiere, Resolve, Avid)
      .aaf    — Advanced Authoring Format (Avid Media Composer)

    Args:
        path:      Path to the file to import. Extension determines format.
        otio_json: Alternatively, pass raw OTIO JSON string directly (uses .otio adapter).
                   If both path and otio_json are provided, path takes priority.
        rate:      Frame rate for EDL import (e.g. 23.98, 24, 29.97, 30).
                   Required for .edl files with drop-frame timecodes. If 0, defaults to 24.

    Returns:
        JSON with import status, timeline name, track/clip counts.
    """
    if not path and not otio_json:
        return "Error: provide either 'path' (file path) or 'otio_json' (raw OTIO JSON string)"
    ext = Path(path).suffix.lower()
    xml = None
    summary = {"format": ext[1:] if path else "otio_json"}
    # Bind the user's event before reading or converting anything. A later
    # successful receipt cannot tell us which event was active at entry.
    capture = bridge.guarded_call("fcpxml.captureImportDestination", _BOUND_IMPORT_FLAGS)
    if (_unconfirmed(capture) or capture.get("status") != "ok"
            or not isinstance(capture.get("destinationToken"), str) or not capture["destinationToken"].strip()):
        return FailedResult(f"Cannot verify the import destination: {_fmt(capture)}")
    destination_token = capture["destinationToken"]
    if ext in (".fcpxml", ".xml", ".fcpxmld"):
        try:
            xml = otio_adapter._otio_read_fcpx_document(path)
        except OSError as exc:
            return f"Error: reading file: {exc}"
    elif ext == ".otio" or not path:
        # Only conversion can fall back to the adapter. Never replay an import
        # after a lost reply, or after a failure in optional summary generation.
        params = {"path": str(Path(path).absolute())} if path else {"path": "/dev/null", "otio_json": otio_json}
        converted = bridge.guarded_call("otio.toFCPXML", ["otioTimelineConversionV4"], **params)
        if not _unconfirmed(converted) and converted.get("status") == "ok":
            try:
                candidate = otio_adapter._otio_fcpxml_clean_for_paste(converted["fcpxml"])
                if _xml_kind(candidate) == "project":
                    xml = candidate
                    summary["converter"] = "native"
            except (KeyError, TypeError, ET.ParseError, ValueError):
                pass  # Only a pure conversion can fall back to the adapter.

    if xml is not None:
        try:
            reply = _insert_xml(xml, require_project=True if summary.get("converter") == "native" else None,
                                expected_token=destination_token)
        except (BridgeError, ValueError, OSError) as exc:
            return FailedResult(_fmt({**summary, "status": "error", "error": str(exc)}))
        try:
            timelines = otio_adapter._otio_all_timelines(otio_adapter._otio_read_fcpx_string(xml))
            summary["details"] = [otio_adapter._otio_timeline_summary(tl) for tl in timelines]
        except Exception:
            pass  # Metadata is optional. Never retry a submitted import.
        total = len(list(ET.fromstring(xml).iter("project")))
        return _fmt({**summary, **reply, "timelines_total": total,
                     "timelines_imported": total if reply["status"] == "imported" else 0,
                     "timelines_accepted": total if reply["status"] == "accepted" else 0})

    if ext == ".otio" or not path:
        try:
            # An older converter could silently replace a marked generator
            # with a gap. Give it only the exact JSON we checked.
            if path:
                otio_json = Path(path).read_text(encoding="utf-8-sig")
                path = ""
            otio_adapter.check_generator_markers(json.loads(otio_json))
        except (ValueError, OSError, TypeError, AttributeError) as exc:
            return FailedResult(_fmt({**summary, "status": "error", "error": str(exc)}))
    try:
        documents = otio_adapter.convert({"operation": "import", "path": path, "otio_json": otio_json, "rate": rate})
    except ImportError as exc:
        return f"Error: install opentimelineio and the required format adapters: {exc}"
    except Exception as exc:
        hint = " (try setting rate=29.97 for drop-frame EDLs)" if ext == ".edl" and "drop frame" in str(exc).lower() else ""
        return f"Error: reading file: {exc}{hint}"

    if not isinstance(documents, list) or not documents:
        return "Error: OpenTimelineIO adapter returned no timelines"
    imported = accepted = 0
    entries = []
    failed = None
    for index, document in enumerate(documents):
        document = document if isinstance(document, dict) else {}
        entry = dict(document.get("summary") or {})
        if failed is not None:
            entry["status"] = "skipped"
        else:
            try:
                if _unconfirmed(document):
                    raise ValueError(document.get("error") or _fmt(document))
                # Each adapter entry represents one timeline. Native XML can
                # separately carry a collection, counted against its exact receipt.
                xml = document.get("xml")
                if _xml_kind(xml) != "project" or len(list(ET.fromstring(xml).iter("project"))) != 1:
                    raise ValueError("Expected one project per converted timeline")
                reply = _insert_xml(xml, require_project=True, collection=len(documents) > 1,
                                    expected_token=destination_token)
                entry.update(reply)
                imported += reply["status"] == "imported"
                accepted += reply["status"] == "accepted"
            except (BridgeError, ValueError, OSError) as exc:
                failed = index
                entry.update(status="error", error=str(exc))
        entries.append(entry)
    status = "accepted" if accepted else "imported"
    if failed is not None:
        status = "partial" if failed else "error"
        summary.update(failedIndex=failed, skippedIndices=list(range(failed + 1, len(entries))))
    report = _fmt({**summary, "status": status, "timelines_imported": imported, "timelines_accepted": accepted,
                   "timelines_total": len(entries), "details": entries})
    return report if failed is None else FailedResult(report)


# ============================================================
# Deploy & Restart FCP
# ============================================================
def _developer_deploy():
    path = Path(__file__).resolve().parents[1] / "Scripts/deploy.py"
    spec = importlib.util.spec_from_file_location("splicekit_deploy", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@mcp.tool(annotations=_tool_annotations("deploy_and_restart"))
def deploy_and_restart(skip_build: bool = False, edition: str = "") -> str:
    """Deploy and restart a managed copy of Final Cut Pro.

    Save edits first. A running enhanced editor must have a responsive bridge
    so it can be asked to quit normally. Set skip_build to relaunch without
    rebuilding. Use edition="standard" or "creator" if both copies are closed.
    """
    import subprocess

    results = []
    try:
        deploy = _developer_deploy()
        parent = deploy.installation()
        deploy.check_parents(parent, Path.home())
        with deploy.install_lock(parent) as verify:
            app, stamp, running = deploy.select(parent, edition=edition, allow_running=True)
            if skip_build:
                deploy.managed_identity(app, runnable=True)
            if running:
                with bridge._lock:
                    bridge.close()
                    version = bridge.call("system.version")
                    if (not isinstance(version, dict) or type(version.get("pid")) is not int
                            or running != {version["pid"]}):
                        return "Error: cannot verify the running patched copy. Quit it before deploying."
                    verify()
                    deploy.check_pending(parent)
                    current = deploy.consumers(parent)
                    if (deploy.managed_identity(app) != stamp or len(current) != 1
                            or not deploy.matches_consumer(app, current.get(version["pid"]))):
                        return "Error: the running installation changed. Check the selected edition."
                    # Termination can close the socket before a reply. Never repeat it.
                    bridge.call("system.callMethodWithArgs", target="NSApplication", classMethod=False,
                                selector="terminate:", args=[{"type": "nil"}])
                deadline = time.monotonic() + 10
                while deploy.consumers(parent):
                    if time.monotonic() >= deadline:
                        return "Error: patched Final Cut Pro did not quit. Check for a save dialog or other active tools."
                    time.sleep(0.25)
                results.append("Patched Final Cut Pro quit")
            bridge.close()
            verify()
            if skip_build:
                launch = deploy.launch(app, stamp)
                if launch.returncode:
                    return f"Error: launch failed (exit {launch.returncode}): {launch.stderr.strip()}"
            else:
                deploy.ready(app, stamp)

        if not skip_build:
            # Do not keep the lock while make builds or competes for it. Its
            # publisher revalidates this exact directory, executable and edition
            # under the same lock and holds it through the launch handoff.
            env = dict(os.environ, SPLICEKIT_DEPLOY_APP=str(app), SPLICEKIT_DEPLOY_EXPECTED=json.dumps(stamp))
            proc = subprocess.run(
                ["make", "-f", "Scripts/Makefile", "launch"],
                cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True, env=env
            )
            if proc.returncode != 0:
                return f"Error: build, deployment or launch failed (exit {proc.returncode}):\n{proc.stderr}\n{proc.stdout}"
            results.append("Build + deploy: OK")

        results.append(f"Launched: {app.name}")
        start = time.monotonic()
        while time.monotonic() - start < 30:
            time.sleep(2)
            version = bridge.call("system.version")
            if isinstance(version, dict) and type(version.get("pid")) is int:
                with deploy.install_lock(parent) as verify:
                    deploy.check_pending(parent)
                    if (deploy.managed_identity(app, runnable=True)[0] == stamp[0]
                            and deploy.matches_consumer(app, deploy.consumers(parent).get(version["pid"]))):
                        results.append(f"Bridge connected ({time.monotonic() - start:.1f}s)")
                        return "\n".join(results)
            bridge.close()
        return "Error: could not confirm the patched Final Cut Pro bridge after launch"
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        return f"Error: deploy and restart failed: {exc}"


# ============================================================
# Playhead Position & Monitoring
# ============================================================
# Query current playhead position, frame rate, and play state.

@mcp.tool(annotations=_tool_annotations("get_playhead_position"))
def get_playhead_position() -> str:
    """Get the current playhead position, timeline duration, frame rate, and playing state.

    Returns:
        seconds: Current playhead position in seconds
        duration: Total timeline duration
        frameRate: Timeline frame rate (e.g. 23.976, 29.97, 59.94)
        isPlaying: Whether playback is currently active

    Use this to monitor playhead position during playback or to know
    exact position before performing edits.
    """
    r = bridge.call("playback.getPosition")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Dialog Detection & Interaction
# ============================================================
# FCP pops up modal dialogs for various operations (project settings,
# export, missing media, etc). These tools detect and interact with
# them so the AI can handle dialogs without human intervention.

@mcp.tool(annotations=_tool_annotations("detect_dialog"))
def detect_dialog() -> str:
    """Detect if any dialog, sheet, alert, or popup is currently showing in FCP.

    Returns details about all visible dialogs including:
    - Dialog type (modal, sheet, alert, panel, progress, share)
    - Title and all text labels
    - Available buttons with enabled/disabled status
    - Text fields (editable) with current values
    - Checkboxes with checked/unchecked state
    - Popup menus with available options and current selection

    Call this before/after any action that might trigger a dialog,
    or to check if a dialog needs to be handled before proceeding.
    """
    r = bridge.call("dialog.detect")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("click_dialog_button"))
def click_dialog_button(button: str = "", index: int = -1) -> str:
    """Click a button in the currently showing dialog/sheet/alert.

    Args:
        button: Button title to click (case-insensitive, partial match).
                e.g. "OK", "Cancel", "Share", "Don't Save", "Use Freeze Frames"
        index: Button index (0-based) if title is ambiguous. Use -1 to use title.

    Finds the active dialog (modal window, sheet, or alert panel) and clicks
    the specified button. Use detect_dialog() first to see available buttons.
    """
    params = {}
    if button:
        params["button"] = button
    if index >= 0:
        params["index"] = index
    r = bridge.call("dialog.click", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("fill_dialog_field"))
def fill_dialog_field(value: str, index: int = 0) -> str:
    """Fill a text field in the currently showing dialog.

    Args:
        value: Text to enter in the field
        index: Field index (0-based) if there are multiple fields

    Use detect_dialog() first to see available text fields and their indices.
    """
    r = bridge.call("dialog.fill", value=value, index=index)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("toggle_dialog_checkbox"))
def toggle_dialog_checkbox(checkbox: str, checked: bool = None) -> str:
    """Toggle or set a checkbox in the currently showing dialog.

    Args:
        checkbox: Checkbox title (partial match, case-insensitive)
        checked: True to check, False to uncheck, None to toggle

    Use detect_dialog() first to see available checkboxes.
    """
    params = {"checkbox": checkbox}
    if checked is not None:
        params["checked"] = checked
    r = bridge.call("dialog.checkbox", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("select_dialog_popup"))
def select_dialog_popup(select: str, popup_index: int = 0) -> str:
    """Select an item from a popup menu in the currently showing dialog.

    Args:
        select: Item title to select
        popup_index: Which popup menu (0-based) if there are multiple

    Use detect_dialog() first to see available popup menus and their options.
    """
    r = bridge.call("dialog.popup", select=select, popupIndex=popup_index)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("dismiss_dialog"))
def dismiss_dialog(action: str = "default") -> str:
    """Dismiss the currently showing dialog.

    Args:
        action: How to dismiss:
                "default" - click the default button (usually OK/Share/Done)
                "cancel" - click Cancel or press Escape
                "ok" - explicitly look for OK/Done/Share button

    Automatically finds and clicks the appropriate button to dismiss
    the dialog, sheet, or alert.
    """
    r = bridge.call("dialog.dismiss", action=action)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Viewer Zoom
# ============================================================
# Get/set the canvas zoom level. 0.0 = fit-to-window.

@mcp.tool(annotations=_tool_annotations("get_viewer_zoom"))
def get_viewer_zoom() -> str:
    """Get the current viewer zoom level.

    Returns the zoom factor (0.0 = Fit, 1.0 = 100%, 2.0 = 200%, etc.),
    the reported zoom percentage, and whether the viewer is in Fit mode.
    """
    r = bridge.call("viewer.getZoom")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_viewer_zoom"))
def set_viewer_zoom(zoom: float) -> str:
    """Set the viewer zoom level to any value.

    Args:
        zoom: Zoom factor. 0.0 = Fit to window, 0.5 = 50%, 1.0 = 100%,
              1.5 = 150%, 2.0 = 200%, etc. Any float value is accepted
              (not limited to FCP's preset percentages).
    """
    r = bridge.call("viewer.setZoom", zoom=zoom)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# SpliceKit Options
# ============================================================
# Runtime configuration for SpliceKit's own behavioral tweaks.

@mcp.tool(annotations=_tool_annotations("get_bridge_options"))
def get_bridge_options() -> str:
    """Get the current SpliceKit option settings.

    Returns the state of all configurable options
    (e.g. effectDragAsAdjustmentClip, viewerPinchZoom, videoOnlyKeepsAudioDisabled,
    suppressAutoImport, defaultSpatialConformType).
    """
    r = bridge.call("options.get")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_bridge_option"))
def set_bridge_option(option: str, enabled: bool) -> str:
    """Toggle a boolean SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "effectDragAsAdjustmentClip" - enable/disable dragging effects to empty timeline space to create adjustment clips
                "viewerPinchZoom" - enable/disable trackpad pinch-to-zoom on the viewer
                "videoOnlyKeepsAudioDisabled" - when Video-Only AV edit mode adds clips, keep audio+video but with audio disabled in inspector
                "suppressAutoImport" - stop FCP from auto-opening the Import Media window when a card, camera, or iOS device mounts
                "timelineOverviewBar" - show an inline miniature-timeline strip below the ruler that you can click/drag to jump
                "timelinePerformanceMode" - master toggle for all three timeline perf features below (atomic A/B switch)
                "timelineInteractionSuspend" - freeze filmstrip + anchored-clip updates during pinch/marquee/scrollbar drag
                "timelinePlayheadOverlay" - 120Hz cosmetic playhead overlay for smooth playback on ProMotion displays
                "tlkOptimizedReload" - enable Apple's hidden TLKOptimizedReload fast-path (A/B experiment)
                For "defaultSpatialConformType", use set_bridge_option_value() instead.
        enabled: True to enable, False to disable
    """
    r = bridge.call("options.set", option=option, enabled=enabled)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_bridge_option_value"))
def set_bridge_option_value(option: str, value: str) -> str:
    """Set a string-valued SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "defaultSpatialConformType" - override the default spatial conform type for newly added clips
        value: The value to set. For "defaultSpatialConformType":
               "fit"  - Fit (letterbox/pillarbox, FCP default)
               "fill" - Fill (scale to fill frame, crops edges)
               "none" - None (native resolution, no scaling)
    """
    r = bridge.call("options.set", option=option, value=value)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Beat Detection (Any Audio File)
# ============================================================
# Runs an external Swift tool (not in-process, because AVFoundation
# deadlocks inside FCP's hardened runtime). Returns beat/bar/section
# timestamps for syncing video cuts to music.

def _find_audio_analysis_tool(name):
    import os
    root = Path(__file__).resolve().parent.parent
    for directory in (root / "build", root / "tools",
                      Path.home() / "Applications/SpliceKit/tools",
                      Path.home() / "Library/Application Support/SpliceKit/tools",
                      Path("/usr/local/bin")):
        binary = directory / name
        if binary.is_file() and os.access(binary, os.X_OK):
            return binary
    return None


def _audio_tool_failure(tool, result):
    try:
        output = json.loads(result.stdout)
    except ValueError:
        output = {}
    message = output.get("error") if isinstance(output, dict) else None
    detail = message or result.stderr.strip() or f"exit status {result.returncode}"
    return f"{tool} failed: {detail}"


@mcp.tool(annotations=_tool_annotations("detect_beats"))
def detect_beats(file_path: str, sensitivity: float = 0.5, min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Detect beats, bars, and sections in any audio file (MP3, WAV, M4A, etc.).

    Analyzes the audio using onset detection and tempo estimation.
    Returns precise timestamps for every beat, bar (4 beats), and section (16 beats),
    plus the detected BPM. These timestamps can be fed directly into montage_plan_edit()
    to cut video clips to the rhythm of any song.

    Args:
        file_path: Path to audio file (MP3, WAV, M4A, AAC, AIFF, etc.)
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
                     Higher = more beats detected, lower = only strong beats.
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns beat timestamps, bar timestamps, section timestamps, BPM, and duration.
    """
    import subprocess
    tool = _find_audio_analysis_tool("beat-detector")
    if not tool:
        return "Error: beat-detector is missing. Reinstall the patcher or run 'make -f Scripts/Makefile tools' in the source checkout."

    try:
        result = subprocess.run(
            [tool, file_path, str(sensitivity), str(min_bpm), str(max_bpm)],
            capture_output=True, text=True, timeout=60
        )
        if result.returncode != 0:
            return "Error: " + _audio_tool_failure("beat-detector", result)
        return result.stdout.strip()
    except subprocess.TimeoutExpired:
        return "Error: beat-detector timed out"
    except Exception as e:
        return f"Error: {e}"


# ============================================================
# Song Structure Analysis
# ============================================================
# Extends beat detection with song structure labeling (verse,
# chorus, bridge, intro, outro) using energy contour + spectral
# features. Also returns drop points and per-bar energy.

def _run_structure_analyzer(file_path: str, sensitivity: float = 0.5,
                             min_bpm: float = 60.0, max_bpm: float = 200.0) -> dict:
    """Run structure-analyzer and return parsed JSON dict (or dict with 'error' key)."""
    import subprocess
    tool = _find_audio_analysis_tool("structure-analyzer")
    if not tool:
        return {"error": "structure-analyzer is missing. Reinstall the patcher or run 'make -f Scripts/Makefile tools' in the source checkout."}
    try:
        result = subprocess.run(
            [tool, file_path, str(sensitivity), str(min_bpm), str(max_bpm)],
            capture_output=True, text=True, timeout=60
        )
        if result.returncode != 0:
            return {"error": _audio_tool_failure("structure-analyzer", result)}
        return json.loads(result.stdout)
    except subprocess.TimeoutExpired:
        return {"error": "structure-analyzer timed out"}
    except json.JSONDecodeError as e:
        return {"error": f"structure-analyzer returned invalid JSON: {e}"}
    except Exception as e:
        return {"error": str(e)}


@mcp.tool(annotations=_tool_annotations("analyze_song_structure"))
def analyze_song_structure(file_path: str, sensitivity: float = 0.5,
                           min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song's structure — detect verse, chorus, bridge, intro, outro sections.

    Goes beyond basic beat detection: segments the song by energy + spectral
    features, groups similar sections (repeated verses/choruses), detects
    "drop" points (sudden energy spikes), and returns per-bar energy contour.

    Args:
        file_path: Path to audio file (MP3, WAV, M4A, AAC, AIFF, etc.)
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns labeled song structure, beats, bars, BPM, drops, and energy contour.
    """
    import os
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    lines = [
        f"Song Structure Analysis: {os.path.basename(file_path)}",
        f"Duration: {data['duration']:.1f}s  BPM: {data['bpm']}  Bars: {data['barCount']}  Beats: {data['beatCount']}",
        "",
        "Structure:",
    ]
    for s in data.get("structure", []):
        lines.append(f"  {s['label']:15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  "
                     f"({s['bars']:2d} bars, energy={s['energy']:.2f}, {s['duration']:.1f}s)")

    drops = data.get("drops", [])
    if drops:
        lines.append(f"\nDrops ({len(drops)}): {', '.join(f'{d:.1f}s' for d in drops)}")

    lines.append(f"\nBeat interval: {data.get('beatInterval', 0):.4f}s")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("beat_sync_blade"))
def beat_sync_blade(file_path: str, cut_on: str = "bar",
                    sensitivity: float = 0.5, min_bpm: float = 60.0,
                    max_bpm: float = 200.0,
                    range_start: float = -1, range_end: float = -1,
                    min_clip_duration: float = 0,
                    offset_frames: int = 0,
                    dry_run: bool = False) -> str:
    """Analyze a song's beats and blade the timeline at musical boundaries.

    Combines beat/structure analysis with blade_at_times in a single call.
    Detects beats in the audio file, then cuts the FCP timeline at the
    selected musical level (every beat, bar, section, etc.).
    A live edit requires guardedTimelineActionsV2 and binds the original project
    before analysis. A preview without a frame shift can run offline.

    Args:
        file_path: Path to audio file to analyze for beat timing.
        cut_on: What to cut on. Options:
            "beat"     — every beat (fast cuts, ~0.5s at 120 BPM)
            "bar"      — every bar/measure (natural pacing, ~2s at 120 BPM)
            "section"  — at structural section boundaries (verse/chorus/bridge)
            "downbeat" — only on beat 1 of each bar (same as "bar")
            "drop"     — only at detected drop points (dramatic energy spikes)
            "half_bar" — every 2 beats
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).
        range_start: Only blade after this time in seconds (-1 = from start).
        range_end: Only blade before this time in seconds (-1 = to end).
        min_clip_duration: Skip cuts that would create clips shorter than this (seconds).
                           Prevents flash frames at fast tempos.
        offset_frames: Shift all cuts by N frames. Negative = cut before the beat
                       (anticipation feel), positive = cut after (laid-back feel).
                       Typical: -2 for music video anticipation.
        dry_run: If True, return the cut plan without actually blading.

    Returns summary of cuts applied (or planned if dry_run).
    """
    import os
    # Bind the original project before the analyzer runs, including at zero shift.
    guards = {}
    if not dry_run:
        target = _guarded_timeline("timeline.captureBladeTarget")
        if (_unconfirmed(target) or target.get("status") != "ok"
                or any(not isinstance(target.get(k), str) or not target[k].strip() for k in ("sequenceHandle", "revision"))
                or not all(_finite(target.get(k)) for k in ("frameRate", "startSeconds", "endSeconds"))
                or target["frameRate"] <= 0 or target["endSeconds"] <= target["startSeconds"]):
            return _edit_failure(target)
        guards = {"expectedFrameRate": target["frameRate"], "expectedSequenceHandle": target["sequenceHandle"],
                  "expectedRevision": target["revision"]}

    # Run structure analysis (includes beats, bars, structure, drops)
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    bpm = data.get("bpm", 120)
    beat_interval = data.get("beatInterval", 0.5)

    # Select timestamps based on cut_on mode
    if cut_on == "beat":
        times = data.get("beats", [])
        level_desc = "beat"
    elif cut_on in ("bar", "downbeat"):
        times = data.get("bars", [])
        level_desc = "bar"
    elif cut_on == "half_bar":
        # Every 2 beats
        beats = data.get("beats", [])
        times = [beats[i] for i in range(0, len(beats), 2)]
        level_desc = "half-bar (every 2 beats)"
    elif cut_on == "section":
        # Use structural section boundaries
        structure = data.get("structure", [])
        times = [s["start"] for s in structure]
        level_desc = "section boundary"
    elif cut_on == "drop":
        times = data.get("drops", [])
        level_desc = "drop"
    else:
        return f"Error: unknown cut_on value '{cut_on}'. Use: beat, bar, section, downbeat, drop, half_bar"

    if not times:
        return f"Error: no {level_desc} timestamps found in audio analysis"

    # Apply the range to the actual edit positions after shifting by frames.
    if offset_frames:
        if dry_run:
            position = bridge.call("playback.getPosition")
            if _unconfirmed(position):
                return f"Error: {_fmt(position)}"
            rate = position.get("frameRate")
        else:
            rate = guards["expectedFrameRate"]
        if not _finite(rate) or rate <= 0:
            return "Error: cannot shift cuts without the timeline's frame rate"
        times = [t + offset_frames / rate for t in times]
    times = [t for t in times if t > 0.05 and (range_start < 0 or t >= range_start)
             and (range_end < 0 or t <= range_end)]

    # Apply minimum clip duration filter
    if min_clip_duration > 0 and len(times) > 1:
        filtered = [times[0]]
        for t in times[1:]:
            if (t - filtered[-1]) >= min_clip_duration:
                filtered.append(t)
        times = filtered

    if not times:
        return "No cut points remain after filtering"

    # Build summary
    structure = data.get("structure", [])
    struct_summary = ""
    if structure:
        labels = [s["label"] for s in structure]
        struct_summary = f"\nSong structure: {' → '.join(labels)}"

    header = (
        f"Beat Sync Blade: {os.path.basename(file_path)}\n"
        f"BPM: {bpm}  Cut on: {level_desc}  Cuts: {len(times)}{struct_summary}\n"
    )

    if dry_run:
        lines = [header + "DRY RUN — no cuts applied\n"]
        lines.append("Planned cuts:")
        prev = 0.0
        for i, t in enumerate(times):
            clip_dur = t - prev
            lines.append(f"  {i+1:3d}. {t:7.2f}s  (clip: {clip_dur:.2f}s)")
            prev = t
        # Final clip to end
        duration = data.get("duration", 0)
        if duration > 0 and times:
            lines.append(f"  {len(times)+1:3d}. {duration:7.2f}s  (clip: {duration - times[-1]:.2f}s)  [end]")
        lines.append(f"\nShortest clip: {min(times[i] - (times[i-1] if i > 0 else 0) for i in range(len(times))):.2f}s")
        return "\n".join(lines)

    result = _batch_result(_guarded_timeline("timeline.bladeAtTimes", times=times, **guards), "cuts", len(times))
    if isinstance(result, FailedResult):
        return result
    return header + f"Applied {len(times)}/{len(times)} cuts"


# ============================================================
# Song Structure Blocks (Color-Coded Timeline Sections)
# ============================================================
# Places song structure labels in FCP's native caption lane — the
# thin dedicated area above the timeline clips. Uses FCPXML <caption>
# elements with a custom role so they appear in their own lane.

def _structure_caption_role():
    """Role string for structure block captions. Uses SRT format with a
    'structure' language so they get their own caption lane."""
    return "SRT.structure"


@mcp.tool(annotations=_tool_annotations("song_structure_blocks"))
def song_structure_blocks(file_path: str, sensitivity: float = 0.5,
                          min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song and place section labels in FCP's native caption lane.

    Creates native FCP caption objects showing the song structure (intro, verse,
    chorus, bridge, outro) in the thin dedicated caption area above the timeline.
    Each section appears as a labeled block in the caption lane.

    Args:
        file_path: Path to audio file to analyze for song structure.
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns summary of structure blocks placed in the caption lane.
    """
    import os
    # Run structure analysis
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    structure = data.get("structure", [])
    if not structure:
        return "Error: no song structure detected"

    # Get timeline properties for rational time arithmetic
    pos = bridge.call("playback.getPosition")
    if _err(pos):
        return f"Error: {pos.get('error', pos)}"
    fd = pos.get("frameDuration", {})
    fd_num = fd.get("value", 100)
    fd_den = fd.get("timescale", 2400)

    def dur_rational(seconds):
        frames = round(seconds * fd_den / fd_num)
        return f"{frames * fd_num}/{fd_den}s"

    # Compute total duration (end of last section + 1s padding)
    total_dur = max(s["end"] for s in structure) + 1.0
    total_dur_str = dur_rational(total_dur)
    caption_role = _structure_caption_role()

    # Build FCPXML with <caption> elements inside a gap
    # These appear in FCP's native caption lane
    caption_xml = ""
    for s in structure:
        label = s["label"].upper()
        offset_str = dur_rational(s["start"])
        dur_str = dur_rational(s["duration"])
        caption_xml += (
            f'                            <caption lane="1" offset="{offset_str}" '
            f'name="{label}" duration="{dur_str}" role="{caption_role}">\n'
            f'                                <text>{label}</text>\n'
            f'                            </caption>\n'
        )

    xml = f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>

<fcpxml version="1.11">
    <resources>
        <format id="r1" frameDuration="{fd_num}/{fd_den}s" width="1920" height="1080"/>
    </resources>
    <library>
        <event name="SpliceKit Structure">
            <project name="SpliceKit Structure Blocks">
                <sequence format="r1" duration="{total_dur_str}" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                    <spine>
                        <gap name="placeholder" duration="{total_dur_str}" start="0s">
{caption_xml}                        </gap>
                    </spine>
                </sequence>
            </project>
        </event>
    </library>
</fcpxml>'''

    # Use the ObjC bridge to create native captions in the caption lane.
    # This does: FCPXML import → load temp project → selectAll → copy → switch back → paste
    r = bridge.call("structure.generateCaptions", sections=structure)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    caption_count = r.get("captionCount", 0)
    lines = [
        f"Structure Blocks: {os.path.basename(file_path)}",
        f"BPM: {data.get('bpm', '?')}  Sections: {len(structure)}  Captions placed: {caption_count}",
        f"Placed in caption lane (same area as subtitles)",
        "",
    ]
    for s in structure:
        lines.append(f"  {s['label'].upper():15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  ({s['duration']:.1f}s)")

    lines.append(f"\nToggle visibility: View > Timeline Index > Captions tab")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("toggle_structure_blocks"))
def toggle_structure_blocks() -> str:
    """Toggle visibility of song structure blocks on the timeline.

    If structure blocks exist, removes them. If they don't exist,
    returns an error (use song_structure_blocks to create them first).
    """
    r = bridge.call("structure.toggle")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    removed = r.get("removed", 0)
    if removed > 0:
        return f"Removed {removed} structure block storyline(s)"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("remove_structure_blocks"))
def remove_structure_blocks() -> str:
    """Remove all song structure blocks from the timeline."""
    r = bridge.call("structure.remove")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    removed = r.get("removed", 0)
    return f"Removed {removed} structure block storyline(s)"


# ============================================================
# Sections Bar (Custom Timeline View)
# ============================================================
# A dedicated color-coded bar injected into FCP's timeline showing
# song structure sections. Each section has its own color and can be
# modified via right-click context menu or these MCP tools.

@mcp.tool(annotations=_tool_annotations("song_structure_sections"))
def song_structure_sections(file_path: str, sensitivity: float = 0.5,
                             min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song and display color-coded sections in a dedicated bar above the timeline.

    Creates a thin, color-coded bar above the FCP timeline showing the song
    structure (intro, verse, chorus, bridge, outro). Each section type gets
    its own color. Right-click any section to change its color, rename it,
    or remove it. Right-click empty space to add new sections.

    The sections bar is a custom view — independent from captions, roles,
    or any other FCP system. Sections persist per-project.

    Args:
        file_path: Path to audio file to analyze.
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns summary of sections placed in the bar.
    """
    import os
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    structure = data.get("structure", [])
    if not structure:
        return "Error: no song structure detected"

    r = bridge.call("sections.show", sections=structure)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [
        f"Sections Bar: {os.path.basename(file_path)}",
        f"BPM: {data.get('bpm', '?')}  Sections: {r.get('sectionCount', len(structure))}",
        "",
    ]
    for s in structure:
        lines.append(f"  {s['label']:15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  ({s['duration']:.1f}s)")
    lines.append(f"\nRight-click the sections bar to change colors, rename, add, or remove sections.")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_sections"))
def get_sections() -> str:
    """Get the current sections displayed in the timeline sections bar."""
    r = bridge.call("sections.get")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("hide_sections"))
def hide_sections() -> str:
    """Hide the sections bar from the timeline."""
    r = bridge.call("sections.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Sections bar hidden"


# ============================================================
# FlexMusic (Dynamic Soundtrack)
# ============================================================
# FCP's built-in AI music engine. Songs can stretch/shrink to
# any duration by rearranging their musical sections dynamically.

@mcp.tool(annotations=_tool_annotations("flexmusic_list_songs"))
def flexmusic_list_songs(filter: str = "") -> str:
    """List available FlexMusic songs that can dynamically fit any project duration.

    Args:
        filter: Optional search filter for song name, mood, or genre.

    Returns list of songs with uid, name, artist, mood, pace, and genres.
    Songs dynamically adjust their arrangement to match any target duration.
    """
    r = bridge.call("flexmusic.listSongs", filter=filter)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("flexmusic_get_song"))
def flexmusic_get_song(song_uid: str) -> str:
    """Get detailed info about a specific FlexMusic song.

    Args:
        song_uid: The unique identifier of the song.

    Returns metadata (mood, pace, genres, arousal, valence),
    natural duration, minimum duration, and ideal durations.
    """
    r = bridge.call("flexmusic.getSong", songUID=song_uid)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("flexmusic_get_timing"))
def flexmusic_get_timing(song_uid: str, duration_seconds: float) -> str:
    """Get beat, bar, and section timing for a FlexMusic song fitted to a specific duration.

    The song's arrangement is dynamically computed to fit the requested duration.
    Returns precise timestamps for every beat, bar, and section boundary.
    These timestamps can be used to cut video clips to the rhythm.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration in seconds to fit the song to.

    Returns arrays of beat timestamps, bar timestamps, section timestamps,
    and the actual fitted duration.
    """
    r = bridge.call("flexmusic.getTiming", songUID=song_uid, durationSeconds=duration_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("flexmusic_render_to_file"))
def flexmusic_render_to_file(song_uid: str, duration_seconds: float, output_path: str, format: str = "m4a",
                             replace_existing: StrictBool = False) -> str:
    """Render a FlexMusic song fitted to a specific duration as an audio file.

    The song arrangement is dynamically computed to perfectly fill the duration,
    then rendered to a standard audio file that can be imported into any project.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration in seconds.
        output_path: Where to save the rendered audio file.
        format: Audio format - "m4a" (AAC, default) or "wav".
        replace_existing: Set true to replace an existing regular file after successful rendering.
            Requires flexMusicSafePublication, flexMusicVerifiedDuration, fileRevisionVerified
            and fileExchangeVerified. The previous version remains at recoveryPath.
            Inspect both paths on uncertainty. Use a fresh name if exchange is unavailable.
    """
    if not output_path or format not in ("m4a", "wav") or not _finite(duration_seconds) or duration_seconds <= 0:
        return "Error: provide an output file, m4a or wav format and a positive duration"
    try:
        return _fmt(_native_output(_output_path(output_path, ""), replace_existing, songUID=song_uid,
                                   durationSeconds=duration_seconds, format=format))
    except (BridgeError, OSError, ValueError) as exc:
        return f"Error: audio export failed: {exc}"


@mcp.tool(annotations=_tool_annotations("flexmusic_add_to_timeline"))
def flexmusic_add_to_timeline(song_uid: str, duration_seconds: float = 0) -> str:
    """Add a FlexMusic song to the current timeline as background music.

    The song dynamically fits to the specified duration (or the timeline duration
    if not specified). It will automatically re-arrange if the project length changes.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration (0 = use current timeline duration).
    """
    r = bridge.call("flexmusic.addToTimeline", songUID=song_uid,
                     durationSeconds=duration_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Montage Maker (Auto-Edit to Beat)
# ============================================================
# End-to-end pipeline: analyze clips -> plan cuts to music beats
# -> assemble a montage timeline. Can run as individual steps
# or as a single montage_auto() call.

@mcp.tool(annotations=_tool_annotations("montage_analyze_clips"))
def montage_analyze_clips(event_name: str = "") -> str:
    """Analyze clips in the browser for montage creation.

    Scans clips in the specified event (or all events), scores them
    based on duration, type (video/photo), and available metadata.
    Returns a ranked list of clips suitable for montage assembly.

    Args:
        event_name: Event name to scan (empty = all events).
    """
    r = bridge.call("montage.analyzeClips", eventName=event_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("montage_plan_edit"))
def montage_plan_edit(beats: str, clips: str, style: str = "bar", total_duration: float = 0) -> str:
    """Create an edit decision list (EDL) that maps clips to musical beats.

    Takes beat/bar timing data and scored clips, then creates a plan
    that assigns the best clips to each musical segment.

    Args:
        beats: JSON array of beat timestamps in seconds (from flexmusic_get_timing).
        clips: JSON array of clip objects with handle, duration, score (from montage_analyze_clips).
        style: Cut rhythm - "beat" (every beat), "bar" (every bar/measure), "section" (at sections).
        total_duration: Total montage duration in seconds (0 = sum of available clips).

    Returns an edit decision list with clip assignments, in/out points, and timeline positions.
    """
    import json as _json
    beats_arr = _json.loads(beats) if isinstance(beats, str) else beats
    clips_arr = _json.loads(clips) if isinstance(clips, str) else clips
    r = bridge.call("montage.planEdit", beats=beats_arr, clips=clips_arr,
                     style=style, totalDuration=total_duration)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("montage_assemble"))
def montage_assemble(edit_plan: str, project_name: str = "Montage", song_file: str = "") -> str:
    """Assemble a montage on the timeline from an edit plan.

    Takes the edit decision list and creates the actual timeline:
    places clips at their assigned positions, adds transitions,
    and includes the background music track.

    Uses FCPXML import for reliable, atomic timeline construction.

    Args:
        edit_plan: JSON string of the edit decision list (from montage_plan_edit).
        project_name: Name for the new project.
        song_file: Path to rendered FlexMusic audio file (from flexmusic_render_to_file).
    """
    import json as _json
    plan = _json.loads(edit_plan) if isinstance(edit_plan, str) else edit_plan
    r = bridge.call("montage.assemble", editPlan=plan, projectName=project_name, songFile=song_file)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("montage_auto"))
def montage_auto(song_uid: str = "", event_name: str = "", style: str = "bar", project_name: str = "Montage") -> str:
    """One-shot automatic montage creation.

    Analyzes clips, selects a song, gets beat timing, plans the edit,
    renders the music, and assembles everything into a new timeline.

    This is the high-level convenience function that orchestrates the
    entire montage creation pipeline in a single call.

    Args:
        song_uid: FlexMusic song UID (empty = auto-select based on clip mood).
        event_name: Event to pull clips from (empty = all events).
        style: Cut rhythm - "beat", "bar" (default), or "section".
        project_name: Name for the new project.
    """
    r = bridge.call("montage.auto", songUID=song_uid, eventName=event_name,
                     style=style, projectName=project_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Debug & Diagnostics
# ============================================================
# Exposes FCP's hidden internal debug flags (TLK visual overlays,
# ProAppSupport logging, CFPreferences keys) and SpliceKit's own
# debugging toolkit (breakpoints, tracing, eval, crash handling).

@mcp.tool(annotations=_tool_annotations("debug_get_config"))
def debug_get_config() -> str:
    """Get current state of all FCP internal debug/logging settings.

    Returns the current values of:
    - Timeline debug flags (TLK*): visual overlays, logging, performance monitors
    - CFPreferences debug flags: video decoder log level, frame drop logging, GPU logging
    - ProAppSupport log settings: log level, categories, in-app panel visibility, thread info
    - FCP behavior flags: gap coalescing, snapping, skimming overrides

    Use this to see what debug options are currently active before changing them.
    """
    r = bridge.call("debug.getConfig")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("debug_set_config"))
def debug_set_config(key: str, value: str = "true") -> str:
    """Set a single FCP internal debug/logging flag.

    Args:
        key: The debug key to set. Common keys:

            Timeline visual overlays:
              TLKShowItemLaneIndex, TLKShowMisalignedEdges, TLKShowRenderBar,
              TLKShowHiddenGapItems, TLKShowHiddenItemHeaders,
              TLKShowInvalidLayoutRects, TLKShowContainerBounds,
              TLKShowContentLayers, TLKShowRulerBounds, TLKShowUsedRegion,
              TLKShowZeroHeightSpineItems

            Timeline logging:
              TLKLogVisibleLayerChanges, TLKLogParts, TLKLogReloadRequests,
              TLKLogRecyclingLayerChanges, TLKLogVisibleRectChanges,
              TLKLogSegmentationStatistics

            Performance/rendering:
              TLKPerformanceMonitorEnabled, TLKDebugColorChangedObjects,
              TLKDebugLayoutConstraints, TLKDebugErrorsAndWarnings,
              TLKDisableItemContents,
              DebugKeyItemVideoFilmstripsDisabled,
              DebugKeyItemBackgroundDisabled,
              DebugKeyItemAudioWaveformsDisabled

            Video/audio logging (integer values, higher = more verbose):
              VideoDecoderLogLevelInNLE, FrameDropLogLevel

            GPU/effects logging:
              GPU_LOGGING, EnableScheduledReadAudioLogging

            Library debugging:
              EnableLibraryUpdateHistoryValidation

            Transcription:
              FFVAMLSaveTranscription

            ProAppSupport log system:
              LogLevel (trace/debug/info/warning/error/failure),
              LogUI (show/hide the in-app SpliceKit log panel),
              LogThread (include thread info in emitted SpliceKit log lines),
              LogCategory (bitmask)

            FCP behavior overrides:
              FFDontCoalesceGaps, FFDisableSnapping, FFDisableSkimming

        value: Value to set. "true"/"false" for bools, integer string for int keys,
               or level name for LogLevel (trace/debug/info/warning/error/failure).
    """
    # Coerce the string value to the right type -- the bridge expects bool/int/string
    if value.lower() in ("true", "yes", "1"):
        parsed = True
    elif value.lower() in ("false", "no", "0"):
        parsed = False
    else:
        try:
            parsed = int(value)
        except ValueError:
            parsed = value  # pass as string (for LogLevel names like "trace", "debug", etc.)

    r = bridge.call("debug.setConfig", key=key, value=parsed)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("debug_reset_config"))
def debug_reset_config(scope: str = "all") -> str:
    """Reset debug/logging settings to defaults.

    Args:
        scope: What to reset:
          "all" - reset everything
          "tlk" - reset timeline debug flags only
          "cfprefs" - reset CFPreferences debug flags only
          "log" - reset ProAppSupport log settings only
    """
    r = bridge.call("debug.resetConfig", scope=scope)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("debug_enable_preset"))
def debug_enable_preset(preset: str) -> str:
    """Enable a preset group of debug settings.

    Args:
        preset: One of:
          "timeline_visual" - Show lane indices, misaligned edges, render bar,
                              hidden gaps, invalid layouts, color-highlight changes
          "timeline_logging" - Log layer changes, parts, reload requests,
                               recycling, visible rect changes, segmentation stats
          "performance" - Enable TLK performance monitor, video decoder logging,
                          frame drop logging
          "render_debug" - Disable filmstrips/backgrounds/waveforms rendering,
                           enable GPU logging (isolates render issues)
          "verbose_logging" - Set ProAppSupport log level to trace, enable log UI,
                              thread info, and audio logging
          "all_off" - Disable all debug flags and reset to defaults
    """
    r = bridge.call("debug.enablePreset", preset=preset)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("debug_start_framerate_monitor"))
def debug_start_framerate_monitor(interval: float = 2.0) -> str:
    """Start FCP's built-in HMD framerate monitor.

    Logs FPS and frame timing statistics to the system log at regular intervals.
    View output in Console.app or via: log stream --process "Final Cut Pro"

    Reports: overall fps, average getFrame() time, min/max frame times in ms.

    Args:
        interval: Seconds between measurements (default 2.0).
    """
    r = bridge.call("debug.startFramerateMonitor", interval=interval)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("debug_stop_framerate_monitor"))
def debug_stop_framerate_monitor() -> str:
    """Stop the HMD framerate monitor."""
    r = bridge.call("debug.stopFramerateMonitor")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# -- Runtime metadata export (for reverse engineering / IDA Pro) --

@mcp.tool(annotations=_tool_annotations("dump_runtime_metadata"))
def dump_runtime_metadata(binary: str = "", classes_only: bool = False) -> str:
    """Bulk-export ObjC runtime metadata from a running FCP process for IDA Pro import.

    Returns loaded images (with ASLR slides and base addresses) and full class metadata
    including instance/class methods with IMP addresses, ivars with offsets, properties,
    protocols, and superchains.

    Args:
        binary: Optional filter — match binary/framework name (e.g. "Flexo", "TLKit")
        classes_only: If true, return just class names per image (fast overview)
    """
    params = {}
    if binary:
        params["binary"] = binary
    if classes_only:
        params["classesOnly"] = True
    r = bridge.call("debug.dumpRuntimeMetadata", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("list_loaded_images"))
def list_loaded_images(filter: str = "") -> str:
    """List all Mach-O images loaded in FCP's process with base addresses and ASLR slides.

    Use this to see which frameworks/dylibs are loaded and their address information
    needed for mapping runtime IMP addresses to static IDA addresses.

    Args:
        filter: Optional filter string to match image name/path
    """
    params = {}
    if filter:
        params["filter"] = filter
    r = bridge.call("debug.listLoadedImages", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_image_sections"))
def get_image_sections(binary: str) -> str:
    """Get ObjC section data for a loaded binary: selector refs, class refs, superclass refs.

    Returns the selectors referenced by this binary (which methods it calls),
    the classes it references, and superclass references. Essential for
    understanding cross-binary dependencies and building call graphs.

    Args:
        binary: Binary/framework name to inspect (e.g. "Flexo", "TLKit")
    """
    r = bridge.call("debug.getImageSections", {"binary": binary})
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_image_symbols"))
def get_image_symbols(binary: str, filter: str = "", demangle: bool = True) -> str:
    """Get exported symbols from a loaded binary's symbol table.

    Returns all exported defined symbols including C functions, ObjC class symbols,
    global variables, and Swift symbols (with automatic demangling).

    Args:
        binary: Binary/framework name to inspect
        filter: Optional filter to match symbol names
        demangle: Whether to demangle Swift symbols (default True)
    """
    params = {"binary": binary}
    if filter:
        params["filter"] = filter
    if not demangle:
        params["demangle"] = False
    r = bridge.call("debug.getImageSymbols", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("get_notification_names"))
def get_notification_names(binary: str = "") -> str:
    """Enumerate NSNotification name constants from exported symbols.

    Finds all exported symbols containing 'Notification' and resolves their
    actual NSString values. These are the notification names used in
    NSNotificationCenter postNotificationName: calls.

    Args:
        binary: Optional filter to a specific binary/framework
    """
    params = {}
    if binary:
        params["binary"] = binary
    r = bridge.call("debug.getNotificationNames", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Breakpoints
# ---------------------------------------------------------------------------
# True breakpoints that freeze FCP mid-execution. The JSON-RPC server
# stays alive on a background thread so you can inspect state while paused.

@mcp.tool(annotations=_tool_annotations("debug_breakpoint"))
def debug_breakpoint(action: str = "list", class_name: str = "", selector: str = "",
                     condition: str = "", hit_count: int = 0, one_shot: bool = False,
                     key_path: str = "", store_result: bool = False,
                     class_method: bool = False) -> str:
    """Set, manage, and interact with in-process breakpoints on FCP methods.

    True breakpoints that pause FCP execution, let you inspect state, then continue.
    FCP's UI freezes while paused (same as Xcode). The JSON-RPC server stays alive
    on a separate thread so you can inspect and continue.

    Args:
        action: One of:
            - "add": Set a breakpoint on className.selector
            - "remove": Remove a breakpoint
            - "removeAll": Remove all breakpoints (auto-resumes if paused)
            - "list": List all breakpoints and paused state
            - "enable": Re-enable a disabled breakpoint
            - "disable": Disable without removing
            - "continue": Resume paused execution
            - "step": Resume but auto-break on next call to same class
            - "inspect": Get current paused state (self, args, call stack)
            - "inspectSelf": Evaluate a keyPath on the paused self object
        class_name: ObjC class name (e.g. "FFAnchoredTimelineModule")
        selector: ObjC selector (e.g. "blade:")
        condition: Optional keyPath on self that must be truthy for bp to fire
        hit_count: Only fire after this many calls (skip earlier ones)
        one_shot: If true, auto-remove after first hit
        key_path: For inspectSelf — the property path to evaluate
        store_result: For inspectSelf — store the result as a handle
        class_method: If true, breakpoint a class method (+) instead of instance (-)

    When a breakpoint fires, a "breakpoint.hit" event is broadcast with:
    - selfClass, self description, selfHandle
    - firstArg (if present), firstArgHandle
    - callStack (up to 20 frames)
    - threadName, isMainThread

    While paused, use debug_eval(), call_method_with_args(), or inspectSelf
    to examine state before continuing.
    """
    params = {"action": action}
    if class_name:
        params["className"] = class_name
    if selector:
        params["selector"] = selector
    if condition:
        params["condition"] = condition
    if hit_count > 0:
        params["hitCount"] = hit_count
    if one_shot:
        params["oneShot"] = True
    if key_path:
        params["keyPath"] = key_path
    if store_result:
        params["storeResult"] = True
    if class_method:
        params["classMethod"] = True
    r = bridge.call("debug.breakpoint", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Method Tracing
# ---------------------------------------------------------------------------
# Non-blocking alternative to breakpoints. Swizzles methods to log calls
# without pausing. Good for understanding call patterns and frequencies.

@mcp.tool(annotations=_tool_annotations("debug_trace_method"))
def debug_trace_method(action: str = "list", class_name: str = "", selector: str = "",
                       log_stack: bool = False, log_args: bool = True,
                       limit: int = 50, class_method: bool = False) -> str:
    """Trace ObjC method calls without pausing execution.

    Swizzles the target method to log every call with timestamp, self, and
    optionally the call stack. Traces are stored in a circular buffer (500 entries)
    and broadcast to MCP clients in real-time.

    Use this when you want to observe call patterns without freezing FCP.
    Use debug_breakpoint() when you need to pause and inspect.

    Args:
        action: One of:
            - "add": Start tracing className.selector
            - "remove": Stop tracing a specific method
            - "removeAll": Stop all traces
            - "list": List active traces
            - "getLog": Read trace log entries
            - "clearLog": Clear the trace log buffer
        class_name: ObjC class name
        selector: ObjC selector
        log_stack: Include call stack in trace entries (slower but more info)
        log_args: Log argument info (default true)
        limit: For getLog — max entries to return
        class_method: Trace a class method (+) instead of instance (-)
    """
    params = {"action": action}
    if class_name:
        params["className"] = class_name
    if selector:
        params["selector"] = selector
    if log_stack:
        params["logStack"] = True
    if not log_args:
        params["logArgs"] = False
    if action == "getLog":
        params["limit"] = limit
    if class_method:
        params["classMethod"] = True
    r = bridge.call("debug.traceMethod", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Property Watching (KVO)
# ---------------------------------------------------------------------------
# Uses ObjC Key-Value Observing to fire events whenever a property changes.
# Replaces hardware watchpoints -- works on any KVO-compliant property.

@mcp.tool(annotations=_tool_annotations("debug_watch"))
def debug_watch(action: str = "list", handle: str = "", class_name: str = "",
                key_path: str = "", watch_key: str = "") -> str:
    """Watch ObjC property changes via KVO (Key-Value Observing).

    When a watched property changes, old/new values are broadcast to MCP clients.

    Args:
        action: One of:
            - "add": Start watching a property
            - "remove": Stop watching (requires watch_key)
            - "removeAll": Stop all watches
            - "list": List active watches
        handle: Object handle (e.g. "obj_1") to watch
        class_name: Class name (resolved to singleton if no handle)
        key_path: The property to watch (e.g. "mainWindow", "sequence.displayName")
        watch_key: For remove — the key returned when the watch was created
    """
    params = {"action": action}
    if handle:
        params["handle"] = handle
    if class_name:
        params["className"] = class_name
    if key_path:
        params["keyPath"] = key_path
    if watch_key:
        params["watchKey"] = watch_key
    r = bridge.call("debug.watch", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Crash Handler
# ---------------------------------------------------------------------------
# Catches NSExceptions and Unix signals before the process dies,
# so you get a stack trace instead of a silent crash.

@mcp.tool(annotations=_tool_annotations("debug_crash_handler"))
def debug_crash_handler(action: str = "install") -> str:
    """Install or query the in-process crash handler.

    Catches uncaught NSExceptions and Unix signals (SIGABRT, SIGSEGV, SIGBUS,
    SIGFPE, SIGILL) inside FCP. Captures full stack traces and broadcasts to
    MCP clients before the process terminates.

    Args:
        action: One of:
            - "install": Install exception + signal handlers (idempotent)
            - "status": Check if installed + crash count
            - "getLog": Read captured crash stack traces
            - "clearLog": Clear the crash log
    """
    r = bridge.call("debug.crashHandler", action=action)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Thread Inspection
# ---------------------------------------------------------------------------
# Lists all ~45 threads in FCP's process with CPU usage via Mach APIs.

@mcp.tool(annotations=_tool_annotations("debug_threads"))
def debug_threads(detailed: bool = False) -> str:
    """List all threads in FCP's process with CPU usage and state.

    Uses Mach kernel APIs for accurate thread counts and per-thread metrics.

    Args:
        detailed: If true, include per-thread CPU usage, run state, and
                  call stacks for the current and main threads.

    Returns thread count, operation queue info, and optionally per-thread:
    - cpuUsage (percentage 0-100)
    - userTime / systemTime (seconds)
    - runState (1=running, 2=stopped, 3=waiting)
    - suspended flag
    """
    r = bridge.call("debug.threads", detailed=detailed)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Expression Evaluation
# ---------------------------------------------------------------------------
# Like lldb's `po` command. Walks ObjC property chains at runtime.

@mcp.tool(annotations=_tool_annotations("debug_eval"))
def debug_eval(expression: str = "", chain: str = "", target: str = "",
               store_result: bool = False) -> str:
    """Evaluate ObjC property chains inside FCP's process.

    Two modes:
    1. Dot expression: "NSApp.delegate._targetLibrary.displayName"
    2. Chain array: ["delegate", "_targetLibrary", "displayName"]

    Each step tries respondsToSelector: first, then KVC valueForKey: as fallback.

    Args:
        expression: Dot-separated property chain (e.g. "NSApp.delegate.className")
                   Starting points: "NSApp", "obj_XXX" (handle), or any class name
        chain: Comma-separated chain of property/method names (alternative to expression)
               e.g. "delegate,_targetLibrary,displayName"
        target: Object handle to start the chain from (e.g. "obj_1"). If omitted,
                starts from NSApp for chain mode.
        store_result: Store the final result as a handle for further inspection

    Returns the result value, its class, and optionally a handle.
    """
    params = {}
    if expression:
        params["expression"] = expression
    if chain:
        params["chain"] = [s.strip() for s in chain.split(",")]
    if target:
        params["target"] = target
    if store_result:
        params["storeResult"] = True
    r = bridge.call("debug.eval", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Hot Plugin Loading
# ---------------------------------------------------------------------------
# dlopen/dlclose for live-patching FCP without restarting.

@mcp.tool(annotations=_tool_annotations("debug_load_plugin"))
def debug_load_plugin(action: str = "list", path: str = "") -> str:
    """Dynamically load or unload code in FCP's running process.

    Load compiled .dylib or .bundle files without restarting FCP.
    The dylib's __attribute__((constructor)) runs immediately on load.
    Use for hot-patching fixes or adding features at runtime.

    Args:
        action: One of:
            - "load": Load a dylib or bundle into FCP
            - "unload": Unload a previously loaded dylib
            - "list": List currently loaded plugins
        path: File path to the .dylib or .bundle to load/unload

    Workflow:
    1. Write patch code (ObjC with constructor function)
    2. Compile: clang -dynamiclib -framework Foundation -o /tmp/fix.dylib fix.m
    3. Load: debug_load_plugin(action="load", path="/tmp/fix.dylib")
    4. Test the change
    5. Unload: debug_load_plugin(action="unload", path="/tmp/fix.dylib")
    """
    params = {"action": action}
    if path:
        params["path"] = path
    r = bridge.call("debug.loadPlugin", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Notification Observation
# ---------------------------------------------------------------------------
# Subscribe to NSNotificationCenter events. FCP posts 337+ named
# notifications internally -- this lets you see them in real time.

@mcp.tool(annotations=_tool_annotations("debug_observe_notification"))
def debug_observe_notification(action: str = "list", name: str = "",
                               log_object: bool = False) -> str:
    """Subscribe to FCP's internal NSNotification events.

    Events are broadcast to MCP clients in real-time with notification name,
    object class, and userInfo dictionary.

    Args:
        action: One of:
            - "add": Start observing a notification
            - "remove": Stop observing (requires name)
            - "removeAll": Stop all observers
            - "list": List active observers
        name: Notification name (e.g. "FFEffectsChangedNotification").
              Use "*" to observe ALL notifications (high volume — use briefly).
        log_object: Include the notification's object description in events

    Common notifications:
    - FFEffectsChangedNotification: effect stack modified
    - FFEffectStackChangedNotification: effect added/removed
    - FFAssetMediaChangedNotification: media asset changes
    - FFBeatGridSettingsChangedNotification: beat grid toggled
    - FFQTMovieExporterFinishedNotification: export completes
    """
    params = {"action": action}
    if name:
        params["name"] = name
    if log_object:
        params["logObject"] = True
    r = bridge.call("debug.observeNotification", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Direct Timeline Actions (parameterized Flexo methods)
# ---------------------------------------------------------------------------
# Unlike timeline_action() which dispatches through the responder chain
# with no arguments, these call Flexo's action* methods directly with
# real parameters (rates, durations, flags, etc). More powerful but
# requires knowing which parameters each action needs.

@mcp.tool(annotations=_tool_annotations("direct_timeline_action"))
def direct_timeline_action(action: str = "", selector: str = "",
                           rate: float = 0, ripple: bool = False,
                           allow_variable_speed: bool = True,
                           to_zero: bool = False, from_zero: bool = False,
                           frames_to_jump: int = 0, speed: float = 0,
                           name: str = "", marker: str = "",
                           type_: str = "", completed: bool = False,
                           amount: float = 0, relative: bool = True,
                           fade_in: bool = True, duration: float = 0,
                           enabled: bool = True, effect_id: str = "",
                           keywords: str = "", language: str = "",
                           format_: str = "", multicam: bool = False,
                           as_split: bool = False, is_delta: bool = False,
                           replace_with_gap: bool = False,
                           on_edges: bool = True, on_left: bool = True,
                           add_title: bool = True,
                           interpolation: str = "",
                           store_result: bool = False) -> str:
    """Call Flexo's parameterized action methods directly on FFAnchoredTimelineModule.

    More powerful than timeline_action() because these accept real parameters
    (rates, durations, flags) instead of just dispatching through the responder chain.

    Args:
        action: The action name. Available actions:

            Retiming/Speed:
              retimeSetRate (rate, ripple, allow_variable_speed)
              retimeHoldPreset, retimeReverse, retimeBladeSpeedPreset
              retimeSpeedRamp (to_zero, from_zero)
              retimeInstantReplay (rate, allow_variable_speed, add_title)
              retimeJumpCut (frames_to_jump, allow_variable_speed)
              retimeRewind (speed, allow_variable_speed)
              retimeSetInterpolation (interpolation)
              insertFreezeFrame

            Markers:
              changeMarkerType (type_: "chapter"/"todo"/"note")
              changeMarkerName (name, marker handle)
              markMarkerCompleted (completed, marker handle)
              removeMarker (marker handle)

            Audio:
              changeAudioVolume (amount, relative)
              applyAudioFadesDirect (fade_in, duration)
              setAudioPlayEnable (enabled)
              setBackgroundMusic (enabled)
              detachAudioDirect, alignAudioToVideoDirect

            Trim/Edit:
              splitAtTime, trimDuration (is_delta)
              extendOverNextClip, joinThroughEdits (on_edges, on_left)
              removeEdits (replace_with_gap), insertGapDirect

            Clips:
              breakApartClipItems, createCompoundClipDirect (multicam)
              liftAnchoredEdits, renameDirect (name)
              deleteItemsInArray, moveClipsToTrash

            Keywords/Roles:
              addKeywords (keywords: comma-separated), removeKeywords
              setRole

            Effects:
              removeEffectByID (effect_id), invertEffectMasks, toggleEnabled

            Multicam:
              deleteMultiAngle, renameAngle (name), audioSyncMultiAngle

            Variants:
              addVariants, removeVariants, finalizeVariant

            Captions:
              duplicateCaptions (language, format_)

            Music:
              alignToMusicMarkers, alignClipsAtMusicMarkers (as_split)

            Project:
              newProject (name), newEvent (name), validateAndRepair

            Other:
              autoReframeDirect, addTransitionsDirect
              analyzeAndOptimize, resolveLaneConflicts, resolveLaneGaps
              nudgeAnchoredItems, nudgeSpineItems

        selector: Raw ObjC selector for fallback (e.g. "actionValidateAndRepair:validateMode:error:")
    """
    # Only include params that were explicitly set -- the bridge uses their
    # presence/absence to determine which ObjC selector variant to call
    params = {}
    if action:
        params["action"] = action
    if selector:
        params["selector"] = selector
    if rate != 0:
        params["rate"] = rate
    if ripple:
        params["ripple"] = True
    if not allow_variable_speed:
        params["allowVariableSpeed"] = False
    if to_zero:
        params["toZero"] = True
    if from_zero:
        params["fromZero"] = True
    if frames_to_jump > 0:
        params["framesToJump"] = frames_to_jump
    if speed != 0:
        params["speed"] = speed
    if name:
        params["name"] = name
    if marker:
        params["marker"] = marker
    if type_:
        params["type"] = type_
    if completed:
        params["completed"] = True
    if amount != 0:
        params["amount"] = amount
    if not relative:
        params["relative"] = False
    if not fade_in:
        params["fadeIn"] = False
    if duration != 0:
        params["duration"] = duration
    if not enabled:
        params["enabled"] = False
    if effect_id:
        params["effectID"] = effect_id
    if keywords:
        params["keywords"] = [k.strip() for k in keywords.split(",")]
    if language:
        params["language"] = language
    if format_:
        params["format"] = format_
    if multicam:
        params["multicam"] = True
    if as_split:
        params["asSplit"] = True
    if is_delta:
        params["isDelta"] = True
    if replace_with_gap:
        params["replaceWithGap"] = True
    if not on_edges:
        params["onEdges"] = False
    if not on_left:
        params["onLeft"] = False
    if not add_title:
        params["addTitle"] = False
    if interpolation:
        params["interpolation"] = interpolation
    r = bridge.call("timeline.directAction", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Additional tools: browser, pasteboard import, seek, stabilize, titles,
# transcript engine selection
# ---------------------------------------------------------------------------


@mcp.tool(annotations=_tool_annotations("browser_list_clips"))
def browser_list_clips(event: str = "") -> str:
    """List clips in the FCP browser (media library).

    Returns clips from the active library's events with name, duration,
    media type, and handle for further operations.

    Args:
        event: Optional event name to filter by
    """
    params = {}
    if event:
        params["event"] = event
    r = bridge.call("browser.listClips", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("browser_append_clip"))
def browser_append_clip(handle: str = "", index: int = -1, name: str = "") -> str:
    """Append a clip from the browser to the timeline.

    Resolve the clip by handle (from browser_list_clips), index, or name.

    Args:
        handle: Object handle of the clip (e.g. "obj_5")
        index: Index of the clip in the browser
        name: Name of the clip to find
    """
    params = {}
    if handle:
        params["handle"] = handle
    if index >= 0:
        params["index"] = index
    if name:
        params["name"] = name
    r = bridge.call("browser.appendClip", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("import_media"))
def import_media(paths: list[str] | None = None,
                 path: str = "",
                 event: str = "",
                 library: str = "",
                 manage_file_type: int = 0) -> str:
    """Import local media files into an event's browser — the same landing
    place dragging a file into FCP puts it.

    Wraps -[FFMediaEventProject newClipFromURL:manageFileType:] + addOwnedClipsObject:
    which is FCP's native drop-import path. Works with any file type FCP can
    read (QuickTime, MP4, MXF, and formats provided by installed Media Extensions).

    Args:
        paths: List of absolute paths to import
        path: Single absolute path (alternative to paths)
        event: Substring match for event name (case-insensitive). Empty = first event.
        library: Substring match for library display name. Empty = any library.
        manage_file_type: 0 = leave in place (default), 1 = copy into managed media.

    Returns imported clip handles plus any skipped paths with reasons.
    """
    all_paths: list[str] = []
    if paths:
        all_paths.extend(p for p in paths if p)
    if path:
        all_paths.append(path)
    if not all_paths:
        return "Error: provide `paths` (list) or `path` (single)"
    params: dict = {"paths": all_paths, "manageFileType": manage_file_type}
    if event:
        params["event"] = event
    if library:
        params["library"] = library
    r = bridge.call("media.importFile", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("paste_fcpxml"))
def paste_fcpxml(xml: str = "") -> str:
    """Import FCPXML content via the pasteboard (no file I/O, no dialogs).

    Puts FCPXML data on the system pasteboard and triggers FCP's internal
    paste-from-XML handler. Faster and cleaner than file-based import.

    Args:
        xml: FCPXML content string
    """
    params = {}
    if xml:
        params["xml"] = xml
    r = bridge.call("fcpxml.pasteImport", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("stabilize_subject"))
def stabilize_subject() -> str:
    """Stabilize the selected clip around a tracked subject.

    Uses the Vision framework to detect and track a subject at the current
    playhead position, then applies inverse position keyframes so the subject
    stays fixed on screen while the background moves.

    Requirements: a clip must be selected and the playhead should be on a frame
    where the subject is clearly visible.
    """
    r = bridge.call("stabilize.subject")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("insert_title"))
def insert_title(name: str = "", effect_id: str = "") -> str:
    """Insert a title or generator into the timeline.

    Resolves by display name or effect ID. If name is provided, searches
    all available title effects for a case-insensitive match.

    Args:
        name: Display name of the title (e.g. "Basic Title", "Lower Third")
        effect_id: Direct effect ID (e.g. "FFBasicTitleEffect")
    """
    params = {}
    if name:
        params["name"] = name
    if effect_id:
        params["effectID"] = effect_id
    r = bridge.call("titles.insert", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_transcript_engine"))
def set_transcript_engine(engine: str) -> str:
    """Set the speech recognition engine for transcript panel.

    Args:
        engine: One of:
            - "fcpNative": FCP's built-in AASpeechAnalyzer
            - "appleSpeech": Apple's SFSpeechRecognizer (slower, network-capable)
    """
    r = bridge.call("transcript.setEngine", engine=engine)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Social Media Captions
# ============================================================
# Word-by-word highlighted, animated caption titles overlaid
# on the timeline as a connected storyline. Uses the Parakeet
# transcript engine for word timing, then generates styled
# FCPXML title elements and imports via pasteboard.


@mcp.tool(annotations=_tool_annotations("open_captions"))
def open_captions(file_url: str = "", style: str = "") -> str:
    """Open the social captions panel and start transcribing the timeline.

    Transcribes timeline audio using Parakeet (word-level timing), then lets
    you choose a visual style and generate social-media-style captions
    (word-by-word highlighted, animated) as FCPXML title clips.

    Args:
        file_url: Optional path to a specific media file to transcribe.
                  If empty, transcribes all clips on the current timeline.
        style: Optional preset ID to apply (e.g. "bold_pop", "neon_glow").
               Use get_caption_styles() to see all available presets.

    Transcription is async — use get_caption_state() to check progress.
    """
    params = {}
    if file_url:
        params["fileURL"] = file_url
    if style:
        params["style"] = style
    r = bridge.call("captions.open", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("close_captions"))
def close_captions() -> str:
    """Close the social captions panel."""
    r = bridge.call("captions.close")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Captions panel closed."


@mcp.tool(annotations=_tool_annotations("get_caption_state"))
def get_caption_state() -> str:
    """Get the current caption panel state.

    Returns status, word count, segment count, current style, and segment list.
    Use after open_captions() to check transcription progress.
    """
    r = bridge.call("captions.getState")
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Status: {r.get('status', 'unknown')}"]
    lines.append(f"Words: {r.get('wordCount', 0)}")
    lines.append(f"Segments: {r.get('segmentCount', 0)}")

    if r.get('style'):
        s = r['style']
        lines.append(f"\nStyle: {s.get('name', 'Custom')}")
        lines.append(f"  Font: {s.get('font', '?')} {s.get('fontSize', '?')}pt")
        lines.append(f"  Position: {s.get('position', '?')}")
        lines.append(f"  Animation: {s.get('animation', 'none')}")
        lines.append(f"  Word highlight: {s.get('wordByWordHighlight', False)}")

    if r.get('segments'):
        lines.append(f"\nSegments ({len(r['segments'])}):")
        for seg in r['segments'][:20]:
            lines.append(f"  [{seg['index']:3d}] {seg['startTime']:.2f}s - "
                         f"{seg['endTime']:.2f}s \"{seg['text']}\"")
        if len(r['segments']) > 20:
            lines.append(f"  ... and {len(r['segments']) - 20} more")

    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("get_caption_styles"))
def get_caption_styles() -> str:
    """List all available caption style presets.

    Returns preset IDs and their visual characteristics (font, colors, animation).
    Use set_caption_style() or generate_captions() with a preset ID to apply one.
    """
    r = bridge.call("captions.getStyles")
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Available caption styles ({r.get('count', 0)}):"]
    for s in r.get('styles', []):
        lines.append(f"\n  {s['presetID']}: \"{s['name']}\"")
        lines.append(f"    Font: {s.get('font', '?')} {s.get('fontSize', '?')}pt")
        hl = s.get('highlightColor', 'none')
        lines.append(f"    Text: {s.get('textColor', '?')}  Highlight: {hl}")
        lines.append(f"    Animation: {s.get('animation', 'none')}  Position: {s.get('position', 'bottom')}")
        lines.append(f"    Caps: {s.get('allCaps', False)}  Word highlight: {s.get('wordByWordHighlight', True)}")
    return "\n".join(lines)


@mcp.tool(annotations=_tool_annotations("set_caption_style"))
def set_caption_style(preset_id: str = "", font: str = "", font_size: float = 0,
                      text_color: str = "", highlight_color: str = "",
                      outline_color: str = "", outline_width: float = -1,
                      position: str = "", animation: str = "",
                      word_highlight: bool = True, all_caps: bool = False) -> str:
    """Set the caption style, either from a preset or with custom values.

    Args:
        preset_id: Preset name (e.g. "bold_pop", "neon_glow", "clean_minimal",
                   "karaoke", "social_bold"). Use get_caption_styles() for full list.
        font: Font family name (e.g. "Futura-Bold", "Impact", "Avenir-Heavy")
        font_size: Size in points (20-120)
        text_color: RGBA as "R G B A" (0-1 floats), e.g. "1 1 1 1" for white
        highlight_color: RGBA for active word highlight
        outline_color: RGBA for text outline/stroke
        outline_width: Stroke width (0-6)
        position: "bottom", "center", "top"
        animation: "none", "fade", "pop", "slide_up", "typewriter", "bounce"
        word_highlight: Enable word-by-word karaoke highlighting (default True)
        all_caps: Convert text to uppercase

    If preset_id is given, it's used as the base and other params override it.
    """
    params = {}
    if preset_id:
        params["presetID"] = preset_id
    if font:
        params["font"] = font
    if font_size > 0:
        params["fontSize"] = font_size
    if text_color:
        params["textColor"] = text_color
    if highlight_color:
        params["highlightColor"] = highlight_color
    if outline_color:
        params["outlineColor"] = outline_color
    if outline_width >= 0:
        params["outlineWidth"] = outline_width
    if position:
        params["position"] = position
    if animation:
        params["animation"] = animation
    params["wordByWordHighlight"] = word_highlight
    params["allCaps"] = all_caps

    r = bridge.call("captions.setStyle", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_caption_grouping"))
def set_caption_grouping(mode: str = "social", max_words: int = 3,
                         max_chars: int = 20, max_seconds: float = 3.0) -> str:
    """Configure how words are grouped into caption segments.

    Args:
        mode: "social" (2-3 words, 0.5s silence break — best for TikTok/Reels),
              "words" (by word count), "sentence" (by punctuation),
              "time" (by duration), "chars" (by character count)
        max_words: Max words per segment (when mode="words", default 3)
        max_chars: Max characters per segment (when mode="chars", default 20)
        max_seconds: Max duration per segment (when mode="time", default 3.0)
    """
    r = bridge.call("captions.setGrouping",
                    mode=mode, maxWords=max_words,
                    maxChars=max_chars, maxSeconds=max_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("generate_captions"))
def generate_captions(style: str = "", position: str = "center",
                      animation: str = "pop", word_highlight: bool = True,
                      max_words: int = 3, all_caps: bool = True) -> str:
    """Generate social-media-style captions and add them to the USER's timeline.

    One-shot tool: uses the current transcription (or existing words),
    applies the style, generates FCPXML title clips, imports them into a
    temp project, then copies and pastes them as a connected storyline
    onto the user's actual timeline. The temp project is deleted after.

    Position offset (bottom/center/top) is applied via ObjC transform
    after paste, not via FCPXML adjust-transform (which breaks with
    Motion templates).

    After insertion, the pipeline self-verifies by inspecting the first
    title's text channel — returns verified text, font size, and font
    family in the response.

    Requires words to be loaded first via open_captions() or set_caption_words().

    Args:
        style: Preset ID (e.g. "bold_pop", "social_bold"). Empty = current style.
        position: "bottom", "center", "top"
        animation: "none", "fade", "pop", "slide_up", "typewriter", "bounce"
        word_highlight: Word-by-word karaoke highlighting (default True)
        max_words: Max words per caption segment (default 3)
        all_caps: Convert text to uppercase

    Returns the number of caption clips generated, import status,
    and self-verification results (text, fontSize, fontFamily).
    """
    params = {}
    if style:
        params["style"] = style
    params["position"] = position
    params["animation"] = animation
    params["wordByWordHighlight"] = word_highlight
    params["maxWords"] = max_words
    params["allCaps"] = all_caps

    r = bridge.call("captions.generate", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("export_captions_srt"))
def export_captions_srt(path: str) -> str:
    """Export the current captions as an SRT subtitle file.

    Args:
        path: Output file path (e.g. "/Users/you/Desktop/captions.srt")

    Requires captions to have been transcribed first.
    """
    r = bridge.call("captions.exportSRT", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("export_captions_txt"))
def export_captions_txt(path: str) -> str:
    """Export the current captions as plain text.

    Args:
        path: Output file path (e.g. "/Users/you/Desktop/captions.txt")
    """
    r = bridge.call("captions.exportTXT", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("set_caption_words"))
def set_caption_words(words: str) -> str:
    """Manually set caption words with timing (bypasses transcription).

    Args:
        words: JSON array of word objects, each with:
            {"text": "hello", "startTime": 1.5, "duration": 0.3}

    Use this when you already have word-level timing (e.g. from an SRT file
    or external transcription service).

    Example:
        set_caption_words('[
            {"text": "Hello", "startTime": 0.5, "duration": 0.3},
            {"text": "world", "startTime": 0.9, "duration": 0.4}
        ]')
    """
    try:
        word_list = json.loads(words)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    r = bridge.call("captions.setWords", words=word_list)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("generate_native_captions"))
def generate_native_captions(grouping: str = "word", language: str = "en",
                              max_words: int = 1, max_seconds: float = 3.0,
                              format: str = "ITT") -> str:
    """Generate native FCP captions (FFAnchoredCaption) with word-level timing.

    Unlike generate_captions() which creates styled Motion title clips for
    social media, this creates FCP's native caption/subtitle objects that
    appear in the dedicated caption lane. These are real captions — editable
    in FCP's caption editor and exportable as ITT/SRT/SCC files.

    The key feature: words appear one at a time (one caption per word),
    using precise word-level timing from Parakeet transcription.

    Requires words to be loaded first via open_captions() or set_caption_words().

    Args:
        grouping: How to group words into captions.
                  "word" - one caption per word (default, words appear one at a time)
                  "phrase" or "sentence" - one caption per sentence
                  "group:N" - N words per caption (e.g. "group:3")
                  "time:S" - max S seconds per caption (e.g. "time:2.0")
                  "social" - 2-3 words, break on pauses (TikTok/Reels style)
        language: Language identifier (e.g. "en", "en-US", "fr")
        max_words: Override max words per caption (when grouping="word" or "group:N")
        max_seconds: Override max duration per caption (when grouping="time:S")
        format: Caption format - "ITT" (default), "SRT", or "CEA608"

    Returns the number of native captions created and their placement status.
    """
    params = {
        "grouping": grouping,
        "language": language,
        "maxWords": max_words,
        "maxSeconds": max_seconds,
        "format": format,
    }
    r = bridge.call("nativeCaptions.generate", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("verify_native_captions"))
def verify_native_captions() -> str:
    """Verify native captions on the current timeline.

    Walks the timeline's caption lane and reports all FFAnchoredCaption
    objects found — their text, display names, and count. Use after
    generate_native_captions() to confirm captions were placed correctly.
    """
    r = bridge.call("nativeCaptions.verify")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ── Lua Scripting ────────────────────────────────────────────────────────────


@mcp.tool(annotations=_tool_annotations("lua_execute"))
def lua_execute(code: str) -> str:
    """Execute Lua code in SpliceKit's embedded Lua 5.4 VM running inside FCP.

    The VM is persistent — variables and state survive between calls.
    Use the `sk` module for FCP operations:
      sk.blade(), sk.clips(), sk.seek(5.0), sk.rpc("method", {params}), etc.

    Returns output (from print()), result (last expression value), and any error.

    Examples:
      lua_execute("sk.blade()")
      lua_execute("local clips = sk.clips(); return #clips")
      lua_execute("for i=1,5 do sk.next_frame() end")
      lua_execute("x = 42")  -- persists: lua_execute("return x") → 42
    """
    r = bridge.call("lua.execute", code=code)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@mcp.tool(annotations=_tool_annotations("lua_execute_file"))
def lua_execute_file(path: str) -> str:
    """Execute a Lua script file in SpliceKit's VM.

    Path can be absolute or relative to ~/Library/Application Support/SpliceKit/lua/.

    Examples:
      lua_execute_file("examples/blade_every_n_seconds.lua")
      lua_execute_file("/tmp/my_script.lua")
    """
    script = Path(path).expanduser()
    if script.name.casefold() == "audio_ducking.lua":
        if not script.is_absolute():
            script = Path.home() / "Library/Application Support/SpliceKit/lua" / script
        try:
            source = script.read_text(encoding="utf-8")
        except (UnicodeError, OSError) as exc:
            return f"Error: cannot check the installed ducking example: {exc}"
        if "pt.volume" in source and "inspector.set" in source and "DUCK_AMOUNT" in source:
            return ("Error: this legacy ducking script can mute the whole clip. "
                    "Use examples/audio_ducking_4_1.lua with lib/skducking_4_1.lua instead.")
    r = bridge.call("lua.executeFile", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@mcp.tool(annotations=_tool_annotations("lua_reset"))
def lua_reset() -> str:
    """Reset the Lua VM. All state (variables, loaded modules) is cleared and the sk module is re-registered."""
    r = bridge.call("lua.reset")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Lua VM reset"


@mcp.tool(annotations=_tool_annotations("lua_watch"))
def lua_watch(action: str = "list", path: str = "") -> str:
    """Manage Lua file watching for live coding.

    Actions:
      list   — show watched directories
      add    — watch a directory (files in auto/ subdirs execute on save)
      remove — stop watching a directory

    The default watched directory is ~/Library/Application Support/SpliceKit/lua/.
    Save .lua files to the auto/ subdirectory and they execute automatically on every save.
    """
    r = bridge.call("lua.watch", action=action, path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("lua_state"))
def lua_state() -> str:
    """Get Lua VM state: memory usage, user-defined globals, watched paths, scripts directory."""
    r = bridge.call("lua.getState")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Plugin System
# ============================================================
# Plugins can register JSON-RPC methods that become available as
# MCP tools automatically. The plugin.listMethods endpoint returns
# all registered plugin methods with metadata.


@mcp.tool(annotations=_tool_annotations("plugin_list"))
def plugin_list() -> str:
    """List all loaded SpliceKit plugins with their manifests."""
    return _call_or_error("plugin.list")


@mcp.tool(annotations=_tool_annotations("plugin_list_methods"))
def plugin_list_methods() -> str:
    """List all registered plugin methods with descriptions and parameter schemas."""
    return _call_or_error("plugin.listMethods")


def _register_plugin_tools():
    """Query SpliceKit for registered plugin methods and create MCP tools dynamically.

    Called at server startup. If FCP isn't running yet, this silently skips —
    plugin methods can still be called through the raw_call tool. Use
    reload_plugin_tools() to refresh after FCP launches or plugins change.
    """
    try:
        r = bridge.call("plugin.listMethods")
        if _err(r) or "methods" not in r:
            return 0
        count = 0
        for m in r["methods"]:
            method_name = m.get("name")
            if not method_name:
                continue

            # Build a safe tool name: com.example.plugin.greet -> com_example_plugin_greet
            tool_name = "plugin_" + method_name.replace(".", "_")
            description = m.get("description", f"Plugin method: {method_name}")
            plugin_name = m.get("pluginId", "")
            short_name = m.get("shortName", method_name)
            read_only = m.get("readOnly", False)

            # Create a closure that captures the method name
            def make_handler(mn):
                def handler(params: str = "{}") -> str:
                    try:
                        p = json.loads(params)
                    except json.JSONDecodeError as e:
                        return f"Invalid JSON params: {e}"
                    if not isinstance(p, dict):
                        return "Error: params must be a JSON object"
                    r = bridge.call(mn, p)
                    if _err(r):
                        return f"Error: {r.get('error', r)}"
                    return _fmt(r)
                handler.__name__ = tool_name
                handler.__doc__ = description
                return handler

            annotations = dict(READ_ONLY if read_only else LOCAL_WRITE)
            title = f"{plugin_name}: {short_name}" if plugin_name else short_name
            annotations["title"] = title
            mcp.tool(annotations=annotations)(make_handler(method_name))
            count += 1
        return count
    except Exception:
        return 0  # FCP not running yet — no plugin tools to register


@mcp.tool(annotations=_tool_annotations("reload_plugin_tools"))
def reload_plugin_tools() -> str:
    """Reload plugin tools from SpliceKit.

    Call this after FCP launches or after installing new plugins to make their
    methods available as MCP tools. Note: tools registered in a previous call
    remain available — this adds any newly registered plugin methods.
    """
    count = _register_plugin_tools()
    return json.dumps({"registered": count, "status": "ok"})


# ============================================================
# MCP Resources
# ============================================================
# Read-only contextual data that models can pre-load before
# acting. Cheaper than tool calls — no side effects, cacheable.


@mcp.resource("splicekit://project/info",
              name="Project Info",
              description="Current project name, library, event, timeline state, version, and library status",
              mime_type="application/json")
def resource_project_info() -> str:
    """Return project-level context: what's loaded, library name, version, library status."""
    r = bridge.call("system.version")
    version_info = r if not _err(r) else {}

    r2 = bridge.call("timeline.getState")
    timeline_state = r2 if not _err(r2) else {}

    r3 = bridge.call("playback.getPosition")
    playhead = r3 if not _err(r3) else {}

    r4 = bridge.call("system.callMethodWithArgs", target="FFLibraryDocument",
                      selector="copyActiveLibraries", args=[], classMethod=True, returnHandle=True)
    libraries = r4 if not _err(r4) else {}

    r5 = bridge.call("system.callMethod", className="FFLibraryDocument",
                      selector="isAnyLibraryUpdating", classMethod=True)
    updating = r5 if not _err(r5) else {}

    return json.dumps({
        "splicekit": version_info,
        "timeline": timeline_state,
        "playhead": playhead,
        "libraries": libraries,
        "isLibraryUpdating": updating,
    }, indent=2, default=str)


@mcp.resource("splicekit://timeline/clips",
              name="Timeline Clips",
              description="All clips on the active timeline with handles, durations, types, and track positions",
              mime_type="application/json")
def resource_timeline_clips() -> str:
    """Return the full clip list for the active timeline."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@mcp.resource("splicekit://timeline/markers",
              name="Timeline Markers",
              description="All markers in the active timeline with type, position, name, and notes",
              mime_type="application/json")
def resource_timeline_markers() -> str:
    """Return all markers from the active timeline."""
    r = bridge.call("timeline.getState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    markers = r.get("markers", [])
    return json.dumps({"markers": markers, "count": len(markers)}, indent=2, default=str)


@mcp.resource("splicekit://effects/available",
              name="Available Effects",
              description="All installed video effects, generators, titles, and audio effects",
              mime_type="application/json")
def resource_available_effects() -> str:
    """Return all available effects from FCP."""
    r = bridge.call("effects.listAvailable", type="all")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@mcp.resource("splicekit://transitions/available",
              name="Available Transitions",
              description="All installed video transitions with names, effect IDs, and categories",
              mime_type="application/json")
def resource_available_transitions() -> str:
    """Return all available transitions from FCP."""
    r = bridge.call("transitions.list")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@mcp.resource("splicekit://timeline/selected-clips",
              name="Selected Clips",
              description="Currently selected clips in the timeline with handles, durations, and properties",
              mime_type="application/json")
def resource_selected_clips() -> str:
    """Return only the currently selected clips."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    items = [i for i in r.get("items", []) if i.get("selected")]
    return json.dumps({"selectedCount": len(items), "items": items}, indent=2, default=str)


@mcp.resource("splicekit://timeline/analysis",
              name="Timeline Analysis",
              description="Timeline statistics: clip count, duration, pacing, potential issues (flash frames, long clips)",
              mime_type="application/json")
def resource_timeline_analysis() -> str:
    """Return timeline analysis: pacing stats, potential issues, structure."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})

    items = r.get("items", [])
    total_dur = r.get("duration", {}).get("seconds", 0)
    playhead = r.get("playheadTime", {}).get("seconds", 0)

    clips = [i for i in items if "Transition" not in i.get("class", "")]
    transitions = [i for i in items if "Transition" in i.get("class", "")]
    durations = [i.get("duration", {}).get("seconds", 0) for i in clips]

    short_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) < 0.5]
    long_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) > 30]

    avg_dur = sum(durations) / len(durations) if durations else 0
    min_dur = min(durations) if durations else 0
    max_dur = max(durations) if durations else 0

    pacing = "unknown"
    if len(durations) >= 4:
        q = len(durations) // 4
        q1_avg = sum(durations[:q]) / q if q else 0
        q4_avg = sum(durations[-q:]) / q if q else 0
        if q4_avg < q1_avg * 0.7:
            pacing = "accelerating"
        elif q4_avg > q1_avg * 1.3:
            pacing = "decelerating"
        else:
            pacing = "steady"

    issues = []
    if short_clips:
        issues.append(f"{len(short_clips)} flash frames (< 0.5s)")
    if long_clips:
        issues.append(f"{len(long_clips)} long clips (> 30s)")

    return json.dumps({
        "sequenceName": r.get("sequenceName", "?"),
        "durationSeconds": round(total_dur, 2),
        "playheadSeconds": round(playhead, 2),
        "clipCount": len(clips),
        "transitionCount": len(transitions),
        "avgClipDuration": round(avg_dur, 2),
        "minClipDuration": round(min_dur, 2),
        "maxClipDuration": round(max_dur, 2),
        "pacing": pacing,
        "issues": issues,
    }, indent=2, default=str)


@mcp.resource("splicekit://clips/applied-effects",
              name="Applied Effects",
              description="Effects currently applied to the selected clip, with names, IDs, and handles",
              mime_type="application/json")
def resource_applied_effects() -> str:
    """Return effects applied to the current/selected clip."""
    r = bridge.call("effects.getClipEffects")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@mcp.resource("splicekit://browser/clips",
              name="Browser Clips",
              description="Clips available in the FCP browser/media library with names, durations, and handles",
              mime_type="application/json")
def resource_browser_clips() -> str:
    """Return clips from the active library's browser."""
    r = bridge.call("browser.listClips")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@mcp.resource("splicekit://config/instructions",
              name="Editing Instructions",
              description="Operating rules, workflow guidance, and best practices for AI-driven FCP editing",
              mime_type="text/markdown")
def resource_instructions() -> str:
    """Workflow guidance and operating rules for models using SpliceKit.

    This teaches the model how to use SpliceKit properly regardless of
    whether AGENTS.md is in context.
    """
    return """# SpliceKit Operating Instructions

## Golden Rules
1. **NEVER use keyboard simulation or AppleScript.** All actions go through direct ObjC calls via the bridge.
2. **Discover before editing.** Call get_timeline_clips() or read splicekit://timeline/clips before making changes.
3. **Select before acting.** Color correction, effects, retiming, and titles require a clip to be selected first.
4. **Verify after editing.** Use verify_action(), capture_timeline(), or capture_viewer() to confirm results.
5. **Prefer non-destructive workflows.** Use undo via timeline_action("undo") if something goes wrong.

## Standard Workflow
1. bridge_status() — verify FCP is connected
2. open_project("Name") — load a project
3. get_timeline_clips() — see timeline contents
4. Position playhead → select clip → apply action
5. verify_action() — confirm the edit took effect
6. capture_timeline() / capture_viewer() — visual verification

## Selection Pattern
```
playback_action("goToStart")
timeline_action("selectClipAtPlayhead")   # select primary storyline clip
timeline_action("addColorBoard")          # now apply effect/correction
```

For connected clips (B-roll, titles): use select_clip_in_lane(lane=1) for above, lane=-1 for below.

## Playhead Positioning
- 1 frame = ~0.042s at 24fps, ~0.033s at 30fps
- Use seekToTime(seconds) for precise positioning
- Use batch_timeline_actions() for multi-step navigation + edit sequences
- Avoid frame-stepping loops when seekToTime exists

## Batch Operations
Use batch_timeline_actions() for multi-step sequences rather than individual tool calls.
Use apply_transition_to_all_clips() to add transitions at every edit point at once.
Use blade_at_times() to cut at multiple timecodes in one call.
Use add_markers_at_times() to place markers at multiple positions.

## FCPXML for Complex Edits
For creating entire projects with precise timing, gaps, titles, and markers:
```
xml = generate_fcpxml(items='[{"type":"gap","duration":5},{"type":"title","text":"Hello","duration":3}]')
import_fcpxml(xml, internal=True)
```

## Timeline Data Model
FCP uses a spine model: sequence → primaryObject (collection) → items.
Items are FFAnchoredMediaComponent (clips), FFAnchoredTransition, etc.
get_timeline_clips() returns handles for each item — use handles in subsequent calls.

## Error Recovery
- timeline_action("undo") to reverse the last edit
- manage_handles(action="release_all") to clean up leaked object handles
- bridge_status() to check if the connection is still alive
"""


# ============================================================
# MCP Prompts
# ============================================================
# Workflow templates for common editing scenarios. Each prompt
# provides role context, step-by-step guidance, and attaches
# the instructions resource for operating rules.


@mcp.prompt(name="edit_podcast",
            description="Multi-participant podcast editing: silence removal, leveling, chapter markers")
def prompt_edit_podcast(episode_name: str = "", participants: str = "") -> str:
    """Guide for editing a podcast episode in FCP."""
    return f"""You are an expert podcast editor working in Final Cut Pro via SpliceKit.

Task: Edit the podcast episode{f' "{episode_name}"' if episode_name else ''}{f' with participants: {participants}' if participants else ''}.

## Workflow
1. **Setup**: Open the project and review the timeline with get_timeline_clips()
2. **Silence removal**: Use detect_scene_changes() to find dead air, then blade_at_times() to cut silent sections
3. **Audio leveling**: Check levels across participants — use timeline_action("adjustVolumeUp/Down") to balance
4. **Cleanup**: Remove filler words, long pauses, and false starts by selecting and deleting clips
5. **Chapter markers**: Add chapter markers at topic transitions using timeline_action("addChapterMarker")
6. **Transitions**: Add cross dissolves between segments with apply_transition_to_all_clips() or individual apply_transition()
7. **Export**: Use generate_fcpxml() to export, or share_project() for direct export

## Tips
- Use capture_timeline() frequently to verify your edits visually
- Use batch_timeline_actions() for efficient multi-step editing
- Silence detection threshold can be tuned with set_silence_threshold()
"""


@mcp.prompt(name="edit_music_video",
            description="Beat-synced music video editing with scene detection and montage assembly")
def prompt_edit_music_video(song_name: str = "", style: str = "bar") -> str:
    """Guide for editing a music video synced to beats."""
    return f"""You are an expert music video editor working in Final Cut Pro via SpliceKit.

Task: Edit a music video{f' for "{song_name}"' if song_name else ''} with cuts synced to the music.

## Workflow
1. **Analyze music**: Use detect_beats() to find beat positions, then analyze_song_structure() for sections
2. **Score clips**: Use montage_analyze_clips() to rank available footage
3. **Plan the edit**: Use montage_plan_edit() with style="{style}" to map clips to musical segments
4. **Assemble**: Use montage_assemble() to build the timeline, or montage_auto() for one-shot creation
5. **Refine**: Review with capture_viewer(), adjust individual clips, add effects
6. **Transitions**: Add transitions at cut points — apply_transition_to_all_clips() for uniform look, or individual apply_transition() for variety
7. **Color**: Select clips and apply color correction with timeline_action("addColorBoard") or timeline_action("addColorCurves")

## Beat Sync Tips
- "beat" style cuts on every beat (fast, energetic)
- "bar" style cuts on every measure (balanced, standard)
- "section" style cuts on verse/chorus boundaries (cinematic, slower)
- Use blade_at_times() to manually cut at specific beat positions
"""


@mcp.prompt(name="social_media_reformat",
            description="Reformat a timeline for social media: aspect ratio, captions, pacing")
def prompt_social_media(platform: str = "instagram", source_project: str = "") -> str:
    """Guide for reformatting content for social media platforms."""
    specs = {
        "instagram": {"aspect": "9:16 (1080x1920)", "duration": "15-60s", "captions": True},
        "tiktok": {"aspect": "9:16 (1080x1920)", "duration": "15-60s", "captions": True},
        "youtube_shorts": {"aspect": "9:16 (1080x1920)", "duration": "up to 60s", "captions": True},
        "youtube": {"aspect": "16:9 (1920x1080)", "duration": "any", "captions": True},
        "twitter": {"aspect": "16:9 or 1:1", "duration": "up to 2:20", "captions": True},
    }
    spec = specs.get(platform, specs["instagram"])

    return f"""You are a social media content editor working in Final Cut Pro via SpliceKit.

Task: Reformat{f' "{source_project}"' if source_project else ' the current project'} for {platform}.

## Target Specs
- Aspect ratio: {spec['aspect']}
- Duration: {spec['duration']}
- Captions: {'Required for accessibility' if spec['captions'] else 'Optional'}

## Workflow
1. **Review source**: get_timeline_clips() to understand the current edit
2. **Trim for length**: Identify the strongest {spec['duration']} segment — blade and remove excess
3. **Add captions**: Use open_transcript() to transcribe, then generate_captions() for subtitles
4. **Style captions**: Use set_caption_style() and set_caption_grouping() for platform-appropriate look
5. **Pacing**: Tighten cuts — social content needs faster pacing than long-form
6. **Visual polish**: Add effects, color correction, titles as needed
7. **Export**: share_project() or generate FCPXML

## Social Media Tips
- Front-load the hook in the first 3 seconds
- Captions are essential — most viewers watch without sound
- Use generate_social_captions() for word-by-word highlighting style
- Keep text and key visuals in the center safe zone for 9:16
"""


@mcp.prompt(name="color_grade",
            description="Color grading workflow: correction, look development, consistency")
def prompt_color_grade(look: str = "", mood: str = "") -> str:
    """Guide for color grading a project in FCP."""
    return f"""You are a professional colorist working in Final Cut Pro via SpliceKit.

Task: Color grade the current project{f' with a {look} look' if look else ''}{f' for a {mood} mood' if mood else ''}.

## Workflow
1. **Review**: get_timeline_clips() and capture_viewer() to assess current color state
2. **Primary correction** (per clip):
   - Select clip: timeline_action("selectClipAtPlayhead")
   - Add Color Board: timeline_action("addColorBoard") for basic lift/gamma/gain
   - Or Color Wheels: timeline_action("addColorWheels") for more control
   - Or Color Curves: timeline_action("addColorCurves") for precise curve adjustments
3. **Look development**: Use timeline_action("addHueSaturation") for selective color shifts
4. **Consistency**: Apply the same correction across similar clips using copy/paste attributes
5. **Verify**: capture_viewer() after each correction to check the result

## Color Tools Available
- addColorBoard — basic 3-way (global, shadows, midtones, highlights)
- addColorWheels — lift/gamma/gain wheels
- addColorCurves — RGB curves
- addColorAdjustment — exposure, saturation, black point
- addHueSaturation — selective hue shifts
- addEnhanceLightAndColor — FCP's auto enhancement
- balanceColor — automatic white balance
- matchColor — match color between clips

## Tips
- Always correct exposure/white balance first, then add creative looks
- Use capture_viewer() frequently to compare before/after
- Work clip-by-clip for narrative, or batch for documentary/event
"""


@mcp.prompt(name="rough_cut_assembly",
            description="Assemble a rough cut from clips: import, arrange, basic transitions")
def prompt_rough_cut(project_name: str = "", clip_folder: str = "") -> str:
    """Guide for assembling a rough cut from raw footage."""
    return f"""You are an assistant editor assembling a rough cut in Final Cut Pro via SpliceKit.

Task: Build a rough cut{f' for "{project_name}"' if project_name else ''}{f' from clips in {clip_folder}' if clip_folder else ''}.

## Workflow
1. **Review footage**: get_timeline_clips() to see what's in the timeline, or montage_analyze_clips() to score available clips
2. **Arrange clips**: Use the montage tools for automated assembly, or manually:
   - Position playhead where you want to place each clip
   - Use FCPXML for precise placement: generate_fcpxml() + import_fcpxml()
3. **Rough ordering**: Get the story structure right before fine-tuning
4. **Basic transitions**: apply_transition_to_all_clips() for uniform cross dissolves, or apply_transition() at specific cuts
5. **Timing**: Adjust clip durations, add gaps for pacing
6. **Review**: capture_timeline() for layout overview, capture_viewer() for content check

## Assembly Tips
- Start with the strongest clips, fill in secondary footage later
- Don't worry about perfect timing in a rough cut — focus on story order
- Use markers (timeline_action("addMarker")) to flag sections needing attention
- Use todo markers (timeline_action("addTodoMarker")) for notes on missing content
"""


@mcp.prompt(name="caption_workflow",
            description="Full captioning pipeline: transcribe, generate, style, and export captions")
def prompt_caption_workflow(language: str = "en", export_format: str = "srt") -> str:
    """Guide for the complete captioning workflow."""
    return f"""You are a captioning specialist working in Final Cut Pro via SpliceKit.

Task: Create captions for the current timeline in {language}, export as {export_format.upper()}.

## Workflow
1. **Transcribe**: open_transcript() to start the Parakeet speech-to-text engine
2. **Review transcript**: get_transcript() to read the text, search_transcript() to find specific words
3. **Clean up**: Use expected_revision from the reviewed transcript or search for every word or silence edit. Read again after each edit.
4. **Remove silence**: delete_transcript_silences() to clean dead air (tune with set_silence_threshold())
5. **Generate captions**: generate_captions() to create subtitle track from transcript
6. **Style**: set_caption_style() for font, size, position; set_caption_grouping() for line breaks
7. **Verify**: verify_captions() to check timing and content, capture_viewer() to see visual result
8. **Export**: export_captions_srt() for SRT or export_captions_txt() for plain text

## Caption Tips
- Use generate_social_captions() for word-by-word highlighting (TikTok/Reels style)
- Parakeet v3 supports multilingual transcription
- SRT is universal; use it for YouTube, Vimeo, social platforms
- Always verify_captions() before export to catch timing issues
"""


@mcp.prompt(name="documentary_editing",
            description="Documentary editing: interview structure, B-roll, narrative pacing")
def prompt_documentary(topic: str = "") -> str:
    """Guide for documentary-style editing."""
    return f"""You are a documentary editor working in Final Cut Pro via SpliceKit.

Task: Edit a documentary{f' about "{topic}"' if topic else ''}.

## Workflow
1. **Organize**: Review all clips with get_timeline_clips(), use markers to tag key moments
2. **Structure**: Build the narrative arc — establish the story spine with interview clips
3. **Transcribe**: Use open_transcript() + get_transcript() to find the best soundbites
4. **Assemble**: Place interview clips in story order using FCPXML or montage tools
5. **B-roll**: Layer supporting footage above the primary storyline:
   - select_clip_in_lane(lane=1) to work with connected clips
   - Use blade_at_times() to trim B-roll to match interview pacing
6. **Transitions**: Add dissolves at section breaks, hard cuts within scenes
7. **Audio**: Balance interview audio, add ambient sound, music bed
8. **Captions**: Full caption workflow for accessibility
9. **Review**: capture_viewer() and capture_timeline() throughout

## Documentary Tips
- Let interviews drive the structure, B-roll supports the narrative
- Use chapter markers (timeline_action("addChapterMarker")) at major sections
- Use todo markers for sections needing pickup shots or additional footage
- Color correct interviews for consistency, grade B-roll for mood
"""


# ============================================================
# Batch Effect & Color Tools
# ============================================================
# Apply effects or corrections to multiple clips in one call,
# reducing round-trips for common bulk operations.


@mcp.tool(annotations=_tool_annotations("batch_apply_effect"))
def batch_apply_effect(name: str = "", effectID: str = "", clip_count: int = 0) -> str:
    """Apply the same effect to multiple clips sequentially.

    Selects each clip at the playhead, applies the effect, then moves
    to the next edit point. Starts from the current playhead position.

    Args:
        name: Display name of the effect (e.g. "Gaussian Blur").
        effectID: The effect ID string (alternative to name).
        clip_count: Number of clips to process (0 = all clips from playhead to end).

    Select the starting clip first, or position the playhead at the first clip.
    """
    if bool(name) == bool(effectID):
        return "Error: provide exactly one of name or effectID"
    return _batch_effects(clip_count, {k: v for k, v in {"name": name, "effectID": effectID}.items() if v})


@mcp.tool(annotations=_tool_annotations("batch_color_correct"))
def batch_color_correct(correction: str = "addColorBoard", clip_count: int = 0) -> str:
    """Apply the same color correction to multiple clips sequentially.

    Selects each clip at the playhead, applies the correction, then moves
    to the next edit point. Starts from the current playhead position.

    Args:
        correction: The color correction action. One of:
            "addColorBoard", "addColorWheels", "addColorCurves",
            "addColorAdjustment", "addHueSaturation",
            "addEnhanceLightAndColor", "balanceColor", "matchColor"
        clip_count: Number of clips to process (0 = all clips from playhead to end).
    """
    valid_corrections = {
        "addColorBoard", "addColorWheels", "addColorCurves",
        "addColorAdjustment", "addHueSaturation",
        "addEnhanceLightAndColor", "balanceColor", "matchColor",
    }
    if correction not in valid_corrections:
        return f"Error: correction must be one of: {', '.join(sorted(valid_corrections))}"
    return _batch_effects(clip_count, {"action": correction})


def _batch_effects(clip_count, params):
    if type(clip_count) is not int or not 0 <= clip_count <= 1000:
        return "Error: clip_count must be between 0 and 1000"
    entry = {"type": "timeline" if "action" in params else "effect", **params}
    return _guarded_actions([entry], clip_count=clip_count)


# ============================================================
# Vision Pro Live Preview (ImmersiveVideoToolbox)
# ============================================================
# Requires Apple Immersive Video Utility to be installed at
# /Applications/Apple Immersive Video Utility.app — SpliceKit dlopens
# `ImmersiveVideoToolbox.framework` from that bundle on demand.
#
# Workflow:
#   1. visionpro_open_panel()              — floating UI inside FCP
#   2. visionpro_start()                   — begin Bonjour discovery
#   3. visionpro_list_clients()            — see discovered Vision Pro peers
#   4. visionpro_connect(host="foo.local") — open the remote preview session
#   5. visionpro_load_aime(path="...aime") — set camera/lens metadata
#   6. visionpro_send_aime()               — push metadata to the headset
#   7. (frames then stream; monitor with visionpro_status)

@mcp.tool(annotations=_tool_annotations("visionpro_status"))
@bridge_tool
def visionpro_status() -> str:
    """Report Vision Pro session state.

    Includes: IVT framework availability, session running/streaming flags,
    discovered client names (Bonjour `_ivtpreviewclient._tcp`), active
    (connected) clients, current camera id, and last error message (if any).
    """
    r = _call("visionpro.status")
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_open_panel"))
@bridge_tool
def visionpro_open_panel() -> str:
    """Open the floating Vision Pro panel inside FCP."""
    r = _call("menu.execute", menuPath=["Splices", "Vision Pro Preview"])
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_close_panel"))
@bridge_tool
def visionpro_close_panel() -> str:
    """Close the Vision Pro panel (same menu toggles visibility)."""
    r = _call("menu.execute", menuPath=["Splices", "Vision Pro Preview"])
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_start"))
@bridge_tool
def visionpro_start(display_name: str = "SpliceKit") -> str:
    """Start the Vision Pro discovery + preview session.

    Creates an IVTMppRemotePreviewSession (Bonjour advertised as `_ivtpreviewclient._tcp`)
    plus a fresh IVTSession for metadata. Required before connecting to a headset.

    Args:
        display_name: Name broadcast to Vision Pros on the network. Default: SpliceKit.
    """
    r = _call("visionpro.start", displayName=display_name)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_stop"))
@bridge_tool
def visionpro_stop() -> str:
    """Stop the Vision Pro session and tear down Bonjour discovery."""
    r = _call("visionpro.stop")
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_list_clients"))
@bridge_tool
def visionpro_list_clients() -> str:
    """List Bonjour-discovered Vision Pros and actively-connected peers."""
    r = _call("visionpro.listClients")
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_connect"))
@bridge_tool
def visionpro_connect(host: str = "", ip: str = "") -> str:
    """Connect to a Vision Pro by host name (e.g. `Vision-Pro.local`) or IP address.

    Provide exactly one of `host` or `ip`. Host name is preferred when the
    device was found via Bonjour (use visionpro_list_clients to see names).
    """
    params = {}
    if host:
        params["host"] = host
    if ip:
        params["ip"] = ip
    if not params:
        return "Error: provide host= or ip="
    r = _call("visionpro.addClient", **params)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_disconnect"))
@bridge_tool
def visionpro_disconnect(host: str = "", ip: str = "") -> str:
    """Disconnect a connected Vision Pro by host name or IP."""
    params = {}
    if host:
        params["host"] = host
    if ip:
        params["ip"] = ip
    if not params:
        return "Error: provide host= or ip="
    r = _call("visionpro.removeClient", **params)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_load_aime"))
@bridge_tool
def visionpro_load_aime(path: str) -> str:
    """Load an Apple Immersive Metadata Envelope (.aime) into the IVTSession.

    The .aime defines camera rig geometry, lens calibration, masks, and projection
    settings. Required before Vision Pro can render immersive video correctly.
    """
    r = _call("visionpro.loadAime", path=path)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_send_aime"))
@bridge_tool
def visionpro_send_aime(path: str = "") -> str:
    """Send the currently-loaded AIME (or a specified .aime path) to connected Vision Pros.

    Without `path`, round-trips the IVTSession's current static metadata to a temp
    file and sends that. Headsets use this to align their immersive rendering
    with the source rig.
    """
    params = {"path": path} if path else {}
    r = _call("visionpro.sendAime", **params)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_export_aime"))
@bridge_tool
def visionpro_export_aime(path: str) -> str:
    """Export the current IVTSession static metadata to an .aime file on disk."""
    r = _call("visionpro.exportAime", path=path)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_set_camera"))
@bridge_tool
def visionpro_set_camera(camera_id: str) -> str:
    """Set the session's current camera id. Must match a camera defined in the loaded AIME."""
    r = _call("visionpro.setCurrentCamera", cameraId=camera_id)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_set_camera_calibration"))
@bridge_tool
def visionpro_set_camera_calibration(
    camera_id: str,
    usdz_path: str = "",
    ilpd_path: str = "",
    json: str = "",
) -> str:
    """Install camera calibration data for a given camera id.

    Provide exactly one of:
      - usdz_path: path to a .usdz describing the camera/lens geometry.
      - ilpd_path: path to an Apple Immersive Lens Profile Data (ILPD) file.
      - json: inline JSON description (Apple's Camera Description schema).
    """
    params = {"cameraId": camera_id}
    if usdz_path:
        params["usdzPath"] = usdz_path
    elif ilpd_path:
        params["ilpdPath"] = ilpd_path
    elif json:
        params["json"] = json
    else:
        return "Error: provide one of usdz_path / ilpd_path / json"
    r = _call("visionpro.setCameraCalibration", **params)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_remove_camera"))
@bridge_tool
def visionpro_remove_camera(camera_id: str) -> str:
    """Remove a camera entry from the IVTSession by id."""
    r = _call("visionpro.removeCamera", cameraId=camera_id)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_send_mask"))
@bridge_tool
def visionpro_send_mask(path: str) -> str:
    """Send a camera mask (.usdz / .json) to connected Vision Pros."""
    r = _call("visionpro.sendMask", path=path)
    return _fmt(r)


@mcp.tool(annotations=_tool_annotations("visionpro_set_max_clients"))
@bridge_tool
def visionpro_set_max_clients(max: int) -> str:
    """Set the maximum number of Vision Pro clients that can connect simultaneously."""
    r = _call("visionpro.setMaxClients", max=max)
    return _fmt(r)


# MCP servers communicate over stdio -- the AI tool framework handles the transport
if __name__ == "__main__":
    # Importing the module for tests or inspecting its catalog must be offline.
    _register_plugin_tools()
    mcp.run(transport="stdio")
