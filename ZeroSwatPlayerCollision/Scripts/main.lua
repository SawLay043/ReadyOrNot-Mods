local MOD = "[ZeroSwatPlayerCollision]"

-- Set true to also disable SWAT <-> SWAT movement collision in Lua (works standalone without any .pak).
local IGNORE_SWAT_TO_SWAT = true
-- Log a one-time collision profile/channel dump per map to UE4SS.log.
local DIAGNOSTIC_LOG = true

local POLL_INIT_MS = 2500
local POLL_IDLE_MS = 2000
local POLL_RETRY_MS = 1000
local POLL_ACTIVE_MS = 3500

local epoch = 0
local scheduled = false
local applied_pairs = {}
local applied_child_pairs = {}
local logged_diag_epoch = -1

local function log(message)
    pcall(function()
        print(string.format("%s %s\n", MOD, tostring(message)))
    end)
end

local function valid(object)
    if object == nil then return false end
    local ok, live = pcall(function() return object:IsValid() end)
    return ok and live == true
end

local function get_address(object)
    if not valid(object) then return nil end
    local ok, addr = pcall(function() return object:GetAddress() end)
    if ok and addr ~= nil then return addr end
    return nil
end

local function get_full_name(object)
    if not valid(object) then return "None" end
    local ok, name = pcall(function() return object:GetFullName() end)
    if ok and type(name) == "string" then return name end
    return "Unknown"
end

local function is_cdo_or_invalid(actor)
    if not valid(actor) then return true end
    local full_name = get_full_name(actor)
    if full_name:find("Default__", 1, true) then return true end
    local ok_world, world = pcall(function() return actor:GetWorld() end)
    if not ok_world or not valid(world) then return true end
    return false
end

local function get_capsule(actor)
    if not valid(actor) then return nil end
    local ok, cap = pcall(function() return actor.CapsuleComponent end)
    if ok and valid(cap) then return cap end
    local ok_root, root = pcall(function() return actor.RootComponent end)
    if ok_root and valid(root) then return root end
    return nil
end

local function ignore_actor_when_moving(capsule, other_actor)
    if not valid(capsule) or not valid(other_actor) then return false end
    local ok = pcall(function()
        capsule:IgnoreActorWhenMoving(other_actor, true)
    end)
    return ok
end

local function should_ignore_child(child)
    if is_cdo_or_invalid(child) then return false end

    local ok_col, col_enabled = pcall(function() return child:GetActorEnableCollision() end)
    if not ok_col or col_enabled ~= true then return false end

    local full_lower = get_full_name(child):lower()
    if full_lower:find("shield", 1, true) then
        return true
    end

    local ok_root, root = pcall(function() return child.RootComponent end)
    if not ok_root or not valid(root) then return false end

    local ok_ce, ce = pcall(function() return root:GetCollisionEnabled() end)
    if not ok_ce or type(ce) ~= "number" or ce == 0 then return false end

    local ok_resp, resp = pcall(function() return root:GetCollisionResponseToChannel(2) end)
    return ok_resp and resp == 2
end

local function ignore_child_actors(capsule, cap_addr, owner_actor)
    if not valid(capsule) or not valid(owner_actor) or not cap_addr then return 0 end
    local added = 0
    pcall(function()
        local children = owner_actor.Children
        if not children then return end
        local count = #children
        for i = 1, count do
            local child = children[i]
            if should_ignore_child(child) then
                local child_addr = get_address(child)
                if child_addr then
                    local key = tostring(cap_addr) .. ":child:" .. tostring(child_addr)
                    if not applied_child_pairs[key] then
                        if ignore_actor_when_moving(capsule, child) then
                            applied_child_pairs[key] = true
                            added = added + 1
                        end
                    end
                end
            end
        end
    end)
    return added
end

local function apply_pair(actor_a, actor_b)
    local addr_a = get_address(actor_a)
    local addr_b = get_address(actor_b)
    if not addr_a or not addr_b or addr_a == addr_b then return false, 0 end

    local cap_a = get_capsule(actor_a)
    local cap_b = get_capsule(actor_b)
    if not valid(cap_a) or not valid(cap_b) then return false, 0 end

    local cap_a_addr = get_address(cap_a)
    local cap_b_addr = get_address(cap_b)

    -- Always check child actors (e.g. ballistic shields) even if the pawn pair was already applied.
    local new_children = 0
    new_children = new_children + ignore_child_actors(cap_a, cap_a_addr, actor_b)
    new_children = new_children + ignore_child_actors(cap_b, cap_b_addr, actor_a)

    local pair_key = tostring(addr_a) .. ":" .. tostring(addr_b)
    local rev_key = tostring(addr_b) .. ":" .. tostring(addr_a)
    if applied_pairs[pair_key] or applied_pairs[rev_key] then
        return false, new_children
    end

    local ok_ab = ignore_actor_when_moving(cap_a, actor_b)
    local ok_ba = ignore_actor_when_moving(cap_b, actor_a)
    if ok_ab and ok_ba then
        applied_pairs[pair_key] = true
        applied_pairs[rev_key] = true
        return true, new_children
    end
    return false, new_children
end

local function format_capsule_diag(label, actor)
    local cap = get_capsule(actor)
    if not valid(cap) then
        return string.format("%s=%s capsule=None", label, get_full_name(actor))
    end

    local profile = "?"
    pcall(function()
        local p = cap:GetCollisionProfileName()
        if p then profile = p:ToString() end
    end)

    local obj_type = "?"
    pcall(function()
        obj_type = tostring(cap:GetCollisionObjectType())
    end)

    local radius, half_height = "?", "?"
    pcall(function() radius = string.format("%.1f", cap.CapsuleRadius) end)
    pcall(function() half_height = string.format("%.1f", cap.CapsuleHalfHeight) end)

    local responses = {}
    pcall(function()
        for ch = 0, 31 do
            local ok_r, resp = pcall(function() return cap:GetCollisionResponseToChannel(ch) end)
            if ok_r and type(resp) == "number" and resp ~= 0 then
                responses[#responses + 1] = string.format("%d=%d", ch, resp)
            end
        end
    end)

    return string.format(
        "%s=%s cap=%s profile=%s objType=%s r=%s hh=%s nonIgnore=[%s]",
        label,
        get_full_name(actor),
        get_full_name(cap),
        profile,
        obj_type,
        radius,
        half_height,
        table.concat(responses, ",")
    )
end

local function run_scan()
    local players = {}
    local swats = {}
    local waiting_for_pawns = false

    local raw_players = FindAllOf("PlayerCharacter") or {}
    local seen_player = {}
    for _, pawn in ipairs(raw_players) do
        if not is_cdo_or_invalid(pawn) then
            local addr = get_address(pawn)
            if addr and not seen_player[addr] then
                seen_player[addr] = true
                players[#players + 1] = pawn
            end
        end
    end

    local raw_controllers = FindAllOf("SWATController") or {}
    local seen_swat = {}
    for _, ctrl in ipairs(raw_controllers) do
        if valid(ctrl) and not get_full_name(ctrl):find("Default__", 1, true) then
            local ok_p, pawn = pcall(function() return ctrl.Pawn end)
            if ok_p and not is_cdo_or_invalid(pawn) then
                local addr = get_address(pawn)
                if addr and not seen_swat[addr] then
                    seen_swat[addr] = true
                    swats[#swats + 1] = pawn
                end
            else
                waiting_for_pawns = true
            end
        end
    end

    if #players == 0 and #swats == 0 then
        return waiting_for_pawns and POLL_RETRY_MS or POLL_IDLE_MS
    end

    local new_player_swat = 0
    local new_children = 0
    for _, p in ipairs(players) do
        for _, s in ipairs(swats) do
            local added_pair, added_child = apply_pair(p, s)
            if added_pair then new_player_swat = new_player_swat + 1 end
            new_children = new_children + added_child
        end
    end

    local new_swat_swat = 0
    if IGNORE_SWAT_TO_SWAT and #swats > 1 then
        for i = 1, #swats do
            for j = i + 1, #swats do
                local added_pair, added_child = apply_pair(swats[i], swats[j])
                if added_pair then new_swat_swat = new_swat_swat + 1 end
                new_children = new_children + added_child
            end
        end
    end

    if DIAGNOSTIC_LOG and logged_diag_epoch ~= epoch and #players > 0 and #swats > 0 then
        logged_diag_epoch = epoch
        log(format_capsule_diag("PLAYER", players[1]))
        log(format_capsule_diag("SWAT", swats[1]))
    end

    if new_player_swat > 0 or new_swat_swat > 0 or new_children > 0 then
        log(string.format(
            "applied +%d player<->swat, +%d swat<->swat, +%d child ignores (players=%d, swats=%d)",
            new_player_swat,
            new_swat_swat,
            new_children,
            #players,
            #swats
        ))
    end

    if waiting_for_pawns or #players == 0 or #swats == 0 then
        return POLL_RETRY_MS
    end
    return POLL_ACTIVE_MS
end

-- Epoch-gated periodic scheduler (matches OpenDoorHold's proven UE4SS 4.0.0 pattern:
-- no NotifyOnNewObject or RegisterBeginPlayPostHook, zero async-thread re-entry).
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
            local ok, next_delay = pcall(run_scan)
            if not ok then
                log("scan error: " .. tostring(next_delay))
                next_delay = POLL_IDLE_MS
            end
            if requested_epoch == epoch then
                schedule_tick(type(next_delay) == "number" and next_delay or POLL_ACTIVE_MS)
            end
        end)
    end)
end

-- Keep hook callbacks in module-level locals so Lua GC never collects them.
local function on_load_map()
    epoch = epoch + 1
    scheduled = false
    applied_pairs = {}
    applied_child_pairs = {}
    logged_diag_epoch = -1
    schedule_tick(POLL_INIT_MS)
end

local function on_console_apply()
    applied_pairs = {}
    applied_child_pairs = {}
    logged_diag_epoch = -1
    log("manual reapply requested")
    ExecuteInGameThread(function()
        local ok, err = pcall(run_scan)
        if not ok then
            log("manual scan error: " .. tostring(err))
        end
    end)
    return true
end

RegisterLoadMapPostHook(on_load_map)
RegisterConsoleCommandHandler("zspc.apply", on_console_apply)

log("loaded (IGNORE_SWAT_TO_SWAT=" .. tostring(IGNORE_SWAT_TO_SWAT) .. "); console command: zspc.apply")
schedule_tick(POLL_INIT_MS)
