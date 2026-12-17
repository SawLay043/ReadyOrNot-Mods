local MOD = "[TightDoorCover]"

local function log(msg)
    pcall(function() print(string.format("%s %s\n", MOD, tostring(msg))) end)
end

-- Check SWATUnleashed native bindings before loading SDK (per SDK README).
log(string.format("startup bindings: RefV1=%s OrderV1=%s",
    type(SWATUnleashedRefV1), type(SWATUnleashedOrderV1)))

local scriptDir = assert(debug.getinfo(1, "S").source:match("^@(.+[/\\])"),
    "[TightDoorCover] failed to resolve Scripts directory")
local SWU = dofile(scriptDir .. "SWATUnleashed.lua")
log(string.format("SWATUnleashed SDK v%s available=%s",
    tostring(SWU and SWU.version), tostring(SWU and SWU.available())))

-- ============================================================================
-- Configuration
-- ============================================================================
local CONFIG = {
    project_beyond_cm = 260.0, -- Distance (cm) to project cover point past doorway
    aim_height_offset = 15.0,  -- Z offset (cm) above player capsule center (chest/eye height)
    fallback_max_dist = 600.0, -- Max 2D distance (cm) for open-doorway look fallback
    fallback_min_dot  = 0.70,  -- Min 2D look-alignment dot product (~45 deg) for fallback
    same_floor_dz     = 180.0, -- Max vertical delta (cm) for same-floor doorway scan
    shift_guard_sec   = 0.20,  -- Prevent plain F8 from overriding Shift+F8
    plain_delay_ms    = 35,    -- Short delay on plain F8 so Shift+F8 wins cleanly
}

-- ============================================================================
-- Runtime state (scalar-only; NEVER retain UObjects across map travel)
-- ============================================================================
local epoch = 0
local last_persistent_time = 0.0
local class_cache = {}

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

local function to_text(val)
    if val == nil then return "nil" end
    local t = type(val)
    if t == "string" or t == "number" or t == "boolean" then return tostring(val) end
    local ok, s = pcall(function() return val:ToString() end)
    if ok and type(s) == "string" then return s end
    return tostring(val)
end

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

-- ============================================================================
-- Local player, look direction & selected team resolution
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
                                return { pc = pc, pawn = pawn, world = world, widget = widget }
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

local function get_player_look_dir_2d(pc, pawn)
    -- 1. Camera rotation (exact crosshair aim)
    local cm_ok, cam = pcall(function() return pc.PlayerCameraManager end)
    if cm_ok and valid(cam) then
        local rot_ok, rot = pcall(function() return cam:GetCameraRotation() end)
        if rot_ok and rot ~= nil then
            local y_ok, yaw = pcall(function() return rot.Yaw end)
            if y_ok and finite(yaw) then
                local rad = math.rad(yaw)
                return math.cos(rad), math.sin(rad)
            end
        end
    end
    -- 2. Controller rotation
    local cr_ok, crot = pcall(function() return pc:GetControlRotation() end)
    if cr_ok and crot ~= nil then
        local y_ok, yaw = pcall(function() return crot.Yaw end)
        if y_ok and finite(yaw) then
            local rad = math.rad(yaw)
            return math.cos(rad), math.sin(rad)
        end
    end
    -- 3. Pawn forward vector
    local f_ok, raw_fwd = pcall(function() return pawn:GetActorForwardVector() end)
    if f_ok then
        local fwd = safe_vec(raw_fwd)
        if fwd then
            local len = math.sqrt(fwd.X * fwd.X + fwd.Y * fwd.Y)
            if len > 0.01 then return fwd.X / len, fwd.Y / len end
        end
    end
    return 1.0, 0.0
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

local function resolve_selected_team(widget, pawn)
    for _, obj in ipairs({ widget, pawn }) do
        for _, prop in ipairs({ "ActiveTeamType", "SelectedTeam", "CurrentTeamType", "CurrTeamType", "ActiveTeam" }) do
            local ok, val = get_prop(obj, prop)
            if ok then
                local t = decode_team_value(val)
                if t then return t end
            end
        end
    end
    return "gold"
end

-- ============================================================================
-- Streamed-sublevel doorway resolution (NO LineOfSightTo / unsafe raytraces)
-- ============================================================================
local function collect_valid_world_addrs(world)
    local addrs = {}
    local w_addr = safe_addr(world)
    if w_addr then addrs[w_addr] = true end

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
    if aw_addr and valid_worlds[aw_addr] then return true end
    local o_ok, outer_lvl = pcall(function() return actor:GetOuter() end)
    if o_ok and valid(outer_lvl) then
        local ow_ok, ow = pcall(function() return outer_lvl.OwningWorld end)
        if ow_ok and same(ow, world) then return true end
    end
    if aw_addr ~= nil and fullname:find(":PersistentLevel.", 1, true) then
        return true
    end
    return false
end

-- Primary target: native contextual door hit (RonAIHooks/context_target.lua pattern).
local function resolve_context_door(ctx)
    local ok, pos, name = pcall(function()
        if ctx.pawn.bLookingAtDoor ~= true then return nil, nil end
        local hit = ctx.widget.ContextualData1
        if hit == nil or hit.bBlockingHit ~= true then return nil, nil end
        local actor = hit.HitObjectHandle.Actor:Get()
        if not valid(actor) or same(actor, ctx.pawn) then return nil, nil end
        if not is_a(actor, "/Script/ReadyOrNot.DoorwayWithoutDoor") then return nil, nil end
        local impact = safe_vec(hit.ImpactPoint)
        local loc = impact or get_actor_location(actor)
        if not loc then return nil, nil end
        return loc, safe_fullname(actor)
    end)
    if ok and pos then
        return pos, name, "context_door"
    end
    return nil, nil, nil
end

-- Fallback: scan same-floor Door/DoorwayWithoutDoor/BaseDoor actors within 600 cm
-- and pick the one most aligned with the player's look vector (dot >= 0.70).
local function resolve_fallback_door(ctx, player_pos, lx, ly)
    local valid_worlds = collect_valid_world_addrs(ctx.world)
    local seen = {}
    local best_pos, best_name, best_dot = nil, nil, CONFIG.fallback_min_dot

    for _, cls_name in ipairs({ "DoorwayWithoutDoor", "Door", "BaseDoor" }) do
        for _, actor in ipairs(FindAllOf(cls_name) or {}) do
            if valid(actor) then
                local addr = safe_addr(actor)
                if addr and not seen[addr] then
                    seen[addr] = true
                    local fullname = safe_fullname(actor)
                    if not fullname:find("Default__", 1, true) and not fullname:find("/Script/", 1, true) then
                        if is_actor_in_mission_world(actor, ctx.world, valid_worlds, fullname) then
                            local loc = get_actor_location(actor)
                            if loc and math.abs(loc.Z - player_pos.Z) < CONFIG.same_floor_dz then
                                local dx = loc.X - player_pos.X
                                local dy = loc.Y - player_pos.Y
                                local d = math.sqrt(dx * dx + dy * dy)
                                if d >= 10.0 and d <= CONFIG.fallback_max_dist then
                                    local dot = (dx / d) * lx + (dy / d) * ly
                                    if dot >= best_dot then
                                        best_dot = dot
                                        best_pos = loc
                                        best_name = fullname
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if best_pos then
        return best_pos, best_name, string.format("look_fallback(dot=%.2f)", best_dot)
    end
    return nil, nil, nil
end

-- ============================================================================
-- Execute through-door cover order (game thread only)
-- ============================================================================
local function execute_tight_door_cover(mode)
    if not SWU.available() then
        log("SWATUnleashed SDK unavailable; cannot issue cover")
        return
    end

    local ctx = find_local_player_context()
    if not ctx then
        log("no local PlayerCharacter / SwatCommandWidget (not in mission?)")
        return
    end

    local player_pos = get_actor_location(ctx.pawn)
    if not player_pos then
        log("failed to read player location")
        return
    end

    local lx, ly = get_player_look_dir_2d(ctx.pc, ctx.pawn)
    local door_pos, door_name, src = resolve_context_door(ctx)
    if not door_pos then
        door_pos, door_name, src = resolve_fallback_door(ctx, player_pos, lx, ly)
    end

    if not door_pos then
        log(string.format("no doorway target found (mode=%s)", mode))
        return
    end

    -- Project 260 cm beyond the doorway along horizontal direction from player -> door
    local dx = door_pos.X - player_pos.X
    local dy = door_pos.Y - player_pos.Y
    local len = math.sqrt(dx * dx + dy * dy)
    local nx, ny = lx, ly
    if len >= 1.0 then
        nx, ny = dx / len, dy / len
    end

    local target_pt = {
        X = door_pos.X + nx * CONFIG.project_beyond_cm,
        Y = door_pos.Y + ny * CONFIG.project_beyond_cm,
        Z = player_pos.Z + CONFIG.aim_height_offset,
    }

    local team = resolve_selected_team(ctx.widget, ctx.pawn)
    local ok, status = SWU.issue("cover", {
        widget = ctx.widget,
        team   = team,
        mode   = mode,
        point  = target_pt,
    })

    log(string.format("COVER mode=%s team=%s src=%s ok=%s status=%s pt=(%.0f,%.0f,%.0f) door=%s",
        mode, team, tostring(src), tostring(ok), tostring(status),
        target_pt.X, target_pt.Y, target_pt.Z, tostring(door_name)))
end

-- ============================================================================
-- Pinned module-level hooks, hotkeys & console command
-- ============================================================================
local function on_key_persistent()
    last_persistent_time = os.clock()
    local req_epoch = epoch
    ExecuteInGameThread(function()
        if req_epoch ~= epoch then return end
        local ok, err = pcall(execute_tight_door_cover, "persistent")
        if not ok then log("persistent cover error: " .. tostring(err)) end
    end)
end

local function on_key_temp()
    local req_epoch = epoch
    ExecuteWithDelay(CONFIG.plain_delay_ms, function()
        if req_epoch ~= epoch then return end
        if (os.clock() - last_persistent_time) < CONFIG.shift_guard_sec then return end
        ExecuteInGameThread(function()
            if req_epoch ~= epoch then return end
            local ok, err = pcall(execute_tight_door_cover, "temporary")
            if not ok then log("temporary cover error: " .. tostring(err)) end
        end)
    end)
end

local function on_console_cover(_, parameters)
    local mode = "temporary"
    if type(parameters) == "table" and type(parameters[1]) == "string" then
        local arg = parameters[1]:lower()
        if arg == "persistent" or arg == "persist" or arg == "p" then
            mode = "persistent"
        end
    end
    local req_epoch = epoch
    ExecuteInGameThread(function()
        if req_epoch ~= epoch then return end
        local ok, err = pcall(execute_tight_door_cover, mode)
        if not ok then log("console cover error: " .. tostring(err)) end
    end)
    return true
end

local function on_load_map()
    epoch = epoch + 1
    class_cache = {}
    last_persistent_time = 0.0
end

RegisterLoadMapPostHook(on_load_map)
RegisterKeyBind(Key.F8, { ModifierKey.SHIFT }, on_key_persistent)
RegisterKeyBind(Key.F8, on_key_temp)
RegisterConsoleCommandHandler("tdc.cover", on_console_cover)

log("loaded; hotkeys: F8 (temporary cover), Shift+F8 (persistent cover); console: tdc.cover [temporary|persistent]")
