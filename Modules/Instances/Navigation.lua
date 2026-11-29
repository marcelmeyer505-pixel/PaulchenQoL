local _, app = ...
local guide, read, plain = app.instances, app.ReadGameValue, app.Readable
local navigation = {}
guide.navigation = navigation

local pinType = Enum and Enum.SuperTrackingMapPinType and Enum.SuperTrackingMapPinType.TaxiNode or 2
local trackTypes = Enum and Enum.SuperTrackingType or {}
local pinTracking = trackTypes.MapPin or 6
local anchors = app.instanceNavigationAnchors
local viewers, session = {}, nil
local maxSampleAge, maxFixAge = 3, 1.5

local function number(value)
    value = plain(value)
    if type(value) == "number" and value > -math.huge and value < math.huge then return value end
end

local function distance(x, y, z)
    return math.sqrt(x * x + y * y + z * z)
end

local function setMoving(s, moving, now)
    if s.moving == moving then return end
    local wasMoving = s.moving
    s.moving, s.motionTime, s.motion = moving, now, nil
    local fix = s.fix
    if not fix then return end
    if moving and wasMoving == false then
        -- The last stationary position is the starting point for reacquiring movement.
        fix.time = now
    elseif not moving then
        if now - fix.time > maxFixAge then s.fix = nil; return end
        local ahead = math.min(now - fix.time, .35)
        fix.x, fix.y = fix.x + fix.vx * ahead, fix.y + fix.vy * ahead
    end
    fix.vx, fix.vy = 0, 0
end

local function determinant(a, b, c, d, e, f)
    return a * (d * f - e * e) - b * (b * f - c * e) + c * (b * e - c * d)
end

local function seed(floor)
    local position = guide.floors[floor] and guide.floors[floor].position
    if not position then return end
    local a, b, c, d, e, f = unpack(position)
    if not f then return (a + c) / 2, (b + d) / 2 end
    local det = a * e - b * d
    if det ~= 0 then
        return ((.5 - c) * e - (.5 - f) * b) / det, (a * (.5 - f) - d * (.5 - c)) / det
    end
end

-- Build a well-spread set by maximizing the determinant of the range geometry.
local function orderAnchors(x, y)
    local remaining, ordered = {}, {}
    for _, anchor in ipairs(anchors) do
        local dx, dy, dz = anchor[2] - x, anchor[3] - y, anchor[4] - 80
        local r = distance(dx, dy, dz)
        if r > 0 then remaining[#remaining + 1] = { anchor, dx / r, dy / r, dz / r } end
    end
    local a, b, c, d, e, f = .03, 0, 0, .03, 0, .03
    for _ = 1, math.min(18, #remaining) do
        local index, score
        for i, candidate in ipairs(remaining) do
            local _, u, v, w = unpack(candidate)
            local quality = determinant(a + u*u, b + u*v, c + u*w, d + v*v, e + v*w, f + w*w)
            if not score or quality > score then index, score = i, quality end
        end
        local anchor, u, v, w = unpack(table.remove(remaining, index))
        ordered[#ordered + 1] = anchor
        a, b, c, d, e, f = a + u*u, b + u*v, c + u*w, d + v*v, e + v*w, f + w*w
    end
    return ordered
end

local function rangeVelocity(samples, x, y, z, limit)
    local a, b, c, dx, dy, count = 0, 0, 0, 0, 0, 0
    for _, sample in ipairs(samples) do
        if sample.rate and math.abs(sample.rate) <= limit then
            local u, v = x - sample.x, y - sample.y
            local r = distance(u, v, z - sample.z)
            if r > .01 then
                u, v = u / r, v / r
                a, b, c = a + u*u, b + u*v, c + v*v
                dx, dy = dx + u * sample.rate, dy + v * sample.rate
                count = count + 1
            end
        end
    end
    local det = a*c - b*b
    if count < 3 or det <= .02 then return end
    local vx, vy = (c*dx - b*dy) / det, (a*dy - b*dx) / det
    if distance(vx, vy, 0) <= limit then return vx, vy end
end

-- Iterative least squares on sphere distances. Each equation contributes its local gradient.
local function fit(s, now)
    local samples = {}
    for _, anchor in ipairs(s.order) do
        local row = s.samples[anchor[1]]
        if row and now - row.time <= maxSampleAge and (not s.motionTime or row.time >= s.motionTime) then
            samples[#samples + 1] = row
        end
    end
    if #samples < 5 then return end
    local previous = s.fix
    local recent = previous and now - previous.time <= maxFixAge
    local advance = recent and math.min(now - previous.time, .6) or 0
    local vx, vy = recent and previous.vx or 0, recent and previous.vy or 0
    local x, y, z = s.x, s.y, 80
    if previous then x, y, z = previous.x + vx * advance, previous.y + vy * advance, previous.z end
    local limit = s.speed and math.min(25, math.max(3, s.speed * 1.6)) or 25
    local rateX, rateY
    if s.moving ~= false then rateX, rateY = rangeVelocity(samples, x, y, z, limit) end
    if rateX then vx, vy = rateX, rateY end
    local errorSize, heightError
    for iteration = 1, 7 do
        local a, b, c, d, e, f, g, h, j, squared = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        for _, sample in ipairs(samples) do
            local dt = now - sample.time
            local u, v, w = x - sample.x - vx * dt, y - sample.y - vy * dt, z - sample.z
            local range = distance(u, v, w)
            if range < .01 then return end
            u, v, w = u / range, v / range, w / range
            local residual = sample.range - range
            local weight = 1 / (1 + dt / 2)
            if iteration > 2 and math.abs(residual) > 6 then weight = weight * 6 / math.abs(residual) end
            a, b, c = a + weight*u*u, b + weight*u*v, c + weight*u*w
            d, e, f = d + weight*v*v, e + weight*v*w, f + weight*w*w
            g, h, j = g + weight*u*residual, h + weight*v*residual, j + weight*w*residual
            squared = squared + residual * residual
        end
        local det = determinant(a, b, c, d, e, f)
        if det < .00001 then return end
        local dx = ((d*f-e*e)*g + (c*e-b*f)*h + (b*e-c*d)*j) / det
        local dy = ((c*e-b*f)*g + (a*f-c*c)*h + (b*c-a*e)*j) / det
        local dz = ((b*e-c*d)*g + (b*c-a*e)*h + (a*d-b*b)*j) / det
        x, y, z = x + dx, y + dy, z + dz
        errorSize = math.sqrt(squared / #samples)
        heightError = math.sqrt(math.max(0, (a*d - b*b) / det)) * math.max(errorSize, .25)
        if distance(dx, dy, dz) < .02 then break end
    end
    if not number(x) or not number(y) or not number(z) or not errorSize or errorSize > 4
        or distance(x - s.x, y - s.y, z - 80) > 2500 then return end
    local motion = recent and s.motion
    if s.moving == false then
        vx, vy = 0, 0
        if previous and distance(x - previous.x, y - previous.y, 0) < 1 then x, y = previous.x, previous.y end
    elseif not motion or now - motion.time >= .32 then
        if motion and not rateX then
            local dt = now - motion.time
            local mx, my = (x - motion.x) / dt, (y - motion.y) / dt
            if distance(mx, my, 0) <= limit then vx, vy = .35 * vx + .65 * mx, .35 * vy + .65 * my
            else vx, vy = 0, 0 end
        end
        s.motion = {x = x, y = y, time = now}
    end
    if distance(vx, vy, 0) >= 1 then s.heading = math.atan2(vy, vx) end
    s.fix = {x = x, y = y, z = z, vx = vx, vy = vy, time = now, heightError = heightError}
end

local function savedTracking(track)
    local kind, pin = read(track.GetSuperTrackedMapPin)
    local active = read(track.GetHighestPrioritySuperTrackingType)
    local saved = { kind = kind, pin = pin, active = active }
    if active == (trackTypes.Quest or 0) then
        saved.quest = read(track.GetSuperTrackedQuestID)
    elseif active == (trackTypes.UserWaypoint or 1) then
        saved.waypoint = read(track.IsSuperTrackingUserWaypoint) == true
    elseif active == (trackTypes.Content or 4) then
        saved.content, saved.contentID = read(track.GetSuperTrackedContent)
    elseif active == (trackTypes.Vignette or 7) then
        saved.vignette = read(track.GetSuperTrackedVignette)
    end
    return saved
end

local function restore(s)
    local track, saved = s.track, s.saved
    local kind, pin = read(track.GetSuperTrackedMapPin)
    if kind ~= pinType or not s.ownedPin or pin ~= s.ownedPin then return end
    local active = read(track.GetHighestPrioritySuperTrackingType)
    if active ~= nil and active ~= pinTracking then
        read(track.ClearSuperTrackedMapPin)
        return
    end
    if saved.kind and saved.pin then read(track.SetSuperTrackedMapPin, saved.kind, saved.pin)
    else read(track.ClearSuperTrackedMapPin) end
    if saved.quest and saved.quest > 0 then read(track.SetSuperTrackedQuestID, saved.quest)
    elseif saved.waypoint then read(track.SetSuperTrackedUserWaypoint, true)
    elseif saved.content and saved.contentID then read(track.SetSuperTrackedContent, saved.content, saved.contentID)
    elseif saved.vignette then read(track.SetSuperTrackedVignette, saved.vignette) end
end

function navigation.Reset()
    local old = session
    viewers, session = {}, nil
    if old then restore(old) end
end

function navigation.Release(view)
    if not view or not viewers[view] then return end
    viewers[view] = nil
    if not next(viewers) then navigation.Reset() end
end

local function available()
    return C_SuperTrack and C_SuperTrack.GetSuperTrackedMapPin and C_SuperTrack.SetSuperTrackedMapPin
        and C_SuperTrack.ClearSuperTrackedMapPin and C_Navigation and C_Navigation.GetDistance and anchors
end

local function nextAnchor(s, now)
    for _ = 1, s.anchorCount do
        s.index = s.index % s.anchorCount + 1
        local anchor = s.order[s.index]
        if (s.retry[anchor[1]] or 0) <= now then
            local delay = s.fix and (s.moving and .10 or .17) or .28
            s.anchor, s.switchTime, s.nextRead = anchor, now, now + delay
            read(s.track.SetSuperTrackedMapPin, pinType, anchor[1])
            local kind, pin = read(s.track.GetSuperTrackedMapPin)
            s.confirmedPin = kind == pinType and pin == anchor[1]
            if s.confirmedPin then s.ownedPin = pin end
            return
        end
    end
    s.nextRead = now + .4
end

local function step(s, now)
    if s.paused or now < s.nextRead then return end
    if not s.anchor then nextAnchor(s, now); return end
    local anchor, track = s.anchor, s.track
    local kind, pin = read(track.GetSuperTrackedMapPin)
    local top = read(track.GetHighestPrioritySuperTrackingType)
    if kind == pinType and pin == anchor[1] and (not top or top == pinTracking) then
        s.confirmedPin, s.ownedPin = true, pin
        local value, readableDistance = app.comfort.Read(C_Navigation.GetDistance)
        if not readableDistance then
            s.nextRead = now + .4
            return
        end
        local range = number(value)
        local elapsed = now - s.switchTime
        if range and range > 0 then
            local fix = s.fix
            if fix and now - fix.time <= maxFixAge then
                local ahead = math.min(now - fix.time, .35)
                local expected = distance(fix.x + fix.vx * ahead - anchor[2], fix.y + fix.vy * ahead - anchor[3], fix.z - anchor[4])
                if math.abs(range - expected) > (s.moving and 12 or 7) and elapsed < .42 then
                    s.nextRead = now + .04
                    return
                end
            elseif s.lastRange and math.abs(range - s.lastRange) < .1 and elapsed < .42 then
                s.nextRead = now + .04
                return
            end
            s.lastRange = range
            local previous = s.samples[anchor[1]]
            local rate
            if previous and now - previous.time <= 2.8 and (not s.motionTime or previous.time >= s.motionTime) then
                rate = (range - previous.range) / (now - previous.time)
            end
            s.samples[anchor[1]] = {x = anchor[2], y = anchor[3], z = anchor[4], range = range, time = now, rate = rate}
            fit(s, now)
            nextAnchor(s, now)
            return
        end
    elseif s.confirmedPin and pin and (kind ~= pinType or pin ~= anchor[1]) then
        -- The player selected another pin. Leave it selected until this map is reopened.
        s.paused, s.fix = true, nil
        return
    elseif s.lastRange and kind == pinType and pin == s.ownedPin and top and top ~= pinTracking and now - s.switchTime > .45 then
        restore(s)
        s.paused, s.fix = true, nil
        return
    end
    if now - s.switchTime < .6 then
        s.nextRead = now + .08
    else
        s.retry[anchor[1]] = now + 8
        s.anchorCount = math.min(#s.order, s.anchorCount + 1)
        nextAnchor(s, now)
    end
end

local movement = CreateFrame("Frame")
app.RegisterSupported(movement, "PLAYER_STARTED_MOVING")
app.RegisterSupported(movement, "PLAYER_STOPPED_MOVING")
movement:SetScript("OnEvent", function(_, event)
    if session then
        local now = GetTime()
        session.movementEventTime = now
        setMoving(session, event == "PLAYER_STARTED_MOVING", now)
    end
end)

function navigation.Position(view, id, floor)
    if not available() or not app.comfort.Enabled("mapPlayerLocation") then
        navigation.Release(view)
        return
    end
    if session and session.id ~= id then navigation.Reset() end
    local now = GetTime()
    if not session and view then
        local x, y = seed(floor)
        if not x then return end
        local order = orderAnchors(x, y)
        session = {id = id, x = x, y = y, track = C_SuperTrack, saved = savedTracking(C_SuperTrack),
            order = order, anchorCount = math.min(9, #order), index = 0, nextRead = now, samples = {}, retry = {}}
    end
    if not session then return end
    if view then viewers[view] = true end
    local speed = number(read(GetUnitSpeed, "player"))
    session.speed = speed
    if speed and (not session.movementEventTime or now - session.movementEventTime > .25) then
        setMoving(session, speed > .05, now)
    end
    step(session, now)
    local fix = session.fix
    if not fix or session.moving ~= false and now - fix.time > maxFixAge then return end
    local ahead = math.min(now - fix.time, .35)
    return fix.x + fix.vx * ahead, fix.y + fix.vy * ahead, session.heading, fix.z, fix.heightError
end
