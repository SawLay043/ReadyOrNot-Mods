local MOD = "[OpenDoorHold]"

local function log(msg)
    pcall(function() print(string.format("%s %s\n", MOD, tostring(msg))) end)
end

-- Check SWATUnleashed native bindings before loading SDK (per SDK README).
log(string.format("startup bindings: RefV1=%s OrderV1=%s",
    type(SWATUnleashedRefV1), type(SWATUnleashedOrderV1)))

local scriptDir = assert(debug.getinfo(1, "S").source:match("^@(.+[/\\])"),
    "[OpenDoorHold] failed to resolve Scripts directory")
local SWU = dofile(scriptDir .. "SWATUnleashed.lua")
log(string.format("SWATUnleashed SDK v%s available=%s",
    tostring(SWU and SWU.version), tostring(SWU and SWU.available())))

-- ============================================================================
-- Configuration
-- ============================================================================
local CONFIG = {
    poll_active_ms            = 100,   -- Faster tick interval when in-mission with SWAT
    poll_idle_ms              = 1000,  -- Tick interval in menu/lobby/loading
    same_floor_dz             = 180.0, -- Max vertical delta (cm) for same floor
    trigger_dist              = 250.0, -- Max 2D distance (cm) from predPos for direct approach
    lookahead_sec             = 0.45,  -- Velocity lookahead (sec) to stop before the fatal funnel
    lookahead_max_cm          = 130.0, -- Clamp max 2D lookahead projection (cm)
    side_cross_path_len       = 280.0, -- Projected path segment length (cm) for hallway side-doors
    side_cross_perp_max       = 200.0, -- Max perpendicular distance (cm) from path segment to side-door
    side_cross_pred_dist      = 260.0, -- Max 2D distance (cm) from predPos for side-door crossing
    side_cross_min_dot        = -0.05, -- Door must not be behind current officer position
    multi_door_radius         = 260.0, -- Max 2D distance (cm) from predPos to gather parallel open doors
    gold_merge_dist           = 900.0, -- Merge Red+Blue into Gold when both clear nearby
    entry_door_exclude_radius = 240.0, -- Exclude all doors within this radius of the entry door
    entry_door_lock_dist      = 200.0, -- Lazy lock-on distance (cm) to identify entry door during approach
    entry_door_open_dist      = 320.0, -- Distance (cm) to detect a door transitioning closed->open on breach
    entry_door_nearest_max    = 350.0, -- Initial nearest-door distance (cm) at clear start
    entry_penetration_min     = 150.0, -- Distance (cm) past entry door to count an officer as entered
    min_move_speed            = 25.0,  -- Min 2D speed (cm/s) to require active movement
    approach_move_dot         = 0.55,  -- cos(~56 deg): advancing directly toward/across open doorway
    approach_face_dot         = 0.25,  -- cos(~75 deg): officer looking generally toward doorway
    multi_door_front_dot      = 0.15,  -- Secondary doors must be in front hemisphere of officer
    door_open_threshold       = 0.20,  -- Normalized open fraction threshold (0..1)
    door_open_angle_deg       = 18.0,  -- Minimum open angle (degrees)
    latch_duration_sec        = 25.0,  -- Respect manual player override on latched doors
    element_cooldown_sec      = 2.0,   -- Min seconds between triggers per element
    session_idle_reset_sec    = 1.5,   -- Non-clearing time before clear session resets
    aim_height_offset         = 15.0,  -- Cover point Z offset above officer capsule center
}

-- ============================================================================
-- Runtime state (scalar-only; NEVER retain UObject wrappers across ticks/maps)
-- ============================================================================
local mode = "cover"             -- "off" | "cover" | "hold"
local last_active_mode = "cover" -- restored by odh.toggle
local epoch = 0
local scheduled = false
local diag_logged = false
local clear_logged = false
local seen_activities = {}
local seen_activity_count = 0
local prev_door_open = {} -- [doorAddr] = bool (tracks closed->open transitions)

local TOAST_DURATION_MS = 2500
local toast_label = nil
local toast_epoch = 0
local toast_world_addr = nil
local toast_canvas_addr = nil
local toast_seq = 0
local toast_failed_canvas = nil

local sessions = {} -- [teamName] = { active, triggered, entered, entered_officers, last_clear_time, entry_doors, entry_door_loc, entry_dir, cooldown_until }
local latches  = {} -- [teamName] = { [doorAddr] = expireTime }

local function clear_toast_ref()
    toast_label = nil
    toast_epoch = 0
    toast_world_addr = nil
    toast_canvas_addr = nil
end

local function reset_mission_state()
    sessions = {}
    latches = {}
    prev_door_open = {}
    diag_logged = false
    clear_logged = false
    seen_activities = {}
    seen_activity_count = 0
    toast_seq = toast_seq + 1
    toast_failed_canvas = nil
    clear_toast_ref()
end

local function get_session(team)
    local s = sessions[team]
    if not s then
        s = {
            active = false,
            triggered = false,
            entered = false,
            entered_officers = {},
            last_clear_time = 0,
            entry_doors = {},
            entry_door_loc = nil,
            entry_dir = nil,
            cooldown_until = 0,
        }
        sessions[team] = s
    end
    return s
end

local function is_latched(team, doorAddr, now)
    local t = latches[team]
    if not t then return false end
    local exp = t[doorAddr]
    if not exp then return false end
    if now > exp then
        t[doorAddr] = nil
        return false
    end
    return true
end

local function set_latch(team, doorAddr, now)
    local t = latches[team]
    if not t then
        t = {}
        latches[team] = t
    end
    t[doorAddr] = now + CONFIG.latch_duration_sec
end

-- ============================================================================
-- Safe UE4SS 4.0.0 reflection & math helpers
-- ============================================================================
local function valid(obj)
    if obj == nil then return false end
    local ok, live = pcall(function() return obj:IsValid() end)
    return ok and live == true
end

local function safe_addr(obj)
    if not valid(obj) then return nil end
    local ok, addr = pcall(function() return obj:GetAddress() end)
    if ok and addr then return addr end
    return nil
end

local function same(a, b)
    local aa, bb = safe_addr(a), safe_addr(b)
    return aa ~= nil and bb ~= nil and aa == bb
end

local function safe_fullname(obj)
    if not valid(obj) then return "" end
    local ok, name = pcall(function() return obj:GetFullName() end)
    return (ok and type(name) == "string") and name or ""
end

local function safe_class_fullname(obj)
    if not valid(obj) then return "" end
    local ok, cls = pcall(function() return obj:GetClass() end)
    if ok and valid(cls) then
        return safe_fullname(cls)
    end
    return ""
end

local function finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function safe_vec(v)
    if not v then return nil end
    local ok, x, y, z = pcall(function() return v.X, v.Y, v.Z end)
    if ok and finite(x) and finite(y) and finite(z) then
        return { X = x, Y = y, Z = z }
    end
    return nil
end

local function get_prop(obj, name)
    if not valid(obj) then return false, nil end
    local ok, val = pcall(function() return obj:GetPropertyValue(name) end)
    if ok and val ~= nil then return true, val end
    local ok2, val2 = pcall(function() return obj[name] end)
    if ok2 and val2 ~= nil then return true, val2 end
    return false, nil
end

local function call_method(obj, name)
    if not valid(obj) then return false, nil end
    local ok, val = pcall(function()
        local fn = obj[name]
        if fn ~= nil then return fn(obj) end
        return nil
    end)
    if ok and val ~= nil then return true, val end
    return false, nil
end

local function to_text(val)
    if val == nil then return "nil" end
    local t = type(val)
    if t == "string" or t == "number" or t == "boolean" then return tostring(val) end
    local ok, s = pcall(function() return val:ToString() end)
    if ok and type(s) == "string" then return s end
    return tostring(val)
end

local function dist2d_sq(a, b)
    local dx = a.X - b.X
    local dy = a.Y - b.Y
    return dx * dx + dy * dy
end

local function dist2d(a, b)
    return math.sqrt(dist2d_sq(a, b))
end

local function dot2d(ax, ay, bx, by)
    return ax * bx + ay * by
end

-- ============================================================================
-- Native UClass resolution (game-thread only; re-validated each use)
-- ============================================================================
local class_cache = {}
local function get_class(path)
    local cached = class_cache[path]
    if valid(cached) then return cached end
    local ok, cls = pcall(StaticFindObject, path)
    if ok and valid(cls) then
        class_cache[path] = cls
        return cls
    end
    class_cache[path] = nil
    return nil
end

local function is_a(obj, class_path)
    if not valid(obj) then return false end
    local cls = get_class(class_path)
    local ok, res = pcall(function()
        if cls then return obj:IsA(cls) end
        return obj:IsA(class_path)
    end)
    return ok and res == true
end

-- ============================================================================
-- Local player & SwatCommandWidget resolution (same pattern as RonAIHooks)
-- ============================================================================
local function find_local_player_context()
    local local_class = get_class("/Script/Engine.LocalPlayer")
    local pawn_class  = get_class("/Script/ReadyOrNot.PlayerCharacter")
    if not local_class or not pawn_class then return nil end

    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if valid(pc) then
            local ok, local_user = pcall(function() return pc.Player end)
            if ok and valid(local_user) then
                local is_local_ok, is_local = pcall(function() return local_user:IsA(local_class) end)
                local same_pc_ok, same_pc = pcall(function() return same(local_user.PlayerController, pc) end)
                if is_local_ok and is_local and same_pc_ok and same_pc then
                    local pawn_ok, pawn = pcall(function() return pc.Pawn end)
                    if pawn_ok and valid(pawn) then
                        local is_pawn_ok, is_pawn = pcall(function() return pawn:IsA(pawn_class) end)
                        if is_pawn_ok and is_pawn then
                            local world_ok, world = pcall(function() return pawn:GetWorld() end)
                            local widget_ok, widget = pcall(function() return pawn.SwatCommandWidget end)
                            if world_ok and valid(world) and widget_ok and valid(widget) then
                                return { pawn = pawn, world = world, widget = widget }
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

-- ============================================================================
-- SWAT officer inspection: alive, team, active activity
-- ============================================================================
local function is_officer_alive(pawn)
    if not valid(pawn) then return false end
    for _, method in ipairs({ "IsDeadOrUnconscious", "IsDead", "IsIncapacitated" }) do
        local ok, res = call_method(pawn, method)
        if ok and res == true then return false end
    end
    for _, prop in ipairs({ "bIsDead", "bDead", "bIsIncapacitated" }) do
        local ok, val = get_prop(pawn, prop)
        if ok and val == true then return false end
    end
    local h_ok, health = get_prop(pawn, "Health")
    if h_ok and type(health) == "number" and health <= 0 then return false end
    return true
end

local function decode_team_value(val)
    if val == nil then return nil end
    if type(val) == "number" then
        if val == 1 then return "red" end
        if val == 2 then return "blue" end
        if val == 5 then return "gold" end
        return nil
    end
    local s = to_text(val):lower()
    if s:find("red", 1, true) then return "red" end
    if s:find("blue", 1, true) then return "blue" end
    if s:find("gold", 1, true) then return "gold" end
    return nil
end

local function resolve_officer_team(controller, pawn)
    for _, obj in ipairs({ pawn, controller }) do
        for _, method in ipairs({ "GetTeam", "GetTeamType", "GetSwatTeam" }) do
            local ok, val = call_method(obj, method)
            if ok then
                local t = decode_team_value(val)
                if t then return t end
            end
        end
        for _, prop in ipairs({ "TeamType", "SwatTeam", "CurrentTeam", "SquadTeam", "Team" }) do
            local ok, val = get_prop(obj, prop)
            if ok then
                local t = decode_team_value(val)
                if t then return t end
            end
        end
    end
    return "gold"
end

local function is_activity_running(act)
    if not valid(act) then return false end
    for _, method in ipairs({ "IsRunning", "IsActive", "IsInProgress" }) do
        local ok, res = call_method(act, method)
        if ok and type(res) == "boolean" then return res end
    end
    for _, prop in ipairs({ "bIsRunning", "bActivityActive", "bActive", "bStarted" }) do
        local ok, val = get_prop(act, prop)
        if ok and type(val) == "boolean" then return val end
    end
    return false
end

local function get_active_activity(controller)
    if not valid(controller) then return nil, "invalid_controller" end

    -- 1. Direct getter on controller
    for _, method in ipairs({ "GetCurrentActivity", "GetActiveActivity" }) do
        local ok, act = call_method(controller, method)
        if ok and valid(act) then return act, "controller:" .. method end
    end

    -- 2. Direct property on controller
    for _, prop in ipairs({ "CurrentActivity", "ActiveActivity" }) do
        local ok, act = get_prop(controller, prop)
        if ok and valid(act) then return act, "controller." .. prop end
    end

    -- 3. ActivityManager component/object
    local mgr = nil
    local m_ok, m_val = call_method(controller, "GetActivityManager")
    if m_ok and valid(m_val) then
        mgr = m_val
    else
        local mp_ok, mp_val = get_prop(controller, "ActivityManager")
        if mp_ok and valid(mp_val) then mgr = mp_val end
    end

    if valid(mgr) then
        for _, method in ipairs({ "GetCurrentActivity", "GetActiveActivity" }) do
            local ok, act = call_method(mgr, method)
            if ok and valid(act) then return act, "mgr:" .. method end
        end
        for _, prop in ipairs({ "CurrentActivity", "ActiveActivity" }) do
            local ok, act = get_prop(mgr, prop)
            if ok and valid(act) then return act, "mgr." .. prop end
        end
        for _, arr_prop in ipairs({ "ActivityStack", "Activities" }) do
            local ok, arr = get_prop(mgr, arr_prop)
            if ok and arr ~= nil then
                local top = nil
                pcall(function()
                    arr:ForEach(function(_, elem)
                        local candidate = elem:get()
                        if valid(candidate) then top = candidate end
                    end)
                end)
                if valid(top) then return top, "mgr." .. arr_prop end
            end
        end
    end

    -- 4. Fallback: check named clear activity properties directly on controller
    for _, prop in ipairs({
        "MoveAndClearActivity", "ClearRoomActivity", "BreachAndClearActivity",
        "OpenDoorAndClearActivity", "ClearActivity"
    }) do
        local ok, act = get_prop(controller, prop)
        if ok and valid(act) and is_activity_running(act) then
            return act, "controller." .. prop
        end
    end

    return nil, "none"
end

local NON_CLEAR_TOKENS = {
    "cover", "hold", "stack", "fallin", "fall_in", "search",
    "arrest", "report", "restrain", "wedge", "mirror", "wand", "lockpick", "disarm"
}

local function is_clear_activity(act)
    if not valid(act) then return false, "" end
    local full = (safe_fullname(act) .. " " .. safe_class_fullname(act)):lower()
    if full == " " or full == "" then return false, "" end
    for _, tok in ipairs(NON_CLEAR_TOKENS) do
        if full:find(tok, 1, true) then
            return false, full
        end
    end
    if full:find("clear", 1, true) or full:find("breach", 1, true) then
        return true, full
    end
    return false, full
end

local function get_actor_location(actor)
    if not valid(actor) then return nil end
    local ok, raw = pcall(function() return actor:K2_GetActorLocation() end)
    if ok then
        local v = safe_vec(raw)
        if v then return v end
    end
    local rok, root = pcall(function() return actor.RootComponent end)
    if rok and valid(root) then
        local cok, craw = pcall(function() return root:K2_GetComponentLocation() end)
        if cok then
            local v = safe_vec(craw)
            if v then return v end
        end
    end
    return nil
end

local function get_pawn_kinematics(pawn)
    local loc = get_actor_location(pawn)
    if not loc then return nil end

    local vel = { X = 0, Y = 0, Z = 0 }
    local vel_ok, raw_vel = pcall(function() return pawn:GetVelocity() end)
    if vel_ok then
        local v = safe_vec(raw_vel)
        if v then vel = v end
    else
        local cm_ok, cm = get_prop(pawn, "CharacterMovement")
        if cm_ok and valid(cm) then
            local cv_ok, raw_cv = get_prop(cm, "Velocity")
            if cv_ok then
                local v = safe_vec(raw_cv)
                if v then vel = v end
            end
        end
    end

    local fwd = { X = 1, Y = 0, Z = 0 }
    local fwd_ok, raw_fwd = pcall(function() return pawn:GetActorForwardVector() end)
    if fwd_ok then
        local f = safe_vec(raw_fwd)
        if f then fwd = f end
    end

    return { loc = loc, vel = vel, fwd = fwd }
end

-- ============================================================================
-- Door scanning & open-state detection
-- ============================================================================
local function is_door_open(door)
    if not valid(door) then return false, "invalid" end

    -- Broken / destroyed doors are always open
    for _, prop in ipairs({ "bDoorBroken", "bBroken", "bDestroyed", "bIsDestroyed" }) do
        local ok, val = get_prop(door, prop)
        if ok and val == true then return true, prop end
    end

    -- Explicit IsOpen() method
    local io_ok, io_val = pcall(function() return door:IsOpen() end)
    if io_ok and type(io_val) == "boolean" then
        return io_val, "IsOpen()"
    end

    -- Explicit bIsOpen boolean
    local bo_ok, bo_val = get_prop(door, "bIsOpen")
    if bo_ok and type(bo_val) == "boolean" then
        return bo_val, "bIsOpen"
    end

    -- Open fraction / percentage floats
    for _, prop in ipairs({ "OpenCloseAmount", "CurrentOpenPercentage", "OpenPercentage", "OpenAmount" }) do
        local ok, val = get_prop(door, prop)
        if ok and type(val) == "number" and finite(val) then
            local abs_v = math.abs(val)
            -- Handle both 0..1 normalized and 0..100 / degree scales
            if abs_v > 1.5 then
                return abs_v >= CONFIG.door_open_angle_deg, string.format("%s=%.2f", prop, val)
            else
                return abs_v >= CONFIG.door_open_threshold, string.format("%s=%.2f", prop, val)
            end
        end
    end

    -- Door angle floats
    for _, prop in ipairs({ "CurrentDoorAngle", "DoorAngle", "CurrentAngle" }) do
        local ok, val = get_prop(door, prop)
        if ok and type(val) == "number" and finite(val) then
            return math.abs(val) >= CONFIG.door_open_angle_deg, string.format("%s=%.1f", prop, val)
        end
    end

    -- Door without a leaf
    local hd_ok, has_door = get_prop(door, "bHasDoor")
    if hd_ok and has_door == false then
        return true, "bHasDoor=false"
    end

    -- DoorState / CurrentDoorState enum
    for _, prop in ipairs({ "DoorState", "CurrentDoorState" }) do
        local ok, val = get_prop(door, prop)
        if ok and val ~= nil then
            if type(val) == "number" then
                return val ~= 0, string.format("%s=%d", prop, val)
            else
                local s = to_text(val):lower()
                if s:find("open", 1, true) or s:find("broken", 1, true) then
                    return true, prop .. "=" .. s
                elseif s:find("close", 1, true) or s:find("lock", 1, true) or s:find("wedge", 1, true) then
                    return false, prop .. "=" .. s
                end
            end
        end
    end

    -- Pure DoorwayWithoutDoor (archway with no Door subclass)
    if is_a(door, "/Script/ReadyOrNot.DoorwayWithoutDoor") and not is_a(door, "/Script/ReadyOrNot.Door") then
        return true, "DoorwayWithoutDoor"
    end

    return false, "unknown_closed"
end

local function collect_valid_world_addrs(world)
    local addrs = {}
    local w_addr = safe_addr(world)
    if w_addr then addrs[w_addr] = true end

    -- Ready or Not places doors in streamed sublevels (e.g. RoN_Gas_Core),
    -- where UE4SS actor:GetWorld() returns the sublevel's UWorld rather than
    -- the persistent mission UWorld. Collect all visible streamed sublevel worlds.
    pcall(function()
        local streams = world.StreamingLevels
        if streams ~= nil then
            streams:ForEach(function(_, elem)
                local stream = elem:get()
                if valid(stream) then
                    local vis_ok, vis = pcall(function() return stream:IsLevelVisible() end)
                    if not vis_ok or vis == true then
                        local lvl_ok, lvl = pcall(function() return stream:GetLoadedLevel() end)
                        if lvl_ok and valid(lvl) then
                            local o_ok, outer = pcall(function() return lvl:GetOuter() end)
                            if o_ok then
                                local oa = safe_addr(outer)
                                if oa then addrs[oa] = true end
                            end
                            local lw_ok, lw = pcall(function() return lvl:GetWorld() end)
                            if lw_ok then
                                local lwa = safe_addr(lw)
                                if lwa then addrs[lwa] = true end
                            end
                        end
                    end
                end
            end)
        end
    end)

    return addrs
end

local function is_actor_in_mission_world(actor, world, valid_worlds, fullname)
    local w_ok, aw = pcall(function() return actor:GetWorld() end)
    local aw_addr = w_ok and safe_addr(aw) or nil
    if aw_addr and valid_worlds[aw_addr] then
        return true, "world"
    end
    -- Check ULevel.OwningWorld on the actor's outer level
    local o_ok, outer_lvl = pcall(function() return actor:GetOuter() end)
    if o_ok and valid(outer_lvl) then
        local ow_ok, ow = pcall(function() return outer_lvl.OwningWorld end)
        if ow_ok and same(ow, world) then
            return true, "owning_world"
        end
    end
    -- Fallback: placed actor in a live streamed PersistentLevel (excludes CDOs/templates)
    if aw_addr ~= nil and fullname:find(":PersistentLevel.", 1, true) then
        return true, "persistent_level"
    end
    return false, "foreign"
end

local function summarize_door_props(actor)
    local parts = {}
    for _, prop in ipairs({ "bIsOpen", "OpenCloseAmount", "CurrentOpenPercentage", "DoorState", "bDoorBroken", "bIsLocked", "bHasDoor" }) do
        local ok, val = get_prop(actor, prop)
        if ok then
            parts[#parts + 1] = prop .. "=" .. to_text(val)
        end
    end
    local io_ok, io_val = pcall(function() return actor:IsOpen() end)
    if io_ok and type(io_val) == "boolean" then
        parts[#parts + 1] = "IsOpen()=" .. tostring(io_val)
    end
    return table.concat(parts, ",")
end

local function collect_world_doors(world, include_prop_summary)
    local doors = {}
    local seen = {}
    local valid_worlds = collect_valid_world_addrs(world)
    local stats = { raw = 0, cdo = 0, world_ok = 0, loc_ok = 0, open = 0 }

    for _, cls_name in ipairs({ "DoorwayWithoutDoor", "Door", "BaseDoor" }) do
        for _, actor in ipairs(FindAllOf(cls_name) or {}) do
            if valid(actor) then
                local addr = safe_addr(actor)
                if addr and not seen[addr] then
                    seen[addr] = true
                    stats.raw = stats.raw + 1
                    local fullname = safe_fullname(actor)
                    if fullname:find("Default__", 1, true) or fullname:find("/Script/", 1, true) then
                        stats.cdo = stats.cdo + 1
                    else
                        local in_world = is_actor_in_mission_world(actor, world, valid_worlds, fullname)
                        if in_world then
                            stats.world_ok = stats.world_ok + 1
                            local loc = get_actor_location(actor)
                            if loc then
                                stats.loc_ok = stats.loc_ok + 1
                                local open, reason = is_door_open(actor)
                                if open then stats.open = stats.open + 1 end
                                doors[#doors + 1] = {
                                    addr   = addr,
                                    loc    = loc,
                                    open   = open,
                                    reason = reason,
                                    name   = fullname,
                                    props  = include_prop_summary and summarize_door_props(actor) or nil,
                                }
                            end
                        end
                    end
                end
            end
        end
    end

    return doors, stats
end

-- ============================================================================
-- Approach detection, velocity lookahead, side-door crossing & entry-door gate
-- (No reflected raytrace calls like LineOfSightTo -- pure safe geometry only)
-- ============================================================================
local function predict_pos_2d(officer)
    local speed2d = math.sqrt(officer.vel.X * officer.vel.X + officer.vel.Y * officer.vel.Y)
    if speed2d < CONFIG.min_move_speed then
        return officer.loc.X, officer.loc.Y, speed2d, 0.0, 0.0
    end
    local vx, vy = officer.vel.X / speed2d, officer.vel.Y / speed2d
    local proj = math.min(speed2d * CONFIG.lookahead_sec, CONFIG.lookahead_max_cm)
    return officer.loc.X + vx * proj, officer.loc.Y + vy * proj, speed2d, vx, vy
end

local function is_in_front_hemisphere(officer, door, min_dot)
    local dx = door.loc.X - officer.loc.X
    local dy = door.loc.Y - officer.loc.Y
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 1.0 then return false end
    local ndx, ndy = dx / d, dy / d

    local speed2d = math.sqrt(officer.vel.X * officer.vel.X + officer.vel.Y * officer.vel.Y)
    if speed2d >= CONFIG.min_move_speed then
        local vx, vy = officer.vel.X / speed2d, officer.vel.Y / speed2d
        if dot2d(vx, vy, ndx, ndy) >= min_dot then return true end
    end

    local flen = math.sqrt(officer.fwd.X * officer.fwd.X + officer.fwd.Y * officer.fwd.Y)
    if flen > 0.01 then
        local fx, fy = officer.fwd.X / flen, officer.fwd.Y / flen
        if dot2d(fx, fy, ndx, ndy) >= min_dot then return true end
    end

    return false
end

local function is_approaching_door(officer, door)
    if math.abs(door.loc.Z - officer.loc.Z) >= CONFIG.same_floor_dz then
        return false, nil, nil
    end

    local predX, predY, speed2d, vx, vy = predict_pos_2d(officer)
    if speed2d < CONFIG.min_move_speed then
        return false, nil, nil
    end

    local cdx = door.loc.X - officer.loc.X
    local cdy = door.loc.Y - officer.loc.Y
    local cur_d = math.sqrt(cdx * cdx + cdy * cdy)
    if cur_d < 1.0 then
        return false, cur_d, nil
    end

    local pdx = door.loc.X - predX
    local pdy = door.loc.Y - predY
    local pred_d = math.sqrt(pdx * pdx + pdy * pdy)

    local ndx, ndy = cdx / cur_d, cdy / cur_d
    local move_dot = dot2d(vx, vy, ndx, ndy)

    -- 1. Direct approach (with velocity lookahead to stop before the fatal funnel)
    if pred_d <= CONFIG.trigger_dist and move_dot > CONFIG.approach_move_dot then
        local face_ok = true
        local flen = math.sqrt(officer.fwd.X * officer.fwd.X + officer.fwd.Y * officer.fwd.Y)
        if flen > 0.01 then
            local fx, fy = officer.fwd.X / flen, officer.fwd.Y / flen
            if dot2d(fx, fy, ndx, ndy) < CONFIG.approach_face_dot then
                face_ok = false
            end
        end
        if face_ok then
            return true, pred_d, "direct"
        end
    end

    -- 2. Hallway side-door crossing: moving past an open side doorway at 70-90 deg
    if move_dot >= CONFIG.side_cross_min_dot and pred_d <= CONFIG.side_cross_pred_dist then
        local t = dot2d(cdx, cdy, vx, vy)
        local t_clamped = math.max(0.0, math.min(CONFIG.side_cross_path_len, t))
        local qx = officer.loc.X + vx * t_clamped
        local qy = officer.loc.Y + vy * t_clamped
        local perp_dx = door.loc.X - qx
        local perp_dy = door.loc.Y - qy
        local perp_d = math.sqrt(perp_dx * perp_dx + perp_dy * perp_dy)
        if perp_d <= CONFIG.side_cross_perp_max then
            return true, pred_d, "side_cross"
        end
    end

    return false, pred_d, nil
end

local function extract_activity_entry_door(officers)
    for _, off in ipairs(officers) do
        if valid(off.act) then
            for _, prop in ipairs({ "Door", "TargetDoor", "BreachDoor", "Doorway", "CurrentDoor", "StackedDoor" }) do
                local ok, val = get_prop(off.act, prop)
                if ok and valid(val) then
                    local addr = safe_addr(val)
                    local loc = get_actor_location(val)
                    if addr and loc then
                        return addr, loc, "act." .. prop, safe_fullname(val)
                    end
                end
            end
        end
    end
    return nil, nil, nil, nil
end

local function lock_entry_door(session, entry_addr, entry_loc, officers, doors, ref_vel)
    session.entry_doors = {}
    session.entry_doors[entry_addr] = true
    session.entry_door_loc = { X = entry_loc.X, Y = entry_loc.Y, Z = entry_loc.Z }
    session.entry_dir = nil

    -- Compute entry direction from element centroid (approach side) -> entry door
    local cx, cy = 0, 0
    for _, off in ipairs(officers) do
        cx = cx + off.loc.X
        cy = cy + off.loc.Y
    end
    cx, cy = cx / #officers, cy / #officers

    local ex_dx = entry_loc.X - cx
    local ex_dy = entry_loc.Y - cy
    local ex_len = math.sqrt(ex_dx * ex_dx + ex_dy * ex_dy)
    if ex_len >= 35.0 then
        session.entry_dir = { X = ex_dx / ex_len, Y = ex_dy / ex_len }
    elseif ref_vel then
        local vl = math.sqrt(ref_vel.X * ref_vel.X + ref_vel.Y * ref_vel.Y)
        if vl >= CONFIG.min_move_speed then
            session.entry_dir = { X = ref_vel.X / vl, Y = ref_vel.Y / vl }
        end
    end

    -- Exclude ALL doors within entry_door_exclude_radius (240 cm) of the entry door
    -- so double-doors and adjacent entrance frames never conflict with the entry door.
    local excluded = 1
    for _, door in ipairs(doors) do
        if door.addr ~= entry_addr
            and math.abs(door.loc.Z - entry_loc.Z) < CONFIG.same_floor_dz
            and dist2d(entry_loc, door.loc) <= CONFIG.entry_door_exclude_radius then
            session.entry_doors[door.addr] = true
            excluded = excluded + 1
        end
    end
    return excluded
end

-- Attempts to identify and lock the entry door for a clear session.
-- Called at session start AND lazily on subsequent ticks until locked.
local function try_lock_entry_door(session, officers, doors, newly_opened, is_initial)
    if session.entry_door_loc ~= nil then return nil, 0, nil end
    if #officers == 0 or #doors == 0 then return nil, 0, nil end

    -- 1. Direct door property on TeamBreachAndClearActivity
    local entry_addr, entry_loc, entry_src, entry_name = extract_activity_entry_door(officers)
    if entry_addr and entry_loc then
        local ex = lock_entry_door(session, entry_addr, entry_loc, officers, doors, nil)
        return entry_src, ex, entry_name
    end

    -- 2. A door that just transitioned closed->open right next to a clearing officer
    if newly_opened and #newly_opened > 0 then
        local best_door, best_d, best_vel = nil, CONFIG.entry_door_open_dist, nil
        for _, door in ipairs(newly_opened) do
            for _, off in ipairs(officers) do
                if math.abs(door.loc.Z - off.loc.Z) < CONFIG.same_floor_dz then
                    local d = dist2d(off.loc, door.loc)
                    if d < best_d then
                        best_d = d
                        best_door = door
                        best_vel = off.vel
                    end
                end
            end
        end
        if best_door then
            local ex = lock_entry_door(session, best_door.addr, best_door.loc, officers, doors, best_vel)
            return "breach_open", ex, best_door.name
        end
    end

    -- 3. At initial session start: nearest door to centroid within entry_door_nearest_max (350 cm)
    if is_initial then
        local cx, cy, cz = 0, 0, 0
        for _, off in ipairs(officers) do
            cx = cx + off.loc.X
            cy = cy + off.loc.Y
            cz = cz + off.loc.Z
        end
        cx, cy, cz = cx / #officers, cy / #officers, cz / #officers
        local centroid = { X = cx, Y = cy, Z = cz }
        local best_door, best_d = nil, CONFIG.entry_door_nearest_max
        for _, door in ipairs(doors) do
            if math.abs(door.loc.Z - cz) < CONFIG.same_floor_dz then
                local cd = dist2d(centroid, door.loc)
                if cd < best_d then
                    best_d = cd
                    best_door = door
                end
            end
        end
        if best_door then
            local ex = lock_entry_door(session, best_door.addr, best_door.loc, officers, doors, nil)
            return "nearest_start", ex, best_door.name
        end
    end

    -- 4. Lazy lock-on: first door any clearing officer comes within entry_door_lock_dist (200 cm) of
    local best_door, best_d, best_vel = nil, CONFIG.entry_door_lock_dist, nil
    for _, off in ipairs(officers) do
        for _, door in ipairs(doors) do
            if math.abs(door.loc.Z - off.loc.Z) < CONFIG.same_floor_dz then
                local d = dist2d(off.loc, door.loc)
                if d < best_d then
                    best_d = d
                    best_door = door
                    best_vel = off.vel
                end
            end
        end
    end
    if best_door then
        local ex = lock_entry_door(session, best_door.addr, best_door.loc, officers, doors, best_vel)
        return "lazy_approach", ex, best_door.name
    end

    return nil, 0, nil
end

-- Returns (element_ready, entered_count, entered_list).
-- NEVER defaults to ready when entry_door_loc is nil!
-- Arms once >= min(2, #officers) cross >= 150 cm past entry door and latches
-- session.entered = true (and per-officer entered state) so U-turn rooms never un-enter.
local function compute_entry_progress(session, officers)
    if not session.entry_door_loc then
        return false, 0, {}
    end

    local entry = session.entry_door_loc
    local dir = session.entry_dir
    local entered_list = {}

    for _, off in ipairs(officers) do
        local pen
        if dir then
            pen = dot2d(off.loc.X - entry.X, off.loc.Y - entry.Y, dir.X, dir.Y)
        else
            pen = dist2d(off.loc, entry)
        end
        if pen >= CONFIG.entry_penetration_min and off.addr then
            session.entered_officers[off.addr] = true
        end
        if off.addr and session.entered_officers[off.addr] then
            entered_list[#entered_list + 1] = off
        end
    end

    local entered_count = #entered_list
    local required = math.min(2, #officers)
    if entered_count >= required then
        session.entered = true
    end

    return session.entered == true, entered_count, entered_list
end

local function is_entry_door_for(team, doorAddr)
    if team == "gold" then
        return (sessions.gold and sessions.gold.entry_doors[doorAddr])
            or (sessions.red  and sessions.red.entry_doors[doorAddr])
            or (sessions.blue and sessions.blue.entry_doors[doorAddr])
            or false
    end
    local s = sessions[team]
    return (s and s.entry_doors[doorAddr]) or false
end

local function is_latched_for(team, doorAddr, now)
    if is_latched(team, doorAddr, now) then return true end
    if team ~= "gold" and is_latched("gold", doorAddr, now) then return true end
    if team == "gold" and (is_latched("red", doorAddr, now) or is_latched("blue", doorAddr, now)) then
        return true
    end
    return false
end

local function make_cover_point(door, refZ)
    return { X = door.loc.X, Y = door.loc.Y, Z = refZ + CONFIG.aim_height_offset }
end

local function min_dist_to_door(sub_officers, door)
    local best = math.huge
    for _, off in ipairs(sub_officers) do
        local d = dist2d(off.loc, door.loc)
        if d < best then best = d end
    end
    return best
end

local TEAM_ENUM = { red = 1, blue = 2, gold = 5 }

local function compute_officers_centroid(sub_officers)
    local cx, cy, cz = 0.0, 0.0, 0.0
    local n = #sub_officers
    if n == 0 then return nil end
    for _, off in ipairs(sub_officers) do
        cx = cx + off.loc.X
        cy = cy + off.loc.Y
        cz = cz + off.loc.Z
    end
    return { X = cx / n, Y = cy / n, Z = cz / n }
end

-- Verifies that `target`'s reflected `GiveHoldCommand` UFunction takes exactly 1
-- non-return parameter (ETeamType) before invoking it, preventing any signature mismatch.
local function has_single_param_give_hold(target)
    if not valid(target) then return false end
    local ok, cls = pcall(function() return target:GetClass() end)
    if not (ok and valid(cls)) then return false end
    local found_fn = nil
    pcall(function()
        cls:ForEachFunction(function(fn)
            if found_fn then return end
            local fname = safe_fullname(fn)
            local short = fname:match("([^:]+)$") or fname
            if short == "GiveHoldCommand" then
                found_fn = fn
            end
        end)
    end)
    if not valid(found_fn) then return false end

    local param_count = 0
    local scan_ok = pcall(function()
        found_fn:ForEachProperty(function(prop)
            local pname = safe_fullname(prop)
            local short = pname:match("([^:]+)$") or pname
            if short ~= "ReturnValue" then
                param_count = param_count + 1
            end
        end)
    end)
    return scan_ok and param_count == 1
end

local function try_give_hold_command(world, widget, team_name)
    local team_enum = TEAM_ENUM[team_name]
    if not team_enum then return false, "invalid_team" end

    -- 1. Try SwatCommandWidget:GiveHoldCommand(ETeamType)
    if valid(widget) and has_single_param_give_hold(widget) then
        local ok = pcall(function() widget:GiveHoldCommand(team_enum) end)
        if ok then return true, "widget:GiveHoldCommand" end
    end

    -- 2. Try same-world SWATManager:GiveHoldCommand(ETeamType)
    if valid(world) then
        for _, mgr in ipairs(FindAllOf("SWATManager") or {}) do
            if valid(mgr) then
                local w_ok, mw = pcall(function() return mgr:GetWorld() end)
                if w_ok and same(mw, world) and has_single_param_give_hold(mgr) then
                    local ok = pcall(function() mgr:GiveHoldCommand(team_enum) end)
                    if ok then return true, "SWATManager:GiveHoldCommand" end
                end
            end
        end
    end

    return false, "unavailable"
end

local function issue_long_team_hold(world, widget, long_team, long_officers)
    local hold_ok, hold_method = try_give_hold_command(world, widget, long_team)
    if hold_ok then
        return true, hold_method
    end

    -- Clean fallback: SWU.issue("move", ...) to long_team's current centroid cancels
    -- TeamBreachAndClearActivity via SWATUnleashed's C++ API and drops long_team into
    -- native Hold/idle scanning without forcing them to stare at a wall.
    local centroid = compute_officers_centroid(long_officers)
    if not centroid then return false, "no_centroid" end
    local ok_mv, st_mv = SWU.issue("move", {
        widget = widget,
        team   = long_team,
        point  = centroid,
    })
    return ok_mv == true, "swu_move:" .. tostring(st_mv)
end

local function issue_hold_for_element(world, widget, team, officers, entered_count, nearby_doors, trigger_officer, now, trigger_mode)
    if not SWU.available() then return false end
    if #nearby_doors == 0 or #officers == 0 then return false end

    local refZ = trigger_officer.loc.Z
    local any_ok = false
    local mode_tag = tostring(trigger_mode or "direct")

    if mode == "hold" then
        -- Native HOLD mode: halt the triggering clearing element directly via
        -- reflection-verified GiveHoldCommand(ETeamType) (with SWU move-to-centroid fallback)
        -- so officers automatically rotate and cover open angles.
        local ok_hold, hold_method = issue_long_team_hold(world, widget, team, officers)
        any_ok = (ok_hold == true)
        log(string.format("HOLD-NATIVE team=%s mode=%s method=%s entered=%d/%d ok=%s door=%s",
            team, mode_tag, tostring(hold_method), entered_count or 0, #officers,
            tostring(ok_hold), nearby_doors[1].name))
    else
    -- Partition Gold into Red and Blue sub-elements for Split-Sector Security
    local red_officers, blue_officers = {}, {}
    if team == "gold" then
        for _, off in ipairs(officers) do
            if off.team == "red" then red_officers[#red_officers + 1] = off
            elseif off.team == "blue" then blue_officers[#blue_officers + 1] = off end
        end
    end
    local has_both_subteams = (team == "gold" and #red_officers > 0 and #blue_officers > 0)

    if has_both_subteams and #nearby_doors == 1 then
        -- Split-Sector Security (1 open door, Gold with both Red & Blue):
        -- Closer sub-element covers door1 via team-level cover; other sub-element gets
        -- native HOLD (or SWU move-to-centroid fallback) so they scan open angles/balconies.
        local d_red = min_dist_to_door(red_officers, nearby_doors[1])
        local d_blue = min_dist_to_door(blue_officers, nearby_doors[1])
        local door_team, long_team, long_officers
        if d_red < d_blue or (d_red == d_blue and trigger_officer.team == "red") then
            door_team, long_team, long_officers = "red", "blue", blue_officers
        else
            door_team, long_team, long_officers = "blue", "red", red_officers
        end

        local door1_pt = make_cover_point(nearby_doors[1], refZ)

        local ok_door, st_door = SWU.issue("cover", {
            widget = widget,
            team   = door_team,
            mode   = "temporary",
            point  = door1_pt,
        })
        local ok_long, long_method = issue_long_team_hold(world, widget, long_team, long_officers)
        any_ok = (ok_door == true) or (ok_long == true)
        log(string.format("HOLD-SPLIT-SECTOR team=gold mode=%s door_team=%s(ok=%s,%s) long_team=%s(ok=%s,method=%s) entered=%d/%d door=%s",
            mode_tag, door_team, tostring(ok_door), tostring(st_door),
            long_team, tostring(ok_long), tostring(long_method),
            entered_count or 0, #officers, nearby_doors[1].name))
    elseif has_both_subteams and #nearby_doors >= 2 then
        -- Split-Sector Security (2+ open doors, Gold with both Red & Blue):
        -- Assign closer sub-element to door1 and other sub-element to door2 via team-level cover.
        local d_red = min_dist_to_door(red_officers, nearby_doors[1])
        local d_blue = min_dist_to_door(blue_officers, nearby_doors[1])
        local door1_team, door2_team
        if d_red < d_blue or (d_red == d_blue and trigger_officer.team == "red") then
            door1_team, door2_team = "red", "blue"
        else
            door1_team, door2_team = "blue", "red"
        end

        local pt1 = make_cover_point(nearby_doors[1], refZ)
        local pt2 = make_cover_point(nearby_doors[2], refZ)
        local ok_d1, st_d1 = SWU.issue("cover", {
            widget = widget,
            team   = door1_team,
            mode   = "temporary",
            point  = pt1,
        })
        local ok_d2, st_d2 = SWU.issue("cover", {
            widget = widget,
            team   = door2_team,
            mode   = "temporary",
            point  = pt2,
        })
        any_ok = (ok_d1 == true) or (ok_d2 == true)

        -- If 3+ doors and 3+ officers, split 1 officer from a sub-element with >=2 officers to door3
        if #nearby_doors >= 3 and #officers >= 3 then
            local best_off, best_d = nil, math.huge
            for _, off in ipairs(officers) do
                local sub_count = (off.team == "red") and #red_officers or #blue_officers
                if sub_count >= 2 and valid(off.pawn) then
                    local d = dist2d(off.loc, nearby_doors[3].loc)
                    if d < best_d then
                        best_d = d
                        best_off = off
                    end
                end
            end
            if best_off then
                local pt3 = make_cover_point(nearby_doors[3], refZ)
                local ok_d3, st_d3 = SWU.issue("cover", {
                    widget  = widget,
                    team    = best_off.team,
                    officer = best_off.pawn,
                    mode    = "temporary",
                    point   = pt3,
                })
                if ok_d3 then any_ok = true end
                log(string.format("HOLD-SPLIT team=gold door#3 sub=%s ok=%s status=%s",
                    tostring(best_off.team), tostring(ok_d3), tostring(st_d3)))
            end
        end

        log(string.format("HOLD-SPLIT-DOORS team=gold mode=%s doors=%d entered=%d/%d door1_team=%s(ok=%s,%s) door2_team=%s(ok=%s,%s)",
            mode_tag, #nearby_doors, entered_count or 0, #officers,
            door1_team, tostring(ok_d1), tostring(st_d1),
            door2_team, tostring(ok_d2), tostring(st_d2)))
    elseif #nearby_doors == 1 or #officers == 1 then
        -- Single sub-element (Red/Blue, or Gold with only one sub-element alive) on 1 door
        local pt1 = make_cover_point(nearby_doors[1], refZ)
        local ok, status = SWU.issue("cover", {
            widget = widget,
            team   = team,
            mode   = "temporary",
            point  = pt1,
        })
        any_ok = ok
        log(string.format("HOLD team=%s mode=%s doors=1 entered=%d/%d ok=%s status=%s door=%s",
            team, mode_tag, entered_count or 0, #officers, tostring(ok), tostring(status), nearby_doors[1].name))
    else
        -- Single sub-element on 2+ open doors:
        -- 1) Issue full team-wide cover on Door 2 FIRST so EVERY officer in the element
        --    immediately stops clearing and enters TeamCoverAreaActivity.
        local pt2 = make_cover_point(nearby_doors[2], refZ)
        local ok_team, status_team = SWU.issue("cover", {
            widget = widget,
            team   = team,
            mode   = "temporary",
            point  = pt2,
        })
        if ok_team then any_ok = true end

        -- 2) Assign the officer closest to Door 1 via individual cover on Door 1.
        local assigned = {}
        local function pick_closest_officer(door)
            local best_idx, best_d = nil, math.huge
            for i, off in ipairs(officers) do
                if not assigned[i] and valid(off.pawn) then
                    local d = dist2d(off.loc, door.loc)
                    if d < best_d then
                        best_d = d
                        best_idx = i
                    end
                end
            end
            return best_idx
        end

        local idx1 = pick_closest_officer(nearby_doors[1])
        local ok_off1, status_off1 = false, "none"
        if idx1 then
            assigned[idx1] = true
            local pt1 = make_cover_point(nearby_doors[1], refZ)
            ok_off1, status_off1 = SWU.issue("cover", {
                widget  = widget,
                team    = team,
                officer = officers[idx1].pawn,
                mode    = "temporary",
                point   = pt1,
            })
            if ok_off1 then any_ok = true end
        end

        -- 3) If 3+ doors and 3+ officers, cover extra doors while keeping at least 1 on Door 2.
        local unassigned_count = #officers - (idx1 and 1 or 0)
        for d_idx = 3, #nearby_doors do
            if unassigned_count <= 1 then break end
            local idx_extra = pick_closest_officer(nearby_doors[d_idx])
            if not idx_extra then break end
            assigned[idx_extra] = true
            unassigned_count = unassigned_count - 1
            local pt_extra = make_cover_point(nearby_doors[d_idx], refZ)
            local ok_e, st_e = SWU.issue("cover", {
                widget  = widget,
                team    = team,
                officer = officers[idx_extra].pawn,
                mode    = "temporary",
                point   = pt_extra,
            })
            if ok_e then any_ok = true end
            log(string.format("HOLD-SPLIT team=%s door#%d ok=%s status=%s",
                team, d_idx, tostring(ok_e), tostring(st_e)))
        end

        log(string.format("HOLD-MULTI team=%s mode=%s doors=%d officers=%d entered=%d/%d team_cover=%s(%s) off1_cover=%s(%s)",
            team, mode_tag, #nearby_doors, #officers, entered_count or 0, #officers,
            tostring(ok_team), tostring(status_team),
            tostring(ok_off1), tostring(status_off1)))
    end
    end -- if mode == "hold" else ("cover")

    if any_ok then
        local teams_to_latch = (team == "gold") and { "gold", "red", "blue" } or { team }
        for _, t in ipairs(teams_to_latch) do
            local s = get_session(t)
            s.triggered = true
            s.cooldown_until = now + CONFIG.element_cooldown_sec
            for _, door in ipairs(nearby_doors) do
                set_latch(t, door.addr, now)
            end
        end
    end

    return any_ok
end

-- ============================================================================
-- One-time reflection diagnostic & on-demand probe
-- ============================================================================
local function log_one_time_diagnostics(controllers, doors, door_stats)
    if diag_logged then return end
    diag_logged = true
    local sample_act_src = "none"
    local sample_team = "unknown"
    if #controllers > 0 then
        local ctrl = controllers[1]
        local _, src = get_active_activity(ctrl)
        sample_act_src = src
        local p_ok, p = pcall(function() return ctrl.Pawn end)
        if p_ok and valid(p) then
            sample_team = resolve_officer_team(ctrl, p)
        end
    end
    local open_count = 0
    for _, d in ipairs(doors) do
        if d.open then open_count = open_count + 1 end
    end
    local st = door_stats or {}
    log(string.format("DIAG first-mission: swu=%s swat_ctrls=%d doors=%d(open=%d raw=%d cdo=%d world_ok=%d loc_ok=%d) sample_act_src=%s sample_team=%s",
        tostring(SWU.available()), #controllers, #doors, open_count,
        st.raw or 0, st.cdo or 0, st.world_ok or 0, st.loc_ok or 0,
        sample_act_src, sample_team))
    for i = 1, math.min(#doors, 3) do
        local d = doors[i]
        log(string.format("DIAG sample_door[%d]: open=%s(%s) loc=(%.0f,%.0f,%.0f) props=[%s] name=%s",
            i, tostring(d.open), d.reason, d.loc.X, d.loc.Y, d.loc.Z, d.props or "", d.name))
    end
end

local function dump_class_members(class_path, patterns)
    local cls = get_class(class_path)
    if not valid(cls) then
        log("PROBE MISSING CLASS " .. class_path)
        return
    end
    log("PROBE CLASS " .. safe_fullname(cls))
    local function matches(name)
        local lower = name:lower()
        for _, pat in ipairs(patterns) do
            if lower:find(pat, 1, true) then return true end
        end
        return false
    end
    pcall(function()
        cls:ForEachProperty(function(prop)
            local pname = safe_fullname(prop)
            local short = pname:match("([^:]+)$") or pname
            if matches(short) then log("  PROP " .. pname) end
        end)
    end)
    pcall(function()
        cls:ForEachFunction(function(fn)
            local fname = safe_fullname(fn)
            local short = fname:match("([^:]+)$") or fname
            if matches(short) then log("  FUNC " .. fname) end
        end)
    end)
end

local function run_probe()
    log("========== ODH PROBE BEGIN ==========")
    log(string.format("mode=%s swu_available=%s RefV1=%s OrderV1=%s",
        tostring(mode), tostring(SWU.available()),
        type(SWATUnleashedRefV1), type(SWATUnleashedOrderV1)))

    local ctx = find_local_player_context()
    if not ctx then
        log("PROBE: no local PlayerCharacter / SwatCommandWidget found (not in mission?)")
    else
        local ploc = get_pawn_kinematics(ctx.pawn)
        log(string.format("PROBE: local pawn=%s widget=%s",
            safe_fullname(ctx.pawn), safe_fullname(ctx.widget)))

        local ctrls = {}
        for _, c in ipairs(FindAllOf("SWATController") or {}) do
            if valid(c) then
                local w_ok, cw = pcall(function() return c:GetWorld() end)
                if w_ok and same(cw, ctx.world) then
                    ctrls[#ctrls + 1] = c
                    local p_ok, p = pcall(function() return c.Pawn end)
                    local pawn = (p_ok and valid(p)) and p or nil
                    local alive = pawn and is_officer_alive(pawn) or false
                    local team = pawn and resolve_officer_team(c, pawn) or "unknown"
                    local act, act_src = get_active_activity(c)
                    local clearing, act_name = is_clear_activity(act)
                    log(string.format("  SWAT ctrl=%s pawn=%s alive=%s team=%s act_src=%s clearing=%s act=%s",
                        safe_fullname(c), safe_fullname(pawn), tostring(alive), team,
                        act_src, tostring(clearing), act_name ~= "" and act_name or safe_fullname(act)))
                end
            end
        end
        log(string.format("PROBE: total SWATControllers in world = %d", #ctrls))

        local doors, dstats = collect_world_doors(ctx.world, true)
        local ref_loc = ploc and ploc.loc or nil
        local printed = 0
        for _, d in ipairs(doors) do
            local dist = ref_loc and dist2d(ref_loc, d.loc) or 0
            if not ref_loc or dist <= 1200.0 then
                printed = printed + 1
                if printed <= 12 then
                    log(string.format("  DOOR dist=%.0f open=%s(%s) loc=(%.0f,%.0f,%.0f) props=[%s] name=%s",
                        dist, tostring(d.open), d.reason, d.loc.X, d.loc.Y, d.loc.Z, d.props or "", d.name))
                end
            end
        end
        log(string.format("PROBE: total doors=%d (open=%d raw=%d cdo=%d world_ok=%d loc_ok=%d printed=%d)",
            #doors, dstats.open, dstats.raw, dstats.cdo, dstats.world_ok, dstats.loc_ok, math.min(printed, 12)))
    end

    dump_class_members("/Script/ReadyOrNot.SWATController",
        { "activity", "clear", "breach", "team", "cover", "hold" })
    dump_class_members("/Script/ReadyOrNot.CyberneticController",
        { "activity", "clear", "breach", "team" })
    dump_class_members("/Script/ReadyOrNot.BaseActivity",
        { "running", "active", "start", "finish", "name", "clear" })
    dump_class_members("/Script/ReadyOrNot.TeamBreachAndClearActivity",
        { "door", "breach", "clear", "entry", "target", "stack", "room" })
    dump_class_members("/Script/ReadyOrNot.Door",
        { "open", "close", "state", "broken", "lock", "wedge", "angle", "door" })
    dump_class_members("/Script/ReadyOrNot.DoorwayWithoutDoor",
        { "open", "close", "state", "broken", "door" })
    dump_class_members("/Script/ReadyOrNot.SWATManager",
        { "hold", "command", "cover", "move" })
    dump_class_members("/Script/ReadyOrNot.SwatCommandWidget",
        { "hold", "command", "cover", "move" })
    log("========== ODH PROBE END ==========")
end

-- ============================================================================
-- Main tick (game thread only)
-- ============================================================================
local function tick()
    if mode == "off" then return CONFIG.poll_idle_ms end

    local ctx = find_local_player_context()
    if not ctx then return CONFIG.poll_idle_ms end

    local world_ctrls = {}
    for _, c in ipairs(FindAllOf("SWATController") or {}) do
        if valid(c) then
            local w_ok, cw = pcall(function() return c:GetWorld() end)
            if w_ok and same(cw, ctx.world) then
                world_ctrls[#world_ctrls + 1] = c
            end
        end
    end

    if #world_ctrls == 0 then
        return CONFIG.poll_idle_ms
    end

    -- Collect officers grouped by element
    local clearing_by_team = { red = {}, blue = {}, gold = {} }
    local any_clearing = false

    for _, ctrl in ipairs(world_ctrls) do
        local p_ok, pawn = pcall(function() return ctrl.Pawn end)
        if not (p_ok and valid(pawn)) then
            local kp_ok, kp = call_method(ctrl, "K2_GetPawn")
            pawn = (kp_ok and valid(kp)) and kp or nil
        end
        if valid(pawn) and is_officer_alive(pawn) then
            local act, act_src = get_active_activity(ctrl)
            local clearing, act_full = is_clear_activity(act)
            if valid(act) and seen_activity_count < 12 then
                local cls_key = safe_class_fullname(act)
                if cls_key == "" then cls_key = safe_fullname(act) end
                if cls_key ~= "" and not seen_activities[cls_key] then
                    seen_activities[cls_key] = true
                    seen_activity_count = seen_activity_count + 1
                    log(string.format("DIAG activity[%d]: src=%s clearing=%s class=%s full=%s",
                        seen_activity_count, act_src, tostring(clearing), cls_key, safe_fullname(act)))
                end
            end
            if clearing then
                local kin = get_pawn_kinematics(pawn)
                if kin then
                    local team = resolve_officer_team(ctrl, pawn)
                    if not clear_logged then
                        clear_logged = true
                        log(string.format("DIAG first-clear: team=%s src=%s act=%s",
                            team, act_src, act_full))
                    end
                    local list = clearing_by_team[team] or clearing_by_team.gold
                    list[#list + 1] = {
                        addr = safe_addr(pawn), -- scalar identity for session.entered_officers
                        pawn = pawn,            -- single-tick only; never retained across ticks
                        act  = act,             -- single-tick only
                        team = team,
                        loc  = kin.loc,
                        vel  = kin.vel,
                        fwd  = kin.fwd,
                    }
                    any_clearing = true
                end
            end
        end
    end

    local now = os.clock()

    -- One-time diagnostic on first mission tick
    if not diag_logged then
        local init_doors, init_stats = collect_world_doors(ctx.world, true)
        for _, door in ipairs(init_doors) do
            prev_door_open[door.addr] = door.open
        end
        log_one_time_diagnostics(world_ctrls, init_doors, init_stats)
    end

    -- Update session idle resets for teams not currently clearing
    for _, t in ipairs({ "red", "blue", "gold" }) do
        if #clearing_by_team[t] == 0 then
            local s = sessions[t]
            if s and s.active and (now - s.last_clear_time) > CONFIG.session_idle_reset_sec then
                s.active = false
                s.triggered = false
                s.entered = false
                s.entered_officers = {}
                s.entry_doors = {}
                s.entry_door_loc = nil
                s.entry_dir = nil
            end
        end
    end

    if not any_clearing then
        return CONFIG.poll_active_ms
    end

    -- Only scan doors when at least one element is actively clearing
    local doors = collect_world_doors(ctx.world)
    if #doors == 0 then
        return CONFIG.poll_active_ms
    end

    -- Detect doors that transitioned closed -> open since previous tick
    local newly_opened = {}
    for _, door in ipairs(doors) do
        if prev_door_open[door.addr] == false and door.open == true then
            newly_opened[#newly_opened + 1] = door
        end
        prev_door_open[door.addr] = door.open
    end

    -- If both Red and Blue are actively clearing in the same area, merge into Gold
    -- so the entire Gold clear holds together and splits parallel doors properly.
    local active_elements = {}
    if #clearing_by_team.red > 0 and #clearing_by_team.blue > 0 then
        local r0 = clearing_by_team.red[1].loc
        local b0 = clearing_by_team.blue[1].loc
        if math.abs(r0.Z - b0.Z) < CONFIG.same_floor_dz
            and dist2d(r0, b0) <= CONFIG.gold_merge_dist then
            local combined = {}
            for _, o in ipairs(clearing_by_team.red)  do combined[#combined + 1] = o end
            for _, o in ipairs(clearing_by_team.blue) do combined[#combined + 1] = o end
            for _, o in ipairs(clearing_by_team.gold) do combined[#combined + 1] = o end
            active_elements[#active_elements + 1] = { team = "gold", officers = combined }
        else
            active_elements[#active_elements + 1] = { team = "red",  officers = clearing_by_team.red }
            active_elements[#active_elements + 1] = { team = "blue", officers = clearing_by_team.blue }
            if #clearing_by_team.gold > 0 then
                active_elements[#active_elements + 1] = { team = "gold", officers = clearing_by_team.gold }
            end
        end
    else
        for _, t in ipairs({ "red", "blue", "gold" }) do
            if #clearing_by_team[t] > 0 then
                active_elements[#active_elements + 1] = { team = t, officers = clearing_by_team[t] }
            end
        end
    end

    -- Evaluate each active clearing element
    for _, elem in ipairs(active_elements) do
        local team = elem.team
        local officers = elem.officers
        local session = get_session(team)

        if not session.active then
            session.active = true
            session.triggered = false
            session.entered = false
            session.entered_officers = {}
            session.entry_doors = {}
            session.entry_door_loc = nil
            session.entry_dir = nil
            local entry_src, ex_count, entry_name = try_lock_entry_door(session, officers, doors, newly_opened, true)
            log(string.format("SESSION start team=%s officers=%d entry_src=%s entry_excluded=%d door=%s",
                team, #officers, tostring(entry_src or "pending"), ex_count, tostring(entry_name or "none")))
        elseif not session.entry_door_loc then
            -- Lazily lock onto the entry door when SWAT approach/open it
            local entry_src, ex_count, entry_name = try_lock_entry_door(session, officers, doors, newly_opened, false)
            if entry_src then
                log(string.format("SESSION entry_locked team=%s src=%s entry_excluded=%d door=%s",
                    team, entry_src, ex_count, tostring(entry_name or "none")))
            end
        end
        session.last_clear_time = now

        -- Fire at most ONE hold per clear session, and ONLY after >= min(2, #officers)
        -- have crossed past the entry doorway (latched in session.entered).
        if not session.triggered and now >= session.cooldown_until then
            local element_ready, entered_count, entered_officers = compute_entry_progress(session, officers)

            local trigger_officer = nil
            local primary_door = nil
            local trigger_mode = nil
            local best_dist = math.huge

            if element_ready and #entered_officers > 0 then
                for _, off in ipairs(entered_officers) do
                    for _, door in ipairs(doors) do
                        if door.open
                            and not is_entry_door_for(team, door.addr)
                            and not is_latched_for(team, door.addr, now) then
                            local approaching, d, mode = is_approaching_door(off, door)
                            if approaching and d and d < best_dist then
                                best_dist = d
                                trigger_officer = off
                                primary_door = door
                                trigger_mode = mode
                            end
                        end
                    end
                end
            end

            if trigger_officer and primary_door then
                -- Gather nearby open, non-entry, non-latched doors in front of the triggering officer
                local predX, predY = predict_pos_2d(trigger_officer)
                local pred_loc = { X = predX, Y = predY, Z = trigger_officer.loc.Z }
                local nearby = {}
                for _, door in ipairs(doors) do
                    if door.open
                        and not is_entry_door_for(team, door.addr)
                        and not is_latched_for(team, door.addr, now)
                        and math.abs(door.loc.Z - trigger_officer.loc.Z) < CONFIG.same_floor_dz then
                        local d_pred = dist2d(pred_loc, door.loc)
                        if door.addr == primary_door.addr
                            or (d_pred <= CONFIG.multi_door_radius
                                and is_in_front_hemisphere(trigger_officer, door, CONFIG.multi_door_front_dot)) then
                            nearby[#nearby + 1] = { door = door, dist = d_pred }
                        end
                    end
                end

                table.sort(nearby, function(a, b) return a.dist < b.dist end)
                local max_doors = math.min(#officers, 3)
                local sorted_doors = {}
                for i = 1, math.min(#nearby, max_doors) do
                    sorted_doors[i] = nearby[i].door
                end

                issue_hold_for_element(ctx.world, ctx.widget, team, officers, entered_count, sorted_doors, trigger_officer, now, trigger_mode)
            end
        end
    end

    return CONFIG.poll_active_ms
end

-- ============================================================================
-- UMG HUD Mode Toast (RonAIHooks/status_widget.lua pattern; zero retained UObjects)
-- ============================================================================
local TOAST_STYLES = {
    off   = { text = "OPEN DOOR HOLD: OFF",   color = { R = 1.0,  G = 0.45, B = 0.45, A = 1.0 } },
    cover = { text = "OPEN DOOR HOLD: COVER", color = { R = 1.0,  G = 0.80, B = 0.25, A = 1.0 } },
    hold  = { text = "OPEN DOOR HOLD: HOLD",  color = { R = 0.25, G = 1.0,  B = 0.45, A = 1.0 } },
}

local function show_mode_toast(current_mode)
    local style = TOAST_STYLES[current_mode] or TOAST_STYLES.cover
    local ok, err = pcall(function()
        local ctx = find_local_player_context()
        if not ctx or not valid(ctx.pawn) or not valid(ctx.world) then return end
        local hud = ctx.pawn.HumanCharacterWidget_V2
        if not valid(hud) then return end
        local next_canvas = hud.CanvasPanel_Main
        if not valid(next_canvas) then return end
        local cur_world_addr = safe_addr(ctx.world)
        local cur_canvas_addr = safe_addr(next_canvas)
        if not cur_world_addr or not cur_canvas_addr or cur_canvas_addr == toast_failed_canvas then return end

        -- Invalidate cached TextBlock BEFORE ever touching :IsValid() if map/world/canvas changed
        if toast_epoch ~= epoch or toast_world_addr ~= cur_world_addr or toast_canvas_addr ~= cur_canvas_addr then
            clear_toast_ref()
        end

        local label = toast_label
        if not (label ~= nil and valid(label) and same(label:GetParent(), next_canvas)) then
            clear_toast_ref()
            local text_class = get_class("/Script/UMG.TextBlock")
            if not valid(text_class) then error("UMG.TextBlock class unavailable") end
            if not valid(hud.WidgetTree) then error("HUD WidgetTree unavailable") end
            label = StaticConstructObject(text_class, hud.WidgetTree)
            if not valid(label) then error("could not construct toast TextBlock") end

            label:SetJustification(2) -- Right aligned
            label:SetAutoWrapText(false)
            label:SetShadowOffset({ X = 1, Y = 1 })
            label:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 1 })
            local font = label.Font
            font.Size = 18
            label:SetFont(font)

            local slot = next_canvas:AddChildToCanvas(label)
            if not valid(slot) then error("could not attach toast to HUD canvas") end
            slot:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } })
            slot:SetAlignment({ X = 1, Y = 0 })
            slot:SetPosition({ X = -24, Y = 64 })
            slot:SetSize({ X = 360, Y = 34 })
            slot:SetAutoSize(false)
            slot:SetZOrder(10000)

            toast_label = label
            toast_epoch = epoch
            toast_world_addr = cur_world_addr
            toast_canvas_addr = cur_canvas_addr
        end

        label:SetText(FText(style.text))
        label:SetColorAndOpacity({
            SpecifiedColor = style.color,
            ColorUseRule = 0, -- ESlateColorStylingMode::UseColor_Specified
        })
        label:SetVisibility(3) -- HitTestInvisible
    end)

    if not ok then
        local ctx = find_local_player_context()
        if ctx and valid(ctx.pawn) then
            pcall(function()
                local hud = ctx.pawn.HumanCharacterWidget_V2
                if valid(hud) and valid(hud.CanvasPanel_Main) then
                    toast_failed_canvas = safe_addr(hud.CanvasPanel_Main)
                end
            end)
        end
        clear_toast_ref()
        log("toast error: " .. tostring(err))
        return
    end

    -- Auto-hide after 2.5s (epoch-, seq-, world-, and canvas-gated)
    toast_seq = toast_seq + 1
    local req_epoch, req_seq = epoch, toast_seq
    ExecuteWithDelay(TOAST_DURATION_MS, function()
        if req_epoch ~= epoch or req_seq ~= toast_seq then return end
        ExecuteInGameThread(function()
            if req_epoch ~= epoch or req_seq ~= toast_seq or toast_label == nil then return end
            local hide_ok = pcall(function()
                local ctx = find_local_player_context()
                if not ctx or not valid(ctx.pawn) or not valid(ctx.world) then
                    clear_toast_ref()
                    return
                end
                local hud = ctx.pawn.HumanCharacterWidget_V2
                if not valid(hud) then
                    clear_toast_ref()
                    return
                end
                local cur_canvas = hud.CanvasPanel_Main
                local cur_world_addr = safe_addr(ctx.world)
                local cur_canvas_addr = valid(cur_canvas) and safe_addr(cur_canvas) or nil
                if toast_epoch ~= epoch
                    or cur_world_addr ~= toast_world_addr
                    or cur_canvas_addr ~= toast_canvas_addr then
                    clear_toast_ref()
                    return
                end
                if valid(toast_label) then
                    toast_label:SetVisibility(2) -- Collapsed
                else
                    clear_toast_ref()
                end
            end)
            if not hide_ok then
                clear_toast_ref()
            end
        end)
    end)
end

-- ============================================================================
-- Epoch-gated scheduler, mode switching & pinned module-level hooks
-- ============================================================================
local schedule_tick
schedule_tick = function(delay_ms)
    if scheduled then return end
    scheduled = true
    local requested_epoch = epoch
    ExecuteWithDelay(delay_ms, function()
        if requested_epoch ~= epoch then return end
        ExecuteInGameThread(function()
            if requested_epoch ~= epoch then return end
            scheduled = false
            local ok, next_delay = pcall(tick)
            if not ok then
                log("tick error: " .. tostring(next_delay))
                next_delay = CONFIG.poll_idle_ms
            end
            if requested_epoch == epoch then
                schedule_tick(type(next_delay) == "number" and next_delay or CONFIG.poll_idle_ms)
            end
        end)
    end)
end

local NEXT_MODE = { off = "cover", cover = "hold", hold = "off" }

local function apply_mode_on_game_thread(new_mode)
    if new_mode ~= "off" and new_mode ~= "cover" and new_mode ~= "hold" then return end
    mode = new_mode
    if new_mode ~= "off" then
        last_active_mode = new_mode
    end
    log("mode = " .. mode)
    show_mode_toast(mode)
    if mode ~= "off" and not scheduled then
        schedule_tick(CONFIG.poll_active_ms)
    end
end

local function on_load_map()
    epoch = epoch + 1
    scheduled = false
    class_cache = {}
    reset_mission_state()
    schedule_tick(2500)
end

local function on_key_cycle_mode()
    local req_epoch = epoch
    ExecuteInGameThread(function()
        if req_epoch ~= epoch then return end
        local next_m = NEXT_MODE[mode] or "cover"
        local ok, err = pcall(apply_mode_on_game_thread, next_m)
        if not ok then log("cycle mode error: " .. tostring(err)) end
    end)
end

local function on_console_toggle()
    local req_epoch = epoch
    ExecuteInGameThread(function()
        if req_epoch ~= epoch then return end
        local next_m = (mode == "off") and last_active_mode or "off"
        local ok, err = pcall(apply_mode_on_game_thread, next_m)
        if not ok then log("toggle error: " .. tostring(err)) end
    end)
    return true
end

local function on_console_mode(_, parameters)
    local arg = (type(parameters) == "table" and type(parameters[1]) == "string") and parameters[1]:lower() or nil
    if not arg or arg == "" then
        log("current mode = " .. tostring(mode) .. " (usage: odh.mode off|cover|hold)")
        return true
    end
    if arg ~= "off" and arg ~= "cover" and arg ~= "hold" then
        log("invalid mode '" .. tostring(arg) .. "' (expected: off, cover, or hold)")
        return true
    end
    local req_epoch = epoch
    ExecuteInGameThread(function()
        if req_epoch ~= epoch then return end
        local ok, err = pcall(apply_mode_on_game_thread, arg)
        if not ok then log("set mode error: " .. tostring(err)) end
    end)
    return true
end

local function on_console_probe()
    ExecuteInGameThread(function()
        local ok, err = pcall(run_probe)
        if not ok then
            log("probe error: " .. tostring(err))
        end
    end)
    return true
end

RegisterLoadMapPostHook(on_load_map)
RegisterKeyBind(Key.F9, on_key_cycle_mode)
RegisterConsoleCommandHandler("odh.toggle", on_console_toggle)
RegisterConsoleCommandHandler("odh.mode", on_console_mode)
RegisterConsoleCommandHandler("odh.probe", on_console_probe)

log("loaded; hotkey: F9 (cycle OFF/COVER/HOLD); commands: odh.toggle, odh.mode [off|cover|hold], odh.probe")
schedule_tick(2500)
