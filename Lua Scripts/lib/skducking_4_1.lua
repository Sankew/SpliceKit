-- This module deliberately has no dependency on an installed or customized skutil.
local function finite(value)
    return type(value) == "number" and math.abs(value) < math.huge
end

local function db_to_gain(db)
    if db <= -144 then return 0 end
    return math.min(3.98, 10 ^ (db / 20))
end

local function seconds(value)
    if type(value) == "table" then
        if finite(value.value) and finite(value.timescale) and value.timescale > 0 then
            return value.value / value.timescale
        end
        value = value.seconds
    end
    assert(finite(value), "Missing or invalid clip time")
    return value
end

local function is_real_clip(clip)
    local kind = clip.type or clip.class or ""
    return not (kind:find("Transition") or kind:find("Gap"))
end

local function rejected(reply)
    return type(reply) ~= "table" or reply.error or reply.warning or reply.partial or reply.uncertain
        or reply.ok == false or reply.success == false or reply.cancelled or reply.canceled
        or (reply.status and reply.status ~= "ok")
end

local function apply(progress, MUSIC_LANE, DUCK_AMOUNT, NORMAL_VOLUME, FADE_DURATION)
    assert(finite(MUSIC_LANE) and MUSIC_LANE ~= 0 and MUSIC_LANE % 1 == 0, "Choose a connected music lane")
    assert(finite(DUCK_AMOUNT) and finite(NORMAL_VOLUME) and finite(FADE_DURATION) and FADE_DURATION >= 0,
           "Invalid gain or fade settings")
    -- Older bridges ignore unknown arguments and could set a constant gain
    -- across the entire clip. Check support before selecting or seeking.
    local version = sk.rpc("system.version", {})
    if rejected(version) or type(version.capabilities) ~= "table" or
            version.capabilities.duckingSnapshotVerified ~= true or
            version.capabilities.duckingSeekVerified ~= true or
            version.capabilities.volumeCurveVerified ~= true or
            version.capabilities.volumeAtPlayhead ~= true or
            version.capabilities.volumeKeyframeVerified ~= true then
        error("Audio ducking needs a SpliceKit bridge that can verify volume keyframes")
    end

    local state = sk.rpc("timeline.getDetailedState", {duckingLane = MUSIC_LANE})
    if rejected(state) or type(state.items) ~= "table" or state.itemCount ~= #state.items or
            type(state.playheadTime) ~= "table" or not finite(state.playheadTime.seconds) or
            type(state.sequenceHandle) ~= "string" or state.sequenceHandle == "" or
            type(state.duckingRevision) ~= "string" or state.duckingRevision == "" then
        error("Cannot read the complete primary storyline")
    end

    local function matches(reply)
        return not rejected(reply) and reply.status == "ok" and reply.sequenceHandle == state.sequenceHandle
            and reply.duckingRevision == state.duckingRevision
    end
    local music = sk.rpc("timeline.selectClipInLane", {
        lane = MUSIC_LANE, expectedSequenceHandle = state.sequenceHandle, expectedDuckingRevision = state.duckingRevision,
    })
    if not matches(music) or type(music.handle) ~= "string" or music.handle == "" or
            music.lane ~= MUSIC_LANE or not music.startTime or not music.endTime then
        error("Place the playhead over the music clip on the configured lane")
    end
    local first, last = music.startTime.seconds, music.endTime.seconds
    if not finite(first) or not finite(last) or not (first < last) then
        error("Cannot determine music clip bounds")
    end
    local last_frame
    local boundary = music.lastWritableTime
    if boundary ~= nil then
        if type(boundary) ~= "table" then error("Invalid last writable music frame") end
        last_frame = seconds(boundary)
        if last_frame < first or last_frame >= last or
                (boundary.seconds ~= nil and (not finite(boundary.seconds) or math.abs(boundary.seconds - last_frame) > 0.000001)) then
            error("Invalid last writable music frame")
        end
    end

    local clips = {}
    for _, clip in ipairs(state.items) do
        if (clip.lane or 0) == 0 and is_real_clip(clip) then
            if not (clip.startTime or clip.start or clip.offset) or not (clip.endTime or clip.duration) then
                error("Cannot determine dialogue clip bounds")
            end
            local start = seconds(clip.startTime or clip.start or clip.offset)
            local finish = clip.endTime and seconds(clip.endTime) or start + seconds(clip.duration)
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

    -- Earlier guarded bridges can still apply a fade that fits. Never guess
    -- a frame rate, probe the cut, or leave a half-written envelope on them.
    if not last_frame and FADE_DURATION > 0 then
        for _, region in ipairs(regions) do
            if region.finish < last and region.finish + FADE_DURATION >= last then
                error("Cannot verify the final music frame for a shortened release. Update the bridge or shorten the fade")
            end
        end
    end

    local normal = db_to_gain(NORMAL_VOLUME)
    local ducked = db_to_gain(NORMAL_VOLUME + DUCK_AMOUNT)
    local function move(time, restoring)
        local seek = sk.rpc("playback.seekToTime", {
            seconds = time, expectedSequenceHandle = state.sequenceHandle, expectedDuckingRevision = state.duckingRevision,
        })
        if not matches(seek) or seek.seconds ~= time or
                seek.verified ~= true or not finite(seek.actualTime) or not seek.time or
                not finite(seek.time.seconds) or math.abs(seek.time.seconds - seek.actualTime) > 0.000001 or
                (restoring and math.abs(seek.actualTime - time) > 0.000001) then
            error(restoring and "Original playhead position unconfirmed" or "Could not seek to the next ducking point")
        end
        return seek.actualTime
    end
    local function point(time, gain, after)
        if time < first or time >= last then error("Ducking point is outside the music clip") end
        -- Use host readback, including any rounding to the sequence timebase.
        local target = move(time, false)
        if not (first <= target and target < last) then error("Ducking point is outside the music clip") end
        if time == last_frame and math.abs(target - time) > 0.000001 then
            error("Final music frame unconfirmed")
        end
        -- A snapped release must never replace the ducked point at the same time.
        if after and target <= after then return nil end
        local result = sk.rpc("inspector.set", {
            property = "volume", value = gain, atPlayhead = true, clipHandle = music.handle,
            expectedPlayheadSeconds = target,
            expectedSequenceHandle = state.sequenceHandle, expectedDuckingRevision = state.duckingRevision,
        })
        if not matches(result) or result.volumeCurveVerified ~= true or
                result.property ~= "volume" or result.atPlayhead ~= true or
                result.keyframeVerified ~= true or result.clipHandle ~= music.handle or not finite(result.value) or
                math.abs(result.value - gain) > 0.000001 or
                not result.playheadTime or type(result.playheadTime.seconds) ~= "number" or
                math.abs(result.playheadTime.seconds - target) > 0.000001 or
                not (first <= result.playheadTime.seconds and result.playheadTime.seconds < last) or
                not result.localTime or not finite(result.localTime.seconds) then
            local failure = type(result) == "table" and result.error
            local reason = type(failure) == "table" and failure.message or failure
            error(type(reason) == "string" and reason or "Timed gain write or curve unconfirmed")
        end
        progress.written = progress.written + 1
        return target
    end

    local omitted, skipped = 0, 0
    for _, region in ipairs(regions) do
        if last_frame and region.start > last_frame then
            skipped = skipped + 1
        else
            if region.start > first and FADE_DURATION > 0 then
                point(math.max(first, region.start - FADE_DURATION), normal)
            end
            local held = point(region.start, ducked)
            if FADE_DURATION == 0 then
                if region.finish < last and (not last_frame or region.finish <= last_frame) then
                    point(region.finish, normal, held)
                end
            elseif region.finish >= last then
                omitted = omitted + 1
            else
                local finish = math.min(region.finish, last_frame or region.finish)
                if finish > held then held = point(finish, ducked, held) or held end
                local release = region.finish + FADE_DURATION
                if last_frame then release = math.min(release, last_frame) end
                local after = math.max(held, region.finish)
                if release <= after or not point(release, normal, after) then omitted = omitted + 1 end
            end
        end
    end
    if skipped > 0 then
        print(string.format("Skipped %d dialogue region%s with no writable music frame", skipped, skipped == 1 and "" or "s"))
    end
    if omitted > 0 then
        print(string.format("Omitted %d release ramp%s with no later writable music frame", omitted, omitted == 1 and "" or "s"))
    end
    -- After a failed point the original project or gain may no longer be live.
    -- Only restore after completing the whole envelope, using the same guard.
    if progress.written > 0 then move(state.playheadTime.seconds, true) end
    local applied = #regions - skipped
    print(string.format("Audio ducking applied %d point%s over %d region%s at %+.1f dB",
                        progress.written, progress.written == 1 and "" or "s",
                        applied, applied == 1 and "" or "s", NORMAL_VOLUME + DUCK_AMOUNT))
end

-- Remain callable by installed entry points. New entries reject a cached
-- version of the helper which predates project-bound writes or bounded releases.
return setmetatable({snapshotVerified = true, seekVerified = true, boundedRelease = true}, {__call = function(_, ...)
    local progress = {written = 0}
    local ok, reason = pcall(apply, progress, ...)
    if not ok then
        error(string.format("Ducking stopped after %d confirmed points. Inspect the curve before retrying. %s",
                            progress.written, tostring(reason)), 0)
    end
end})
