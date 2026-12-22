#!/usr/bin/env python3
"""Builds manual/index.html and the manual/hardware.html setup shortcut.
Run:  python3 manual/build.py      (images live in manual/img/, the viewer must be black in every screenshot)
A callout is (number, target_x, target_y, label_x, label_y) in the image's own pixels; when the label sits
away from the target a line is drawn from the number to the target."""
import os, html, struct

HERE = os.path.dirname(os.path.abspath(__file__))

def _img_size(path):
    with open(path, 'rb') as f:
        head = f.read(24)
        if head[:8] == b'\x89PNG\r\n\x1a\n' and head[12:16] == b'IHDR':
            return struct.unpack('>II', head[16:24])
        if head[:2] == b'\xff\xd8':
            f.seek(2)
            while True:
                b = f.read(1)
                if not b:
                    break
                while b == b'\xff':
                    b = f.read(1)
                if not b:
                    break
                marker = b[0]
                if marker in (0xd8, 0xd9) or 0xd0 <= marker <= 0xd7 or marker == 0x01:
                    continue
                seg_len_bytes = f.read(2)
                if len(seg_len_bytes) < 2:
                    break
                seg_len = struct.unpack('>H', seg_len_bytes)[0]
                if 0xc0 <= marker <= 0xcf and marker not in (0xc4, 0xc8, 0xcc):
                    data = f.read(5)
                    h, w = struct.unpack('>HH', data[1:5])
                    return w, h
                f.seek(seg_len - 2, os.SEEK_CUR)
    raise ValueError(f'Unsupported or unreadable image format: {path}')

def fig(img, callouts, caption, width=None, pad_right=0):
    w, h = _img_size(os.path.join(HERE, 'img', img))
    vw = w + pad_right
    parts = [f'<svg viewBox="0 0 {vw} {h}" class="shot" role="img" aria-label="{html.escape(caption)}"'
             + (f' style="max-width:{width}px"' if width else '') + '>',
             f'<image href="img/{img}" x="0" y="0" width="{w}" height="{h}"/>']
    r = max(10, min(26, round(w / 60)))
    for n, tx, ty, lx, ly in callouts:
        if (tx, ty) != (lx, ly):
            parts.append(f'<line x1="{lx}" y1="{ly}" x2="{tx}" y2="{ty}" class="lead"/>'
                         f'<circle cx="{tx}" cy="{ty}" r="{max(2.5, r/4)}" class="dot"/>')
        parts.append(f'<circle cx="{lx}" cy="{ly}" r="{r}" class="num"/>'
                     f'<text x="{lx}" y="{ly}" class="numt" style="font-size:{r*1.25:.0f}px">{n}</text>')
    parts.append('</svg>')
    return f'<figure>{"".join(parts)}<figcaption>{caption}</figcaption></figure>'

def legend(*items):
    return '<ol class="legend">' + ''.join(f'<li><b>{n}</b> {t}</li>' for n, t in items) + '</ol>'

F = {}
F['overview'] = fig('overview.jpg', [
    (1, 266, 16, 320, 40), (2, 487, 42, 560, 42), (3, 330, 670, 330, 670), (4, 330, 710, 330, 710),
    (5, 330, 752, 330, 752), (6, 172, 697, 150, 760), (7, 97, 842, 60, 805), (8, 172, 842, 210, 805)],
    'RolesBasedMixing_Example with the role mixes shown and the Role Mixer open.')
F['toolbar'] = fig('toolbar.jpg', [(1, 425, 26, 490, 26)], 'The on/off switch in the toolbar, right after Transcript.', width=560)
F['timeline'] = fig('timeline-roles.jpg', [
    (1, 520, 25, 520, 25), (2, 520, 70, 520, 70), (3, 520, 115, 520, 115), (4, 644, 72, 700, 40),
    (5, 189, 52, 175, 150), (6, 205, 52, 222, 150), (7, 108, 214, 60, 188), (8, 192, 214, 235, 188)],
    'Role mixes: one mix component per role above that role\'s clips, the Master Mix on top.')
F['roles'] = fig('roles-index.jpg', [
    (1, 270, 54, 245, 180), (2, 293, 54, 290, 180), (3, 348, 54, 345, 180), (4, 155, 287, 110, 255), (5, 275, 287, 320, 255)],
    'Timeline Index > Roles with the role mixes shown.', width=480)
F['subroles'] = fig('timeline-subroles.jpg', [
    (1, 520, 71, 520, 71), (2, 685, 115, 740, 150), (3, 204, 52, 250, 30), (4, 205, 94, 250, 120), (5, 108, 214, 60, 188)],
    'Subrole mixes: each subrole gets its own mix component above its clips.')
F['mixer'] = fig('mixer.jpg', [
    (1, 39, 505, 39, 430), (2, 106, 505, 140, 430), (3, 1051, 505, 1051, 430), (4, 1338, 505, 1338, 430),
    (5, 1372, 9, 1300, 45), (6, 1281, 200, 1281, 200)],
    'The Role Mixer beside the viewer.')
F['strip'] = fig('strip.jpg', [
    (1, 41, 19, 150, 19), (2, 41, 38, 150, 52), (3, 41, 118, 150, 110), (4, 41, 146, 150, 146),
    (5, 41, 165, 150, 180), (6, 17, 242, 150, 242), (7, 58, 340, 150, 340), (8, 17, 511, 150, 440),
    (9, 39, 511, 150, 472), (10, 61, 511, 150, 504), (11, 41, 540, 150, 540)],
    'One channel strip (Dialogue).', width=270, pad_right=110)
F['hidden'] = fig('mixer-hidden.jpg', [(1, 699, 29, 560, 29)], 'Mixes hidden: the mixer shows the levels but its controls are dimmed.')
F['below'] = fig('below-viewer.jpg', [(1, 800, 182, 800, 150), (2, 1580, 187, 1530, 150), (3, 1338, 290, 1338, 290)],
    'View > Below the Viewer: the mixer sits under the picture, like Scopes in vertical layout.')
F['fxwin'] = fig('fx-window.jpg', [(1, 560, 16, 640, 40)], 'A bus effect window: the title bar has the role colour and says which mix it belongs to.', width=620)

BODY = f"""
<header>
<h1>Roles Based Mixer</h1>
<p class="sub">A built-in SpliceKit mixer by Brian Cassin of InnerParakeet. Mix roles in Final Cut Pro without compound clips.</p>
</header>

<nav class="toc"><b>Contents</b>
<a href="#what">What it does</a><a href="#start">Getting started</a><a href="#mixes">Role mixes in the timeline</a>
<a href="#roles">Controls in the Roles list</a><a href="#subroles">Subrole mixes</a><a href="#mixer">The Role Mixer</a>
<a href="#strip">A channel strip</a><a href="#auto">Writing level automation</a><a href="#effects">Effects</a>
<a href="#layout">Mixer layout</a><a href="#styles">Mixing styles</a><a href="#hardware">Hardware faders</a><a href="#export">Export, duplicates and where settings live</a>
<a href="#native">Convert to Native Mix</a><a href="#off">Switching it off</a><a href="#keys">Shortcuts</a><a href="#notes">Good to know</a></nav>

<h2 id="what">What it does</h2>
<p>Apple's way of mixing by role is to edit inside a compound clip and mix on the compound's audio role components. Roles Based Mixer gives you those role busses on the normal project, with no compound clip:</p>
<ul>
<li>Every audio role (Dialogue, Music, Effects…) gets a <b>mix component</b> in the timeline. Effects and volume on that component act on the <i>whole role, summed</i>, like a bus. You hear it while you edit.</li>
<li>A grey <b>Master Mix</b> component does the same for the whole mix.</li>
<li>Subroles can have their own mix components too, which feed their role's mix, which feeds the Master Mix.</li>
<li>A <b>Role Mixer</b> pane shows one channel strip per role and subrole: effects, pan, fader, meters, mute, solo and automation.</li>
<li>The mixer works in playback and Share, including role stems. Settings are saved in the library. Check your exported audio before delivery.</li>
</ul>
{F['overview']}
{legend((1, 'Mixer on/off switch in the toolbar.'), (2, 'The Role Mixer.'), (3, 'Master Mix component (whole mix).'),
        (4, "Dialogue's mix component, showing the role's real waveform after its effects."), (5, "Dialogue's clips, below their mix."),
        (6, 'Mixer controls in the Roles list.'), (7, 'Show / Hide Role Mixes.'), (8, 'Hide / Show Clips.'))}

<h2 id="start">Getting started</h2>
<ol>
<li>Open a project in the SpliceKit copy of Final Cut Pro, running natively on Apple silicon with macOS 14 or later. Start with a disposable project.</li>
<li>Choose <b>Splices &gt; Roles Based Mixer</b> and check that <b>Roles Based Mixer Enabled</b> is on. The mixer is enabled by default. SpliceKit skips the older plug-in and keeps your preferences and saved mixes.</li>
<li>Open <b>Timeline Index &gt; Roles</b> (Shift-Command-2, then Roles) and click <b>Show Role Mixes</b>.</li>
<li>Press <b>Command-8</b> to open the Role Mixer. While the mixer is enabled, this shortcut takes over from Audio Enhancements.</li>
</ol>
{F['toolbar']}
{legend((1, 'Roles Based Mixer on/off. Lit = on. Same as the menu item <b>Roles Based Mixer Enabled</b>.'))}
<p>All commands are also in the menu <b>Splices &gt; Roles Based Mixer</b>:</p>
<table>
<tr><th>Menu item</th><th>What it does</th></tr>
<tr><td>Show / Hide Role Mixes <span class="k">⌃⌥B</span></td><td>Puts the mix components in the timeline, or takes them out. Hidden busses keep playing.</td></tr>
<tr><td>Hide / Show Clips</td><td>Hides every clip so only the mixes are left (view only, nothing is edited).</td></tr>
<tr><td>Show / Hide Role Mixer <span class="k">⌘8</span></td><td>Opens or closes the mixer pane.</td></tr>
<tr><td>Mixing Style</td><td>Parakeet Mode or Marcus Mode, see <a href="#styles">Mixing styles</a>.</td></tr>
<tr><td>Control Surface</td><td>Choose CommandPost for <a href="#hardware">hardware faders</a>. Off by default.</td></tr>
<tr><td>Show Clips with Role Mixes</td><td>On: Show Role Mixes keeps your clips visible. Off: it shows only the mixes.</td></tr>
<tr><td>Roles Based Mixer Enabled</td><td>Turns the mixer on or off (same as the toolbar button).</td></tr>
<tr><td>Convert to Native Mix…</td><td>Copies your project and transfers the mix to native compound clip components for playback without SpliceKit.</td></tr>
<tr><td>Roles Based Mixer Help</td><td>Opens this manual.</td></tr>
<tr><td>CommandPost Setup Help</td><td>Opens the <a href="#hardware">hardware setup instructions</a>.</td></tr>
</table>

<h2 id="mixes">Role mixes in the timeline</h2>
<p>Click <b>Show Role Mixes</b> at the bottom of the Roles list (or press Control-Option-B). Final Cut turns on Audio Lanes and each role gets its mix component above its own clips. A mix can briefly share a lane with a clip while the timeline updates.</p>
<p>Show needs a project of up to two hours and a complete view of the audio lanes. If the lanes are still loading, wait for Final Cut to finish and try Show again. If a clip already uses a subrole named for a mix, such as <b>Dialogue Mix</b>, the mixer leaves that audio in the project. Give the user subrole a distinct name before retrying Show.</p>
{F['timeline']}
{legend((1, '<b>Master Mix</b>: effects and volume here act on the whole mix.'),
        (2, '<b>Mix</b> for Dialogue: effects and volume here act on all Dialogue clips together.'),
        (3, 'The Dialogue clips themselves. They still keep their own clip effects and volume.'),
        (4, "Volume keyframes on a mix component: a bus level ride, drawn and edited like any clip's volume line."),
        (5, '''fx tag: bypass this mix's effects (see <a href="#roles">below</a>).'''),
        (6, 'Mix button: show or hide this mix component.'),
        (7, 'Show / Hide Role Mixes.'), (8, 'Hide / Show Clips.'))}
<h3>Working with a mix component</h3>
<ul>
<li><b>Add an effect</b>: drag it from the Effects browser onto the mix component, or use the mixer's <b>+</b>. Open it from the inspector or the mixer.</li>
<li><b>Volume</b>: drag the component's volume line, add keyframes, or use the mixer fader. The fader and the volume line are the same thing.</li>
<li><b>Bypass the whole bus</b>: select the mix component and Disable it (V). Disabled = that role is silent; Master Mix disabled = everything silent. To bypass only the effects use the fx tag.</li>
<li>The mix component's <b>waveform</b> is the role's real sound after the bus effects, so a compressor or a level change shows in the picture.</li>
</ul>
<h3>Mix components are protected</h3>
<p>Mix components cover the project from start to finish. If you extend the project past two hours, the silent source cannot cover it. Check the component length before continuing. Commands to move, trim, blade, delete or reassign clips skip the mix components and act on the other clips you selected. A clip you add to a role lands below that role's mix.</p>
<h3>Hiding the mixes</h3>
<p><b>Hide Role Mixes</b> saves verified buses and takes their components out of the timeline. Audio Lanes and Focus return to their pre-Show settings as Final Cut makes the lanes available. Hidden buses remain active while the mixer is enabled. If a lane takes longer to load, the mixer keeps trying to restore it while the clips stay hidden. Wait for the previous layout to return before you use Show again.</p>

<h2 id="roles">Controls in the Roles list</h2>
{F['roles']}
{legend((1, '<b>fx tag</b>. White: the mix has effects that are on. Struck through: bypassed. Dim: nothing to bypass. '
            "Click to bypass the mix's effects or turn them back on. Option-click: the role and all its subroles. "
            'On the Master Mix row: every mix. While something is bypassed this way the Role Mixes button shows a yellow warning triangle.'),
        (2, '<b>Mix button</b>: shows or hides this one mix component in the timeline; the bus keeps working. '
            'Option-click: show only this mix (Master Mix always stays). Command-click: hide all, click again to show all. '
            'The Master Mix row has none.'),
        (3, "Final Cut's own lane buttons (Show/collapse lane, Focus). They work as always."),
        (4, '<b>Show / Hide Role Mixes</b>. With Option held it says what Option-click does (Show Subrole Mixes or Show Role Mixes).'),
        (5, '<b>Hide / Show Clips</b>: leave only the mixes in view.'))}
<p>Turning effects back on restores the switches saved when you bypassed them. If you added, removed or reordered effects in the meantime, check the switches in the Inspector. The mixer can refuse to restore a list that no longer matches.</p>

<h2 id="subroles">Subrole mixes</h2>
<p>A subrole (for example each speaker under Dialogue) can have its own <b>Subrole Mix</b> component. Its effects and volume act on that subrole; it then feeds the role's mix, which feeds the Master Mix.</p>
{F['subroles']}
{legend((1, '<b>Subrole Mix</b> for subrole C.'), (2, "Subrole C's clips, below their mix."),
        (3, "Dialogue's own mix is hidden in this view (dashed mix button) but keeps working."),
        (4, "The mix button on a subrole row shows or hides that subrole's mix."),
        (5, 'The button now reads <b>Hide Subrole Mixes</b>.'))}
<ul>
<li><b>Option-click Show Role Mixes</b> to switch between the role mixes and the subrole mixes. The button title changes while you hold Option.</li>
<li>Expanding or collapsing a role's subroles in the Roles list shows or hides its subrole mixes. Collapsed subrole mixes keep working.</li>
<li>The Master Mix has no subroles.</li>
</ul>

<h2 id="mixer">The Role Mixer</h2>
<p>Press <b>Command-8</b> (or <b>Show Role Mixer</b> in the menu). It opens next to the viewer, like Scopes, and takes its room from the viewer, not from the browser.</p>
{F['mixer']}
{legend((1, 'A role strip (Dialogue).'), (2, 'Its subrole strips follow it, in a darker shade of the role colour.'),
        (3, 'The next role (Music), then its subroles.'), (4, 'The Master strip.'),
        (5, '<b>View</b> menu: Beside / Below the Viewer, Master strip left or right.'),
        (6, 'Divider between the Master and the other strips. Drag it to make the Master strip wider; double-click for the normal width.'))}
<ul>
<li>Strips are in the same order as the audio lanes in the timeline: the mixer reads like the timeline turned on its side. Reorder roles in the Roles list and the strips follow.</li>
<li>Select a clip in the timeline and its strip gets a white outline (its role a thin one) and the mixer scrolls to it. Click a name plate to keep that strip highlighted.</li>
<li>With many strips, scroll sideways with a trackpad swipe or the mouse wheel over the strips (over a meter the wheel moves the fader instead). The Master strip stays put.</li>
</ul>

<h2 id="strip">A channel strip</h2>
{F['strip']}
{legend((1, '<b>Effect slot</b> (blue = on, grey = bypassed). Click: open the effect. Option-click: bypass. Control-click: menu with Show Controls, Bypass, Remove, Add Effect.'),
        (2, '<b>+</b>: add an effect. More than three effects show as "N more".'),
        (3, '<b>Pan</b>. Drag; double-click to centre.'),
        (4, '<b>Level</b> in dB. Click and type a value.'),
        (5, '<b>Peak</b> left and right, held since you last clicked them. Click to reset.'),
        (6, '<b>Fader</b>. Drag; hold Shift or Option for fine moves; mouse wheel or trackpad over the meter = small steps; '
            'click on the track to jump; double-click = 0 dB. It stops briefly at 0 dB. One drag = one undo step.'),
        (7, "<b>Meter</b>, after the bus (left and right), with a peak line. Same scale as Final Cut's own meter."),
        (8, '<b>M</b> Mute: silences this role or subrole (it disables its mix component).'),
        (9, '<b>S</b> Solo: hear only this role or subrole.'),
        (10, '<b>Record</b> (arm): see <a href="#auto">Writing level automation</a>.'),
        (11, '<b>Name plate</b> in the role colour. Click to keep this strip highlighted.'))}
<p>A dimmed M or S means it is muted or soloed through its role or the Master, not by its own button. <b>M!</b> means a restore for this bus, its role or the Master awaits confirmation. The button shows the mute that playback uses, which keeps a saved mute even if the restored component still looks enabled. A bus awaiting its own restore cannot be muted or unmuted until it completes. <b>?</b> means the mixer cannot read the saved mix or the mix components. Mute is unavailable until you restore access to the library and its <code>__RoleBus</code> folder. On a Native Mix copy the mute button is dimmed and unavailable because the mix is in the compound clips. Leave its settings file in place.</p>

<h3>When the mixes are hidden</h3>
{F['hidden']}
{legend((1, '<b>Show Role Mixes to edit</b>. The meters still run and you can read every setting. Click any control (or this line) and the mixes come back and your click goes through.'))}

<h2 id="auto">Writing level automation</h2>
<ol>
<li>Click the <b>record</b> button on a strip (it turns red). This arms the strip for level and pan automation in the current project only.</li>
<li>Play, and move that strip's fader. Volume keyframes are written on the mix component at the playhead. A second move at the same time replaces that point. Points on adjacent frames stay separate.</li>
<li>Stop, and click record again to disarm. Undo removes a ride in one step. If the bus, its clip or its timing has changed elsewhere, the mixer can refuse Undo or Redo to protect newer work. Check the current curve before continuing.</li>
</ol>
<p>When a strip is not armed (or playback is stopped), moving the fader changes the level of the whole bus: if the mix has keyframes, the whole curve moves up or down together.</p>

<h2 id="effects">Effects</h2>
{F['fxwin']}
{legend((1, 'The title bar has the role colour and names the mix and the effect, so you always know which bus you are working on.'))}
<ul>
<li>Any Final Cut audio effect or Audio Unit works on a bus, including presets.</li>
<li>Changes you make in an effect window are heard at once and are one undo step.</li>
<li>Space and the usual playback keys work while an effect window is in front.</li>
</ul>

<h2 id="layout">Mixer layout: beside or below the viewer</h2>
<p>Choose <b>View &gt; Below the Viewer</b> in the mixer's own header to put it under the picture, like Scopes in vertical layout.</p>
{F['below']}
{legend((1, "Drag the mixer's top edge to give it more or less height; double-click it to go back to the Scopes height. Final Cut's divider above the timeline also resizes it."),
        (2, 'The <b>View</b> menu switches back to Beside the Viewer.'),
        (3, 'When there is little height the strips get compact: one row of effect chips, fader over the meter.'))}

<h2 id="styles">Mixing styles</h2>
<p><b>Splices &gt; Roles Based Mixer &gt; Mixing Style</b>:</p>
<ul>
<li><b>Parakeet Mode</b> (default). Follows the compound clip mixing paradigm. Mix components behave like clips here: Focus and Minimize work on them too. Option-click Show Role Mixes switches between role mixes and subrole mixes.</li>
<li><b>Marcus Mode</b>, after Marcus Moore's "Roles Redux". Show Role Mixes focuses the Master Mix; role mixes always stay full height while their clips shrink; Focus on a role opens its clips. Subrole mixes are turned on per subrole with the mix button in the Roles list, or all at once with Option-click.</li>
</ul>

<h2 id="hardware">Hardware faders</h2>
<p>Hardware control is <b>off by default</b>. The built-in mixer on Apple silicon connects only through the DAW Bridge in <b>CommandPost 3</b>, a separate paid app. You can use the on-screen mixer without CommandPost.</p>
<p>SpliceKit adapts this feature from InnerParakeet’s Roles Based Mixer 1.2.2. InnerParakeet tested with CommandPost 3.2.3 and simulated surfaces. Physical hardware remains unverified. Try your assignments in a disposable project first.</p>
<ol>
<li>Quit Logic Pro so it won’t share the bridge. Open CommandPost and add your device.</li>
<li>In <b>Settings &gt; Control Surfaces &gt; DAW Bridge</b>, turn on the bridge and set <b>Protocol</b> to <b>Mackie Control</b>. In versions that call this <b>MCU</b>, choose <b>Logic Pro</b> as the MCU host. Either <b>Logic Control</b> or <b>Mackie Control</b> works for <b>Logic Pro Unit</b>.</li>
<li>On your device’s page in CommandPost, assign <b>DAW Bridge</b> actions such as <b>Set Track Fader</b>, <b>Toggle Track Mute</b> and <b>Next Track</b> under <b>Final Cut Pro</b> or <b>All Applications</b>. The Starter Layout covers Logic Pro and Pro Tools.</li>
<li>In the enhanced Final Cut Pro, choose <b>Splices &gt; Roles Based Mixer &gt; Control Surface &gt; CommandPost</b>.</li>
</ol>
<table>
<tr><th>CommandPost 3.2.3 DAW Bridge action</th><th>Mixer control</th></tr>
<tr><td>Set Track Fader</td><td>Adjust one of eight role or subrole strips in mixer order.</td></tr>
<tr><td>Adjust Track Pan, Press Strip Encoder</td><td>Turn the knob to pan and press it to centre.</td></tr>
<tr><td>Toggle Track Record Arm</td><td>Arm the strip for level and pan automation in the current project only.</td></tr>
<tr><td>Toggle Track Solo, Toggle Track Mute</td><td>Solo or mute the strip.</td></tr>
<tr><td>Select Track</td><td>Choose the strip a single-fader controller follows. Selecting a timeline clip or a strip’s name plate also changes the target.</td></tr>
<tr><td>Previous Bank, Next Bank</td><td>Move by eight strips.</td></tr>
<tr><td>Previous Track, Next Track</td><td>Select an adjacent strip. At the edge of the bank the bridge can shift the bank by one strip.</td></tr>
<tr><td>Play, Stop</td><td>Control playback in Final Cut Pro.</td></tr>
</table>
<p>CommandPost 3.2.3 offers eight strips. SpliceKit also understands Mackie Control messages for the ninth fader (Master) and Undo, but this version of DAW Bridge has no assignments for them. Use the on-screen Master strip and Final Cut Pro’s Undo command.</p>
<p>With playback stopped, move one fader and check the matching strip. Moving a fader reveals hidden role mixes. One continuous fader move counts as one undo step. On supported devices, motorized faders, lights, meters and displays follow the mixer. Read levels in the mixer because the dB markings on the hardware may differ.</p>
<p>If the controls don’t respond, check that CommandPost is running, the DAW Bridge is on and the protocol is <b>Mackie Control</b> or <b>MCU</b>. Choose <b>Control Surface &gt; Off</b> to disconnect the hardware while keeping the mixer enabled.</p>

<h2 id="export">Export, duplicates and where settings live</h2>
<ul>
<li><b>Share</b> uses the Master bus for a full mix. Each role stem uses its own buses. Finish fader and effect adjustments before sharing. If the mixer cannot confirm a current mix or build the requested audio, check playback and retry the export. If Final Cut supplies an export copy without a library identity, only mix clips present on that copy are available. Listen for missing effects, mutes and automation in the exported file.</li>
<li>Tip for role stems: in Share &gt; Roles, if you remove a role, also remove the empty file row it leaves, or Final Cut's export never finishes.</li>
<li>The mixer captures saved settings when you start <b>Duplicate Project</b>, <b>Snapshot Project</b> or a cross-library transfer. It applies them to the copy when Final Cut confirms completion and identifies the exact new project. If that information is unavailable, hidden settings can stay behind. Check the destination before removing the original.</li>
<li>When you change project start timecode, the mixer moves saved level and pan keys together. If it cannot verify the whole change, it keeps the previous saved timing. If playback or Share fails, restore the previous start timecode and check the rides before retrying.</li>
<li>Bus settings are saved inside the library, in a folder called <code>__RoleBus</code>. Keep this folder with the library. If the mixer loses access to a saved mix, playback or Share can stop. Restore access to the original library and its settings, reopen the project and check that muted roles stay silent before sharing.</li>
<li>Back up the library with its mix settings. If a hidden mix was deleted before you opened Final Cut and no recovery record remains, the mixer may treat the project as new. Check the saved mix and listen to the exported file before delivery.</li>
<li>In Final Cut Pro without SpliceKit, mix components appear as silent clips and the buses have no effect. Use <b>Convert to Native Mix…</b> before handing a project to someone who doesn’t use SpliceKit.</li>
</ul>

<h2 id="native">Convert to Native Mix</h2>
<p>Open the source project and choose <b>Splices &gt; Roles Based Mixer &gt; Convert to Native Mix…</b>. The mixer duplicates the project as "<i>name</i> Native Mix" and works on that copy. It puts subrole busses on the inner compound’s subrole components, role busses on the outer compound’s role components and the Master bus on the outer clip.</p>
<p>Final Cut must identify the exact Duplicate task and its result. Keep the duplicate open while the mixer turns off Audio Lanes and clears Focus on that project. If the mixer cannot confirm the copy or lane state, check the browser for an unfinished duplicate before trying again from the original. Unused role settings remain saved in the original. If a bus is unreadable, check its effects and the library, reopen the project and retry. Conversion also stops before any compound edit if it cannot read where a connected clip sits, or if a subrole’s saved parent role differs from its current assignment. Restore the role layout that matches the saved mix and check playback before trying again.</p>
<p>The mixer reserves a separate settings file for the identified duplicate. If conversion stops with that copy open, the mixer tries to reopen the original. It can block playback and Share on the incomplete copy. Leave the settings file in place and retry from the original once you have resolved the problem.</p>
<p>Read the report for the saved components, mutes and effects. It also checks the outer project’s duration, start, video format, compound placement, cuts, nested sources, audio enablement and effect order. It compares the audio layout and sample rate of the project and each compound with the original. If the result says <b>UNVERIFIED</b>, do not deliver that copy. Try showing the mixes in the original before converting to provide a reference for hidden effects and automation. A completed conversion keeps its Native Mix marker to prevent the mixer from applying the effects twice. Keep the original and audition the copy, especially at cuts and around automation. An edit comparison cannot verify the sound.</p>

<h2 id="off">Switching it off</h2>
<ul>
<li>Click the sliders button or untick <b>Roles Based Mixer Enabled</b>. The mixer closes and playback and export bypass the mixer. The switch stays off across launches.</li>
<li>Each time you open a project with the switch off, the mixer saves verified mix components in the library before removing them. Keep <code>~/Library/Application Support/RoleBus/BusSilence.m4a</code> for the mixer alone. Leave its <code>BusSilence.m4a.identity</code> file beside it. The mixer recognizes Final Cut Pro’s own copy of the silent media when its contents match. An unverified source, an extra source, an attached edit or an uncertain role can leave a clip in place.</li>
<li>While the mixer is on, a recognized mix with a marker keeps its live gain and mute. The mixer protects the clip from removal and blocks changes through the mixer controls. Move any markers you want to keep to your edit before trying Hide or Convert to Native Mix again.</li>
<li>Automatic cleanup and restore do not add an undo step. The mixer waits for the saved lanes and checks the layout and focus changes as Final Cut applies them.</li>
<li>A new mix component can be visible before Final Cut confirms its settings. The mixer keeps its saved mute in effect during recovery. Check the affected bus and listen before sharing. In Single Window, if Option-click saves settings but cannot confirm the lanes, check the visible subroles in the Timeline Index.</li>
<li>If the project is still loading, the library cannot be written or Final Cut only completes part of a change, the mixer retries while the project is open. Leave any remaining mix components in place and check that the library is writable.</li>
<li>Switch on to restore the mixes as you open each affected project. Existing components keep your edits. Projects where you already chose <b>Hide Role Mixes</b> stay hidden. With the switch on, hidden mixes still affect playback and export.</li>
</ul>

<h2 id="keys">Shortcuts</h2>
<table>
<tr><td><span class="k">⌃⌥B</span></td><td>Show / Hide Role Mixes</td></tr>
<tr><td><span class="k">⌘8</span></td><td>Show / Hide Role Mixer (replaces Final Cut's own Command-8)</td></tr>
<tr><td><span class="k">⌥</span>-click Show Role Mixes</td><td>Switch role mixes ↔ subrole mixes</td></tr>
<tr><td><span class="k">⌥</span>-click effect slot</td><td>Bypass that effect</td></tr>
<tr><td><span class="k">⌥</span>-click fx tag</td><td>Bypass the role and its subroles</td></tr>
<tr><td><span class="k">⌥</span> / <span class="k">⌘</span>-click mix button</td><td>Only this mix / all mixes</td></tr>
<tr><td><span class="k">⇧</span> or <span class="k">⌥</span> + drag fader</td><td>Fine fader moves</td></tr>
<tr><td>Double-click fader / pan</td><td>0 dB / centre</td></tr>
<tr><td><span class="k">V</span> on a selected mix component</td><td>Silence that bus (Disable)</td></tr>
</table>

<h2 id="notes">Good to know</h2>
<ul>
<li>Showing mixes is one undo step. A hidden bus mute is saved directly. If a library write fails, check the mix and library access before trying again.</li>
<li>Meters and live fader trim support up to 128 distinct project and role combinations and 2,048 simultaneous stream registrations. If those slots are occupied, new streams can play without metering or live trim until older streams close.</li>
<li>The first time you show role mixes in a library, a role called <b>Master Mix</b> is added to it. It is protected and can't be deleted or renamed.</li>
<li>The mixer uses a hidden "<i>Role</i> Mix" subrole for each role's mix component. Reserve those names for the mixer.</li>
<li>Waveforms of mix components are drawn once and cached; the first view of a long project can take a moment.</li>
</ul>
<footer>Roles Based Mixer · InnerParakeet</footer>
"""

CSS = """
:root{--bg:#1c1c1e;--fg:#e6e6e8;--dim:#a0a0a6;--acc:#ff9f0a;--line:#3a3a3c;--card:#262628}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif}
main{max-width:1100px;margin:0 auto;padding:32px 28px 80px}
h1{font-size:34px;margin:0 0 4px;font-weight:700}.sub{color:var(--dim);margin:0 0 24px}
h2{font-size:23px;margin:48px 0 12px;padding-top:14px;border-top:1px solid var(--line)}h3{font-size:17px;margin:26px 0 8px}
a{color:#64a8ff}code{background:var(--card);padding:1px 5px;border-radius:4px;font-size:13px}
.toc{display:flex;flex-wrap:wrap;gap:6px 14px;background:var(--card);padding:14px 16px;border-radius:10px}.toc b{width:100%}
figure{margin:18px 0 6px}svg.shot{width:100%;height:auto;display:block;border-radius:8px;background:#000;border:1px solid var(--line)}
figcaption{color:var(--dim);font-size:13px;margin-top:6px}
.num{fill:var(--acc)}.numt{fill:#000;font-weight:700;text-anchor:middle;dominant-baseline:central;font-family:-apple-system,sans-serif}
.lead{stroke:var(--acc);stroke-width:2}.dot{fill:var(--acc)}
ol.legend{list-style:none;padding:0;margin:8px 0 18px}ol.legend li{margin:5px 0;padding-left:34px;text-indent:-34px}
ol.legend li b:first-child{display:inline-block;width:22px;height:22px;line-height:22px;text-align:center;border-radius:11px;background:var(--acc);color:#000;margin-right:12px;text-indent:0;font-size:13px}
table{border-collapse:collapse;margin:10px 0}td,th{border-bottom:1px solid var(--line);padding:6px 14px 6px 0;text-align:left;vertical-align:top}th{color:var(--dim);font-weight:600}
.k{display:inline-block;background:var(--card);border:1px solid var(--line);border-radius:5px;padding:0 6px;font-size:13px}
footer{margin-top:60px;color:var(--dim);font-size:13px}
@media print{body{background:#fff;color:#000}.toc,code,.k{background:#eee}}
"""

out = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Roles Based Mixer — Manual</title><style>{CSS}</style></head>
<body><main>{BODY}</main></body></html>
"""
open(os.path.join(HERE, 'index.html'), 'w').write(out)
# macOS may drop the fragment when opening a local file URL in a browser.
open(os.path.join(HERE, 'hardware.html'), 'w').write('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Hardware faders</title><meta http-equiv="refresh" content="0;url=index.html#hardware"></head><body><a href="index.html#hardware">Hardware faders</a></body></html>\n')
print('wrote', os.path.join(HERE, 'index.html'))
