-- Run from the checkout root with Lua 5.4. No connection to Final Cut Pro.
package.path = "Lua Scripts/lib/?.lua;" .. package.path
local u = require("skutil")
local function near(actual, expected)
    assert(math.abs(actual - expected) < 1e-8, tostring(actual) .. " != " .. tostring(expected))
end
for _, db in ipairs({-15, -6, 0, 6}) do
    near(20 * math.log(u.db_to_gain(db), 10), db)
end
assert(u.db_to_gain(-144) == 0 and u.db_to_gain(30) == 3.98)

local function run(fault, clips, example, bounds)
    bounds = bounds or {}
    local first, last, original = bounds.first or 1, bounds.last or 5, bounds.original or 1.5
    local calls, seeks, writes, log = {}, {}, {}, {}
    local selected, playhead = nil, original
    sk = {}
    function sk.seek() error("Unguarded playhead move") end
    local function seek_reply(params)
        assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
        local time = params.seconds
        assert(selected == "obj_music" and first <= time and time < last)
        seeks[#seeks + 1] = time
        if fault == "switchedBeforeSeek" then return {error = "project changed"} end
        if fault == "seek" then return {error = "cannot seek"} end
        local seek = {status = "ok", seconds = fault == "stale" and 9 or time,
                      sequenceHandle = "project-A", duckingRevision = "rev-1",
                      time = {seconds = fault == "edge" and 5 or time}, verified = fault ~= "unverified",
                      actualTime = fault == "edge" and 5 or time}
        if fault == "seekRevision" and #seeks == 2 then seek.duckingRevision = "rev-2" end
        if fault == "seekProject" then seek.sequenceHandle = "project-B" end
        if fault == "restore" and #seeks == 5 then seek.duckingRevision = nil end
        if fault == "restorePosition" and #seeks == 5 then
            seek.time.seconds, seek.actualTime = 4, 4
        end
        if bounds.snapHold and #seeks == 3 then seek.time.seconds, seek.actualTime = bounds.snapHold, bounds.snapHold end
        if fault == "tailReadback" and #seeks == 4 then seek.time.seconds, seek.actualTime = 9.92, 9.92 end
        if fault == "tailEdge" and #seeks == 4 then seek.time.seconds, seek.actualTime = last, last end
        if fault == "noReadback" then seek.actualTime = nil end
        if fault == "noTarget" then seek.time = nil end
        playhead = seek.actualTime
        return seek
    end
    function sk.rpc(method, params)
        calls[#calls + 1] = method
        if method == "system.version" then
            if fault == "old" then return {} end
            return {capabilities = {volumeAtPlayhead = fault == "integer" and 1 or true,
                                    duckingSnapshotVerified = fault ~= "oldSnapshot",
                                    duckingSeekVerified = fault ~= "oldSeek",
                                    volumeCurveVerified = fault ~= "oldCurve",
                                    volumeKeyframeVerified = fault ~= "unverifiedHost"}}
        elseif method == "timeline.getDetailedState" then
            assert(params.duckingLane == 1)
            local items = clips or {
                {class = "FFAnchoredMediaComponent", lane = 0, startTime = {seconds = 2}, duration = {seconds = 1}},
                {class = "FFAnchoredGap", start = 1, duration = 8},
                {class = "FFAnchoredTransition", start = 1, duration = 8},
                {lane = -1, start = 1, duration = 8},
            }
            return {items = items, itemCount = #items + (fault == "incomplete" and 1 or 0),
                    playheadTime = {seconds = original},
                    sequenceHandle = "project-A", duckingRevision = "rev-1"}
        elseif method == "playback.seekToTime" then
            return seek_reply(params)
        elseif method == "timeline.selectClipInLane" then
            assert(params.lane == 1 and not selected and playhead == original)
            selected = "obj_music"
            assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
            local result = {status = "ok", handle = "obj_music", lane = 1,
                            sequenceHandle = fault == "otherProject" and "project-B" or "project-A",
                            duckingRevision = "rev-1",
                            startTime = {seconds = first}, endTime = {seconds = last},
                            lastWritableTime = bounds.frame}
            if fault == "bounds" then result.endTime = nil end
            return result
        end
        assert(method == "inspector.set" and params.property == "volume")
        assert(params.atPlayhead == true and params.clipHandle == "obj_music" and params.clipHandle == selected)
        assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
        assert(params.expectedPlayheadSeconds == playhead)
        writes[#writes + 1] = params.value
        assert(#seeks == #writes and playhead >= first and playhead < last)
        if fault == "write" then return {error = "cannot write"} end
        if fault == "tailWrite" and #writes == 4 then return {error = "cannot write release"} end
        if fault == "partial" and #writes == 2 then
            return {error = {message = "Inspect rollback", data = {partial = true}}}
        end
        local result = {status = "ok", property = "volume", value = params.value, atPlayhead = true,
                        sequenceHandle = "project-A", duckingRevision = "rev-1", volumeCurveVerified = true,
                        keyframeVerified = fault ~= "noKey", clipHandle = params.clipHandle,
                        playheadTime = {seconds = playhead}, localTime = {seconds = playhead - first}}
        if fault == "tailKey" and #writes == 4 then result.keyframeVerified = false end
        if fault == "wrongProperty" then result.property = "opacity" end
        if fault == "changed" then result.duckingRevision = "rev-2" end
        if fault == "unconfirmedCurve" then result.volumeCurveVerified = 1 end
        if fault == "contradiction" then result.partial = true end
        if fault == "warning" then result.warning = "Inspect the curve" end
        if fault == "missing" then result.localTime = nil end
        if fault == "handle" then result.clipHandle = "obj_other" end
        if fault == "constant" then result.atPlayhead = nil end
        if fault == "gain" then result.value = 0 end
        if fault == "moved" then result.playheadTime.seconds = 2.5 end
        return result
    end
    local convert = u.db_to_gain
    if fault == "oldLibrary" then u.db_to_gain = nil end
    local output = print
    print = function(message) log[#log + 1] = message end
    local ok, err
    if bounds.fade then
        ok, err = pcall(require("skducking_4_1"), 1, -15, 0, bounds.fade)
    else
        ok, err = pcall(dofile, example or "Lua Scripts/examples/audio_ducking.lua")
    end
    print = output
    u.db_to_gain = convert
    assert(ok == (fault == nil), err or fault)
    if fault ~= "oldLibrary" then assert(calls[1] == "system.version") end
    if ok then assert(playhead == original and selected == "obj_music") end
    return calls, seeks, writes, err, table.concat(log, "\n")
end

for _, fault in ipairs({"oldSnapshot", "oldCurve", "incomplete", "otherProject", "changed",
                        "unconfirmedCurve", "contradiction", "partial"}) do
    local calls, seeks, writes, err = run(fault)
    local expected = ({oldSnapshot = 0, oldCurve = 0, incomplete = 0, otherProject = 0, partial = 2})[fault] or 1
    assert(#writes == expected and #seeks == expected)
    assert(#calls == ((fault == "oldSnapshot" or fault == "oldCurve") and 1 or fault == "incomplete" and 2 or 3 + 2 * expected))
    assert(err:find("after " .. (fault == "partial" and 1 or 0) .. " confirmed points"))
    if fault == "partial" then assert(err:find("Inspect rollback")) end
end
for fault, confirmed in pairs({oldSeek = 0, switchedBeforeSeek = 0, seekProject = 0, seekRevision = 1,
                               restore = 4, restorePosition = 4}) do
    local calls, seeks, writes, err = run(fault)
    assert(#writes == confirmed and #seeks == (fault == "oldSeek" and 0 or confirmed + 1))
    assert(#calls == (fault == "oldSeek" and 1 or 3 + #seeks + #writes))
    assert(err:find("after " .. confirmed .. " confirmed points"))
    if confirmed == 4 then assert(seeks[5] == 1.5 and err:find("Original playhead position")) end
end
package.loaded.skducking_4_1 = {snapshotVerified = true}
local compatible, message = pcall(dofile, "Lua Scripts/examples/audio_ducking_4_1.lua")
assert(not compatible and message:find("Update lib/skducking_4_1.lua", 1, true))
for _, path in ipairs({"Lua Scripts/examples/audio_ducking.lua", "Lua Scripts/examples/audio_ducking_4_1.lua"}) do
    package.loaded.skducking_4_1 = {snapshotVerified = true, seekVerified = true}
    local loaded, reason = pcall(dofile, path)
    assert(not loaded and reason:find("Update lib/skducking_4_1.lua", 1, true))
end
package.loaded.skducking_4_1 = nil

for _, fault in ipairs({"oldLibrary", "old", "integer", "unverifiedHost", "noKey", "unverified", "noReadback", "bounds", "seek", "stale", "edge", "noTarget",
                        "write", "missing", "handle", "constant", "gain", "moved", "wrongProperty", "warning"}) do
    local calls, seeks, writes = run(fault)
    if fault == "oldLibrary" then
        assert(#calls == 0 and #seeks == 0 and #writes == 0)
    elseif fault == "old" or fault == "integer" or fault == "unverifiedHost" then
        assert(#calls == 1 and #seeks == 0 and #writes == 0)
    elseif fault == "bounds" then
        assert(#seeks == 0 and #writes == 0)
    elseif fault == "unverified" or fault == "noReadback" or fault == "seek" or fault == "stale" or fault == "edge" or fault == "noTarget" then
        assert(#seeks == 1 and #writes == 0)
    else
        assert(#seeks == 1 and #writes == 1)
    end
end

local _, times, gains = run()
assert(#gains == 4 and #times == 5 and times[5] == 1.5)
for i, t in ipairs({1.7, 2, 3, 3.3}) do near(times[i], t) end
for i, db in ipairs({0, -15, -15, 0}) do near(20 * math.log(gains[i], 10), db) end
local _, edges, levels, _, warning = run(nil, {
    {start = 2.1, duration = 5}, {start = 0, duration = 2}, {start = 8, duration = 1},
})
assert(#edges == 2 and edges[1] == 1 and edges[2] == 1.5)
near(levels[1], 10 ^ (-15 / 20))
assert(warning:find("Omitted 1 release"))

local music = {first = 0, last = 10, frame = {value = 249, timescale = 25, seconds = 9.96}}
local function dialogue(finish)
    return {{start = 2, endTime = {seconds = finish}}, {start = 10, duration = 1}}
end
for _, example in ipairs({"Lua Scripts/examples/audio_ducking.lua", "Lua Scripts/examples/audio_ducking_4_1.lua"}) do
    for _, finish in ipairs({9.7, 9.8, 9.68}) do
        local calls, points, values, _, log = run(nil, dialogue(finish), example, music)
        assert(#calls == 12 and #points == 5 and #values == 4 and points[5] == 1.5)
        for i, time in ipairs({1.7, 2, finish, 9.96}) do near(points[i], time) end
        for i, db in ipairs({0, -15, -15, 0}) do near(values[i], 10 ^ (db / 20)) end
        assert(log:find("applied 4 points over 1 region at") and not log:find("Omitted"))
    end
end
local fractional = {first = 24024 / 24000, last = 264264 / 24000, original = 2.5,
                    frame = {value = 263263, timescale = 24000}}
local _, ntsc, volume = run(nil, {{start = 2, endTime = 10.82}}, nil, fractional)
near(ntsc[4], 263263 / 24000)
assert(#ntsc == 5 and #volume == 4 and volume[4] == 1 and ntsc[5] == 2.5)
local _, instant, flat = run(nil, dialogue(9.8), nil, {first = 0, last = 10, frame = music.frame, fade = 0})
assert(#instant == 3 and instant[1] == 2 and instant[2] == 9.8 and instant[3] == 1.5 and flat[2] == 1)
print("PASS both ducking entries shorten releases at and beyond the cut, including fractional frames and zero fade")

for _, finish in ipairs({9.96, 9.99, 10, 10.1}) do
    local _, points, values, _, log = run(nil, dialogue(finish), nil, music)
    assert(#values == (finish < 10 and 3 or 2) and #points == #values + 1 and points[#points] == 1.5)
    if finish < 10 then near(points[3], 9.96) end
    near(values[#values], 10 ^ (-15 / 20))
    assert(log:find("Omitted 1 release"))
end
local _, snapped, held, _, note = run(nil, dialogue(9.95), nil, {first = 0, last = 10, frame = music.frame, snapHold = 9.96})
assert(#snapped == 4 and #held == 3 and note:find("Omitted 1 release"))
near(held[3], 10 ^ (-15 / 20))
local _, none, skipped, _, omission = run(nil, {{start = 9.99, duration = 1}}, nil, music)
assert(#none == 0 and #skipped == 0 and omission:find("Skipped 1 dialogue"))
print("PASS insufficient tail and snapped holds are disclosed without overwriting the duck or targeting the next clip")

local regions = {{start = 1, duration = 1}, {start = 4, endTime = 9.8}}
local _, mixed, envelope = run(nil, regions, nil, music)
assert(#mixed == 9 and #envelope == 8 and mixed[9] == 1.5)
for i, time in ipairs({0.7, 1, 2, 2.3, 3.7, 4, 9.8, 9.96}) do near(mixed[i], time) end
for i, db in ipairs({0, -15, -15, 0, 0, -15, -15, 0}) do near(envelope[i], 10 ^ (db / 20)) end
local _, untouched, empty, reason = run("oldFrame", regions, nil, {first = 0, last = 10})
assert(#untouched == 0 and #empty == 0 and reason:find("after 0 confirmed points") and reason:find("Update the bridge"))
local _, invalid, refused, why = run("badFrame", regions, nil, {first = 0, last = 10, frame = {seconds = 10}})
assert(#invalid == 0 and #refused == 0 and why:find("Invalid last writable music frame"))
local _, inconsistent, withheld = run("badFrame", regions, nil, {
    first = 0, last = 10, frame = {value = 249, timescale = 25, seconds = 10},
})
assert(#inconsistent == 0 and #withheld == 0)
for _, fault in ipairs({"tailReadback", "tailEdge", "tailWrite", "tailKey"}) do
    local calls, points, values, err = run(fault, dialogue(9.8), nil, music)
    assert(#points == 4 and #values == ((fault == "tailWrite" or fault == "tailKey") and 4 or 3))
    assert(#calls == 3 + #values + #points and err:find("after 3 confirmed points"))
    near(points[4], 9.96)
end
print("PASS unsafe release plans stop before writing and a failed final point retains the confirmed count without retry")

-- Resolve the new helper from the Lua install layout even with a legacy or
-- customized skutil module already cached in the editor.
for _, installed in ipairs({{}, {db_to_gain = function() error("custom helper invoked") end}}) do
    package.loaded.skutil = installed
    package.loaded.skducking_4_1 = nil
    local _, points, levels = run(nil, {
        {startTime = {value = 2, timescale = 1}, duration = {value = 15, timescale = 30}},
    }, "Lua Scripts/examples/audio_ducking_4_1.lua")
    assert(#points == 5 and points[5] == 1.5 and #levels == 4)
    near(points[3], 2.5)
    near(levels[2], 10 ^ (-15 / 20))
    assert(package.loaded.skutil == installed)
end
package.loaded.skutil = u
print("PASS signed gain conversions, guarded stops, timed envelopes and independent versioned upgrades")
