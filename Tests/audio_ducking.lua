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

local function run(fault, clips, example)
    local calls, seeks, writes = {}, {}, {}
    sk = {}
    function sk.seek() error("Unguarded playhead move") end
    local function seek_reply(params)
        assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
        local time = params.seconds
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
        if fault == "noReadback" then seek.actualTime = nil end
        if fault == "noTarget" then seek.time = nil end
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
                    playheadTime = {seconds = 1.5},
                    sequenceHandle = "project-A", duckingRevision = "rev-1"}
        elseif method == "playback.seekToTime" then
            return seek_reply(params)
        elseif method == "timeline.selectClipInLane" then
            assert(params.lane == 1)
            assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
            local result = {status = "ok", handle = "obj_music", lane = 1,
                            sequenceHandle = fault == "otherProject" and "project-B" or "project-A",
                            duckingRevision = "rev-1",
                            startTime = {seconds = 1}, endTime = {seconds = 5}}
            if fault == "bounds" then result.endTime = nil end
            return result
        end
        assert(method == "inspector.set" and params.property == "volume")
        assert(params.atPlayhead == true and params.clipHandle == "obj_music")
        assert(params.expectedSequenceHandle == "project-A" and params.expectedDuckingRevision == "rev-1")
        assert(params.expectedPlayheadSeconds == seeks[#seeks])
        writes[#writes + 1] = params.value
        assert(#seeks == #writes and seeks[#seeks] >= 1 and seeks[#seeks] < 5)
        if fault == "write" then return {error = "cannot write"} end
        if fault == "partial" and #writes == 2 then
            return {error = {message = "Inspect rollback", data = {partial = true}}}
        end
        local result = {status = "ok", property = "volume", value = params.value, atPlayhead = true,
                        sequenceHandle = "project-A", duckingRevision = "rev-1", volumeCurveVerified = true,
                        keyframeVerified = fault ~= "noKey", clipHandle = params.clipHandle,
                        playheadTime = {seconds = seeks[#seeks]}, localTime = {seconds = seeks[#seeks] - 1}}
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
    local ok, err = pcall(dofile, example or "Lua Scripts/examples/audio_ducking.lua")
    u.db_to_gain = convert
    assert(ok == (fault == nil), err or fault)
    if fault ~= "oldLibrary" then assert(calls[1] == "system.version") end
    return calls, seeks, writes, err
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
local _, edges, levels = run(nil, {
    {start = 2.1, duration = 5}, {start = 0, duration = 2}, {start = 8, duration = 1},
})
assert(#edges == 2 and edges[1] == 1 and edges[2] == 1.5)
near(levels[1], 10 ^ (-15 / 20))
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
