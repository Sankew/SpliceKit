--[[
  Audio Ducking

  Lower one connected music clip during primary-storyline dialogue.
  Pause inside the music clip on MUSIC_LANE, adjust the dB settings below
  and run lua_execute_file("examples/audio_ducking.lua") via the Python MCP server.

  Every non-gap, non-transition primary clip is treated as dialogue.
  Overlapping fades form one region. Only the selected music clip is
  automated. The bridge must support timed inspector volume writes.
  Releases shorten to the last music frame. Check the log for omitted ramps.
]]

local MUSIC_LANE = 1
local DUCK_AMOUNT = -15.0  -- dB relative to the normal level
local NORMAL_VOLUME = 0.0  -- dB (unity)
local FADE_DURATION = 0.3  -- seconds
local u = require("skutil")
if type(u.db_to_gain) ~= "function" then
    error("Use examples/audio_ducking_4_1.lua with lib/skducking_4_1.lua and reopen Final Cut Pro")
end

local duck = require("skducking_4_1")
if type(duck) ~= "table" or duck.snapshotVerified ~= true or duck.seekVerified ~= true or
        duck.boundedRelease ~= true then
    error("Update lib/skducking_4_1.lua together with this example and reopen Final Cut Pro")
end
duck(MUSIC_LANE, DUCK_AMOUNT, NORMAL_VOLUME, FADE_DURATION)
