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

local function run(fault, clips)
    local calls, seeks, writes = {}, {}, {}
    sk = {}
    function sk.seek(time)
        seeks[#seeks + 1] = time
        if fault == "seek" then return {error = "cannot seek"} end
        local seek = {status = "ok", seconds = fault == "stale" and 9 or time,
                      time = {seconds = fault == "edge" and 5 or time}}
        if fault == "noTarget" then seek.time = nil end
        return seek
    end
    function sk.rpc(method, params)
        calls[#calls + 1] = method
        if method == "system.version" then
            if fault == "old" then return {} end
            return {capabilities = {volumeAtPlayhead = fault == "integer" and 1 or true}}
        elseif method == "timeline.getDetailedState" then
            return {items = clips or {
                {class = "FFAnchoredMediaComponent", lane = 0, startTime = {seconds = 2}, duration = {seconds = 1}},
                {class = "FFAnchoredGap", start = 1, duration = 8},
                {class = "FFAnchoredTransition", start = 1, duration = 8},
                {lane = -1, start = 1, duration = 8},
            }}
        elseif method == "timeline.selectClipInLane" then
            assert(params.lane == 1)
            local result = {status = "ok", handle = "obj_music", lane = 1,
                            startTime = {seconds = 1}, endTime = {seconds = 5}}
            if fault == "bounds" then result.endTime = nil end
            return result
        end
        assert(method == "inspector.set" and params.property == "volume")
        assert(params.atPlayhead == true and params.clipHandle == "obj_music")
        assert(params.expectedPlayheadSeconds == seeks[#seeks])
        writes[#writes + 1] = params.value
        assert(#seeks == #writes and seeks[#seeks] >= 1 and seeks[#seeks] < 5)
        if fault == "write" then return {error = "cannot write"} end
        local result = {status = "ok", value = params.value, atPlayhead = true, clipHandle = params.clipHandle,
                        playheadTime = {seconds = seeks[#seeks]}, localTime = {seconds = seeks[#seeks] - 1}}
        if fault == "missing" then result.localTime = nil end
        if fault == "handle" then result.clipHandle = "obj_other" end
        if fault == "constant" then result.atPlayhead = nil end
        if fault == "gain" then result.value = 0 end
        if fault == "moved" then result.playheadTime.seconds = 2.5 end
        return result
    end
    local convert = u.db_to_gain
    if fault == "oldLibrary" then u.db_to_gain = nil end
    local ok, err = pcall(dofile, "Lua Scripts/examples/audio_ducking.lua")
    u.db_to_gain = convert
    assert(ok == (fault == nil), err or fault)
    if fault ~= "oldLibrary" then assert(calls[1] == "system.version") end
    return calls, seeks, writes
end

for _, fault in ipairs({"oldLibrary", "old", "integer", "bounds", "seek", "stale", "edge", "noTarget",
                        "write", "missing", "handle", "constant", "gain", "moved"}) do
    local calls, seeks, writes = run(fault)
    if fault == "oldLibrary" then
        assert(#calls == 0 and #seeks == 0 and #writes == 0)
    elseif fault == "old" or fault == "integer" then
        assert(#calls == 1 and #seeks == 0 and #writes == 0)
    elseif fault == "bounds" then
        assert(#seeks == 0 and #writes == 0)
    elseif fault == "seek" or fault == "stale" or fault == "edge" or fault == "noTarget" then
        assert(#seeks == 1 and #writes == 0)
    else
        assert(#seeks == 1 and #writes == 1)
    end
end

local _, times, gains = run()
assert(#gains == 4)
for i, t in ipairs({1.7, 2, 3, 3.3}) do near(times[i], t) end
for i, db in ipairs({0, -15, -15, 0}) do near(20 * math.log(gains[i], 10), db) end
local _, edges, levels = run(nil, {
    {start = 2.1, duration = 5}, {start = 0, duration = 2}, {start = 8, duration = 1},
})
assert(#edges == 1 and edges[1] == 1)
near(levels[1], 10 ^ (-15 / 20))
print("PASS signed gain conversions, 14 safe stops and 2 timed envelopes")
