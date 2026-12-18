--[[
  Audio Ducking

  Lower one connected music clip during primary-storyline dialogue.
  Pause inside the music clip on MUSIC_LANE, adjust the dB settings below
  and run lua_execute_file("examples/audio_ducking.lua") via the Python MCP server.

  Every non-gap, non-transition primary clip is treated as dialogue.
  Overlapping fades form one region. Only the selected music clip is
  automated. The bridge must support timed inspector volume writes.
]]

local MUSIC_LANE = 1
local DUCK_AMOUNT = -15.0  -- dB relative to the normal level
local NORMAL_VOLUME = 0.0  -- dB (unity)
local FADE_DURATION = 0.3  -- seconds
local u = require("skutil")
if type(u.db_to_gain) ~= "function" then
    error("Update lib/skutil.lua together with examples/audio_ducking.lua and reopen Final Cut Pro")
end

-- Older bridges ignore unknown arguments and could set a constant gain
-- across the entire clip. Check support before selecting or seeking.
local version = sk.rpc("system.version", {})
if not version or version.error or not version.capabilities or
        version.capabilities.volumeAtPlayhead ~= true then
    error("Audio ducking needs a SpliceKit bridge with timed volume support")
end

local state = sk.rpc("timeline.getDetailedState", {})
if state and state.items and (state.itemCount or 0) > #state.items then
    state = sk.rpc("timeline.getDetailedState", {limit = state.itemCount})
end
if not state or state.error or not state.items or (state.itemCount or 0) > #state.items then
    error("Cannot read the complete primary storyline")
end

local music = sk.rpc("timeline.selectClipInLane", {lane = MUSIC_LANE})
if not music or music.error or music.status ~= "ok" or type(music.handle) ~= "string" or music.handle == "" or
        music.lane ~= MUSIC_LANE or not music.startTime or not music.endTime then
    error("Place the playhead over the music clip on the configured lane")
end
local first, last = music.startTime.seconds, music.endTime.seconds
if type(first) ~= "number" or type(last) ~= "number" or not (first < last) then
    error("Cannot determine music clip bounds")
end

local clips = {}
for _, clip in ipairs(state.items) do
    if (clip.lane or 0) == 0 and u.is_real_clip(clip) then
        if not (clip.startTime or clip.start or clip.offset) or not (clip.endTime or clip.duration) then
            error("Cannot determine dialogue clip bounds")
        end
        local start, finish = u.clip_start(clip), u.clip_end(clip)
        if start < last and finish > first and finish > start then
            table.insert(clips, {start = math.max(start, first), finish = math.min(finish, last)})
        end
    end
end

table.sort(clips, function(a, b) return a.start < b.start end)
local regions = {}
for _, clip in ipairs(clips) do
    local previous = regions[#regions]
    if previous and clip.start - previous.finish <= 2 * FADE_DURATION then
        previous.finish = math.max(previous.finish, clip.finish)
    else
        table.insert(regions, {start = clip.start, finish = clip.finish})
    end
end

local normal = u.db_to_gain(NORMAL_VOLUME)
local ducked = u.db_to_gain(NORMAL_VOLUME + DUCK_AMOUNT)
local written = 0
local function point(time, gain)
    if time < first or time >= last then return end
    local seek = sk.seek(time)
    if not seek or seek.error or seek.status ~= "ok" or seek.seconds ~= time or
            not seek.time or type(seek.time.seconds) ~= "number" then
        error("Could not seek to the next ducking point")
    end
    -- seek.seconds echoes the request. seek.time is the target rounded to the
    -- sequence timescale. The native write checks it against the actual position.
    local target = seek.time.seconds
    if not (first <= target and target < last) then error("Ducking point is outside the music clip") end
    local result = sk.rpc("inspector.set", {
        property = "volume", value = gain, atPlayhead = true, clipHandle = music.handle,
        expectedPlayheadSeconds = target,
    })
    if not result or result.error or result.status ~= "ok" or result.atPlayhead ~= true or
            result.clipHandle ~= music.handle or type(result.value) ~= "number" or
            math.abs(result.value - gain) > 0.000001 or
            not result.playheadTime or type(result.playheadTime.seconds) ~= "number" or
            math.abs(result.playheadTime.seconds - target) > 0.000001 or
            not (first <= result.playheadTime.seconds and result.playheadTime.seconds < last) or
            not result.localTime or type(result.localTime.seconds) ~= "number" then
        error("Timed gain write failed or was not confirmed after " .. written .. " points")
    end
    written = written + 1
end

for _, region in ipairs(regions) do
    if region.start > first and FADE_DURATION > 0 then
        point(math.max(first, region.start - FADE_DURATION), normal)
    end
    point(region.start, ducked)
    if FADE_DURATION > 0 then point(region.finish, ducked) end
    point(region.finish + FADE_DURATION, normal)
end
print(string.format("Audio ducking applied %d points over %d regions at %+.1f dB",
                    written, #regions, NORMAL_VOLUME + DUCK_AMOUNT))
