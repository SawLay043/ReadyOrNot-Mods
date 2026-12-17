-- SWAT Unleashed command API v1. Copy this file into your UE4SS mod's Scripts/.
-- All object resolution and order submission take place on the game thread.
local M = { version = 1 }
local teams = { red=1, blue=2, gold=5 }
local actions = { stack=1, clear=2, clear_from_wall=3, cover=4, move=5, fall_in=6,
    spacing=7, approach=8, permanent_shield=9, pick_up=10, stack_group=11, option=12,
    sniper_engage=13, sniper_camera=14, headcam=15, search=16 }
local teamsRequired = {stack=true, clear=true, clear_from_wall=true, cover=true, move=true,
    fall_in=true, approach=true, pick_up=true, search=true, stack_group=true}
local officerAllowed = { cover=true, move=true, permanent_shield=true, search=true }
local sides = { auto=0, split=1, left=2, right=3 }
local clearModes = { dynamic=0, deliberate=1, strong_wall=2 }
local directions = {center=0, left=1, right=2}
local grenades = {flashbang=1, stinger=2, cs=3, nine_bang=4}
-- Each row follows the game's ESwatCommand values, including Shotgun's
-- different leader/launcher ordering and the separate 9-Bang block.
local breaches = {
    move={37,41,42,137}, open={43,47,48,138}, kick={49,53,54,139},
    shotgun={55,60,59,140}, ram={61,65,66,141}, c2={67,71,72,142}, leader={73,77,78,143}
}
local formations = {default=2, single_file=3, double_file=4, diamond=5, wedge=6}
local options = {stop_on_sight=0, target_same_threat=1, autoextend_clear=2,
    search_after_clear=3, standoff_entry=4, auto_position=5, stack_shield_front=6,
    report_on_search=7, auto_secure=8}
local optionValues = {
    stop_on_sight={off=0, all=1, element=2},
    target_same_threat={all=0, [1]=1, [2]=2, [3]=3},
    standoff_entry={off=0, always=1, leader=2}
}
local allowed = {
    stack={door=true, origin=true, normal=true, mode=true, side=true},
    clear={door=true, origin=true, normal=true, mode=true, method=true, payload=true, direction=true, depth=true},
    clear_from_wall={}, cover={mode=true, point=true}, move={point=true}, fall_in={formation=true},
    spacing={value=true}, approach={value=true}, permanent_shield={value=true}, pick_up={target=true},
    stack_group={value=true}, option={name=true,value=true}, sniper_engage={value=true},
    sniper_camera={value=true}, headcam={value=true}, search={scope=true,point=true}
}
local statuses = {[0]="dispatched", [1]="unavailable", [2]="invalid_request",
    [3]="invalid_context", [4]="not_available_for_command", [5]="busy"}
local function boolean(v)
    if type(v)=="boolean" then return v and 1 or 0 end
end
local function vec(v)
    if not v then return end
    local x,y,z=v.X,v.Y,v.Z
    for _,n in ipairs({x or false,y or false,z or false}) do
        if type(n)~="number" or n~=n or math.abs(n)==math.huge then return end
    end
    return {x,y,z}
end
local function weak(o)
    if not o or not o:IsValid() then return 0 end
    local path=o:GetFullName():match("^%S+ (/.+)$")
    if not path or #path>1024 then return 0 end
    return SWATUnleashedRefV1(o:GetAddress(),path:byte(1,#path))
end
function M.available()
    return type(SWATUnleashedRefV1)=="function" and type(SWATUnleashedOrderV1)=="function"
end

local function encode(name,q)
    if not actions[name] or type(q)~="table" then return nil,"invalid_request" end
    for key, field in pairs(q) do
        if field==false and key~="value" then return nil,"invalid_request" end
        if key~="widget" and not (key=="team" and teamsRequired[name])
            and not (key=="officer" and officerAllowed[name]) and not allowed[name][key] then
            return nil,"invalid_request"
        end
    end
    local team=teams[q.team]
    if teamsRequired[name] and not team then return nil,"invalid_request" end
    local value,mode,style=0,0,0
    local point,normal={0,0,0},{0,0,0}
    if name=="stack" or name=="clear" then
        point,normal=vec(q.origin),vec(q.normal)
        if name=="stack" then
            value=sides[q.side or "auto"]
            mode=({aggressive=0,defensive=1})[q.mode or "aggressive"]
        else
            local method=breaches[q.method or "open"]
            if not method then return nil,"invalid_request" end
            mode=clearModes[q.mode or "dynamic"]
            local payload=q.payload or "none"
            local grenade=grenades[payload]
            if grenade then
                value=grenade==4 and method[4] or method[1]+grenade
                local direction=directions[q.direction or "center"]
                local depth=({shallow=0,deep=3})[q.depth or "shallow"]
                if direction==nil or depth==nil or (q.method=="leader" and (q.direction or q.depth)) then
                    return nil,"invalid_request"
                end
                style=direction+depth
            else
                if q.direction or q.depth then return nil,"invalid_request" end
                value=({none=method[1], launcher=method[2], leader=method[3]})[payload]
            end
        end
    elseif name=="cover" then
        value=({temporary=0,persistent=1,release=2})[q.mode]
        if value~=2 then point=vec(q.point) elseif q.point then return nil,"invalid_request" end
    elseif name=="move" then point=vec(q.point)
    elseif name=="fall_in" then value=formations[q.formation or "default"]
    elseif name=="spacing" then value=({tight=0,close=1,standard=2})[q.value]
    elseif name=="approach" then value=({normal=0,silent=1,stealth=2})[q.value]
    elseif name=="stack_group" then
        if team~=5 then return nil,"invalid_request" end
        value=({free=0,grouped=1})[q.value]
    elseif name=="option" then
        value=options[q.name]
        local entries=optionValues[q.name]
        if entries then mode=entries[q.value] else mode=boolean(q.value) end
    elseif name=="search" then
        value=({["local"]=0,mission=1})[q.scope or "local"]
        if value==0 then point=vec(q.point) elseif q.point or q.officer then return nil,"invalid_request" end
    elseif name=="headcam" or name=="sniper_camera" or name=="permanent_shield" or name=="sniper_engage" then
        value=boolean(q.value)
    end
    if value==nil or mode==nil or not point or not normal then return nil,"invalid_request" end
    if name=="permanent_shield" and not q.officer then return nil,"invalid_request" end
    local target=q.door or q.target
    if (name=="stack" or name=="clear" or name=="pick_up") and not target then return nil,"invalid_request" end
    local widgetId=weak(q.widget)
    local worldId=widgetId~=0 and weak(q.widget:GetWorld()) or 0
    local targetId=target and weak(target) or 0
    local officerId=q.officer and weak(q.officer) or 0
    if widgetId==0 or worldId==0 or (target and targetId==0) or (q.officer and officerId==0) then return nil,"invalid_context" end
    return {actions[name],team or 5,widgetId,targetId,officerId,value,mode,style,
        point[1],point[2],point[3],normal[1],normal[2],normal[3],worldId}
end

-- Capture only scalar values/weak identities. A caller can hold this one-shot
-- closure for an "on my command" order and invoke it on the game thread later.
function M.prepare(name,request)
    if not M.available() then return nil,"unavailable" end
    if not IsInGameThread() then return nil,"wrong_thread" end
    local ok, packet, reason=pcall(encode,name,request)
    if not ok then return nil,"invalid_request" end
    if not packet then return nil,reason end
    return function()
        if not packet then return false,"already_used" end
        if not M.available() then return false,"unavailable" end
        if not IsInGameThread() then return false,"wrong_thread" end
        local once=packet
        packet=nil
        local status=SWATUnleashedOrderV1(table.unpack(once))
        return status==0,statuses[status] or "unknown_status"
    end
end
function M.issue(name,request)
    local run,reason=M.prepare(name,request)
    if not run then return false,reason end
    return run()
end
return M