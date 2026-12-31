-- CoopProbe: fine-grained log of who ends a co-op session (host and guest run it).
-- Every 0.2 s it logs the session/connection/death state when it changes, with milliseconds, and it logs
-- the engine's leave/kick/travel calls. It writes a flag file for CoopNative and, only with spectate_cam=1, moves the camera.
local TAG = "[CoopProbe] "
local t0wall, t0clock = os.time(), os.clock()
local function stamp()
    local e = os.clock() - t0clock
    local s = t0wall + math.floor(e)
    return os.date("%H:%M:%S", s) .. string.format(".%03d", math.floor((e % 1) * 1000))
end
local function log(s) print(TAG .. stamp() .. " " .. tostring(s) .. "\n") end
local function try(f) local ok, v = pcall(f); if ok then return v end return nil end
-- (11-29 10:55, owner: "go ahead and build it") stability pass. Every object search walks the game's object list, and during loads
-- (join, memory start, the end of the blood code scene, the Home Base load) that list changes all the time; the guest's UE4SS crashes
-- of the day came at exactly those moments (UE4SS.dll+0xC78649 / +0x2AE933 inside its object search). The game state was looked up in
-- 71 places, often several times per tick: one lookup per second now, shared (a gone object is looked up again at once).
appGSObj, appGSAt = nil, -100   -- (globals: the main chunk is at its 200-local limit)
function appGS()
    local now = os.clock()
    if appGSObj and now - appGSAt < 1 then
        local ok, v = pcall(function() return appGSObj:IsValid() end)
        if ok and v then return appGSObj end
    end
    appGSObj, appGSAt = FindFirstOf("BP_AppGameState_C"), now
    return appGSObj
end

-- Hands off while loading (2026-11-21; NOTES "11-21 crash review"). During every load, rest reset, join and teleport the game builds the
-- new objects (enemies above all) on its loading thread, and FindAllOf / FindFirstOf already return them while they are half built.
-- Calling into a half-built enemy from the game thread is the prime suspect for the BitArrayIndex load crash (first seen 10-28, the day
-- after the first per-tick enemy search; the unmodded game survives the same steps). Every search in this mod therefore leaves out the
-- objects the engine itself still marks as being loaded or destroyed: object flags NeedInitialization, NeedLoad, NeedPostLoad,
-- NeedPostLoadSubobjects, BeginDestroyed, FinishDestroyed and internal flags Async, AsyncLoading, Unreachable, PendingKill (UE 4.18 bits).
-- No timers: an object is used again as soon as the engine clears its flags. load_guard=0 in CoopNative.ini switches it off.
do
    local src = debug.getinfo(1, "S").source
    local base = src:match("^@(.*)[/\\]ue4ss[/\\]Mods[/\\]") or "."
    local who = src:match("[/\\]Mods[/\\]([^/\\]+)[/\\]") or "?"
    local f = io.open(base .. "\\plugins\\CoopNative.ini", "r")
    local s = f and f:read("*a") or ""
    if f then f:close() end
    local function glog(m) print("[LoadGuard:" .. who .. "] " .. os.date("%H:%M:%S") .. " " .. m .. "\n") end
    if s:find("load_guard=0", 1, true) then
        glog("off (load_guard=0)")
    else
        local RF_BUSY = 0x200 | 0x400 | 0x1000 | 0x2000 | 0x8000 | 0x10000
        local IF_BUSY = (1 << 26) | (1 << 27) | (1 << 28) | (1 << 29)
        local rawAll, rawFirst = FindAllOf, FindFirstOf
        FindAllOfRaw = rawAll   -- boss watch only: names of objects the engine still builds or removes (nothing else is called on them)
        local on, apiOk, firstSeen = true, false, false
        local skipped, example, since = 0, "?", os.clock()
        local function busy(o)
            local okA, a = pcall(function() return o:HasAnyFlags(RF_BUSY) end)
            local okB, b = pcall(function() return o:HasAnyInternalFlags(IF_BUSY) end)
            if okA and okB then apiOk = true; return a == true or b == true end
            if apiOk then return true end   -- the check works, this one object does not answer: leave it out
            on = false
            glog("flag check not usable here (" .. tostring(okA and b or a):sub(1, 120) .. ") -> off")
            return false
        end
        local function note(o)
            skipped = skipped + 1
            local n = "?"
            pcall(function() n = o:GetFName():ToString() end)
            example = n
            if not firstSeen then firstSeen = true; glog("first object left out while the engine still builds or removes it: " .. n) end
            local now = os.clock()
            if now - since >= 30 then
                glog("left out " .. skipped .. " still-loading / being-removed object(s) in the last " .. math.floor(now - since) .. " s (e.g. " .. example .. ")")
                skipped, since = 0, now
            end
        end
        FindAllOf = function(cls)
            local all = rawAll(cls)
            if not on or type(all) ~= "table" then return all end
            local out = {}
            for _, o in ipairs(all) do
                if on and busy(o) then note(o) else out[#out + 1] = o end
            end
            if #out == 0 then return nil end
            return out
        end
        FindFirstOf = function(cls)
            local o = rawFirst(cls)
            if not on or o == nil then return o end
            local okv, v = pcall(function() return o:IsValid() end)
            if not (okv and v) then return o end
            if not busy(o) or not on then return o end
            note(o)
            for _, x in ipairs(rawAll(cls) or {}) do
                if not busy(x) then return x end
            end
            return nil
        end
        glog("on: searches leave out objects the engine still builds or removes (load_guard=0 in CoopNative.ini switches it off)")
    end
end
local function valid(o) return o ~= nil and try(function() return o:IsValid() end) end
-- (11-29 22:20, three guest crashes 22:00 / 22:04 / 22:17, all UE4SS.dll+0x2AED17 with identical registers; CoopNative's Lua lines:
-- GetFName <- name() <- unlockInput's "waiting for our new character (controller holds <name>)" while his controller had NO character
-- during the memory's character swap) GetFName on an empty object reads address 0x18 inside UE4SS, an access violation that pcall
-- cannot catch. name() checks the object first.
local function name(o) if not valid(o) then return "?" end return try(function() return o:GetFName():ToString() end) or "?" end

local function stateLine()
    local sm = FindFirstOf("AppSessionManager")
    local gs = appGS()
    if not (valid(sm) and valid(gs)) then return "no world" end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local players = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) then
            local l = "ok"
            if try(function() return helper:IsDeath(p) end) or try(function() return helper:IsDying(p) end) then l = "dead"
            elseif try(function() return helper:IsDowned(p) end) then l = "downed" end
            players[#players + 1] = name(p) .. ":" .. l
        end
    end
    local conns = {}
    for _, c in ipairs(FindAllOf("NetConnection") or {}) do if valid(c) then conns[#conns + 1] = name(c) end end
    return string.format("role=%s multi=%s created=%s signal=%s boss=%s conns=[%s] players=[%s]",
        tostring(try(function() return gs.Role end)),
        tostring(try(function() return sm:IsOnlineMultiplay(gs) end)),
        tostring(try(function() return sm:IsCreateSession(gs) end)),
        tostring(try(function() return sm:GetRescueSignalState(gs) end)),
        tostring(try(function() return gs.BossAreaState end)),
        table.concat(conns, ","), table.concat(players, ","))
end

-- Spectate window for CoopNative's EndCooperativeMode veto: boss fight running, at least one player dead and one alive.
-- Same rule on host and guest (on the guest PC the dead one is the guest itself). Written to <Win64>\plugins\CoopNative.flags
-- ("1"/"0"); CoopNative only acts on it when its own ini enables the veto.
local WIN64 = debug.getinfo(1, "S").source:match("^@(.*)[/\\]ue4ss[/\\]Mods[/\\]") or "."
local FLAGS = WIN64 .. "\\plugins\\CoopNative.flags"
local INI = WIN64 .. "\\plugins\\CoopNative.ini"
local function iniHas(key)
    local f = io.open(INI, "r"); if not f then return false end
    local s = f:read("*a") or ""; f:close()
    return s:find(key, 1, true) ~= nil
end
function iniValue(key)
    local f = io.open(INI, "r"); if not f then return nil end
    local s = f:read("*a") or ""; f:close()
    return s:match(key .. "=([^\r\n]+)")
end
-- On the host every player has a PlayerController; ours is the local one.
local function localPC()
    for _, pc in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(pc) and try(function() return pc:IsLocalController() end) then return pc end
    end
    return nil
end
local lastWindow
-- A boss kill must close the window at once: the outro calls EndCooperativeMode ~2 s after MulticastGainRewards, and a veto
-- there stalls the host on a black screen (session 7). Closed for 60 s after the rewards.
local rewardsAt = -1000
bossReviveUntil, bossReviveDue, bossReviveDoneUntil = -1000, false, -1000
hbUntil, hbReady, hbGuestWait, hbTarget, hbHostHold, hbRelease = -1000, false, false, nil, false, nil   -- Home Base teleport with the session kept (hbWatch)
hbBrought, hbVolAt = false, -1000
tpUsage = nil   -- the host's fade choice for group teleports (CoopFadeMode): 64 = the join loading screen, 48 = the teleport fade
function tpUsageArg()
    local u = tpUsage or (iniHas("tp_loading=1") and 64 or nil)
    return u and (" " .. u) or ""
end
hbGuestFloor, hbBroughtAt = false, 0   -- kind 13 from the guest: his own floor check passed
hbLeave, hbLeaveIn, hbLeaveArrived, hbLeaveOk = false, false, false, nil                                 -- the same on the way out
pcall(function()
    RegisterHook("/Script/Extensions.BossAreaBase:MulticastGainRewards", function()
        rewardsAt = os.clock()
        local f = io.open(FLAGS, "w"); if f then f:write("0"); f:close() end
        lastWindow = false
        -- A player held by the veto never retries leaving, so the host's outro would wait for him forever: if our own
        -- character is dead, have CoopNative replay the vetoed end now (he goes home as in vanilla and rejoins later).
        local pc = localPC()
        local mine = valid(pc) and try(function() return pc.Pawn end) or nil
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local dead = not valid(mine) or try(function() return helper:IsDeath(mine) end)
        -- 2026-11-06 (owner): when the boss dies, everyone dead comes back in the room, so the normal end sequence can run (with the host
        -- dead it stood still, no "defeated" banner). No more going home; the host spawns everyone (bossKillRevive).
        bossReviveUntil = os.clock() + 8
        bossReviveDue = true
        log("boss rewards: spectate window forced closed" .. (dead and ", own character dead -> everyone dead comes back in the room" or ""))
    end)
end)
-- Group respawn (group_respawn=1): outside boss fights the window also opens when a guest has died for good while the host lives,
-- so his leave is vetoed anywhere; the host then brings him back (groupRespawn). The host's own death keeps the vanilla path.
local keepDyingOn = false
-- The character whose revive window ran out ("true death"): CoopNative writes it when its veto fires.
local function trueDeadAddr()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.truedead", "r")
    if not f then return nil end
    local t = f:read("*a") or ""; f:close()
    local v = tonumber(t:match("%x+") or "", 16)
    return (v and v ~= 0) and v or nil, t:match("%x+%s+(%a)")
end
-- A marker left in the file from an earlier run made a join look like "pawn removed after a true death" and crashed the guest
-- (2026-10-28 10:30). Clear it at load, and accept "no pawn" only after we saw our own pawn truly die in this run.
do local f = io.open(WIN64 .. "\\plugins\\CoopNative.truedead", "w") if f then f:write("0"); f:close() end end
local sawOwnTrueDeath, lastWorldName = false, nil
local lastMineAddr, lastFallAt = nil, -1000
local TRUEDEAD_FILE = WIN64 .. "\\plugins\\CoopNative.truedead"
local function isTrueDead(helper, p)
    if try(function() return helper:IsDeath(p) end) then return true end
    if not keepDyingOn or not try(function() return helper:IsDying(p) end) then return false end
    local td = trueDeadAddr()
    return td ~= nil and td == try(function() return p:GetAddress() end)
end
-- Boss fights (owner 2026-11-06): nobody really dies while someone else lives. A real host death aborted the fight (no rewards, no banner,
-- a stalemate), so the final death is vetoed for everyone (CoopNative.protect) and the player stays dying and spectates. The veto's
-- marker (CoopNative.truedead) tells "down for good" from a normal dying player, whom Io or a partner can still revive.
local function isDownFinal(helper, p)
    if try(function() return helper:IsDeath(p) end) then return true end
    if not try(function() return helper:IsDying(p) end) then return false end
    local td = trueDeadAddr()
    return td ~= nil and td == try(function() return p:GetAddress() end)
end
local function fieldWindow(gs, helper)
    keepDyingOn = iniHas("keep_dying=1")
    if not iniHas("group_respawn=1") and not keepDyingOn then return false end
    local sm = FindFirstOf("AppSessionManager")
    if not (valid(sm) and try(function() return sm:IsOnlineMultiplay(gs) end)) then return false end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local mineName = valid(mine) and name(mine) or nil
    local isHost = try(function() return gs.Role end) == 3
    local deadOther, deadMine, aliveOther, aliveMine = false, false, false, false
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) then
            local d = isTrueDead(helper, p)
            local me = name(p) == mineName
            if d then if me then deadMine = true else deadOther = true end
            elseif me then aliveMine = true else aliveOther = true end
        end
    end
    -- 2026-11-06 (owner: host death must not end the session; outside a boss fight he just respawns as usual): the same veto for a
    -- dead host, on both PCs (each ends co-op on its own side). hostFieldDead keeps the host's camera out of spectating.
    local hostKeep = not iniHas("host_death_keep=0")
    -- (12-13 one-guest audit) on a guest's PC with two or more guests "another player dead" was taken for "the host dead": the
    -- other guest's death opened our window as if the host had died. There the host's own character decides.
    if not isHost and ptMulti() then
        local h = hostCharacter()
        if valid(h) then
            local hd = isTrueDead(helper, h)
            deadOther, aliveOther = hd == true, hd ~= true
        end
    end
    if isHost then
        local was = hostFieldDead
        hostFieldDead = hostKeep and deadMine and aliveOther
        if hostFieldDead and not was then log("host death: dead in the field with a guest alive -> session kept, normal respawn") end
        return (deadOther and aliveMine) or hostFieldDead
    end
    -- On a guest PC: we died, the host lives. Only a real dead pawn counts: while joining there is no pawn yet, and vetoing then
    -- blocked the join (2026-10-28: guest stuck on a black screen after loading into the host's world). Exception: after a true
    -- death the host removes our pawn (keep_dying) and we keep spectating; our own true-death marker tells that apart from a join.
    -- a new world (left, kicked, travelled) ends any pending true death: forget it so the next join is not mistaken for one
    local world = name(gs)
    if world ~= lastWorldName then
        lastWorldName = world
        if sawOwnTrueDeath then
            sawOwnTrueDeath = false
            local f = io.open(TRUEDEAD_FILE, "w"); if f then f:write("0"); f:close() end
            log("keep dying: new world, pending true death forgotten")
        end
    end
    -- Fall deaths (session 9): the host decides them and removes our pawn at once, and our own game never vetoed a death, so
    -- there is no marker here. Our pawn vanishing in the same world within 10 s of falling fast counts as our true death (the host
    -- waits 1.5 s, then plays the dissolve for 2.5 s before removing the body).
    if keepDyingOn then
        if valid(mine) then
            local vz = try(function() return mine:GetVelocity().Z end)
            if type(vz) == "number" and vz < -1200 then lastFallAt = os.clock() end
            lastMineAddr = try(function() return mine:GetAddress() end)
        elseif lastMineAddr then
            if not sawOwnTrueDeath and os.clock() - lastFallAt < 10 and aliveOther then
                sawOwnTrueDeath = true
                local f = io.open(TRUEDEAD_FILE, "w"); if f then f:write(string.format("%X F", lastMineAddr)); f:close() end
                log("keep dying: our pawn was removed right after a fall -> true death, spectating")
            end
            lastMineAddr = nil
        end
    end
    if keepDyingOn and valid(mine) and deadMine then
        local td = trueDeadAddr()
        if td and td == try(function() return mine:GetAddress() end) then sawOwnTrueDeath = true end
    end
    if keepDyingOn and not valid(mine) and sawOwnTrueDeath and trueDeadAddr() then return aliveOther end
    if hostKeep and deadOther and aliveMine and not hostDeadSeen then hostDeadSeen = true; log("host death: the host is dead, we stay in the session") end
    if not deadOther then hostDeadSeen = false end
    return (deadMine and aliveOther) or (hostKeep and deadOther and aliveMine)
end
postBossUntil = -1000   -- set when the host's memory starts/ends (scene relay); no spectate window until then
memStartRelayAt = nil   -- (12-12) when the host's memory start relay came (guest; unlockInput keeps the screen for the memory gate)
swDeadWorld = nil   -- (12-10) the world our character died for good in (spectateWindow)
local function spectateWindow()
    if os.clock() - rewardsAt < 60 then hostFieldDead = false; return false end
    -- 2026-11-02: after the memory his BossAreaState still said "fight running" (his story flags) and leftover memory characters
    -- counted as dead -> the spectate window opened: camera on the host, death filter and crisis music in the final cutscene
    if os.clock() < postBossUntil then return false end
    local gs = appGS()
    if not valid(gs) then return false end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if try(function() return gs.BossAreaState end) ~= 2 then return try(function() return fieldWindow(gs, helper) end) or false end
    hostFieldDead = false   -- in a boss fight a dead host spectates (R7)
    local dead, alive = false, false
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) then
            if isDownFinal(helper, p) then dead = true else alive = true end
        end
    end
    -- (12-10, first 3-player session: "dead people only see the area with a fixed cam, although for some reason sometimes i saw it")
    -- a guest's true death in a boss fight removes his character (keep_dying), so his own game saw no dead character any more and closed
    -- the window 1 s later: the camera stayed where the body had been. It opened only while someone else lay dead. Our character seen
    -- down for good in this world and our controller without a character since then still counts as dead.
    local pcs = localPC()
    local mine = valid(pcs) and try(function() return pcs.Pawn end) or nil
    local world = name(gs)
    if valid(mine) and name(mine):find("BP_Player_C", 1, true) then
        if isDownFinal(helper, mine) then swDeadWorld = world
        elseif not try(function() return helper:IsDying(mine) end) then swDeadWorld = nil end
    elseif swDeadWorld == world then
        dead = true
    end
    return dead and alive
end
local function writeWindow(w)
    if w == lastWindow then return end
    lastWindow = w
    local f = io.open(FLAGS, "w")
    if f then f:write(w and "1" or "0"); f:close() end
    log("spectate window " .. (w and "OPEN" or "closed") .. (f and "" or " (could not write " .. FLAGS .. ")"))
end

-- Spectate camera (session 7 experiment, only with spectate_cam=1 in plugins\CoopNative.ini). With the veto holding, the dead
-- player's own death sequence stops at its fade/loading screen (BP_FadeUIComponent) while still connected. In the spectate window,
-- if our own character is dead: lift the fade and point our camera at a living player. The view target is local to each PC.
local function spectateCamEnabled()
    local f = io.open(INI, "r"); if not f then return false end
    local s = f:read("*a") or ""; f:close()
    return s:find("spectate_cam=1", 1, true) ~= nil
end
local camTarget, census, spectateStart, keepHiddenWorld = nil, 0, nil, nil
-- Each step runs on its own and logs its first error (session 7: one silent error stopped the camera switch).
local errs = {}
local function step(what, f)
    local ok, e = pcall(f)
    if not ok and not errs[what] then errs[what] = true; log("spectate: " .. what .. " ERROR " .. tostring(e):sub(1, 160)) end
end
-- The unfade calls fail from Lua, so hide the death overlays themselves while spectating and restore them afterwards.
local OVERLAYS = { "WDT_FadeScreen_C", "WDT_EffectFadeScreen_C", "WDT_DeathParts_C" }
local hidden = {}   -- widget name -> {widget, original visibility}
local function hideOverlays()
    for _, cls in ipairs(OVERLAYS) do
        for _, w in ipairs(FindAllOf(cls) or {}) do
            if valid(w) then
                local n = name(w)
                if not hidden[n] then
                    hidden[n] = { w, try(function() return w:GetVisibility() end) or 3 }
                    log("spectate: hiding " .. n .. " (visibility was " .. tostring(hidden[n][2]) .. ")")
                end
                w:SetVisibility(1)   -- ESlateVisibility::Collapsed
            end
        end
    end
end
local camCleared = false
local function clearCameraFade(pc)
    local cm = pc.PlayerCameraManager
    if not valid(cm) then return end
    local a = cm.FadeAmount
    if type(a) == "number" and a > 0 then
        if iniHas("respawn_fade=1") then
            local left = try(function() return cm.FadeTimeRemaining end)
            if type(left) == "number" and left > 0 then return end   -- already fading out
            pcall(function() cm:StartCameraFade(a, 0.0, 1.2, { R = 0, G = 0, B = 0, A = 1 }, false, false) end)
        else
            cm:StopCameraFade()
        end
        if not camCleared then camCleared = true; log("spectate: camera fade " .. tostring(a) .. " cleared") end
    end
end
local function restoreOverlays()
    for n, e in pairs(hidden) do
        if valid(e[1]) then pcall(function() e[1]:SetVisibility(e[2]) end) end
        log("spectate: restored " .. n)
    end
    hidden = {}
end
-- Session 7: spectating works, but the dead player keeps his own low-health effects: a bloody screen filter (screen effects)
-- and the crisis heartbeat (ExcitingBgmManager). Remove the screen effects and switch the crisis mode off while spectating.
local bgmSaved, fxLogged = nil, false
local function quietDeathEffects()
    local n = 0
    for _, c in ipairs(FindAllOf("ScreenEffectManagerComponent") or {}) do
        if valid(c) and try(function() return c:IsActiveInstanceExists() end) ~= false then
            pcall(function() c:DestroyAllScreenEffects() end); n = n + 1
        end
    end
    if not fxLogged then fxLogged = true; log("spectate: cleared screen effects on " .. n .. " component(s)") end
    local bgm = FindFirstOf("ExcitingBgmManager")
    if valid(bgm) and not bgmSaved then
        bgmSaved = { bgm, bgm.bEnable, bgm.CrisisHealthRatio }
        bgm.CrisisHealthRatio = -1.0
        bgm.bEnable = false
        log("spectate: crisis BGM off (was enabled=" .. tostring(bgmSaved[2]) .. ", ratio=" .. tostring(bgmSaved[3]) .. ")")
    end
end
local function restoreDeathEffects()
    if bgmSaved and valid(bgmSaved[1]) then
        pcall(function() bgmSaved[1].CrisisHealthRatio = bgmSaved[3]; bgmSaved[1].bEnable = bgmSaved[2] end)
        log("spectate: crisis BGM restored")
    end
    bgmSaved, fxLogged = nil, false
end
-- Twice per spectate (at once, and 8 s later when the death fade has come): what is on screen (all user widgets with visibility), camera fade and view target.
local function screenCensus(pc)
    local parts = {}
    for _, w in ipairs(FindAllOf("UserWidget") or {}) do
        if valid(w) then
            local inVp = try(function() return w:IsInViewport() end)
            local vis = try(function() return w:GetVisibility() end)
            if inVp then parts[#parts + 1] = name(w) .. "=" .. tostring(vis) end
        end
    end
    local cm = try(function() return pc.PlayerCameraManager end)
    log("spectate census: fade=" .. tostring(try(function() return cm.FadeAmount end)) ..
        " viewtarget=" .. name(try(function() return pc:GetViewTarget() end)) ..
        " widgets in viewport: " .. table.concat(parts, " "))
end
-- After a group respawn the guest could not move (session 8): the death fade sets a temporary input mask that is cleared only when
-- the fade finishes, and we hide the fade instead. Clear the masks and ignore flags on our controller for a few seconds.
-- The respawn first hands the controller a PlayerSpawner (the appear sequence), then the real BP_Player_C: act only on the latter.
local unlockUntil, lastUnlock, unlockedPawn = 0, 0, nil
local function unlockInput()
    local now = os.clock()
    if now > unlockUntil or now - lastUnlock < 1 then return end
    lastUnlock = now
    local pc = localPC()
    if not valid(pc) then return end
    local mine = try(function() return pc.Pawn end)
    if not (valid(mine) and name(mine):find("BP_Player_C", 1, true)) then
        if unlockedPawn ~= "wait" then unlockedPawn = "wait"; log("spectate: waiting for our new character (controller holds " .. name(mine) .. ")") end
        return
    end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    -- (11-28 22:38) not while our memory intro plays: its camera has the view (the unlock pulled it to our character for a moment)
    if unlockedPawn ~= name(mine) and not giIntro then pcall(function() pc:SetViewTargetWithBlend(mine, 0.3, 0, 0, false) end) end
    local a = pcall(function() pc:ClearAllTemporaryInputMask() end)
    local b = pcall(function() pc:ResetIgnoreInputFlags() end)
    local c = pcall(function() helper:EnableInputByPlayerController(mine) end)
    -- update 11 still left the guest without any input, menu included: the death screen puts the game in UI-only input mode with
    -- focus on its widget, which we hid instead of closing. Switch back to game input.
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local d = valid(wbl) and pcall(function() wbl:SetInputMode_GameOnly(pc) end)
    -- update 12 still no input: the death fade is reference counted (RequestDeathFade(Caller, Usage, UpCount) /
    -- RequestUnfade(Caller, Usage, DownCount, Time)); the stalled death flow never counts it down. End it ourselves, once per pawn.
    -- EN_FadeUsage (from the exe's enum table): AppearPC = 101, DeathPC = 102.
    -- Calling Default__FadeUIComponentIF:RequestUnfade(pc, 102/101, true, 0.3) from here crashed the guest's game (update 13,
    -- 2026-10-28 07:53): removed. Do not call the fade interface's statics on its default object.
    -- Every Blueprint uses only temporary input masks (bpgrep: SetTemporaryInputMask, no named masks), and the guest stayed locked
    -- even with masks cleared every second: the still-active death fade most likely keeps re-applying its mask. End the fade on the
    -- component instance itself with its own ExecuteUnfade(Time) (session 7 called it without Time and it failed).
    local e, f = "-", "-"
    if unlockedPawn ~= name(mine) then
        -- ExecuteUnfade returned false (update 15). The native trace showed the lock is released only after the component's own
        -- RequestUnfade (a virtual call on component + 0x120): have CoopNative make that call on the game thread.
        local fade = FindFirstOf("BP_FadeUIComponent_C")
        local addr = valid(fade) and try(function() return fade:GetAddress() end)
        -- (11-29 09:18) not during a memory start (our memory gate, kind 2, or our intro): this unfade also took down the memory's
        -- loading screen on the guest 1 s before the host's lifted, and he saw the world being built
        local ast, akind = arrRead()
        -- (12-12, third 3-player session: the friend "didnt see the flash of light and was floating in emptiness for a few seconds at the
        -- start") the host's memory start came, our input unlock lifted the screen 0.3 s before our own memory gate had started; his memory
        -- intro level came 3 s later, so he saw the empty memory space and his intro began 3 s in (the flash missed). The first 15 s after
        -- the host's memory start the memory gate decides when the screen lifts.
        local memHeld = giIntro ~= nil or (ast ~= 0 and akind == 2) or (memStartRelayAt ~= nil and os.clock() - memStartRelayAt < 15)
        if memHeld then e = "memory start: no unfade" end
        if addr and not iniHas("keep_dying=1") and not memHeld then   -- with keep_dying no death fade ever starts: nothing to end
            local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
            if c then c:write(string.format("unfade %X%s\n", addr, iniHas("respawn_fade=1") and " 1.2" or "")); c:close(); e = string.format("unfade sent for 0x%X", addr) end
        else
            e = "no fade component"
        end
    end
    if unlockedPawn ~= name(mine) then
        unlockedPawn = name(mine)
        log("spectate: input unlock on " .. name(mine) .. ": masks " .. tostring(a) .. ", ignore flags " .. tostring(b) .. ", enable input " .. tostring(c) .. ", game input mode " .. tostring(d) .. ", ExecuteUnfade " .. e)
    end
end
local function spectateCam(window)
    if os.clock() < bossReviveUntil then   -- keep the view and overlays until the new character is there
        local pcr = localPC()
        local pr = valid(pcr) and try(function() return pcr.Pawn end) or nil
        local hr = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if not valid(pr) or try(function() return hr:IsDeath(pr) end) then return end
    end
    -- 2026-11-06 (owner): spectating only in boss fights. In the field a dead player gets the normal death screen and respawns: the host
    -- by the game, a guest at the last Mistle either of them used (groupRespawn). Afterwards his death fade and input lock are lifted.
    local gsw = appGS()
    if window and try(function() return gsw.BossAreaState end) ~= 2 then
        if try(function() return gsw.Role end) ~= 3 then fieldDied = true end   -- only the guest needs the fade and input lifted
        return
    end
    if not window and fieldDied then
        local pcw = localPC()
        local pw = valid(pcw) and try(function() return pcw.Pawn end) or nil
        local hw = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if valid(pw) and name(pw):find("BP_Player_C", 1, true) and not try(function() return hw:IsDeath(pw) end) then
            fieldDied = false
            unlockUntil, unlockedPawn = os.clock() + 15, nil
            log("field death: back in the world as " .. name(pw) .. ", lifting the death fade and input lock")
        end
    end
    if not window then
        local pc = localPC()
        local mine = valid(pc) and try(function() return pc.Pawn end) or nil
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local respawned = valid(mine) and not try(function() return helper:IsDeath(mine) end)
        -- give the camera back to our own pawn (2026-10-28: a window that closed without a death left the view on the host)
        if camTarget and valid(pc) and valid(mine) and name(mine):find("BP_Player_C", 1, true) then
            pcall(function() pc:SetViewTargetWithBlend(mine, 0.3, 0, 0, false) end)
            log("spectate: camera back to " .. name(mine))
        end
        if next(hidden) and respawned and camTarget then
            keepHiddenWorld = name(appGS())
            unlockUntil, unlockedPawn = os.clock() + 15, nil
            log("spectate: respawned, death overlays stay hidden until the next map; unlocking input")
        elseif next(hidden) and not keepHiddenWorld then
            restoreOverlays()
        end
        if keepHiddenWorld and name(appGS()) ~= keepHiddenWorld then
            restoreOverlays(); keepHiddenWorld = nil
        end
        if bgmSaved then restoreDeathEffects() end
        camTarget, census, spectateStart, camCleared, errs = nil, 0, nil, false, {}
        return
    end
    if not spectateCamEnabled() then return end
    local pc = localPC()
    if not valid(pc) then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local mine = try(function() return pc.Pawn end)
    local mineDead = not valid(mine) or isTrueDead(helper, mine)
    if not mineDead then return end
    -- (12-10, party) with two others the camera goes to one still standing (not one lying down waiting for help) and stays on it
    -- while it stands
    local target
    for pass = 1, 2 do
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and not (valid(mine) and name(p) == name(mine)) and not try(function() return helper:IsDeath(p) end)
                and (pass == 2 or not try(function() return helper:IsDying(p) end)) then
                if not target or name(p) == camTarget then target = p end
            end
        end
        if target then break end
    end
    if not target then return end
    step("overlays", hideOverlays)
    step("camera fade", function() clearCameraFade(pc) end)
    step("death effects", quietDeathEffects)
    step("view target", function()
        local vt = try(function() return pc:GetViewTarget() end)
        if camTarget ~= name(target) or not valid(vt) or name(vt) ~= name(target) then
            pc:SetViewTargetWithBlend(target, 0.5, 0, 0, false)
            if camTarget ~= name(target) then log("spectate: camera -> " .. name(target)) end
            camTarget = name(target)
        end
    end)
    spectateStart = spectateStart or os.clock()
    if census == 0 or (census == 1 and os.clock() - spectateStart > 8) then
        census = census + 1; step("census", function() screenCensus(pc) end)
    end
end

-- Group rest (experiment, host only, group_rest=1 in plugins\CoopNative.ini): when the host rests at a Mistle (the
-- EnemyLevelResetByCheckPoint channel closes for ~1 s, seen in session 7), every living player in the host's world is healed to
-- full. Health is server-side, so the host's SetHealth reaches the guest's character. Ichor/Regen live in the guest's save: not yet.
local function groupRestEnabled()
    local f = io.open(INI, "r"); if not f then return false end
    local s = f:read("*a") or ""; f:close()
    return s:find("group_rest=1", 1, true) ~= nil
end
local ENEMYRESET = 8
local lastReset, groupRestErr
-- true once per host rest: the EnemyLevelResetByCheckPoint channel just closed (host only, not in boss fights)
local function restEdge()
    local sm = FindFirstOf("AppSessionManager")
    local gs = appGS()
    if not (valid(sm) and valid(gs)) then return false end
    if try(function() return gs.Role end) ~= 3 then return false end           -- host (authority) only
    local open = try(function() return sm:ExpectsBeOpenRaw(ENEMYRESET) end)
    local closedNow = lastReset == true and open == false
    lastReset = open
    -- (12-10) after a lost boss fight (lostFightCheck) the area still says "fight" until it is reset: a rest then counts
    return closedNow and (try(function() return gs.BossAreaState end) ~= 2 or lostFightArea == true)
end
local function groupRest(rested)
    if not rested or not groupRestEnabled() then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local healed = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and not try(function() return helper:IsDeath(p) end) then
            local max = try(function() return helper:GetMaxHealth(p) end)
            if type(max) == "number" and max > 0 then
                local ok = pcall(function() helper:SetHealth(p, max) end)
                healed[#healed + 1] = name(p) .. (ok and ("=" .. string.format("%.0f", max)) or " FAILED")
            end
        end
    end
    log("group rest: Mistle rest seen, healed " .. table.concat(healed, ", "))
end

-- Combat probe (R5 research, log only): "in combat" = a living enemy is in battle action and its action target is a player.
-- EnemyAIUtility takes either the enemy or its AI controller as "target"; both are tried. Logged only when the answer changes.
local lastCombat, lastCombatKey, combatErr, combatTick, respawnErr = nil, "", false, 0, false
local function combatProbe()
    combatTick = combatTick + 1
    if combatTick % 3 ~= 0 then return end   -- every 0.6 s
    if not iniHas("combat_probe=1") then return end   -- research only (2026-11-21: off by default, see the load guard above)
    local ai = StaticFindObject("/Script/Extensions.Default__EnemyAIUtility")
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not (valid(ai) and valid(helper)) then return end
    local fighters = {}
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        if valid(e) and not try(function() return helper:IsDeath(e) end) then
            local ctrl = try(function() return e.Controller end)
            local battle = try(function() return ai:GetIsBattleAction(e) end)
            if battle == nil and valid(ctrl) then battle = try(function() return ai:GetIsBattleAction(ctrl) end) end
            if battle then
                local t = try(function() return ai:GetActionTarget(e) end)
                if not valid(t) and valid(ctrl) then t = try(function() return ai:GetActionTarget(ctrl) end) end
                local tn = valid(t) and name(t) or "none"
                if tn:find("BP_Player_C", 1, true) then fighters[#fighters + 1] = name(e) .. "->" .. tn end
            end
        end
    end
    table.sort(fighters)
    local now = #fighters > 0
    local key = table.concat(fighters, ",")
    if now ~= lastCombat or (now and key ~= lastCombatKey) then
        log("COMBAT " .. (now and "yes" or "no") .. (now and (" [" .. key .. "]") or ""))
        lastCombat, lastCombatKey = now, key
    end
end

-- Own look after a respawn (12-10, first 3-player session: "after respawning, we took on the appearance of the host" on every screen;
-- Rikka reported it too). A character the host spawns for us starts with the host's look, and the game's look sync sends the
-- character's current look, so after a respawn ours went back as the host's. Weapons, blood codes and stats were right (they come
-- from our own save with the initial data sync). Guest only: our look is kept from our first character of the session (the join,
-- right) and CoopNative sends that copy for every later character (its "look:" lines). look_keep=0 switches it off.
lkGuest, lkCapped, lkFirstPawn, lkFirstAt, lkPawn, lkPawnAt, lkSentFor = nil, false, nil, nil, nil, nil, nil
function lookTick()
    if iniHas("look_keep=0") then return end
    local gs = appGS()
    if not valid(gs) then return end   -- loading: no change
    local guest = try(function() return gs.Role end) ~= 3
    if guest ~= lkGuest then
        lkGuest = guest
        vmCmd("lookguest " .. (guest and 1 or 0))
        lkCapped, lkFirstPawn, lkFirstAt, lkPawn, lkPawnAt, lkSentFor = false, nil, nil, nil, nil, nil
        if not guest then return end
    end
    if not guest then return end
    local me = try(function() return localPC().Pawn end)
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    local ma = try(function() return me:GetAddress() end)
    local comp = try(function() return me.AvatarCustomize end)
    local ca = valid(comp) and try(function() return comp:GetAddress() end) or nil
    if not (ma and ca) then return end
    local now = os.clock()
    if not lkCapped then
        if lkFirstPawn ~= ma then lkFirstPawn, lkFirstAt = ma, now end
        if now - lkFirstAt >= 8 and streamSettled(now) then
            lkCapped, lkPawn, lkSentFor = true, ma, ma
            vmCmd(string.format("lookcap %X", ca))
            log("look: our first character of this session " .. name(me) .. " -> its look is kept for our later characters")
        end
        return
    end
    if ma ~= lkPawn then lkPawn, lkPawnAt = ma, now end
    if lkSentFor ~= ma and lkPawnAt and now - lkPawnAt >= 4 then
        lkSentFor = ma
        vmCmd(string.format("looksend %X", ca))
        log("look: our new character " .. name(me) .. " -> our kept look sent for it")
    end
end
-- Button probe (12-10, first 3-player session: neither guest could pick up items or climb ladders, and no log line showed why; in
-- 2-player rounds both worked). Guest only, logging only: for ladders and item triggers (our own copies included) within 3.5 m of our
-- character, the game's own answer to "may this character press the button" (IsActionButtonActive) with the trigger's state, logged
-- when it changes; so the next round shows which check refuses. button_probe=0 switches it off.
bpAt, bpLast, bpLines = -100, {}, 0
function buttonProbeTick()
    if iniHas("button_probe=0") then return end
    local now = os.clock()
    if now - bpAt < 1.5 then return end
    bpAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local me = try(function() return localPC().Pawn end)
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    local ml = try(function() return me:K2_GetActorLocation() end)
    if not ml then return end
    local seen = {}
    for _, cls in ipairs({ "LadderBase", "FieldTriggerItemBase" }) do
        for _, t in ipairs(FindAllOf(cls) or {}) do
            local ad = valid(t) and try(function() return t:GetAddress() end)
            if ad and not seen[ad] then
                seen[ad] = true
                local tl = try(function() return t:K2_GetActorLocation() end)
                local d2 = tl and ((tl.X - ml.X) ^ 2 + (tl.Y - ml.Y) ^ 2 + (tl.Z - ml.Z) ^ 2) or nil
                if d2 and d2 < 350 * 350 then
                    local act = try(function() return t:IsActionButtonActive(me) end)
                    local st = string.format("button %s, hidden %s, state %s, role %s", tostring(act), tostring(try(function() return t.bHidden end)),
                        tostring(try(function() return t.State end)), tostring(try(function() return t.Role end)))
                    if bpLast[ad] ~= st and bpLines < 200 then
                        bpLines = bpLines + 1
                        local mm = try(function() return me.CharacterMovement.MovementMode end)
                        log(string.format("button probe: %s%s %.1f m from %s (movement %s, %d players here): %s", name(t), ioCopies[ad] and " (our own copy)" or "",
                            math.sqrt(d2) / 100, name(me), tostring(mm), #(FindAllOf("BP_Player_C") or {}), st))
                    end
                    bpLast[ad] = st
                end
            end
        end
    end
    for ad in pairs(bpLast) do if not seen[ad] then bpLast[ad] = nil end end
end
-- Join check, the stranger lock-out's second lock (12-13; owner 12-09: strangers joined despite the password; first lock = the
-- private lobby, found only by a search with the password's number). join_check=1 (off by default: it sends players away, untested):
-- every guest's game sends a short number made from its cooperative_password every 10 s (kind 50); the host compares it with its own.
-- A guest whose number is wrong, or who sent none within 60 s of joining (a player without the mod), is sent back to his title screen
-- with the engine's own ClientReturnToMainMenu. Without a password on the host nothing is checked. Logged either way.
jcSentAt, jcDone, jcLogged = -100, {}, {}
function jcPassword()
    local f = io.open(WIN64 .. "\\seamless_coop_settings.ini", "r")
    if not f then return nil end
    local pw
    for line in f:lines() do
        local v = line:match("^%s*cooperative_password%s*=%s*(.-)%s*$")
        if v and v ~= "" then pw = v end
    end
    f:close()
    return pw
end
function jcHash(pw)
    local h = 2166136261
    for i = 1, #pw do h = ((h ~ pw:byte(i)) * 16777619) % 4294967296 end
    return h % 16777216
end
function joinCheckTick()
    if not iniHas("join_check=1") then return end
    local gs = appGS()
    if not valid(gs) then return end
    local now = os.clock()
    if try(function() return gs.Role end) ~= 3 then
        if now - jcSentAt < 10 then return end
        jcSentAt = now
        local pw = jcPassword()
        if pw then pcall(fsToHost, 50, jcHash(pw)) end
        return
    end
    local pw = jcPassword()
    if not pw then return end
    local want = jcHash(pw)
    for key, e in pairs(ptRoster) do
        if not jcDone[key] then
            local r = ptGet("join", key)
            local c = ptCtl(key)
            local why
            if r and r.v ~= want then why = "his password is not ours"
            elseif not r and e.since and now - e.since > 60 then why = "no answer from the mod within 60 s (a player without it)" end
            if r and r.v == want and not jcLogged[key] then jcLogged[key] = true; log("join check: " .. ptWho(key) .. " knows our password") end
            if why and valid(c) then
                jcDone[key] = true
                local ok = pcall(function() c:ClientReturnToMainMenu("This session is private.") end)
                log("join check: " .. ptWho(key) .. " sent away (" .. why .. ") -> " .. tostring(ok))
            end
        end
    end
end
-- Revive every guest without a living character (12-10, first 3-player session: dead guests came back neither at the host's rests nor
-- after the lost boss fight - the rest revive looked for their dead bodies, which the true death removes since November). At the host's
-- rest and after a lost boss fight, every guest controller whose character is gone or dead gets a new one beside the host, through the
-- spawn queue (one at a time, on his own side).
function ptReviveAll(why)
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local pcl = localPC()
    local hostPawn = valid(pcl) and try(function() return pcl.Pawn end) or nil
    if not (valid(hostPawn) and name(hostPawn):find("BP_Player", 1, true)) or try(function() return helper:IsDeath(hostPawn) end) == true then return end
    local loc, rot, right = try(function() return hostPawn:K2_GetActorLocation() end), try(function() return hostPawn:K2_GetActorRotation() end), try(function() return hostPawn:GetActorRightVector() end)
    if not (loc and rot and right) then return end
    local n = 0
    local bossOn = try(function() return gs.BossAreaState end) == 2
    for _, c in ipairs(voteGuests()) do
        local q = try(function() return c.Pawn end)
        -- no character (down for good, removed) or a dead one in a boss area; a dead character in the field is the group respawn's
        -- (it brings him back after the death screen)
        local gone = not valid(q) or not name(q):find("BP_Player", 1, true) or (bossOn and try(function() return helper:IsDeath(q) end) == true)
        -- not a guest still joining (no character yet): his own join brings it
        local re = ptRoster[ptKeyOf(c) or ""]
        if gone and (not re or os.clock() - (re.since or 0) < 60) then gone = false end
        if gone then
            local sd = ptSide(c)
            local at = { X = loc.X + right.X * 150 * sd, Y = loc.Y + right.Y * 150 * sd, Z = loc.Z + 5 }
            psSpawn(hostPawn, c, at, { Pitch = 0, Yaw = rot.Yaw, Roll = 0 }, true, false, why)
            n = n + 1
        end
    end
    if n > 0 then log("revive: " .. why .. " -> " .. n .. " guest(s) without a living character come back beside us") end
end
-- Lost boss fight (12-10, same session: everyone died, the host respawned at its Mistle and the fight stayed on - the boss damaged and
-- never reset - until the host killed it alone; the rests did not count either, as they never do during a boss fight). Our character dies
-- in a boss fight with nobody else alive -> CoopNative makes the death respawn reload the area like a rest (single player resets the
-- boss that way), and once we stand again every guest comes back beside us.
lostFightAt, lostFightArea, reviveDue, lostFightFor = nil, false, nil, nil
function lostFightCheck(p, helper)
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return end
    if try(function() return gs.BossAreaState end) ~= 2 then return end
    local pa = try(function() return p:GetAddress() end)
    if not pa or pa == lostFightFor then return end   -- once per death of ours
    for _, c in ipairs(voteGuests()) do
        local q = try(function() return c.Pawn end)
        if valid(q) and name(q):find("BP_Player", 1, true) and try(function() return helper:IsDeath(q) end) ~= true
            and try(function() return helper:IsDying(q) end) ~= true then return end   -- someone still fights
    end
    lostFightAt, lostFightArea, lostFightFor = os.clock(), true, pa
    vmCmd("lostfight")
    log("lost boss fight: we died and nobody else is alive -> our respawn resets the area as in single player; the guests come back beside us")
end
function lostFightTick()
    if lostFightArea then
        local gs = appGS()
        if valid(gs) and try(function() return gs.BossAreaState end) ~= 2 then lostFightArea = false; log("lost boss fight: the boss area is reset") end
    end
    if reviveDue and (not rrState or os.clock() - reviveDue.at > 60) and os.clock() - reviveDue.at > 1 then
        local why = reviveDue.why
        reviveDue = nil
        pcall(ptReviveAll, why)   -- after our area reload (the rest's or the lost fight's) is through
    end
    if not lostFightAt then
        -- (12-10) we died first (a dead host spectates in a boss fight) and the last guest fell later: the fight is lost now
        local gs = appGS()
        if os.clock() - (lostFightPollAt or -10) < 1 then return end
        lostFightPollAt = os.clock()
        if valid(gs) and try(function() return gs.Role end) == 3 and try(function() return gs.BossAreaState end) == 2 then
            local h = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
            local p = try(function() return localPC().Pawn end)
            if valid(p) and name(p):find("BP_Player", 1, true) and try(function() return h:IsDeath(p) end) == true then pcall(lostFightCheck, p, h) end
        end
        return
    end
    if os.clock() - lostFightAt > 90 then lostFightAt = nil; return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local p = try(function() return localPC().Pawn end)
    if valid(p) and name(p):find("BP_Player", 1, true) and try(function() return helper:IsDeath(p) end) ~= true and os.clock() - lostFightAt > 3 then
        lostFightAt = nil
        reviveDue = { why = "after the lost boss fight", at = os.clock() }
    end
end
-- Death notices (12-10, owner: "the distress signal isnt actually lost. the message is wrong because it assumes native behavior"): the
-- game's multiplayer notices for a death describe the vanilla end of co-op; with coop_keep the player comes back, the session and its
-- signal stay. CoopNative changes the notice the game asks for (UIHelper::MultiplayIconShow, its "notice:" lines); here the rules by
-- the MultiplayTextTable keys' name indices (a hook on the Blueprint widget cannot work on this UE4SS build):
--   0550 "{guestname} lost their strength... / A distress signal is being sent to other revenants." -> the game's own 0551
--        "{guestname} lost their strength..."
--   not shown (they say co-op ends; the death screen says the rest): 0510 / 0520 (our own death as host: "Your distress signal has
--   been canceled / expired"), 0560 / 0570 / 0130 (our own death as guest: "Your time as a guest has come to an end"), 0530 / 0540 /
--   0140 (the host's death on a guest: "{hostname} lost their strength... Your time as a guest has come to an end")
DN_RULES = {
    { "MultiplayText_0550", "MultiplayText_0551" },
    { "MultiplayText_0510" }, { "MultiplayText_0520" },
    { "MultiplayText_0560" }, { "MultiplayText_0570" }, { "MultiplayText_0130" },
    { "MultiplayText_0530" }, { "MultiplayText_0540" }, { "MultiplayText_0140" },
}
dnSent, dnSentAt, dnLogged = false, -1000, false
function dnNameIndex(n)
    local ok, idx = pcall(function() return FName(n, 1):GetComparisonIndex() end)   -- 1 = FNAME_Add
    if not (ok and type(idx) == "number" and idx > 0) then ok, idx = pcall(function() return FName(n):GetComparisonIndex() end) end
    return ok and type(idx) == "number" and idx > 0 and idx or nil
end
function dnTick()
    if os.clock() - dnSentAt < 120 then return end   -- again every 2 min (a CoopNative that started later gets them too)
    dnSentAt = os.clock()
    if iniHas("death_notice_fix=0") or not iniHas("coop_keep=1") then return end
    local parts, desc = {}, {}
    for _, r in ipairs(DN_RULES) do
        local f = dnNameIndex(r[1])
        local t = r[2] and dnNameIndex(r[2]) or 0
        if f and t then
            parts[#parts + 1] = f .. ":" .. t
            desc[#desc + 1] = string.format("%s #%d %s", r[1]:sub(-4), f, r[2] and ("-> " .. r[2]:sub(-4) .. " #" .. t) or "not shown")
        end
    end
    vmCmd("notekeys " .. table.concat(parts, " "))
    if not dnLogged then dnLogged = true; log("death notice: " .. #parts .. " rule(s) to CoopNative: " .. table.concat(desc, ", ")) end
end
-- Spawn queue (12-10, first 3-player session: the boss revive spawned two dead guests in the same moment; the game's RequestPlayerSpawn
-- starts one PlayerSpawner at a time (the game mode's slot +0x480) and dropped the second, so that guest had no character and the boss
-- end waited for him: deadlock). Guest spawns by the host go through this queue: one at a time, at least 1.5 s apart; a spawn that gave
-- the controller no new character within 3 s is sent again (3 tries).
psQueue, psAt = {}, -100
function psSpawn(ctx, c, at, rot, a6, skip, why)
    for _, e in ipairs(psQueue) do if e.c == c then log("spawn queue: " .. why .. " for " .. name(c) .. " -> already queued"); return true end end
    psQueue[#psQueue + 1] = { ctx = ctx, c = c, at = at, rot = rot, a6 = a6, skip = skip, why = why, tries = 0,
        queuedPawn = try(function() return c.Pawn:GetAddress() end) }
    pcall(psTick)
    return true
end
function psTick()
    local e = psQueue[1]
    if not e then return end
    local now = os.clock()
    if not valid(e.c) then table.remove(psQueue, 1); return end
    if e.sentAt then
        local q = try(function() return e.c.Pawn end)
        local qa = valid(q) and try(function() return q:GetAddress() end) or nil
        if qa and qa ~= e.oldPawn and name(q):find("BP_Player", 1, true) then
            log("spawn queue: " .. e.why .. " for " .. name(e.c) .. " done (" .. name(q) .. ")")
            table.remove(psQueue, 1); psAt = now
            return
        end
        if now - e.sentAt < 3 then return end
        if e.tries >= 3 then
            log("spawn queue: " .. e.why .. " for " .. name(e.c) .. " gave no new character after 3 tries -> given up")
            table.remove(psQueue, 1)
            return
        end
    end
    if now - psAt < 1.5 then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not e.sentAt then
        -- another move gave him a living character while this one waited: nothing to do (no second spawn on top)
        local q = try(function() return e.c.Pawn end)
        local qa = valid(q) and try(function() return q:GetAddress() end) or nil
        if qa and qa ~= e.queuedPawn and name(q):find("BP_Player", 1, true) and try(function() return helper:IsDeath(q) end) ~= true then
            log("spawn queue: " .. e.why .. " for " .. name(e.c) .. " dropped (he has a new character already: " .. name(q) .. ")")
            table.remove(psQueue, 1)
            return
        end
    end
    local ctx = valid(e.ctx) and e.ctx or localPC()
    e.oldPawn = try(function() return e.c.Pawn:GetAddress() end)
    e.tries, e.sentAt, psAt = e.tries + 1, now, now
    local ok, er = pcall(function() helper:RequestPlayerSpawn(ctx, e.c, e.at, e.rot, e.rot, e.a6, e.skip) end)
    log("spawn queue: " .. e.why .. " -> RequestPlayerSpawn(" .. name(e.c) .. ", try " .. e.tries .. ") " .. (ok and "called" or ("ERROR " .. tostring(er):sub(1, 120))))
end
-- Group respawn (R5 v1, host side, group_respawn=1). A guest who died for good is held by the veto (fieldWindow). Decided at the
-- moment of death: in combat -> he spectates until the host rests at a Mistle; out of combat -> back after RESPAWN_DELAY s.
-- He comes back through CharacterHelper:RequestPlayerSpawn for his PlayerController, next to the host, as a respawn.
local RESPAWN_DELAY = 7   -- the length of the death screen
local downed = {}   -- dead guest pawn name -> {at = os.clock(), mode = "spectate"|"respawn"}
-- Boss killed with someone dead (owner 2026-11-06): the host spawns every dead player next to a living one, the host included.
function bossKillRevive()
    if not bossReviveDue then return end
    bossReviveDue = false
    if os.clock() < bossReviveDoneUntil then return end   -- the rewards hook arms it a second time for the same kill
    bossReviveDoneUntil = os.clock() + 15
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local alive
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and not try(function() return helper:IsDeath(p) end) and not try(function() return helper:IsDying(p) end) then alive = p end
    end
    if not valid(alive) then log("boss revive: nobody alive?"); return end
    local pcl = localPC()
    local ownPawn = valid(pcl) and try(function() return pcl.Pawn end) or nil
    local hostDown = not valid(ownPawn) or try(function() return helper:IsDeath(ownPawn) end) == true
    local loc, rot, right = alive:K2_GetActorLocation(), alive:K2_GetActorRotation(), alive:GetActorRightVector()
    local n = 0
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local p = valid(c) and try(function() return c.Pawn end) or nil
        if valid(p) and try(function() return helper:IsDying(p) end) and not try(function() return helper:IsDeath(p) end) then
            local max = try(function() return helper:GetMaxHealth(p) end)
            local ok = type(max) == "number" and max > 0 and pcall(function() helper:SetHealth(p, max) end)
            log("boss revive: " .. name(p) .. " stands up (health " .. tostring(max) .. ") -> " .. tostring(ok))
            n = n + 1
        elseif valid(c) and (not valid(p) or try(function() return helper:IsDeath(p) end)) then
            n = n + 1
            local at = { X = loc.X + right.X * 150 * n, Y = loc.Y + right.Y * 150 * n, Z = loc.Z + 5 }
            local r = { Pitch = 0, Yaw = rot.Yaw, Roll = 0 }
            local ok = psSpawn(alive, c, at, r, true, false, "boss revive")
            log("boss revive: " .. name(c) .. " next to " .. name(alive) .. " -> queued " .. tostring(ok))
        end
    end
    log("boss revive: " .. n .. " player(s) brought back")
    -- only with the host down: alive, the game sends rewards and the end itself (review 11-06)
    if n > 0 and hostDown then bossForce = { at = os.clock() + 0.5, phase = 1, showAt = os.clock() + 1.5 } end
    pcall(function() local f = io.open(TRUEDEAD_FILE, "w"); if f then f:write("0"); f:close() end end)
    bossMark = nil
end
-- The game's own event for a boss area's enemy dying (owner: tie it to the game; test 07:59: it fires, also with the host down).
pcall(function()
    RegisterHook("/Script/Extensions.BossAreaBase:MulticastOnEnemyDead", function(ctx, e)
        local area = try(function() return ctx:get() end)
        local en = try(function() return e:get() end)
        local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local boss = valid(en) and try(function() return hlp:IsBoss(en) end)
        local last = valid(area) and try(function() return area:IsLastPhase() end)
        log("boss event: MulticastOnEnemyDead " .. (valid(en) and name(en) or "?") .. " boss=" .. tostring(boss) .. " lastPhase=" .. tostring(last))
        if boss and last ~= false then bossReviveUntil, bossReviveDue, bossArea = os.clock() + 8, true, area; recBossDue = true end
    end)
end)
pcall(function()
    RegisterHook("/Script/Extensions.BossAreaBase:OnAbortByPleyerCharacterDeath", function() log("boss event: OnAbortByPleyerCharacterDeath") end)
end)
-- 2026-11-06: Io kept trying to revive the dead host and stood still. A dead player in a boss fight gets the same "can never be
-- revived" answer as a true death (CoopNative.truedead, read by the IsNeverRevive hook). AI partners live on the host.
bossMark, bossMarkAt = nil, -1000
function bossDeadMark()
    if os.clock() - bossMarkAt < 1 then return end
    bossMarkAt = os.clock()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local now
    if try(function() return gs.BossAreaState end) == 2 then
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and isDownFinal(helper, p) then now = try(function() return p:GetAddress() end) end
        end
    end
    if now == bossMark then return end
    bossMark = now
    local f = io.open(TRUEDEAD_FILE, "w")
    if f then f:write(now and string.format("%X B", now) or "0"); f:close() end
    log("boss fight: never-revive mark " .. (now and string.format("on %X", now) or "cleared"))
end
-- Where a guest who died in the field comes back (owner 2026-11-06): the last Mistle used by the host or a guest in this session.
lastMistle = nil
function noteMistle(pawn, who)
    local loc = valid(pawn) and try(function() return pawn:K2_GetActorLocation() end)
    if not loc then return end
    lastMistle = { X = loc.X, Y = loc.Y, Z = loc.Z, Yaw = try(function() return pawn:K2_GetActorRotation().Yaw end) or 0 }
    log(string.format("last Mistle: used by the %s at %.0f,%.0f,%.0f", who, loc.X, loc.Y, loc.Z))
    if fogQuiet then fogQuiet(20) end
end
local function respawnGuest(helper, deadPawn, hostPawn, withAppear, atMistle)
    -- (12-10, party framework) the controller whose player the dead character is (by PlayerState), not just the last remote one
    local pc
    local dps = valid(deadPawn) and try(function() return deadPawn.PlayerState:GetAddress() end) or nil
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            local cps = try(function() return c.PlayerState:GetAddress() end)
            if dps and cps == dps then pc = c; break end
            if not dps then pc = c end
        end
    end
    if not valid(pc) and dps then
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(c) and not try(function() return c:IsLocalController() end) then pc = c end
        end
    end
    if not valid(pc) then log("group respawn: no remote PlayerController"); return false end
    local loc = hostPawn:K2_GetActorLocation()
    local rot = hostPawn:K2_GetActorRotation()
    local right = hostPawn:GetActorRightVector()
    local side = ptSide(pc)   -- (12-10) his own side: two guests are not put on one spot
    local at = { X = loc.X + right.X * 150 * side, Y = loc.Y + right.Y * 150 * side, Z = loc.Z + 5 }   -- (2026-11-06: +50 left him floating for a moment)
    local r = { Pitch = 0, Yaw = rot.Yaw, Roll = 0 }
    if atMistle then at = { X = atMistle.X, Y = atMistle.Y, Z = atMistle.Z + 5 }; r.Yaw = atMistle.Yaw end
    -- InIsSkipAppear = true: without it the guest's controller first got a PlayerSpawner (appear sequence) and he could not move
    local ok, e = psSpawn(hostPawn, pc, at, r, true, not withAppear, "group respawn"), nil
    log("group respawn: RequestPlayerSpawn(" .. name(pc) .. ") " .. (atMistle and "at the last Mistle" or "next to the host") .. (withAppear and " with the appear effect" or "") ..
        " -> " .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 120))) .. (valid(deadPawn) and (", old character's health " ..
        tostring(try(function() return helper:GetHealth(deadPawn) end)) .. " of " .. tostring(try(function() return helper:GetMaxHealth(deadPawn) end))) or ""))
    return ok
end
local function groupRespawn(rested)
    if not iniHas("group_respawn=1") then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    if try(function() return gs.BossAreaState end) == 2 then downed = {}; return end
    local pc = localPC()
    local hostPawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if rested and valid(hostPawn) then noteMistle(hostPawn, "host") end
    local grf = io.open(WIN64 .. "\\plugins\\CoopNative.guestrest", "r")
    if grf then
        grf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.guestrest")
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(c) and not try(function() return c:IsLocalController() end) then noteMistle(try(function() return c.Pawn end), "guest") end
        end
    end
    if not valid(hostPawn) or try(function() return helper:IsDeath(hostPawn) end) then downed = {}; return end
    if os.clock() < postBossUntil or os.clock() - rewardsAt < 60 then return end   -- the outro and memory bring him back themselves
    local seen = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and name(p) ~= name(hostPawn) and try(function() return helper:IsDeath(p) end) then
            local n = name(p); seen[n] = true
            local d = downed[n]
            if not d then
                d = { at = os.clock(), mode = "respawn" }
                downed[n] = d
                log("group respawn: " .. n .. " died in the field -> respawns " .. (lastMistle and "at the last Mistle" or "next to the host (no Mistle used yet)") .. " after " .. RESPAWN_DELAY .. " s")
            end
            -- (11-27) chain_follow: not while we have no control (he was put next to our hidden cutscene character at a spot without
            -- floor and died again); the last Mistle only when it is near us (the story may have taken us elsewhere)
            local cfWait = iniHas("chain_follow=1") and (not hostInControl(1.0) or gtPending == true)
            if cfWait and not d.waitLogged then d.waitLogged = true; log("group respawn: " .. n .. " waits until we have control of our character") end
            if os.clock() - d.at >= RESPAWN_DELAY and not d.done and not cfWait then
                d.done = true
                local m = lastMistle
                if m and iniHas("chain_follow=1") then
                    local hl = try(function() return hostPawn:K2_GetActorLocation() end)
                    if not hl or ((hl.X - m.X) ^ 2 + (hl.Y - m.Y) ^ 2 + (hl.Z - m.Z) ^ 2) > 20000 * 20000 then m = nil end
                end
                respawnGuest(helper, p, hostPawn, true, m)
            end   -- one try per death
        end
    end
    for n in pairs(downed) do if not seen[n] then downed[n] = nil end end
end

-- R4 stage 1 (vestige_menu=1): the Mistle menu (WDT_CheckpointMenu) disables its memory/restoration pieces whenever
-- GetRescueSignalState(self) is not Idle, i.e. as soon as a distress signal is out. Answer Idle only when the asking
-- calling object is that menu; every other caller sees the real state. Restoring may still end the signal (vanilla shows
-- "ending the distress signal" and destroys the session before the memory); CoopSeamless re-signals afterwards.
-- A Lua hook on GetRescueSignalState froze the game when the distress signal was sent (2026-10-27 21:20), so the override lives in
-- CoopNative's native hook; Lua only hands over the menu's class address once ("menuclass <hex>" in CoopNative.cmd).
local menuClassSent = false
local function sendMenuClass()
    if menuClassSent or not (iniHas("vestige_menu=1") or iniHas("teleport_vote=1")) then return end
    -- item 3 (2026-10-30): the class object exists as soon as the widget blueprint is loaded, before the first menu instance; look it
    -- up by path so the first Mistle menu is not greyed (it was handed over only after the first menu existed)
    local cls = StaticFindObject("/Game/UserInterface/CheckPointMenu/WDT_CheckpointMenu.WDT_CheckpointMenu_C")
    if not valid(cls) then
        local m = FindFirstOf("WDT_CheckpointMenu_C")
        cls = valid(m) and try(function() return m:GetClass() end) or nil
    end
    local addr = valid(cls) and try(function() return cls:GetAddress() end)
    if not addr then return end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("menuclass %X\n", addr)); c:close(); menuClassSent = true end
    log(string.format("vestige menu: WDT_CheckpointMenu_C class at 0x%X sent to CoopNative", addr))
end

-- Vestige restoration with a session (vestige_keep=1, R4 stage 2): CoopNative answers "no session" to the restoration screen's
-- IsCreateSession / GetOnlineOtherPlayerNum; Lua hands over that screen's class once ("restclass <hex>"), like the menu class.
local restClassSent = nil   -- (unused since kit 250)
-- (kit 250) Crash fix (guest 19:01:37 at his join, UE4SS.dll+0xC77A80 on the game thread): kit 249 looked the restoration screen class
-- and the companions' talk menu classes up by path every few seconds (StaticFindObject); Cyllene's menu class of HIS world (found
-- 19:01:24) was being removed when he joined. Now CoopNative gets each class NAME's index once at start (an FName index never
-- changes and needs no world). Only if this UE4SS cannot give name indices: the classes of menu/screen INSTANCES that exist (guarded
-- searches, after the world has settled), never a class by path.
local function vkCmd(line)
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(line .. "\n"); c:close(); return true end
    return false
end
local function nameIndex(n)
    local ok, idx = pcall(function() return FName(n, 1):GetComparisonIndex() end)   -- 1 = FNAME_Add
    if not (ok and type(idx) == "number" and idx > 0) then ok, idx = pcall(function() return FName(n):GetComparisonIndex() end) end
    if ok and type(idx) == "number" and idx > 0 then return idx end
    return nil, idx
end
VEST_MENU_NAMES = { "BP_Scenario_Base01_Io_Menu_C", "BP_Scenario_Base01_leda_Menu_C", "BP_Scenario_Base01_cyllene_Menu_C",
                    "BP_Scenario_Base01_thebe_Menu_C", "BP_Scenario_Base01_themisto_Menu_C", "BP_Scenario_Base01_relics_Menu_C" }
vkByName, vkInstSent, vkAt = nil, {}, -1000
local function sendRestoreClass()
    if not iniHas("vestige_keep=1") then return end
    if vkByName == nil then
        local n, err = 0, nil
        local ri, re = nameIndex("BP_BCRestorationUIComponent_C")
        if ri and vkCmd("restname " .. ri) then n = n + 1 else err = re end
        local di = nameIndex("VestigeRestoreConfirmDialog")
        if di then vkCmd("restdlgname " .. di) end
        for _, cn in ipairs(VEST_MENU_NAMES) do
            local i, e = nameIndex(cn)
            if i and vkCmd("vestmenuname " .. i) then n = n + 1 else err = err or e end
        end
        vkByName = n == 1 + #VEST_MENU_NAMES
        log("vestige: " .. n .. " of " .. (1 + #VEST_MENU_NAMES) .. " class name indices (restoration screen, talk menus) sent to CoopNative" ..
            (vkByName and "" or (" -> the rest by their instances (" .. tostring(err):sub(1, 100) .. ")")))
    end
    if vkByName then return end
    local now = os.clock()
    if now - vkAt < 2 or not streamSettled(now) or not worldSettledAfterTravel(now) then return end
    vkAt = now
    for _, cn in ipairs({ "BP_BCRestorationUIComponent_C", table.unpack(VEST_MENU_NAMES) }) do
        local m = FindFirstOf(cn)
        local cls = valid(m) and try(function() return m:GetClass() end) or nil
        local addr = valid(cls) and try(function() return cls:GetAddress() end)
        if addr and vkInstSent[cn] ~= addr then
            local cmd = cn == "BP_BCRestorationUIComponent_C" and "restclass" or "vestmenu"
            if vkCmd(string.format("%s %X", cmd, addr)) then vkInstSent[cn] = addr; log(string.format("vestige: %s class at 0x%X (from an open instance) sent to CoopNative", cn, addr)) end
        end
    end
end
local function sendVestMenus() end   -- (kit 250: done by sendRestoreClass)

-- Keep a guest dying instead of dead (keep_dying=1, both PCs, R5 v2). Patching the guest's death sequence after a respawn left him
-- without input (session 8), so CoopNative vetoes the final death for the characters listed in CoopNative.protect while the host
-- lives: on the host the guests' pawns (the host decides e.g. fall deaths, TryExecuteDeath), on the guest his own pawn (his game
-- decides an expired dying countdown itself, DeathProcess). The guest stays in the revivable dying state and his death sequence never
-- starts. On the host's next Mistle rest every dying guest is set to full health (first revive attempt).
local lastProtect, keepErr, teleportErr
local oldPawns = {}   -- {p, n, at}: dissolved pawns to remove after the respawn
local tdSeen, pendingRespawn = {}, false   -- tdSeen[addr] = {at, down}: first sighting of a true-death marker
local guestFallAt = {}                     -- host: guest pawn address -> last time it fell fast (os.clock)
local TRUEDEAD_PATH = WIN64 .. "\\plugins\\CoopNative.truedead"
-- The revive window running out dissolves the character (bIsDisappearExpression; the ExecuteDisappearExpression thunk was not the
-- path, session 8), and a guest revived after it stayed invisible on both PCs. Undo it on revival: switch the dissolve off (a
-- multicast from the host reaches both PCs) and make every skeletal mesh visible again; log the state before and after.
local function makeVisible(helper, p, who)
    local before = tostring(try(function() return p.bIsDisappearExpression end)) .. "/" .. tostring(try(function() return helper:IsVanish(p) end))
    local a = pcall(function() p:Multicast_SetEnableDisappearExpression(false) end)
    local b = pcall(function() p.bIsDisappearExpression = false end)
    local c = pcall(function() helper:SetAllSkeletalMeshVisibility(p, true) end)
    local after = tostring(try(function() return p.bIsDisappearExpression end)) .. "/" .. tostring(try(function() return helper:IsVanish(p) end))
    log("keep dying: " .. who .. " make " .. name(p) .. " visible: disappear/vanish " .. before .. " -> " .. after ..
        " (multicast " .. tostring(a) .. ", flag " .. tostring(b) .. ", meshes " .. tostring(c) .. ")")
end
-- Home Base with the session kept (2026-11-06, diagnostic). Home Base is streamed into MainGame like every stage (29 sublevels in its list), yet
-- at the 10-29 test the host arrived in empty space and fell: its levels came up only after the session had ended. This logs every Home
-- Base level twice a second for 45 s, holds the host in the air until the geometry is there, and forces the levels after 10 s if nothing moved.
hbLevels, hbAt, hbNext, hbForced, hbStart = nil, 0, 0, false, false
-- The game's Home Base mode (values read on the host at Home Base, 10-30): no weapon, no veil, no dash or attack. Each game sets it for its own
-- character; on a guest nobody does, so he kept weapon and veil over the Home Base animations.
function hbBaseInfo()
    return { FieldType = 1, HeadUpDisplayType = 1, LimitMoveType = 0, bCanDash = false, bCanAttack = false, bWeaponVisibility = false, bCanStep = false, UseItemType = 1,
             bCanFieldMenu = true, CameraType = 0, ClothType = 0, bToxicGuardMaskInnerVisibility = false, bToxicGuardMaskOuterVisibility = false, bJinkakuVisibility = false,
             CameraLightIntensity = 0, bNowAvatarCustomizing = false, bSpecialGimmickActive = false }
end
-- the guest's talk fix needs the name of the script function (see CoopNative)
talkSent, talkAt = false, -1000
function talkFnSend()
    if talkSent or os.clock() - talkAt < 5 then return end
    talkAt = os.clock()
    local f = StaticFindObject("/Game/Cinematics/Scenario/Common/Blueprints/Base/BP_ScenarioStarter.BP_ScenarioStarter_C:ProcessInputButtonEvent")
    local a = valid(f) and try(function() return f:GetAddress() end)
    if not a then return end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("talkfn %X\n", a)); c:close(); talkSent = true; log(string.format("talk: ProcessInputButtonEvent at %X sent to CoopNative", a)) end
end
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text == "CoopHBStart" then hbStart, hbGuestWait, hbTarget, hbEnterAt, hbPlacedAt = true, true, nil, os.clock(), nil; hbFlowAt = os.clock()
        elseif text == "CoopHBLeave" then hbLeaveIn, hbDest = true, nil; hbFlowAt = os.clock()
        elseif text == "CoopHBFree" then hbFreeAt = os.clock(); log("hb: the host let us go")
        elseif text and text:find("^CoopRoster:") then
            pcall(ptRosterIn, text)
        elseif text and text:find("^CoopVote:") then
            local fid, pid, fromGuest, vtext = text:match("^CoopVote:(%-?%d+),(%-?%d+),(%d),?(.*)$")
            local mine = voteMineAt and os.clock() - voteMineAt < 40
            log("teleport vote: the host asks (FieldID " .. tostring(fid) .. ", from " .. (fromGuest == "1" and "a guest" or "the host") .. ")" .. (mine and ", our own proposal" or "") .. ": " .. tostring(vtext))
            if vtext == nil or vtext == "" then vtext = (fromGuest == "1" and "Your partner" or "The host") .. " wants to travel to another Mistle." end
            if not mine and iniHas("test_autovote=1") then
                log("teleport vote: answered yes at once (test_autovote)")
                pcall(fsToHost, 17, 1)
            elseif not mine then voteOpenDialog(vtext) end
        elseif text and text:find("^CoopVoteEnd:") then
            local ok = text:sub(13) == "1"
            log("teleport vote: over, " .. (ok and "everyone agreed" or "cancelled"))
            voteCloseDialog()
            local reason = text:match("^CoopVoteEnd:0,(.+)$")
            if rvMine then
                local a = rvMine.addr
                rvMine = nil
                pcall(rvDecide, a, ok, reason)
                reason = nil
            elseif not ok and memHeld then memSkipHeld("vote cancelled"); votePopup("Memory cancelled" .. (reason and (": " .. reason) or ""))
            elseif not ok and voteMineAt and os.clock() - voteMineAt < 40 then voteLiftOwnFade(); votePopup("Teleport cancelled" .. (reason and (": " .. reason) or "")) end
            voteMineAt = nil
        elseif text and text:find("^CoopItemGate:") then
            pcall(itemGateReceive, text:sub(14))
        elseif text and text:find("^CoopMemGo:") then
            pcall(memPlayLocal, text:sub(11), "the host")
        elseif text and text:find("^CoopMemory:") then
            pcall(vestigeRelayPlay, text:sub(12), "the host")
        elseif text and text:find("^CoopItemShow:") then
            pcall(itemMirrorReceive, text:sub(14), true)
        elseif text and text:find("^CoopItemHide:") then
            pcall(itemMirrorReceive, text:sub(14), false)
        elseif text and text:find("^CoopMapIcons:") then
            pcall(mapMirrorReceive, text:sub(14))
        elseif text and text:find("^CoopGWall:") then
            local wn, wv = text:match("^CoopGWall:([^:]+):(%d)$")
            if wn then
                gwWant = gwWant or {}
                if gwWant[wn] ~= (wv == "1") then log("fog: the host's game wall " .. wn .. " is " .. (wv == "1" and "on" or "off")) end
                gwWant[wn] = (wv == "1")
            end
        elseif text and text:find("^CoopCmd:") and iniHas("test_commands=1") then
            local cmd = text:sub(9)
            local native = cmd:match("^native (.+)$")
            local fc = io.open(WIN64 .. "\\plugins\\" .. (native and "CoopNative.cmd" or "CoopProbe.cmd"), "a")
            if fc then fc:write((native or cmd) .. "\n"); fc:close() end
            log("command from the host: " .. cmd)
        elseif text and text:find("^CoopClock:") then
            local hh, mm, ss = text:match("^CoopClock:(%d+):(%d+):([%d.]+)")
            local oh, om, os2 = stamp():match("^(%d+):(%d+):([%d.]+)")
            if ss and os2 then
                local diff = (tonumber(hh) * 3600 + tonumber(mm) * 60 + tonumber(ss)) - (tonumber(oh) * 3600 + tonumber(om) * 60 + tonumber(os2))
                if diff > 43200 then diff = diff - 86400 elseif diff < -43200 then diff = diff + 86400 end
                if not clockDiff or math.abs(diff - clockDiff) > 0.25 or os.clock() - (clockLogAt or -1000) > 300 then
                    clockDiff, clockLogAt = diff, os.clock()
                    log(string.format("clock: host time minus ours = %+.3f s (host %s)", diff, text:sub(11)))
                end
            end
        elseif text and text:find("^CoopField:") then
            local f = text:sub(11)
            alHostField = f
            if alCur == nil then alCur = f; log("airlock: the host says the current field is " .. f .. " (until our own levels tell)") end
        elseif text and text:find("^CoopFieldStream:") then
            local on = text:sub(-1) == "1"
            local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
            if f then f:write("fieldstream " .. (on and 1 or 0) .. "\n"); f:close() end
            log("fieldstream: the host turned it " .. (on and "on" or "off") .. " for us")
        elseif text and text:find("^CoopFadeMode:") then tpUsage = tonumber(text:match("(%d+)$"))
        elseif text and text:find("^CoopHBDest:") then
            local x, y, z = text:match("^CoopHBDest:([-%d.]+),([-%d.]+),([-%d.]+)")
            if z then hbDest = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }; log("hb: leaving, the host's target is " .. x .. " " .. y .. " " .. z) end
        elseif text and text:find("^CoopHBAt:") then
            local x, y, z = text:match("^CoopHBAt:([-%d.]+),([-%d.]+),([-%d.]+)")
            if z then hbTarget = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
        end
    end)
end)
-- 11-06 09:28: held on his PC he still fell (39036, then 37222...) and died: the host simulates his character, and its copy lost the ground when
-- the field streamed away there. So the host holds its copy in the air, from the teleport until he stands in Home Base.
-- 11-06 baseinfo: his character has the mode (weapon and veil off, like the host's), yet both stayed: a character reads it when it is made, his already
-- exists. These re-apply it. (Untested.)
function hbApplyLook(hlp, p)
    local a, ea = pcall(function() hlp:UpdateJinkakuVisibility(p) end)
    local b, eb = pcall(function() hlp:OnAnimNotifyStateChangeVisibilityOfWeapon(p, false, 0.0) end)
    -- 11-06: the face mask stayed on in the lounge. Home Base info has both mask flags off, the same call for them as for the veil.
    local c, ec = pcall(function() hlp:SetToxicGuardMaskVisibility(p, false); hlp:SetToxicGuardMaskInnerVisibility(p, false); hlp:SetToxicGuardMaskOuterVisibility(p, false) end)
    log("hb: veil, weapon and mask re-applied on " .. name(p) .. " -> " .. (a and "ok" or tostring(ea):sub(1, 80)) .. ", " .. (b and "ok" or tostring(eb):sub(1, 80)) .. ", " .. (c and "ok" or tostring(ec):sub(1, 80)))
end
function hbInBase()
    local fm = FindFirstOf("AppFieldManager")
    return valid(fm) and try(function() return fm:IsInHideout(fm) end) == true
end
-- Leaving Home Base, 11-06 22:34: the teleport driver had nothing to wait for and the game asked for no stage level in 44 s, with both of us at the target and LSV_Base01
-- still wanted: the volumes did not react to where we stand. Why is open, so this finds the volumes around us (CoopNative "vols"), logs their state, clears a disabled one,
-- and after 3 s more asks for their levels itself, as the volume would.
hbAskNext, hbAskPending, hbAskVols, hbAskClearedAt, hbAskLevels, hbAllLevels, hbVolMap = 0, false, nil, nil, nil, {}, {}
hbDest, hbDestNext, hbLeaveGood, hbArrivedAt, hbFadeOn, hbAfterUntil, hbAfterNext = nil, 0, false, nil, false, 0, 0
function hbAskReset()
    hbAskNext, hbAskPending, hbAskVols, hbAskClearedAt, hbAskLevels, hbAllLevels, hbVolMap = 0, false, nil, nil, nil, {}, {}
    hbDestNext, hbLeaveGood, hbArrivedAt, hbFadeOn, hbToldHost, hbGuestStage = 0, false, nil, false, false, false
    pcall(ptClear, "hbStage")
    hbLeaveOld = nil
end
-- 11-07 08:55: the running driver was never seen in the 3.9 s before arrival, so the target is known at arrival at the earliest. The host sends it to the guests then: he loads the
-- stage in Home Base, behind his fade, and his new character comes only when the host's stage is shown (08:55: spawned while 60 levels streamed, host crashed 3 s later).
function hbSendDest(mine)
    local l = valid(mine) and try(function() return mine:K2_GetActorLocation() end)
    if not l then return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            pcall(function() c:ClientMessage(string.format("CoopHBDest:%.1f,%.1f,%.1f", l.X, l.Y, l.Z), FName("None"), 0) end)
        end
    end
end
-- black until both are there: our own fade (teleport usage 48), from the Mistle on, as the guest's. The game lifts its own (usage 101) at arrival, and it must: 11-07 09:30 with that
-- unfade kept back (CoopNative "fadehold", not used any more) no level was asked for on either PC, the forced flags did not hold, and both fell after the 45 s.
function hbFade(on, pawn)
    local a = valid(pawn) and try(function() return pawn:GetAddress() end)
    if not a then return end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("tpfade %X %d%s\n", a, on and 1 or 0, tpUsageArg())); c:close() end
    hbFadeOn = on
    log("hb: leaving, screen " .. (on and "stays black until the stage and the guests are here" or "back"))
end
-- 11-09 20:00: the guest was released into the Duomo with all 24 stage levels shown for 2.5 s, fell 3 m (no floor on his PC yet) into a kill zone and died.
-- "Levels shown" is not "floor there": ask the character's own movement for the floor under it (K2_FindFloor) before the hold ends.
hbFloorErr, hbFloorLogAt = nil, 0
function hbFloorOk(p, now, since)
    local cm = valid(p) and try(function() return p.CharacterMovement end) or nil
    local loc = valid(p) and try(function() return p:K2_GetActorLocation() end) or nil
    if not valid(cm) or not loc then return true end
    local waited = now - (since or now)
    if hbFloorErr then return waited >= 8 end
    local res = {}
    local ok, e = pcall(function() cm:K2_FindFloor(loc, res) end)
    local hit, walk, dist = res.bBlockingHit, res.bWalkableFloor, res.FloorDist
    if not ok or hit == nil then
        hbFloorErr = ok and "no result fields" or tostring(e):sub(1, 100)
        log("hb: floor check unavailable (" .. hbFloorErr .. "): waiting 8 s instead")
        return waited >= 8
    end
    if now - hbFloorLogAt > 1 then
        hbFloorLogAt = now
        log(string.format("hb: floor under %s: hit %s walkable %s dist %s (waited %.1f s)", name(p), tostring(hit), tostring(walk), tostring(dist), waited))
    end
    if hit == true and walk == true and type(dist) == "number" and dist < 200 then return true end
    return waited >= 40   -- never hold for ever
end
-- Fall rescue (11-09): whatever the checks say, a character that drops 15 m below the place it was held at within a minute after the release has fallen through the world:
-- it is put back there and held again until the floor check passes (3 times at most per window).
hbHoldPos, hbRescueUntil, hbRescues, hbHoldPawn, hbRescueAt = nil, 0, 0, nil, -1000
hbEntryFade, hbEntryOffAt, hbEntryUsed = false, nil, false
function hbRescueTick()
    local now = os.clock()
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) or not name(mine):find("BP_Player", 1, true) then return end
    local lp = try(function() return mine:K2_GetActorLocation() end)
    if not lp then return end
    local cm = try(function() return mine.CharacterMovement end)
    local ma = try(function() return mine:GetAddress() end)
    if ma ~= hbHoldPawn then hbHoldPawn, hbHoldPos, hbRescues = ma, nil, 0 end   -- a new character: its own hold
    if now < hbUntil and valid(cm) and try(function() return cm.MovementMode end) == 5 and lp.Z > -1000 then
        -- held flying (by us, or by the host on a guest): where it is is where it is held; a hold seen in the window arms the rescue
        hbHoldPos = { X = lp.X, Y = lp.Y, Z = lp.Z }
        hbRescueUntil = math.max(hbRescueUntil, now + 20)
    end
    if not hbHoldPos or now >= hbRescueUntil or hbRescues >= 3 or now - hbRescueAt < 3 then return end
    local fallMode = valid(cm) and try(function() return cm.MovementMode end)
    local fallVz = try(function() return mine:GetVelocity().Z end) or 0
    if lp.Z < hbHoldPos.Z - 1500 and fallMode == 3 and fallVz < -1500 then
        hbRescueAt = now
        hbRescues = hbRescues + 1
        local rot = try(function() return mine:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }
        local ok = pcall(function() mine:K2_TeleportTo({ X = hbHoldPos.X, Y = hbHoldPos.Y, Z = hbHoldPos.Z + 20 }, rot) end)
        if valid(cm) then
            pcall(function() cm:StopMovementImmediately() end)
            pcall(function() cm:SetMovementMode(5, 0) end)
        end
        hbReady, hbHover, hbUntil, hbAt = false, true, now + 30, now
        hbRescueUntil = now + 60
        if hbEntryUsed then
            hbEntryFade, hbEntryOffAt = true, nil
            hbFade(true, mine)
        end
        log(string.format("hb: FELL THROUGH (z %.0f, held at %.0f): back to the hold %s, held again (%d of 3)", lp.Z, hbHoldPos.Z, tostring(ok), hbRescues))
    end
end
-- what the characters do after the hold, 11-07: "stuck in the air" at ground height
function hbAfterLog()
    local now = os.clock()
    if now >= hbAfterUntil or now < hbAfterNext then return end
    hbAfterNext = now + 1
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(p) then return end
    local l = try(function() return p:K2_GetActorLocation() end)
    local v = try(function() return p:GetVelocity() end)
    log(string.format("hb: after the hold: %s at %s, mode %s, speed %s, move input ignored %s", name(p), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?",
        tostring(try(function() return p.CharacterMovement.MovementMode end)), v and string.format("%.0f", math.sqrt(v.X * v.X + v.Y * v.Y)) or "?",
        tostring(try(function() return pc:IsMoveInputIgnored() end))))
end
function hbAskSend(loc)
    os.remove(WIN64 .. "\\plugins\\CoopNative.volsout")
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.vols", "w")
    if not f then return end
    f:write(string.format("%.0f %.0f %.0f\n", loc.X, loc.Y, loc.Z))
    hbVolMap = {}
    for _, v in ipairs(FindAllOf("AppLevelStreamingVolume") or {}) do
        local a = valid(v) and try(function() return v:GetAddress() end)
        if a then hbVolMap[string.format("%X", a)] = v; f:write(string.format("%X\n", a)) end
    end
    f:close()
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("vols\n"); c:close() end
    hbAskPending = true
end
function hbAskRead()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.volsout", "r")
    if not f then return nil end
    local s = f:read("*a") or ""
    f:close()
    if not s:find("done", 1, true) then return nil end
    local out = {}
    for a in s:gmatch("(%x+)%s") do
        local v = hbVolMap[a]
        if valid(v) and not name(v):find("Base", 1, true) then out[#out + 1] = v end
    end
    return out
end
function hbAskForce(want)
    if hbAskLevels then
        for _, l in ipairs(hbAskLevels) do if valid(l) then pcall(function() l.bShouldBeLoaded = true; l.bShouldBeVisible = true end) end end
        return
    end
    local names, nn = {}, 0
    for _, v in ipairs(hbAskVols) do
        pcall(function() v.StreamingLevelNames:ForEach(function(_, e)
            local s = e:get():ToString()
            names[s:match("[^/]+$") or s] = true
            nn = nn + 1
        end) end)
    end
    hbAskLevels = {}
    for _, e in ipairs(hbAllLevels) do
        if names[e.p:match("[^/]+$") or e.p] then hbAskLevels[#hbAskLevels + 1] = e.l end
    end
    log("hb: leaving, the game asked for " .. want .. " stage levels; asking for " .. #hbAskLevels .. " levels of " .. nn .. " names in " .. #hbAskVols .. " volumes ourselves")
    hbAskForce(want)
end
function hbLeaveAsk(now, want, mine)
    if hbAskLevels then hbAskForce(want); return end
    if hbAskVols then
        if want == 0 then hbAskForce(want) end
        return
    end
    if hbAskPending then
        local vols = hbAskRead()
        if not vols then return end
        hbAskPending = false
        if #vols == 0 then return end
        local fm = FindFirstOf("AppFieldManager")
        log("hb: leaving, field tracking " .. tostring(valid(fm) and try(function() return fm:IsFieldTrackingActive(fm) end)) .. ", in Home Base " .. tostring(hbInBase()))
        local parts, cleared = {}, 0
        for _, v in ipairs(vols) do
            local dis = try(function() return v.bDisabled end)
            parts[#parts + 1] = name(v) .. " disabled=" .. tostring(dis) .. " wants=" .. tostring(try(function() return v:IsEitherLevelShouldBeLoaded() end))
            if dis == true and pcall(function() v:SetForceDisable(false); v.bDisabled = false end) then cleared = cleared + 1 end
        end
        log("hb: leaving, volumes around us: " .. table.concat(parts, " | "):sub(1, 500) .. (cleared > 0 and (" -> " .. cleared .. " enabled") or ""))
        hbAskVols, hbAskClearedAt = vols, now
        return
    end
    if now < hbAskNext then return end
    hbAskNext = now + 1
    local loc = hbDest or (valid(mine) and try(function() return mine:K2_GetActorLocation() end))
    if loc then hbAskSend(loc) end
end
-- Leaving Home Base with a guest: the same hold as on the way in (11-06 14:32)
function hbLeaveStart()
    local guests = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then guests[#guests + 1] = c end
    end
    if #guests == 0 then return end
    hbUntil, hbAt, hbNext, hbForced, hbReady, hbLevels = os.clock() + 45, os.clock(), 0, false, false, nil
    hbLeave, hbLeaveArrived, hbLeaveOk, hbHostHold, hbRelease = true, false, nil, true, nil
    hbHoldFrom = os.clock() + 1.2
    hbBrought, hbGuestFloor = false, false
    pcall(ptClear, "hbFloor")
    hbEntryFade, hbEntryOffAt, hbEntryUsed = false, nil, false
    hbAskReset()
    hbDest = nil
    local pcs = localPC()
    hbFade(true, valid(pcs) and try(function() return pcs.Pawn end) or nil)
    log("hb: leaving Home Base with " .. #guests .. " guest(s): held until the stage is there")
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    for _, c in ipairs(guests) do
        pcall(function() c:ClientMessage("CoopHBLeave", FName("None"), 0) end)
        local g = try(function() return c.Pawn end)
        if valid(g) and iniHas("hb_base_mode=1") then pcall(function() helper:ClearRestrictedActionInBaseInfoHost(g) end) end
    end
end
-- a guest under the floor cannot get out by himself (11-07: 80 units below us, stuck); the host's own height is the ground here
function hbLiftGuests()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local hp = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not hp then return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local gp = valid(g) and try(function() return g:K2_GetActorLocation() end)
        if gp and gp.Z < hp.Z - 40 then
            local to = { X = gp.X, Y = gp.Y, Z = hp.Z + 30 }
            local ok, moved = pcall(function() return g:K2_TeleportTo(to, try(function() return g:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }) end)
            log(string.format("hb: %s was %.0f under us, lifted -> %s %s", name(g), hp.Z - gp.Z, tostring(ok), tostring(moved)))
        end
    end
end
function hbGuestsHere()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local hp = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not hp then return true end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local gp = valid(g) and try(function() return g:K2_GetActorLocation() end)
        if gp then
            local dx, dy, dz = gp.X - hp.X, gp.Y - hp.Y, gp.Z - hp.Z
            if dx * dx + dy * dy + dz * dz > 2000 * 2000 then
                local to = { X = hp.X + 150, Y = hp.Y, Z = hp.Z + 5 }
                local ok, moved = pcall(function() return g:K2_TeleportTo(to, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                hbRetryLogs = (hbRetryLogs or 0) + 1
                if hbRetryLogs <= 10 then log(string.format("hb: %s is still at z=%.0f, moving him again -> %s, answer %s", name(g), gp.Z, tostring(ok), tostring(moved))) end
                return false
            end
        end
    end
    return true
end
function hbHoldGuests(mode)
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local gm = valid(g) and try(function() return g.CharacterMovement end) or nil
        if valid(gm) and try(function() return gm.MovementMode end) ~= mode then
            pcall(function() gm:StopMovementImmediately() end)
            pcall(function() gm:SetMovementMode(mode, 0) end)
        end
    end
end
-- every character for CoopNative's appear lock (see clear_holder_flags)
hbHoldersAt = -1000
function hbHolders()
    if os.clock() - hbHoldersAt < 2 then return end
    hbHoldersAt = os.clock()
    local list = {}
    for _, q in ipairs(FindAllOf("Character") or {}) do
        local a = valid(q) and try(function() return q:GetAddress() end)
        if a then list[#list + 1] = string.format("%X", a) end
    end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.holders", "w")
    if f then f:write(table.concat(list, " ")); f:close() end
end
function hbWatch()
    pcall(hbAfterLog)
    local path = WIN64 .. "\\plugins\\CoopNative.hbwatch"
    local f = io.open(path, "r")
    if f or hbStart then
        if f then f:close(); os.remove(path) end
        hbStart = false
        hbUntil, hbAt, hbNext, hbForced, hbReady, hbLevels = os.clock() + 45, os.clock(), 0, false, false, nil
        hbLeave, hbLeaveArrived, hbLeaveOk = false, false, nil
        hbBrought, hbGuestFloor = false, false
        pcall(ptClear, "hbFloor")
        log("hb: teleport to Home Base with the session kept, watching the levels")
        if REC then recSchedule("hb") end
        if not f then
            local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
            if c then c:write("hbstart\n"); c:close() end
        end
        -- 11-06: his ground streams away with the host's departure; twice he was already falling when the host moved him, and then the move
        -- did not stop him (the 08:49 run just won that race). So he is held in the air from the very start.
        local gss = appGS()
        if f and valid(gss) and try(function() return gss.Role end) == 3 and not soloHost() then
            hbHostHold, hbRelease = true, nil
            hbHoldFrom = os.clock() + 1.2
            hbEntryFade, hbEntryOffAt, hbEntryUsed = true, nil, true
            local pce = localPC()
            hbFade(true, valid(pce) and try(function() return pce.Pawn end) or nil)
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then pcall(function() c:ClientMessage("CoopHBStart", FName("None"), 0) end) end
            end
        end
    end
    if hbLeaveIn then
        hbLeaveIn = false
        hbUntil, hbAt, hbNext, hbForced, hbReady, hbLevels = os.clock() + 45, os.clock(), 0, false, false, nil
        hbLeave, hbLeaveArrived, hbLeaveOk, hbGuestWait, hbTarget = true, true, nil, false, nil
        hbAskReset()
        -- 11-07 12:18: his stage came while he still stood in Home Base, "not in Home Base" turned true there (the field follows the levels), he was let go, and fell
        -- through Home Base (its levels go with the host's), 40117 -> 34566, before his new character came: emptiness, fall damage. Ready only with the new character.
        local pco = localPC()
        local old = valid(pco) and try(function() return pco.Pawn end) or nil
        hbLeaveOld = valid(old) and try(function() return old:GetAddress() end) or nil
        log("hb: the host leaves Home Base, we hover until the stage is here")
        if iniHas("hb_base_mode=1") then
            local pcl = localPC()
            local me = valid(pcl) and try(function() return pcl.Pawn end) or nil
            local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
            if valid(me) then pcall(function() hlp:ClearRestrictedActionInBaseInfo(me) end) end
        end
    end
    local now = os.clock()
    if hbHostHold then
        if hbBrought and not hbGuestFloor then pcall(fsHostIn) end
        if hbBrought and (hbReady or now > hbUntil) and (hbGuestFloor or now - hbBroughtAt > 15) then
            if not hbGuestFloor then log("hb: the guest never said his floor is there (15 s): letting him go anyway") end
            hbBrought, hbRelease = false, now + 1
        end
        -- 11-06 13:58: the move answered "ok" but he stayed in the old area, was let go 2 s later and fell. He stays held until he is really here.
        if hbRelease and now >= hbRelease and now < hbUntil + 60 and not hbGuestsHere() then
            hbRelease = now + 1
            hbHoldGuests(5)
        elseif hbRelease and now >= hbRelease or now > hbUntil + 60 then
            local lm = hbLeave and 3 or 1
            if hbLeave then pcall(hbLiftGuests) end
            hbHostHold, hbRelease, hbLeave = false, nil, false
            hbHoldGuests(lm)
            log("hb: guests released, walking")
            for _, cf in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(cf) and not try(function() return cf:IsLocalController() end) then pcall(function() cf:ClientMessage("CoopHBFree", FName("None"), 0) end) end
            end
            if hbFadeOn then
                local pcf = localPC()
                hbFade(false, valid(pcf) and try(function() return pcf.Pawn end) or nil)
            end
        elseif now >= (hbHoldFrom or 0) then hbHoldGuests(5) end
    end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local cm = valid(mine) and try(function() return mine.CharacterMovement end) or nil
    if hbEntryFade and hbEntryOffAt and now >= hbEntryOffAt then
        hbEntryFade, hbEntryOffAt = false, nil
        hbFade(false, mine)
    end
    if now > hbUntil then
        if hbFadeOn then hbFade(false, mine) end
        if hbHover then
            hbHover = false
            if valid(cm) then pcall(function() cm:SetMovementMode(hbLeave and 3 or 1, 0) end) end
            log("hb: window over without the geometry -> walking again")
        end
        return
    end
    -- leaving: only held when we are at the target with nothing under us; a character that arrives on the floor stays out of this
    local mineAddr = valid(mine) and try(function() return mine:GetAddress() end)
    local oldChar = hbLeave and not hbHostHold and hbLeaveOld ~= nil and mineAddr == hbLeaveOld
    local hoverNow = not hbReady and (not hbLeave or oldChar or (hbLeaveArrived and not hbLeaveGood)) and os.clock() >= (hbFlowAt or -1000) + 1.2
    if hoverNow and valid(cm) and try(function() return cm.MovementMode end) ~= 5 then pcall(function() cm:SetMovementMode(5, 0) end); hbHover = true end
    if hbTarget and valid(mine) then   -- his own game moves him, until he is really there
        local gp = try(function() return mine:K2_GetActorLocation() end)
        if gp then
            local dx, dy, dz = gp.X - hbTarget.X, gp.Y - hbTarget.Y, gp.Z - hbTarget.Z
            if dx * dx + dy * dy + dz * dz < 300 * 300 then
                log(string.format("hb: we are next to the host at z=%.0f", gp.Z))
                hbPlacedAt = now
                hbTarget, hbGuestWait = nil, false
            else
                local ok, moved = pcall(function() return mine:K2_TeleportTo(hbTarget, try(function() return mine:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                hbMoveLogs = (hbMoveLogs or 0) + 1
                if hbMoveLogs <= 12 then log(string.format("hb: moving ourselves next to the host (z=%.0f -> %.0f) %s, answer %s", gp.Z, hbTarget.Z, tostring(ok), tostring(moved))) end
            end
        end
    end
    if now < hbNext then return end
    hbNext = now + 0.5
    pcall(hbHolders)
    if not hbLevels or #hbLevels == 0 then
        hbLevels = {}
        local total, samples = 0, {}
        for _, cls in ipairs({"LevelStreamingKismet", "LevelStreamingAlwaysLoaded", "LevelStreaming"}) do
            for _, l in ipairs(FindAllOf(cls) or {}) do
                if valid(l) then
                    total = total + 1
                    -- 11-06 08:34: PackageName:ToString found nothing; several ways, and raw samples in the log
                    local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
                    if type(pkg) ~= "string" then pkg = try(function() return l.PackageNameToLoad:ToString() end) end
                    if type(pkg) ~= "string" then pkg = try(function() return l.PackageName:ToString() end) end
                    if type(pkg) ~= "string" then pkg = "" end
                    if #samples < 4 then samples[#samples + 1] = name(l) .. "=" .. pkg:sub(-40) end
                    if hbLeave then
                        hbAllLevels[#hbAllLevels + 1] = { l = l, p = pkg }
                        -- leaving: the static mesh levels of any other area; the ones the game asks for decide
                        if pkg:find("/Environment/", 1, true) and pkg:find("_SM", 1, true) and not pkg:find("Base0", 1, true) then hbLevels[#hbLevels + 1] = { l = l, n = pkg:match("([^/]+)$") or pkg } end
                    elseif pkg:find("Base01_Hideout", 1, true) and pkg:find("Environment", 1, true) then hbLevels[#hbLevels + 1] = { l = l, n = pkg:match("Hideout_([%w_]+)$") or pkg:match("([^/]+)$") } end
                end
            end
        end
        log("hb: " .. #hbLevels .. " Home Base levels of " .. total .. " found; samples " .. table.concat(samples, " | "))
        local vols = {}
        for _, v in ipairs(FindAllOf("AppLevelStreamingVolume") or {}) do
            if valid(v) and name(v):find("Base", 1, true) then vols[#vols + 1] = name(v) .. " should=" .. tostring(try(function() return v:IsEitherLevelShouldBeLoaded() end)) .. " autoKeep=" .. tostring(try(function() return v.bAutoEnableFromFirstSpawnToQuitGame end)) end
        end
        log("hb: volumes " .. table.concat(vols, " | "):sub(1, 500))
    end
    local parts, loaded, visible, geo = {}, 0, 0, false
    local want, shown = 0, 0
    for _, e in ipairs(hbLevels) do
        local l = e.l
        if valid(l) then
            local sl = try(function() return l.bShouldBeLoaded end)
            local sv = try(function() return l.bShouldBeVisible end)
            local il = try(function() return l:IsLevelLoaded() end)
            local iv = try(function() return l:IsLevelVisible() end)
            if il then loaded = loaded + 1 end
            if iv then visible = visible + 1 end
            if iv and e.n == "SM" and not hbLeave then geo = true end   -- (the floor under the character decides below)
            if sl then want = want + 1; if iv then shown = shown + 1 end end
            if not hbLeave then parts[#parts + 1] = string.format("%s:%d%d%d%d", e.n, sl and 1 or 0, sv and 1 or 0, il and 1 or 0, iv and 1 or 0) end
        end
    end
    if geo and not hbLeave and not hbReady and not hbGuestWait then
        -- 11-09 20:26: "SM shown" is not "floor there" (here too): the host was let go at 15.8 s, nothing under him, and fell for good
        -- 20:36: "only partially loaded": every Home Base level shown, too (22 of 22 in the good runs)
        geo = visible >= #hbLevels and hbFloorOk(mine, now, hbAt)
    end
    if hbLeave then
        -- 11-06 14:32: the host "arrived" 3.9 s after leaving Home Base, with no stage there yet, fell, and the guest with him. Ready = the host is at the
        -- target and every level the game asked for has been shown for 1.5 s (the levels are asked for in steps).
        hbLeaveGood = want > 0 and shown == want
        -- 11-07: "the world wasn't fully loaded": the static meshes were, the other forced levels were not
        if hbLeaveGood and hbAskLevels then
            local notYet = 0
            for _, l in ipairs(hbAskLevels) do
                if valid(l) and try(function() return l.bShouldBeVisible end) and not try(function() return l:IsLevelVisible() end) then notYet = notYet + 1 end
            end
            if notYet > 0 then hbLeaveGood = false end
        end
        -- his stage must be there before his character: 11-07 he was spawned a moment too early, fell, was caught 80 units under the floor and stuck in it
        if hbLeaveGood and not hbHostHold and not hbToldHost then
            hbToldHost = fsToHost(11, 0)
            log("hb: leaving, our stage is here, told the host: " .. tostring(hbToldHost))
        end
        if hbLeaveArrived and not hbArrivedAt then
            hbArrivedAt = now
            if hbHostHold then hbSendDest(mine) end
        end
        if hbLeaveArrived and hbLeaveGood and not hbInBase() and not oldChar then
            hbLeaveOk = hbLeaveOk or now
            geo = now - hbLeaveOk >= 2.5 and hbFloorOk(mine, now, hbLeaveOk)
        else hbLeaveOk = nil end
        parts[1] = string.format("leaving: %d of %d stage levels shown", shown, want)
        if hbLeaveArrived or hbDest then pcall(hbLeaveAsk, now, want, mine) end
        if now - hbVolAt > 5 then
            hbVolAt = now
            local on = {}
            for _, v in ipairs(FindAllOf("AppLevelStreamingVolume") or {}) do
                if valid(v) and try(function() return v:IsEitherLevelShouldBeLoaded() end) then on[#on + 1] = name(v) end
            end
            log("hb: leaving, volumes that want their levels: " .. table.concat(on, " "):sub(1, 400))
        end
    end
    local loc = valid(mine) and try(function() return mine:K2_GetActorLocation() end)
    log(string.format("hb: %.1f s, %d loaded, %d visible (should load/should show/loaded/shown) %s | pawn %s z=%s", now - hbAt, loaded, visible, table.concat(parts, " "),
        valid(mine) and name(mine) or "none", loc and string.format("%.0f", loc.Z) or "?"))
    if geo and not hbReady and not hbGuestWait then
        hbReady = true
        hbHover = false
        if hbLeave then
            -- 11-07: straight to walking left them "stuck in the air" at ground height: arrived with no floor, the game never got a landing. Falling gives it one.
            if valid(cm) and try(function() return cm.MovementMode end) == 5 then pcall(function() cm:SetMovementMode(3, 0) end) end
            hbAfterUntil, hbAfterNext = now + 12, 0
            unlockUntil, unlockedPawn = now + 15, nil
        elseif valid(cm) then pcall(function() cm:SetMovementMode(1, 0) end) end
        hbRescueUntil = now + 20
        if hbEntryFade then hbEntryOffAt = now + 3 end   -- everything shown, a floor under us: the screen stays black 3 s more for the rest to come
        do
            local gsr = appGS()
            if hbLeave and valid(gsr) and try(function() return gsr.Role end) ~= 3 then
                fsToHost(13, 0)
                log("hb: told the host our floor is there")
            end
        end
        log("hb: the geometry is there after " .. string.format("%.1f", now - hbAt) .. " s -> walking, the guests can follow")
        local gsb = appGS()
        if not hbLeave and iniHas("hb_base_mode=1") and valid(mine) and valid(gsb) and try(function() return gsb.Role end) ~= 3 then
            local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
            local ok, e = pcall(function() hlp:SetRestrictedActionInBaseInfo(mine, hbBaseInfo()) end)
            log("hb: Home Base mode on our character -> " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 120))))
            hbApplyLook(hlp, mine)
        end
    end
    if not hbLeave and not hbReady and not hbGuestWait and not hbForced and now - hbAt > 7 then
        hbForced = true
        local n = 0
        for _, e in ipairs(hbLevels) do
            if valid(e.l) and pcall(function() e.l.bShouldBeLoaded = true; e.l.bShouldBeVisible = true end) then n = n + 1 end
        end
        log("hb: nothing after 7 s -> forcing " .. n .. " levels to load")
    end
end
-- Boss killed with the host down (owner 2026-11-06): the game skips MulticastGainRewards and MulticastFinishBossBattle then (logs: both fire
-- only with the host alive at the kill, 2.4 s apart), so call them in the same order. The host's spawned character stayed hidden on his
-- own screen and without input: make it visible and lift the input lock once it is there.
function bossForceTick()
    if not bossForce then return end
    local now = os.clock()
    if bossForce.showAt and now >= bossForce.showAt then
        bossForce.showAt = nil
        local pc = localPC()
        local mine = valid(pc) and try(function() return pc.Pawn end) or nil
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if valid(mine) then makeVisible(helper, mine, "boss revive:") end
        unlockUntil, unlockedPawn = now + 15, nil
    end
    if bossForce.phase == 1 and now >= bossForce.at then
        bossForce.phase, bossForce.at = 2, now + 2.4
        if now - rewardsAt > 20 then
            local ok, e = pcall(function() bossArea:MulticastGainRewards() end)
            log("boss end: MulticastGainRewards called by us -> " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 120))))
        else log("boss end: the game sent the rewards itself") end
    elseif bossForce.phase == 2 and now >= bossForce.at then
        bossForce.phase = 3
        local ok, e = pcall(function() bossArea:MulticastFinishBossBattle(false) end)
        log("boss end: MulticastFinishBossBattle(false) called by us -> " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 120))))
    end
    if bossForce.phase == 3 and not bossForce.showAt then bossForce = nil end
end
-- Group teleport v1 (group_teleport=1, host; session 9). The host teleports through his Mistle menu as usual; CoopNative notes
-- RequestPlayerSpawnToCheckPoint in CoopNative.teleport. Once the host's new pawn is up (a new pawn, or 8 s at the latest), each
-- guest with a living pawn gets a fresh pawn next to the host (RequestPlayerSpawn with the appear effect, as the group respawn)
-- and his old pawn is removed 5 s later. A guest who is spectating stays so until the host's next rest.
local TELEPORT_PATH = WIN64 .. "\\plugins\\CoopNative.teleport"
do local f = io.open(TELEPORT_PATH, "r"); if f then f:close(); os.remove(TELEPORT_PATH) end end
local pendingTp = nil   -- {at, oldHost, newSeenAt}
-- Post-boss outro (session 9): hand CoopNative the DeferredTeleportDriver objects and the guests' pawns/controllers every 2 s
-- (CoopNative.tpinfo), so its tpdump/tpfree commands work while the host hangs and Lua does not run.
local lastTpInfo, tpInfoAt = nil, -1000
local tpTouchAt = -1000
local function sendTpInfo()
    if os.clock() - tpInfoAt < 2 then return end
    tpInfoAt = os.clock()
    local gs = appGS()
    -- 2026-10-31: a guest must not have a tpinfo (an old one made his CoopNative act as host)
    if valid(gs) and try(function() return gs.Role end) ~= 3 then
        os.remove(WIN64 .. "\\plugins\\CoopNative.tpinfo"); lastTpInfo = nil
        local rf = io.open(WIN64 .. "\\plugins\\CoopNative.role", "w"); if rf then rf:write("guest"); rf:close() end
        return
    end
    if valid(gs) then os.remove(WIN64 .. "\\plugins\\CoopNative.role") end
    if not valid(gs) then return end
    -- CoopNative ignores a tpinfo older than 2 minutes: rewrite it every 30 s even without a change
    -- (2026-11-03: two freezes while loading came right after this rewrite; only needed with a guest connected)
    local remote = false
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then remote = true end
    end
    if remote and os.clock() - tpTouchAt > 30 then tpTouchAt = os.clock(); lastTpInfo = nil end
    local lines = {}
    for _, d in ipairs(FindAllOf("DeferredTeleportDriver") or {}) do
        local a = valid(d) and try(function() return d:GetAddress() end)
        if a then lines[#lines + 1] = string.format("driver %X", a) end
    end
    local mpc = localPC()
    local mp = valid(mpc) and try(function() return mpc.Pawn end) or nil
    for _, fc in ipairs(FindAllOf("BP_FadeUIComponent_C") or {}) do
        local own = valid(fc) and try(function() return fc:GetOwner() end)
        if valid(own) and valid(mpc) and name(own) == name(mpc) then
            local fa = try(function() return fc:GetAddress() end)
            if fa then lines[#lines + 1] = string.format("fade %X", fa) end
        end
    end
    for _, o in ipairs({ mpc, mp }) do
        local oa = valid(o) and try(function() return o:GetAddress() end)
        if oa then lines[#lines + 1] = string.format("host %X", oa) end
    end
    local mpa = valid(mp) and try(function() return mp:GetAddress() end)
    if mpa then lines[#lines + 1] = string.format("hpawn %X", mpa) end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            local a = try(function() return c:GetAddress() end)
            if a then lines[#lines + 1] = string.format("guest %X", a); lines[#lines + 1] = string.format("gpc %X", a) end
            local p = try(function() return c.Pawn end)
            local pa = valid(p) and try(function() return p:GetAddress() end)
            if pa then lines[#lines + 1] = string.format("guest %X", pa); lines[#lines + 1] = string.format("gpawn %X", pa) end
            local ps = try(function() return c.PlayerState end)
            local psa = valid(ps) and try(function() return ps:GetAddress() end)
            if psa then lines[#lines + 1] = string.format("guest %X", psa) end
        end
    end
    local text = table.concat(lines, "\n")
    if text == lastTpInfo then return end
    lastTpInfo = text
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.tpinfo", "w"); if f then f:write(text); f:close() end
    log("tp info: " .. #lines .. " line(s) for CoopNative (" .. text:gsub("\n", ", ") .. ")")
end
function tgCmd(s)
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if f then f:write(s .. "\n"); f:close() end
end
function tgAsk(loc)
    os.remove(WIN64 .. "\\plugins\\CoopNative.volsout")
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.vols", "w")
    if not f then return false end
    f:write(string.format("%.0f %.0f %.0f\n", loc.X, loc.Y, loc.Z))
    tgVolMap = {}
    for _, v in ipairs(FindAllOf("AppLevelStreamingVolume") or {}) do
        local a = valid(v) and try(function() return v:GetAddress() end)
        if a then tgVolMap[string.format("%X", a)] = v; f:write(string.format("%X\n", a)) end
    end
    f:close()
    tgCmd("vols")
    return true
end
function tgRead()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.volsout", "r")
    if not f then return nil end
    local s = f:read("*a") or ""
    f:close()
    if not s:find("done", 1, true) then return nil end
    local out = {}
    for a in s:gmatch("(%x+)%s") do
        local v = tgVolMap and tgVolMap[a]
        if valid(v) then out[#out + 1] = v end
    end
    return out
end
function tgLevels(v)
    if not tgLvMap then
        tgLvMap = {}
        for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
            if valid(l) then
                local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
                if type(pkg) == "string" then tgLvMap[pkg:match("[^/]+$") or pkg] = l end
            end
        end
    end
    local tot, loaded, shown, miss = 0, 0, 0, nil
    pcall(function() v.StreamingLevelNames:ForEach(function(_, e)
        local s = e:get():ToString()
        s = s:match("[^/]+$") or s
        tot = tot + 1
        local l = tgLvMap[s]
        if try(function() return l:IsLevelLoaded() end) == true then loaded = loaded + 1 end
        if try(function() return l:IsLevelVisible() end) == true then shown = shown + 1 elseif not miss then miss = s end
    end) end)
    return tot, loaded, shown, miss
end
-- is everything under this position loaded and shown? (key: "host" / "guest"; the zone lookup is asked once per position)
tgState = {}
function tgCheck(key, loc)
    local now = os.clock()
    local st = tgState[key]
    if loc and (not st or not st.loc or math.abs(st.loc.X - loc.X) + math.abs(st.loc.Y - loc.Y) + math.abs(st.loc.Z - loc.Z) > 800) then
        st = { loc = { X = loc.X, Y = loc.Y, Z = loc.Z } }
        tgState[key] = st
        tgLvMap = nil
    end
    if not st then return false, "no position yet" end
    if not st.zones then
        if tgAskKey == key then
            local z = tgRead()
            if z then st.zones, tgAskKey = z, nil end
        end
        if not st.zones then
            if tgAskKey ~= key or now - (tgAskAt or 0) > 2 then tgAsk(st.loc); tgAskKey, tgAskAt = key, now end
            return false, "asking which streaming volumes are here"
        end
    end
    local parts, ready = {}, true
    for _, v in ipairs(st.zones) do
        local tot, l, s, miss = tgLevels(v)
        parts[#parts + 1] = string.format("%s %d levels %d loaded %d shown%s", name(v), tot, l, s, miss and (" (e.g. " .. miss .. ")") or "")
        if s < tot then ready = false end
    end
    if #st.zones == 0 then
        local any = false
        for _, sh in pairs(alShownFields()) do if sh then any = true end end
        ready = any
        parts[#parts + 1] = "no streaming volume here, a stage main level shown: " .. tostring(any)
    end
    local settled = streamSettled(now)
    if not settled then ready = false; parts[#parts + 1] = "streaming busy" end
    return ready, table.concat(parts, ", ")
end
function tgStart()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local loc = valid(me) and try(function() return me:K2_GetActorLocation() end)
    arrHold = { at = os.clock(), gate = true }
    tgState.host = nil
    alSwitch = nil
    tgCmd("fieldstream 1")
    local moved = 0
    if loc and pendingTp and pendingTp.held then
        for i, g in ipairs(pendingTp.held) do
            if valid(g) then
                local rot = try(function() return g:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }
                local to = { X = loc.X + 150 * i, Y = loc.Y, Z = loc.Z + 150 }
                if pcall(function() g:K2_TeleportTo(to, rot) end) then moved = moved + 1 end
            end
        end
    end
    log("teleport gate: host arrived -> held on the loading screen, zone streaming on, " .. moved .. " held guest character(s) moved to the host (hidden)")
end
function tgTick(h)
    local now = os.clock()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local cm = valid(me) and try(function() return me.CharacterMovement end) or nil
    local loc = valid(me) and try(function() return me:K2_GetActorLocation() end)
    local ready, st = tgCheck("host", h.loc or loc)
    if not h.loc and loc then h.loc = loc end
    if st ~= h.last then
        h.last = st
        h.lines = (h.lines or 0) + 1
        if h.lines <= 40 then log(string.format("teleport gate: %.1f s: %s", now - h.at, st)) end
    end
    local cap = now - h.at > 110
    if ready or cap then
        arrHold = nil
        if valid(cm) and try(function() return cm.MovementMode end) == 5 then pcall(function() cm:SetMovementMode(3, 0) end) end
        local a = valid(me) and try(function() return me:GetAddress() end)
        tgCmd(string.format("fadehold 0 %X", a or 0))
        tgHolding = false
        tgSettle = { at = now }
        log(string.format("teleport gate: %s %.1f s after the arrival -> loading screen lifted, guests brought", ready and "everything under the host is loaded and shown" or "NOT READY after 110 s (last resort)", now - h.at))
        return
    end
    if valid(cm) and try(function() return cm.MovementMode end) ~= 5 then
        pcall(function() cm:StopMovementImmediately() end)
        pcall(function() cm:SetMovementMode(5, 0) end)
    end
end
function tgSettleTick()
    if tgHolding and not pendingTp and not (arrHold and arrHold.gate) then
        local pc = localPC()
        local a = valid(pc) and try(function() return pc.Pawn:GetAddress() end)
        tgCmd(string.format("fadehold 0 %X", a or 0))
        tgHolding = false
        log("teleport gate: the teleport ended without an arrival gate -> loading screen released")
    end
    local h = tgSettle
    if not h or pendingTp then return end
    if alSwitch then tgSettle = nil; log("teleport gate: the airlock has taken over the zone streaming"); return end
    if streamSettled(os.clock()) then
        tgSettle = nil
        tgCmd("fieldstream 0")
        log("teleport gate: guests here and streaming settled (old field unloaded) -> zone streaming handed back to the airlock")
    end
end
function arrivalHoldTick()
    local h = arrHold
    if not h then return end
    if h.gate then return tgTick(h) end
    local now = os.clock()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local cm = valid(me) and try(function() return me.CharacterMovement end) or nil
    local settled = now - h.at >= 1 and streamSettled(now)
    if settled then
        local e = valid(me) and alPlayer and alPlayer[name(me)]
        local f = e and (e.own or next(e.touch or {}))
        local shown = f and alShownFields()[f] == true
        if not shown then
            if not h.waitLogged or now - h.waitLogged > 5 then
                h.waitLogged = now
                log("group teleport: streaming quiet, but " .. (f and ("our field " .. f .. " is not shown yet") or "our field is not known yet") .. " -> host still held")
            end
            settled = false
        elseif not h.field then
            h.field = f
            log("group teleport: our field " .. f .. " is shown")
        end
    end
    if settled or now - h.at > 30 then
        arrHold = nil
        if valid(cm) and try(function() return cm.MovementMode end) == 5 then pcall(function() cm:SetMovementMode(3, 0) end) end
        log(string.format("group teleport: host let go %.1f s after the arrival (%s)", now - h.at, settled and "streaming settled" or "30 s cap"))
        return
    end
    if valid(cm) and try(function() return cm.MovementMode end) ~= 5 then
        pcall(function() cm:StopMovementImmediately() end)
        pcall(function() cm:SetMovementMode(5, 0) end)
    end
end
voteState, voteDialog, voteMineAt = nil, nil, nil
-- ==== Party framework (12-10, owner: "start the framework around having 3 players in the session. Consider every spot where it could
-- be problematic and design workarounds that make sense and are universal around them") ====
-- The mod grew up with one guest: a guest's numbers reached the host without a sender, the host kept one record per message kind
-- ("the guest"), people were put on one fixed spot beside the host, and a guest's PC took "the other character" for the host.
-- The universal pieces, used by every feature:
--   roster    host: every guest controller gets a slot (1, 2, ... in order of arrival, kept while he is connected) and his name;
--             each guest is told "CoopRoster:<his slot>|<max>|<slot>=<name>;..." whenever it changes (and every 15 s)
--   sender    CoopNative writes the component each guest number ran on (his character's HumanContext); ptSender() maps it to the
--             guest, ptFrom is that guest while his message is handled
--   records   ptPut / ptGet: one record per guest and message kind; ptView turns them back into the old single value as the view
--             of ALL guests (ready = every guest ready, loading = any guest loading, the most conversations still to hear ...),
--             so the existing gates wait for everyone without being rewritten; a guest who leaves drops out of every view
--   host      hostCharacter(): CharacterHelper:GetHostActor, the game's own answer on every PC (with two guests a guest's PC has
--             two "other" characters); CoopNative gets it too ("hostchar"), for the host-only memory zones
--   places    ptSide(ctl) / ptMySide(): each guest's own side beside the host (slot 1 right, 2 left, 3 further right, 4 further
--             left), so two guests are never put on one spot
-- max_players (seamless_coop_settings.ini [Session], host) opens the lobby for more players (CoopNative). With one guest every
-- piece gives the answers the mod gave before.
PT_MAX = 2
do
    local f = io.open(WIN64 .. "\\seamless_coop_settings.ini", "r")
    local t = f and f:read("*a") or ""
    if f then f:close() end
    local v = tonumber(("\n" .. t):match("\n%s*max_players%s*=%s*(%d+)") or "")
    if v then PT_MAX = math.max(2, math.min(4, v)) end
end
ptRoster, ptSig, ptAt, ptFrom, ptRep, ptComp, ptSentAt, ptMissLog = {}, "", -1000, nil, {}, {}, -1000, {}
ptMySlot, ptPeers, ptHostSent, ptHostAt, rrNeedOf = nil, {}, nil, -1000, {}
function ptKeyOf(c)
    local a = valid(c) and try(function() return c:GetAddress() end)
    return a and string.format("%X", a) or nil
end
function ptKeyAddr(a) return a and string.format("%X", a) or nil end
function ptName(key) local e = key and ptRoster[key]; return e and e.name or nil end
function ptCtl(key) local e = key and ptRoster[key]; return (e and valid(e.ctl)) and e.ctl or nil end
function ptPawn(key)
    local c = ptCtl(key)
    local q = c and try(function() return c.Pawn end) or nil
    return valid(q) and q or nil
end
function ptCount() local n = 0; for _ in pairs(ptRoster) do n = n + 1 end; return n end
-- (12-10) more than one guest in the session (host: the roster; a guest's PC: the roster the host sent). Guest-side changes run
-- only then, so a two-player session takes exactly the old paths
function ptMulti()
    if next(ptRoster) then return ptCount() > 1 end
    local n = 0
    for _ in pairs(ptPeers or {}) do n = n + 1 end
    return n > 1
end
function ptSlotSide(slot) return ({ 1, -1, 2, -2 })[slot or 1] or 1 end
function ptSide(c) local e = ptRoster[ptKeyOf(c) or ""]; return ptSlotSide(e and e.slot) end
function ptMySide() return ptSlotSide(ptMySlot) end
function ptSideChar(q)
    local ps = valid(q) and try(function() return q.PlayerState:GetAddress() end)
    if not ps then return 1 end
    for _, e in pairs(ptRoster) do
        if valid(e.ctl) and try(function() return e.ctl.PlayerState:GetAddress() end) == ps then return ptSlotSide(e.slot) end
    end
    return 1
end
-- the guests to wait for: the roster; before it is built (or with an old CoopNative without senders) the reports' own keys
function ptKeys(kind)
    local out = {}
    for k in pairs(ptRoster) do out[#out + 1] = k end
    if #out == 0 and kind and ptRep[kind] then for k in pairs(ptRep[kind]) do out[#out + 1] = k end end
    table.sort(out)
    return out
end
function ptGet(kind, key)
    local t = ptRep[kind]
    return t and t[key or ptFrom or "?"] or nil
end
function ptPut(kind, rec, key)
    key = key or ptFrom or "?"
    local t = ptRep[kind]
    if not t then t = {}; ptRep[kind] = t end
    t[key] = rec
    pcall(ptView, kind)
    return key
end
function ptClear(kind, key)
    local t = ptRep[kind]
    if t then if key then t[key] = nil else ptRep[kind] = {} end end
    pcall(ptView, kind)
end
-- every guest has a record (that passes pred)
function ptAll(kind, pred)
    local keys = ptKeys(kind)
    if #keys == 0 then return false end
    for _, k in ipairs(keys) do
        local r = ptGet(kind, k)
        if r == nil or (pred and not pred(r, k)) then return false end
    end
    return true
end
function ptWho(key) return ptName(key) or (key == "?" and "the guest") or ("guest " .. tostring(key)) end
-- the old single values, recomputed as the view of every guest
function ptView(kind)
    local keys = ptKeys(kind)
    local t = ptRep[kind] or {}
    local recs, missing = {}, false
    for _, k in ipairs(keys) do if t[k] ~= nil then recs[#recs + 1] = t[k] else missing = true end end
    if kind == "arr" then
        if #recs == 0 then arrGuest = nil; return end
        local st, kk, at, ready = 9, 1, math.huge, nil
        for _, r in ipairs(recs) do
            st = math.min(st, r.s or 0); kk = math.max(kk, r.k or 1); at = math.min(at, r.at or 0)
            if r.readyAt then ready = math.max(ready or 0, r.readyAt) end
        end
        if missing then st = 0 end
        arrGuest = { s = st, k = kk, at = at, readyAt = st >= 2 and ready or nil }
    elseif kind == "rr" then
        if #recs == 0 then rrGuest = nil; return end
        local done, busy, at = math.huge, false, 0
        for _, r in ipairs(recs) do done = math.min(done, r.done or 0); busy = busy or r.busy; at = math.max(at, r.at or 0) end
        rrGuest = { done = done, busy = busy or missing, at = at }
    elseif kind == "sg" then
        local n, at = 0, -1000
        for _, r in ipairs(recs) do if (r.n or 0) > n then n = r.n end; at = math.max(at, r.at or -1000) end
        sgGuestHoldN, sgGuestHoldAt = n, at
    elseif kind == "hbFloor" then
        hbGuestFloor = #recs > 0 and not missing
    elseif kind == "hbStage" then
        hbGuestStage = #recs > 0 and not missing
    elseif kind == "menu" then
        local at
        for _, r in ipairs(recs) do if r.at then at = math.max(at or 0, r.at) end end
        hostGuestMenuAt = at
    elseif kind == "busy" then
        local v = 0
        for _, r in ipairs(recs) do if r.v == 1 then v = 1 elseif r.v == 2 and v == 0 then v = 2 end end
        vmCmd("otherbusy " .. tostring(v))
    end
end
function ptViewAll() for kind in pairs(ptRep) do pcall(ptView, kind) end end
-- the guest a number came from (CoopNative's component address); one guest = him, also without a sender
function ptSender(hex)
    if not next(ptRoster) then pcall(ptRosterTick, true) end   -- the first message before the first roster round
    if hex and ptComp[hex] then return ptComp[hex] end
    if hex then pcall(ptRosterTick, true); if ptComp[hex] then return ptComp[hex] end end
    local only, n = nil, 0
    for k in pairs(ptRoster) do only = k; n = n + 1 end
    if n == 1 then return only end
    if n == 0 then return "?" end
    if hex and not ptMissLog[hex] then
        ptMissLog[hex] = true
        log("party: a message from component 0x" .. hex .. " matches none of the " .. n .. " guests -> handled as from an unknown guest")
    end
    return "?"
end
function ptSend(why)
    local parts, list = {}, {}
    for k, e in pairs(ptRoster) do list[#list + 1] = e end
    table.sort(list, function(x, y) return x.slot < y.slot end)
    for _, e in ipairs(list) do parts[#parts + 1] = e.slot .. "=" .. tostring(e.name or "?"):gsub("[;|=]", "_") end
    local body = table.concat(parts, ";")
    for _, e in ipairs(list) do
        local c = e.ctl
        if valid(c) then pcall(function() c:ClientMessage("CoopRoster:" .. e.slot .. "|" .. PT_MAX .. "|" .. body, FName("None"), 0) end) end
    end
    ptSentAt = os.clock()
end
-- host: who is here (every second, at once when a sender is unknown); a guest's PC: the host's character for CoopNative
function ptRosterTick(force)
    local now = os.clock()
    if not force and now - ptAt < 1 then return end
    ptAt = now
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then
        if next(ptRoster) then ptRoster, ptComp, ptSig = {}, {}, "" end
        if now - ptHostAt >= 2 then
            ptHostAt = now
            local h = ptMulti() and hostCharacter() or nil
            local ha = valid(h) and try(function() return h:GetAddress() end) or nil
            local hs = ha and string.format("%X", ha) or "0"
            -- (12-12) its own command: "hostchar" (below, the scene wait's) was taken by CoopNative's older handler of that name
            if hs ~= ptHostSent then ptHostSent = hs; vmCmd("partyhost " .. hs) end
        end
        return
    end
    -- (12-10, first 3-player test: the third player's connection failed with "Server full." although the Steam lobby took him) the
    -- game's session caps the players itself: AGameSession::MaxPlayers is set to 2 while hosting, and the engine's login check
    -- refuses anyone beyond it. With max_players above 2 the host keeps that cap at max_players (checked every second).
    -- ("Server full." research, host) the session's cap and the game mode's player count whenever they change; once: which functions
    -- the game's session and game mode classes replace (CoopNative compares their vtables with the engine's base classes)
    do
        local gsx = FindFirstOf("AppGameSession")
        local gm = FindFirstOf("BP_AppGameMode_C") or FindFirstOf("AppGameMode")
        local mpx = valid(gsx) and try(function() return gsx.MaxPlayers end) or nil
        local np = valid(gm) and try(function() return gm:GetNumPlayers() end) or nil
        local sig = tostring(mpx) .. "/" .. tostring(np)
        if sig ~= ptCapSig then ptCapSig = sig; log("party: the game session's cap is " .. tostring(mpx) .. " players, the game mode counts " .. tostring(np)) end
        if not ptVtSent and valid(gsx) then
            ptVtSent = true
            local function addr(o) return valid(o) and try(function() return o:GetAddress() end) or nil end
            local cg, bg = addr(StaticFindObject("/Script/Extensions.Default__AppGameSession")), addr(StaticFindObject("/Script/Engine.Default__GameSession"))
            local cm, bm = addr(gm and try(function() return gm:GetClass():GetCDO() end)), addr(StaticFindObject("/Script/Engine.Default__GameModeBase"))
            local cm2 = addr(StaticFindObject("/Script/Extensions.Default__AppGameMode"))
            local bm2 = addr(StaticFindObject("/Script/Engine.Default__GameMode"))
            if cg and bg then vmCmd(string.format("vtdiff %X %X 160 AppGameSession", cg, bg)) end
            if cm2 and bm2 then vmCmd(string.format("vtdiff %X %X 260 AppGameMode-vs-GameMode", cm2, bm2)) end
            if cm2 and bm then vmCmd(string.format("vtdiff %X %X 260 AppGameMode-vs-GameModeBase", cm2, bm)) end
            log("party: vtable comparison asked (session " .. tostring(cg ~= nil) .. "/" .. tostring(bg ~= nil) .. ", game mode " .. tostring(cm2 ~= nil) .. "/" .. tostring(bm2 ~= nil) .. "/" .. tostring(bm ~= nil) .. ", BP game mode CDO " .. tostring(cm ~= nil) .. ")")
        end
    end
    -- (12-10 17:16: the session's cap read 16 with one and two players, and AppGameSession replaces no engine function, yet the
    -- third player got "Server full.") the engine's capacity check (AGameSession::AtCapacity) uses the console variable
    -- net.MaxPlayersOverride instead of MaxPlayers whenever it is above 0. The host keeps it at max_players (every 2 s); the first
    -- time its old value is printed to the engine log (CodeVein.log) by asking the console without a value.
    if PT_MAX > 2 and os.clock() - (ptCvarAt or -100) >= 2 then
        ptCvarAt = os.clock()
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local pcx = localPC()
        if valid(ksl) and valid(pcx) then
            if not ptCvarAsked then ptCvarAsked = true; pcall(function() ksl:ExecuteConsoleCommand(pcx, "net.MaxPlayersOverride", pcx) end) end
            local okc = pcall(function() ksl:ExecuteConsoleCommand(pcx, "net.MaxPlayersOverride " .. PT_MAX, pcx) end)
            if not ptCvarLogged then ptCvarLogged = true; log("party: net.MaxPlayersOverride set to " .. PT_MAX .. " (the engine's capacity check) " .. tostring(okc)) end
        end
    end
    if PT_MAX > 2 then
        local gsn = FindFirstOf("AppGameSession")
        local mp = valid(gsn) and try(function() return gsn.MaxPlayers end) or nil
        if type(mp) == "number" and mp < PT_MAX then
            local okm = pcall(function() gsn.MaxPlayers = PT_MAX end)
            log("party: the game session takes " .. mp .. " players -> " .. PT_MAX .. " (max_players) " .. tostring(okm))
        end
    end
    local seen, changed, byPs = {}, false, {}
    for _, c in ipairs(voteGuests()) do
        local k = ptKeyOf(c)
        if k then
            seen[k] = true
            local e = ptRoster[k]
            if not e then
                local used = {}
                for _, o in pairs(ptRoster) do used[o.slot] = true end
                local slot = 1
                while used[slot] do slot = slot + 1 end
                e = { slot = slot, since = now }
                ptRoster[k] = e
                changed = true
            end
            e.ctl = c
            local n = votePlayerName(c)
            if n and n ~= e.name then e.name = n; changed = true end
            local ps = try(function() return c.PlayerState:GetAddress() end)
            if ps then byPs[ps] = k end
        end
    end
    -- the component his numbers run on: his character's HumanContext, found through its PlayerState (also while a seat holds his
    -- controller's view, and right after a respawn: a new character has a new component)
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        local ps = valid(q) and try(function() return q.PlayerState:GetAddress() end)
        local k = ps and byPs[ps]
        if k then
            local hc = try(function() return q.HumanContext end)
            local ha = valid(hc) and try(function() return hc:GetAddress() end)
            if ha then ptComp[string.format("%X", ha)] = k end
        end
    end
    for k, e in pairs(ptRoster) do
        if seen[k] then e.missingAt = nil
        elseif not e.missingAt then e.missingAt = now
        elseif now - e.missingAt >= 5 then
            ptRoster[k] = nil
            changed = true
            for _, t in pairs(ptRep) do t[k] = nil end
            for ca, ck in pairs(ptComp) do if ck == k then ptComp[ca] = nil end end
            rrNeedOf[k] = nil
            log("party: " .. tostring(e.name) .. " (slot " .. e.slot .. ") left -> nothing waits for him any more")
        end
    end
    if changed then
        local parts = {}
        for _, e in pairs(ptRoster) do parts[#parts + 1] = e.slot .. " " .. tostring(e.name) end
        table.sort(parts)
        ptSig = table.concat(parts, ", ")
        log("party: " .. ptCount() .. " guest(s) of " .. (PT_MAX - 1) .. " possible: " .. (ptSig ~= "" and ptSig or "none"))
        ptViewAll()
        ptSend("change")
    elseif next(ptRoster) and now - ptSentAt > 15 then
        ptSend("refresh")
    end
end
-- a guest's PC: the roster the host sends
function ptRosterIn(text)
    local slot, mx, body = text:match("^CoopRoster:(%d+)|(%d+)|(.*)$")
    if not slot then return end
    local peers = {}
    for sl, nm in (body or ""):gmatch("(%d+)=([^;]*)") do peers[tonumber(sl)] = nm end
    local sig = slot .. "|" .. mx .. "|" .. body
    if sig ~= ptRosterInSig then
        ptRosterInSig = sig
        log("party: we are guest " .. slot .. " (room for " .. (tonumber(mx) - 1) .. " guest(s)); guests: " .. (body ~= "" and body or "-"))
    end
    ptMySlot, ptPeers = tonumber(slot), peers
end
-- the host's character, on any PC (the game's own lookup; with two players also "the one other character")
function hostCharacter()
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local pc = localPC()
    local ctx = valid(pc) and pc or appGS()
    local h = (valid(helper) and valid(ctx)) and try(function() return helper:GetHostActor(ctx) end) or nil
    if valid(h) then return h end
    local mine = valid(pc) and try(function() return pc.Pawn:GetAddress() end) or nil
    local other, n = nil, 0
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) and try(function() return q:GetAddress() end) ~= mine then other = q; n = n + 1 end
    end
    return n == 1 and other or nil
end
-- ---- A bar for the other players (12-10, owner: "the chosen partner of the host has an identical ui element of that of a guest,
-- with the guest being above him. is it possible to add another ... equidistant from each other? ... use the partner + guest's ui
-- elements as reference for a guest + guest, just higher") ----
-- The HUD (WDT_PlayerIndicator_C) has two fixed bars of one class (WDT_NPCIndicatorPageFixPosition_C): WDT_BuddyIndicator (the AI
-- partner) and WDT_GuestIndicator above it, both fed by the game (name, health, downed). With more than one other player the game has
-- no place for the second one. Each PC makes one more bar of the same class in the same panel, placed above the guest bar by the
-- same step as from the partner bar to the guest bar, and feeds it with the other player the game's guest bar does not show (its
-- Name text tells which one): name, health, downed. Only with two or more guests (ptMulti), or with the test command "t_bar".
pbBar, pbAt, pbForce, pbShown, pbErrAt, pbLogged = nil, -1000, false, nil, -1000, false
function pbVec(v) return v and { X = v.X, Y = v.Y } or nil end
function pbOthers()
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn:GetAddress() end) or nil
    local byName = {}
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) and try(function() return q:GetAddress() end) ~= mine then
            local n = try(function() return q.PlayerState.PlayerName:ToString() end)
            if type(n) == "string" and n ~= "" then byName[n] = q end   -- one character per player (the newest object wins)
        end
    end
    local names = {}
    for n in pairs(byName) do names[#names + 1] = n end
    table.sort(names)
    return names, byName
end
function pbMake(hud, gi, bi)
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local cls = try(function() return gi:GetClass() end)
    local pc = localPC()
    local w = (valid(wbl) and valid(cls) and valid(pc)) and try(function() return wbl:Create(pc, cls, pc) end) or nil
    local panel = valid(w) and try(function() return gi:GetParent() end) or nil
    local pcls = valid(panel) and try(function() return panel:GetClass():GetFName():ToString() end) or "?"
    -- (12-10 17:34, first 3-player session: "slot false") the guest bar's parent is not a canvas panel: then the generic AddChild
    -- (overlay or any panel), the slot's alignment copied from the guest bar's, and the inner bar moved by the partner->guest step
    local slot = valid(panel) and try(function() return panel:AddChildToCanvas(w) end) or nil
    local canvas = valid(slot)
    if not canvas and valid(panel) then slot = try(function() return panel:AddChild(w) end) end
    if not (valid(w) and valid(slot)) then
        if os.clock() - pbErrAt > 30 then pbErrAt = os.clock(); log("player bar: could not make the extra bar (widget " .. tostring(valid(w)) .. ", panel " .. tostring(valid(panel)) .. " " .. pcls .. ", slot " .. tostring(valid(slot)) .. ")") end
        return nil
    end
    log("player bar: the bars sit in a " .. pcls .. (canvas and " (canvas)" or " (not a canvas: generic slot)"))
    if not canvas then
        local gsl = try(function() return gi.Slot end)
        pcall(function() slot:SetHorizontalAlignment(gsl:GetHorizontalAlignment()) end)
        pcall(function() slot:SetVerticalAlignment(gsl:GetVerticalAlignment()) end)
        pcall(function() slot:SetHorizontalAlignment(gsl.HorizontalAlignment) end)
        pcall(function() slot:SetVerticalAlignment(gsl.VerticalAlignment) end)
        pcall(function() slot:SetPadding(gsl.Padding) end)
        local gpc = try(function() return gi.WDT_NPCIndicatorFixPositionPiece.Slot end)
        local bpc = try(function() return bi.WDT_NPCIndicatorFixPositionPiece.Slot end)
        local gpp, bpp = valid(gpc) and pbVec(try(function() return gpc:GetPosition() end)), valid(bpc) and pbVec(try(function() return bpc:GetPosition() end))
        local opc = try(function() return w.WDT_NPCIndicatorFixPositionPiece.Slot end)
        if gpp and bpp and valid(opc) then
            pcall(function() opc:SetPosition({ X = gpp.X + (gpp.X - bpp.X), Y = gpp.Y + (gpp.Y - bpp.Y) }) end)
            log(string.format("player bar: extra bar made: inner bar at %.0f,%.0f (guest %.0f,%.0f, partner %.0f,%.0f)", gpp.X + (gpp.X - bpp.X), gpp.Y + (gpp.Y - bpp.Y), gpp.X, gpp.Y, bpp.X, bpp.Y))
        else
            -- no readable inner positions: the whole widget moved up by the step between the two pages' on-screen places
            local gt = pbVec(try(function() return gi.RenderTransform.Translation end)) or { X = 0, Y = 0 }
            local bt = pbVec(try(function() return bi.RenderTransform.Translation end)) or { X = 0, Y = 0 }
            pcall(function() w:SetRenderTranslation({ X = gt.X + (gt.X - bt.X), Y = gt.Y + (gt.Y - bt.Y) }) end)
            log(string.format("player bar: extra bar made: no inner positions readable (guest piece %s, partner piece %s) -> moved by the pages' offsets %.0f,%.0f",
                tostring(gpp ~= nil), tostring(bpp ~= nil), gt.X - bt.X, gt.Y - bt.Y))
        end
        return w
    end
    -- the page's own place: as the guest bar's; the step between the partner's and the guest's bar decides where ours goes
    local gs, bs = try(function() return gi.Slot end), try(function() return bi.Slot end)
    local gp, bp = valid(gs) and pbVec(try(function() return gs:GetPosition() end)), valid(bs) and pbVec(try(function() return bs:GetPosition() end))
    pcall(function() slot:SetAnchors(gs:GetAnchors()) end)
    pcall(function() slot:SetAlignment(gs:GetAlignment()) end)
    pcall(function() slot:SetAutoSize(gs:GetAutoSize()) end)
    pcall(function() slot:SetSize(gs:GetSize()) end)
    pcall(function() slot:SetZOrder(gs:GetZOrder()) end)
    local gpc = try(function() return gi.WDT_NPCIndicatorFixPositionPiece.Slot end)
    local bpc = try(function() return bi.WDT_NPCIndicatorFixPositionPiece.Slot end)
    local gpp, bpp = valid(gpc) and pbVec(try(function() return gpc:GetPosition() end)), valid(bpc) and pbVec(try(function() return bpc:GetPosition() end))
    local how
    if gp and bp and (math.abs(gp.X - bp.X) > 1 or math.abs(gp.Y - bp.Y) > 1) then
        pcall(function() slot:SetPosition({ X = gp.X + (gp.X - bp.X), Y = gp.Y + (gp.Y - bp.Y) }) end)
        how = string.format("page at %.0f,%.0f (guest %.0f,%.0f, partner %.0f,%.0f)", gp.X + (gp.X - bp.X), gp.Y + (gp.Y - bp.Y), gp.X, gp.Y, bp.X, bp.Y)
    else
        if gp then pcall(function() slot:SetPosition(gp) end) end
        local opc = try(function() return w.WDT_NPCIndicatorFixPositionPiece.Slot end)
        if gpp and bpp and valid(opc) then
            pcall(function() opc:SetPosition({ X = gpp.X + (gpp.X - bpp.X), Y = gpp.Y + (gpp.Y - bpp.Y) }) end)
            how = string.format("inner bar at %.0f,%.0f (guest %.0f,%.0f, partner %.0f,%.0f)", gpp.X + (gpp.X - bpp.X), gpp.Y + (gpp.Y - bpp.Y), gpp.X, gpp.Y, bpp.X, bpp.Y)
        else
            how = "no positions readable (guest page " .. tostring(gp ~= nil) .. ", pieces " .. tostring(gpp ~= nil) .. "/" .. tostring(bpp ~= nil) .. ")"
        end
    end
    log("player bar: extra bar made above the guest bar: " .. how)
    return w
end
function pbTick()
    local want = pbForce or ptMulti()
    if not want then
        if valid(pbBar) and pbShown then pcall(function() pbBar:SetVisibility(1) end); pbShown = nil end
        return
    end
    local now = os.clock()
    if now - pbAt < 0.25 then return end
    pbAt = now
    local hud = FindFirstOf("WDT_PlayerIndicator_C")
    if not valid(hud) then return end
    local gi, bi = try(function() return hud.WDT_GuestIndicator end), try(function() return hud.WDT_BuddyIndicator end)
    if not (valid(gi) and valid(bi)) then return end
    if not valid(pbBar) then
        if pbFailAt and now - pbFailAt < 30 then return end   -- (12-10) a failed attempt is retried after 30 s, not 4 times a second
        pbBar = pbMake(hud, gi, bi); pbShown = nil
        if not valid(pbBar) then pbFailAt = now; return end
        pbFailAt = nil
    end
    local names, byName = pbOthers()
    local shown = try(function() return gi.WDT_NPCIndicatorFixPositionPiece.Name:GetText():ToString() end)
    local pick
    if pbForce and #names == 1 then pick = names[1]
    else
        for i = #names, 1, -1 do if names[i] ~= shown then pick = names[i]; break end end
    end
    local q = pick and byName[pick] or nil
    local giVis = try(function() return gi:GetVisibility() end)
    if not valid(q) or giVis == 1 or giVis == 2 then
        if pbShown then pcall(function() pbBar:SetVisibility(1) end); pbShown = nil end
        return
    end
    if pbShown ~= pick then
        pbShown = pick
        pcall(function() pbBar:SetVisibility(4) end)
        pcall(function() pbBar:UpdateCharacterNameIndicator(FText(pick)) end)
        log("player bar: the extra bar shows " .. pick .. " (the game's guest bar shows " .. tostring(shown) .. ")")
    end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local hp, mx = try(function() return helper:GetHealth(q) end), try(function() return helper:GetMaxHealth(q) end)
    if type(hp) == "number" and type(mx) == "number" and mx > 0 then pcall(function() pbBar:UpdateHPIndicator(hp, mx) end) end
    local down = try(function() return helper:IsDying(q) end) == true or try(function() return helper:IsDowned(q) end) == true
    if down ~= pbDown then pbDown = down; pcall(function() pbBar:ShowDyingIndicator(down) end) end
end
function voteGuests()
    local out = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then out[#out + 1] = c end
    end
    return out
end
-- (12-10, owner: single-player teleports had a delay: the vote hold + 1 s, the loading-screen gate and the Home Base holds ran with
-- nobody else in the session) true while we are the host (or offline) and no other player's controller exists
function soloHost()
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return false end
    return #voteGuests() == 0
end
function soloTick()
    local now = os.clock()
    if soloAt and now - soloAt < 1.0 then return end   -- the controller search walks every object: once a second is enough
    soloAt = now
    local s = soloHost()
    if s ~= soloSent then
        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if c then c:write(s and "solo 1\n" or "solo 0\n"); c:close(); soloSent = s end
    end
end
function voteSendAll(msg)
    for _, c in ipairs(voteGuests()) do pcall(function() c:ClientMessage(msg, FName("None"), 0) end) end
end
function votePopup(msg, secs)
    local fc = FindFirstOf("BP_FieldIndicatorUIComponent_C")
    local uih = StaticFindObject("/Script/Extensions.Default__UIHelper")
    local wc = localPC()
    local ok, e = false, "no UIHelper / world context"
    if valid(uih) and valid(wc) then ok, e = pcall(function() uih:ShowPopupMessage(wc, FText(msg), secs or 4.0, true) end) end
    if not ok and valid(fc) then
        local ok2, e2 = pcall(function() fc:ShowPopupMessage(FText(msg), secs or 4.0, true) end)
        if ok2 then ok = true else e = tostring(e) .. " / " .. tostring(e2) end
    end
    log("teleport vote: popup '" .. msg .. "' " .. tostring(ok) .. (ok and "" or (" (" .. tostring(e):sub(1, 120) .. ")")))
end
function voteLiftOwnFade()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local a = valid(me) and try(function() return me:GetAddress() end)
    local c = a and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("tpfade %X 0\n", a)); c:close() end
end
VOTE_DIALOG_CLASSES = { "WDT_YesNoDialog_C", "WDT_CommonDialog_C" }
function voteOpenDialog(text, onAnswer)
    local before = {}
    for _, cn in ipairs(VOTE_DIALOG_CLASSES) do
        for _, w in ipairs(FindAllOf(cn) or {}) do
            local wa = valid(w) and try(function() return w:GetAddress() end)
            if wa then before[wa] = true end
        end
    end
    os.remove(WIN64 .. "\\plugins\\CoopNative.dialogdecide")
    local caller = FindFirstOf("BP_FieldIndicatorUIComponent_C")
    local uih = StaticFindObject("/Script/Extensions.Default__UIHelper")
    local ok, e = pcall(function() uih:OpenGeneralYesNoDialog(caller, FName("GeneralYesNoDialog"), 7, 0, FName("CoopTeleportVote"), "") end)
    voteDialog = { at = os.clock(), text = text, before = before, onAnswer = onAnswer }
    log("teleport vote: yes/no dialog opened " .. tostring(ok) .. " (caller " .. tostring(valid(caller)) .. ", UIHelper " .. tostring(valid(uih)) .. ")" .. (ok and "" or (" " .. tostring(e):sub(1, 120))))
end
function voteStyle(w)
    local okS = pcall(function() w:SetRenderScale({ X = 0.8, Y = 0.8 }) end)
    local okO = pcall(function() w:SetRenderOpacity(0.92) end)
    local size0 = try(function() return w.HeaderText.Font.Size end)
    local okF = pcall(function()
        local fnt = w.HeaderText.Font
        if type(size0) == "number" and size0 > 0 then fnt.Size = math.floor(size0 * 0.72 + 0.5) end
        w.HeaderText.Font = fnt
    end)
    local okC = pcall(function() w.HeaderText.Color = { R = 0.82, G = 0.82, B = 0.82, A = 1.0 } end)
    pcall(function() w.HeaderText:RefleshTextBlock() end)
    if not voteStyleLogged then
        voteStyleLogged = true
        log("teleport vote: dialog style: scale 0.8 " .. tostring(okS) .. ", opacity " .. tostring(okO) .. ", title font " .. tostring(size0) .. " -> " ..
            tostring(try(function() return w.HeaderText.Font.Size end)) .. " " .. tostring(okF) .. ", colour " .. tostring(okC))
    end
end
function voteSetTexts(w, text)
    local okh = pcall(function() w.HeaderText:SetText(FText(text)) end)
    local okd = pcall(function() w.DetailText:SetText(FText("")) end)
    if not voteDetailLogged then
        voteDetailLogged = true
        local chain, x = {}, try(function() return w.DetailText end)
        for _ = 1, 4 do
            if not valid(x) then break end
            chain[#chain + 1] = name(x) .. "(vis " .. tostring(try(function() return x:GetVisibility() end)) .. ")"
            x = try(function() return x:GetParent() end)
        end
        log("teleport vote: detail box and its parents: " .. table.concat(chain, " <- "))
    end
    for _, tbn in ipairs({ "HeaderText", "DetailText" }) do
        pcall(function() w[tbn]:RefleshTextBlock() end)
        pcall(function() w[tbn]:SetVisibility(4) end)
    end
    -- the buttons (WDT_CommonDialogListText_C): SetCaptionText (Blueprint call), and the label itself as a fallback
    for _, b in ipairs({ { "Yes", "Accept" }, { "No", "Decline" } }) do
        local btn = try(function() return w[b[1]] end)
        if valid(btn) then
            pcall(function() btn:SetCaptionText(FText(b[2])) end)
            pcall(function() btn.TextBlock_0:SetText(FText(b[2])) end)
        end
    end
    if not (okh and okd) then
        local okc = pcall(function() w:SetTextsToShow(FText("Teleport"), FText(text), FText("Accept"), FText("Decline")) end)
        return "header " .. tostring(okh) .. ", detail " .. tostring(okd) .. ", SetTextsToShow " .. tostring(okc)
    end
    return "header + detail set"
end
function voteDecision(d)
    local path = WIN64 .. "\\plugins\\CoopNative.dialogdecide"
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a") or ""
    f:close(); os.remove(path)
    local want = d.wa and string.format("%X", d.wa) or nil
    local opt
    for addr, o in s:gmatch("(%x+)%s+(%-?%d+)") do
        if want and addr:upper() == want:upper() then opt = tonumber(o)
        else log("teleport vote: a dialog decision for another dialog (0x" .. addr .. ", option " .. o .. ") ignored") end
    end
    return opt
end
function voteCloseDialog()
    local d = voteDialog
    if not d then return end
    d.ignore = true
    if d.w and valid(d.w) and not d.closing then
        local ok = pcall(function() d.w:StartClosing(true, true) end)
        log("teleport vote: the vote is over -> our dialog closed " .. tostring(ok))
    end
end
function voteSendAnswer(host, yes, d)
    -- (11-29 22:00) a box opened with its own answer function (the story gate) answers there: true, false, or nil (closed / no answer)
    if d and d.onAnswer then pcall(d.onAnswer, yes); return end
    if yes == nil then yes = false end
    if host then voteAnswer(yes, "we")
    else log("teleport vote: our answer " .. (yes and "yes" or "no") .. " sent " .. tostring(fsToHost(17, yes and 1 or 0))) end
end
function voteDialogTick(host)
    local d = voteDialog
    if not d then return end
    local now = os.clock()
    if not d.w then
        local pick, how
        for _, cn in ipairs(VOTE_DIALOG_CLASSES) do
            for _, w in ipairs(FindAllOf(cn) or {}) do
                local wa = valid(w) and try(function() return w:GetAddress() end)
                if wa and not d.before[wa] and not pick then pick, how = w, "new " .. cn end
            end
        end
        if not pick then
            for _, cn in ipairs(VOTE_DIALOG_CLASSES) do
                for _, w in ipairs(FindAllOf(cn) or {}) do
                    if not pick and valid(w) and try(function() return w.bIsActive end) == true then pick, how = w, "active " .. cn end
                end
            end
        end
        if pick then
            d.w, d.wa, d.foundAt = pick, try(function() return pick:GetAddress() end), now
            local yb, nb = try(function() return pick.Yes end), try(function() return pick.No end)
            d.ya = valid(yb) and try(function() return yb:GetAddress() end) or nil
            d.na = valid(nb) and try(function() return nb:GetAddress() end) or nil
            log("teleport vote: dialog " .. tostring(try(function() return pick:GetFullName() end)):sub(1, 140) .. " (" .. how .. "), " .. voteSetTexts(pick, d.text))
            pcall(voteStyle, pick)
        elseif now - d.at > 5 then
            log("teleport vote: no dialog widget appeared -> counted as no")
            voteDialog = nil
            if not d.ignore then voteSendAnswer(host, nil, d) end
        end
        return
    end
    local w = d.w
    local alive = valid(w)
    if alive then
        local cur = try(function() return w.HeaderText:GetText():ToString() end)
        if cur ~= d.text then
            d.resets = (d.resets or 0) + 1
            if d.resets <= 3 then
                log("teleport vote: dialog header text is '" .. tostring(cur) .. "' (visibility " .. tostring(try(function() return w.HeaderText:GetVisibility() end)) .. ") -> set again")
            end
            voteSetTexts(w, d.text)
        end
    end
    local opt = voteDecision(d)
    if opt then
        local yes = opt == 2
        log("teleport vote: dialog answer " .. (yes and "yes" or "no") .. " (DecideSimpleOption " .. opt .. ")" .. (d.ignore and " (vote already over, ignored)" or ""))
        if alive then
            local okc = pcall(function() w:StartClosing(false, false) end)
            if not okc then log("teleport vote: closing the dialog failed") end
        end
        voteDialog = nil
        if not d.ignore then voteSendAnswer(host, yes, d) end
        return
    end
    local active = alive and try(function() return w.bIsActive end) == true
    local inVp = alive and try(function() return w:IsInViewport() end) == true
    if (active or inVp) and not d.seenOpen then d.seenOpen = true; log("teleport vote: dialog is open (active " .. tostring(active) .. ", in viewport " .. tostring(inVp) .. ")") end
    local closed = not alive or (d.seenOpen and not active and not inVp)
    if not closed then
        if now - d.at > 45 then
            log("teleport vote: no answer from the dialog within 45 s -> closed"); voteCloseDialog(); voteDialog = nil
            if d.onAnswer then voteSendAnswer(host, nil, d) end
        end
        return
    end
    log("teleport vote: dialog closed without a choice (cancelled) -> no" .. (d.ignore and " (vote already over, ignored)" or ""))
    voteDialog = nil
    if not d.ignore then voteSendAnswer(host, nil, d) end
end
function votePlayerName(c)
    local n = valid(c) and try(function() return c.PlayerState.PlayerName:ToString() end)
    if type(n) == "string" and n ~= "" then return n end
    return nil
end
function voteDestName(fid, pid)
    local asset
    for _, cn in ipairs({ "AppGameSingleton", "BP_AppGameSingleton_C" }) do
        local s = FindFirstOf(cn)
        local a = valid(s) and try(function() return s.CheckPointDefinition end)
        if valid(a) and not asset then asset = a end
    end
    if not asset then asset = FindFirstOf("CheckPointDefinitionAsset") end
    if not valid(asset) then return nil end
    local field, cp
    pcall(function()
        local f = asset.FieldList[fid + 1]
        field = f.FieldDisplayName:ToString()
        cp = f.CheckPointList[pid + 1].DisplayName:ToString()
    end)
    if type(cp) ~= "string" or cp == "" then return nil end
    if type(field) == "string" and field ~= "" and field ~= cp then return cp .. " (" .. field .. ")" end
    return cp
end
function voteText(who, fid, pid)
    local dest = voteDestName(fid, pid)
    log("teleport vote: FieldID " .. fid .. ", PointIndex " .. pid .. " = " .. tostring(dest) .. ", proposed by " .. tostring(who))
    if not dest and fid == 0 then dest = "Home Base" end
    return (who or "Your partner") .. " wants to travel to " .. (dest or "another Mistle") .. ".", dest
end
function voteFieldName(fid)
    local asset
    for _, cn in ipairs({ "AppGameSingleton", "BP_AppGameSingleton_C" }) do
        local s = FindFirstOf(cn)
        local a = valid(s) and try(function() return s.CheckPointDefinition end)
        if valid(a) and not asset then asset = a end
    end
    if not asset then asset = FindFirstOf("CheckPointDefinitionAsset") end
    if not valid(asset) then return nil end
    return try(function() return asset.FieldList[fid + 1].FieldDisplayName:ToString() end)
end
function voteIsDepths(fid)
    local fname = voteFieldName(fid)
    if type(fname) == "string" and fname ~= "" then return fname:find("Depth") ~= nil end
    return fid == 15
end
function voteStart(fid, pid, fromGuest)
    if iniHas("depths_block=1") and voteIsDepths(fid) then
        voteState = { fid = fid, pid = pid, fromGuest = fromGuest, at = os.clock(), yes = 0, need = 1 }
        log("teleport vote: FieldID " .. fid .. " is in the Depths -> refused (depths_block)")
        voteEnd("travelling into the Depths together is not supported yet")
        return
    end
    local guests = voteGuests()
    local need = fromGuest and #guests or #guests   -- host proposes: every guest; a guest proposes: the host + the other guests
    voteState = { fid = fid, pid = pid, fromGuest = fromGuest, at = os.clock(), yes = 0, need = need }
    log(string.format("teleport vote: %s propose FieldID %d, PointIndex %d; %d answer(s) needed", fromGuest and "the guest" or "we", fid, pid, need))
    if need <= 0 then votePass(); return end
    local who = fromGuest and (ptName(voteFrom) or votePlayerName(guests[1])) or votePlayerName(localPC())
    local text, dest = voteText(who, fid, pid)
    voteSendAll(string.format("CoopVote:%d,%d,%d,%s", fid, pid, fromGuest and 1 or 0, text))
    if fromGuest then voteOpenDialog(text)
    else votePopup("Waiting for your partner to agree to the teleport" .. (dest and (" to " .. dest) or "")) end
end
function voteAnswer(yes, who)
    local v = voteState
    if not v or v.passAt then return end
    log("teleport vote: " .. who .. " answered " .. (yes and "yes" or "no"))
    if not yes then voteEnd(who .. " declined", who == "we"); return end
    v.yes = v.yes + 1
    if v.yes >= v.need then votePass() end
end
function votePass()
    local v = voteState
    v.passAt = os.clock()
    if not v.mem and not v.vmem and not v.rvote and not v.pvote then
        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if c then c:write("votepass\n"); c:close() end
    end
    if v.vmem then vmemRelease("everyone agreed") end
    if v.pvote then pcall(pvApply, v.ptype, v.pstory) end
    voteSendAll("CoopVoteEnd:1")
    if v.rvote and not v.fromGuest and rvMine then local a = rvMine.addr; rvMine = nil; rvDecide(a, true) end
    log(v.pvote and "partner vote: everyone agreed" or (v.mem or v.vmem or v.rvote) and "memory vote: everyone agreed -> the memory starts in a moment" or "teleport vote: everyone agreed -> teleport in a moment")
end
function voteEnd(why, selfDeclined)
    local v = voteState
    local reason = why
    if selfDeclined then reason = (votePlayerName(localPC()) or "The host") .. " declined" end
    voteSendAll("CoopVoteEnd:0," .. reason)
    local what = (v and v.pvote) and "Partner change cancelled" or (v and v.mem) and "Memory cancelled" or (v and v.vmem) and "Memory skipped" or (v and v.rvote) and "Restoration cancelled" or "Teleport cancelled"
    if not selfDeclined and not (v and v.rvote and not v.fromGuest) then votePopup(what .. ": " .. why) end
    log(((v and v.pvote) and "partner vote" or (v and (v.mem or v.vmem or v.rvote)) and "memory vote" or "teleport vote") .. ": cancelled (" .. why .. ")")
    if v and v.rvote then
        if not v.fromGuest and rvMine then local a = rvMine.addr; rvMine = nil; rvDecide(a, false, why) end
    elseif v and v.vmem then
        vmemRelease("vote: " .. why)
        if vmem and why ~= "not a memory" then vmem.skipAt = os.clock() + 8 end
    elseif v and v.mem then memSkipHeld("vote cancelled: " .. why)
    elseif v and v.pvote then -- nothing was changed: the partner stays
    elseif v and not v.fromGuest then voteLiftOwnFade() end
    voteCloseDialog()
    voteState = nil
end
function voteTick()
    if not iniHas("teleport_vote=1") then return end
    local gs = appGS()
    local host = valid(gs) and try(function() return gs.Role end) == 3
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.votereq", "r")
    if f then
        local s = f:read("*a") or ""
        f:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.votereq")
        local fid, pid = s:match("(%-?%d+)%s+(%-?%d+)")
        fid, pid = tonumber(fid), tonumber(pid)
        if fid and pid then
            if host then
                if voteState then log("teleport vote: a vote is already running, new proposal ignored")
                else voteStart(fid, pid, false) end
            else
                voteMineAt = os.clock()
                log("teleport vote: we propose FieldID " .. fid .. ", PointIndex " .. pid .. " -> host " .. tostring(fsToHost(18, fid * 256 + pid)))
                local dest = voteDestName(fid, pid)
                votePopup("Waiting for the others to agree to the teleport" .. (dest and (" to " .. dest) or ""))
            end
        end
    end
    pcall(voteDialogTick, host)
    local v = voteState
    if host and v then
        if v.passAt and (v.vmem or v.rvote or v.pvote) then
            voteState = nil
        elseif v.passAt and os.clock() - v.passAt > 1.0 and v.mem then
            voteState = nil
            voteSendAll("CoopMemGo:" .. v.mem)
            memPlayLocal(v.mem, v.fromGuest and "the guest" or "we")
        elseif v.passAt and os.clock() - v.passAt > 1.0 then
            voteState = nil
            local comp = FindFirstOf("BP_CheckpointUIComponent_C")
            local ok, e = pcall(function() comp:RequestPlayerSpawnToCheckPoint(v.fid, v.pid) end)
            log("teleport vote: teleporting to FieldID " .. v.fid .. ", PointIndex " .. v.pid .. " -> " .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 120))))
        elseif not v.passAt and os.clock() - v.at > 30 then
            voteEnd("no answer within 30 s")
        end
    end
end
droppedSeen, droppedLines = {}, 0
function droppedRpcTick()
    local path = WIN64 .. "\\plugins\\CoopNative.droppedrpc"
    local f = io.open(path, "r")
    if not f then return end
    local s = f:read("*a") or ""
    f:close(); os.remove(path)
    local now = os.clock()
    for actor, fn in s:gmatch("(%S+)%s+(%S+)") do
        local key = actor .. ":" .. fn
        if not droppedSeen[key] or now - droppedSeen[key] > 5 then
            droppedSeen[key] = now
            local near, dist = false, nil
            if fn == "Server_SetChestState" then near, dist = chestNear(actor, 500) end
            if fn == "Server_SetChestState" and iniHas("guest_chest=1") and not near then
                if droppedLines < 100 then
                    droppedLines = droppedLines + 1
                    log("chest sync: dropped Server_SetChestState on " .. actor .. " ignored (we are " .. (dist and string.format("%.0f m", dist / 100) or "not") .. " near it: not our opening)")
                end
            elseif fn == "Server_SetChestState" and iniHas("guest_chest=1") then
                local var, num = actor:match("^BP_ItemBox(%d*)_(%d+)$")
                if num and tonumber(num) < 1000000 then
                    local code = (tonumber(var) or 0) * 1000000 + tonumber(num)
                    log("chest sync: we opened " .. actor .. " (dropped by the engine) -> asking the host to open it (" .. tostring(fsToHost(16, code)) .. ")")
                else
                    log("chest sync: we opened " .. actor .. " (no number for the host)")
                end
            elseif droppedLines < 100 then
                droppedLines = droppedLines + 1
                log("dropped RPC: " .. fn .. " on " .. actor .. " (the engine drops a guest's call on an actor he does not own)")
            end
        end
    end
end
fvState = {}
function fallVoiceTick()
    if not iniHas("fall_voice=1") then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local ak = StaticFindObject("/Script/AkAudio.Default__AkGameplayStatics")
    if not valid(helper) or not valid(ak) then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local mn = valid(mine) and name(mine) or ""
    local now = os.clock()
    local seen = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and name(p) ~= mn then
            local n = name(p)
            seen[n] = true
            local st = fvState[n] or {}
            fvState[n] = st
            local dead = try(function() return helper:IsDeath(p) end) == true
            if not dead then
                st.dead = false
                local mode = try(function() return p.CharacterMovement.MovementMode end)
                local v = try(function() return p:GetVelocity() end)
                if mode == 3 and v and v.Z < -1500 then
                    st.fallAt = now
                    st.loc = try(function() return p:K2_GetActorLocation() end) or st.loc
                    st.ev = try(function() return p.Death.FallDeathVoice end) or st.ev
                    st.played = false
                end
            elseif not st.dead then
                st.dead = true
                if st.fallAt and now - st.fallAt < 1.5 and not st.played then
                    st.played = true
                    local ev = try(function() return p.Death.FallDeathVoice end)
                    local ok = valid(ev) and pcall(function() ak:PostEvent(ev, p, false, "") end)
                    log("fall voice: " .. n .. " died falling -> his fall-death scream " .. (ok and "played here" or ("not played (event " .. tostring(valid(ev)) .. ")")))
                end
            end
        end
    end
    for n, st in pairs(fvState) do
        if not seen[n] then
            if st.fallAt and now - st.fallAt < 2 and not st.played and st.loc then
                st.played = true
                local ok = valid(st.ev) and pcall(function() ak:PostEventAtLocation(st.ev, st.loc, { Pitch = 0, Yaw = 0, Roll = 0 }, "", localPC()) end)
                log("fall voice: " .. n .. " vanished while falling -> his fall-death scream " .. (ok and "played where he fell" or ("not played (event " .. tostring(valid(st.ev)) .. ")")))
            end
            if not st.fallAt or now - st.fallAt > 5 then fvState[n] = nil end
        end
    end
end
icAt, icLines = -1000, 0
function itemCensusTick()
    if not iniHas("item_census=1") then return end
    local now = os.clock()
    if now - icAt < 20 then return end
    if not streamSettled(now) then return end
    icAt = now
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    local rows, hidden, got, total = {}, 0, 0, 0
    for _, it in ipairs(FindAllOf("FieldTriggerItemBase") or {}) do
        if valid(it) then
            total = total + 1
            local h = try(function() return it.bHidden end) == true
            local g = try(function() return it.bGetItem end) == true
            if h then hidden = hidden + 1 end
            if g then got = got + 1 end
            local l = try(function() return it:K2_GetActorLocation() end)
            if l then
                local dx, dy, dz = l.X - pl.X, l.Y - pl.Y, l.Z - pl.Z
                rows[#rows + 1] = { it = it, d = math.sqrt(dx * dx + dy * dy + dz * dz), h = h, g = g }
            end
        end
    end
    table.sort(rows, function(a, b) return a.d < b.d end)
    local near = {}
    for i = 1, math.min(6, #rows) do
        local r = rows[i]
        local art = try(function() return r.it.ItemArticle end)
        near[#near + 1] = string.format("%s %.0fm hidden=%s got=%s flag=%s exec=%s item=%s", name(r.it), r.d / 100, tostring(r.h), tostring(r.g),
            tostring(try(function() return r.it.HoldStateFlagName:ToString() end)), tostring(try(function() return r.it.bIsHoldStateExec end)),
            valid(art) and name(art) or "-")
    end
    icLines = icLines + 1
    if icLines <= 120 then
        log(string.format("item census: %d field items, %d hidden, %d taken; nearest: %s", total, hidden, got, table.concat(near, " | ")))
    end
end
esState, esAt, esLines = {}, -1000, 0
function enemyStateTick()
    if not iniHas("rest_census=1") then return end
    -- host only (2026-11-21): on a guest this probe reads every enemy right after a reload, while his game is still re-attaching them to
    -- the host's; his scripting layer crashed both times it ran there (11-20 09:50 teleport arrival, 11-21 10:34 rest reload, UE4SS+0xC77370)
    local gsx = appGS()
    if not (valid(gsx) and try(function() return gsx.Role end) == 3) then return end
    local now = os.clock()
    if now - esAt < 1 then return end
    if not streamSettled(now) then return end
    esAt = now
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        if valid(e) then
            local n = name(e)
            local s = string.format("dead=%s vis=%s tick=%s coll=%s", tostring(try(function() return helper:IsDeath(e) end) == true),
                tostring(try(function() return e.Mesh:IsVisible() end)), tostring(try(function() return e:IsActorTickEnabled() end)),
                tostring(try(function() return e:GetActorEnableCollision() end)))
            if esState[n] ~= s then
                if esState[n] ~= nil and s:find("^dead=true") and os.clock() - (esKillWinAt or -1000) > 30 then
                    esKillWinAt = os.clock()
                    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
                    if c then c:write("killwin\n"); c:close() end
                end
                if esState[n] ~= nil and esLines < 400 then
                    esLines = esLines + 1
                    log("enemy state: " .. n .. " " .. esState[n] .. " -> " .. s)
                end
                esState[n] = s
            end
        end
    end
end
lrAt, lrLast, lrFlag, lrLines = -1000, nil, nil, 0
function levelResetProbe(force)
    if not iniHas("rest_census=1") then return end
    local now = os.clock()
    if not force and now - lrAt < 3 then return end
    lrAt = now
    local dm = FindFirstOf("DebugMenuComponent") or StaticFindObject("/Script/Extensions.Default__DebugMenuComponent")
    local v = valid(dm) and try(function() return dm:GetLevelsToBeReset("") end)
    local s = v ~= nil and tostring(try(function() return v:ToString() end) or v) or "n/a"
    local gi = FindFirstOf("AppGameInstance")
    local fv = valid(gi) and try(function() return gi:GetFlagToResetWithEnemy() end)
    local fs = fv ~= nil and tostring(try(function() return fv:ToString() end) or fv) or "n/a"
    if (s ~= lrLast or fs ~= lrFlag or force) and lrLines < 200 then
        lrLines = lrLines + 1
        log("level reset: levels to be reset = [" .. s:sub(1, 400) .. "], flag to reset with enemy = " .. fs:sub(1, 120) .. (force and " (at the rest)" or ""))
    end
    lrLast, lrFlag = s, fs
end
esHookDone = false
function enemySpawnHookSetup()
    if esHookDone or not iniHas("rest_census=1") then return end
    esHookDone = true
    local ok, e = pcall(function()
        RegisterHook("/Script/Extensions.EnemyCommonBase:Multicast_SpawnRPC", function(ctx)
            esLines = esLines + 1
            if esLines > 400 then return end
            local c = try(function() return ctx:get() end)
            log("enemy state: Multicast_SpawnRPC on " .. (valid(c) and name(c) or "?"))
        end)
    end)
    log("enemy state: Multicast_SpawnRPC hook " .. (ok and "registered" or ("not available (" .. tostring(e):sub(1, 80) .. ")")))
end
pcall(enemySpawnHookSetup)
-- Single-player rest reset in co-op (rest_reload=1, host; owner 2026-11-21: "build the single-player-style rest reset"). Alone, every rest
-- reloads the area's _Enemy levels from disk = the complete reset; online the game skips that (its zone streaming stops at a co-op
-- check). CoopNative lets the zone streaming run like single-player from the rest start. This part (1) tells CoopNative when that is
-- safe: we are the host and every guest is within 40 m, so no level under a guest can unload; (2) watches the rest's enemy levels:
-- they unload and come back (the game's own reset, logged with how many enemies are new objects) -> zone streaming back to the co-op
-- behaviour; the rest ends (the EnemyLevelResetByCheckPoint channel opens again) without an unload -> the same, logged as "no reload".
-- A teleport from the Mistle menu hands over to the teleport gate, which owns the zone streaming switch from then on.
RR_NEAR = 4000
rrOk, rrSeq, rrState, rrLines = nil, nil, nil, 0
pcall(function() os.remove(WIN64 .. "\\plugins\\CoopNative.restreload") end)
local function rrLog(s) if rrLines < 150 then rrLines = rrLines + 1; log("rest reload: " .. s) end end
local function rrEnemyLevels(withLevel)
    local out = {}
    for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
        if valid(l) then
            local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
            local n = type(pkg) == "string" and (pkg:match("[^/]+$") or pkg) or ""
            if n:find("_Enemy", 1, true) then
                local L = try(function() return l:IsLevelLoaded() end) == true
                local V = try(function() return l:IsLevelVisible() end) == true
                local sl = try(function() return l.bShouldBeLoaded end) == true
                local lvl = withLevel and try(function() return l.LoadedLevel end) or nil
                local la = valid(lvl) and try(function() return lvl:GetAddress() end) or nil
                if L or sl then out[n] = { L = L, V = V, lvl = la } end
            end
        end
    end
    return out
end
local function rrEnemies()
    local s, n = {}, 0
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        local a = valid(e) and try(function() return e:GetAddress() end)
        if a then s[a] = true; n = n + 1 end
    end
    return s, n
end
local function rrChannelOpen()
    local sm = FindFirstOf("AppSessionManager")
    if not valid(sm) then return nil end
    return try(function() return sm:ExpectsBeOpenRaw(ENEMYRESET) end)
end
local function rrFinish(msg)
    rrLog("#" .. tostring(rrState and rrState.seq) .. " " .. msg .. " -> zone streaming back to the game's co-op behaviour")
    tgCmd("fieldstream 0")
    rrState = nil
    pcall(rrFade, false, "the reset is over")
end
-- Guest part (2026-11-22, owner: "i tried resting twice in sucession and his game crashed"): the second reload unloaded his enemy levels
-- 0.7 s after his game had shown them again, while their characters were still in setup ("Assertion failed: bRegistered",
-- ActorComponent.cpp:753, on an EnemyContextComponent). His game counts its reloads (his _Enemy levels gone, then all loaded and shown,
-- nothing streaming, and the game's own count of characters in setup back at 0 - CoopNative.setupcount) and reports done*2+busy to the
-- host (kind 19) on every change and every 2 s; the host lets the next rest reload only when he has finished the last one.
rrGuest, rrNeed = nil, nil
-- after a travel (join, teleport, area change: ClientTravelInternal) the guest-side readers wait until his world has settled again
-- (our character there and nothing streaming), so they never read objects of the world that is being torn down
travelSettledAt = -1
function worldSettledAfterTravel(now)
    if coopTravelAt and coopTravelAt > travelSettledAt then
        local pc = localPC()
        local me = valid(pc) and try(function() return pc.Pawn end) or nil
        if not (valid(me) and name(me):find("BP_Player_C", 1, true) and streamSettled(now)) then return false end
        travelSettledAt = now
    end
    return true
end
grState, grDone, grSent, grSentAt, grLines = "idle", 0, nil, -1000, 0
-- (12-01, owner: "when the host decides to rest, he actually sees the boss of the stage for a split second before disappearing") the rest
-- reset reloads the enemy levels in view (single player has a fade there; the co-op rest has none), the defeated boss included until the
-- game removes it. rest_reload_fade=1: while this PC's enemy levels reload for the reset, its screen is under the game's fade (8 s at most)
rrFadeOnAt = nil
function rrFade(on, why)
    if not iniHas("rest_reload_fade=1") then return end
    if on == (rrFadeOnAt ~= nil) then return end
    -- (12-01 20:20 round, owner: "resting in the mistle was messed up though because it showed a loading screen for a second to both of
    -- us") the game's teleport fade is its loading screen: now the engine's own camera fade to black (PlayerCameraManager:StartCameraFade),
    -- 0.3 s in, held while the enemies reload, 0.6 s out
    local pc = localPC()
    local cm = valid(pc) and try(function() return pc.PlayerCameraManager end) or nil
    if not valid(cm) then return end
    local black = { R = 0, G = 0, B = 0, A = 1 }
    local ok, er
    if on then ok, er = pcall(function() cm:StartCameraFade(0.0, 1.0, 0.3, black, false, true) end)
    else ok, er = pcall(function() cm:StartCameraFade(1.0, 0.0, 0.6, black, false, false) end) end
    rrFadeOnAt = on and os.clock() or nil
    log("rest reload: screen " .. (on and "fading to black" or "back") .. " (" .. why .. ") " .. (ok and "ok" or tostring(er):sub(1, 100)))
end
function rrFadeTick()
    if rrFadeOnAt and os.clock() - rrFadeOnAt > 8 then rrFade(false, "8 s at most") end
end
function restReloadGuestTick(now)
    pcall(rrFadeTick)
    if not worldSettledAfterTravel(now) then return end
    local cur = rrEnemyLevels(false)
    local any, gone, back = false, false, true
    for _, c in pairs(cur) do
        any = true
        if not c.L then gone = true end
        if not (c.L and c.V) then back = false end
    end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.setupcount", "r")
    local sc = f and tonumber(f:read("*l") or "") or 0
    if f then f:close() end
    if grState == "idle" and gone then
        grState = "reloading"
        pcall(rrFade, true, "the host's reset reloads our enemy levels")
        pcall(bossWatchStart, "the host's reset reloads our enemy levels")
        if grLines < 100 then grLines = grLines + 1; log("rest reload (guest): the host's reset reloads our enemy levels") end
    elseif grState == "reloading" and any and back and sc <= 0 and streamSettled(now) then
        grState, grDone = "idle", grDone + 1
        pcall(rrFade, false, "our enemy levels are back")
        if grLines < 100 then grLines = grLines + 1; log("rest reload (guest): enemy levels back and every character set up (#" .. grDone .. ")") end
    end
    local v = grDone * 2 + ((grState == "reloading" or sc > 0) and 1 or 0)
    if v ~= grSent or now - grSentAt > 2 then
        grSent, grSentAt = v, now
        pcall(fsToHost, 19, v % 16777216)
    end
end
function rrAllDone()
    for k, need in pairs(rrNeedOf) do
        local r = ptGet("rr", k)
        if ptRoster[k] or not next(ptRoster) then
            if not r or (r.done or 0) < need then return false end
        end
    end
    return true
end
function rrWhoLoading()
    local who = {}
    for k, need in pairs(rrNeedOf) do
        local r = ptGet("rr", k)
        if not r or (r.done or 0) < need then who[#who + 1] = ptWho(k) end
    end
    return #who > 0 and table.concat(who, ", ") or "?"
end
function restReloadTick()
    if not iniHas("rest_reload=1") then return end
    local now = os.clock()
    local gsr = appGS()
    local roler = valid(gsr) and try(function() return gsr.Role end) or nil
    if roler ~= nil and roler ~= 3 then pcall(restReloadGuestTick, now); return end
    pcall(rrFadeTick)
    if not rrState then
        local ok, why = false, "not the host"
        local gs = appGS()
        if valid(gs) and try(function() return gs.Role end) == 3 then
            local pc = localPC()
            local me = valid(pc) and try(function() return pc.Pawn end) or nil
            local ma = valid(me) and try(function() return me:GetAddress() end)
            local ml = valid(me) and try(function() return me:K2_GetActorLocation() end)
            local guests, far = 0, nil
            for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
                local pa = valid(p) and try(function() return p:GetAddress() end)
                local ctl = pa and pa ~= ma and try(function() return p.Controller end) or nil
                if valid(ctl) then
                    guests = guests + 1
                    local pl = try(function() return p:K2_GetActorLocation() end)
                    if ml and pl then
                        local d = math.sqrt((ml.X - pl.X) ^ 2 + (ml.Y - pl.Y) ^ 2 + (ml.Z - pl.Z) ^ 2)
                        if d > RR_NEAR then far = string.format("%s %.0f m away", name(p), d / 100) end
                    else
                        far = name(p) .. " without a position"
                    end
                end
            end
            local g = rrGuest
            -- (12-10, first 3-player session 00:55: every guest had died for good, so no guest character existed; the host's rest
            -- after the lost boss fight was refused as "alone", but the session was still online, so the game's own reset did not run
            -- either and the boss fight stayed on) guests connected without a character are nowhere: nothing of theirs to wait for
            local ctlN = #voteGuests()
            if guests == 0 and ctlN > 0 and g and ptAll("rr") and rrAllDone() then ok, why = true, ctlN .. " guest(s) without a character (all down for good), their game ready"
            elseif guests == 0 then why = "alone (the game's own rest reset runs)"
            elseif far then why = "a guest is not near (" .. far .. ")"
            elseif not g or not ptAll("rr") then why = "no report from every guest's game yet"
            elseif not rrAllDone() then why = "a guest's game is still loading the enemies of the last reset (" .. rrWhoLoading() .. ")"
            elseif g.busy then why = "a guest's game is still setting up characters"
            else ok, why = true, guests .. " guest(s) within " .. (RR_NEAR / 100) .. " m, their game ready" end
        end
        if ok ~= rrOk then
            rrOk = ok
            tgCmd("restreload_ok " .. (ok and 1 or 0))
            rrLog((ok and "allowed: " or "not now: ") .. why)
        end
    end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.restreload", "r")
    local seq = f and f:read("*l") or nil
    if f then f:close() end
    if seq and seq ~= rrSeq then
        rrSeq = seq
        local lv = rrEnemyLevels(true)
        local names = {}
        for n in pairs(lv) do names[#names + 1] = n end
        table.sort(names)
        local ea, en = rrEnemies()
        rrNeed = (rrGuest and rrGuest.done or 0) + 1
        -- (12-10, party framework) each guest must finish one more reset than he had when ours started (two guests' counts differ)
        rrNeedOf = {}
        for _, k in ipairs(ptKeys("rr")) do rrNeedOf[k] = ((ptGet("rr", k) or {}).done or 0) + 1 end
        -- (12-10 11:57: the 3rd rest came 3.5 s after the 2nd; the gate was only re-checked once a reload had finished, so it still said
        -- "allowed" from before the 2nd -> the guest's game had to drop enemy levels it was still adding -> stack overflow) the gate
        -- closes the moment a reload starts and opens again only once ours is back and the guest's game has loaded it too
        if rrOk then
            rrOk = false
            tgCmd("restreload_ok 0")
            rrLog("not now: our reload #" .. seq .. " is still running (until our enemy levels are back and the guest's game has them too)")
        end
        rrState = { seq = seq, at = now, phase = "wait", lv = lv, names = names, ea = ea, en = en, sawClosed = false }
        if #names > 0 then pcall(rrFade, true, "our rest reloads the enemy levels") end
        rrLog("#" .. seq .. " watching " .. (#names > 0 and table.concat(names, ", ") or "no enemy level") .. " (" .. en .. " enemies)")
        if #names == 0 then rrFinish("no enemy level loaded here"); return end
    end
    local r = rrState
    if not r then return end
    if pendingTp or arrHold then
        rrLog("#" .. r.seq .. " a teleport started -> the teleport gate takes over the zone streaming")
        rrState = nil
        return
    end
    local open = rrChannelOpen()
    if open == false and not r.sawClosed then r.sawClosed = true end
    local cur = rrEnemyLevels(true)
    if r.phase == "wait" then
        local gone = {}
        for _, n in ipairs(r.names) do
            local c, o = cur[n], r.lv[n]
            if not c or not c.L or (o.lvl and c.lvl and c.lvl ~= o.lvl) then gone[#gone + 1] = n end
        end
        if #gone > 0 then
            r.phase = "reload"
            rrLog(string.format("#%s the game reloads %s (%.1f s after the rest start)", r.seq, table.concat(gone, ", "), now - r.at))
        elseif open == true and r.sawClosed then
            rrFinish(string.format("the rest ended after %.1f s without a reload of the enemy levels", now - r.at))
            return
        end
    end
    if r.phase == "reload" then
        local back = true
        for _, n in ipairs(r.names) do
            local c = cur[n]
            if not (c and c.L and c.V) then back = false end
        end
        if back and streamSettled(now) then
            local ea, en = rrEnemies()
            local new = 0
            for a in pairs(ea) do if not r.ea[a] then new = new + 1 end end
            rrFinish(string.format("enemy levels back %.1f s after the rest start: %d enemies (%d before), %d of them new objects", now - r.at, en, r.en, new))
            return
        end
    end
    if now - r.at > 120 then rrFinish("not finished after 120 s (last resort)") end
end
-- Map census (map_census=1, both PCs, research, read-only; owner 2026-11-21: "the map icons (as in mistles, chests, ladders etc.) should
-- reflect whats on my end"). The map is the radar in its wide view; every field trigger brings its own icon: AFieldTriggerBase
-- bShouldBeVisible (+0x5A0, set by the radar check, which runs on the server only), RadarDefaultIcon, and a per-class state that picks
-- the icon (CheckPointState, ChestState, DoorState, SlidingLadderState, WarpPortalState, bMapReleased). The revealed map pieces are
-- App_GameState.RadarScene.RepAreaOpenedData (replicated). Every 30 s while nothing streams, the full list goes to
-- plugins\CoopProbe.mapcensus.txt (one line per object, to diff host against guest by name) and a summary line to the log when it changes.
MC_CLASSES = {
    { "CheckPointBase", "CheckPointState" }, { "ChestBase", "ChestState" }, { "DoorBase", "DoorState" },
    { "SlidingLadderBase", "SlidingLadderState" }, { "LadderBase", nil }, { "SwitchBase", nil },
    { "WarpPortalBase", "WarpPortalState" }, { "RadarMapReleaser", "bMapReleased" }, { "ScenarioPlayFieldTrigger", nil },
}
mcAt, mcLastSum, mcLines = -1000, nil, 0
function mapCensusTick()
    if not iniHas("map_census=1") then return end
    local now = os.clock()
    if now - mcAt < 30 then return end
    if not streamSettled(now) or tpfOnAt ~= nil then return end
    mcAt = now
    local gs = appGS()
    local role = (valid(gs) and try(function() return gs.Role end) == 3) and "host" or "guest"
    local rows, sums, seen = {}, {}, {}
    for _, k in ipairs(MC_CLASSES) do
        local n, vis, st, saved = 0, 0, {}, 0
        for _, o in ipairs(FindAllOf(k[1]) or {}) do
            local a = valid(o) and try(function() return o:GetAddress() end)
            if a and not seen[a] then
                seen[a] = true
                n = n + 1
                local v = try(function() return o.bShouldBeVisible end) == true
                if v then vis = vis + 1 end
                local mhs = try(function() return o.HoldState end)
                if valid(mhs) and try(function() return mhs:GetBooldata("VisibleOnRadar") end) == true then saved = saved + 1 end
                local s = k[2] and tostring(try(function() return o[k[2]] end)) or "-"
                st[s] = (st[s] or 0) + 1
                local hid = try(function() return o.bHidden end) == true
                local icon = valid(try(function() return o.RadarDefaultIcon end)) and 1 or 0
                local loc = try(function() return o:K2_GetActorLocation() end)
                rows[#rows + 1] = string.format("%s\t%s\tstate=%s\tradar=%s\thidden=%s\ticon=%d\t%s", k[1], name(o), s, v and 1 or 0,
                    hid and 1 or 0, icon, loc and string.format("%.0f,%.0f,%.0f", loc.X, loc.Y, loc.Z) or "?")
            end
        end
        local sp = {}
        for s, c in pairs(st) do sp[#sp + 1] = s .. "x" .. c end
        table.sort(sp)
        sums[#sums + 1] = string.format("%s %d (radar %d, saved %d; %s)", k[1], n, vis, saved, table.concat(sp, " "))
    end
    local area = "?"
    local rs = valid(gs) and try(function() return gs.RadarScene end)
    local arr = valid(rs) and try(function() return rs.RepAreaOpenedData end)
    if arr then
        local cnt = try(function() return arr:GetArrayNum() end) or 0
        local hex, nz = {}, 0
        for i = 1, cnt do
            local b = try(function() return arr[i] end) or 0
            if b ~= 0 then nz = nz + 1 end
            hex[#hex + 1] = string.format("%02X", b)
        end
        area = string.format("%d bytes, %d not zero", cnt, nz)
        rows[#rows + 1] = "RadarScene\tRepAreaOpenedData\t" .. table.concat(hex)
    end
    table.sort(rows)
    local f = io.open(WIN64 .. "\\plugins\\CoopProbe.mapcensus.txt", "w")
    if f then f:write(os.date("%H:%M:%S") .. " " .. role .. "\n" .. table.concat(rows, "\n") .. "\n"); f:close() end
    local sum = role .. ": " .. table.concat(sums, " | ") .. " | map pieces " .. area
    if sum ~= mcLastSum and mcLines < 60 then
        mcLines = mcLines + 1
        log("map census: " .. sum)
    end
    mcLastSum = sum
end
-- Map mirror (map_mirror=1, both PCs; owner 2026-11-22: the guest "is missing 98% of the icons that i have on the ridge ... it should
-- reflect whats on my end"). The 11-22 map census: host and guest have the SAME field triggers in the SAME states and the same revealed
-- map pieces; only AFieldTriggerBase.bShouldBeVisible (+0x5A0, "show this on the map") differs: set by the radar check on the host for
-- nearly everything, on the guest only for what he stood next to (it is not replicated). The host sends the keys (<level world>:<actor>)
-- of every field trigger shown on its map to the guests (ClientMessage "CoopMapIcons:k;k;..." in chunks, new ones only, everything again
-- for a new guest, an unloaded object is sent again when it comes back); the guest switches bShouldBeVisible on for those objects and
-- keeps the list, so reloaded copies get it again. Covers Mistles (rotten and restored), chests, doors, ladders, switches, area portals,
-- map releasers and field items (all AFieldTriggerBase). Nothing is ever switched off.
local function mmKey(o)
    local lv = try(function() return o:GetOuter() end)
    local w = valid(lv) and try(function() return lv:GetOuter() end) or nil
    return (valid(w) and name(w) or "?") .. ":" .. name(o)
end
mmSent, mmHostAt, mmGuestKey, mmLines = {}, -1000, nil, 0
mmWant, mmWantN, mmGuestAt = {}, 0, -1000
function mapMirrorHostTick()
    if not iniHas("map_mirror=1") then return end
    local now = os.clock()
    if now - mmHostAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil then return end
    mmHostAt = now
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return end
    local guests = voteGuests()
    if #guests == 0 then mmSent, mmGuestKey = {}, nil; return end
    local gk = {}
    for _, c in ipairs(guests) do gk[#gk + 1] = tostring(try(function() return c:GetAddress() end)) end
    gk = table.concat(gk, ",")
    if gk ~= mmGuestKey then mmSent, mmGuestKey = {}, gk end
    local present, new = {}, {}
    for _, o in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        if valid(o) and try(function() return o.bShouldBeVisible end) == true then
            local k = mmKey(o)
            present[k] = true
            if not mmSent[k] then new[#new + 1] = k end
        end
    end
    for k in pairs(mmSent) do if not present[k] then mmSent[k] = nil end end
    if #new == 0 then return end
    local chunk, len, sent = {}, 0, 0
    local function flush()
        if #chunk > 0 then voteSendAll("CoopMapIcons:" .. table.concat(chunk, ";")); sent = sent + #chunk; chunk, len = {}, 0 end
    end
    for _, k in ipairs(new) do
        mmSent[k] = true
        if len + #k > 900 then flush() end
        chunk[#chunk + 1] = k
        len = len + #k + 1
    end
    flush()
    if mmLines < 80 then mmLines = mmLines + 1; log("map mirror: sent " .. sent .. " icon(s) shown on our map to " .. #guests .. " guest(s)") end
end
function mapMirrorReceive(text)
    local n = 0
    for k in text:gmatch("[^;]+") do
        if not mmWant[k] then mmWant[k] = true; mmWantN = mmWantN + 1; n = n + 1 end
    end
    if mmLines < 80 then mmLines = mmLines + 1; log("map mirror: the host shows " .. n .. " more icon(s) (" .. mmWantN .. " in all)") end
end
-- 2026-11-24 (owner chose "a": icons from the host's map, consistent with the shared map areas; his own map = "b", parked): the 11-24
-- census showed no per-object "discovered" save flag (VisibleOnRadar 0 on all 18 host icons); the icons follow the unlocked map areas
-- (shared from the host) plus the object's own state. With item_own his level items stay hidden and his own item copies stand in for
-- them: a copy gets the icon of its level item (key via ioCopies), the hidden level item gets none, so a copy he picked up takes its
-- icon with it.
function mapMirrorGuestTick()
    if not iniHas("map_mirror=1") or mmWantN == 0 then return end
    local now = os.clock()
    if now - mmGuestAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil or not worldSettledAfterTravel(now) then return end
    mmGuestAt = now
    local gs = appGS()
    if valid(gs) and try(function() return gs.Role end) == 3 then return end
    local on, have, copiesOn = 0, 0, 0
    local itemsOwn = iniHas("item_own=1")
    for _, o in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        local a = valid(o) and try(function() return o:GetAddress() end)
        if a then
            local ck = ioCopies and ioCopies[a]
            if ck then
                if mmWant[ck] and try(function() return o.bShouldBeVisible end) ~= true and pcall(function() o.bShouldBeVisible = true end) then copiesOn = copiesOn + 1 end
            elseif itemsOwn and try(function() return o.ItemCount end) ~= nil and isPickup(o) then
                if try(function() return o.bShouldBeVisible end) == true then pcall(function() o.bShouldBeVisible = false end) end
            else
                local k = mmKey(o)
                if mmWant[k] then
                    have = have + 1
                    if try(function() return o.bShouldBeVisible end) ~= true and pcall(function() o.bShouldBeVisible = true end) then on = on + 1 end
                end
            end
        end
    end
    on = on + copiesOn
    if on > 0 and mmLines < 80 then
        mmLines = mmLines + 1
        log("map mirror: " .. on .. " icon(s) switched on like on the host's map (" .. have .. " of " .. mmWantN .. " wanted objects are here)")
    end
end
-- Test commands (owner 2026-11-22: "are you capable of performing these tests on your own? ... go ahead"). Written into
-- plugins\CoopProbe.cmd by the test scripts outside the game; every result goes to the log with the prefix "test:".
--   uidump            every UserWidget (class, name, in viewport, visible) and the functions of each game widget class
--                     -> plugins\CoopProbe.uidump.txt (to find the title screen's Continue)
--   t_status          our character: position, health, players, enemies, the nearest Mistle
--   t_rest            presses "decide" at the nearest Mistle within 6 m (AFieldTriggerBase:ProcessInputButtonEvent(PressDecide, us, true))
--   t_kill <n>        host: the n nearest living enemies die through the game's own death path (CharacterHelper:RequestTryExecuteDeath)
--   t_tp <fid> <pid>  host: Mistle teleport through the checkpoint UI component (the vote runs as for a menu teleport)
--   t_census          the map census now
--   t_call <class> <function>   calls a function without arguments on the first object of that class (research)
--   t_give <asset> [n]  gives our character n (1) of an item through the game's own CharacterHelper:GetItemOrWeaponOrJinkaku; <asset> is
--                     a full object path or a BloodCrystal data asset name (e.g. DA_Item_BloodCrystal_BrokenNormal_19 = Fionn's vestige A)
-- test_autovote=1 (guest): a teleport vote from the host is answered "yes" at once instead of opening the dialog.
local function tcMe()
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local loc = valid(me) and try(function() return me:K2_GetActorLocation() end) or nil
    return me, loc
end
local function tcDist(a, b) return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end
-- (12-26) our character next to a spot: K2_TeleportTo refuses a spot inside geometry (returns false, the Lua call itself is fine), so
-- eight directions at 1.2 m and three heights are tried until it answers true; returns where we stand afterwards
function tcTeleportNear(me, at)
    for _, dz in ipairs({ 60, 120, 200 }) do
        for k = 0, 7 do
            local a = math.rad(k * 45)
            local spot = { X = at.X + math.cos(a) * 120, Y = at.Y + math.sin(a) * 120, Z = at.Z + dz }
            local ok, r = pcall(function() return me:K2_TeleportTo(spot, { Pitch = 0, Yaw = (k * 45 + 180) % 360, Roll = 0 }) end)
            if ok and r == true then
                local l = try(function() return me:K2_GetActorLocation() end)
                if l and tcDist(l, at) < 400 then return true, l end
            end
        end
    end
    return false, try(function() return me:K2_GetActorLocation() end)
end
-- one value as text for the snapshot: objects by name, arrays by count and their first elements, the common structs by fields
function tcSnapVal(v, depth)
    if type(v) ~= "userdata" then return tostring(v) end
    if valid(v) then return name(v) end
    local n = try(function() return v:GetArrayNum() end)
    if n then
        local parts = {}
        if (depth or 0) < 1 then
            for i = 1, math.min(n, 8) do parts[#parts + 1] = tcSnapVal(try(function() return v[i] end), 1) end
        end
        return "array " .. n .. (#parts > 0 and (" [" .. table.concat(parts, ", ") .. (n > 8 and ", ..." or "") .. "]") or "")
    end
    local x = try(function() return v.X end)
    if type(x) == "number" then
        local y, z = try(function() return v.Y end), try(function() return v.Z end)
        return string.format("(%.1f, %s, %s)", x, type(y) == "number" and string.format("%.1f", y) or "?", type(z) == "number" and string.format("%.1f", z) or "-")
    end
    local yaw = try(function() return v.Yaw end)
    if type(yaw) == "number" then return string.format("(P %.1f, Y %.1f, R %.1f)", try(function() return v.Pitch end) or 0, yaw, try(function() return v.Roll end) or 0) end
    local str = try(function() return v:ToString() end)
    if type(str) == "string" then return '"' .. str .. '"' end
    return "struct"
end
function tcSnap(tag, classes, maxObjs)
    local t0 = os.clock()
    local path = WIN64 .. "\\plugins\\snap-" .. tag .. ".txt"
    local f = io.open(path, "w")
    if not f then return "test: snap: FAIL cannot write " .. path end
    f:write("# snapshot " .. tag .. " at " .. os.date("%H:%M:%S") .. " classes " .. classes .. "\n")
    local nObj, nProp = 0, 0
    for cn in classes:gmatch("[^,]+") do
        local list = FindAllOf(cn) or {}
        for _, o in ipairs(list) do
            if nObj >= maxObjs then break end
            if valid(o) and not name(o):find("Default__", 1, true) then
                nObj = nObj + 1
                local on = name(o)
                local cls, guard = try(function() return o:GetClass() end), 0
                while valid(cls) and guard < 10 do
                    guard = guard + 1
                    local ccn = name(cls)
                    if ccn == "Actor" or ccn == "ActorComponent" or ccn == "Object" or ccn == "SceneComponent" then break end
                    pcall(function()
                        cls:ForEachProperty(function(p)
                            local pn = try(function() return p:GetFName():ToString() end) or "?"
                            local val = tcSnapVal(try(function() return o[pn] end))
                            f:write(on .. "\t" .. ccn .. "." .. pn .. "\t" .. val:gsub("[\r\n\t]", " ") .. "\n")
                            nProp = nProp + 1
                        end)
                    end)
                    cls = try(function() return cls:GetSuperStruct() end)
                end
                local l = try(function() return o:K2_GetActorLocation() end)
                if l then f:write(on .. "\t(location)\t" .. tcSnapVal(l) .. "\n") end
            end
        end
    end
    f:close()
    return string.format("test: snap: %s -> %d objects, %d properties in %.0f ms -> plugins\\snap-%s.txt", tag, nObj, nProp, (os.clock() - t0) * 1000, tag)
end
function tcLadderNear(loc)
    local best, bd = nil, nil
    for _, o in ipairs(FindAllOf("LadderBase") or {}) do
        if valid(o) and not name(o):find("Default__", 1, true) then
            for _, part in ipairs({ "origin", "BindingAreaTop", "BindingAreaBottom" }) do
                local l
                if part == "origin" then l = try(function() return o:K2_GetActorLocation() end)
                else
                    local b = try(function() return o[part] end)
                    l = valid(b) and try(function() return b:K2_GetComponentLocation() end)
                end
                if l then
                    local d = tcDist(loc, l)
                    if not bd or d < bd then best, bd = o, d end
                end
            end
        end
    end
    return best, bd
end
local function tcNearest(cls, loc, filter)
    local best, bd = nil, nil
    for _, o in ipairs(FindAllOf(cls) or {}) do
        if valid(o) and (not filter or filter(o)) then
            local l = try(function() return o:K2_GetActorLocation() end)
            if l then
                local d = tcDist(loc, l)
                if not bd or d < bd then best, bd = o, d end
            end
        end
    end
    return best, bd
end
function uiDump(suffix)
    local rows, classes, order = {}, {}, {}
    for _, w in ipairs(FindAllOf("UserWidget") or {}) do
        if valid(w) then
            local cls = try(function() return w:GetClass() end)
            local cn = valid(cls) and try(function() return cls:GetFullName() end) or "?"
            local inv = try(function() return w:IsInViewport() end)
            local vis = try(function() return w:IsVisible() end)
            rows[#rows + 1] = string.format("%s\t%s\tviewport=%s\tvisible=%s", cn, name(w), tostring(inv), tostring(vis))
            if valid(cls) and cn:find("/Game/", 1, true) and not classes[cn] then
                local fns = {}
                pcall(function() cls:ForEachFunction(function(f) fns[#fns + 1] = name(f) end) end)
                classes[cn] = fns
                order[#order + 1] = cn
            end
        end
    end
    table.sort(rows)
    -- (11-30, subtitle study) every visible text with something in it, and the widget it belongs to
    local texts = {}
    for _, tb in ipairs(FindAllOf("TextBlock") or {}) do
        if #texts < 400 and valid(tb) and try(function() return tb:IsVisible() end) == true then
            local t = try(function() return tb:GetText():ToString() end) or ""
            if t ~= "" then
                local ow = try(function() return tb:GetOuter():GetOuter() end)
                texts[#texts + 1] = string.format("%s\t%s\t%s", valid(ow) and name(ow) or "-", name(tb), (t:gsub("[\r\n]+", " ")):sub(1, 90))
            end
        end
    end
    table.sort(texts)
    local f = io.open(WIN64 .. "\\plugins\\CoopProbe.uidump" .. (suffix or "") .. ".txt", "w")
    if f then
        f:write(table.concat(rows, "\n") .. "\n\n== visible texts\n" .. table.concat(texts, "\n") .. "\n\n")
        for _, cn in ipairs(order) do f:write("== " .. cn .. "\n  " .. table.concat(classes[cn], "\n  ") .. "\n") end
        f:close()
    end
    log("test: uidump: " .. #rows .. " widgets, " .. #texts .. " visible texts, " .. #order .. " game widget classes -> CoopProbe.uidump" .. (suffix or "") .. ".txt")
end
function testCommand(c)
    if c == "uidump" then uiDump(); return end
    if c == "t_mark" then jkMarkWant[#jkMarkWant + 1] = { from = "the test command t_mark" }; return end
    if c:find("^t_jank") then pcall(jkReport, c); return end
    local me, loc = tcMe()
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if c == "t_bar" then
        -- (12-10) the extra player bar with two players: shows the one other player above the guest bar (to check its place and look)
        pbForce = not pbForce
        log("test: extra player bar " .. (pbForce and "on (shows the other player above the guest bar)" or "off"))
        return
    end
    if c == "t_status" then
        local players, enemies, alive = 0, 0, 0
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(p) then players = players + 1 end end
        for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
            if valid(e) then enemies = enemies + 1; if try(function() return helper:IsDeath(e) end) ~= true then alive = alive + 1 end end
        end
        local hp = valid(me) and try(function() return helper:GetHealth(me) end)
        local m, md = loc and tcNearest("CheckPointBase", loc) or nil, nil
        if loc and m then md = tcDist(loc, try(function() return m:K2_GetActorLocation() end) or loc) end
        log(string.format("test: status: %s at %s, health %s, %d player character(s), %d enemies (%d alive), nearest Mistle %s %s m",
            valid(me) and name(me) or "no character", loc and string.format("%.0f,%.0f,%.0f", loc.X, loc.Y, loc.Z) or "?", tostring(hp),
            players, enemies, alive, m and name(m) or "-", md and string.format("%.1f", md / 100) or "?"))
    elseif c == "t_rest" then
        if not loc then log("test: rest: no character"); return end
        local m, d = tcNearest("CheckPointBase", loc)
        if not m or d > 600 then log("test: rest: no Mistle within 6 m (" .. (d and string.format("%.0f m", d / 100) or "none") .. ")"); return end
        local ok, e = pcall(function() m:ProcessInputButtonEvent(0, me, true) end)
        log("test: rest: decide at " .. name(m) .. string.format(" (%.1f m) -> ", d / 100) .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 120))))
    elseif c:find("^t_kill") then
        local n = tonumber(c:match("^t_kill%s+(%d+)")) or 1
        if not loc then log("test: kill: no character"); return end
        local list = {}
        for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
            if valid(e) and try(function() return helper:IsDeath(e) end) ~= true then
                local l = try(function() return e:K2_GetActorLocation() end)
                if l then list[#list + 1] = { e = e, d = tcDist(loc, l) } end
            end
        end
        table.sort(list, function(a, b) return a.d < b.d end)
        local done = {}
        for i = 1, math.min(n, #list) do
            local e = list[i].e
            local ok = pcall(function() helper:RequestTryExecuteDeath(me, e, 0, false, true) end)
            done[#done + 1] = name(e) .. string.format(" %.0f m", list[i].d / 100) .. (ok and "" or " (ERROR)")
        end
        log("test: kill: " .. #done .. " of " .. #list .. " living enemies: " .. table.concat(done, ", "))
    elseif c:find("^t_tp") then
        local fid, pid = c:match("^t_tp%s+(%d+)%s+(%d+)")
        fid, pid = tonumber(fid), tonumber(pid)
        if not fid then log("test: tp: usage t_tp <fid> <pid>"); return end
        local comp = FindFirstOf("BP_CheckpointUIComponent_C")
        local ok, e = pcall(function() comp:RequestPlayerSpawnToCheckPoint(fid, pid) end)
        log("test: tp: FieldID " .. fid .. ", PointIndex " .. pid .. " -> " .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 120))))
    elseif c == "t_census" then
        mcAt = -1000
        pcall(mapCensusTick)
        log("test: census done")
    elseif c:find("^t_give ") then
        local asset, n = c:match("^t_give%s+(%S+)%s*(%d*)")
        n = tonumber(n) or 1
        local path = asset
        if not path:find("/", 1, true) then path = "/Game/Items/Category/BloodCrystal/" .. path end
        if not path:find(".", 1, true) then path = path .. "." .. path:match("([^/]+)$") end
        local art = StaticFindObject(path)
        if not valid(art) then pcall(function() art = LoadAsset(path) end) end
        local me = tcMe()
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if not (valid(art) and valid(me) and valid(helper)) then
            log("test: t_give " .. path .. " -> not possible (item " .. tostring(valid(art)) .. ", our character " .. tostring(valid(me)) .. ", helper " .. tostring(valid(helper)) .. ")")
        else
            local before = try(function() return helper:GetItemCount(me, art) end)
            local ok, e = pcall(function() helper:GetItemOrWeaponOrJinkaku(me, art, n, 0, 0) end)
            local after = try(function() return helper:GetItemCount(me, art) end)
            log("test: t_give " .. path .. " x" .. n .. " -> " .. (ok and "given" or ("ERROR " .. tostring(e):sub(1, 120))) .. " (count " .. tostring(before) .. " -> " .. tostring(after) .. ")")
        end
    elseif c:find("^t_exec ") then
        -- (12-10) a console command on our PC (its output, if any, goes to the engine log CodeVein.log)
        local cmd = c:match("^t_exec%s+(.+)$")
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local pcx = localPC()
        local ok = cmd and valid(ksl) and valid(pcx) and pcall(function() ksl:ExecuteConsoleCommand(pcx, cmd, pcx) end)
        log("test: console command '" .. tostring(cmd) .. "' -> " .. tostring(ok))
    -- (12-26, owner: "go ahead with the scripted in-game tests") commands for tools/scenario.ps1; every result line starts with "test:"
    -- and the ones a script checks carry PASS / FAIL
    elseif c:find("^t_goto ") then
        -- host: our character next to the nearest object of a class (e.g. t_goto SlidingLadderBase), 1.5 m in front of it
        local cls = c:match("^t_goto%s+(%S+)")
        if not loc then log("test: goto: no character"); return end
        local o, d = tcNearest(cls, loc, function(x) return not name(x):find("Default__", 1, true) end)
        local ol = valid(o) and try(function() return o:K2_GetActorLocation() end)
        if not ol then log("test: goto: no " .. tostring(cls)); return end
        local ok, now = tcTeleportNear(me, ol)
        log(string.format("test: goto: %s (%.0f m away) -> %s, we stand at %s", name(o), d / 100, ok and "PASS" or "FAIL",
            now and string.format("%.0f,%.0f,%.0f", now.X, now.Y, now.Z) or "?"))
    elseif c:find("^t_gotoxy ") then
        -- host: our character to a spot another PC reported (t_itemloc), 1.5 m off it
        local x, y, z = c:match("^t_gotoxy%s+(%-?[%d.]+)%s+(%-?[%d.]+)%s+(%-?[%d.]+)")
        x, y, z = tonumber(x), tonumber(y), tonumber(z)
        if not (x and valid(me)) then log("test: gotoxy: FAIL usage t_gotoxy x y z (or no character)"); return end
        local ok, now = tcTeleportNear(me, { X = x, Y = y, Z = z })
        log(string.format("test: gotoxy: %.0f,%.0f,%.0f -> %s, we stand at %s", x, y, z, ok and "PASS" or "FAIL",
            now and string.format("%.0f,%.0f,%.0f", now.X, now.Y, now.Z) or "?"))
    elseif c:find("^t_snap") then
        -- t_snap <tag> <Class[,Class...]> [max objects]: every reflected property of every live object of those classes (up the class
        -- chain to Actor / ActorComponent / Object) into plugins\snap-<tag>.txt, one "object<TAB>Class.property<TAB>value" line each;
        -- tools/snapdiff.py compares two snapshots (owner 12-26: "state differential analysis")
        local tag, cls, mx = c:match("^t_snap%s+([%w_%-]+)%s+([%w_,]+)%s*(%d*)")
        if not tag then log("test: snap: FAIL usage t_snap <tag> <Class[,Class...]> [max objects]"); return end
        log(tcSnap(tag, cls, tonumber(mx) or 60))
    elseif c:find("^t_walkin") then
        -- t_walkin [seconds, 30]: our own character walks into the boss arena through the game's own movement (APawn AddMovementInput
        -- toward the arena actor, every 50 ms on the game thread, tcWalkTick: the movement component climbs steps and replicates like a
        -- walk; no key or mouse input of any kind, and no forcing past a move block the game sets). The game counts a player as entered
        -- only when he walks through the wall (EBossAreaState All = 2 needs everyone; a teleport past it does not count). Each PC walks
        -- its own character. A guest's own wall blocks him until the host's character is inside the arena (12-26: profile
        -- GEZ_BossWallAfter on the guest's game while the host's is open; BossWallBase:OnActorHit lets him through after that, 12-09
        -- study), so a blocked walk keeps walking into it until the time is up, as a player following the host would. Done once our
        -- character has been inside the arena's AreaActivate volume for 1.5 s, or within 4 m of the arena actor
        if not loc then log("test: walkin: no character"); return end
        local secs = tonumber(c:match("^t_walkin%s+(%d+)")) or 30
        local area = tcNearest("BossAreaBase", loc, function(x) return not name(x):find("Default__", 1, true) end)
        local al = valid(area) and try(function() return area:K2_GetActorLocation() end)
        if not al then log("test: walkin: FAIL no arena here"); return end
        tcWalk = { pn = name(me), area = area, al = al, t0 = os.clock(), secs = secs, chk = os.clock(), last = loc, stuck = 0, an = name(area) }
        log(string.format("test: walkin: %s walks into %s (%.0f m, at most %d s)", name(me), name(area), tcDist(loc, al) / 100, secs))
    elseif c:find("^t_putguest") then
        -- host: the other players' characters onto a spot (the host's game decides where characters stand: a guest's own teleport is
        -- taken back), each 0.5 m apart, 0.6 m above it
        local x, y, z = c:match("^t_putguest%s+(%-?[%d.]+)%s+(%-?[%d.]+)%s+(%-?[%d.]+)")
        x, y, z = tonumber(x), tonumber(y), tonumber(z)
        if not x then log("test: putguest: FAIL usage t_putguest x y z"); return end
        local n, okn = 0, 0
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and p ~= me and not name(p):find("Default__", 1, true) and valid(try(function() return p.Controller end)) then
                n = n + 1
                -- K2_TeleportTo refuses a spot where the capsule would stick in something: a small ring of spots at three heights
                -- first, then the plain move without that check (K2_SetActorLocation, no sweep, teleport)
                local how, d = "refused", 99999
                for _, dz in ipairs({ 90, 130, 180 }) do
                    for k = 0, 8 do
                        local a, rr = math.rad(k * 45), (k == 0 and 0 or 60) + (n - 1) * 50
                        local spot = { X = x + math.cos(a) * rr, Y = y + math.sin(a) * rr, Z = z + dz }
                        local okt, r = pcall(function() return p:K2_TeleportTo(spot, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                        local nl = okt and r == true and try(function() return p:K2_GetActorLocation() end)
                        if nl then d = math.sqrt((nl.X - x) ^ 2 + (nl.Y - y) ^ 2) end
                        if nl and d < 120 then how = "teleport"; break end
                    end
                    if how ~= "refused" then break end
                end
                if how == "refused" then
                    pcall(function() p:K2_SetActorLocation({ X = x, Y = y, Z = z + 100 }, false, {}, true) end)
                    local nl = try(function() return p:K2_GetActorLocation() end)
                    d = nl and math.sqrt((nl.X - x) ^ 2 + (nl.Y - y) ^ 2) or 99999
                    how = "set location"
                end
                if d < 120 then okn = okn + 1 end
                log(string.format("test: putguest: %s -> %s, now %.1f m from the spot", name(p), how, d / 100))
            end
        end
        log(string.format("test: putguest: %d of %d placed -> %s", okn, n, (n > 0 and okn == n) and "PASS" or "FAIL"))
    elseif c == "t_itemloc" then
        -- where the nearest visible item orb of our world lies (for the host's t_gotoxy)
        if not loc then log("test: itemloc: no character"); return end
        local it, d = tcNearest("FieldTriggerItemBase", loc, function(x)
            return name(x):find("FieldTriggerItem", 1, true) ~= nil and try(function() return x.bHidden end) == false
                and try(function() return x.State end) ~= 0 and valid(try(function() return x.ItemArticle end))
        end)
        local il = valid(it) and try(function() return it:K2_GetActorLocation() end)
        if not il then log("test: itemloc: none"); return end
        log(string.format("test: itemloc: %.0f %.0f %.0f %s (%.0f m)", il.X, il.Y, il.Z, name(it), d / 100))
    elseif c == "t_item" then
        -- the nearest item orb we see (visible, active) within 25 m: the game's own "may we press it" answer, then the press; the item's
        -- count in our inventory is checked 3 s later
        if not loc then log("test: item: no character"); return end
        local it, d = tcNearest("FieldTriggerItemBase", loc, function(x)
            return name(x):find("FieldTriggerItem", 1, true) ~= nil and try(function() return x.bHidden end) == false
                and try(function() return x.State end) ~= 0 and valid(try(function() return x.ItemArticle end))
        end)
        if not it or d > 2500 then log("test: item: FAIL no visible item orb within 25 m (" .. (d and string.format("%.0f m", d / 100) or "none") .. ")"); return end
        -- first onto the orb itself (the game's own overlap makes it our character's current trigger; calling UpdateCurrentTrigger
        -- from here crashed the guest 12-26 21:31), the press 1.5 s later in tcDelayedChecks
        local il = try(function() return it:K2_GetActorLocation() end)
        local moved = math.sqrt((loc.X - il.X) ^ 2 + (loc.Y - il.Y) ^ 2) < 150
        for _, dz in ipairs(moved and {} or { 60, 120, 200 }) do
            local okt, r = pcall(function() return me:K2_TeleportTo({ X = il.X, Y = il.Y, Z = il.Z + dz }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
            local nl = okt and r == true and try(function() return me:K2_GetActorLocation() end)
            if nl and math.sqrt((nl.X - il.X) ^ 2 + (nl.Y - il.Y) ^ 2) < 150 then moved = true; break end
        end
        log(string.format("test: item: moving onto %s (%.1f m away): %s", name(it), d / 100, moved and "on it" or "could not, pressing from here"))
        tcItemCheck = { press = os.clock() + 1.5, it = it, d = d, n = name(it) }
    elseif c:find("^t_ladderloc") then
        -- where the nearest ladder's top or bottom binding area is (the box a player stands in to use it), for t_putguest
        local which = c:match("^t_ladderloc%s+(%a+)") or "bottom"
        if not loc then log("test: ladderloc: no character"); return end
        local ld = tcNearest("LadderBase", loc, function(x) return not name(x):find("Default__", 1, true) end)
        local box = valid(ld) and try(function() return which == "top" and ld.BindingAreaTop or ld.BindingAreaBottom end)
        local bl = valid(box) and try(function() return box:K2_GetComponentLocation() end)
        if not bl then log("test: ladderloc: none"); return end
        log(string.format("test: ladderloc: %.0f %.0f %.0f %s %s (state %s)", bl.X, bl.Y, bl.Z, name(ld), which, tostring(try(function() return ld.SlidingLadderState end))))
    elseif c == "t_ladder top" then
        -- host: onto the nearest ladder's top binding area (a sliding ladder is kicked down from up there), the press 1.5 s later
        if not loc then log("test: ladder: no character"); return end
        local ld = tcNearest("LadderBase", loc, function(x) return not name(x):find("Default__", 1, true) end)
        local box = valid(ld) and try(function() return ld.BindingAreaTop end)
        local bl = valid(box) and try(function() return box:K2_GetComponentLocation() end)
        if not bl then log("test: ladder: FAIL no ladder top here"); return end
        local okt, r = pcall(function() return me:K2_TeleportTo({ X = bl.X, Y = bl.Y, Z = bl.Z + 20 }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
        if not (okt and r == true) then pcall(function() me:K2_SetActorLocation({ X = bl.X, Y = bl.Y, Z = bl.Z + 60 }, false, {}, true) end) end
        local nl = try(function() return me:K2_GetActorLocation() end)
        local ext = try(function() return box.BoxExtent end)
        log(string.format("test: ladder top: %s -> we stand %.1f m from its top binding area (box half size %s)", name(ld), nl and tcDist(nl, bl) / 100 or -1,
            ext and string.format("%.0f x %.0f x %.0f cm", ext.X, ext.Y, ext.Z) or "?"))
        tcLadderAt = os.clock() + 1.5
    elseif c == "t_ladder" then
        -- the nearest ladder within 8 m: the game's own "may we press it" answer, then the press (three ways, tcPressTick)
        if not loc then log("test: ladder: no character"); return end
        local ld, d = tcLadderNear(loc)
        if not ld or d > 800 then log("test: ladder: FAIL no ladder within 8 m (" .. (d and string.format("%.0f m", d / 100) or "none") .. ")"); return end
        local btn = try(function() return ld:IsActionButtonActive(me) end)
        local st = try(function() return ld.SlidingLadderState end)
        log(string.format("test: ladder: %s (%.1f m, state %s): button %s -> %s; pressing", name(ld), d / 100, tostring(st), tostring(btn),
            btn == true and "PASS" or "FAIL"))
        local z0 = loc.Z
        local mm0 = try(function() return me.CharacterMovement.MovementMode end)
        tcPressStart(ld, "ladder", name(ld), btn, function()
            local s2 = try(function() return ld.SlidingLadderState end)
            if s2 ~= st then return "ladder state " .. tostring(st) .. " -> " .. tostring(s2) end
            local l2 = valid(me) and try(function() return me:K2_GetActorLocation() end)
            if l2 and math.abs(l2.Z - z0) > 100 then return string.format("we moved %.0f cm up/down", l2.Z - z0) end
            local mm = valid(me) and try(function() return me.CharacterMovement.MovementMode end)
            if mm ~= mm0 then return "our movement mode " .. tostring(mm0) .. " -> " .. tostring(mm) .. " (on the ladder)" end
            return nil
        end)
    elseif c == "t_wipe" then
        -- host: every player character dies through the game's own death path (a full wipe), ours last
        local list, mine = {}, nil
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and not name(p):find("Default__", 1, true) and try(function() return helper:IsDeath(p) end) ~= true then
                if p == me or (valid(me) and name(p) == name(me)) then mine = p else list[#list + 1] = p end
            end
        end
        if mine then list[#list + 1] = mine end
        local done = {}
        for _, p in ipairs(list) do
            local ok = pcall(function() helper:RequestTryExecuteDeath(p, p, 0, false, true) end)
            done[#done + 1] = name(p) .. (ok and "" or " (ERROR)")
        end
        log("test: wipe: " .. #done .. " player character(s) sent to their death: " .. table.concat(done, ", ") ..
            " | boss area state " .. tostring(try(function() return appGS().BossAreaState end)))
    elseif c == "t_state" then
        -- one line a script can check: role, boss area state, our character, every player's health
        local hp = {}
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and not name(p):find("Default__", 1, true) then
                hp[#hp + 1] = name(p) .. "=" .. tostring(try(function() return math.floor(helper:GetHealth(p)) end)) ..
                    (try(function() return helper:IsDeath(p) end) == true and "(dead)" or "")
            end
        end
        local gs = appGS()
        log(string.format("test: state: role %s, boss %s, us %s at %s, players %s", tostring(valid(gs) and try(function() return gs.Role end)),
            tostring(valid(gs) and try(function() return gs.BossAreaState end)), valid(me) and name(me) or "none",
            loc and string.format("%.0f,%.0f,%.0f", loc.X, loc.Y, loc.Z) or "?", table.concat(hp, " ")))
    elseif c:find("^t_call ") then
        local cls, fn = c:match("^t_call%s+(%S+)%s+(%S+)")
        local o = cls and FindFirstOf(cls)
        if not valid(o) then log("test: call: no " .. tostring(cls)); return end
        local ok, r = pcall(function() return o[fn](o) end)
        log("test: call " .. cls .. ":" .. fn .. " on " .. name(o) .. " -> " .. (ok and ("ok " .. tostring(r)) or ("ERROR " .. tostring(r):sub(1, 160))))
    else
        log("test: unknown command " .. c)
    end
end
tcItemCheck, tcLadderCheck = nil, nil
function tcDelayedChecks()
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local me = try(function() return localPC().Pawn end)
    local r = tcItemCheck
    if r and r.press and os.clock() >= r.press then
        r.press = nil
        tcItemCheck = nil
        local it = r.it
        if not (valid(it) and valid(me)) then log("test: item: FAIL the orb or our character is gone before the press"); return end
        local art = try(function() return it.ItemArticle end)
        local btn = try(function() return it:IsActionButtonActive(me) end)
        local before = try(function() return helper:GetItemCount(me, art) end)
        local st0 = try(function() return it.State end)
        log(string.format("test: item: %s (%s): button %s, count before %s, orb state %s -> pressing", r.n, name(art), tostring(btn),
            tostring(before), tostring(st0)))
        tcPressStart(it, "item", r.n, btn, function()
            local after = valid(me) and try(function() return helper:GetItemCount(me, art) end)
            if type(after) == "number" and type(before) == "number" and after > before then return "count " .. before .. " -> " .. after end
            if not valid(it) then return "the orb is gone" end
            local st = try(function() return it.State end)
            if st ~= st0 then return "orb state " .. tostring(st0) .. " -> " .. tostring(st) .. ", count " .. tostring(after) end
            return nil
        end)
    end
    if tcLadderAt and os.clock() >= tcLadderAt then tcLadderAt = nil; testCommand("t_ladder") end
    tcPressTick(me)
end
-- The test press, in three ways one after another until one has an effect: (1) our character's FieldTriggerAction component
-- (OnInputActionButton press/release: the way a real button press goes, it needs the game's own overlap to have made the object
-- our current trigger), (2) the object's ProcessInputButtonEvent (PressDecide/ReleaseDecide) directly, (3) the same with
-- EFieldTriggerInputType Force (4). The result line says which way had the effect, so a PASS through (2) or (3) is no proof that a
-- player's press works, only that the object does its job for us once pressed.
tcPress = nil
function tcPressStart(obj, what, n, btn, effect)
    tcPress = { obj = obj, what = what, n = n, btn = btn, effect = effect, way = 0, at = 0 }
end
TC_WAYS = { "component press", "direct call", "Force input" }
function tcPressTick(me)
    local p = tcPress
    if not p then return end
    local now = os.clock()
    if now < p.at then return end
    if p.way > 0 and p.rel then
        p.rel = nil
        local fta = valid(me) and try(function() return me.FieldTriggerAction end)
        if p.way == 1 and valid(fta) then pcall(function() fta:OnInputActionButton(1) end)
        elseif p.way == 2 and valid(p.obj) then pcall(function() p.obj:ProcessInputButtonEvent(1, me, false) end) end
        p.at = now + 2.3
        return
    end
    if p.way > 0 then
        local eff = p.effect()
        if eff then
            tcPress = nil
            log(string.format("test: %s result: %s: %s after the %s, button was %s -> %s", p.what, p.n, eff, TC_WAYS[p.way], tostring(p.btn),
                (p.btn == true and p.way == 1) and "PASS" or (p.way == 1 and "PASS (the game said no to the button, the press still worked)")
                or ("FAIL (only the " .. TC_WAYS[p.way] .. " had an effect, the component press did not)")))
            return
        end
        if p.way >= #TC_WAYS then
            tcPress = nil
            log(string.format("test: %s result: %s: no effect after any of the three ways, button was %s -> FAIL", p.what, p.n, tostring(p.btn)))
            return
        end
    end
    p.way = p.way + 1
    if not (valid(p.obj) and valid(me)) then tcPress = nil; log("test: " .. p.what .. " result: " .. p.n .. ": gone before the press -> FAIL"); return end
    local ok
    if p.way == 1 then
        local fta = try(function() return me.FieldTriggerAction end)
        ok = valid(fta) and pcall(function() fta:OnInputActionButton(0) end)
    elseif p.way == 2 then
        ok = pcall(function() p.obj:ProcessInputButtonEvent(0, me, false) end)
    else
        ok = pcall(function() p.obj:ProcessInputButtonEvent(4, me, false) end)
    end
    log("test: " .. p.what .. " press: " .. TC_WAYS[p.way] .. " " .. (ok and "sent" or "ERROR"))
    p.rel = p.way < 3 or nil
    p.at = now + (p.rel and 0.2 or 2.5)
end
-- Auto continue (auto_continue=1, both PCs; owner 2026-11-22: "put on a few hooks to see what exactly happens on boot up and when i
-- press on continue. then we can work on calling only the continue function from the getgo"). The boot trace of 11-22 22:19: the logo
-- screen (BP_TitleCreditUIComponent) closes itself after ~6 s; Press Any Key resets the network mode and asks for the EULA; Online
-- calls TitleMenuUIComponent:SetSelectedAppNetworkMode(Online = 0) + RequestAppNetworkModeDecision; the title menu checks the save
-- infos; Continue calls the component's own Blueprint function RequestContinue -> ContinueGame -> AppSaveManager:Load(0) -> loading.
-- At the first boot this runs the same calls without the screens: the logo screen is closed through its own Close(false, true) as
-- soon as it is up; once the title menu component exists, Online is chosen and decided; when the game says Continue is possible
-- (IsEnableContinue), RequestContinue is called once. If Continue is not possible 10 s after the network decision, the decision is
-- made once more (in case a title screen reset it). Off for this run once our character is in the world, or after 90 s; every step
-- is logged ("auto continue:").
acState, acT0, acAt, acNetAt, acNetTries, acCreditDone = "boot", nil, -1000, nil, 0, false
local function acLog(s) log("auto continue: " .. s) end
function autoContinueTick()
    if acState == "done" or not iniHas("auto_continue=1") then return end
    local now = os.clock()
    acT0 = acT0 or now
    local apc = localPC()
    local ame = valid(apc) and try(function() return apc.Pawn end) or nil
    if valid(ame) and name(ame):find("BP_Player_C", 1, true) then
        acLog(string.format("in the world %.1f s after the start -> off for this run", now - acT0))
        acState = "done"
        return
    end
    if now - acT0 > 90 then acLog("not in the world after 90 s (state " .. acState .. ") -> off"); acState = "done"; return end
    if now - acAt < 0.5 then return end
    acAt = now
    if not acCreditDone then
        local cr = FindFirstOf("BP_TitleCreditUIComponent_C") or FindFirstOf("TitleCreditUIComponent")
        if valid(cr) then
            acCreditDone = true
            local ok, e = pcall(function() cr:Close(false, true) end)
            acLog("logo screen " .. name(cr) .. " closed -> " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 100))))
        end
    end
    local tm = FindFirstOf("BP_TitleMenuUIComponent_C") or FindFirstOf("TitleMenuUIComponent")
    if not valid(tm) then return end
    if acState == "boot" or (acState == "net" and acNetAt and now - acNetAt > 10 and acNetTries < 2) then
        local ok1, e1 = pcall(function() tm:SetSelectedAppNetworkMode(0) end)
        local ok2, e2 = pcall(function() tm:RequestAppNetworkModeDecision() end)
        acNetAt, acNetTries, acState = now, acNetTries + 1, "net"
        acLog("Online chosen on " .. name(tm) .. " (SetSelectedAppNetworkMode " .. (ok1 and "ok" or tostring(e1):sub(1, 60)) ..
            ", RequestAppNetworkModeDecision " .. (ok2 and "ok" or tostring(e2):sub(1, 60)) .. ", try " .. acNetTries .. ")")
        return
    end
    if acState == "net" then
        local can = try(function() return tm:IsEnableContinue() end)
        if can == true then
            local ok, e = pcall(function() tm:RequestContinue() end)
            acState = "continue"
            acLog(string.format("Continue possible %.1f s after the start -> RequestContinue %s", now - acT0, ok and "called" or ("ERROR " .. tostring(e):sub(1, 100))))
        end
    end
end
-- Item mirror (item_mirror=1, both PCs; owner 2026-11-24 after the map icons: items on the ground "not mirrored/working yet"). The 11-24
-- item census: host and guest have the same field items (AFieldTriggerItemBase), none taken (bGetItem false) on either side, but on the
-- host they are shown (bHidden false, 24 of 25) and on the guest all hidden: the item's own SetVisibility(true) runs on the host only.
-- The host sends the keys (<level world>:<actor>) of its shown, untaken items to the guests (ClientMessage "CoopItemShow:k;k;...", new
-- ones only, everything again for a new guest) and the keys of items that stopped being shown or were taken ("CoopItemHide:..."); the
-- guest calls the item's own SetVisibility(true/false) on his copy. With boot_trace=1 on his PC, coming within 3 m of a field item
-- re-arms the native trace (CoopNative "tracereset"), so what his game calls when he tries to pick it up gets logged.
imSent, imHostAt, imGuestKey, imLines = {}, -1000, nil, 0
imShow, imHide, imGuestAt, imNearKey = {}, {}, -1000, nil
function itemMirrorHostTick()
    if not iniHas("item_mirror=1") then return end
    local now = os.clock()
    if now - imHostAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil then return end
    imHostAt = now
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return end
    local guests = voteGuests()
    if #guests == 0 then imSent, imGuestKey = {}, nil; return end
    local gk = {}
    for _, c in ipairs(guests) do gk[#gk + 1] = tostring(try(function() return c:GetAddress() end)) end
    gk = table.concat(gk, ",")
    if gk ~= imGuestKey then imSent, imGuestKey = {}, gk end
    local shown, new, gone = {}, {}, {}
    for _, it in ipairs(FindAllOf("FieldTriggerItemBase") or {}) do
        if valid(it) and try(function() return it.bHidden end) == false and try(function() return it.bGetItem end) ~= true then
            local k = mmKey(it)
            shown[k] = true
            if not imSent[k] then new[#new + 1] = k end
        end
    end
    for k in pairs(imSent) do if not shown[k] then gone[#gone + 1] = k; imSent[k] = nil end end
    local function send(tag, list)
        local chunk, len = {}, 0
        for _, k in ipairs(list) do
            if len + #k > 900 then voteSendAll(tag .. table.concat(chunk, ";")); chunk, len = {}, 0 end
            chunk[#chunk + 1] = k
            len = len + #k + 1
        end
        if #chunk > 0 then voteSendAll(tag .. table.concat(chunk, ";")) end
    end
    for _, k in ipairs(new) do imSent[k] = true end
    if #new > 0 then send("CoopItemShow:", new) end
    if #gone > 0 then send("CoopItemHide:", gone) end
    if (#new > 0 or #gone > 0) and imLines < 80 then
        imLines = imLines + 1
        log("item mirror: " .. #new .. " item(s) shown and " .. #gone .. " gone on our side -> told " .. #guests .. " guest(s)")
    end
end
function itemMirrorReceive(text, show)
    local n = 0
    for k in text:gmatch("[^;]+") do
        if show then imShow[k], imHide[k] = true, nil else imShow[k], imHide[k] = nil, true end
        n = n + 1
    end
    if imLines < 80 then imLines = imLines + 1; log("item mirror: the host " .. (show and "shows " or "no longer shows ") .. n .. " item(s)") end
end
function itemMirrorGuestTick()
    if not iniHas("item_mirror=1") then return end
    local now = os.clock()
    if now - imGuestAt < 1 then return end
    if not streamSettled(now) or tpfOnAt ~= nil then return end
    imGuestAt = now
    local gs = appGS()
    if valid(gs) and try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local ml = valid(me) and try(function() return me:K2_GetActorLocation() end) or nil
    local on, off, near, nearD = 0, 0, nil, nil
    for _, it in ipairs(FindAllOf("FieldTriggerItemBase") or {}) do
        if valid(it) then
            local k = mmKey(it)
            local hid = try(function() return it.bHidden end)
            if imShow[k] and hid == true then
                if pcall(function() it:SetVisibility(true) end) then on = on + 1 end
            elseif imHide[k] and hid == false then
                if pcall(function() it:SetVisibility(false) end) then off = off + 1 end
            end
            if ml and hid == false then
                local l = try(function() return it:K2_GetActorLocation() end)
                if l then
                    local d = math.sqrt((ml.X - l.X) ^ 2 + (ml.Y - l.Y) ^ 2 + (ml.Z - l.Z) ^ 2)
                    if d < 300 and (not nearD or d < nearD) then near, nearD = k, d end
                end
            end
        end
    end
    if (on > 0 or off > 0) and imLines < 80 then
        imLines = imLines + 1
        log("item mirror: SetVisibility " .. on .. " on, " .. off .. " off, like on the host")
    end
    if near ~= imNearKey then
        imNearKey = near
        if near and iniHas("boot_trace=1") then
            tgCmd("tracereset")
            log(string.format("item mirror: we are %.1f m from %s -> native trace re-armed for the pickup", nearD / 100, near))
        end
    end
end
-- Story-gated items (2026-11-24, owner: "cyllene already had the eous vestige dropped on her feet at the guest side (it wasnt supposed
-- to be there until after the boss fight)"): BP_FieldTriggerItemKetsuei_88 (vestige DA_Item_BloodCrystal_BrokenNormal_88) is a level item
-- the HOST's game keeps hidden until its story allows it; the guest's per-player copies only asked "picked up in his save?" and copied
-- it. The world and its story are the host's: the host keeps a set of the level items it holds hidden although its save has not picked
-- them up (added when seen so, removed when seen shown or picked up; kept while unloaded, so streaming never lets one through) and
-- sends it whole ("CoopItemGate:k;k;...") when it changes, for a new guest and every 20 s. The guest copies none of them (an existing
-- copy is removed), makes no copies before the first list, and copies a newly loaded item only after 4 s, so the host can report it.
igSet, igSent, igGuestKey, igAt, igSentAt, igLines = {}, nil, nil, -1000, -1000, 0
igGated, igGatedN, igGatedSeen = {}, 0, false
function itemGateHostTick()
    if not iniHas("item_own=1") then return end
    local now = os.clock()
    if now - igAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil then return end
    igAt = now
    local gs = appGS()
    if not (valid(gs) and try(function() return gs.Role end) == 3) then return end
    local guests = voteGuests()
    if #guests == 0 then igSent, igGuestKey = nil, nil; return end
    local gk = {}
    for _, c in ipairs(guests) do gk[#gk + 1] = tostring(try(function() return c:GetAddress() end)) end
    gk = table.concat(gk, ",")
    for _, it in ipairs(FindAllOf("FieldTriggerItemBase") or {}) do
        if valid(it) and isPickup(it) then
            local k = mmKey(it)
            local hs = try(function() return it.HoldState end)
            local fname = try(function() return it.HoldStateFlagName:ToString() end) or "State"
            local bv = valid(hs) and try(function() return hs:GetBooldata(fname) end)
            local iv = valid(hs) and try(function() return hs:GetInt32data(fname) end)
            local picked = bv == true or (type(iv) == "number" and iv ~= 0) or try(function() return it.bGetItem end) == true
            local hidden = try(function() return it.bHidden end)
            if hidden == true and not picked then igSet[k] = true
            elseif hidden == false or picked then igSet[k] = nil end
        end
    end
    local list = {}
    for k in pairs(igSet) do list[#list + 1] = k end
    table.sort(list)
    local msg = table.concat(list, ";")
    if msg == igSent and gk == igGuestKey and now - igSentAt < 20 then return end
    local changed = msg ~= igSent or gk ~= igGuestKey
    igSent, igGuestKey, igSentAt = msg, gk, now
    voteSendAll("CoopItemGate:" .. msg)
    if changed and igLines < 60 then igLines = igLines + 1; log("item gate: " .. #list .. " level item(s) held back by our story sent to " .. #guests .. " guest(s)" .. (#list > 0 and (" (" .. list[1] .. (#list > 1 and " ..." or "") .. ")") or "")) end
end
function itemGateReceive(text)
    local first = not igGatedSeen
    igGatedSeen = true
    local g, n = {}, 0
    for k in text:gmatch("[^;]+") do g[k] = true; n = n + 1 end
    local changed = n ~= igGatedN
    if not changed then for k in pairs(g) do if not igGated[k] then changed = true; break end end end
    igGated, igGatedN = g, n
    if (first or changed) and igLines < 60 then igLines = igLines + 1; log("item gate: the host holds back " .. n .. " level item(s) for its story" .. (n > 0 and (" (" .. (text:match("^[^;]+") or "") .. (n > 1 and " ..." or "") .. ")") or "")) end
end
ioSeenAt = {}
-- (11-29 14:00) what is a level item for item_own: a field trigger that CARRIES an item (ItemArticle set), the game's own definition.
-- Seats, message boards and story boards (BP_FieldTriggerMessage_C, BP_NextGoalItem_C) share the item base class
-- (BP_FieldTriggerItemBase_C) but carry no item: item_own hid the guest's level seats and spawned class-default copies without their
-- seat camera links (radius 200 / scale 1 instead of the level's 20 / 0.5); his presses bound him to a copy, the sit never ran and every
-- other action stayed locked (hb5 11:16:05 "own copies: 30 spawned, level items hidden: 19"; seat triggers 21 -> 40; worked on 11-09,
-- before item_own). Leftover: the dropped haze (LostExp) is never an item copy.
ioSkipLogged = {}
function isPickup(it)
    if name(it):find("LostExp", 1, true) then return false end
    if valid(try(function() return it.ItemArticle end)) then return true end
    local cn = try(function() return name(it:GetClass()) end) or "?"
    if not ioSkipLogged[cn] then
        ioSkipLogged[cn] = true
        log("items (own save): " .. cn .. " carries no item (seat, message or story board) -> left to the game, never copied or hidden")
    end
    return false
end
-- Items per player (item_own=1, guest; owner 2026-11-24: "ideally it works similar to the chests, where if the item has already been
-- picked up in singleplayer, it doesnt show on his end. if i pick up an item, it should still be visible on his end"; then "can't we use
-- the same function [as for enemy drops]?" -> "lets take the button override out and build the new approach").
-- Findings 11-24: the level items exist on both PCs, but they belong to the host's game: on the guest they stay hidden, inactive and their
-- button check ends in "is this the server" (greyed prompt). Enemy drops work for him because each game spawns its OWN drop
-- (DropItemComponent:SpawnFieldTriggerItem). So for every level item that his own save has not picked up (HoldState bool/int under its
-- HoldStateFlagName, or bGetItem), his game spawns its own drop-style copy of the same class at the same spot (GameplayStatics:
-- BeginDeferredActorSpawnFromClass + FinishSpawningActor, with the item, count, grind and degeneration of the level item, SetDropItem(true)
-- before it starts), shows and activates it, and keeps the level item hidden and inactive. When his copy is gone while its level item is
-- still there (he picked it up), the level item is marked as picked up in his own save (HoldState bool true, persistent, + the save
-- event), so it stays gone in his world. A copy whose level item unloaded is destroyed. Copies are tracked by address and matched
-- against a fresh object list each pass (never a kept object reference). Only after his world has settled; every 2 s; logged.
ioAt, ioLines, ioLast, ioCopies, ioByKey = -1000, 0, nil, {}, {}
ioWorld, ioNear, ioOwnerPawn = nil, {}, nil
local function ioLog(s) if ioLines < 120 then ioLines = ioLines + 1; log("items (own save): " .. s) end end
function itemOwnTick()
    if not iniHas("item_own=1") then return end
    local now = os.clock()
    if now - ioAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil or not worldSettledAfterTravel(now) then return end
    ioAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    if not igGatedSeen then return end   -- no copies before the host's list of story-gated items
    -- (12-10, first 3-player session) the guest's game moved from one session into another on the same map: its copies went with the old
    -- world, the new world's level items had the same keys, and all 27 counted as "picked up by us" -> marked picked up in his save without
    -- a pickup. A new world (game state) starts the bookkeeping from scratch.
    local gsa = try(function() return gs:GetAddress() end)
    if gsa ~= ioWorld then
        if ioWorld and next(ioByKey) then ioLog("new world -> " .. (function() local n = 0; for _ in pairs(ioByKey) do n = n + 1 end; return n end)() .. " copy record(s) of the old one forgotten (none counts as picked up)") end
        ioWorld, ioCopies, ioByKey, ioSeenAt, ioNear = gsa, {}, {}, {}, {}
    end
    local opc0 = localPC()
    local me = valid(opc0) and try(function() return opc0.Pawn end) or nil
    local ml = valid(me) and name(me):find("BP_Player_C", 1, true) and try(function() return me:K2_GetActorLocation() end) or nil
    local mea = ml and try(function() return me:GetAddress() end) or nil
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local level, objs = {}, {}
    for _, it in ipairs(FindAllOf("FieldTriggerItemBase") or {}) do
        local ad = valid(it) and try(function() return it:GetAddress() end)
        if ad then
            objs[ad] = it
            if not ioCopies[ad] and isPickup(it) then level[#level + 1] = it end
        end
    end
    local spawned, hiddenNow, picked, removed, freeN, pickedN, errs = 0, 0, 0, 0, 0, 0, nil
    local gatedN = 0
    local present = {}
    -- a pickup takes one copy at a time, with our character at it: several copies gone in one pass, or one gone far from us, went with
    -- their level (unload, reload, travel) and are made again, never marked as picked up
    local goneN, notPick = 0, 0
    for _, it in ipairs(level) do
        local cad0 = ioByKey[mmKey(it)]
        if cad0 and not objs[cad0] then goneN = goneN + 1 end
    end
    -- (12-10) a copy belongs to the character that was ours when it was made; after a respawn it goes to our new one
    if mea and ioOwnerPawn ~= mea then
        local n = 0
        for cad in pairs(ioCopies) do
            local c = objs[cad]
            if c and pcall(function() c:SetOwner(me) end) then n = n + 1 end
        end
        if ioOwnerPawn and n > 0 then ioLog(n .. " own copy(ies) handed to our new character " .. name(me)) end
        ioOwnerPawn = mea
    end
    for _, it in ipairs(level) do
        local k = mmKey(it)
        present[k] = true
        local hs = try(function() return it.HoldState end)
        local fname = try(function() return it.HoldStateFlagName:ToString() end) or "State"
        local bv = valid(hs) and try(function() return hs:GetBooldata(fname) end)
        local iv = valid(hs) and try(function() return hs:GetInt32data(fname) end)
        local isPicked = bv == true or (type(iv) == "number" and iv ~= 0) or try(function() return it.bGetItem end) == true
        local gated = igGated[k] == true
        ioSeenAt[k] = ioSeenAt[k] or now
        if try(function() return it.bHidden end) == false or try(function() return it.State end) ~= 0 then
            pcall(function() it:SetVisibility(false) end)
            pcall(function() it:SetState(0) end)
            hiddenNow = hiddenNow + 1
        end
        local cad = ioByKey[k]
        local copy = cad and objs[cad] or nil
        local il = ml and try(function() return it:K2_GetActorLocation() end) or nil
        local nearNow = il and ((il.X - ml.X) ^ 2 + (il.Y - ml.Y) ^ 2 + (il.Z - ml.Z) ^ 2) < 600 * 600 or false
        local wasNear = ioNear[k] == true
        ioNear[k] = nearNow
        if cad and not copy then
            -- his copy is gone while the level item is still here: he picked it up (only one at a time, with us at it)
            ioCopies[cad], ioByKey[k] = nil, nil
            if not isPicked and (goneN > 2 or not (nearNow or wasNear)) then
                notPick = notPick + 1
            elseif not isPicked then
                pcall(function() hs:SetBooldata(fname, true, true) end)
                pcall(function() it:HoldStateEvent_OnNotifySave() end)
                isPicked = true
                picked = picked + 1
                ioLog("picked up by us: " .. k .. " -> marked as picked up in our save (HoldState '" .. fname .. "')")
            end
        end
        if isPicked or gated then
            if isPicked then pickedN = pickedN + 1 else gatedN = gatedN + 1 end
            if copy then pcall(function() copy:K2_DestroyActor() end); ioCopies[cad], ioByKey[k] = nil, nil; if gated then removed = removed + 1 end end
        else
            freeN = freeN + 1
            if not copy and valid(gps) and now - ioSeenAt[k] >= 4 then
                local loc = try(function() return it:K2_GetActorLocation() end)
                local cls = try(function() return it:GetClass() end)
                if loc and valid(cls) then
                    local tf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = loc.X, Y = loc.Y, Z = loc.Z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                    local opc = localPC()
                    local owner = valid(opc) and try(function() return opc.Pawn end) or nil
                    local ok, c = pcall(function() return gps:BeginDeferredActorSpawnFromClass(it, cls, tf, 1, owner) end)
                    if ok and valid(c) then
                        pcall(function() c:SetItemArticle(it.ItemArticle) end)
                        pcall(function() c.ItemCount = it.ItemCount end)
                        pcall(function() c.Grind = it.Grind end)
                        pcall(function() c.DegenerationType = it.DegenerationType end)
                        pcall(function() c:SetDropItem(true) end)
                        local okf, ef = pcall(function() gps:FinishSpawningActor(c, tf) end)
                        pcall(function() c:SetVisibility(true) end)
                        pcall(function() c:SetState(1) end)
                        pcall(function() c:ActivateAndUpdateOverlaps() end)
                        local nad = try(function() return c:GetAddress() end)
                        if nad then ioCopies[nad], ioByKey[k] = k, nad end
                        spawned = spawned + 1
                        if not okf and not errs then errs = "FinishSpawningActor: " .. tostring(ef):sub(1, 100) end
                    elseif not errs then
                        errs = "spawn: " .. tostring(c):sub(1, 100)
                    end
                end
            end
        end
    end
    for k in pairs(ioSeenAt) do if not present[k] then ioSeenAt[k] = nil end end
    for cad, k in pairs(ioCopies) do
        if not present[k] then
            local copy = objs[cad]
            if copy then pcall(function() copy:K2_DestroyActor() end) end
            ioCopies[cad], ioByKey[k] = nil, nil
            removed = removed + 1
        end
    end
    local sum = string.format("%d level items: his save %d picked up, %d not; %d held back by the host's story", #level, pickedN, freeN, gatedN)
    if spawned > 0 or picked > 0 or removed > 0 or hiddenNow > 0 or errs or notPick > 0 or sum ~= ioLast then
        ioLog(sum .. string.format("; own copies: %d spawned, %d removed; level items hidden: %d", spawned, removed, hiddenNow)
            .. (notPick > 0 and string.format("; %d copy(ies) gone without us at them (went with their level, not picked up) -> made again", notPick) or "")
            .. (errs and (" | ERROR " .. errs) or ""))
    end
    ioLast = sum
end
-- Map per player (map_own=1, guest; owner 2026-11-24: "it would make the most sense if it just mirrors whatever his singleplayer state
-- was, and if there is anything that gets added or changed (he interacts with a new mistle in my world), it just gets saved over on his
-- world"). Replaces the host-driven map mirror. Every field trigger keeps "shown on the map" in AFieldTriggerBase.bShouldBeVisible; the
-- game saves it per object under the HoldState name "VisibleOnRadar" (string in the exe next to "bShouldBeVisible"; the map census now
-- counts both on both PCs to confirm). His game reads that flag from HIS save for every object (for his own item copies: from their level
-- item) and switches the icon on. The discovery check itself runs on the host only, so his game does it for him: within the object's own
-- RadarDistanceThreshold / RadarHeightThreshold of his character (50 m / 10 m when unset) the icon goes on and VisibleOnRadar is saved
-- into his world (persistent, + the save event). Only after his world has settled; every 2 s; logged when something changes.
MO_KEY = "VisibleOnRadar"
moAt, moLines, moLast = -1000, 0, nil
function mapOwnTick()
    if not iniHas("map_own=1") then return end
    local now = os.clock()
    if now - moAt < 2 then return end
    if not streamSettled(now) or tpfOnAt ~= nil or not worldSettledAfterTravel(now) then return end
    moAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local ml = valid(me) and try(function() return me:K2_GetActorLocation() end) or nil
    local all, levelByKey = {}, {}
    for _, o in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        local a = valid(o) and try(function() return o:GetAddress() end)
        if a then
            all[#all + 1] = { o = o, a = a }
            if not (ioCopies and ioCopies[a]) then levelByKey[mmKey(o)] = o end
        end
    end
    local total, saved, found, on, examples = 0, 0, 0, 0, {}
    for _, r in ipairs(all) do
        local o = r.o
        total = total + 1
        local ck = ioCopies and ioCopies[r.a]
        local src = ck and levelByKey[ck] or o
        local hs = valid(src) and try(function() return src.HoldState end) or nil
        local vis = valid(hs) and try(function() return hs:GetBooldata(MO_KEY) end) == true
        if not vis and ml and valid(hs) then
            local l = try(function() return o:K2_GetActorLocation() end)
            if l then
                local rd = try(function() return o.RadarDistanceThreshold end) or 0
                local rh = try(function() return o.RadarHeightThreshold end) or 0
                if rd <= 0 then rd = 5000 end
                if rh <= 0 then rh = 1000 end
                local d2 = math.sqrt((ml.X - l.X) ^ 2 + (ml.Y - l.Y) ^ 2)
                if d2 <= rd and math.abs(ml.Z - l.Z) <= rh then
                    pcall(function() hs:SetBooldata(MO_KEY, true, true) end)
                    pcall(function() src:HoldStateEvent_OnNotifySave() end)
                    vis = true
                    found = found + 1
                    if #examples < 4 then examples[#examples + 1] = name(src) end
                end
            end
        end
        if vis then
            saved = saved + 1
            if try(function() return o.bShouldBeVisible end) ~= true and pcall(function() o.bShouldBeVisible = true end) then on = on + 1 end
        end
    end
    local sum = string.format("%d objects, %d known on his own map", total, saved)
    if (found > 0 or on > 0 or sum ~= moLast) and moLines < 120 then
        moLines = moLines + 1
        log("map (own save): " .. sum .. "; " .. on .. " icon(s) switched on" ..
            (found > 0 and (", " .. found .. " newly discovered here and saved to his world (" .. table.concat(examples, ", ") .. ")") or ""))
    end
    moLast = sum
end
-- Vestige memories together (vestige_relay=1; owner 2026-11-24: "i'd prefer we do the memory together. and if i already did it, then
-- i just wont get any blood code from it"). His restoration screen works on his PC (vestige_menu / vestige_keep there too) and gives
-- him the blood code in his own save. Its memory cannot run on his PC alone (no memory ground on the host -> he falls), so CoopNative
-- writes the memory's symbol to CoopNative.memreq when his PlayMemoryResidue follows his restoration screen; his CoopProbe sends it to
-- the host as kind 21 (length) + kind 22 (3 ASCII characters each), and the host plays the same memory
-- (ScenarioManager:PlayMemoryResidue(world, symbol)); the memory-start group teleport then brings him in next to the host, as after a
-- boss. (The host's own restorations take the same memory path as before.)
vrSent, vrLines, vrBuf, vrLen, vrPlayedAt = nil, 0, nil, 0, -1000
local function vrLog(s) if vrLines < 60 then vrLines = vrLines + 1; log("vestige memory: " .. s) end end
-- (kit 248) both directions: a memory needs its ground on BOTH PCs (post-boss both games play it). From the host's restoration the host
-- sends the symbol to the guests ("CoopMemory:<symbol>") and their games play it too; from the guest's restoration his game plays it and
-- sends it to the host (kinds 21/22), whose game plays it for everyone. CoopNative only reports memories from OUR restoration screen,
-- so a memory the other game asked for is never sent back.
function vestigeRelayGuestTick()
    if not iniHas("vestige_relay=1") then return end
    local path = WIN64 .. "\\plugins\\CoopNative.memreq"
    local f = io.open(path, "r")
    if not f then return end
    local sym = (f:read("*l") or ""):gsub("%s+$", "")
    local held = (f:read("*l") or ""):match("^hold (%x+)")
    f:close(); os.remove(path)
    if sym == "" then vrLog("our restoration started a memory, but its name was unreadable"); return end
    local gsv = appGS()
    local isHost = valid(gsv) and try(function() return gsv.Role end) == 3
    if held then
        memHeld = { sym = sym, actor = tonumber(held, 16), at = os.clock() }
        if isHost then
            if voteState then
                vrLog("our restoration starts memory '" .. sym .. "', but a vote is already running -> memory skipped")
                memSkipHeld("another vote was running"); votePopup("Memory cancelled: another vote is running")
            else memVoteStart(sym, false) end
            return
        end
        voteMineAt = os.clock()
        local okAll = pcall(fsToHost, 21, #sym + 1000)
        for i = 1, #sym, 3 do
            local a, b, c = sym:byte(i), sym:byte(i + 1) or 0, sym:byte(i + 2) or 0
            okAll = pcall(fsToHost, 22, a * 65536 + b * 256 + c) and okAll
        end
        vrLog("our restoration starts memory '" .. sym .. "' -> held; the host runs the vote (" .. (okAll and "sent" or "send error") .. ")")
        votePopup("Waiting for the others to agree to watch the memory")
        return
    end
    if isHost then
        local n = #voteGuests()
        voteSendAll("CoopMemory:" .. sym)
        vrLog("our restoration starts memory '" .. sym .. "' -> sent to " .. n .. " guest(s), their games play it too")
        return
    end
    local okAll = pcall(fsToHost, 21, #sym)
    for i = 1, #sym, 3 do
        local a, b, c = sym:byte(i), sym:byte(i + 1) or 0, sym:byte(i + 2) or 0
        okAll = pcall(fsToHost, 22, a * 65536 + b * 256 + c) and okAll
    end
    vrLog("our restoration starts memory '" .. sym .. "' -> sent to the host (" .. (okAll and "ok" or "send error") .. ")")
end
function vestigeRelayPlay(sym, who)
    if os.clock() - vrPlayedAt < 30 then vrLog(who .. " asked for memory '" .. sym .. "' again within 30 s -> ignored"); return end
    vrPlayedAt = os.clock()
    local smc = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    local gs = appGS()
    local ctx = valid(gs) and gs or localPC()
    local ok, e = pcall(function() smc:PlayMemoryResidue(ctx, sym) end)
    vrLog(who .. " restored a vestige: our game plays memory '" .. sym .. "' too -> " .. (ok and "started" or ("ERROR " .. tostring(e):sub(1, 120))))
end
function vestigeRelayHostIn(kind, data)
    if kind == 21 then
        vrBuf, vrLen, vrVote = "", data % 1000, data >= 1000
        return
    end
    if not vrBuf then return end
    for _, c in ipairs({ data // 65536, (data // 256) % 256, data % 256 }) do
        if #vrBuf < vrLen and c > 0 then vrBuf = vrBuf .. string.char(c) end
    end
    if #vrBuf < vrLen then return end
    local sym = vrBuf
    vrBuf = nil
    if vrVote then
        if voteState then
            vrLog("the guest wants to watch memory '" .. sym .. "', but a vote is already running -> refused")
            voteSendAll("CoopVoteEnd:0,another vote is running")
        else memVoteStart(sym, true) end
        return
    end
    vestigeRelayPlay(sym, "the guest")
end
-- Memory vote (memory_vote=1; owner 2026-11-24: "can we also do something similar to the teleport vote where before the game starts the
-- memory segment, it tells every other player that x player wants to watch a memory?"). Runs on the teleport vote's machinery (host-run
-- state, the same yes/no dialog and answers, 30 s limit): the restorer's memory is held by CoopNative; everyone agreed -> the host sends
-- "CoopMemGo:<symbol>" and every game starts it (the restorer with its held scenario actor, so its flow goes on after the memory); a no
-- or no answer -> "CoopVoteEnd:0,..." and the restorer's flow goes on without the memory.
memHeld = nil
function memSkipHeld(why)
    if not memHeld then return end
    memHeld = nil
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("memskip\n"); c:close() end
    vrLog("our held memory is not played (" .. tostring(why) .. ")")
end
function memVoteStart(sym, fromGuest)
    local guests = voteGuests()
    local need = #guests   -- host restores: every guest; a guest restores: the host + the other guests
    voteState = { mem = sym, fromGuest = fromGuest, at = os.clock(), yes = 0, need = need }
    log(string.format("memory vote: %s want(s) to watch memory '%s'; %d answer(s) needed", fromGuest and "the guest" or "we", sym, need))
    if need <= 0 then votePass(); return end
    local who = fromGuest and (ptName(voteFrom) or votePlayerName(guests[1])) or votePlayerName(localPC())
    local text = (who or "Your partner") .. " restored a vestige and wants to watch its memory together."
    voteSendAll(string.format("CoopVote:-1,-1,%d,%s", fromGuest and 1 or 0, text))
    if fromGuest then voteOpenDialog(text)
    else votePopup("Waiting for your partner to agree to watch the memory") end
end
function memPlayLocal(sym, who)
    local h = memHeld
    if h and h.sym == sym then
        memHeld = nil
        local act
        for _, a in ipairs(FindAllOf("ScenarioActor") or {}) do
            if not act and valid(a) and try(function() return a:GetAddress() end) == h.actor then act = a end
        end
        if act then
            local smc = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
            local ok, e = pcall(function() smc:PlayMemoryResidue(act, sym) end)
            vrLog("memory vote passed: our held memory '" .. sym .. "' starts -> " .. (ok and "started" or ("ERROR " .. tostring(e):sub(1, 120))))
            if ok then vrPlayedAt = os.clock(); return end
        else
            vrLog(string.format("memory vote passed, but our memory's scenario actor 0x%X is gone -> played without it", h.actor or 0))
        end
        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if c then c:write("memskip\n"); c:close() end
    end
    vestigeRelayPlay(sym, who)
end
-- Restoration memory (kit 252; test 11-24 19:21: "the vote didn't go through, it just instantly started the loading screen for me", "at
-- the start of the memory, he fell straight to his death", "at the end of the memory ... he straight up dies at the end of the loading
-- screen"). A restoration's memory is no PlayMemoryResidue: the restoration screen sends the host through a deferred teleport
-- (DeferredTeleportDriver) into the memory area (/Game/Cinematics/MemoryDen/...) with a new host character, and one back. CoopNative
-- reports the restoration screen (CoopNative.restseen); within 90 s the start of OUR driver is the memory entry:
--   "vmem start": the post-boss memory state (memstart: memory follow, respawn in the memory, his memory window) + a quiet group
--   teleport (guests held in the air from the start, brought next to the host's new character).
--   memory_vote=1 with guests: the driver is kept (DeferredTeleportDriver:BPKeep, the game's own pause token: the host stays behind
--   its loading screen) while the teleport vote's dialog asks the others; agreed -> token withdrawn; no / no answer -> withdrawn too and
--   the memory is skipped for everyone (the teleport cannot be taken back). Released after 35 s at the latest.
-- Later starts of our driver while in the memory: a quiet group teleport ("vmem tp"); a destination outside MemoryDen = the way out
-- ("vmem end": memory state off). Guest: his own restoration teleport is logged (destination) for the next step.
vmRestAt, vmem, vmSeen, vmLines = nil, nil, {}, 0
function vmLog(s) if vmLines < 100 then vmLines = vmLines + 1; log("vestige memory: " .. s) end end
function vmCmd(line)
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(line .. "\n"); c:close() end
end
function vmOwnDriver(d, pcA, meA)
    local own = try(function() return d:GetOwner() end)
    local oa = valid(own) and try(function() return own:GetAddress() end)
    if oa and (oa == pcA or oa == meA) then return true end
    local l = try(function() return d.DriverListener:Get() end)
    local la = valid(l) and try(function() return l:GetAddress() end)
    return la ~= nil and (la == pcA or la == meA)
end
function vmDest(d)
    local lvl = try(function() return d.WaitingStreamingLevel:Get() end)
    local pkg = valid(lvl) and (try(function() return lvl.PackageNameToLoad:ToString() end) or try(function() return lvl:GetWorldAssetPackageName() end)) or nil
    local dl = try(function() return d.DestinationLocation end)
    return pkg, dl and string.format("%.0f,%.0f,%.0f", dl.X, dl.Y, dl.Z) or "?"
end
function vmObj(t)
    if type(t) ~= "table" then return valid(t) and t or nil end
    if valid(t.Token) then return t.Token end
    for _, v in pairs(t) do if valid(v) then return v end end
    return nil
end
function vmemRelease(why)
    local v = vmem
    if not v or not v.kept then return end
    v.kept = false
    local ok = false
    if valid(v.tok) then ok = pcall(function() v.tok:BPWithdraw({}) end) end
    if not ok and valid(v.drv) and valid(v.issuer) then
        pcall(function()
            local f2, t2 = {}, {}
            v.drv:BPFindToken(v.issuer, f2, t2)
            local tk = vmObj(t2)
            if tk then tk:BPWithdraw({}); ok = true end
        end)
    end
    if not ok then
        local a = valid(v.issuer) and try(function() return v.issuer:GetAddress() end)
        if a then vmCmd(string.format("tpfreeobj %X", a)) end
    end
    vmLog("our teleport released (" .. why .. ") -> " .. (ok and "pause token withdrawn" or "token not reachable: CoopNative frees its key"))
end
function vmemSkip()
    local gs = appGS()
    local mm = StaticFindObject("/Script/Extensions.Default__MuseumUtilityManager")
    local ok, e = false, "no MuseumUtilityManager"
    if valid(mm) and valid(gs) then ok, e = pcall(function() mm:SkipCurrentMuseum(gs) end) end
    if not ok then
        local comp = FindFirstOf("SkipEventUIComponent")
        if valid(comp) then ok, e = pcall(function() comp:RequestSkipEvent() end) end
    end
    vmLog("the vote did not pass -> memory skipped for everyone: " .. (ok and "done" or ("ERROR " .. tostring(e):sub(1, 120))))
end
function vmemVoteStart(d, pc)
    local k, tk = {}, {}
    local ok, e = pcall(function() d:BPKeep(pc, k, tk) end)
    local tok = vmObj(tk)
    if ok and not tok then pcall(function() local f2, t2 = {}, {}; d:BPFindToken(pc, f2, t2); tok = vmObj(t2) end) end
    vmem.kept, vmem.keptAt, vmem.tok, vmem.issuer, vmem.drv = ok, os.clock(), tok, pc, d
    vmLog("vote: our teleport into the memory kept until everyone agreed -> " .. (ok and ("kept (IsKept " .. tostring(k.IsKept) .. ", token " .. tostring(tok ~= nil) .. ")") or ("ERROR " .. tostring(e):sub(1, 120) .. " -> no vote")))
    if not ok then return false end
    local guests = voteGuests()
    voteState = { vmem = true, fromGuest = false, at = os.clock(), yes = 0, need = #guests }
    local who = votePlayerName(localPC())
    local text = (who or "Your partner") .. " restored a vestige and wants to watch its memory together."
    voteSendAll(string.format("CoopVote:-1,-1,0,%s", text))
    votePopup("Waiting for your partner to agree to watch the memory")
    log("memory vote: " .. #guests .. " answer(s) needed")
    return true
end
function vmemTick()
    if not iniHas("vestige_relay=1") then return end
    local now = os.clock()
    local rp = WIN64 .. "\\plugins\\CoopNative.restseen"
    local rf = io.open(rp, "r")
    if rf then
        local armed = (rf:read("*a") or ""):find("armed", 1, true) ~= nil
        rf:close(); os.remove(rp)
        if armed and not (vmem and vmem.on) then
            vmem = { on = true, at = now, armed = true }
            vmLog("CoopNative armed the memory start at our restoration (before its teleport): guests follow like a group teleport")
        end
        if not vmRestAt or now - vmRestAt > 90 then vmLog("the restoration screen is in use -> watching our teleport driver for 90 s") end
        vmRestAt = now
    end
    local v = vmem
    if v and v.kept and now - v.keptAt > 35 then vmemRelease("35 s without a vote result") end
    if v and v.skipAt and now >= v.skipAt then v.skipAt = nil; vmemSkip() end
    if v and v.pend then
        -- where does this teleport go? (known once the driver waits for its streaming level)
        local p = v.pend
        local pkg, at = vmDest(p.d)
        local run = valid(p.d) and try(function() return p.d.IsRunning end) == true
        if pkg or not run or now - p.at > 15 then
            v.pend = nil
            local inside = pkg and pkg:find("MemoryDen", 1, true) ~= nil
            if p.entry then
                if pkg and not inside then
                    vmLog("our teleport goes to " .. pkg .. " (not a memory) -> memory state off again")
                    vmCmd("vmem end"); vmemRelease("not a memory"); if voteState and voteState.vmem then voteEnd("not a memory") end
                    vmem = nil
                else vmLog("into the memory: " .. tostring(pkg or "level unknown") .. " at " .. at) end
            elseif inside then
                -- inside the memory the host may keep its character: no new one to wait for -> drop the hold, the memory follow
                -- (host moved at once) brings the guests next to it
                if pendingTp and pendingTp.quiet then pendingTp = nil end
                vmLog("teleport inside the memory to " .. pkg .. " at " .. at .. " -> the memory follow brings the guests")
            else
                vmLog("teleport out of the memory to " .. tostring(pkg or "an unknown level") .. " at " .. at .. " -> memory state off")
                vmCmd("vmem end")
                vmem = nil
            end
        end
    end
    if not (vmem and vmem.on) and not (vmRestAt and now - vmRestAt < 90) then return end
    local gs = appGS()
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local pcA = valid(pc) and try(function() return pc:GetAddress() end)
    local meA = valid(me) and try(function() return me:GetAddress() end)
    for _, d in ipairs(FindAllOf("DeferredTeleportDriver") or {}) do
        local da = valid(d) and try(function() return d:GetAddress() end)
        if da then
            local run = try(function() return d.IsRunning end) == true
            if not run then vmSeen[da] = nil
            elseif not vmSeen[da] and vmOwnDriver(d, pcA, meA) then
                vmSeen[da] = true
                local pkg, at = vmDest(d)
                if not isHost then
                    vmLog(string.format("our own restoration teleports us (driver %X) to %s at %s (guest: logged only)", da, tostring(pkg or "level unknown"), at))
                    vmRestAt = nil
                elseif vmem and vmem.on and vmem.armed and not vmem.entrySeen then
                    vmRestAt = nil
                    vmem.entrySeen = true
                    vmem.pend = { d = d, at = now, entry = true }
                    vmLog(string.format("our restoration teleports us into the memory (driver %X; the start was armed before it)", da))
                elseif not (vmem and vmem.on) then
                    -- fallback: CoopNative did not arm it (e.g. the list flag was late)
                    vmRestAt = nil
                    vmem = { on = true, at = now, entrySeen = true, pend = { d = d, at = now, entry = true } }
                    vmCmd("vmem start")
                    vmLog(string.format("our restoration teleports us into the memory (driver %X, not armed before) -> memory state on, guests follow", da))
                else
                    vmCmd("vmem tp")
                    vmem.pend = { d = d, at = now }
                    vmLog(string.format("we are teleported again during the memory (driver %X) -> guests follow", da))
                end
            end
        end
    end
end
-- Memory vote at the restoration's confirm (kit 253; owner 11-25: "the vote comes through but it starts anyway. it should call the function
-- to start the memory only after a decision has been made"; the driver's pause token did not take: IsKept false). While the
-- restoration list (WDT_RestorationList_C) is open with other players around, CoopNative holds the confirm's Yes and writes
-- CoopNative.memvotereq (the dialog); the vote runs on the host (the restorer's dialog stays open); agreed -> the restorer repeats the
-- Yes (CoopNative.memvotepass lets it through), declined / no answer -> the restorer answers No (EN_Dialog_Option No = 3): nothing is
-- restored. On the host the restoration's own session check then arms the memory start before its teleport (CoopNative).
ruAt, ruOpen, rvMine, coopFlagAt, coopFlagLast = -1000, false, nil, -1000, nil
-- (12-09 18:13) the restoration list that is shown (a menu can keep more than one list widget; the first one found may be a hidden one)
ruNoteAt = nil
function rvList()
    local all = FindAllOf("WDT_RestorationList_C") or {}
    local first
    for _, x in ipairs(all) do
        if valid(x) and not name(x):find("Default__", 1, true) then
            first = first or x
            if try(function() return x:IsInViewport() end) == true or try(function() return x:IsVisible() end) == true then return x, #all end
        end
    end
    return first, #all
end
function restUiTick()
    if not iniHas("memory_vote=1") and not iniHas("vestige_relay=1") then return end
    local now = os.clock()
    if now - ruAt < 0.5 then return end
    ruAt = now
    local gs = appGS()
    local sm = FindFirstOf("AppSessionManager")
    local multi = valid(gs) and valid(sm) and try(function() return sm:IsOnlineMultiplay(gs) end) == true
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    local cf = multi and ("coop 1 " .. (isHost and "host" or "guest")) or "coop 0"
    if cf ~= coopFlagLast or now - coopFlagAt > 2 then vmCmd(cf); coopFlagLast, coopFlagAt = cf, now end
    if not streamSettled(now) or not worldSettledAfterTravel(now) then return end
    local open = false
    local info = ""
    if multi and not voteDialog then
        -- the restoration screen's UI component exists while the screen is up (a destroyed one is left out by the load guard);
        -- its list widget must be shown too (a child widget is never "in the viewport" itself)
        local comp = FindFirstOf("BP_BCRestorationUIComponent_C")
        local w, nl = nil, 0
        if valid(comp) then w, nl = rvList() end
        local inVp = valid(w) and try(function() return w:IsInViewport() end) == true
        local vis = valid(w) and try(function() return w:IsVisible() end) == true
        open = valid(comp) and (inVp or vis)
        info = string.format(" (screen component %s, list %s of %d, in viewport %s, visible %s)", tostring(valid(comp)), tostring(valid(w)), nl, tostring(inVp), tostring(vis))
        if valid(comp) and not open and (not ruNoteAt or now - ruNoteAt > 10) then ruNoteAt = now; vmLog("restoration screen component here, no list shown" .. info) end
    end
    if open ~= ruOpen then vmLog("restoration list " .. (open and "open" or "closed") .. info) end
    if open then
        vmCmd("restui 1 " .. (isHost and "host" or "guest"))
    elseif ruOpen then vmCmd("restui 0") end
    ruOpen = open
end
function rvFindDialog(addr)
    for _, cn in ipairs({ "WDT_YesNoDialog_C", "WDT_CommonDialog_C", "DialogBase" }) do
        for _, w in ipairs(FindAllOf(cn) or {}) do
            if valid(w) and try(function() return w:GetAddress() end) == addr then return w end
        end
    end
    return nil
end
-- (12-09 owner blueprint, restore_sync=1 on both PCs) the restoration memory starts together: at the vote's yes the host arms its
-- arrival gate (CoopNative "memgate"), tells the guests ("CoopRestoreSync"; each arms his and shows the host's loading screen), then
-- the game's RestoreItem runs. Both screens stay until both PCs are READY and his move is done (arrGateTick: rsync), then both lift
-- and the memory's intro starts on both PCs with the go.
rsync = nil
function rsyncHostStart(mem, vestPath)
    local pc = localPC()
    local a = valid(pc) and try(function() return pc:GetAddress() end)
    if not a then log("restoration sync: no controller of ours -> not armed") return end
    rsync = { at = os.clock() }
    rsModeHost = { at = os.clock() }
    rsHostMemName = mem and (mem .. "|" .. (vestPath or "")) or nil
    fsToGuests("CoopRestoreSync" .. (mem and (":" .. mem .. "|" .. (vestPath or "")) or ""))
    vmCmd(string.format("memgate %X 0", a))
    log("restoration sync: our gate armed, the guests are told to enter their loading screen -> the memory starts when both PCs are ready")
end
-- (12-09 22:04 his crash, the same at 17:47 and 17:57) during the host's restoration memory his Home Base levels were only hidden
-- (the same level objects afterwards: SM's WorldSettings 0x5CD49070 before and after) and lost actors meanwhile (SM 10, SM_Area1
-- 98 with its WorldSettings - most likely his engine deleting the host's shared Home Base objects when the host's Home Base
-- went out of its world); when the host came back that damaged copy was shown again and the engine stopped at check(WorldSettings).
-- A level that is really unloaded is thrown away by the engine and read fresh from disk the next time. So on his PC: the levels
-- shown when the memory started and only hidden 6 s after its go are unloaded (bShouldBeLoaded / bShouldBeVisible off, the
-- game's own streaming does it), then one garbage collection; the host's return loads them fresh (CoopNative's "level add" lines
-- show new WorldSettings addresses).
rsHb = nil
function rsHbLevels()
    local out = {}
    for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
        if valid(l) then
            local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
            if type(pkg) == "string" and pkg ~= "" then out[#out + 1] = { l = l, p = pkg } end
        end
    end
    return out
end
function rsHbTick()
    local h = rsHb
    if not h then return end
    local now = os.clock()
    if h.gcAt and now >= h.gcAt then
        h.gcAt = nil
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local ok, e = false, "no KismetSystemLibrary"
        if valid(ksl) then ok, e = pcall(function() ksl:CollectGarbage() end) end
        log("restoration sync: garbage collection after the unload -> " .. (ok and "requested" or ("ERROR " .. tostring(e):sub(1, 100))))
    end
    if now - h.at > 75 then rsHb = nil; return end
    -- (12-09 23:36 his crash, a stack overflow while Base01_Hideout_GameBP was added: on the trip back the level was "loaded, not yet
    -- visible" for a moment and was unloaded in the middle of coming back) the unload only runs while the memory runs: from the first
    -- sign of its end (the host's scene after it, the memory end) nothing is unloaded any more
    if h.stop then if not h.gcAt then rsHb = nil end; return end
    -- (12-09 23:53 round: unloaded right at the memory start, a Home Base character still in setup held the game's appear lock with its
    -- level gone -> "block forever", his memory character never appeared, both screens waited) only from our gate's go on: his
    -- character has appeared then (the lock is free) and the memory runs; the host cannot have skipped yet
    local st = arrRead()
    if st == 1 or st == 2 then h.gate = true; return end
    if not h.gate then return end
    if now - (h.chk or 0) < 0.3 then return end
    h.chk = now
    -- (12-09 23:24 round: the host skipped 3 s after the go and its return came before the unload 6 s after the go) each level the
    -- moment it is only hidden
    h.done = h.done or {}
    local n, names = 0, {}
    for _, e in ipairs(rsHbLevels()) do
        -- a level we unloaded is wanted again: the host's return has begun, stop here
        if h.done[e.p] and (try(function() return e.l.bShouldBeLoaded end) == true or try(function() return e.l:IsLevelLoaded() end) == true) then
            h.stop = true
            log("restoration sync: " .. (e.p:match("([^/]+)$") or e.p) .. " is wanted again (the host's return) -> our Home Base is left to the game's streaming from now on")
            return
        end
        if h.shown[e.p] and not h.done[e.p] and try(function() return e.l:IsLevelLoaded() end) == true and try(function() return e.l:IsLevelVisible() end) ~= true then
            h.done[e.p] = true
            if pcall(function() e.l.bShouldBeVisible = false; e.l.bShouldBeLoaded = false end) then
                n = n + 1
                if #names < 14 then names[#names + 1] = e.p:match("([^/]+)$") or e.p end
            end
        end
    end
    if n > 0 then
        log("restoration sync: " .. n .. " level(s) we showed before the memory are only hidden now -> unloaded (fresh from disk at the host's return): " .. table.concat(names, ", "))
        h.gcAt = now + 1.5
    end
end
-- (12-09 SP study, rec-1209-sp-restore-study: right after the spawn into the memory the game sets the player's own special mode,
-- CharacterHelper:SetRestrictedActionInBaseInfo: field 3, HUD 0, weapon hidden, no dash / attack / step / field menu, inner mask;
-- ClearRestrictedActionInBaseInfo at the trip back. His PC runs no memory flow in a restoration memory: he kept the HP bar and his
-- weapon.) The host sends its own character's values once the game has set them ("CoopMemMode:"); his PC sets the same on his
-- character (and on each new one) until the host's mode ends ("CoopMemModeEnd"), then clears it as the game does.
RS_MODE_FIELDS = { "FieldType", "HeadUpDisplayType", "LimitMoveType", "bCanDash", "bCanAttack", "bWeaponVisibility", "bCanStep", "UseItemType",
    "bCanFieldMenu", "CameraType", "ClothType", "bToxicGuardMaskInnerVisibility", "bToxicGuardMaskOuterVisibility", "bJinkakuVisibility",
    "CameraLightIntensity", "bNowAvatarCustomizing", "bSpecialGimmickActive" }
rsModeHost, rsModeGuest = nil, nil
function rsModeRead(p)
    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not (valid(p) and valid(hlp)) then return nil end
    local out = {}
    if not pcall(function() hlp:GetRestrictedActionInBaseInfo(p, out) end) then return nil end
    local info = out.OutInfo or out.ReturnValue or out
    local t = {}
    for _, f in ipairs(RS_MODE_FIELDS) do
        local v = try(function() return info[f] end)
        if v ~= nil then t[f] = v end
    end
    return t.FieldType ~= nil and t or nil
end
function rsModeTick()
    local now = os.clock()
    if grRoleNow() == 3 then
        local h = rsModeHost
        if not h then return end
        if now - h.at > 1800 then rsModeHost = nil; return end
        local me = try(function() return localPC().Pawn end)
        local t = valid(me) and name(me):find("BP_Player_C", 1, true) and rsModeRead(me) or nil
        if not t then return end
        if not h.sent and t.FieldType == 3 then
            local parts = {}
            for _, f in ipairs(RS_MODE_FIELDS) do
                local v = t[f]
                if v ~= nil then parts[#parts + 1] = f .. "=" .. (v == true and "t" or v == false and "f" or tostring(v)) end
            end
            h.sent = true
            log("restoration sync: our memory mode (as the game set it): " .. table.concat(parts, ";"):sub(1, 220))
        elseif h.sent and t.FieldType ~= 3 then
            rsModeHost = nil
            rsFollowAt = now
            if rsHostMemName then rsRewardWant = { mem = rsHostMemName, at = now }; rsHostMemName = nil end
            log("restoration sync: our memory mode ended (field " .. tostring(t.FieldType) .. ")")
        end
        return
    end
    local g = rsModeGuest
    if not g or g.ending or now - g.chk < 1 then return end
    g.chk = now
    local me = try(function() return localPC().Pawn end)
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    local ma = try(function() return me:GetAddress() end)
    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not valid(hlp) then return end
    -- (12-09 22:49 round: with the host's field type 3 his character had no animations and both weapons stayed visible) the memory
    -- field type itself is not copied: the Home Base mode (field 1, his animations work with it) with the host's HUD, menu and item
    -- values, then the game's own visibility calls (hbApplyLook: weapon, veil, mask) - on the other players' characters too
    -- (12-09 23:01 round: applied before the screen lifted, he still ran with his weapon out) only once the memory runs here (our
    -- gate is over: the appearance is done), and once more 2 s later
    local st = arrRead()
    if st == 1 or st == 2 then g.gate = true; return end
    if not g.gate then return end
    g.liftAt = g.liftAt or now
    local key = tostring(ma) .. (now - g.liftAt >= 2 and ":2" or ":1")
    if g.last == key then return end
    g.last = key
    local info = hbBaseInfo()
    for _, f in ipairs({ "HeadUpDisplayType", "LimitMoveType", "bCanFieldMenu", "UseItemType", "bCanDash", "bCanAttack", "bCanStep", "bWeaponVisibility" }) do
        if g.info[f] ~= nil then info[f] = g.info[f] end
    end
    local ok, e = pcall(function() hlp:SetRestrictedActionInBaseInfo(me, info) end)
    g.char = ma
    log("restoration sync: memory look on our " .. name(me) .. " (Home Base mode with the host's HUD " .. tostring(info.HeadUpDisplayType) ..
        ", walk limit " .. tostring(info.LimitMoveType) .. "; " .. key:sub(-1) .. "): " .. (ok and "ok" or tostring(e):sub(1, 100)))
    pcall(hbApplyLook, hlp, me)
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        local pa = valid(p) and try(function() return p:GetAddress() end)
        if pa and pa ~= ma then
            local okw = pcall(function() hlp:OnAnimNotifyStateChangeVisibilityOfWeapon(p, false, 0.0) end)
            log("restoration sync: the weapon of " .. name(p) .. " hidden here as in the memory (" .. tostring(okw) .. ")")
        end
    end
end
-- (12-09 owner: "when i skipped in the memory, he saw nothingness for a bit and then died") the host's memory ends and its level goes
-- away under his old character before the host's move brings him back (old BP_Player_C_4 dead 22:18:49.27, new one 0.24 s
-- before). At the first sign of the end (the host's memory skip, the host's scene after it, the memory end) his character is held
-- where it is (as the teleport hold) until his new one is there, 20 s at most; the memory mode mirror stops then (the scene after
-- the memory sets the Home Base mode itself).
rsEndHold = nil
function rsEndHoldStart(why)
    if rsHb and not rsHb.stop then rsHb.stop = true; log("restoration sync: the memory is ending (" .. why .. ") -> our Home Base is left to the game's streaming from now on") end
    if rsEndHold then return end
    if rsModeGuest then rsModeGuest.ending = true end
    local me = try(function() return localPC().Pawn end)
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    local cm = try(function() return me.CharacterMovement end)
    local ok = valid(cm) and pcall(function() cm:StopMovementImmediately(); cm:SetMovementMode(5, 0) end)
    rsEndHold = { a = try(function() return me:GetAddress() end), at = os.clock() }
    log("restoration sync: " .. why .. " -> our character " .. name(me) .. " held where it is until the host's move brings us (" .. tostring(ok) .. ")")
end
function rsEndHoldTick()
    local h = rsEndHold
    if not h then return end
    local me = try(function() return localPC().Pawn end)
    local ma = valid(me) and try(function() return me:GetAddress() end)
    if ma and ma ~= h.a then rsEndHold = nil; log("restoration sync: our new character " .. name(me) .. " is here -> the hold ends") return end
    local cm = valid(me) and try(function() return me.CharacterMovement end)
    if os.clock() - h.at > 20 then
        rsEndHold = nil
        if valid(cm) and try(function() return cm.MovementMode end) == 5 then pcall(function() cm:SetMovementMode(1, 0) end) end
        log("restoration sync: no new character within 20 s -> the hold ends")
        return
    end
    if valid(cm) and try(function() return cm.MovementMode end) ~= 5 then pcall(function() cm:StopMovementImmediately(); cm:SetMovementMode(5, 0) end) end
end
-- (12-09 22:50:59) the host's copy of the scene after the memory ended while his was still waiting for its last sync step with the
-- host (deadlock: Louis silent, the camera held). The host says when its copy has ended ("CoopFlowEnd:"); if his copy still runs
-- 3 s later, it gets the game's own skip (his prompt when its listener is that scene, else that scene told directly)
rsFlowHost, rsFlowEnd, rsFollowAt = nil, nil, nil
-- (12-09 owner: "louis is still facing the wrong way") position and rotation of the scene's people on each PC
rsPose = nil
function rsPoseStart(why) rsPose = { at = os.clock(), next = 0 }; log("scene pose: watching Louis, Io and the players for 15 s (" .. why .. ")") end
function rsPoseTick()
    local p = rsPose
    if not p then return end
    local now = os.clock()
    if now - p.at > 15 then rsPose = nil; return end
    if now < p.next then return end
    p.next = now + 1
    local parts = {}
    local function add(x)
        local l = try(function() return x:K2_GetActorLocation() end)
        local r = try(function() return x:K2_GetActorRotation() end)
        local hid = try(function() return x.bHidden end)
        parts[#parts + 1] = string.format("%s r%s %s yaw %s%s", name(x), tostring(try(function() return x.Role end)),
            l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?", r and string.format("%.0f", r.Yaw) or "?", hid and " hidden" or "")
    end
    for _, x in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(x) then add(x) end end
    for _, x in ipairs(FindAllOf("ScenarioCharacter") or {}) do
        local n = valid(x) and name(x) or ""
        if (n:find("Louis", 1, true) or n:find("Io", 1, true)) and not n:find("AttentionPoint", 1, true) then add(x) end
    end
    log(string.format("scene pose +%.0f s: %s", now - p.at, table.concat(parts, " | ")))
end
function rsFlowTick()
    local now = os.clock()
    pcall(rsPoseTick)
    local h = rsFlowHost
    if h then
        if flowRunning(h.cls, true) then h.seen = true
        elseif h.seen or now - h.at > 20 then
            rsFlowHost = nil
            fsToGuests("CoopFlowEnd:" .. h.cls)
            log("restoration sync: our scene after the memory (" .. h.cls .. ") has ended -> the guests are told")
        end
        if h and now - h.at > 600 then rsFlowHost = nil end
    end
    local g = rsFlowEnd
    if not g or now - g.at < 3 then return end
    rsFlowEnd = nil
    if not flowRunning(g.cls, true) then log("restoration sync: the host's scene ended, ours (" .. g.cls .. ") has ended too") return end
    local id = g.cls:match("^BP_ScenarioFlowDiagram_(.-)_C$")
    local sceneCls = id and ("BP_Scenario_" .. id .. "_C") or nil
    local comp = FindFirstOf("SkipEventUIComponent")
    local lis = valid(comp) and skipListenerOf(comp) or nil
    local how, ok = "nothing to skip", false
    if valid(lis) and sceneCls and clsNameOf(lis) == sceneCls then
        ok = pcall(function() comp:RequestSkipEvent() end); how = "our prompt (" .. name(lis) .. ")"
    elseif sceneCls then
        local target
        for _, a in ipairs(FindAllOf(sceneCls) or {}) do if valid(a) and try(function() return a.Role end) ~= 1 then target = a; break end end
        local ta = valid(target) and try(function() return target:GetAddress() end) or nil
        if ta then vmCmd(string.format("skipnotify %X", ta)); ok = true; how = "our " .. name(target) .. " told to skip" end
    end
    log("restoration sync: the host's " .. g.cls .. " ended 3 s ago, ours still runs -> the game's skip on ours: " .. how .. " " .. tostring(ok))
end
function rsModeIn(text)
    if text == "CoopMemModeEnd" then
        local g = rsModeGuest
        rsModeGuest = nil
        if not g then return end
        local me = try(function() return localPC().Pawn end)
        local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local ma = valid(me) and try(function() return me:GetAddress() end)
        local ok, e = "not needed (a new character)", nil
        if ma and ma == g.char and valid(hlp) then ok, e = pcall(function() hlp:ClearRestrictedActionInBaseInfo(me) end) end
        log("restoration sync: the host's memory mode ended -> ours cleared as the game does (" .. tostring(ok) .. (e and (" " .. tostring(e):sub(1, 80)) or "") .. ")")
        return
    end
    local info = {}
    for k, v in text:sub(13):gmatch("([%w_]+)=([^;]*)") do info[k] = (v == "t") and true or (v == "f") and false or tonumber(v) or v end
    rsModeGuest = { info = info, chk = -100, at = os.clock() }
    log("restoration sync: the host's memory mode came (field " .. tostring(info.FieldType) .. ", HUD " .. tostring(info.HeadUpDisplayType) .. ", weapon " .. tostring(info.bWeaponVisibility) .. ")")
end
function rsyncGuestStart()
    local pc = localPC()
    local a = valid(pc) and try(function() return pc:GetAddress() end)
    if not a then log("restoration sync: the host's memory starts, but no controller of ours -> not armed") return end
    rsync = { at = os.clock() }
    rsMemAt = os.clock()
    local shown, ns = {}, 0
    for _, e in ipairs(rsHbLevels()) do
        if try(function() return e.l:IsLevelVisible() end) == true then shown[e.p] = true; ns = ns + 1 end
    end
    rsHb = { at = os.clock(), shown = shown }
    log("restoration sync: " .. ns .. " level(s) shown here as the memory starts (unloaded once the memory runs if they are only hidden then)")
    vmCmd(string.format("memgate %X 1", a))
    log("restoration sync: the host's restoration memory starts -> our loading screen (as the host's) and our gate; ready is reported to the host")
end
-- (12-09 17:44 test: on his PC the level script's BeginPlay scene Memory_e02430_005 did not play; he saw the memory's segments that
-- only appear when someone comes close) the host sends the scenes its memory played during the gate; a guest plays the ones his
-- memory did not play, once his memory runs (READY) or the gate is over, still behind the loading screen
rsSeqWant, rsMemAt = nil, nil
function rsSeqSend()
    local names = {}
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.memseq", "r")
    if f then for l in f:lines() do if l ~= "" then names[#names + 1] = l end end; f:close() end
    if #names == 0 then log("restoration sync: our memory played no scene before its start") return end
    fsToGuests("CoopMemSeq:" .. table.concat(names, ","))
    log("restoration sync: the scenes our memory played before its start sent to the guests: " .. table.concat(names, ", "))
end
function rsSeqTick(mine)
    local w = rsSeqWant
    if not w then return end
    if os.clock() - w.at > 30 then rsSeqWant = nil; log("restoration sync: the host's start scenes not checked here (30 s without our memory ready)") return end
    if mine == 1 then return end
    rsSeqWant = nil
    local own = {}
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.memseq", "r")
    if f then for l in f:lines() do own[l] = true end; f:close() end
    for _, nm in ipairs(w.names) do
        if own[nm] then log("restoration sync: " .. nm .. " played here too")
        else
            local act
            for _, x in ipairs(FindAllOf("LevelSequenceActor") or {}) do if valid(x) and name(x) == nm then act = x; break end end
            local p = valid(act) and try(function() return act.SequencePlayer end) or nil
            local ok, e = false, "not found here"
            if valid(p) then ok, e = pcall(function() p:Play() end) end
            log("restoration sync: " .. nm .. " (the host's memory played it at its start) did not play here -> played now: " .. (ok and "ok" or ("NOT played: " .. tostring(e):sub(1, 100))))
        end
    end
end
-- (12-09, owner: "can we also make it so that the guest can request to start a memory? cause currently its greyed out for him")
-- guest_memory=1 on both PCs. (22:0x owner correction: the follow-up cutscene plays for everyone as with the host's restoration;
-- "same prerequisites" is only about the flags and rewards for another player with the same parts, D.)
-- After everyone agreed, his list's own RestoreItem() runs (his parts, his vestige, his story flags) but not its trip (CoopNative
-- "guestmem": a guest's own trip only ever ran on his PC); its memory goes to the host (string type 3), whose game makes the trip
-- with the restoration screen's own JumpToMemory on a component made for it (as its own restoration does) and the start runs as
-- with the host's restoration (restore_sync). The scene after his memory (his list's GetScenarioAfterMemoryResidue) goes along; the
-- host's game sets it as its own restoration does (MuseumUtilityManager:SetRelatedFlowDiagram) and plays it after the memory, and
-- his PC gets it as the host's story scene.
gmComp, gmTripWant = nil, nil
GM_COMP_CLASS = "/Game/UserInterface/HideoutMenu/BloodCodeRestoration/BP_BCRestorationUIComponent.BP_BCRestorationUIComponent_C"
function gmGuestRestore()
    local w = rvList()
    if not valid(w) then vmLog("guest memory: no restoration list open -> nothing restored"); votePopup("The restoration could not start: no list open"); return end
    local piece = try(function() return w.CurrentBloodCodePiece end)
    local info = piece and try(function() return piece.BloodCodePieceInfo end)
    local vest = info and try(function() return info.Vestige end)
    local comp = try(function() return w.CallerComponent end)
    local mem = (valid(comp) and vest) and try(function() return comp:GetMemoryResidueName(vest):ToString() end) or nil
    local after = (valid(comp) and vest) and try(function() return comp:GetScenarioAfterMemoryResidue(vest) end) or nil
    local afterPath = valid(after) and try(function() return after:GetFullName() end) or nil
    if afterPath then afterPath = afterPath:match("^%S+%s+(.+)$") or afterPath end
    vmLog("guest memory: our vestige " .. tostring(vest and valid(vest) and name(vest) or vest) .. " -> its memory " .. tostring(mem) ..
          ", the scene after it " .. tostring(afterPath))
    local hasMem = mem and mem ~= "" and mem ~= "None"
    if hasMem then vmCmd("guestmem 1") end
    local ok, e = pcall(function() w:RestoreItem() end)
    vmLog("guest memory: our list's own RestoreItem() (parts, vestige, our flags" .. (hasMem and "; its trip held back" or "") .. "): " .. (ok and "ok" or ("NOT run: " .. tostring(e):sub(1, 120))))
    if not ok then votePopup("The restoration could not start: " .. tostring(e):sub(1, 60)); return end
    if not hasMem then return end
    local n = fsStrSend(3, mem .. "|" .. (afterPath or ""))
    vmLog("guest memory: " .. mem .. " and its scene after it sent to the host (" .. tostring(n) .. " message(s)) -> the host's game makes the trip and plays that scene, we follow")
end
-- (12-09 23:1x owner: "the memory sequence is IDENTICAL regardless of who starts it, so why can't you just use the logic of the host
-- for starting the sequence? as though the host is the one who wanted to start it") his game restores nothing itself any more (his
-- own RestoreItem had made its own trip next to the host's in every round): it reads the chosen vestige's memory and follow-up
-- scene, closes its list the way RestoreItem does (StartClosing) and sends both to the host, whose game runs its own restoration
-- flow with them. His parts / vestige / flags come with D (whoever has the same parts and watched gets them).
function gmGuestRequest()
    local w = rvList()
    if not valid(w) then vmLog("guest memory: no restoration list open -> no request"); votePopup("The memory could not start: no list open"); return end
    local piece = try(function() return w.CurrentBloodCodePiece end)
    local info = piece and try(function() return piece.BloodCodePieceInfo end)
    local vest = info and try(function() return info.Vestige end)
    local comp = try(function() return w.CallerComponent end)
    local mem = (valid(comp) and vest) and try(function() return comp:GetMemoryResidueName(vest):ToString() end) or nil
    local after = (valid(comp) and vest) and try(function() return comp:GetScenarioAfterMemoryResidue(vest) end) or nil
    local afterPath = valid(after) and try(function() return after:GetFullName() end) or nil
    if afterPath then afterPath = afterPath:match("^%S+%s+(.+)$") or afterPath end
    if not mem or mem == "" or mem == "None" then vmLog("guest memory: this vestige has no memory -> no request"); return end
    local okc, ec = pcall(function() w:StartClosing(false, false) end)
    local n = fsStrSend(3, mem .. "|" .. (afterPath or "") .. "|" .. (rsVestPath(vest) or ""))
    vmLog("guest memory: " .. mem .. " (scene after it " .. tostring(afterPath and afterPath:match("%.([^%.]+)$")) .. ") sent to the host (" .. tostring(n) ..
          " message(s)); our list closed (" .. (okc and "ok" or tostring(ec):sub(1, 60)) .. "); the host's game starts it as its own restoration, nothing restored here")
end
-- (12-09 owner spec D: "if they had the vestige parts themselves and watched with, then they unlock/get the rewards of the vestige as
-- well. If they already had it, nothing happens.") After a restoration memory each PC looks at its own player: the vestige of that
-- memory (the restoration screen's own data: GetAllBloodCodeList -> GetBloodCodePieces -> Vestige / ResourceToRelease, matched by
-- GetMemoryResidueName), not owned yet and its parts there (HasResource) -> the restoration's own steps without its trip, as
-- RestoreItem does them: ConsumeResource, GainItem, SetGameProgress for each memory symbol, UpdateAllBloodCodeStatus - on a
-- restoration component made for it. Once no scene plays here any more (3 minutes at most). Whoever restored through the screen
-- already has it (RestoreItem ran) -> nothing.
rsRewardWant, rsMemName, rsHostMemName = nil, nil, nil
function rsMemOfList(w)
    local piece = try(function() return w.CurrentBloodCodePiece end)
    local info = piece and try(function() return piece.BloodCodePieceInfo end)
    local vest = info and try(function() return info.Vestige end)
    local comp = try(function() return w.CallerComponent end)
    local mem = (valid(comp) and vest) and try(function() return comp:GetMemoryResidueName(vest):ToString() end) or nil
    return mem, rsVestPath(vest)
end
function rsVestPath(v)
    local p = valid(v) and try(function() return v:GetFullName() end) or nil
    return p and (p:match("^%S+%s+(.+)$") or p) or nil
end
function rsArr(a)
    local out = {}
    if a == nil then return out end
    if type(a) == "table" then for _, x in ipairs(a) do out[#out + 1] = x end; return out end
    pcall(function() a:ForEach(function(_, el) out[#out + 1] = el:get() end) end)
    return out
end
function rsReward(memv)
    local mem, vestPath = tostring(memv):match("^([^|]*)|?(.*)$")
    mem = mem or memv
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local cls = StaticFindObject(GM_COMP_CLASS)
    if not valid(cls) then pcall(function() LoadAsset(GM_COMP_CLASS:match("^(.-)%.")) end); cls = StaticFindObject(GM_COMP_CLASS) end
    if not (valid(pc) and valid(me) and valid(cls)) then log("rewards: " .. mem .. " -> no controller, character or restoration component class here") return end
    local ok, comp = pcall(StaticConstructObject, cls, pc)
    if not (ok and valid(comp)) then log("rewards: " .. mem .. " -> the restoration component could not be made (" .. tostring(comp):sub(1, 100) .. ")") return end
    -- (12-10: GetAllBloodCodeList -> GetBloodCodePieces gave 0 pieces on both PCs: GetBloodCodePieces is an interface function the
    -- script cannot call on the article) the restoration screen's own list instead: GetAllRestorableBloodCodePieceInfoList(PersonageId)
    -- (WDT_RestorationList:GetAvailablePieceList; entries {BloodCodeArticle, BloodCodePieceInfo{Vestige, ResourceToRelease, ...}}), for
    -- every companion id, as we do not know which companion's list holds this vestige
    -- (12-10 10:44: the list came (his 2 pieces at id 4) but nothing matched; the entries were read after the iteration) each entry is
    -- read while the list is iterated, and every entry is logged (vestige, its memory name)
    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local vest, n, ids, seen, outcome, okc, rc, okg, rg, unreadable = nil, 0, {}, {}, nil, false, nil, false, nil, nil
    for id = 0, 31 do
        local arr = try(function() return comp:GetAllRestorableBloodCodePieceInfoList(id) end)
        local cnt = 0
        -- (12-10 10:55: ForEach found 0 - the list comes back as a Lua table here; 10:44 its entries did not match) both forms; each
        -- entry logged with the kinds of its parts
        -- (12-10 11:04: the table's entries were wrapped values: "userdata/nil/nil") unwrapped with :get() where they have it
        local function each(fn)
            if type(arr) == "table" then
                for _, e in ipairs(arr) do
                    local okg, g = pcall(function() return e:get() end)
                    fn((okg and g ~= nil) and g or e)
                end
            elseif arr ~= nil then pcall(function() arr:ForEach(function(_, el) fn(el:get()) end) end) end
        end
        if arr ~= nil then
            pcall(each, function(e)
                cnt = cnt + 1; n = n + 1
                if vest then return end
                local info = try(function() return e.BloodCodePieceInfo end)
                local v = info and try(function() return info.Vestige end)
                local vn = valid(v) and name(v) or nil
                if not vn then unreadable = (unreadable or 0) + 1 end
                local m = vn and try(function() return comp:GetMemoryResidueName(v):ToString() end) or nil
                if #seen < 8 then seen[#seen + 1] = string.format("%d:%s/%s/%s %s=%s", id, type(e), type(info), type(v), tostring(vn), tostring(m)) end
                if m == mem then
                    -- the parts data is part of this temporary list: checked and used right here
                    vest = v
                    local owned = valid(hlp) and try(function() return hlp:GetItemCount(me, v) end) or 0
                    if (owned or 0) > 0 then outcome = "owned"; return end
                    local res = try(function() return info.ResourceToRelease end)
                    local has = res and try(function() return comp:HasResource(res) end)
                    if not has then outcome = "noparts"; return end
                    okc, rc = pcall(function() return comp:ConsumeResource(res) end)
                    okg, rg = pcall(function() return comp:GainItem(v, 1) end)
                    outcome = "given"
                end
            end)
        end
        if cnt > 0 then ids[#ids + 1] = id .. ":" .. cnt end
        if vest then break end
    end
    log("rewards: " .. mem .. " -> restorable pieces seen: " .. table.concat(seen, ", "))
    -- (12-10 owner: "a small notice pops up on the top left when the guest or host finished watching a memory restoration they had no
    -- parts for") not in our list: owned already (nothing to say) or no parts (the notice)
    if not vest then
        local vo = (vestPath and vestPath ~= "") and StaticFindObject(vestPath) or nil
        local hlp0 = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local owned = valid(vo) and valid(hlp0) and (try(function() return hlp0:GetItemCount(me, vo) end) or 0) > 0
        -- (11:04: unreadable entries were taken for "no parts" and the notice came wrongly) only a sure "no parts" shows the notice
        local sure = not owned and not unreadable
        log("rewards: " .. mem .. " -> no vestige with this memory among our " .. n .. " restorable piece(s) (lists " .. table.concat(ids, " ") .. ")" ..
            (owned and "; we already have it" or unreadable and ("; " .. unreadable .. " of them could not be read -> no notice") or " -> no parts here"))
        if sure then pcall(hudNotice, "You had no parts for this vestige - the memory was not restored for you", 7) end
        return
    end
    if outcome == "owned" then log("rewards: " .. mem .. " -> we already have " .. name(vest) .. " (restored before) -> nothing") return end
    if outcome == "noparts" then
        log("rewards: " .. mem .. " -> we do not have the parts for " .. name(vest) .. " -> nothing")
        pcall(hudNotice, "You had no parts for this vestige - the memory was not restored for you", 7)
        return
    end
    local sym, nsym = {}, 0
    local asm = StaticFindObject("/Script/Extensions.Default__AppSaveManager")
    local syms = try(function() return comp:GetMemoryResidueAdditionSymbols(vest) end)
    local function setSym(x)
        nsym = nsym + 1
        local oks = valid(asm) and pcall(function() asm:SetGameProgress(x, pc, true) end)
        sym[#sym + 1] = tostring(try(function() return x:ToString() end) or x) .. (oks and "" or " (failed)")
    end
    if type(syms) == "table" then for _, x in ipairs(syms) do setSym(x) end
    elseif syms ~= nil then pcall(function() syms:ForEach(function(_, el) setSym(el:get()) end) end) end
    pcall(function() comp:UpdateAllBloodCodeStatus() end)
    log(string.format("rewards: %s -> we had the parts and watched: parts used %s, %s gained %s, %d memory symbol(s) set (%s)", mem,
        okc and tostring(rc) or ("ERROR " .. tostring(rc):sub(1, 60)), name(vest), okg and tostring(rg) or ("ERROR " .. tostring(rg):sub(1, 60)),
        nsym, table.concat(sym, ", "):sub(1, 160)))
end
function rsRewardTick()
    local w = rsRewardWant
    if not w then return end
    local now = os.clock()
    if now - w.at < 3 then return end
    local busy = false
    if now - w.at < 180 then
        local pc = localPC()
        local me = valid(pc) and try(function() return pc.Pawn end) or nil
        local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
        busy = not (valid(me) and name(me):find("BP_Player_C", 1, true)) or (valid(sm) and try(function() return sm:IsScenarioPlaying(me) end) == true)
        if not busy then for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do if valid(sp) and try(function() return sp:IsPlaying() end) then busy = true; break end end end
    end
    if busy then return end
    rsRewardWant = nil
    pcall(rsReward, w.mem)
end
function gmHostTrip(str)
    local mem, afterPath, vestPath = str:match("^([^|]*)|?([^|]*)|?(.*)$")
    mem = mem or str
    if not iniHas("guest_memory=1") then log("guest memory: the guest restored a vestige with memory " .. mem .. ", guest_memory=1 is not set here -> no trip") return end
    local pc = localPC()
    local cls = StaticFindObject(GM_COMP_CLASS)
    if not valid(cls) then pcall(function() LoadAsset(GM_COMP_CLASS:match("^(.-)%.")) end); cls = StaticFindObject(GM_COMP_CLASS) end
    if not (valid(pc) and valid(cls)) then log("guest memory: " .. mem .. " -> no controller or no restoration component class here, no trip"); return end
    -- the scene after his memory is set as the game's restoration sets its own (RestoreItem: only when it is a valid class)
    local mm = StaticFindObject("/Script/Extensions.Default__MuseumUtilityManager")
    local okr, er = false, "none sent"
    if afterPath and afterPath ~= "" then
        local ac = StaticFindObject(afterPath)
        if not valid(ac) then pcall(function() LoadAsset(afterPath:match("^(.-)%.[^%.]+$") or afterPath) end); ac = StaticFindObject(afterPath) end
        if not valid(ac) then okr, er = false, "class not found: " .. afterPath
        elseif not valid(mm) then okr, er = false, "no museum manager"
        else okr, er = pcall(function() mm:SetRelatedFlowDiagram(pc, ac) end) end
    end
    local ok, comp = pcall(StaticConstructObject, cls, pc)
    local ca = ok and valid(comp) and try(function() return comp:GetAddress() end) or nil
    if not ca then log("guest memory: " .. mem .. " -> the restoration component could not be made (" .. tostring(comp):sub(1, 120) .. "), no trip"); return end
    vmCmd(string.format("rootobj %X", ca))
    gmComp = { c = comp, a = ca, at = os.clock() }
    if iniHas("restore_sync=1") and iniHas("arrival_sync=1") then pcall(rsyncHostStart, mem, vestPath ~= "" and vestPath or nil) end
    local okj, ej = pcall(function() comp:JumpToMemory(FName(mem, 1)) end)
    log(string.format("guest memory: the guest's memory %s -> our trip with the restoration screen's own JumpToMemory on %s: %s (the scene after it, %s: %s)",
        mem, name(comp), okj and "started" or ("ERROR " .. tostring(ej):sub(1, 120)), tostring(afterPath ~= "" and afterPath:match("%.([^%.]+)$") or "-"),
        okr and "set as ours" or tostring(er):sub(1, 80)))
end
function gmTick()
    if gmTripWant then local m = gmTripWant; gmTripWant = nil; pcall(gmHostTrip, m) end
    if gmComp and os.clock() - gmComp.at > 60 then vmCmd(string.format("unrootobj %X", gmComp.a)); gmComp = nil end
    pcall(rsHbTick)
    pcall(rsModeTick)
    pcall(rsEndHoldTick)
    pcall(rsFlowTick)
    pcall(rsRewardTick)
end
function rvDecide(addr, yes, why)
    if rvConfirm then
        rvConfirm = false
        if yes and grRoleNow() ~= 3 and iniHas("guest_memory=1") then
            local okg, eg = pcall(gmGuestRequest)
            if not okg then vmLog("guest memory: ERROR " .. tostring(eg):sub(1, 160)) end
            return
        end
        if yes then
            if iniHas("restore_sync=1") and iniHas("arrival_sync=1") then
                local lw = rvList()
                local lm, lv = nil, nil
                if valid(lw) then lm, lv = rsMemOfList(lw) end
                pcall(rsyncHostStart, lm, lv)
            end
            -- the restoration list is still open with the chosen vestige: the game's own restoration runs now (parts, vestige, flags, memory)
            local w = rvList()
            local ok, e = false, "no restoration list open"
            if valid(w) then ok, e = pcall(function() w:RestoreItem() end) end
            vmLog("vote passed -> the list's own RestoreItem() runs: " .. (ok and "ok" or ("NOT run: " .. tostring(e):sub(1, 120))))
            if not ok then votePopup("The restoration could not start: " .. tostring(e):sub(1, 60)) end
        else
            vmLog("vote failed (" .. tostring(why) .. ") -> nothing restored, the parts stay")
            votePopup("Restoration cancelled" .. (why and (": " .. why) or ""))
        end
        return
    end
    -- (kit 254) the vote runs when "Restore vestiges" is chosen in a companion's menu; agreed -> CoopNative.memvotepass lets the next
    -- choice open the restoration (2 minutes), declined -> nothing is restored
    if yes then
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.memvotepass", "w")
        if f then f:write("1"); f:close() end
        vmLog("vote passed -> choosing Restore vestiges again opens the restoration (2 minutes)")
        votePopup("Everyone agreed: choose Restore vestiges again")
    else
        os.remove(WIN64 .. "\\plugins\\CoopNative.memvotepass")
        vmLog("vote failed (" .. tostring(why) .. ") -> no restoration")
        votePopup("Restoring a vestige is not possible now" .. (why and (": " .. why) or ""))
    end
end
function rvStart(addr, fromGuest, confirm)
    local guests = voteGuests()
    voteState = { rvote = true, fromGuest = fromGuest, dlg = addr, at = os.clock(), yes = 0, need = #guests }
    local who = fromGuest and (ptName(voteFrom) or votePlayerName(guests[1])) or votePlayerName(localPC())
    local text = (who or "Your partner") .. ((rvConfirm or confirm) and " wants to start a memory." or " wants to restore a vestige and watch its memory together.")
    -- (the restorer's own menu shows the game's "unavailable in multiplayer" notice once while the others are asked)
    log("memory vote: " .. (fromGuest and "the guest wants" or "we want") .. " to restore a vestige; " .. #guests .. " answer(s) needed")
    if #guests == 0 then votePass(); return end
    voteSendAll(string.format("CoopVote:-1,-1,%d,%s", fromGuest and 1 or 0, text))
    if fromGuest then voteOpenDialog(text) else votePopup("Waiting for your partner to agree to watch the memory") end
end
function rvTick()
    local path = WIN64 .. "\\plugins\\CoopNative.memvotereq"
    local f = io.open(path, "r")
    if not f then return end
    local s = f:read("*l") or ""; f:close(); os.remove(path)
    local gs = appGS()
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    if rvMine and os.clock() - rvMine.at < 35 then return end   -- already asking
    -- (12-09 owner spec) "confirm" = CoopNative answered the restoration confirm's Yes with No for now (vestige_vote_confirm=1): the
    -- memory is about to start, everyone is asked "<name> wants to start a memory"; all yes -> the list's own RestoreItem()
    rvConfirm = s:find("confirm", 1, true) ~= nil
    if isHost then
        if voteState then vmLog("restoration chosen while another vote runs -> not now"); rvDecide(nil, false, "another vote is running"); return end
        rvMine = { at = os.clock() }
        vmLog(rvConfirm and "restoration confirmed -> everyone is asked before its memory starts" or "Restore vestiges chosen -> everyone is asked first")
        rvStart(nil, false)
    else
        rvMine = { at = os.clock() }
        voteMineAt = os.clock()
        vmLog("Restore vestiges chosen -> the host asks everyone first (" .. tostring(fsToHost(23, rvConfirm and 2 or 1)) .. ")")
        votePopup("Waiting for the others to agree to watch the memory")
    end
end
-- Partner vote (partner_vote=1; owner 11-26, one shared partner: "x player wants to switch to x partner" and the others accept, like the
-- teleport vote). CoopNative keeps a chosen partner change (a dialog choice or the partner menu) from running and writes
-- CoopNative.partnerreq "<type> <1 = we are a guest>"; the host asks everyone; on yes the host's game does the change the way its own
-- talk with Louis did (11-26 19:18:43): SetBuddy(our character, type) -> BuddyInstanceDestroy -> RemoveBuddyVolatileSave -> BuddySpawn.
-- Forced story changes are not held. Guests send their wish as kind 28 (type).
PARTNER_NAMES = { [0] = "Louis", "Yakumo", "Io", "Mia", "Jack", "Eva", "Oliver", "Mia", "Jack", "Louis", "Louis", "Louis" }
pvAt, pvMenuAt = -1000, -1000
function partnerName(ty) return PARTNER_NAMES[ty] or ("partner " .. tostring(ty)) end
function pvStart(ty, fromGuest, story)
    local guests = voteGuests()
    voteState = { pvote = true, ptype = ty, pstory = story, fromGuest = fromGuest, at = os.clock(), yes = 0, need = #guests }
    local who = fromGuest and (ptName(voteFrom) or votePlayerName(guests[1])) or votePlayerName(localPC())
    local text = (who or "Your partner") .. " wants " .. partnerName(ty) .. " as the partner."
    log("partner vote: " .. (fromGuest and "the guest wants " or "we want ") .. partnerName(ty) .. " (type " .. ty .. "); " .. #guests .. " answer(s) needed")
    if #guests == 0 then votePass(); return end
    voteSendAll(string.format("CoopVote:-1,-1,%d,%s", fromGuest and 1 or 0, text))
    if fromGuest then voteOpenDialog(text) else votePopup("Waiting for your partner to agree to " .. partnerName(ty) .. " as the partner") end
end
-- (11-26 19:43) the chooser's own scene stops right after SetBuddy (the guest's screen stayed black; on the host it would go on and set
-- the story flag even when the others say no). So the scene that asked is ended with the game's own abort (ScenarioActor:SetAbortOnce
-- CancelButton; ScenarioManager:FinishScenario 2 s later if it still runs), and on yes the host's world gets the whole outcome: the
-- swap, the scene's flag DecideBuddy (the only flag the host's own Louis scene changed, 19:44:10) and a story reload, so the
-- "Stranger" leaves too. On no nothing changes and the offer stays.
pvScene = nil
function pvAbortScene(addr)
    local sa = findByAddress("ScenarioActor", addr)
    if not sa then return false end
    local ok, e = pcall(function() sa:SetAbortOnce(0) end)
    pvScene = { sa = sa, addr = addr, at = os.clock() }
    log("partner vote: the scene that asked (" .. name(sa) .. ") ended with SetAbortOnce(CancelButton) " .. (ok and "ok" or tostring(e):sub(1, 60)))
    return true
end
function pvSceneTick()
    local s = pvScene
    if not s or os.clock() - s.at < 2 then return end
    pvScene = nil
    -- (11-26 20:22) the scene raised a loading screen before SetBuddy that only its own end (after the spawn) lifts: lift it
    local me = try(function() return localPC().Pawn end)
    local ma = valid(me) and try(function() return me:GetAddress() end)
    if ma then vmCmd(string.format("partnerunfade %X %X", ma, s.addr or 0)); log("partner vote: our loading screen is lifted (the scene that raised it was ended)") end
    -- (11-26 20:32) the scene had also locked our input right before SetBuddy (SetTemporaryInputMask); its own end would have cleared it
    local pc = localPC()
    local okm, em = pcall(function() pc:ClearAllTemporaryInputMask() end)
    log("partner vote: the scene's input lock cleared (ClearAllTemporaryInputMask) " .. (okm and "ok" or tostring(em):sub(1, 80)))
    if not valid(s.sa) then log("partner vote: the scene is gone"); return end
    -- (11-27 08:20) after ChangeBuddy the Louis talk ends only from the host's spawn event (OnSpawnPlayer -> JumpToSequence Complete),
    -- so nothing read its abort flag again: the scene stayed alive, its End (ClearTemporaryInputMask Scenario + FinishScenario) never
    -- ran, and the game still counted a scene as playing (the guest could open doors and chests through our prompts, but no longer
    -- rest at a Mistle). It is now ended the game's own way: JumpToSequence("Abort") runs its Abort -> End sequences; if a scene still
    -- counts as playing 1 s later, ScenarioManager:FinishScenario(the scene), as its End does.
    local ab = try(function() return s.sa:IsAborted() end)
    local okj, ej = pcall(function() s.sa:JumpToSequence(FName("Abort")) end)
    log("partner vote: the scene is still there (aborted " .. tostring(ab) .. ") -> its own Abort sequence (JumpToSequence) " .. (okj and "ok" or tostring(ej):sub(1, 60)))
    pvSceneEnd = { sa = s.sa, at = os.clock() }
end
pvSceneEnd = nil
function pvSceneEndTick()
    local e = pvSceneEnd
    if not e or os.clock() - e.at < 1 then return end
    pvSceneEnd = nil
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    local ctx = valid(e.sa) and e.sa or appGS()
    local playing = try(function() return sm:IsScenarioPlaying(ctx) end)
    if playing ~= true then log("partner vote: the scene has ended (its own End ran; scene playing " .. tostring(playing) .. ")"); return end
    local ok, r = pcall(function() return sm:FinishScenario(ctx) end)
    log("partner vote: a scene still counts as playing 1 s after the Abort sequence -> FinishScenario " .. (ok and tostring(r) or tostring(r):sub(1, 60)) ..
        ", now playing " .. tostring(try(function() return sm:IsScenarioPlaying(ctx) end)))
end
function pvStoryOutcome(me)
    local sm = StaticFindObject("/Script/Extensions.Default__AppSaveManager")
    local was = try(function() return sm:CheckGameProgress("DecideBuddy", me) end)
    local ok = was == true or pcall(function() sm:SetGameProgress("DecideBuddy", me, true) end)
    local n = 0
    for _, l in ipairs(FindAllOf("ScenarioProgressLoader") or {}) do if valid(l) and pcall(function() l:ReloadProgress() end) then n = n + 1 end end
    log("partner vote: story outcome in our world: DecideBuddy " .. (was == true and "was already set" or (ok and "set" or "FAILED")) .. ", " .. n .. " story loader(s) reloaded")
end
-- (11-26 20:22: "two louis") the host's own scene hides the NPC who joins (BP_ScenarioChara_St02_Louis_172 went to V0 at 18:48:17, its
-- progress visibility); the same here for the visible story characters named like the new partner within 60 m of a player. The
-- visibility mirror passes it to the guests.
function pvHideJoiner(ty)
    local pn = partnerName(ty)
    local pls = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do local l = valid(p) and try(function() return p:K2_GetActorLocation() end); if l then pls[#pls + 1] = l end end
    local hid = {}
    for _, q in ipairs(FindAllOf("Character") or {}) do
        local n = valid(q) and name(q) or ""
        if n:find("ScenarioChara", 1, true) and n:find(pn, 1, true) and try(function() return q.bProgressVisibility end) == true then
            local l = try(function() return q:K2_GetActorLocation() end)
            local near = false
            for _, pl in ipairs(pls) do if l and (l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2 < 6000 * 6000 then near = true end end
            if near and pcall(function() q:SetProgressVisibility(false) end) then hid[#hid + 1] = n end
        end
    end
    log("partner vote: " .. pn .. "'s story character in our world hidden as its scene does: " .. (#hid > 0 and table.concat(hid, ", ") or "none found near"))
end
function pvApply(ty, story)
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local me = try(function() return localPC().Pawn end)
    if not valid(me) or not valid(helper) then log("partner vote: no character, nothing changed"); return end
    local a, ea = pcall(function() helper:SetBuddy(me, ty) end)
    local b, eb = pcall(function() helper:BuddyInstanceDestroy(me) end)
    local c, ec = pcall(function() helper:RemoveBuddyVolatileSave(me) end)
    local d, ed = pcall(function() helper:BuddySpawn(me) end)
    local function r(ok, e) return ok and "ok" or ("FAILED " .. tostring(e):sub(1, 60)) end
    log("partner vote: " .. partnerName(ty) .. " becomes the partner: SetBuddy " .. r(a, ea) .. ", BuddyInstanceDestroy " .. r(b, eb) ..
        ", RemoveBuddyVolatileSave " .. r(c, ec) .. ", BuddySpawn " .. r(d, ed) .. ", now " .. tostring(try(function() return helper:GetBuddy(me) end)))
    if story then pcall(pvStoryOutcome, me); pcall(pvHideJoiner, ty) end
    votePopup(partnerName(ty) .. " is the partner now")
end
-- Story audit (11-27): Memory_e01900 (the vestige after Oliver Collins) is the only memory with this intro. Every frame until it passes,
-- its ReceiveTick calls CheckPlayer = CharacterHelper:GetHostActor -> ScenarioCharacterIF:IsPrepared (the HOST's character), then
-- BindPlayer binds the LOCAL pawn into the "ex" sequence (capsule collision off, animation mode 2, movement mode saved and restored
-- by UnbindPlayer when the sequence stops). On the guest the check reads his copy of the host's character, which the memory start
-- re-spawns (11-26 20:37:24 crash in CheckPlayer -> IsPrepared, bad pointer), and the binding moves his server-owned character
-- ("stuck in the air"). guest_memory_intro_skip=1: while his memory window is open, the guest marks the check as passed
-- (bPlayerValidity = true) so CheckPlayer, BindPlayer and the intro sequence never run there; the memory goes on as after the intro.
-- If the binding already happened, UnbindPlayer restores his character first.
mintroDone = {}
function memIntroGuestTick()
    if not iniHas("guest_memory_intro_skip=1") then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.guestmem", "r"); if not f then return end
    local w = f:read("*l"); f:close()
    if w ~= "1" then return end
    for _, m in ipairs(FindAllOf("Memory_e01900_C") or {}) do
        local a = valid(m) and try(function() return m:GetAddress() end)
        if a and not mintroDone[a] then
            mintroDone[a] = true
            local was = try(function() return m.bPlayerValidity end)
            local bound = try(function() return m.bBinding end)
            local un = bound == true and pcall(function() m:UnbindPlayer() end)
            if bound == true then pcall(function() m.bBinding = false end) end
            -- (11-27 08:25) UnbindPlayer has no guard: when the intro sequence stops (its OnStop -> OnExStopped, e.g. at a skip) it
            -- writes back what BindPlayer saved. With the binding skipped nothing was saved, so it would give his character a zero
            -- mesh transform (scale 0), no collision and movement "None". The saved values are filled from his character now, so
            -- that write-back changes nothing: mesh transform and animation mode as they are, collision as it is (query and physics
            -- if off), movement Walking.
            local pawn = try(function() return localPC().Pawn end)
            local mesh = valid(pawn) and try(function() return pawn.Mesh end)
            local cap = valid(pawn) and try(function() return pawn.CapsuleComponent end)
            local filled = {}
            if valid(mesh) then
                local tr = try(function() return mesh:GetRelativeTransform() end)
                if tr and pcall(function() m.MeshTransform = tr end) then filled[#filled + 1] = "mesh transform" end
                local am = try(function() return mesh:GetAnimationMode() end)
                if am and pcall(function() m.AnimationMode = am end) then filled[#filled + 1] = "animation mode " .. tostring(am) end
            end
            local ce = valid(cap) and try(function() return cap:GetCollisionEnabled() end) or nil
            if ce == nil or ce == 0 then ce = 3 end
            if pcall(function() m.CollisionEnabled = ce end) then filled[#filled + 1] = "collision " .. tostring(ce) end
            if pcall(function() m.MovementMode = 1 end) then filled[#filled + 1] = "movement Walking" end
            local sc = try(function() return m.MeshTransform.Scale3D.X end)
            local ok = pcall(function() m.bPlayerValidity = true end)
            log("memory intro (guest): " .. name(m) .. " host-character check " .. (was == true and "had already passed" or "marked as passed") ..
                (bound == true and (", binding undone " .. tostring(un)) or ", not bound") .. " (" .. tostring(ok) .. "); unbind values filled: " ..
                (#filled > 0 and table.concat(filled, ", ") or "none") .. " (mesh scale now " .. tostring(sc) .. ")")
        end
    end
end
-- (11-27) e01803 (after Oliver Collins) puts every PC into walk-only (no dash / attack / step / field menu) and only e01806 (the
-- vestige scene) lifts it, right before its PlayMemoryResidue. A guest whose own vestige scene does not run kept it. With
-- guest_walk_release=1 the guest lifts it the same way when the host's memory starts (relay CoopMemoryStart).
function guestWalkRelease()
    if not iniHas("guest_walk_release=1") then return end
    local mine = try(function() return localPC().Pawn end)
    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not valid(mine) or not valid(hlp) then log("walk release (guest): no character / helper"); return end
    local ok, e = pcall(function() hlp:ClearRestrictedActionInBaseInfo(mine) end)
    log("walk release (guest): the host's memory started -> action limits lifted as the vestige scene does (" .. (ok and "ok" or tostring(e):sub(1, 80)) .. ")")
end
-- (11-27) blood-code prompt sync (scene_busy_wait=1): while our blood-code scene runs (BP_ScenarioGetBC, the black screen with the
-- "blood code acquired" prompt that goes on only when this player presses continue), the other player's game is told every second
-- (guest -> host: kind 30; host -> guests: ClientMessage CoopBusy:1), once more with 0 when it ends. Its CoopNative then keeps the
-- next cutscene's start waiting (the game's own "both ready" sync) until we are through. CoopNative.waiting -> a message here.
-- (11-27, coop_keep=1) our character died: CoopNative blocks the game's death end of co-op for 60 s (the group respawn brings us back)
mdLast = nil
function myDeathTick()
    if not iniHas("coop_keep=1") then return end
    local p = try(function() return localPC().Pawn end)
    if not valid(p) then return end
    local a = try(function() return p:GetAddress() end)
    local h = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if a and a ~= mdLast and try(function() return h:IsDeath(p) end) == true then
        mdLast, mdAt = a, os.clock()
        vmCmd("mydeath")
        log("coop keep: our character died -> the game's death end of co-op is blocked for 60 s")
        pcall(lostFightCheck, p, h)
    end
end
busyAt, busySent, waitShown = -1000, nil, nil
os.remove(WIN64 .. "\\plugins\\CoopNative.waiting")   -- (11-27) a file from the last run showed the message at the title
function busyTick()
    if not iniHas("scene_busy_wait=1") then return end
    local now = os.clock()
    if now - busyAt < 1 then return end
    busyAt = now
    local gs = appGS()
    if not valid(gs) then return end
    local isHost = try(function() return gs.Role end) == 3
    local mine = false
    -- (11-27 09:50) only our OWN blood-code scene (Role 3): his game also has a network copy of the host's (Role 1), which made
    -- the host wait for its own scene
    for _, s in ipairs(FindAllOf("BP_ScenarioGetBC_C") or {}) do if valid(s) and try(function() return s.Role end) == 3 then mine = true; break end end
    if mine or busySent == true then
        local v = mine and 1 or 0
        -- (11-28) our blood code screen is closed and CoopNative holds its closing fade for the other player's: report 2 (not busy)
        if mine then local bf = io.open(WIN64 .. "\\plugins\\CoopNative.bcend", "r"); if bf then bf:close(); v = 2 end end
        if isHost then
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then pcall(function() c:ClientMessage("CoopBusy:" .. v, FName("None"), 0) end) end
            end
        else
            pcall(fsToHost, 30, v)
        end
        if busySent ~= mine then log("blood-code sync: our blood-code scene " .. (mine and "runs -> the other player's next cutscene waits for us" or "has ended -> told the other player")) end
        if mine then busyEndAt, guestWaitLogged = nil, nil elseif busySent == true then busyEndAt = now end
        busySent = mine
    end
    -- (11-29 20:12, owner: "guest still doesnt get the waiting for other players when pressing ok on the blood code prompt") only the
    -- host's game holds (its closing fade, detour_fw_update v2); his stands after his own prompt until the host's next cutscene. While
    -- the host's reports (CoopBusy:1, every second) say its prompt is still open, the same message shows here, again every 2 s
    if not isHost and busyEndAt then
        local hostOpen = hostBusyV == 1 and now - (hostBusyAt or -1000) < 2.5
        if hostOpen and now - busyEndAt < 180 then
            if now - (guestWaitShownAt or -1000) >= 2 then
                guestWaitShownAt = now
                votePopup("Waiting for the other player to continue", 2.0)
                if not guestWaitLogged then guestWaitLogged = true; log("blood-code sync: our prompt is closed, the host's is still open -> 'Waiting for the other player' shown here") end
            end
        else
            if guestWaitLogged then log("blood-code sync: the host's prompt is closed too -> our message ends") end
            busyEndAt, guestWaitLogged = nil, nil
        end
    end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.waiting", "r")
    if f then
        local w = f:read("*l") or ""; f:close()
        if w ~= waitShown then waitShown = w; votePopup("Waiting for the other player to continue"); log("blood-code sync: waiting for the other player (message shown)") end
    end
end
ptsAt, ptsLast = -1000, nil
stTalkDone = {}
-- (11-29 10:30, owner: the notice "appears at the very start and is still in the middle instead of on the top left ... it really
-- should just be like how 'sending distress signal' is placed") the notice comes when the story conversation is over (its scene actor
-- is gone), as the game's active-user message (WDT_NetworkIndicator's WDT_ActiveUserMessage, the top-left line); ShowNetworkMessage
-- (WDT_Message) drew the box in the middle
stTalkOpen = {}
function stFlag(sym)
    local sa = StaticFindObject("/Script/Extensions.Default__ScenarioActor")
    local pc = localPC()
    if not (valid(sa) and valid(pc)) then return nil end
    return try(function() return sa:GetProgressFlag(pc, sym) end)
end
stFlagsSet, stNoticed = {}, {}
-- (11-29 14:30) the story points of story conversations HE started (io_talk_e02150 -> e02150); only these can bring the notice
stTalkSyms = {}
-- (11-29 13:40, after the solo study) the story notice, v3. The game keeps its main story as 195 ordered symbols (DT_ProgressSymbol,
-- CoopProgress's main_progress.txt); each story conversation sets its own symbol at its end (solo: io_talk_e02150 -> SetProgressFlag
-- "e02150" 13:36:17, Louis's next talk unlocked 4 s later). In co-op the story is the host's: on the guest that call changes nothing
-- (11:16:28 his set, his flag came only with the host's at 11:17:09) and his flags mirror the host's. So: when his game sets a MAIN story
-- symbol (CoopNative.flagset, the game's own call) that is not set on his PC (= the host has not reached it), the host continues the story
-- from here. Shown at that moment, once per symbol, in the multiplayer indicator's line (hudNotice), never as a box.
stMain, stMainN = nil, 0
function stMainLoad()
    if stMain then return end
    stMain = {}
    local f = io.open(WIN64 .. "\\ue4ss\\Mods\\CoopProgress\\main_progress.txt", "r")
    if not f then log("story notice: main_progress.txt not found (CoopProgress) -> no main story list") return end
    for line in f:lines() do
        local sym = line:match("^[^#][^\t]*\t([^\t\r\n]+)")
        if sym then stMainN = stMainN + 1; stMain[sym] = stMainN end
    end
    f:close()
    log("story notice: " .. stMainN .. " main story symbols known")
end
-- the multiplayer indicator's line (where "Sending a distress signal..." shows): our text for a few seconds, then what was there before
hudNoticeState, hudOurTexts, hudLastOriginal = nil, {}, nil
function hudNotice(msg, secs)
    -- (11-29 23:35-23:55, owner: "the message on the top left still doesnt appear and never did"; "It should appear on the top left where the
    -- message 'A distress signal will be sent to other revenants' appears") three WDT_MultiplayIndicator exist; the one on screen is the one
    -- inside WDT_NetworkIndicator (it held "Sending a distress signal..." and a parent of it was hidden during the session: "shown false"),
    -- while the earlier code wrote into another one. The game's ShowMultiplayIcon cannot be called from here (UE4SS: "Tried storing
    -- reference to a Lua table"). So: that indicator's text, and for the notice its hidden parents (and a transparent one) shown; afterwards
    -- text, visibilities and opacities go back exactly as they were.
    -- (11-30 00:05: no indicator's full name held WDT_NetworkIndicator_C) the one on screen: its widget chain (GetParent up to the top)
    -- ends in a user widget (outer of the tree's outer) that is in the viewport; every candidate is logged once
    local real, realOwner
    local diag = {}
    for _, w in ipairs(FindAllOf("WDT_MultiplayIndicator_C") or {}) do
        if valid(w) and not name(w):find("Default__", 1, true) then
            local top, steps = w, 0
            while steps < 16 do
                local p = try(function() return top:GetParent() end)
                if not valid(p) then break end
                top, steps = p, steps + 1
            end
            local owner = try(function() return top:GetOuter():GetOuter() end)
            local inVp = (valid(owner) and try(function() return owner:IsInViewport() end) == true) or try(function() return w:IsInViewport() end) == true
            diag[#diag + 1] = string.format("%s [top %s, owner %s, in viewport %s]", tostring(try(function() return w:GetFullName() end)):sub(1, 140),
                name(top), valid(owner) and name(owner) or "-", tostring(inVp))
            if inVp and not real then real, realOwner = w, owner end
        end
    end
    if not hudDiagDone then hudDiagDone = true; log("story notice: multiplayer indicators: " .. table.concat(diag, " || ")) end
    local rtb = valid(real) and try(function() return real.NetworkStateText end) or nil
    -- (11-30 00:20, owner: "the notice shouldnt be persistent. it should only show up for like 2-3 seconds") 3 s at most; a notice that
    -- comes while one is showing keeps the line's real original text and parents (the second one had taken our first text as the
    -- original and put it back for good)
    secs = math.min(secs or 3, 3)
    if valid(rtb) then
        -- (11-30 22:26, owner: the host's notice "is also still permanently there") the overlap check compared two Lua wrappers of the same
        -- widget (never equal), so the second notice took the first one's text as the original and put it back for good: compared by
        -- address now, and a text we wrote ourselves is never taken as the original
        local prev = hudNoticeState
        local addr = try(function() return real:GetAddress() end)
        local cur = try(function() return rtb:GetText():ToString() end) or ""
        local st = { w = real, addr = addr, tb = rtb, until_ = os.clock() + secs, msg = msg, chain = {},
            text = cur, tvis = try(function() return rtb:GetVisibility() end) }
        if prev and prev.chain and prev.addr and prev.addr == addr then st.text, st.tvis, st.chain = prev.text, prev.tvis, prev.chain
        elseif hudOurTexts[cur] then st.text = hudLastOriginal or "" end
        hudOurTexts[msg] = true
        if not hudOurTexts[st.text] then hudLastOriginal = st.text end
        local ok1 = pcall(function() rtb:SetText(FText(msg)) end)
        if st.tvis == 1 or st.tvis == 2 then pcall(function() rtb:SetVisibility(4) end) end
        -- (11-30 22:25, guest: logged as set on the on-screen indicator, "nothing hidden", but he saw nothing) the chain of parents ends at
        -- the widget tree's root; the user widget that owns the tree (WDT_NetworkIndicator, the one in the viewport) has its own visibility
        -- and opacity and was never looked at: it is part of the chain now, and every element's state is logged with the notice
        -- (11-30 23:05, owner: he still saw nothing) the guest's game ran WDT_MultiplayIndicator.HideMultiplayIcon when he joined, which
        -- collapses its MultiplayIcon (the box that holds the text, story/code WDT_MultiplayIndicator.txt); the chain started above the
        -- indicator and never saw it. Now: the text and its own parents inside the indicator, MultiplayIcon, then the indicator upwards
        local list, steps, shown, seen, have = {}, 0, {}, {}, {}
        local function add(w)
            local wa = valid(w) and try(function() return w:GetAddress() end)
            if wa and not have[wa] then have[wa] = true; list[#list + 1] = w end
        end
        local y = rtb
        while valid(y) and steps < 12 do steps = steps + 1; add(y); y = try(function() return y:GetParent() end) end
        add(try(function() return real.MultiplayIcon end))
        steps = 0
        local x = real
        while valid(x) and steps < 12 do steps = steps + 1; add(x); x = try(function() return x:GetParent() end) end
        if valid(realOwner) then add(realOwner) end
        for _, x in ipairs(list) do
            local v = try(function() return x:GetVisibility() end)
            -- (11-30 22:50: GetRenderOpacity answered nil for every element on the guest; UE 4.18 has no getter) the property itself
            local op = try(function() return x:GetRenderOpacity() end) or try(function() return x.RenderOpacity end)
            if type(op) ~= "number" then op = nil end
            local xa = try(function() return x:GetAddress() end)
            local e = { x = x, xa = xa, v = v, op = op }
            seen[#seen + 1] = name(x) .. "(" .. tostring(v) .. "/" .. (type(op) == "number" and string.format("%.2f", op) or tostring(op)) .. ")"
            if v == 1 or v == 2 then pcall(function() x:SetVisibility(4) end); e.changed = true end
            if type(op) == "number" and op < 0.1 then
                if not pcall(function() x:SetRenderOpacity(1.0) end) then pcall(function() x.RenderOpacity = 1.0 end) end
                e.opChanged = true
            end
            if e.changed or e.opChanged then
                local known = false
                for _, k in ipairs(st.chain) do if k.xa and k.xa == xa then known = true end end
                if not known then st.chain[#st.chain + 1] = e end
                shown[#shown + 1] = name(x)
            end
        end
        hudNoticeState = st
        log(string.format("story notice: '%s' in the on-screen multiplayer line %s (set %s; shown for it: %s; was '%s'; chain %s)", msg, name(real), tostring(ok1),
            #shown > 0 and table.concat(shown, ", ") or "nothing hidden", st.text, table.concat(seen, " < ")))
        return ok1
    end
    local pick
    for _, w in ipairs(FindAllOf("WDT_MultiplayIndicator_C") or {}) do
        if valid(w) and not name(w):find("Default__", 1, true) and valid(try(function() return w.NetworkStateText end)) then
            if try(function() return w:IsVisible() end) then pick = w; break end
            pick = pick or w
        end
    end
    if not pick then log("story notice: no multiplayer indicator here -> notice not shown") return false end
    local tb = pick.NetworkStateText
    local st = { w = pick, tb = tb, until_ = os.clock() + (secs or 6), msg = msg,
        text = try(function() return tb:GetText():ToString() end) or "", tvis = try(function() return tb:GetVisibility() end), wvis = try(function() return pick:GetVisibility() end) }
    local ok1 = pcall(function() tb:SetText(FText(msg)) end)
    pcall(function() tb:SetVisibility(4) end)
    if not try(function() return pick:IsVisible() end) then pcall(function() pick:SetVisibility(4) end) end
    hudNoticeState = st
    log(string.format("story notice: '%s' in the multiplayer indicator %s (set %s, now shown %s; was '%s')", msg, name(pick), tostring(ok1),
        tostring(try(function() return pick:IsVisible() end)), st.text))
    return ok1
end
function hudNoticeTick()
    local st = hudNoticeState
    if not st or os.clock() < st.until_ then return end
    hudNoticeState = nil
    if st.chain then
        if valid(st.tb) and try(function() return st.tb:GetText():ToString() end) == st.msg then
            pcall(function() st.tb:SetText(FText(st.text)) end)
            if st.tvis then pcall(function() st.tb:SetVisibility(st.tvis) end) end
        end
        for _, e in ipairs(st.chain) do
            if valid(e.x) then
                if e.changed and e.v then pcall(function() e.x:SetVisibility(e.v) end) end
                if e.opChanged and e.op then if not pcall(function() e.x:SetRenderOpacity(e.op) end) then pcall(function() e.x.RenderOpacity = e.op end) end end
            end
        end
        log("story notice: the on-screen multiplayer line back as it was ('" .. tostring(st.text) .. "', " .. #st.chain .. " parent(s) put back)")
        return
    end
    if valid(st.tb) and try(function() return st.tb:GetText():ToString() end) == st.msg then
        pcall(function() st.tb:SetText(FText(st.text)) end)
        if st.tvis then pcall(function() st.tb:SetVisibility(st.tvis) end) end
    end
    if valid(st.w) and st.wvis then pcall(function() st.w:SetVisibility(st.wvis) end) end
    log("story notice: the multiplayer indicator has its own text again")
end
-- his latest main story position from CoopProgress's journal (on the guest it follows the host's synced symbols)
function stJournalPos()
    local f = io.open(WIN64 .. "\\ue4ss\\Mods\\CoopProgress\\journal.txt", "rb")
    if not f then return nil end
    local size = f:seek("end") or 0
    f:seek("set", math.max(0, size - 16384))
    local tail = f:read("*a") or ""
    f:close()
    local pos
    for n in tail:gmatch("\tPOSITION\t(%d+)/") do pos = tonumber(n) end
    return pos
end
-- (11-29 22:00, owner: "sounds good, let's go with that") story_mode=host, the conversation gate. A story conversation of the host's
-- sets a main story point (Io -> e02150); CoopProgress used to hand it to the guest within 10 s, so his Io was "done" before he heard it.
-- Host: a main story point its game sets while one of its own conversations runs (a _talk scene of Role 3 seen in the last 2 s) goes to
-- the guests as CoopTalkPt:<symbol>:<npc>, before CoopProgress's own sync (0.5 s vs 2 / 10 s). Guest: the point is held
-- (plugins\CoopProgress.hold; CoopProgress collects the host's story changes meanwhile and applies them in order once it is gone) and a
-- Yes/No box asks: hear it yourself (yes: his NPCs keep their lines; a reminder top left every 90 s) or catch up now (no). Released when
-- his own game sets the same point and his conversation is over, when he says no, or when a shared story scene is over (what he has
-- seen then is past that point). All held points go together (the story line is ordered). Everyday talks (non-main flags) are not held.
sgHolds, sgTalkSeen, sgHostSent, sgSceneRel, sgRemindAt, sgSkip, sgWasInHb = {}, nil, {}, nil, -1000, false, nil
os.remove(WIN64 .. "\\plugins\\CoopProgress.hold")
os.remove(WIN64 .. "\\plugins\\CoopNative.scenegate")
os.remove(WIN64 .. "\\plugins\\CoopNative.talkoverride")
os.remove(WIN64 .. "\\plugins\\CoopNative.heldsyms")
os.remove(WIN64 .. "\\plugins\\CoopNative.sceneallow")
os.remove(WIN64 .. "\\plugins\\CoopNative.sceneblocked")
function sgNpc(npc) return (npc and npc ~= "?" and (npc:sub(1, 1):upper() .. npc:sub(2))) or "a story character" end
function sgWriteHold()
    if grRoleNow() ~= 3 then pcall(fsToHost, 43, #sgHolds); sgReportAt = os.clock(); pcall(sgWriteHeld) end
    local p = WIN64 .. "\\plugins\\CoopProgress.hold"
    if #sgHolds == 0 then os.remove(p); return end
    local f = io.open(p, "w")
    if not f then log("story gate: hold file not writable -> nothing held"); return end
    for _, h in ipairs(sgHolds) do f:write(h.sym .. "\t" .. h.npc .. "\t" .. (h.idx and "main" or "flag") .. "\n") end
    f:close()
end
function sgRelease(why)
    if #sgHolds == 0 then return end
    local list = {}
    for _, h in ipairs(sgHolds) do list[#list + 1] = h.sym .. " (" .. sgNpc(h.npc) .. ")" end
    sgHolds, sgSceneRel, sgSkip = {}, nil, false
    sgWriteHold()
    log("story gate: caught up with the host (" .. why .. "): " .. table.concat(list, ", "))
    pcall(hudNotice, "Caught up with the host's story", 5)
end
-- (11-29 23:35, owner: "for Io, pressing accept seemed to have skipped it instead of kept it") 23:26:07 yes on Io's box (held), 23:26:36
-- no on the next box (Louis normal23): sgRelease let EVERYTHING go, Io's e02150 too. A "no" now releases only its own conversation.
function sgReleaseGroup(group, why)
    local keep, gone = {}, {}
    for _, h in ipairs(sgHolds) do
        if (h.talk or h.sym) == group then gone[#gone + 1] = h.sym .. " (" .. sgNpc(h.npc) .. ")" else keep[#keep + 1] = h end
    end
    if #gone == 0 then return end
    if #keep == 0 then sgRelease(why); return end
    sgHolds = keep
    sgWriteHold()
    log("story gate: " .. why .. ": " .. table.concat(gone, ", ") .. " released; still held: " .. #keep)
end
function sgFlagLines(txt)
    local now = os.clock()
    stMainLoad()
    local host = grRoleNow() == 3
    for line in txt:gmatch("[^\r\n]+") do
        local sym, who = line:match("^([^\t]+)\t?(.*)$")
        local idx = sym and stMain and stMain[sym]
        -- (11-29 22:35, owner: "it sort of worked but only once ... the host still overwrites the dialogue/progress for the guest") Io's
        -- talk sets a main point (e02150, held), Louis's talks set plain story flags (louis_normal13/14/23/25, Get_LouisBC) that went to
        -- him at once: every story flag a conversation of ours sets is reported now (item pickups IAF_ / WAF_ stay out), with the
        -- conversation's class so his PC asks once per conversation
        if sym and host and not sym:find("^IAF_") and not sym:find("^WAF_") then
            local talk = sgTalkSeen and now - sgTalkSeen.at < 2 and sgTalkSeen.cls or nil
            -- (12-09 13:39, owner: "after the Home Base cutscene ... Louis actually says a line but the guest doesn't catch it") a
            -- conversation's own main point is set by its starter right BEFORE the scene boots (AppSaveManager:SetGameProgress, then
            -- ScenarioActor:BootUpScenario, both "louis_talk_after_e02100"), so no talk scene was seen yet: it went to him unheld, his
            -- game found it set when it came to start Louis's line (1.8 s later) and skipped it. A main point named like a conversation
            -- (<npc>_talk...) is that conversation's point.
            local booted = false
            if not talk and idx and sym:find("^%a+_talk") then talk = "BP_Scenario_" .. sym .. "_C"; booted = true end
            if talk and not sgHostSent[sym] then
                sgHostSent[sym] = true
                local npc = talk:match("^BP_Scenario_(%a+)_talk") or "?"
                pcall(fsToGuests, "CoopTalkPt:" .. sym .. ":" .. npc .. ":" .. talk .. ":" .. (booted and "*boot*" or tostring(sgTalkSeen and sgTalkSeen.path or "")))
                if booted then sgBootPending = { sym = sym, cls = talk, at = now } end
                log(string.format("story gate: our conversation %s set %s (%s) -> the guests may hear it first", talk, sym, idx and ("main story point " .. idx) or "story flag"))
            elseif not talk and idx then
                log(string.format("story gate: main story point %d (%s) set by %s, no conversation of ours -> not held", idx, sym, tostring(who)))
            end
        elseif sym and not host then
            local group
            for _, h in ipairs(sgHolds) do if h.sym == sym and not h.heard then group = h.talk or h.sym end end
            if group then
                local applied = {}
                for _, h in ipairs(sgHolds) do
                    if (h.talk or h.sym) == group and not h.heard then
                        h.heard = now
                        -- (11-30 00:05, owner: "talking to Louis straight up would just repeat his lines") his own SetProgressFlag does not
                        -- stick in co-op; the release went through CoopProgress 1-4 s later. A heard story FLAG is set here at once, with the
                        -- same call CoopProgress uses (AppSaveManager:SetGameProgress), at the moment his game sets it in single player
                        if not h.idx then
                            local sm = StaticFindObject("/Script/Extensions.Default__AppSaveManager")
                            local ctx = try(function() return localPC().Pawn end) or FindFirstOf("BP_AppGameState_C")
                            local ok = valid(sm) and pcall(function() sm:SetGameProgress(h.sym, ctx, true) end)
                            applied[#applied + 1] = h.sym .. (ok and "" or " (FAILED)")
                        end
                    end
                end
                pcall(sgWriteHeld)
                log("story gate: our own game set " .. sym .. " -> the conversation " .. group .. " is heard" .. (#applied > 0 and (", set here at once: " .. table.concat(applied, ", ")) or "") .. "; released once our conversation is over")
            else
                -- (deadlock guard) our own conversation with an NPC set something else of its own while a main point of that NPC's
                -- conversation is held: that NPC offered another talk, so the held one cannot be heard here -> that conversation is let go
                local mine = sgTalkSeen and now - sgTalkSeen.at < 3 and sgTalkSeen.cls or nil
                local myNpc = mine and mine:match("^BP_Scenario_(%a+)_talk")
                if myNpc and not sym:find("^IAF_") and not sym:find("^WAF_") then
                    for _, h in ipairs(sgHolds) do
                        if h.idx and not h.heard and h.npc and h.npc:lower() == myNpc:lower() and h.talk ~= mine then
                            sgReleaseGroup(h.talk or h.sym, string.format("our %s offered %s (set %s) instead of the held %s", sgNpc(myNpc), mine, sym, tostring(h.talk)))
                            break
                        end
                    end
                end
            end
        end
    end
end
-- our own story flag store (GameProgressFlagTable BoolMap, as CoopProgress reads it): is this flag already true here?
function sgHaveFlag(sym)
    local t = FindFirstOf("GameProgressFlagTable")
    if not valid(t) then return nil end
    local have
    pcall(function() t.BoolMap:ForEach(function(k, v)
        if have == nil then
            local key = try(function() return k:get():ToString() end)
            if key == sym then have = try(function() return v:get() end) == true end
        end
    end) end)
    return have
end
-- (11-30 22:30, v0.355) which conversation an NPC offers is its Blueprint's choice from the story points (Io's greeting: io_talk_e02150
-- while EvaluateExpression("e02150") is false); on the guest that answer followed the host. With story_talk_override=1, CoopNative's
-- EvaluateExpression answers false here for the points in plugins\CoopNative.heldsyms: the host's conversation points (main points and
-- story flags) we have not heard yet. A point leaves the list the moment our own game sets it.
function sgWriteHeld()
    local p = WIN64 .. "\\plugins\\CoopNative.heldsyms"
    local lines = {}
    if grRoleNow() ~= 3 and iniHas("story_talk_override=1") then
        for _, h in ipairs(sgHolds) do if not h.heard then lines[#lines + 1] = h.sym end end
    end
    if #lines == 0 then os.remove(p); return end
    local f = io.open(p, "w")
    if f then f:write(table.concat(lines, "\n") .. "\n"); f:close() end
end
function sgGuestHold(sym, npc, talk, path)
    if not iniHas("story_mode=host") then return end
    stMainLoad()
    local idx = stMain and stMain[sym]
    talk = (talk and talk ~= "") and talk or nil
    for _, h in ipairs(sgHolds) do if h.sym == sym then return end end
    if idx then
        -- (11-30 00:20, deadlock: his Io offered io_normal03, e02150 could never be heard) a main point is held only when his game can be
        -- told it is not set yet (story_talk_override=1, CoopNative's EvaluateExpression); otherwise the scene gate would wait for good
        if not iniHas("story_talk_override=1") then
            log(string.format("story gate: the host's main story point %s (%d) from its conversation with %s -> not held (story_talk_override is off)", sym, idx, sgNpc(npc)))
            return
        end
        local pos = stJournalPos()
        if pos and pos >= idx then log(string.format("story gate: the host's conversation point %s (%d) arrived after we already had it (position %d) -> nothing held", sym, idx, pos)); return end
    else
        local have = sgHaveFlag(sym)
        if have then log("story gate: the host's conversation flag " .. sym .. " is already set here -> nothing held"); return end
    end
    local sameTalk = false
    for _, h in ipairs(sgHolds) do if talk and h.talk == talk then sameTalk = true end end
    sgWasInHb = sgWasInHb or sgInHomeBase()
    sgHolds[#sgHolds + 1] = { sym = sym, npc = npc, idx = idx, talk = talk, at = os.clock(), boot = (path == "*boot*") and os.clock() or nil }
    sgWriteHold()
    log(string.format("story gate: the host's conversation with %s (%s) set %s (%s) -> held", sgNpc(npc), tostring(talk), sym, idx and ("main story point " .. idx) or "story flag"))
    if sameTalk then return end   -- the same conversation's other flags: one line per conversation
    -- (11-29 23:55, owner: "its kind of annoying how it comes up everytime i speak to someone", chose "silent hold") no box: his NPCs keep
    -- their lines until he talks to them; one line in the top-left multiplayer line per conversation
    -- (11-30 22:55, owner: "i think its fine if he doesnt see the 'new conversation' thing. i think 'the host has to start this scene' is
    -- sufficient") no notice for a held conversation; logged only
    log("story gate: no notice for the held conversation with " .. sgNpc(npc) .. " (owner's choice)")
end
-- (11-30 00:15) story_scene_gate: the host keeps plugins\CoopNative.scenegate "1" while the guest reports held conversations (block mode;
-- a report older than 20 s counts as none), and both show the message for a scene start CoopNative refused
sgGuestHoldN, sgGuestHoldAt = 0, -1000
function sgSceneGateTick()
    local now = os.clock()
    if grRoleNow() == 3 then
        local want = iniHas("story_scene_gate=block") and sgGuestHoldN > 0 and now - sgGuestHoldAt < 20
        local p = WIN64 .. "\\plugins\\CoopNative.scenegate"
        if want ~= sgGateOn then
            sgGateOn = want
            if want then local f = io.open(p, "w"); if f then f:write("1"); f:close() end else os.remove(p) end
            log("story gate: the guest has " .. sgGuestHoldN .. " conversation(s) still to hear -> our story scenes " .. (want and "wait (story_scene_gate=block)" or "start again"))
        end
    end
    local bp = WIN64 .. "\\plugins\\CoopNative.sceneblocked"
    local f = io.open(bp, "r")
    if not f then return end
    local txt = f:read("*a") or ""; f:close(); os.remove(bp)
    for line in txt:gmatch("[^\r\n]+") do
        local who, path = line:match("^(%a+) (.+)$")
        local cls = path and (path:match("%.([^%.]+)$") or path) or "?"
        local pc = localPC()
        if valid(pc) then pcall(function() pc:ClearAllTemporaryInputMask() end) end
        if who == "guest" then
            log("story gate: our conversation would start " .. cls .. " -> not started here, the host has to start it")
            pcall(hudNotice, "The host has to start this scene", 6)
        else
            log("story gate: our conversation would start " .. cls .. " -> not started, the guest has " .. sgGuestHoldN .. " conversation(s) still to hear")
            pcall(hudNotice, "Your partner hasn't caught up to this point yet", 6)
        end
    end
end
function sgInHomeBase()
    local fm = FindFirstOf("AppFieldManager")
    return valid(fm) and try(function() return fm:IsInHideout(fm) end) == true
end
-- (11-30 23:10, owner: "if he were to leave mid session after he talked to io, will it remember where he left off?") what he heard is
-- in his save. What was still held when the session ended stayed held in his own world: CoopNative kept answering "not set" for it until
-- a restart (his Io would offer e02150 again and again), and leaving his own Home Base would have applied the host's changes he never
-- heard. Back in his own world (the game state is ours again), the held conversations are dropped: CoopProgress drops its collected
-- host changes (CoopProgress.holddrop), and blood codes waiting for those conversations stay with them (his own NPCs give them).
function sgDrop(why)
    local list = {}
    for _, h in ipairs(sgHolds) do list[#list + 1] = h.sym .. " (" .. sgNpc(h.npc) .. ")" end
    local f = io.open(WIN64 .. "\\plugins\\CoopProgress.holddrop", "w")
    if f then f:write("1"); f:close() end
    sgHolds, sgSceneRel, sgSkip, sgWasInHb = {}, nil, false, nil
    sgWriteHold()
    pcall(sgWriteHeld)
    local nb = bcTalkWait and #bcTalkWait or 0
    bcTalkWait = {}
    log("story gate: " .. why .. " -> held conversations dropped, not applied: " .. table.concat(list, ", ") .. (nb > 0 and (" (and " .. nb .. " blood code(s) from them)") or ""))
end
-- (12-09 14:25, owner: "you seem to have broken something. the guest cant talk to anyone anymore") the held Louis point (23) is
-- started on the host by the Home Base cutscene's flow end (SetGameProgress + BootUpScenario, after the host's character is placed);
-- on his PC that step waits for the game mode's "player spawned", which a guest never gets, so his Louis never spoke, the point stayed
-- held, his NPCs had nothing to say (their talks need point 23) and the host's scenes waited. Now the host sends the scene's class
-- (CoopTalkBoot) once it runs there, and his game starts the same scene itself (ScenarioActor:BootUpScenario, the game's own call)
-- when he stands in the world (settled, no cutscene camera); the scene running and ending = heard. Safety net: a hold of such a
-- booted scene lets go if the start does not come within 25 s or the scene did not end within 60 s (he then gets the point as before).
sgBootQueue = nil
function sgBootTick()
    if grRoleNow() == 3 then sgBootQueue = nil; return end
    local now = os.clock()
    local q = sgBootQueue
    if q then
        local hold
        for _, h in ipairs(sgHolds) do if h.sym == q.sym and not h.heard then hold = h end end
        if not hold then sgBootQueue = nil
        elseif now - q.at > 30 then sgBootQueue = nil; log("story gate: could not start " .. q.sym .. " here within 30 s")
        else
            local pc = localPC()
            local pw = valid(pc) and try(function() return pc.Pawn end) or nil
            local vt = valid(pc) and try(function() return pc:GetViewTarget() end) or nil
            local camOk = valid(pw) and valid(vt) and try(function() return vt:GetAddress() end) == try(function() return pw:GetAddress() end)
            if not coopLoading and streamSettled(now) and valid(pw) and name(pw):find("BP_Player_C", 1, true) and camOk then
                local cls = StaticFindObject(q.path)
                if not valid(cls) then pcall(function() cls = LoadAsset(q.path) end) end
                local sa = StaticFindObject("/Script/Extensions.Default__ScenarioActor")
                local ok = valid(cls) and valid(sa) and pcall(function() sa:BootUpScenario(pc, cls) end)
                log("story gate: our game starts the host's scene " .. (q.path:match("%.([^%.]+)$") or q.path) .. " itself (ScenarioActor:BootUpScenario) -> " .. tostring(ok))
                if ok then hold.bootRun, hold.bootCls = now, q.path:match("%.([^%.]+)$") end
                sgBootQueue = nil
            end
        end
    end
    for _, h in ipairs(sgHolds) do
        if h.boot and not h.heard then
            if h.bootRun then
                local live = h.bootCls and valid(FindFirstOf(h.bootCls))
                if live then h.bootSeen = true
                elseif h.bootSeen then h.heard = now; log("story gate: the scene " .. tostring(h.bootCls) .. " ran and ended here -> " .. h.sym .. " heard")
                elseif now - h.bootRun > 60 then sgReleaseGroup(h.talk or h.sym, "the scene " .. tostring(h.bootCls) .. " did not run here within 60 s"); return end
            elseif now - h.boot > 25 and not sgBootQueue then
                sgReleaseGroup(h.talk or h.sym, "the host's scene for " .. h.sym .. " was not started here within 25 s"); return
            end
        end
    end
end
function sgTick()
    pcall(sgBootTick)
    if #sgHolds == 0 then return end
    if grRoleNow() == 3 then sgDrop("the session is over, this is our own world again"); return end
    local now = os.clock()
    if now - (sgReportAt or -100) > 5 then sgReportAt = now; pcall(fsToHost, 43, #sgHolds) end
    -- his own conversation set a held point: released once no conversation of his has been seen for 1 s
    local talking = sgTalkSeen and now - sgTalkSeen.at < 1
    if not talking then
        local keep = {}
        for _, h in ipairs(sgHolds) do if not h.heard then keep[#keep + 1] = h end end
        if #keep < #sgHolds then
            if #keep == 0 then sgRelease("we heard the conversation ourselves")
            else
                sgHolds = keep; sgWriteHold()
                log("story gate: one conversation heard, " .. #keep .. " still to hear")
            end
            return
        end
    end
    -- a shared story scene is over: what we saw is past the held points
    local r = sgSceneRel
    if r then
        local running = flowRunning(r.cls)
        if running then r.seen, r.goneAt = true, nil
        elseif r.seen then
            r.goneAt = r.goneAt or now
            if now - r.goneAt > 1.5 then sgRelease("the shared story scene " .. r.cls .. " is over"); return end
        elseif now - r.at > 60 then sgSceneRel = nil end
    end
    -- leaving Home Base: the story moves on there, so he catches up
    if sgWasInHb and now - sgRemindAt > 2 then
        sgRemindAt = now
        if not sgInHomeBase() then sgWasInHb = nil; sgRelease("we left Home Base") end
    end
end
function stTalkEndTick()
    pcall(hudNoticeTick)
    local ff = io.open(WIN64 .. "\\plugins\\CoopNative.flagset", "r")
    if not ff then return end
    local txt = ff:read("*a") or ""
    ff:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.flagset")
    if iniHas("story_mode=host") then pcall(sgFlagLines, txt) end
    if grRoleNow() == 3 or not iniHas("guest_story_talk_host=1") then return end
    stMainLoad()
    for line in txt:gmatch("[^\r\n]+") do
        local fl = line:match("^([^\t]+)") or line
        stFlagsSet[fl] = os.clock()
        local idx = stMain and stMain[fl]
        if idx and not stNoticed[fl] and not stTalkSyms[fl] then
            log(string.format("story notice: main story point %d/%d (%s) set by the game here, not by a conversation of ours -> no notice", idx, stMainN, fl))
            stNoticed[fl] = true
        end
        if idx and not stNoticed[fl] then
            local have = stFlag(fl)
            local pos = stJournalPos()
            local reached = (pos ~= nil and idx <= pos) or (pos == nil and have == true)
            if not reached then
                stNoticed[fl] = true
                log(string.format("story notice: our game set main story point %d/%d (%s); our position %s, flag read %s -> not reached by the host -> notice", idx, stMainN, fl, tostring(pos), tostring(have)))
                pcall(hudNotice, "The host continues the story from here", 6)
            else
                log(string.format("story notice: main story point %d/%d (%s) set here, the host has it already (position %s, flag read %s) -> no notice", idx, stMainN, fl, tostring(pos), tostring(have)))
            end
        end
    end
end
function partnerTalkScenes(now)
    if now - ptsAt < 0.5 then return end
    ptsAt = now
    pcall(stTalkEndTick)
    if iniHas("story_mode=host") then pcall(sgTick); pcall(sgSceneGateTick) end
    local parts = {}
    for _, sa in ipairs(FindAllOf("ScenarioActor") or {}) do
        local cls = valid(sa) and try(function() return sa:GetClass():GetFName():ToString() end) or ""
        local lc = cls:lower()
        if (lc:find("_talk", 1, true) or lc:find("_menu", 1, true)) and #parts < 16 then
            parts[#parts + 1] = string.format("%X", try(function() return sa:GetAddress() end) or 0)
        end
        if lc:find("_talk", 1, true) and try(function() return sa.Role end) == 3 then
            local fn = sgTalkSeen and sgTalkSeen.cls == cls and sgTalkSeen.path or (try(function() return sa:GetClass():GetFullName() end) or "")
            sgTalkSeen = { cls = cls, at = now, path = fn:match("^%S+ (.+)$") or sgTalkSeen and sgTalkSeen.path }
            if sgBootPending and sgBootPending.cls == cls and sgTalkSeen.path and grRoleNow() == 3 then
                pcall(fsToGuests, "CoopTalkBoot:" .. sgBootPending.sym .. ":" .. sgTalkSeen.path)
                log("story gate: our game started " .. cls .. " on its own (not by a talk) -> the guests start theirs too")
                sgBootPending = nil
            end
        end
        -- (11-28, owner chose "option 2": story conversations stay with the host) on a guest, a talk scene that moves the story on
        -- (BP_Scenario_<npc>_talk_e<number>, e.g. io_talk_e02150, which sets the story flag e02150 on his PC only, so the host's Louis
        -- never got his next lines) is ended at once with a message; everyday talks (_talk_normalNN) stay his
        if lc:find("_talk_e%d") and iniHas("guest_story_talk_host=1") and grRoleNow() and grRoleNow() ~= 3 then
            local a = try(function() return sa:GetAddress() end)
            if a and not stTalkDone[a] then
                stTalkDone[a] = true
                if iniHas("guest_story_talk_end=1") then
                    -- (the 11-28 first version, now only with guest_story_talk_end=1) the conversation is ended at once
                    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
                    local ok, e = pcall(function() sm:FinishScenario(sa) end)
                    local pc = localPC()
                    if valid(pc) then pcall(function() pc:ClearAllTemporaryInputMask() end) end
                    pcall(votePopup, "The host continues the story here")
                    log("story talk: " .. cls .. " is a story conversation -> left to the host (FinishScenario " .. (ok and "ok" or tostring(e):sub(1, 80)) .. ")")
                else
                    -- (11-29, owner: "just one line of dialogue ... causes the pop up to appear ... i think its better if you just let the guest
                    -- do whatever they want but make a message appear on the top left of the screen (same place/text/font as the sending
                    -- distress signal) that says that the host will have to continue from there") the conversation runs; the game's network
                    -- message (top left, like the distress signal's) says that the host continues the story
                    -- (11-29 10:30) the notice comes when the conversation is over (stTalkEndTick)
                    -- (11-29 10:35, owner: "what is your indicator ... this has to be reproducible") the story flag in the scene's name
                    -- (io_talk_e02150 -> e02150, which its end sets with SetProgressFlag): read before and after the conversation; the notice
                    -- comes only when the conversation set it new on our PC (our story moved on without the host); a repeat talk does not
                    -- (11-29 11:05) GetProgressFlag gave false before and after on his PC; the game's own SetProgressFlag calls (CoopNative.flagset)
                    -- tell whether this conversation set its flag; once per flag per session
                    local sym = lc:match("_talk_(e%d+)")
                    if sym and not stTalkSyms[sym] then
                        stTalkSyms[sym] = true
                        log("story talk: " .. cls .. " is a story conversation -> it runs (story point " .. tostring(sym) .. " at its end)")
                    end
                end
            end
        end
    end
    local line = "talkscenes " .. table.concat(parts, " ")
    if line ~= ptsLast then ptsLast = line; vmCmd(line) end
end
function partnerTick()
    local now = os.clock()
    pcall(pvSceneTick)
    pcall(pvSceneEndTick)
    pcall(partnerTalkScenes, now)
    -- the Mistle's partner menu: a change there is a choice (CoopNative holds it for the vote)
    if iniHas("partner_vote=1") and now - pvMenuAt > 1 then
        pvMenuAt = now
        local m = FindFirstOf("WDT_BuddySelectMenu_C")
        if valid(m) and try(function() return m:IsMenuVisible() end) then vmCmd("buddymenu") end
    end
    local path = WIN64 .. "\\plugins\\CoopNative.partnerreq"
    local f = io.open(path, "r")
    if not f then return end
    local s = f:read("*a") or ""; f:close(); os.remove(path)
    local ty, _, caller = s:match("^(%d+)%s+(%d+)%s*(%x*)")
    ty = tonumber(ty)
    if not ty then return end
    local story = caller and caller ~= "" and pvAbortScene(tonumber(caller, 16)) or false
    local gs = appGS()
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    if isHost then
        if voteState then log("partner vote: " .. partnerName(ty) .. " chosen while another vote runs -> not now"); votePopup("Changing the partner is not possible now: another vote is running"); return end
        pvStart(ty, false, story)
    else
        voteMineAt = os.clock()
        log("partner vote: we chose " .. partnerName(ty) .. (story and " in a scene" or "") .. " -> the host asks everyone (" .. tostring(fsToHost(28, ty + (story and 256 or 0))) .. ")")
        votePopup("Waiting for the others to agree to " .. partnerName(ty) .. " as the partner")
    end
end
-- names from CoopNative (FName indices) as text: who starts a deferred teleport
function namesTick()
    local path = WIN64 .. "\\plugins\\CoopNative.names"
    local f = io.open(path, "r")
    if not f then return end
    local lines = {}
    for l in f:lines() do lines[#lines + 1] = l end
    f:close(); os.remove(path)
    local function nm(i, n)
        local ok, s = pcall(function() return FName(tonumber(i)):ToString() end)
        s = ok and s or ("#" .. tostring(i))
        if n and tonumber(n) and tonumber(n) > 0 then s = s .. "_" .. (tonumber(n) - 1) end
        return s
    end
    for _, l in ipairs(lines) do
        -- (11-27) story trace lines: as the trigger trace, plus the call's first literal argument (an FName index or a string)
        local sl, soi, son, sci, sfi, sui, sun, sni, sarg = l:match("^STORY:(%S+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (.*)$")
        if sl then
            log("story: " .. sl .. " on " .. nm(soi, son) .. " (" .. nm(sci) .. ") of " .. nm(sui, sun) .. (sfi ~= "0" and (" from " .. nm(sfi)) or "") ..
                (sarg ~= "-" and (' arg "' .. sarg .. '"') or ""))   -- (11-27) no FName(index) for the guessed name argument: an invalid index asserts
            goto continue
        end
        -- (11-26) trigger trace lines carry the object a function ran on, its class, its owner and the calling script function
        local tl, toi, ton, tci, tfi, tui, tun = l:match("^(%S+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+)$")
        local label, oi, on, ci, fi = l:match("^(%S+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+)")
        if tl then log("trace: " .. tl .. " on " .. nm(toi, ton) .. " (" .. nm(tci) .. ") of " .. nm(tui, tun) .. " from " .. nm(tfi))
        elseif label then log("trace: " .. label .. " called by " .. nm(oi, on) .. " (" .. nm(ci) .. ") in " .. nm(fi)) end
        ::continue::
    end
end
-- (11-27) story timeline (story_trace=1): every 0.5 s one line when something changed: our character (name, place in metres,
-- movement mode, hidden), the player characters, the story actors alive (flow diagrams, scenes, memory actors), whether a scene
-- counts as playing, and how many streamed levels are loaded / visible. Read with the native "ST" lines for the whole chain.
stlAt, stlLast = -1000, nil
function storyTimelineTick()
    if not iniHas("story_trace=1") then return end
    local now = os.clock()
    if now - stlAt < 0.5 then return end
    stlAt = now
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local mine = "none"
    if valid(me) then
        local l = try(function() return me:K2_GetActorLocation() end)
        local cm = try(function() return me.CharacterMovement end)
        mine = name(me) .. (l and string.format(" at %d,%d,%d", math.floor(l.X / 100), math.floor(l.Y / 100), math.floor(l.Z / 100)) or "") ..
            " mode " .. tostring(valid(cm) and try(function() return cm.MovementMode end)) .. (try(function() return me.bHidden end) == true and " hidden" or "")
    end
    local players = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(p) then players[#players + 1] = name(p) end end
    local story = {}
    for _, sa in ipairs(FindAllOf("ScenarioActor") or {}) do
        if valid(sa) and #story < 8 then story[#story + 1] = name(sa) .. "(r" .. tostring(try(function() return sa.Role end)) .. ")" end
    end
    local mus = {}
    for _, m in ipairs(FindAllOf("MuseumUtilityActor") or {}) do if valid(m) then mus[#mus + 1] = name(m) end end
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    local playing = valid(me) and try(function() return sm:IsScenarioPlaying(me) end)
    local ld, vis = 0, 0
    for _, ls in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
        if valid(ls) then
            if try(function() return ls:IsLevelLoaded() end) == true then ld = ld + 1 end
            if try(function() return ls:IsLevelVisible() end) == true then vis = vis + 1 end
        end
    end
    local line = "us " .. mine .. " | players " .. table.concat(players, ",") .. " | scenes " .. (#story > 0 and table.concat(story, ",") or "none") ..
        (#mus > 0 and (" | memory " .. table.concat(mus, ",")) or "") .. " | playing " .. tostring(playing) .. " | levels " .. ld .. " loaded " .. vis .. " visible"
    -- the place changes all the time while walking: compare without it
    local key = line:gsub(" at %-?%d+,%-?%d+,%-?%d+", "")
    if key ~= stlLast then stlLast = key; log("story timeline: " .. line) end
end
rcState = nil
function restCensusSnap(tag)
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local alive, dead, hid, total = 0, 0, 0, 0
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        if valid(e) then
            total = total + 1
            if try(function() return helper:IsDeath(e) end) == true then dead = dead + 1 else alive = alive + 1 end
            if try(function() return e.bHidden end) == true then hid = hid + 1 end
        end
    end
    local lv = {}
    for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
        if valid(l) then
            local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
            local n = type(pkg) == "string" and (pkg:match("[^/]+$") or pkg) or ""
            if n:find("_Enemy", 1, true) then
                local L = try(function() return l:IsLevelLoaded() end) == true
                local V = try(function() return l:IsLevelVisible() end) == true
                local sl = try(function() return l.bShouldBeLoaded end) == true
                local sv = try(function() return l.bShouldBeVisible end) == true
                if L or sl then lv[#lv + 1] = string.format("%s L%d V%d sL%d sV%d", n, L and 1 or 0, V and 1 or 0, sl and 1 or 0, sv and 1 or 0) end
            end
        end
    end
    log(string.format("rest census %s: %d enemies (%d alive, %d dead, %d hidden); enemy levels: %s", tag, total, alive, dead, hid, #lv > 0 and table.concat(lv, ", ") or "-"))
end
function restCensusStart()
    if not iniHas("rest_census=1") then return end
    rcState = { at = os.clock(), done = {} }
    restCensusSnap("at the rest")
end
function restCensusTick()
    local r = rcState
    if not r then return end
    local dt = os.clock() - r.at
    for _, s in ipairs({ 3, 8, 15 }) do
        if dt >= s and not r.done[s] then r.done[s] = true; restCensusSnap("+" .. s .. " s") end
    end
    if dt >= 15 then rcState = nil end
end
tgSent = {}
function tableGuardSend()
    if not iniHas("table_guard=1") or tgSent.done then return end
    local function send(o, what)
        local a = valid(o) and try(function() return o:GetAddress() end)
        if not a then return false end
        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if not c then return false end
        c:write(string.format("fcbcguard %X\n", a)); c:close()
        log("table guard: " .. what .. " " .. name(o) .. " handed to CoopNative")
        return true
    end
    local list = {
        { "world", function() return FindFirstOf("WorldSettings") end },
        { "cdo_char", function() return StaticFindObject("/Script/Engine.Default__Character") end },
        { "cdo_app", function() return StaticFindObject("/Script/Extensions.Default__AppCharacter") end },
        { "cdo_enemy", function() return StaticFindObject("/Script/Extensions.Default__EnemyCommonBase") end },
        { "enemy", function() return FindFirstOf("EnemyCommonBase") end },
        { "player", function() return FindFirstOf("BP_Player_C") end },
        { "npc", function() return FindFirstOf("ScenarioCharacter") end },
    }
    local all = true
    for _, e in ipairs(list) do
        if not tgSent[e[1]] then
            if send(try(e[2]), e[1]) then tgSent[e[1]] = true else all = false end
        end
    end
    tgSent.done = all
end
cbAt, cbLast = -1000, nil
function chestBtnTick()
    if not iniHas("guest_chest=1") then return end
    local now = os.clock()
    if now - cbAt < 2 then return end
    cbAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    local rows = {}
    for _, ch in ipairs(FindAllOf("ChestBase") or {}) do
        if valid(ch) and try(function() return ch.ChestState end) == 0 then
            local l = try(function() return ch:K2_GetActorLocation() end)
            if l then
                local dx, dy, dz = l.X - pl.X, l.Y - pl.Y, l.Z - pl.Z
                local d = dx * dx + dy * dy + dz * dz
                if d < 2500 * 2500 then rows[#rows + 1] = { a = try(function() return ch:GetAddress() end), d = d } end
            end
        end
    end
    table.sort(rows, function(x, y) return x.d < y.d end)
    local parts = {}
    for i = 1, math.min(8, #rows) do if rows[i].a then parts[#parts + 1] = string.format("%X", rows[i].a) end end
    local line = "chestbtn " .. table.concat(parts, " ")
    if line ~= cbLast then
        cbLast = line
        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if c then c:write(line .. "\n"); c:close() end
    end
end
function chestNear(actorName, range)
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return false, nil end
    for _, ch in ipairs(FindAllOf("ChestBase") or {}) do
        if valid(ch) and name(ch) == actorName then
            local l = try(function() return ch:K2_GetActorLocation() end)
            if not l then return false, nil end
            local d = math.sqrt((l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2)
            return d < range, d
        end
    end
    return false, nil
end
-- Doors and Mistles for the guest (2026-11-26; owner 11-25: "guest should be able to open the doors. the prompt to open was greyed
-- out for me"; "the guest should be able to activate mistles for the host's world just like it was his").
-- Guest (guest_doors=1 / guest_mistles=1, only while in a host's world): every second the closed doors (DoorState Wait 0 / Closed 4)
-- and the Mistles that are not open (CheckPointState != Opened 2) within 25 m go to CoopNative ("trigbtn"), which switches their
-- greyed prompt on and notes his presses on those doors (CoopNative.triginput). A press goes to the host (kind 24: name hash +
-- input type); when his own game opened the door after his press, that goes too (kind 26). A press at a Mistle that is not open is
-- not run on his PC (CoopNative.mistlereq) and goes to the host as kind 25.
-- Host: kind 24 -> the door's own input for his character (ProcessInputButtonEvent(type, his character, true)), so the game's own
-- checks, animation, sound and save run; the answers of its checks for him are logged. Kind 26 while the host's door is still closed
-- 2 s later -> OpenImmediate. Once the door is open here, its save event runs (HoldStateEvent_OnNotifySave, as for chests). Kind 25 ->
-- the Mistle is opened in the host's world (OpenImmediate, Multicast_InitState(true) for every PC, its save event). The guest's own
-- world gets doors and Mistles opened in co-op through the progress mirror below.
function nameHash22(s)
    local h = 2166136261
    for i = 1, #s do h = ((h ~ s:byte(i)) * 16777619) & 0xFFFFFFFF end
    return h & 0x3FFFFF
end
function findByHash(cls, hash)
    for _, o in ipairs(FindAllOf(cls) or {}) do
        if valid(o) and nameHash22(name(o)) == hash then return o end
    end
    return nil
end
function findByAddress(cls, addr)
    for _, o in ipairs(FindAllOf(cls) or {}) do
        if valid(o) and try(function() return o:GetAddress() end) == addr then return o end
    end
    return nil
end
-- Keys (owner 11-26: "can you guarantee that doors that cant be opened by the host (because of having no keys) can't be opened by
-- the guest who has no keys either?"): a door's keys are its own fields KeyItem + AdditionalKeyItems (FieldTriggerBase). Before a
-- press goes to the host, the guest's own inventory must hold every one of them (CharacterHelper:GetItemCount on his character);
-- otherwise nothing is sent (his own game shows its key message) and the fallback cannot fire either (it needs a sent press).
-- Interlocked doors (opened by a lever elsewhere) and story-locked doors (bChangeInLockProgress) are not offered to the guest at all.
function doorKeys(d)
    local keys = {}
    local k = try(function() return d.KeyItem end)
    if valid(k) then keys[#keys + 1] = k end
    pcall(function()
        d.AdditionalKeyItems:ForEach(function(_, e)
            local o = try(function() return e:get() end)
            if valid(o) then keys[#keys + 1] = o end
        end)
    end)
    return keys
end
function doorKeysMissing(d, me)
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local missing = {}
    for _, k in ipairs(doorKeys(d)) do
        local n = try(function() return helper:GetItemCount(me, k) end)
        if type(n) ~= "number" or n < 1 then missing[#missing + 1] = name(k) .. "=" .. tostring(n) end
    end
    return missing, #doorKeys(d)
end
function doorLeftToHost(d)
    if try(function() return d.bInterlocked end) == true then return "interlocked" end
    if try(function() return d.bChangeInLockProgress end) == true then return "story lock " .. tostring(try(function() return d.CheckSymbolInLockProgress:ToString() end)) end
    return nil
end
-- The game's own path for a guest (11-26 19:20 recording): when the guest opened a chest, his game sent
-- RPCServer_SetBindCharacter(chest, his character) and Server_SetBindTrigger(chest) from his own FieldTriggerActionComponent, and the
-- host's game ran the chest's whole interaction for him there (bound through SetInputEventParam) - the same steps the host's own
-- presses take. Doors, Mistles and rotten Mistles get exactly those two calls from us (their local input does not run on his PC: it
-- crashed on a pull door / runs host-only parts at a Mistle), so the host's game plays its own sequence (his animation, the effects,
-- the text) on every PC. If the game has not done it 10-12 s later, the older host-side opening is the fallback (kinds 24/25/27).
function guestBindOnHost(trigger, me)
    local cls = StaticFindObject("/Script/Extensions.FieldTriggerActionComponent")
    local comp = valid(cls) and valid(me) and try(function() return me:GetComponentByClass(cls) end) or nil
    if not valid(comp) then return "no FieldTriggerActionComponent on our character" end
    local a, ea = pcall(function() comp:RPCServer_SetBindCharacter(trigger, me) end)
    local b, eb = pcall(function() comp:Server_SetBindTrigger(trigger) end)
    return "RPCServer_SetBindCharacter " .. (a and "sent" or ("FAILED " .. tostring(ea):sub(1, 60))) .. ", Server_SetBindTrigger " .. (b and "sent" or ("FAILED " .. tostring(eb):sub(1, 60)))
end
-- (11-26 19:42) the Mistle opened as far as "opening" on the host after the binding calls, then stalled: the activation finishes on the
-- character's interaction animation (its cues), and his own input, which would play it, no longer runs on his PC. So the trigger's own
-- montage (TriggerActionMontage) is requested through his FieldTriggerActionComponent:RequestPlayAnimation - on his PC, and by the host on
-- its copy of his character (kind 29: name hash + class 0 door / 1 Mistle / 2 rotten Mistle), so the cues fire on both PCs.
-- (In this game Character:PlayAnimMontage has a 4th parameter, BlendInTime: the old 3-argument call could never work.)
function playInteraction(trigger, ch)
    local mont = try(function() return trigger.TriggerActionMontage end)
    if not valid(mont) then return "no TriggerActionMontage" end
    local cls = StaticFindObject("/Script/Extensions.FieldTriggerActionComponent")
    local comp = valid(cls) and valid(ch) and try(function() return ch:GetComponentByClass(cls) end) or nil
    local ok, r = false, nil
    if valid(comp) then ok, r = pcall(function() return comp:RequestPlayAnimation(mont) end) end
    if ok and r then return name(mont) .. " via RequestPlayAnimation" end
    local ok2, r2 = pcall(function() return ch:PlayAnimMontage(mont, 1.0, FName("None"), 0.2) end)
    return name(mont) .. ": RequestPlayAnimation " .. (ok and tostring(r) or ("FAILED " .. tostring(r):sub(1, 50))) .. ", PlayAnimMontage " .. (ok2 and ("length " .. tostring(r2)) or ("FAILED " .. tostring(r2):sub(1, 50)))
end
TRIG_CLASSES = { [0] = "DoorBase", "CheckPointBase", "RadarMapReleaser" }
function guestInteract(trigger, me, clsCode)
    local s = guestBindOnHost(trigger, me) .. "; our animation: " .. playInteraction(trigger, me)
    s = s .. "; host's copy asked " .. tostring(fsToHost(29, nameHash22(name(trigger)) + clsCode * 4194304))
    return s
end
tgFallback, tgFbLines = {}, 0
function guestFallbackTick(now)
    for n, f in pairs(tgFallback) do
        local done = try(f.done)
        if done then
            tgFbLines = tgFbLines + 1
            if tgFbLines <= 60 then log(f.what .. ": " .. n .. " done by the game's own path " .. string.format("%.1f s", now - f.at) .. " after our press") end
            tgFallback[n] = nil
        elseif now - f.at > f.wait then
            tgFbLines = tgFbLines + 1
            if tgFbLines <= 60 then log(f.what .. ": " .. n .. " not done " .. f.wait .. " s after our press -> the host's fallback (" .. tostring(fsToHost(f.kind, f.data)) .. ")") end
            tgFallback[n] = nil
        end
    end
end
tgAt, tgLast, tgPressAt, tgDoorSt, tgSent, tgLines, tgLeft = -1000, nil, {}, {}, {}, 0, {}
function trigGuestTick()
    local wantDoors, wantMistles, wantReleasers = iniHas("guest_doors=1"), iniHas("guest_mistles=1"), iniHas("guest_releasers=1")
    if not wantDoors and not wantMistles and not wantReleasers then return end
    local now = os.clock()
    -- nothing is read from a world that is still loading or being torn down (the 11-24 join crash came from such reads)
    if not streamSettled(now) or not worldSettledAfterTravel(now) then return end
    local gs = appGS()
    local asGuest = valid(gs) and tostring(try(function() return gs.Role end)) == "1"
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local meA = valid(me) and try(function() return me:GetAddress() end)
    local function say(s) tgLines = tgLines + 1; if tgLines <= 120 then log(s) end end
    -- presses noted by CoopNative
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.triginput", "r")
    if f then
        local s = f:read("*a") or ""
        f:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.triginput")
        for a, ty, who in s:gmatch("(%x+) (%d+) (%x+)") do
            -- (11-26) a rotten Mistle (RadarMapReleaser): the host releases the map for everyone, we play its animation
            local rel = asGuest and wantReleasers and meA and tonumber(who, 16) == meA and findByAddress("RadarMapReleaser", tonumber(a, 16)) or nil
            if rel then
                local rn = name(rel)
                if not tgSent[rn] or now - tgSent[rn] > 3 then
                    tgSent[rn] = now
                    say("rotten Mistle: we purified " .. rn .. " (input " .. ty .. ", released " .. tostring(try(function() return rel.bMapReleased end)) .. ") -> the game's own path on the host: " .. guestInteract(rel, me, 2))
                    local relRef = rel
                    -- (11-26 20:52) his animation plays on both PCs, but in co-op its cue does not release the map: the host releases it
                    -- with the game's own MulticastReleaseMap right after the animation (3.7 s)
                    tgFallback[rn] = { what = "rotten Mistle", at = now, wait = 4, kind = 27, data = nameHash22(rn), done = function() return relRef.bMapReleased == true end }
                end
            end
            local d = (not rel) and asGuest and findByAddress("DoorBase", tonumber(a, 16)) or nil
            if d and meA and tonumber(who, 16) == meA then
                local n = name(d)
                local key = n .. ":" .. ty
                if not tgSent[key] or now - tgSent[key] > 1.5 then
                    tgSent[key] = now
                    local missing, nkeys = doorKeysMissing(d, me)
                    local left = doorLeftToHost(d)
                    local inArea = try(function() return d:IsAuthorization(me) end)
                    if left then
                        say("door: we pressed " .. n .. ", but it is " .. left .. " -> not sent (the host opens it)")
                    elseif inArea == false then
                        say("door: we pressed " .. n .. ", but we are not in its area (IsAuthorization false) -> not sent")
                    elseif #missing > 0 then
                        say("door: we pressed " .. n .. ", but we do not have its key(s) " .. table.concat(missing, ", ") .. " -> not sent (our game shows its own key message)")
                    else
                        tgPressAt[n] = now
                        if not tgSent[n] or now - tgSent[n] > 1.5 then
                            tgSent[n] = now
                            say("door: we pressed " .. n .. " (input " .. ty .. ", state " .. tostring(try(function() return d.DoorState end)) .. ", " ..
                                (nkeys > 0 and (nkeys .. " key(s), all ours") or "no key needed") .. ") -> the game's own path on the host: " .. guestInteract(d, me, 0))
                            local dRef = d
                            tgFallback[n] = { what = "door", at = now, wait = 10, kind = 24, data = nameHash22(n) + (tonumber(ty) % 4) * 4194304,
                                              done = function() local s0 = dRef.DoorState; return s0 == 1 or s0 == 2 end }
                        end
                    end
                end
            end
        end
    end
    -- a Mistle press that CoopNative kept from running here
    local mf = io.open(WIN64 .. "\\plugins\\CoopNative.mistlereq", "r")
    if mf then
        local s = mf:read("*a") or ""
        mf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.mistlereq")
        local a, st = s:match("(%x+) (%d+)")
        local m = a and asGuest and findByAddress("CheckPointBase", tonumber(a, 16)) or nil
        if m then
            if not (tgSent[name(m)] and now - tgSent[name(m)] < 5) then
                tgSent[name(m)] = now
                say("Mistle: we activated " .. name(m) .. " (state " .. tostring(st) .. ") -> the game's own path on the host: " .. guestInteract(m, me, 1))
            end
            local mRef = m
            tgFallback[name(m)] = { what = "Mistle", at = now, wait = 12, kind = 25, data = nameHash22(name(m)), done = function() return mRef.CheckPointState == 2 end }
        elseif a then
            say("Mistle: activation press at 0x" .. a .. ", but no Mistle with that address (or not in a host's world)")
        end
    end
    pcall(guestFallbackTick, now)
    if now - tgAt < 0.5 then return end
    tgAt = now
    if not asGuest or not valid(me) then
        if tgLast ~= "trigbtn" then tgLast = "trigbtn"; vmCmd("trigbtn") end
        return
    end
    local pl = try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    local rows = {}
    local function consider(o, isDoor)
        local l = try(function() return o:K2_GetActorLocation() end)
        if not l then return end
        local d2 = (l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2
        if d2 < 2500 * 2500 then rows[#rows + 1] = { o = o, d2 = d2, door = isDoor } end
    end
    if wantDoors then
        for _, d in ipairs(FindAllOf("DoorBase") or {}) do
            if valid(d) then
                local n, st = name(d), try(function() return d.DoorState end)
                -- his own game opened the door after his press (seen within 8 m, up to 5 s after the press)
                local prev = tgDoorSt[n]
                tgDoorSt[n] = st
                if (prev == 0 or prev == 4) and (st == 1 or st == 2) and tgPressAt[n] and now - tgPressAt[n] < 5 then
                    tgPressAt[n] = nil
                    say("door: " .. n .. " opened on our side after our press (state " .. tostring(prev) .. " -> " .. tostring(st) .. ") -> told the host " .. tostring(fsToHost(26, nameHash22(n))))
                end
                local left = (st == 0 or st == 4) and doorLeftToHost(d) or nil
                if not left and (st == 0 or st == 4) then
                    local missing = doorKeysMissing(d, me)
                    if #missing > 0 then left = "locked (we lack " .. table.concat(missing, ", ") .. ")" end
                end
                if left and not tgLeft[n] then tgLeft[n] = true; say("door: " .. n .. " is " .. left .. " -> its prompt stays the game's own for us") end
                -- (12-13, owner's note from the third 3-player session: the friend opened a door "that was locked" from his side) a door
                -- opens only from where the game lets a player bind to it, its BindingArea (one-way shortcut doors have it on one side):
                -- the guest's prompt comes only while his character is inside it, as the host's does. guest_door_side=0 switches it off.
                if (st == 0 or st == 4) and not left and not iniHas("guest_door_side=0") then
                    -- the box itself (centre, yaw, scaled extent, 0.5 m slack), not an overlap: a copy's area may not report overlaps here
                    local ba = try(function() return d.BindingArea end)
                    local c = valid(ba) and try(function() return ba:K2_GetComponentLocation() end)
                    local r = valid(ba) and try(function() return ba:K2_GetComponentRotation() end)
                    local e = valid(ba) and try(function() return ba:GetScaledBoxExtent() end)
                    local inside = nil
                    if c and r and e and pl then
                        local yr = math.rad(-(r.Yaw or 0))
                        local dx, dy = pl.X - c.X, pl.Y - c.Y
                        local lx, ly = dx * math.cos(yr) - dy * math.sin(yr), dx * math.sin(yr) + dy * math.cos(yr)
                        inside = math.abs(lx) <= e.X + 50 and math.abs(ly) <= e.Y + 50 and math.abs(pl.Z - c.Z) <= e.Z + 150
                    end
                    if inside == false then
                        left = "not reachable from where we stand (outside its binding area)"
                        tgSideNote = tgSideNote or {}
                        if not tgSideNote[n] then tgSideNote[n] = true; say("door: " .. n .. " can only be opened from inside its binding area -> no prompt for us here") end
                    end
                end
                if (st == 0 or st == 4) and not left then consider(d, true) end
            end
        end
    end
    if wantMistles then
        for _, m in ipairs(FindAllOf("CheckPointBase") or {}) do
            if valid(m) and try(function() return m.CheckPointState end) ~= 2 then consider(m, false) end
        end
    end
    if wantReleasers then
        for _, m in ipairs(FindAllOf("RadarMapReleaser") or {}) do
            if valid(m) and try(function() return m.bMapReleased end) == false then consider(m, false) end
        end
    end
    table.sort(rows, function(x, y) return x.d2 < y.d2 end)
    local parts = {}
    for i = 1, math.min(16, #rows) do
        local a = try(function() return rows[i].o:GetAddress() end)
        if a then parts[#parts + 1] = string.format("%X", a) end
    end
    local line = "trigbtn " .. table.concat(parts, " ")
    if line ~= tgLast then
        tgLast = line
        vmCmd(line)
    end
end
-- Log only (trig_census=1; 2026-11-26, for the vestige after the first boss: on the guest his press started his own scene, which
-- waited for the host; the host could use it only after the guest left). In co-op, every 2 s: the interactable triggers within 4 m of
-- our character with class, state, visibility and the game's own button / authorization answer for us; a line when that changes.
tcAt, tcLast, tcLines = -1000, nil, 0
function trigCensusTick()
    if not iniHas("trig_census=1") then return end
    local now = os.clock()
    if now - tcAt < 2 then return end
    tcAt = now
    if not streamSettled(now) or not worldSettledAfterTravel(now) then return end
    local players = 0
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(p) then players = players + 1 end end
    if players < 2 then tcLast = nil; return end
    local me = try(function() return localPC().Pawn end)
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    local rows = {}
    for _, t in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        local l = valid(t) and try(function() return t:K2_GetActorLocation() end)
        if l then
            local d = math.sqrt((l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2) / 100
            if d < 4 then rows[#rows + 1] = { t = t, d = d } end
        end
    end
    table.sort(rows, function(a, b) return a.d < b.d end)
    local parts = {}
    for i = 1, math.min(6, #rows) do
        local t = rows[i].t
        local cls = try(function() return t:GetClass():GetFName():ToString() end) or "?"
        parts[#parts + 1] = string.format("%s (%s) state %s visible %s button %s auth %s mistle %s door %s", name(t), cls, tostring(try(function() return t.State end)),
            tostring(try(function() return t.bGimmickVisibility end)), tostring(try(function() return t:IsActionButtonActive(me) end)),
            tostring(try(function() return t:IsAuthorization(me) end)), tostring(try(function() return t.CheckPointState end)), tostring(try(function() return t.DoorState end))) ..
            (cls:find("RadarMapReleaser", 1, true) and (" released " .. tostring(try(function() return t.bMapReleased end))) or "")
    end
    local line = table.concat(parts, " | ")
    if line ~= tcLast then
        tcLast = line
        tcLines = tcLines + 1
        if tcLines <= 200 then log("trigger census: " .. (line ~= "" and line or "none within 4 m")) end
    end
end
-- The vestige after the first boss (owner 11-26: "picking up the vestige from the boss is still not possible"): on the host its starter
-- (BP_ScenarioPlayTrigger_e01806_Starter) was active and visible, but its button answered no while a guest was there (in vanilla a boss
-- kill ends the session, so a host never meets it with a guest). host_vestige=1: in co-op the host's story starters within 25 m that are
-- active (State 1) and visible go to CoopNative's trigger list, which turns only their "no" into a yes; their own input then runs as in
-- single player, and the memory machinery takes the guests along.
hvAt, hvLast = -1000, nil
function hostVestigeTick()
    if not iniHas("host_vestige=1") then return end
    local now = os.clock()
    if now - hvAt < 1 then return end
    hvAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    if not streamSettled(now) or not worldSettledAfterTravel(now) then return end
    local players = 0
    for _, pc in ipairs(FindAllOf("ActionPlayerController_C") or {}) do if valid(pc) then players = players + 1 end end
    local parts, names = {}, {}
    local me = try(function() return localPC().Pawn end)
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if players >= 2 and pl then
        for _, t in ipairs(FindAllOf("FieldTriggerBase") or {}) do
            local cls = valid(t) and try(function() return t:GetClass():GetFName():ToString() end) or ""
            if cls:find("ScenarioPlayTrigger", 1, true) and cls:find("Starter", 1, true) and try(function() return t.State end) == 1 and
               try(function() return t.bGimmickVisibility end) == true then
                local l = try(function() return t:K2_GetActorLocation() end)
                if l and (l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2 < 2500 * 2500 and #parts < 16 then
                    parts[#parts + 1] = string.format("%X", try(function() return t:GetAddress() end) or 0)
                    names[#names + 1] = name(t)
                end
            end
        end
    end
    local line = "trigbtn " .. table.concat(parts, " ")
    if line ~= hvLast then
        hvLast = line
        vmCmd(line)
        log("vestige (host): story starter(s) open for us in co-op: " .. (#names > 0 and table.concat(names, ", ") or "none"))
    end
end
-- (11-26 20:36) the guest's rotten Mistle: his animation played on the host's copy of him, but the host was far away and the engine
-- does not tick a character nobody sees, so the animation's cue (which releases the map) never fired until the host came near. On the
-- host the guests' character meshes therefore always tick their pose (MeshComponentUpdateFlag AlwaysTickPose 1; the cues fire).
-- (11-29 15:00, owner: "he was phasing in the home base as well, but walking out of the host's line of sight fixed it") the guests' meshes
-- start at 0 (AlwaysTickPoseAndRefreshBones); setting 1 LOWERED that to "refresh the bones only while rendered", on the host only (where
-- the phasing shows), so his pose and bounds depended on the host's view after every new character / move. Now the flag is only ever
-- raised to 0 (always tick and always refresh the bones), which still fires the cues.
hgmAt, hgmDone = -1000, {}
function hostGuestMeshTick()
    local now = os.clock()
    if now - hgmAt < 5 then return end
    hgmAt = now
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local m = valid(g) and try(function() return g.Mesh end)
        local uf = valid(m) and try(function() return m.MeshComponentUpdateFlag end)
        if type(uf) == "number" and uf ~= 0 then
            local before = uf
            local ok = pcall(function() m.MeshComponentUpdateFlag = 0 end)
            local n = name(g)
            if not hgmDone[n] then hgmDone[n] = true; log("guest animation: " .. n .. "'s mesh always ticks and refreshes its bones, seen or not (update flag " .. tostring(before) .. " -> 0) " .. tostring(ok)) end
        end
    end
end
hdPending, hdLines = {}, 0
function hostGuestPawnNear(l)
    local best, bd
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local gl = valid(g) and try(function() return g:K2_GetActorLocation() end)
        if gl then
            local d2 = l and ((gl.X - l.X) ^ 2 + (gl.Y - l.Y) ^ 2 + (gl.Z - l.Z) ^ 2) or 0
            if not bd or d2 < bd then best, bd = g, d2 end
        end
    end
    return best, bd and math.sqrt(bd) / 100 or nil
end
function hostSay(s) hdLines = hdLines + 1; if hdLines <= 150 then log(s) end end
function hostDoorIn(kind, data)
    if kind == 24 then
        local hash, ty = data % 4194304, data // 4194304
        local d = findByHash("DoorBase", hash)
        if not d then hostSay("door: the guest pressed a door that is not here (hash " .. hash .. ")"); return end
        local n, st = name(d), try(function() return d.DoorState end)
        if st == 1 or st == 2 then hostSay("door: the guest pressed " .. n .. ", already opening/open here (state " .. tostring(st) .. ")"); return end
        -- (11-26) a lever door or a story-locked door is never opened from a guest's press, also checked here on the host
        local left = doorLeftToHost(d)
        if left then hostSay("door: the guest pressed " .. n .. ", but it is " .. left .. " -> refused (its lever / the story opens it)"); return end
        local g, dist = hostGuestPawnNear(try(function() return d:K2_GetActorLocation() end))
        if not valid(g) then hostSay("door: the guest pressed " .. n .. ", but his character is not here"); return end
        if hdPending[n] then return end   -- press and release of one push: opened once
        local act = try(function() return d:IsActionButtonActive(g) end)
        local auth = try(function() return d:IsAuthorization(g) end)
        local cond = try(function() return d:CheckExecuteCondition(d, g) end)
        if auth == false or cond == false then
            hostSay(string.format("door: the guest pressed %s (%.1f m away), but for him authorization %s, condition %s -> refused", n, dist or -1, tostring(auth), tostring(cond)))
            return
        end
        -- 11-26 18:31 test: running the door's input for his character here left it closed (state 4 -> 4), and his own run of it crashed
        -- his game. The door is set to its own "opening" state instead (replicated; OnRep_DoorState plays the opening on every PC);
        -- if it is not open 4 s later, OpenImmediate.
        local a, ea = pcall(function() d.DoorState = 1 end)
        local b, eb = pcall(function() d:OnRep_DoorState() end)
        hdPending[n] = { d = d, at = os.clock(), from = st }
        hostSay(string.format("door: the guest pressed %s (input %d, %.1f m away; for him: button %s, authorization %s, condition %s) -> opening: state %s %s, OnRep %s, now %s",
            n, ty, dist or -1, tostring(act), tostring(auth), tostring(cond), tostring(st), a and "-> 1" or ("FAILED " .. tostring(ea):sub(1, 60)),
            b and "ok" or tostring(eb):sub(1, 60), tostring(try(function() return d.DoorState end))))
    elseif kind == 26 then
        local d = findByHash("DoorBase", data)
        if not d then return end
        local n = name(d)
        hdPending[n] = hdPending[n] or { d = d, at = os.clock() }
        hdPending[n].localAt = os.clock()
        hostSay("door: " .. n .. " opened on the guest's side (state here " .. tostring(try(function() return d.DoorState end)) .. ")")
    elseif kind == 29 then
        local hash, clsCode = data % 4194304, data // 4194304
        local tr = findByHash(TRIG_CLASSES[clsCode] or "DoorBase", hash)
        if not tr then hostSay("interaction: the guest used a " .. tostring(TRIG_CLASSES[clsCode]) .. " that is not here (hash " .. hash .. ")"); return end
        local g, dist = hostGuestPawnNear(try(function() return tr:K2_GetActorLocation() end))
        if not valid(g) then hostSay("interaction: the guest's character is not here"); return end
        hostSay(string.format("interaction: the guest uses %s (%.1f m away) -> his animation on our copy of him: %s", name(tr), dist or -1, playInteraction(tr, g)))
        -- (11-27 08:23, owner: the map reveal came ~2 s after his animation) the game releases the map ~0.5 s after the press
        -- (host's own purification 11-26 19:21:26.77 press -> 27.39 released and saved), not at the end of the animation: so the
        -- host releases it 0.5 s after his interaction arrives; his 4-s fallback (kind 27) stays as the safety net
        if clsCode == 2 then rmPending[hash] = os.clock() + 0.5 end
    elseif kind == 27 then
        -- (11-26) the guest purified a rotten Mistle: released here as the game does it after its animation (MulticastReleaseMap runs
        -- on every PC; bMapReleased is replicated), then its save event; the guest's own world gets it through the progress mirror
        local m = findByHash("RadarMapReleaser", data)
        if not m then hostSay("rotten Mistle: the guest purified one that is not here (hash " .. data .. ")"); return end
        local n, was = name(m), try(function() return m.bMapReleased end)
        if was == true then hostSay("rotten Mistle: the guest purified " .. n .. ", already released here"); return end
        local a, ea = pcall(function() m:MulticastReleaseMap() end)
        local mid = try(function() return m.bMapReleased end)
        local b, eb = true, nil
        if mid ~= true then b, eb = pcall(function() m.bMapReleased = true; m:OnRepMapReleased() end) end
        local c, ec = pcall(function() m:HoldStateEvent_OnNotifySave() end)
        hostSay(string.format("rotten Mistle: the guest purified %s -> MulticastReleaseMap %s (released %s -> %s)%s, saved %s", n, a and "ok" or tostring(ea):sub(1, 60),
            tostring(was), tostring(try(function() return m.bMapReleased end)), mid ~= true and (", flag set by us " .. (b and "ok" or tostring(eb):sub(1, 60))) or "",
            c and "ok" or tostring(ec):sub(1, 60)))
    elseif kind == 25 then
        local m = findByHash("CheckPointBase", data)
        if not m then hostSay("Mistle: the guest activated a Mistle that is not here (hash " .. data .. ")"); return end
        local n, st = name(m), try(function() return m.CheckPointState end)
        if st == 2 then hostSay("Mistle: the guest activated " .. n .. ", already open here"); return end
        local a, ea = pcall(function() m:OpenImmediate() end)
        local st2 = try(function() return m.CheckPointState end)
        local b, eb = pcall(function() m:Multicast_InitState(true) end)
        local c, ec = pcall(function() m:HoldStateEvent_OnNotifySave() end)
        hostSay(string.format("Mistle: the guest activated %s -> opened in our world: OpenImmediate %s (state %s -> %s), every PC %s, saved %s (flag %s)", n,
            a and "ok" or tostring(ea):sub(1, 60), tostring(st), tostring(st2), b and "ok" or tostring(eb):sub(1, 60), c and "ok" or tostring(ec):sub(1, 60),
            tostring(try(function() return m.HoldStateFlagName:ToString() end))))
    end
end
rmPending = {}
function hostRottenTick()
    local now = os.clock()
    for h, at in pairs(rmPending) do
        if now >= at then rmPending[h] = nil; pcall(hostDoorIn, 27, h) end
    end
end
function hostDoorTick()
    pcall(hostRottenTick)
    local now = os.clock()
    for n, p in pairs(hdPending) do
        local st = valid(p.d) and try(function() return p.d.DoorState end)
        if st == 2 then
            local ok = pcall(function() p.d:HoldStateEvent_OnNotifySave() end)
            hostSay("door: " .. n .. " is open in our world -> saved " .. tostring(ok) .. " (flag " .. tostring(try(function() return p.d.HoldStateFlagName:ToString() end)) .. ")")
            hdPending[n] = nil
        elseif st ~= 2 and now - p.at > 4 and not p.forced then
            p.forced = true
            local ok, er = pcall(function() p.d:OpenImmediate() end)
            hostSay("door: " .. n .. " not open 4 s after the guest's press (state " .. tostring(st) .. ") -> OpenImmediate " .. (ok and "ok" or tostring(er):sub(1, 80)) ..
                ", state " .. tostring(try(function() return p.d.DoorState end)))
        elseif st ~= p.lastSt then
            p.lastSt = st
            hostSay("door: " .. n .. " state " .. tostring(st) .. " (" .. string.format("%.1f", now - p.at) .. " s after the guest's press)")
        elseif not valid(p.d) or now - p.at > 20 then
            if valid(p.d) then hostSay("door: " .. n .. " not opened within 20 s of the guest's press (state " .. tostring(st) .. ")") end
            hdPending[n] = nil
        end
    end
end
PM_KINDS = {
    { cls = "ChestBase", field = "ChestState", done = 2, what = "chest" },
    { cls = "CheckPointBase", field = "CheckPointState", done = 2, what = "Mistle" },
    { cls = "DoorBase", field = "DoorState", done = 2, what = "door" },
    { cls = "RadarMapReleaser", field = "bMapReleased", done = true, what = "rotten Mistle" },
}
pmSeen, pmSaved, pmAt, pmLines = {}, {}, -1000, 0
function progressMirrorTick()
    if not iniHas("progress_mirror=1") then return end
    local now = os.clock()
    if now - pmAt < 1 then return end
    pmAt = now
    local players = 0
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(p) then players = players + 1 end end
    if players < 2 then pmSeen = {}; return end
    for _, k in ipairs(PM_KINDS) do
        for _, o in ipairs(FindAllOf(k.cls) or {}) do
            if valid(o) then
                local n = name(o)
                local st = try(function() return o[k.field] end)
                if st ~= nil then
                    local done = st == k.done
                    local prev = pmSeen[n]
                    pmSeen[n] = done
                    if prev == false and done and not pmSaved[n] then
                        pmSaved[n] = true
                        local ok, er = pcall(function() o:HoldStateEvent_OnNotifySave() end)
                        pmLines = pmLines + 1
                        if pmLines <= 100 then
                            log("progress mirror: " .. k.what .. " " .. n .. " opened during co-op -> saved here " .. (ok and "(HoldStateEvent_OnNotifySave)" or ("FAILED " .. tostring(er):sub(1, 100))) ..
                                ", flag " .. tostring(try(function() return o.HoldStateFlagName:ToString() end)))
                        end
                    end
                end
            end
        end
    end
end
function hpRefillTick()
    local r = hpRefill
    if not r then return end
    local now = os.clock()
    if now > r.untilT then hpRefill = nil; return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local p = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local n = valid(p) and name(p) or nil
        if n and n:find("BP_Player_C", 1, true) and not r.done[n] and not r.old[n] then
            local mx = try(function() return helper:GetMaxHealth(p) end)
            local hp = try(function() return helper:GetHealth(p) end)
            if type(mx) == "number" and mx > 0 then
                r.first[n] = r.first[n] or mx
                if mx > r.first[n] + 0.5 or (now > r.untilT - 0.5 and type(hp) == "number" and hp < mx - 0.5) then
                    r.done[n] = true
                    local ok = pcall(function() helper:SetHealth(p, mx) end)
                    log(string.format("group teleport: %s health %s -> %s (maximum %s at the spawn; a Mistle teleport follows a rest) %s", n, tostring(hp),
                        tostring(mx), tostring(r.first[n]), tostring(ok)))
                end
            end
        end
    end
end
-- Chain follow (chain_follow=1, host; owner 11-27: "anytime my character is created and I get control of it, the guest should get to
-- move his too"). Solo chain trace 11-27: during a story chain the host's game swaps its character for a PlayerSpawner placeholder
-- at the target (no body, no physics), streams the target's levels and only then creates the new character (8 times from the
-- boss kill to Home Base); the guest's game cannot create characters, so his body stayed where it was and fell when the levels
-- under it went away (11-27 09:50:15 at the memory end), which also ended his own copy of the story chain.
-- Now: when our character is replaced by a placeholder or a hidden cutscene double, the guests are parked (held in the air, hidden:
-- the group-teleport hold, no fade, so their own copies of the cutscenes stay visible); once we have had control of our new
-- character for 1 s (a player character, visible, walking, no scene playing, move input not ignored), each guest gets a short fade
-- and a new character next to us (his arrival hold waits for his levels). The memory end follows the same rule.
function hostInControlNow()
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(p) or not name(p):find("BP_Player_C", 1, true) then return false end
    if try(function() return p.bHidden end) == true then return false end
    local cm = try(function() return p.CharacterMovement end)
    if not valid(cm) or try(function() return cm.MovementMode end) ~= 1 then return false end
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    if try(function() return sm:IsScenarioPlaying(p) end) == true then return false end
    if try(function() return pc:IsMoveInputIgnored() end) == true then return false end
    return true
end
hicSince = nil
function hostInControl(sec) return hicSince ~= nil and os.clock() - hicSince >= (sec or 1.0) end
cfArmed, cfLastCtl = true, nil
-- Guest restore (11-27, guest_restore=1; CoopNative starts the game's own player move for his controller next to ours, see coopnative.c).
-- Host: each controller listed in CoopNative.grestore gets a new character from that move; it is held still (flying, no gravity) and his
-- PC is told (CoopRestoreWait); once his PC reports its levels loaded (kind 31), or after 20 s, it walks again. Guest: on CoopRestoreWait,
-- reports (kind 31) when every streaming level that should be loaded and shown is, for 1 s, with a character of his own.
-- Staged (default since the 11-27 21:08 guest crash; guest_restore_together=1 = the old same-call move): CoopNative only queues his move
-- ("S" lines); his old character is held where it is, and his move (RequestPlayerSpawn without the appear effect, next to us) starts once
-- our new character is here and his PC has reported (kind 31: levels loaded, our character there) or 20 s passed; up to 3 tries.
-- (11-27 round 2) the place is the game's target for our move, and he is released only with a floor under him (else moved next to us).
-- He fell off the blood code scene's small invisible floor (BlockingVolume_GetBC_Kyosenshi) from 1.2 m to our right: on this host the
-- floor under him is asked of his movement (K2_FindFloor, as hbFloorOk); none -> he is put at spots 0.9 m around our character until one
-- has a floor (then at ours); 40 s at most, then released anyway.
function grFloorOk(p)
    local cm = valid(p) and try(function() return p.CharacterMovement end) or nil
    local loc = valid(p) and try(function() return p:K2_GetActorLocation() end) or nil
    if not valid(cm) or not loc then return true, "no movement" end
    local res = {}
    local ok, er = pcall(function() cm:K2_FindFloor(loc, res) end)
    if not ok or res.bBlockingHit == nil then return true, "floor check unavailable (" .. tostring(er):sub(1, 80) .. ")" end
    local good = res.bBlockingHit == true and res.bWalkableFloor == true and type(res.FloorDist) == "number" and res.FloorDist < 200
    return good, string.format("hit %s walkable %s dist %s at %.0f,%.0f,%.0f", tostring(res.bBlockingHit), tostring(res.bWalkableFloor), tostring(res.FloorDist), loc.X, loc.Y, loc.Z)
end
function grFloorGate(e)
    local ok, info = grFloorOk(e.held)
    if ok then
        if e.floorLogged ~= "ok" then e.floorLogged = "ok"; log("guest restore: floor under " .. name(e.held) .. ": " .. info) end
        return true
    end
    if os.clock() - e.heldAt > 40 then log("guest restore: still no floor under " .. name(e.held) .. " after 40 s (" .. info .. ") -> released anyway"); return true end
    if e.floorTried then return false end
    e.floorTried = true
    local our = try(function() return localPC().Pawn end)
    local ol = valid(our) and name(our):find("BP_Player_C", 1, true) and try(function() return our:K2_GetActorLocation() end) or nil
    local yaw = valid(our) and try(function() return our:K2_GetActorRotation().Yaw end) or 0
    if not ol then log("guest restore: no floor under " .. name(e.held) .. " (" .. info .. "), our character is not here to stand next to -> held"); e.floorTried = false; return false end
    local r = { Pitch = 0, Yaw = yaw, Roll = 0 }
    for _, a in ipairs({ 180, 90, -90, 0, 135, -135, 45, -45 }) do
        local yr = math.rad(yaw + a)
        local cand = { X = ol.X + math.cos(yr) * 90, Y = ol.Y + math.sin(yr) * 90, Z = ol.Z + 5 }
        pcall(function() e.held:K2_TeleportTo(cand, r) end)
        local ok2, info2 = grFloorOk(e.held)
        if ok2 then log("guest restore: no floor under " .. name(e.held) .. " (" .. info .. ") -> moved " .. a .. " degrees from our facing, 0.9 m from us: " .. info2); return true end
    end
    pcall(function() e.held:K2_TeleportTo({ X = ol.X, Y = ol.Y, Z = ol.Z + 5 }, r) end)
    local ok3, info3 = grFloorOk(e.held)
    log("guest restore: no floor under " .. name(e.held) .. " (" .. info .. ") nor 0.9 m around us -> put at our own spot: " .. info3)
    return ok3
end
grList, grWaitAt, grStable, grReadyAt = {}, nil, nil, nil
-- (11-27 22:57 the host crashed inside UE4SS's object search at the memory start, as 11-03 / 11-27 22:22: more searches per second
-- make it likelier) the role is looked up every 2 s, the guest's host-character search and the host's cutscene check run twice a second
grRole, grRoleAt, grHcAt, chAt = nil, -1000, -1000, -1000
function grRoleNow()
    if os.clock() - grRoleAt >= 2 then
        grRoleAt = os.clock()
        local g = appGS()
        grRole = valid(g) and try(function() return g.Role end) or nil
    end
    return grRole
end
-- Arrival gate (11-28, owner: "use game internal/native 'wait' function to make it so that both the host and guest leave the loading
-- screen at the same time"; v3 21:30: "recognize when things are being told to play and harness that function"), arrival_sync=1 on
-- both PCs. CoopNative holds the game's last wait before a cutscene / the memory sequence plays and writes CoopNative.arrive
-- ("<state> <tick> <kind>": 1 preparing, 2 ready to play; kind 1 cutscene, 2 memory). The guest sends state + 4 * kind to the host
-- (kind 33, again every 3 s while not 0). The host gives the go once neither PC is still preparing and, for a cutscene, his move next to
-- us is done (not a move that waits for the blood code scene; at the memory start his move comes after the memory sequence starts):
-- "CoopArriveGo" to him, and its own go (CoopNative.arrgo) half his ping later, so both start playing together.
arrGuest, arrMine, arrSentAt, arrGoAt, arrWhy = nil, 0, 0, -100, nil
function arrStateText(s)
    return ({ [0] = "out of the scene start", [1] = "preparing", [2] = "READY TO PLAY (held for the go)", [3] = "given the go" })[s] or tostring(s)
end
function arrRead()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.arrive", "r")
    if not f then return 0 end
    local t = f:read("*l") or ""
    f:close()
    local st, kd = t:match("^(%d) %d+ (%d)")
    return tonumber(st or t:match("^(%d)")) or 0, tonumber(kd) or 1
end
function arrGo(delayMs)
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.arrgo", "w")
    if f then f:write(tostring(delayMs or 0)); f:close() end
end
function arrRestoreBusy()
    for _, e in ipairs(grList or {}) do
        if not e.gaveUp and os.clock() - e.at < 60 then
            if e.held then return "his new character waits for his PC's report" end
            if e.check and not e.staged then return "his PC has not said yet where its character is" end
            if e.staged and not e.bcWait then return "his move next to us is still to come" end
        end
    end
    return nil
end
function arrGuestPing()
    -- (12-10, party framework) the slowest guest's ping: the go has to reach every guest
    local worst = 0
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            local p = try(function() return c.PlayerState.Ping end)
            if p and p * 4 > worst then worst = p * 4 end
        end
    end
    return worst
end
-- (11-28 21:35, owner: "she's phasing in and out again in the home base") host, Home Base: for 40 s after Home Base mode went on our
-- copy of a guest character, log every change of what our screen does with it (hidden, mesh visible, its parts on, movement mode)
hbPhase = {}
-- (11-29 14:15) also for 60 s after our tp / bringspawn (owner: "he's phased out after you brought him to the boss area"), not only in
-- Home Base; the native side logs the game's own dither ("PHASE CharaInvisible", "PHASE SetActorHiddenByDither") with phase_trace=1
phaseArm = -1000
function hbPhaseTick()
    if grRoleNow() ~= 3 then return end
    if not hbInBase() and os.clock() - phaseArm > 60 then return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        local ga = valid(g) and name(g):find("BP_Player_C", 1, true) and try(function() return g:GetAddress() end) or nil
        if ga and name(try(function() return localPC().Pawn end) or g):find("BP_Player_C", 1, true) then
            local e = hbPhase[ga]
            if not e or e.arm ~= phaseArm then e = { at = os.clock(), last = nil, n = 0, arm = phaseArm }; hbPhase[ga] = e end
            if os.clock() - e.at < 60 and e.n < 200 then
                -- (21:45 the host crashed in UE4SS's object search while v1 of this read his old character's AttachChildren during the
                -- Home Base load) no part list any more, and only once Home Base mode is on this character
                local m = try(function() return g.Mesh end)
                local line = string.format("hidden %s mesh %s hiddenInGame %s mode %s", tostring(try(function() return g.bHidden end)),
                    tostring(valid(m) and try(function() return m:IsVisible() end)), tostring(valid(m) and try(function() return m.bHiddenInGame end)),
                    tostring(try(function() return g.CharacterMovement.MovementMode end)))
                if line ~= e.last then
                    e.last = line; e.n = e.n + 1
                    log(string.format("hb phase: %s %s", name(g), line))
                end
            end
        end
    end
end
-- (11-28 22:00, owner: "the guest gets the same animation and camera movement + effects and stands beside the host" at the memory
-- start) study recorder, test switch memory_intro_trace=1 (test copies only): for 25 s from the memory start (our memory gate file,
-- kind 2) log on change: our camera target and its place (rounded), every player character (place, hidden, current montage) and every
-- level sequence actor. Logs only.
miAt, miLast = nil, {}
function miLog(key, line)
    if miLast[key] == line then return end
    miLast[key] = line
    log("memory intro: " .. key .. " " .. line)
end
function miLoc(v) return v and string.format("%.0f,%.0f,%.0f", v.X, v.Y, v.Z) or "?" end
function memIntroTick()
    if not iniHas("memory_intro_trace=1") then return end
    local st, kd = arrRead()
    if st ~= 0 and kd == 2 and not miAt and os.clock() - (miDoneAt or -100) > 60 then miAt, miLast = os.clock(), {}; log("memory intro: recording 25 s") end
    if not miAt then return end
    if os.clock() - miAt > 25 then miAt, miDoneAt = nil, os.clock(); log("memory intro: recording over"); return end
    local pc = localPC()
    if not valid(pc) then return end
    local vt = try(function() return pc:GetViewTarget() end)
    miLog("view", valid(vt) and name(vt) or "none")
    local cm = try(function() return pc.PlayerCameraManager end)
    if valid(cm) then
        local l = try(function() return cm:GetCameraLocation() end)
        local r = try(function() return cm:GetCameraRotation() end)
        if l and r then
            miLog("camera", string.format("%.0f,%.0f,%.0f pitch %.0f yaw %.0f (fov %s)", math.floor(l.X / 50 + 0.5) * 50, math.floor(l.Y / 50 + 0.5) * 50,
                math.floor(l.Z / 50 + 0.5) * 50, math.floor(r.Pitch / 5 + 0.5) * 5, math.floor(r.Yaw / 5 + 0.5) * 5,
                tostring(try(function() return math.floor(cm:GetFOVAngle() + 0.5) end))))
        end
    end
    local mine = try(function() return pc.Pawn:GetAddress() end)
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) then
            local qa = try(function() return q:GetAddress() end)
            local anim = try(function() return q.Mesh:GetAnimInstance() end)
            local mt = valid(anim) and try(function() return anim:GetCurrentActiveMontage() end) or nil
            miLog(name(q), string.format("%s at %s hidden %s montage %s anim %s mode %s autoPose %s paused %s noSkel %s", qa == mine and "(ours)" or "(other)",
                miLoc(try(function() return q:K2_GetActorLocation() end)), tostring(try(function() return q.bHidden end)), valid(mt) and name(mt) or "none",
                valid(anim) and name(anim) or "none", tostring(try(function() return q.Mesh.AnimationMode end)),
                tostring(try(function() return q.Mesh.bOnlyAllowAutonomousTickPose end)), tostring(try(function() return q.Mesh.bPauseAnims end)),
                tostring(try(function() return q.Mesh.bNoSkeletonUpdate end))))
            miLog(name(q) .. " bones", introBones(q))
        end
    end
    for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do
        if valid(a) and not name(a):find("Default__", 1, true) then
            local sp = try(function() return a.SequencePlayer end)
            local playing = valid(sp) and try(function() return sp:IsPlaying() end) or false
            local seq = try(function() return a.LevelSequence:ToString() end) or "?"
            miLog(name(a), string.format("%s %s at %s", playing and "PLAYING" or "stopped", tostring(seq), miLoc(try(function() return a:K2_GetActorLocation() end))))
        end
    end
end
-- (11-28 22:15, owner chose "each sees own" for the memory intro) memory_intro_guest=1 (both PCs, off by default). The intro is the
-- level sequence Memory_<id>_ex (rec-1128-gate7: e01900_ex_2 played 26.30-40.45 on the host with its camera; on his PC the same actor
-- exists but never played, he stood beside the host's unanimated character). The host sends the sequence's name and position when its
-- intro starts; his PC plays its own copy from that position (the sequence's camera takes his view), and the host's character is hidden
-- on his screen while it plays. Which character his copy animates is traced natively (SEQ lines) for the next step.
introSent, introAt, introScanAt, hostIntroSp = {}, nil, 0, nil
function introHostPlaying()
    return hostIntroSp ~= nil and valid(hostIntroSp) and try(function() return hostIntroSp:IsPlaying() end) == true
end
-- (11-29 09:35 round 12: his PC set his place, by the next tick he was back at his old spot every time: his old character is held there
-- by our restore and its place is ours to decide) memory_intro_hostplace=1: while our intro plays, each guest character is put on our
-- intro place here, where his place is decided (hidden on our screen during our intro); his PC only plays the animation
hostIntroNoColl = {}
function introHostPlaceTick()
    if not iniHas("memory_intro_hostplace=1") or not hostIntroPlace then return end
    if not introHostPlaying() then
        -- our intro is over: the guest characters we put on our place collide again (his move next to us follows)
        for k, q in pairs(hostIntroNoColl) do
            if valid(q) then pcall(function() q:SetActorEnableCollision(true) end) end
            hostIntroNoColl[k] = nil
        end
        return
    end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        if valid(g) and name(g):find("BP_Player_C", 1, true) then
            local gl = try(function() return g:K2_GetActorLocation() end)
            local P = hostIntroPlace.l
            if gl and ((gl.X - P.X) ^ 2 + (gl.Y - P.Y) ^ 2 + (gl.Z - P.Z) ^ 2) > 50 * 50 then
                local ok = pcall(function() g:K2_SetActorLocationAndRotation(P, hostIntroPlace.r, false, {}, true) end)
                -- (no collision while it stands on our place: our character walks off from there when the intro ends)
                pcall(function() g:SetActorEnableCollision(false) end)
                local ga = try(function() return g:GetAddress() end)
                if ga then hostIntroNoColl[ga] = g end
                hostIntroPlaced = (hostIntroPlaced or 0) + 1
                if hostIntroPlaced <= 6 then
                    local now = try(function() return g:K2_GetActorLocation() end)
                    log(string.format("memory intro: the guest's %s put on our intro place %s for his intro (%s) -> now at %s", name(g), miLoc(P), ok and "ok" or "ERROR", now and miLoc(now) or "?"))
                end
            end
        end
    end
end
-- (11-29 20:35, owner: "still floating in the memory. rotation is off too"; float rec 20:34: during the intro the host's sequence puts
-- the host's mesh at relative z 0, yaw 0 (its base stays -78/-90); on the guest's PC our lift kept the base turn -90 -> turned 90
-- degrees) the host sends its mesh's relative place and turn while its intro plays (0.3 / 1 / 2 s in and on a change of 2+, 12 at
-- most): his PC uses exactly those for the host's character (CoopIntroMesh:x,y,z,pitch,yaw,roll)
function introHostMeshTick()
    if not hostIntroMeshAt or hostIntroMeshN >= 12 then return end
    local now = os.clock()
    local age = now - hostIntroMeshAt
    if age < 0.3 or now - hostIntroMeshSentAt < 0.25 then return end
    local me = try(function() return localPC().Pawn end)
    local m = valid(me) and try(function() return me.Mesh end) or nil
    local rl = valid(m) and try(function() return m.RelativeLocation end) or nil
    local rr = valid(m) and try(function() return m.RelativeRotation end) or nil
    if not (rl and rr) then return end
    local cur = { rl.X, rl.Y, rl.Z, rr.Pitch, rr.Yaw, rr.Roll }
    local due = hostIntroMeshN == 0 or (hostIntroMeshN == 1 and age >= 1) or (hostIntroMeshN == 2 and age >= 2)
    if not due and hostIntroMeshLast then
        for i = 1, 6 do if math.abs(cur[i] - hostIntroMeshLast[i]) >= 2 then due = true; break end end
    end
    if not due then return end
    hostIntroMeshN, hostIntroMeshLast, hostIntroMeshSentAt = hostIntroMeshN + 1, cur, now
    local msg = string.format("CoopIntroMesh:%.1f,%.1f,%.1f,%.1f,%.1f,%.1f", cur[1], cur[2], cur[3], cur[4], cur[5], cur[6])
    fsToGuests(msg)
    if hostIntroMeshN <= 4 then log(string.format("memory intro: our mesh in our intro at %.1f s: place %.1f,%.1f,%.1f turn %.1f,%.1f,%.1f -> sent", age, cur[1], cur[2], cur[3], cur[4], cur[5], cur[6])) end
end
function introHostTick()
    if not iniHas("memory_intro_guest=1") or grRoleNow() ~= 3 then return end
    pcall(introHostPlaceTick)
    if hostIntroG then
        if introHostPlaying() then pcall(introOtherTick, hostIntroG); pcall(introHostMeshTick)
        else pcall(introOtherEnd); hostIntroG = nil end
    end
    local st, kd = arrRead()
    if st ~= 0 and kd == 2 then introAt = os.clock() end
    -- (11-29 08:50, owner: "start a round with just the guest going to the memory so you can log what animation is playing on their
    -- end") without co-op there is no memory gate: a slow scan (1 s) finds the intro too, so a solo game logs its own intro the same way
    if not introAt or os.clock() - introAt > 40 then
        if os.clock() - introScanAt < 1 then return end
        introScanAt = os.clock()
    end
    for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do
        local n = valid(a) and name(a) or ""
        if n:match("^Memory_.-_ex") and not introSent[n] then
            local sp = try(function() return a.SequencePlayer end)
            if valid(sp) and try(function() return sp:IsPlaying() end) then
                introSent[n] = true
                hostIntroSp = sp
                do
                    local mine = try(function() return localPC().Pawn end)
                    local ml = valid(mine) and try(function() return mine:K2_GetActorLocation() end) or nil
                    local mr = valid(mine) and try(function() return mine:K2_GetActorRotation() end) or nil
                    hostIntroPlace = ml and mr and { l = { X = ml.X, Y = ml.Y, Z = ml.Z }, r = { Pitch = mr.Pitch, Yaw = mr.Yaw, Roll = mr.Roll } } or nil
                    hostIntroPlaced = 0
                end
                local pos = try(function() return sp:GetPlaybackPosition() end) or 0
                -- (step 2) the binding the memory level's script set with AddBinding (our character in the lead role): its id goes along,
                -- so his PC binds its own character to the same slot
                local bstr = ""
                local bo = try(function() return a.BindingOverrides end)
                local bd = valid(bo) and try(function() return bo.BindingData end) or nil
                if bd then
                    pcall(function() bd:ForEach(function(i, e)
                        local d = e:get()
                        local id = d.ObjectBindingId
                        local g = id.Guid
                        local line = string.format("%d,%d,%d,%d,%d,%d", g.A, g.B, g.C, g.D, id.SequenceID, id.Space)
                        local obj = try(function() return d.Object:Get() end)
                        log("memory intro: our intro's binding " .. tostring(i) .. ": " .. line .. " -> " .. (valid(obj) and name(obj) or "?"))
                        if bstr == "" then bstr = line end
                    end) end)
                end
                -- (11-29 09:42 round 13) and our intro place: his PC sets the same place (ours alone did not reach his PC: his character's
                -- place gets there only as a correction to his moves, and he does not move during the intro)
                local pstr = hostIntroPlace and string.format("|%.1f,%.1f,%.1f,%.1f", hostIntroPlace.l.X, hostIntroPlace.l.Y, hostIntroPlace.l.Z, hostIntroPlace.r.Yaw) or ""
                fsToGuests(string.format("CoopIntro:%s:%.2f:%s%s", n, pos, bstr, pstr))
                pcall(floatRecArm)
                hostIntroMeshAt, hostIntroMeshN, hostIntroMeshLast, hostIntroMeshSentAt = os.clock(), 0, nil, -100
                local A1, B1, C1, D1 = bstr:match("^(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)")
                hostIntroG = A1 and { sp = sp, bind = { Guid = { A = tonumber(A1), B = tonumber(B1), C = tonumber(C1), D = tonumber(D1) } } } or nil
                pcall(function() introLogSlots("our intro", introSlots(sp)) end)
                -- the recorder (memory_intro_trace=1) follows our own intro too, also without co-op
                if iniHas("memory_intro_trace=1") and not miAt then miAt, miLast = os.clock(), {}; log("memory intro: recording 25 s (our intro started)") end
                local me = try(function() return localPC().Pawn end)
                log("memory intro: our character " .. (valid(me) and name(me) or "?") .. " is " .. introGender(me) .. " (" ..
                    tostring(try(function() return name(me.Mesh:GetAnimInstance()) end)) .. ")")
                if valid(me) then pcall(introMeshes, "our", me) end
                log(string.format("memory intro: ours %s plays (at %.2f s of %.1f) -> his PC plays it too", n, pos, try(function() return sp:GetLength() end) or -1))
            end
        end
    end
end
giIntro = nil
-- (11-29 08:46 round 6) his mesh ran on the intro's AnimSequencerInstance for the whole intro, like the host's, and still did not move:
-- the host's character is male (ABP_PlayerMale), his is female (ABP_PlayerFemale), and an animation made for one skeleton does not play
-- on the other. A female player can do this memory alone, so the intro most likely holds a slot per gender and the level script picks
-- one. The sequence's slots (possessables) with their tracks are logged on both PCs, and his PC takes the other player slot when his
-- character's gender is not the host's.
function introSlots(sp)
    local out = {}
    local seq = try(function() return sp.Sequence end)
    local ms = valid(seq) and try(function() return seq.MovieScene end) or nil
    if not valid(ms) then return out end
    pcall(function() ms.Possessables:ForEach(function(_, e)
        local q = e:get()
        local g, pg = q.Guid, q.ParentGuid
        local cls = try(function() return name(q.PossessedObjectClass) end) or "?"
        out[#out + 1] = { A = g.A, B = g.B, C = g.C, D = g.D, name = try(function() return q.Name:ToString() end) or "?", cls = cls,
            top = (pg.A == 0 and pg.B == 0 and pg.C == 0 and pg.D == 0) }
    end) end)
    local tracks = {}
    pcall(function() ms.ObjectBindings:ForEach(function(_, e)
        local b = e:get()
        local g = b.ObjectGuid
        local names = {}
        pcall(function() b.Tracks:ForEach(function(_, t) local tt = t:get(); names[#names + 1] = valid(tt) and name(tt) or "?" end) end)
        tracks[string.format("%d,%d,%d,%d", g.A, g.B, g.C, g.D)] = table.concat(names, " ")
    end) end)
    for _, o in ipairs(out) do o.tracks = tracks[string.format("%d,%d,%d,%d", o.A, o.B, o.C, o.D)] or "" end
    return out
end
function introLogSlots(who, slots)
    for i, o in ipairs(slots) do
        log(string.format("memory intro: %s slot %d %s (%s)%s id %d,%d,%d,%d tracks: %s", who, i, o.name, o.cls, o.top and "" or " (part)", o.A, o.B, o.C, o.D, o.tracks):sub(1, 420))
    end
    if #slots == 0 then log("memory intro: " .. who .. " no slots readable") end
end
-- (11-29 09:07 round 8: every readable value of his lead mesh matched the host's in its intro, still no motion) study: the mesh
-- parts of a character (visible, which part they follow) and two of its bones' places, sampled by the recorder
function introMeshes(who, q)
    local cls = StaticFindObject("/Script/Engine.SkeletalMeshComponent")
    local list = valid(cls) and try(function() return q:K2_GetComponentsByClass(cls) end) or nil
    local parts = {}
    if list then
        pcall(function() list:ForEach(function(_, e)
            local c = e:get()
            if valid(c) then
                local mp = try(function() return c.MasterPoseComponent:Get() end)
                parts[#parts + 1] = string.format("%s%s%s", name(c), try(function() return c:IsVisible() end) and "" or " (hidden)",
                    valid(mp) and (" -> " .. name(mp)) or "")
            end
        end) end)
    end
    log("memory intro: " .. who .. " " .. name(q) .. " mesh parts: " .. table.concat(parts, ", "):sub(1, 600))
end
function introBones(q)
    local m = try(function() return q.Mesh end)
    if not valid(m) then return "no mesh" end
    local n = try(function() return m:GetNumBones() end) or 0
    if n < 2 then return "bones " .. tostring(n) end
    local out = {}
    for _, i in ipairs({ math.floor(n / 2), n - 1 }) do
        local bn = try(function() return m:GetBoneName(i) end)
        local l = bn and try(function() return m:GetSocketLocation(bn) end)
        out[#out + 1] = l and string.format("%s %.0f,%.0f,%.0f", try(function() return bn:ToString() end) or tostring(i), math.floor(l.X / 5 + 0.5) * 5,
            math.floor(l.Y / 5 + 0.5) * 5, math.floor(l.Z / 5 + 0.5) * 5) or ("bone " .. i .. " ?")
    end
    return table.concat(out, " | ")
end
-- (11-29 09:12 round 9: bound, his bones stayed low (z 20-65, a frame near the floor) while the host's stood (z 100-160) and moved a
-- little; ten rounds of taking his networked character into the running sequence did not get it to play) memory_intro_direct=1: the
-- slot is left alone; the intro's animation asset is read from the sequence (the lead slot's skeletal animation track) and played on
-- his mesh directly (single node, kept at the sequence's time), his character placed where the host's stands in the intro
function introAnim(g)
    if g.anim ~= nil then return g.anim end
    g.anim = false
    local seq = try(function() return g.sp.Sequence end)
    local ms = valid(seq) and try(function() return seq.MovieScene end) or nil
    if not valid(ms) or not g.bind then log("memory intro: no sequence data for the direct animation") return false end
    local G = g.bind.Guid
    pcall(function() ms.ObjectBindings:ForEach(function(_, e)
        local b = e:get()
        local og = b.ObjectGuid
        if og.A == G.A and og.B == G.B and og.C == G.C and og.D == G.D then
            b.Tracks:ForEach(function(_, t)
                local tr = t:get()
                if valid(tr) and name(tr):find("SkeletalAnimation", 1, true) and not g.anim then
                    tr.AnimationSections:ForEach(function(_, se)
                        local sec = se:get()
                        if valid(sec) and not g.anim then
                            local a = try(function() return sec.Params.Animation end)
                            if not valid(a) then a = try(function() return sec.Animation end) end
                            if not valid(a) then a = try(function() return sec.AnimSequence end) end
                            if valid(a) then
                                g.anim = a
                                g.animStart = try(function() return sec.StartTime end) or 0
                                g.animOffs = try(function() return sec.Params.StartOffset end) or 0
                                g.animRate = try(function() return sec.Params.PlayRate end) or 1
                                if g.animRate == 0 then g.animRate = 1 end
                            end
                        end
                    end)
                end
            end)
        end
    end) end)
    log(string.format("memory intro: the intro's animation for the lead slot: %s (section from %.2f s, offset %.2f, rate %.2f)",
        g.anim and name(g.anim) or "NOT FOUND", g.animStart or 0, g.animOffs or 0, g.animRate or 1))
    return g.anim
end
-- (11-29 09:29 round 11: K2_TeleportTo ran without an error but left him where he was, -16674,-10327; the animation ran there) the place
-- is set directly (teleport, no sweep) and kept: whenever he is more than 50 units off, it is set again
function introPlace(g, me, why)
    if not g.spot then return end
    local l, r = g.spot.l, g.spot.r
    local ok = pcall(function() me:K2_SetActorLocationAndRotation(l, r, false, {}, true) end)
    local now = try(function() return me:K2_GetActorLocation() end)
    g.placed = (g.placed or 0) + 1
    if g.placed <= 6 then
        log(string.format("memory intro: our %s set to the host's intro place %s (%s, %s) -> now at %s", name(me), miLoc(l), why, ok and "ok" or "ERROR", now and miLoc(now) or "?"))
    end
end
function introDirectPos(g)
    local t = try(function() return g.sp:GetPlaybackPosition() end) or 0
    return math.max(0, (t - (g.animStart or 0)) * (g.animRate or 1) + (g.animOffs or 0))
end
function introDirectApply(g, me, why)
    local a = introAnim(g)
    if not a then return false end
    local m = try(function() return me.Mesh end)
    if not valid(m) then return false end
    pcall(function() m:SetAnimationMode(1) end)
    local okp, ep = pcall(function() m:PlayAnimation(a, false) end)
    local pos = introDirectPos(g)
    pcall(function() m:SetPosition(pos, false) end)
    log(string.format("memory intro: %s plays the intro's animation %s directly (%s, at %.2f s) %s", name(me), name(a), why, pos,
        okp and "ok" or ("ERROR " .. tostring(ep):sub(1, 80))))
    return okp
end
-- (11-29 09:55, owner: "the guest spawned beside the host, so i think we can actually just turn on the visibility for both them at
-- this part ... he has to play his animation the guest end and vice versa the guest needs to play the animation on his end")
-- memory_intro_together=1: during the memory intro nobody is hidden, and each PC plays the intro's animation on the other player's
-- character too (the host's sequence animates only the host's character there, the guest's PC only his own)
introOtherDone = {}
function introOtherTick(g)
    if not iniHas("memory_intro_together=1") or not g then return end
    local mine = try(function() return localPC().Pawn:GetAddress() end)
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        local qa = valid(q) and not name(q):find("Default__", 1, true) and try(function() return q:GetAddress() end) or nil
        if qa and qa ~= mine then
            local e = introOtherDone[qa]
            local m = try(function() return q.Mesh end)
            if not e then
                e = { q = q, mode = (valid(m) and try(function() return m.AnimationMode end)) or 0, redo = 0 }
                introOtherDone[qa] = e
                pcall(function() q:SetActorHiddenInGame(false) end)
                introDirectApply(g, q, "the other player")
                -- (11-29 10:02 round 16: on the guest's screen the host stood half in the floor) the host's intro puts the host's actor at
                -- the intro's root (z 0), the sequencer makes up for that by itself; played directly, the pose sits a capsule half-height
                -- too low (bones z 50 instead of 135). On the guest's PC the host's mesh is lifted by that height while the intro plays.
                -- (11-29 10:26 round 19: lifted, and on his screen the host was on the floor again: a remote character's mesh offset is set
                -- every frame by the network smoothing from the character's base offset) the base offset itself is lifted
                -- (Character:CacheInitialMeshOffset), checked every tick, and set back when the intro ends
                if grRoleNow() ~= 3 and valid(m) then
                    pcall(introIkOff, e, q)
                    local bt = try(function() return q.BaseTranslationOffset end)
                    -- (11-29 14:30, owner: "the host is floating for the guest ... not in the correct rotation axis") the rotation from the
                    -- character's own base (BaseRotationOffset), not from the mesh's smoothed live rotation
                    local bq = try(function() return q.BaseRotationOffset end)
                    local rr = bq and quatToRot(bq) or try(function() return m.RelativeRotation end)
                    local hh = try(function() return q.CapsuleComponent:GetScaledCapsuleHalfHeight() end) or 0
                    if bt and rr and hh > 0 then
                        e.rel = { X = bt.X, Y = bt.Y, Z = bt.Z }
                        e.relRot = { Pitch = rr.Pitch, Yaw = rr.Yaw, Roll = rr.Roll }
                        e.lift = { X = bt.X, Y = bt.Y, Z = bt.Z + hh }
                        if introHostMesh then e.lift, e.liftRot = introHostMesh.l, introHostMesh.r end
                        local okc = pcall(function() q:CacheInitialMeshOffset(e.lift, e.liftRot or e.relRot) end)
                        local okl = pcall(function() m:K2_SetRelativeLocationAndRotation(e.lift, e.liftRot or e.relRot, false, {}, true) end)
                        log(string.format("memory intro: the host's %s mesh base lifted by %.0f for the intro (base %s, mesh %s)", name(q), hh, okc and "ok" or "ERROR", okl and "ok" or "ERROR"))
                    end
                end
            elseif valid(m) then
                local am = try(function() return m.AnimationMode end)
                local pl = try(function() return m:IsPlaying() end)
                if e.lift then
                    local rl = try(function() return m.RelativeLocation end)
                    if rl and rl.Z < e.lift.Z - 5 then
                        pcall(function() q:CacheInitialMeshOffset(e.lift, e.liftRot or e.relRot) end)
                        pcall(function() m:K2_SetRelativeLocationAndRotation(e.lift, e.liftRot or e.relRot, false, {}, true) end)
                        e.relift = (e.relift or 0) + 1
                        if e.relift <= 3 then log(string.format("memory intro: the host's mesh was down again (z %.0f) -> lifted again", rl.Z)) end
                    end
                end
                if (am ~= 1 or pl == false) and e.redo < 8 then
                    e.redo = e.redo + 1
                    introDirectApply(g, q, "the other player again (" .. e.redo .. ")")
                else
                    local want, have = introDirectPos(g), try(function() return m:GetPosition() end)
                    if have and math.abs(have - want) > 0.2 then pcall(function() m:SetPosition(want, false) end) end
                end
            end
        end
    end
end
function introMeshFromHost(v)
    local x, y, z, p, yw, r = v:match("^(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+)$")
    if not x then return end
    local L = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    local R = { Pitch = tonumber(p), Yaw = tonumber(yw), Roll = tonumber(r) }
    introHostMesh = { l = L, r = R }
    local n = 0
    for _, e in pairs(introOtherDone) do
        if e.lift and valid(e.q) then
            e.lift, e.liftRot = L, R
            local okc = pcall(function() e.q:CacheInitialMeshOffset(L, R) end)
            local okl = pcall(function() e.q.Mesh:K2_SetRelativeLocationAndRotation(L, R, false, {}, true) end)
            n = n + 1
            introMeshLines = (introMeshLines or 0) + 1
            if introMeshLines <= 6 then log(string.format("memory intro: the host's mesh in its intro: place %.1f,%.1f,%.1f turn %.1f,%.1f,%.1f -> set on %s (base %s, mesh %s)",
                L.X, L.Y, L.Z, R.Pitch, R.Yaw, R.Roll, name(e.q), okc and "ok" or "ERROR", okl and "ok" or "ERROR")) end
        end
    end
    if n == 0 then log("memory intro: the host's mesh values came, no lifted host character here (yet)") end
end
-- (11-29 21:15, owner: "he did the float thing again"; study hook 21:10:32: base -78 -> 2.0 by the game's copy with the mesh already
-- at +2.0, our FIRST lift (the host's values had replaced it 0.4 s later), then 1.8, 1.5 while the host walks) the writer chain:
-- 0x14689139B.. (IkHelperComponent capsule shrink: offset +0x138 clamped by CapsuleShrinkSetting.LimitLength +0x180, InterpThreshold
-- +0x194; bIsEffectiveShrink +0x1A4) -> 0x140653BC0 (body 0x1467C4AA0): every registered component (+0x118) gets relative Z =
-- its stored ORIGINAL Z (+0x128) - offset -> 0x14046E8F0 copies the mesh's Z into the base. The IK helper stored the lifted mesh as
-- its original; our restore set mesh and base, not its own copy, so it put the lift back whenever the host moved.
-- memory_intro_ik_off=1: the game's own switch (IkHelperComponent:SetAllIkHelperEffective) turns the host's IK helper off before our
-- lift and back on with its own settings after the restore.
function introIkOff(e, q)
    if not iniHas("memory_intro_ik_off=1") then return end
    local d = StaticFindObject("/Script/Extensions.Default__IkHelperComponent")
    if not valid(d) then log("memory intro: no IkHelperComponent default object -> IK left alone"); return end
    local ik = try(function() return d:GetIkHelperComponent(q.Mesh) end)
    if not valid(ik) then log("memory intro: the host's " .. name(q) .. " has no foot IK helper -> left alone"); return end
    e.ikShrink = try(function() return ik.bIsEffectiveShrink end)
    e.ikChain = try(function() return ik.bIsEffectiveChain end)
    if type(e.ikShrink) ~= "boolean" or type(e.ikChain) ~= "boolean" then log("memory intro: the host's foot IK helper state unreadable -> left alone"); return end
    local ok, err = pcall(function() d:SetAllIkHelperEffective(q, false, false) end)
    e.ikOff = ok
    log(string.format("memory intro: the host's %s foot IK helper %s (shrink %s, chain %s) -> off for the intro (%s)", name(q), name(ik),
        tostring(e.ikShrink), tostring(e.ikChain), ok and "ok" or tostring(err):sub(1, 80)))
end
function introIkBack(e)
    if not e.ikOff then return end
    e.ikOff = nil
    local d = StaticFindObject("/Script/Extensions.Default__IkHelperComponent")
    local ok, err = pcall(function() d:SetAllIkHelperEffective(e.q, e.ikShrink, e.ikChain) end)
    local bt = try(function() return e.q.BaseTranslationOffset end)
    log(string.format("memory intro: the host's foot IK helper back on (shrink %s, chain %s) %s; base z %s", tostring(e.ikShrink), tostring(e.ikChain),
        ok and "ok" or tostring(err):sub(1, 80), bt and string.format("%.1f", bt.Z) or "?"))
end
function quatToRot(q)
    local x, y, z, w = q.X, q.Y, q.Z, q.W
    if not (x and y and z and w) then return nil end
    local sp = 2 * (w * y - z * x)
    local pitch = (math.abs(sp) >= 1) and (sp > 0 and 90 or -90) or math.deg(math.asin(sp))
    local yaw = math.deg(math.atan(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)))
    local roll = math.deg(math.atan(2 * (w * x + y * z), 1 - 2 * (x * x + y * y)))
    return { Pitch = pitch, Yaw = yaw, Roll = roll }
end
-- after the intro: the base back, checked again at +1 s and +3 s (the network smoothing places the mesh from the base every frame)
introBaseCheck = {}
function introBaseRestore(e, why)
    local okc = pcall(function() e.q:CacheInitialMeshOffset(e.rel, e.relRot) end)
    local okl = pcall(function() e.q.Mesh:K2_SetRelativeLocation(e.rel, false, {}, true) end)
    local bt = try(function() return e.q.BaseTranslationOffset end)
    local rl = try(function() return e.q.Mesh.RelativeLocation end)
    log(string.format("memory intro: %s's mesh base %s: wanted z %.1f yaw %.1f -> base z %s, mesh z %s (calls %s/%s)", name(e.q), why, e.rel.Z, e.relRot.Yaw,
        bt and string.format("%.1f", bt.Z) or "?", rl and string.format("%.1f", rl.Z) or "?", okc and "ok" or "ERROR", okl and "ok" or "ERROR"))
    return bt and math.abs(bt.Z - e.rel.Z) < 1
end
function introBaseCheckTick()
    local now = os.clock()
    for k, c in pairs(introBaseCheck) do
        if not valid(c.e.q) then introBaseCheck[k] = nil
        elseif now >= c.next then
            local bt = try(function() return c.e.q.BaseTranslationOffset end)
            local rl = try(function() return c.e.q.Mesh.RelativeLocation end)
            local up = (bt and bt.Z > c.e.rel.Z + 5) or (rl and rl.Z > c.e.rel.Z + 40)
            if up then introBaseRestore(c.e, "still lifted at +" .. c.step .. " s -> set back again")
            else log(string.format("memory intro: %s's mesh base at +%d s: base z %s, mesh z %s (wanted %.1f) ok", name(c.e.q), c.step,
                bt and string.format("%.1f", bt.Z) or "?", rl and string.format("%.1f", rl.Z) or "?", c.e.rel.Z)) end
            if c.step == 0 then c.step, c.next = 1, now + 1
            elseif c.step == 1 then c.step, c.next = 3, now + 2
            else introBaseCheck[k] = nil end
        end
    end
end
function introOtherEnd()
    local n = 0
    for k, e in pairs(introOtherDone) do
        if valid(e.q) then
            -- (11-29 20:35, float rec: after "set back" the base was +1.5..+2.0 again within 0.2 s, the lifted height: the game copies
            -- the mesh's relative height into the base every frame (0x14046E8F0), and the anim blueprint, set back BEFORE our restore,
            -- started from the lifted mesh) base and mesh first, then the animation; checked again at +0/+1/+3 s as before
            if e.rel then introBaseRestore(e, "set back after the intro (before its animation)") end
            pcall(function() e.q.Mesh:Stop() end)
            pcall(function() e.q.Mesh:SetAnimationMode(e.mode or 0) end)
            if e.rel then
                introBaseRestore(e, "set back after the intro (after its animation)")
                introBaseCheck[k] = { e = e, step = 0, next = os.clock() + 0.1 }
            end
            pcall(introIkBack, e)
            n = n + 1
        end
        introOtherDone[k] = nil
    end
    if n > 0 then log("memory intro: the other player's character has its own animation again (" .. n .. ")") end
end
function introGender(q)
    local an = valid(q) and try(function() return name(q.Mesh:GetAnimInstance()) end) or ""
    if an:find("Female", 1, true) then return "F" elseif an:find("Male", 1, true) then return "M" end
    return "?"
end
function introOthers()
    local out = {}
    local mine = try(function() return localPC().Pawn:GetAddress() end)
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) and try(function() return q:GetAddress() end) ~= mine then out[#out + 1] = q end
    end
    return out
end
-- (11-29 15:25) float recorder, story_scene_share=1 (test copies): for 45 s from the memory intro, the host's character as each PC
-- has it (host: its own, guest: his copy of it): capsule height, facing, movement mode, the floor piece it stands on (name, height),
-- the character's base mesh offset and the mesh's offset / facing / height, logged on change (heights in steps of 5, angles of 5)
floatRecAt, floatRecLast, floatRecList, floatRecListAt = nil, {}, {}, -100
function floatRecArm() if iniHas("float_rec=1") then floatRecAt, floatRecLast, floatRecListAt = os.clock(), {}, -100; log("float rec: recording 45 s") end end
function floatRecTick()
    if not floatRecAt then return end
    local now = os.clock()
    if now - floatRecAt > 45 then floatRecAt = nil; log("float rec: over"); return end
    local host = grRoleNow() == 3
    if now - floatRecListAt > 2 then
        floatRecListAt = now
        floatRecList = {}
        local ma = try(function() return localPC().Pawn:GetAddress() end)
        for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(q) and not name(q):find("Default__", 1, true) then
                local isMine = try(function() return q:GetAddress() end) == ma
                if (host and isMine) or (not host and not isMine) then floatRecList[#floatRecList + 1] = q end
            end
        end
    end
    local function r5(x) return x and math.floor(x / 5 + 0.5) * 5 or nil end
    for _, q in ipairs(floatRecList) do
        if valid(q) then
            local l = try(function() return q:K2_GetActorLocation() end)
            local rt = try(function() return q:K2_GetActorRotation() end)
            local mode = try(function() return q.CharacterMovement.MovementMode end)
            local b = try(function() return q:GetMovementBase() end)
            local bl = valid(b) and try(function() return b:K2_GetComponentLocation() end) or nil
            local bn = valid(b) and (name(b) .. "@" .. tostring(try(function() return name(b:GetOwner()) end))) or "none"
            local m = try(function() return q.Mesh end)
            local rl = valid(m) and try(function() return m.RelativeLocation end) or nil
            local rr = valid(m) and try(function() return m.RelativeRotation end) or nil
            local wl = valid(m) and try(function() return m:K2_GetComponentLocation() end) or nil
            local bo = try(function() return q.BaseTranslationOffset end)
            local line = string.format("cap z %s yaw %s mode %s | floor %s z %s | base off %s | mesh rel z %s yaw %s, world z %s",
                tostring(r5(l and l.Z)), tostring(r5(rt and rt.Yaw)), tostring(mode), bn, tostring(r5(bl and bl.Z)), bo and string.format("%.1f", bo.Z) or "nil",
                tostring(r5(rl and rl.Z)), tostring(r5(rr and rr.Yaw)), tostring(r5(wl and wl.Z)))
            local k = name(q)
            if floatRecLast[k] ~= line then
                floatRecLast[k] = line
                log(string.format("float rec +%.1f s: %s %s %s", now - floatRecAt, host and "our" or "the host's", k, line))
            end
        end
    end
end
-- (11-29 22:12, owner: "the memory segment was just like before (he was stuck on the floor and guest could still move)") 22:09:54.75 the
-- host's intro message came before his memory level had loaded its intro (his "preparing (memory)" 0.8 s later): it was looked for once,
-- "not found here", and never again. Now the message waits up to 10 s for the intro to load; once it is there, ours starts at the host's
-- position plus the time that has passed (the host's mesh values that came meanwhile are kept).
introPending = nil
function introPendingTick()
    local p = introPending
    if not p then return end
    local age = os.clock() - p.at
    local got
    for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do if valid(a) and name(a) == p.n then got = a; break end end
    local sp = valid(got) and try(function() return got.SequencePlayer end) or nil
    if valid(sp) then
        introPending = nil
        log(string.format("memory intro: the host's intro %s is loaded here now (%.1f s after its message) -> ours starts at %.2f s", p.n, age, p.pos + age))
        pcall(introGuestStart, p.n, p.pos + age, p.bind, true)
    elseif age > 10 then
        introPending = nil
        log("memory intro: the host's intro " .. p.n .. " did not load here within 10 s -> no intro on our side")
    end
end
function introGuestStart(n, pos, bind, retry)
    if not retry then introHostMesh, introMeshLines = nil, 0 end
    pcall(floatRecArm)
    local got
    for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do if valid(a) and name(a) == n then got = a; break end end
    local sp = valid(got) and try(function() return got.SequencePlayer end) or nil
    if not valid(sp) then
        if not retry then introPending = { n = n, pos = pos or 0, bind = bind, at = os.clock() } end
        log("memory intro: the host's intro " .. n .. " -> not loaded here yet" .. (retry and "" or " -> waiting for it (10 s at most)"))
        return
    end
    local ok, e = pcall(function() sp:Play() end)
    local ok2 = pcall(function() sp:SetPlaybackPosition((pos or 0) + 0.15) end)
    local hidden = {}
    if not iniHas("memory_intro_together=1") then
        for _, q in ipairs(introOthers()) do
            if pcall(function() q:SetActorHiddenInGame(true) end) then hidden[#hidden + 1] = q end
        end
    end
    local placeStr
    bind, placeStr = (bind or ""):match("^([^|]*)|?(.*)$")
    local A, B, C, D, sid, spc = (bind or ""):match("^(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)$")
    local px, py, pz, pyaw = (placeStr or ""):match("^(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+)$")
    giIntro = { a = got, sp = sp, at = os.clock(), hidden = hidden, n = n,
        hostSpot = px and { l = { X = tonumber(px), Y = tonumber(py), Z = tonumber(pz) }, r = { Pitch = 0, Yaw = tonumber(pyaw), Roll = 0 } } or nil,
        bind = A and { SequenceID = tonumber(sid), Space = tonumber(spc), Guid = { A = tonumber(A), B = tonumber(B), C = tonumber(C), D = tonumber(D) } } or nil }
    local slots = {}
    pcall(function() slots = introSlots(sp) end)
    pcall(introLogSlots, "our copy's", slots)
    local myG, hostG = introGender(try(function() return localPC().Pawn end)), "?"
    for _, q in ipairs(introOthers()) do local hg = introGender(q); if hg ~= "?" then hostG = hg end end
    if giIntro.bind and myG ~= "?" and hostG ~= "?" and myG ~= hostG then
        local hb, pick = giIntro.bind.Guid, nil
        for _, o in ipairs(slots) do
            local same = o.A == hb.A and o.B == hb.B and o.C == hb.C and o.D == hb.D
            if o.top and not same and (o.cls:find("Player", 1, true) or o.cls:find("Character", 1, true) or o.name:find("Player", 1, true) or o.name:find("PC", 1, true)) then
                pick = o; break
            end
        end
        if pick then
            giIntro.bind = { SequenceID = giIntro.bind.SequenceID, Space = giIntro.bind.Space, Guid = { A = pick.A, B = pick.B, C = pick.C, D = pick.D } }
            log("memory intro: our character is " .. myG .. ", the host's " .. hostG .. " -> we take the slot " .. pick.name .. " (" .. pick.cls .. ")")
        else
            log("memory intro: our character is " .. myG .. ", the host's " .. hostG .. " -> no other player slot found, the host's slot stays")
        end
    else
        log("memory intro: our character is " .. myG .. ", the host's " .. hostG .. " -> the host's slot")
    end
    log(string.format("memory intro: the host's intro %s -> ours plays from %.2f s (Play %s, position %s, length %.1f), %d other character(s) hidden here, binding %s",
        n, (pos or 0) + 0.15, ok and "ok" or tostring(e):sub(1, 80), ok2 and "ok" or "failed", try(function() return sp:GetLength() end) or -1, #hidden,
        A and bind or "none"))
    pcall(introGuestTick)
end
function introGuestTick()
    local g = giIntro
    if not g then return end
    local playing = valid(g.sp) and try(function() return g.sp:IsPlaying() end)
    if playing and os.clock() - g.at < 60 then
        -- (step 2) the host's character stays hidden here (its hidden flag comes from the host's PC and is set back there);
        -- with memory_intro_together it is shown and plays the intro's animation instead
        if iniHas("memory_intro_together=1") then pcall(introOtherTick, g) end
        for _, q in ipairs(iniHas("memory_intro_together=1") and {} or introOthers()) do
            if not try(function() return q.bHidden end) then
                pcall(function() q:SetActorHiddenInGame(true) end)
                local known = false
                for _, h in ipairs(g.hidden) do if h == q then known = true end end
                if not known then g.hidden[#g.hidden + 1] = q end
            end
        end
        -- (step 2) our own character in the lead role: once it is our new one next to the host's (his move comes during the intro),
        -- and again whenever it is replaced
        local me = try(function() return localPC().Pawn end)
        local ma = valid(me) and name(me):find("BP_Player_C", 1, true) and try(function() return me:GetAddress() end) or nil
        -- (11-29 08:53 solo round: alone, his game binds his female character to the same slot and the animation plays; in co-op the
        -- game turns his new character's tick off at the memory start and memoryFloatFix, which turned it on again, waits during the
        -- intro since round 4: no tick, no pose) our lead character and its mesh tick; its movement stays off
        if valid(g.boundObj) and ma == g.boundTo then
            if try(function() return g.boundObj:IsActorTickEnabled() end) == false then
                local ta = pcall(function() g.boundObj:SetActorTickEnabled(true) end)
                local tm = pcall(function() g.boundObj.Mesh:SetComponentTickEnabled(true) end)
                g.ticked = (g.ticked or 0) + 1
                if g.ticked <= 5 then log("memory intro: our lead character's tick was off -> on (actor " .. tostring(ta) .. ", mesh " .. tostring(tm) .. ")") end
            elseif try(function() return g.boundObj.Mesh:IsComponentTickEnabled() end) == false then
                pcall(function() g.boundObj.Mesh:SetComponentTickEnabled(true) end)
                g.ticked = (g.ticked or 0) + 1
                if g.ticked <= 5 then log("memory intro: our lead character's mesh tick was off -> on") end
            end
        end
        if g.partsAt and os.clock() - g.partsAt > 1.5 and valid(g.boundObj) then
            g.partsAt = nil
            pcall(introMeshes, "our lead", g.boundObj)
        end
        -- (11-29 09:01 round 7: mesh ticking, on the intro's AnimSequencerInstance, still no motion) our character is an autonomous proxy:
        -- its mesh's pose is ticked only by the character movement's moves (bOnlyAllowAutonomousTickPose), and the movement is off during
        -- the intro, so the pose never advanced; on the host and in the solo round the character is the authority and its mesh ticks the
        -- pose itself. The mesh ticks its own pose while the intro plays; the flag comes back afterwards
        if valid(g.boundObj) and ma == g.boundTo then
            local mesh = try(function() return g.boundObj.Mesh end)
            if valid(mesh) and try(function() return mesh.bOnlyAllowAutonomousTickPose end) == true then
                if g.autoPose == nil then g.autoPose = true end
                local okp = pcall(function() mesh.bOnlyAllowAutonomousTickPose = false end)
                g.posed = (g.posed or 0) + 1
                if g.posed <= 5 then log("memory intro: our lead character's mesh ticks its own pose now (was only by its movement) " .. tostring(okp)) end
            end
        end
        -- (round 3) the host's restore hold (flying) and its release (walking) switch our movement during the intro: off again at once
        if valid(g.boundObj) and ma == g.boundTo then
            local mm = try(function() return g.boundObj.CharacterMovement.MovementMode end)
            if mm and mm ~= 0 then
                pcall(function() g.boundObj.CharacterMovement:DisableMovement() end)
                pcall(function() g.boundObj:SetActorEnableCollision(false) end)
                g.reheld = (g.reheld or 0) + 1
                if g.reheld <= 5 then log("memory intro: our lead character's movement was switched to " .. tostring(mm) .. " -> off again") end
            end
        end
        -- (11-29 08:39 round 5) his mesh was on the intro's AnimSequencerInstance (mode 2, as the host's in its intro) for 0.4 s, then his
        -- new character's appearance setup gave it its own animation blueprint again (ABP_PlayerFemale, mode 0) and the intro's animation
        -- went back to an unseen montage: whenever that happens the mesh is handed to the intro again (binding off for one tick, then on,
        -- so the sequence sets the mesh up fresh), 6 times at most
        if g.rebindAt then
            if os.clock() - g.rebindAt >= 0.15 then
                g.rebindAt = nil
                pcall(function() g.sp:Pause() end)
                local okr = pcall(function() g.a:SetBinding(g.bind, { g.boundObj }, false) end)
                pcall(function() g.sp:Play() end)
                log("memory intro: our lead character is bound again (" .. tostring(okr) .. ", paused and played on)")
                g.partsAt = os.clock()
            end
            return
        end
        if g.direct and ma and ma == g.boundTo and valid(g.boundObj) and g.spot then
            local ml = try(function() return g.boundObj:K2_GetActorLocation() end)
            if ml and ((ml.X - g.spot.l.X) ^ 2 + (ml.Y - g.spot.l.Y) ^ 2 + (ml.Z - g.spot.l.Z) ^ 2) > 50 * 50 then introPlace(g, g.boundObj, "kept") end
        end
        if g.direct and ma and ma == g.boundTo and valid(g.boundObj) then
            local m = try(function() return g.boundObj.Mesh end)
            local am = valid(m) and try(function() return m.AnimationMode end)
            local playing2 = valid(m) and try(function() return m:IsPlaying() end)
            if (am ~= 1 or playing2 == false) and (g.redo or 0) < 8 and os.clock() - (g.boundAt or 0) > 0.3 then
                g.redo = (g.redo or 0) + 1
                introDirectApply(g, g.boundObj, "again after mode " .. tostring(am) .. ", playing " .. tostring(playing2) .. " (" .. g.redo .. ")")
            elseif valid(m) then
                local want, have = introDirectPos(g), try(function() return m:GetPosition() end)
                if have and math.abs(have - want) > 0.2 then pcall(function() m:SetPosition(want, false) end) end
            end
        end
        if not g.direct and g.bind and ma and ma == g.boundTo and valid(g.boundObj) and (g.redo or 0) < 6 then
            local am = try(function() return g.boundObj.Mesh.AnimationMode end)
            if am ~= nil and am ~= 2 and os.clock() - (g.boundAt or 0) > 0.3 then
                g.redo = (g.redo or 0) + 1
                pcall(function() g.boundObj.Mesh:SetAnimationMode(1) end)
                pcall(function() g.a:SetBinding(g.bind, {}, false) end)
                g.rebindAt = os.clock()
                log("memory intro: our lead character's animation went back to its blueprint (mode " .. tostring(am) .. ", " ..
                    tostring(try(function() return name(g.boundObj.Mesh:GetAnimInstance()) end)) .. ") -> handed to the intro again (" .. g.redo .. ")")
                return
            end
        end
        if g.bind and ma and ma ~= g.boundTo then
            local ml = try(function() return me:K2_GetActorLocation() end)
            local near = false
            for _, q in ipairs(introOthers()) do
                local ql = try(function() return q:K2_GetActorLocation() end)
                if ml and ql and (ml.X - ql.X) ^ 2 + (ml.Y - ql.Y) ^ 2 < 5000 * 5000 then near = true end
            end
            if near or iniHas("memory_intro_direct=1") then
                -- (11-28 22:32 round 2: bound, the sequence's animation ran, but his height flipped between z 60 and 106: the sequence put
                -- him at the floor, his own movement and collision pushed him up; the host's character is held still in its intro) his
                -- movement and collision are off while he has the lead role, back on when the intro ends
                if valid(g.boundObj) then
                    pcall(function() g.boundObj:SetActorEnableCollision(true) end)
                    pcall(function() g.boundObj.CharacterMovement:SetMovementMode(1, 0) end)
                    pcall(function() g.boundObj.Mesh:SetAnimationMode(g.meshMode or 0) end)
                end
                -- (11-29 08:30 round 4: still, but no animation; his mesh played the sequence's animation as a montage in his animation
                -- blueprint's slot, the host's showed no montage in its intro) his mesh leaves its blueprint while he has the lead role
                -- (EAnimationMode: 0 blueprint, 1 single node), so the sequence animates it directly; the blueprint comes back after
                g.meshMode = try(function() return me.Mesh.AnimationMode end)
                local okm = iniHas("memory_intro_singlenode=0") or pcall(function() me.Mesh:SetAnimationMode(1) end)
                log("memory intro: our mesh was in animation mode " .. tostring(g.meshMode) .. " -> single node " .. tostring(okm))
                pcall(function() me.CharacterMovement:DisableMovement() end)
                pcall(function() me:SetActorEnableCollision(false) end)
                pcall(function() me:SetActorTickEnabled(true) end)
                pcall(function() me.Mesh:SetComponentTickEnabled(true) end)
                g.boundObj = me
                local okb, eb = true, nil
                if iniHas("memory_intro_direct=1") then
                    -- our character goes where the host's stands in the intro (it is hidden here), then plays the animation itself
                    local host = introOthers()[1]
                    local hl = valid(host) and try(function() return host:K2_GetActorLocation() end) or nil
                    local hr = valid(host) and try(function() return host:K2_GetActorRotation() end) or nil
                    g.spot = hl and hr and { l = { X = hl.X, Y = hl.Y, Z = hl.Z }, r = { Pitch = hr.Pitch, Yaw = hr.Yaw, Roll = hr.Roll } } or nil
                    -- (round 13) with the host placing us too, we take its exact place (the host's character here was still at its height
                    -- before the intro, 108 instead of 0)
                    if iniHas("memory_intro_hostplace=1") and g.hostSpot then g.spot = g.hostSpot end
                    -- (round 14) early mode: the host's move puts us next to it before the screens lift; no place of our own
                    if iniHas("memory_intro_early=1") then g.spot = nil end
                    if g.spot then introPlace(g, me, "start") else log("memory intro: our character stays where the game put it (" .. miLoc(try(function() return me:K2_GetActorLocation() end)) .. ")") end
                    g.direct = true
                    okb = introDirectApply(g, me, "start")
                else
                    -- (round 8) in the solo round the level script binds before Play: pause, bind, play on
                    pcall(function() g.sp:Pause() end)
                    okb, eb = pcall(function() g.a:SetBinding(g.bind, { me }, false) end)
                    pcall(function() g.sp:Play() end)
                end
                g.boundTo, g.boundAt = ma, os.clock()
                g.partsAt = os.clock()
                log(string.format("memory intro: our %s takes the lead role in our intro (SetBinding %s, %.1f s in)", name(me),
                    okb and "ok" or ("ERROR " .. tostring(eb):sub(1, 100)), try(function() return g.sp:GetPlaybackPosition() end) or -1))
            end
        end
        return
    end
    for _, q in ipairs(g.hidden) do if valid(q) then pcall(function() q:SetActorHiddenInGame(false) end) end end
    pcall(introOtherEnd)
    if valid(g.boundObj) then
        if g.direct then pcall(function() g.boundObj.Mesh:Stop() end) end
        pcall(function() g.boundObj:SetActorEnableCollision(true) end)
        pcall(function() g.boundObj.CharacterMovement:SetMovementMode(1, 0) end)
        pcall(function() g.boundObj.Mesh:SetAnimationMode(g.meshMode or 0) end)
        if g.autoPose ~= nil then pcall(function() g.boundObj.Mesh.bOnlyAllowAutonomousTickPose = g.autoPose end) end
    end
    log(string.format("memory intro: ours %s %s after %.1f s -> %d character(s) shown again%s", g.n, playing and "still plays (60 s)" or "is over", os.clock() - g.at, #g.hidden,
        valid(g.boundObj) and (", our " .. name(g.boundObj) .. " walks again") or ""))
    giIntro = nil
end
-- (11-29 11:30, owner: "'sending a distress signal' is a string in the game ... i don't see why you can't make the message appear from
-- there") study, hud_trace=1: the multiplayer indicator (WDT_NetworkIndicator > WDT_MultiplayIndicator: MultiplayIcon, NetworkStateText,
-- WDT_CommonNetworkWaiting): its text and visibility, logged on change once a second
hudLast, hudAt = nil, 0
function hudTraceTick()
    if not iniHas("hud_trace=1") or os.clock() - hudAt < 1 then return end
    hudAt = os.clock()
    local parts = {}
    for _, w in ipairs(FindAllOf("WDT_MultiplayIndicator_C") or {}) do
        if valid(w) and not name(w):find("Default__", 1, true) then
            local tb = try(function() return w.NetworkStateText end)
            local txt = valid(tb) and try(function() return tb:GetText():ToString() end) or "?"
            parts[#parts + 1] = string.format("%s vis %s shown %s | text '%s' vis %s", name(w), tostring(try(function() return w:GetVisibility() end)),
                tostring(try(function() return w:IsVisible() end)), tostring(txt), tostring(valid(tb) and try(function() return tb:GetVisibility() end)))
        end
    end
    local line = table.concat(parts, " || ")
    if line ~= hudLast then hudLast = line; log("hud: " .. (line ~= "" and line or "no multiplayer indicator")) end
end
-- (11-29 14:50, owner agreed on the stopgap "cutscenes shared, conversations personal"; long-term goal: each player's own Home Base story)
-- A story scene started by a conversation runs only on the PC that started it (hb6: the host's Louis press -> ExecuteFlowDiagram(e02175)
-- 14:12:30.552, never on the guest; his own open conversation then left him without control). story_scene_share=1:
-- host: every story scene its game starts (CoopNative.flowexec from ScenarioManager:ExecuteFlowDiagram, class BP_ScenarioFlowDiagram_e<n>)
--       goes to the guests as "CoopFlow:<package>.<class>".
-- guest: waits 1.2 s; if his game started the same scene itself (the level's scenes start on both PCs within ~0.1 s), one is running, he
--       is loading or the message is older than 8 s -> nothing. Otherwise his open conversation or menu is closed the way the game does it
--       before a scene (ScenarioManager:ForceQuitScenario, then ClearAllTemporaryInputMask) and his game starts the same scene with the
--       game's own call (ScenarioManager:ExecuteFlowDiagram); the cutscene sync takes it from there.
-- Conversations stay personal; when the host's story moves on outside a scene, the guest's indicator line says so ("The host continued
-- the story"), at most once a minute.
flowQueue, flowOwn, flowLastAt, flowAt = {}, {}, -1000, 0
-- (11-29 15:10, hb7: the shared e02175 left the guest on its loading screen: he started preparing after the host had finished, and the
-- game's handshake never counted his models as ready) host: while CoopNative.flowhold exists our cutscene preparation does not finish
-- (CoopNative); written when we share a scene, removed on the guest's "preparing" report or after 12 s.
-- guest: if his copy has not played when the host skips, or 25 s after it started, his copy is ended the way the game ends a scene
-- (DeleteFlowDiagram, DestoryLargePoly, ForceQuitScenario, ClearAllTemporaryInputMask) and his screen comes back.
flowHoldAt, flowShared, flowSkipAt = nil, nil, nil
-- (11-29 15:25, owner chose "host is pulled in") a story scene the GUEST's own conversation starts (hb8: his Louis press -> his
-- e02175, stuck on his loading screen until the host started it too) goes to the host; the host starts the same scene the same way
-- the guest starts the host's (1.2 s, unless its own game started it, one runs or it loads; its open conversation or menu closed first),
-- and shares its start back as usual (his game sees its own copy and does nothing more).
-- (11-29 21:40) channel: the first one (ServerSetSyncedSymbols {"CoopFlowGuest", path}) crashed the host at 15:28 (the game's own
-- server side of that call took our marker); now the path goes as a string over the numbers channel (fsStrSend, kinds 40-42), and
-- only for a scene that starts within 4 s of his own press on a story character (CoopNative.flowexec "t<ms>"), never a level scene.
flowHostQueue, flowOursAt, flowHostSeenAt = {}, {}, {}
os.remove(WIN64 .. "\\plugins\\CoopNative.flowhold")
function flowHoldSet(on)
    local fp = WIN64 .. "\\plugins\\CoopNative.flowhold"
    if on then
        local f = io.open(fp, "w")
        if f then f:write("1"); f:close() end
        flowHoldAt = os.clock()
    else
        os.remove(fp)
        flowHoldAt = nil
    end
end
function flowHoldTick(now)
    if not flowHoldAt then return end
    local g = arrGuest
    if g and g.at >= flowHoldAt and (g.s or 0) >= 1 then
        log(string.format("story scene: the guest's copy prepares (%.1f s) -> our preparation goes on", now - flowHoldAt))
        flowHoldSet(false)
    elseif now - flowHoldAt > 12 then
        log("story scene: no report from the guest's copy in 12 s -> our preparation goes on")
        flowHoldSet(false)
    end
end
function flowGuestEnd(why)
    local sh = flowShared
    sh.done = true
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    local del = 0
    for _, o in ipairs(FindAllOf(sh.cls) or {}) do
        -- only our own copy (role 3); the host's replicated one is not ours to delete
        if valid(o) and not name(o):find("Default__", 1, true) and try(function() return o.Role end) == 3
           and pcall(function() sm:DeleteFlowDiagram(pc, o) end) then del = del + 1 end
    end
    -- (11-30 23:30:15, Ridge: the stale e06900_Suc copy was ended with DestoryLargePoly + ForceQuitScenario + screen lift while the
    -- e07000 cutscene played) when another scene of ours runs, only our stale copy is deleted
    local other = flowOtherLocalRunning(sh.cls)
    if other then
        log(string.format("story scene: our copy of %s did not play (%s) -> %d flow(s) deleted; %s runs here, so its cutscene and screen are left alone", sh.cls, why, del, other))
        return
    end
    local okd = pcall(function() sm:DestoryLargePoly(pc) end)
    local okq = valid(pawn) and pcall(function() sm:ForceQuitScenario(pawn, 0) end)
    if valid(pc) then pcall(function() pc:ClearAllTemporaryInputMask() end) end
    local ctx = valid(pawn) and try(function() return pawn:GetAddress() end) or (valid(pc) and try(function() return pc:GetAddress() end))
    local lifted = ctx and tpfadeSendG and tpfadeSendG(ctx, false)
    log(string.format("story scene: our copy of %s did not play (%s) -> ended: %d flow(s) deleted, large poly %s, quit %s, screen lift %s", sh.cls, why, del,
        tostring(okd), tostring(okq), tostring(lifted)))
end
function flowGuestNetTick(now)
    local sh = flowShared
    if not sh or sh.done then return end
    local st = arrRead()
    if st == 1 or st == 2 then sh.prep = true end
    if sh.prep and st == 0 then
        sh.done = true
        log(string.format("story scene: our copy of %s plays (%.1f s after its start)", sh.cls, now - sh.at))
        return
    end
    if flowSkipAt and flowSkipAt > sh.at then pcall(flowGuestEnd, "the host skipped")
    elseif now - sh.at > 25 then pcall(flowGuestEnd, "25 s after its start") end
end
flowPosLast, flowPosAt, flowLineAt = nil, 0, -1000
-- (11-29 21:40) guest -> host strings over the numbers channel (fsToHost = Server_AddExp, numbers only): kind 40 head (type * 65536 +
-- length), kind 41 piece (place * 65536 + 2 bytes), kind 42 tail (checksum). Every piece carries its place, so a lost, doubled or
-- reordered message cannot spoil a string: the host puts it together only when every piece is there and the checksum matches, and
-- drops it otherwise (a new head after 6 s starts over). Each string goes twice, 24 messages per tick (200 ms).
-- Types: 1 = a story scene path under /Game/Cinematics/Scenario/ without its ".<name>_C" end (both put back by the host), 2 = a full path.
FS_STR_SCEN = "/Game/Cinematics/Scenario/"
fsStrOut, fsStrIn = {}, nil
function fsStrChecksum(str) local c = 0; for i = 1, #str do c = (c * 31 + str:byte(i)) % 16777213 end; return c end
function fsStrSend(typ, str)
    if #str == 0 or #str > 510 then return 0 end
    local msgs = { { 40, typ * 65536 + #str } }
    for i = 1, #str, 2 do msgs[#msgs + 1] = { 41, ((i - 1) // 2) * 65536 + str:byte(i) * 256 + (str:byte(i + 1) or 0) } end
    msgs[#msgs + 1] = { 42, fsStrChecksum(str) }
    for _ = 1, 2 do for _, m in ipairs(msgs) do fsStrOut[#fsStrOut + 1] = m end end
    return #msgs
end
function fsStrSendPath(path)
    local pkg, obj = path:match("^(.-)%.([^%.]+)$")
    local last = pkg and pkg:match("([^/]+)$")
    if pkg and pkg:sub(1, #FS_STR_SCEN) == FS_STR_SCEN and obj == last .. "_C" then return fsStrSend(1, pkg:sub(#FS_STR_SCEN + 1)) end
    return fsStrSend(2, path)
end
function fsStrOutTick()
    local n = 0
    while #fsStrOut > 0 and n < 24 do
        local m = table.remove(fsStrOut, 1)
        pcall(fsToHost, m[1], m[2]); n = n + 1
    end
end
function fsStrInMsg(kind, data)
    local now = os.clock()
    if kind == 40 then
        local typ, len = data // 65536, data % 65536
        fsStrIns = fsStrIns or {}
        local e = fsStrIns[ptFrom or "?"]
        if e and e.typ == typ and e.len == len and now - e.at < 6 then return end   -- the second copy of the same string
        fsStrIn = { typ = typ, len = len, parts = {}, at = now }
        fsStrIns[ptFrom or "?"] = fsStrIn
        return
    end
    local e = (fsStrIns or {})[ptFrom or "?"] or fsStrIn
    if not e or e.done then return end
    if kind == 41 then
        local b = data % 65536
        e.parts[data // 65536] = string.char(b // 256) .. (b % 256 > 0 and string.char(b % 256) or "")
    elseif kind == 42 then e.sum = data end
    if not e.sum then return end
    local t = {}
    for i = 0, (e.len + 1) // 2 - 1 do
        if not e.parts[i] then return end
        t[#t + 1] = e.parts[i]
    end
    local str = table.concat(t):sub(1, e.len)
    if fsStrChecksum(str) ~= e.sum then log("string from the guest: checksum differs -> waiting for its second copy"); e.parts, e.sum = {}, nil; return end
    e.done = true
    pcall(fsStrReceived, e.typ, str)
end
function fsStrReceived(typ, str)
    local path = str
    if typ == 1 then
        local last = str:match("([^/]+)$") or str
        path = FS_STR_SCEN .. str .. "." .. last .. "_C"
    end
    if typ == 3 then gmTripWant = str; log("guest memory: the guest restored a vestige, its memory " .. str .. " -> our trip next"); return end
    if typ == 1 or typ == 2 then
        if not iniHas("story_scene_share_guest=1") then log("story scene: the guest sent " .. path .. " (story_scene_share_guest off here)"); return end
        flowHostQueue[#flowHostQueue + 1] = { path = path, at = os.clock() }
        log("story scene: the guest's conversation started " .. (path:match("%.([^%.]+)$") or path) .. " (numbers channel)")
    end
end
function flowReadOwn()
    local fp = WIN64 .. "\\plugins\\CoopNative.flowexec"
    local f = io.open(fp, "r")
    if not f then return {} end
    local txt = f:read("*a") or ""
    f:close(); os.remove(fp)
    local out = {}
    for line in txt:gmatch("[^\r\n]+") do
        local r, tk, path = line:match("^%d+ (%d+) t(%-?%d+) (.+)$")
        if not path then r, path = line:match("^%d+ (%d+) (.+)$") end
        if path then out[#out + 1] = { ok = r == "1", path = path, cls = path:match("%.([^%.]+)$") or path, talk = tonumber(tk) } end
    end
    return out
end
function flowShareTick()
    if not iniHas("story_scene_share=1") then return end
    local now = os.clock()
    if now - flowAt < 0.2 then return end
    flowAt = now
    if #fsStrOut > 0 then pcall(fsStrOutTick) end
    local own = flowReadOwn()
    local host = grRoleNow() == 3
    for _, e in ipairs(own) do
        flowOwn[e.cls], flowLastAt = now, now
        if host and e.ok and e.cls:find("^BP_ScenarioFlowDiagram_e%d") and iniHas("story_scene_gate=warn") and e.talk and e.talk >= 0 and e.talk <= 4000
            and sgGuestHoldN > 0 and now - sgGuestHoldAt < 20 then
            log("story gate: our conversation started " .. e.cls .. " while the guest has " .. sgGuestHoldN .. " conversation(s) still to hear (warn)")
            pcall(hudNotice, "Your partner hasn't caught up to this point yet", 6)
        end
        if host and e.ok and e.cls:find("^BP_ScenarioFlowDiagram_e%d") then
            pcall(fsToGuests, "CoopFlow:" .. e.path)
            if #(fsGuests() or {}) > 0 then flowHoldSet(true) end
            if rsModeHost or (rsFollowAt and now - rsFollowAt < 90) then rsFlowHost = { cls = e.cls, at = now }; pcall(rsPoseStart, "our scene after the memory") end
            log("story scene: our game started " .. e.cls .. " -> shared with the guests" .. (flowHoldAt and " (our preparation waits for their copy)" or ""))
        elseif not host then
            log("story scene: our game started " .. e.cls .. " itself (" .. (e.ok and "ok" or "refused") .. ")")
            local fromShare = (flowOursAt[e.cls] and now - flowOursAt[e.cls] < 5) or (flowHostSeenAt[e.cls] and now - flowHostSeenAt[e.cls] < 5)
            if iniHas("story_scene_share_guest=1") and e.ok and e.cls:find("^BP_ScenarioFlowDiagram_e%d") and not fromShare and not coopLoading then
                if e.talk and e.talk >= 0 and e.talk <= 4000 then
                    local n = fsStrSendPath(e.path)
                    flowShared = { cls = e.cls, at = now, prep = false, done = false }
                    log(string.format("story scene: %s started by our own conversation (our press %.1f s before) -> sent to the host (%d messages, twice)", e.cls, e.talk / 1000, n))
                else
                    log("story scene: " .. e.cls .. " not started by our own conversation (" .. (e.talk and e.talk >= 0 and string.format("last press %.1f s before", e.talk / 1000) or "no press") .. ") -> not sent")
                end
            end
        end
    end
    if host then
        pcall(flowHoldTick, now)
        local keepH = {}
        for _, q in ipairs(flowHostQueue) do
            local cls = q.path:match("%.([^%.]+)$") or q.path
            local age = now - q.at
            if flowOwn[cls] and math.abs(flowOwn[cls] - q.at) < 4 then
                log("story scene: the guest's " .. cls .. " -> our game started it itself, nothing to do")
            elseif age < 1.2 then
                keepH[#keepH + 1] = q
            elseif age > 8 then
                log(string.format("story scene: the guest's %s is %.1f s old -> dropped", cls, age))
            elseif coopLoading then
                log("story scene: the guest's " .. cls .. " while we load -> left to our level")
            elseif flowRunning(cls, true) then
                log("story scene: the guest's " .. cls .. " is already running here -> nothing to do")
            else
                pcall(flowGuestStart, q.path, cls, "the guest's")
            end
        end
        flowHostQueue = keepH
        return
    end
    pcall(flowGuestNetTick, now)
    -- the guest: the host's scenes
    local keep = {}
    for _, q in ipairs(flowQueue) do
        local cls = q.path:match("%.([^%.]+)$") or q.path
        local age = now - q.at
        local rsm = rsMemAt and now - rsMemAt < 1800
        if flowOwn[cls] and math.abs(flowOwn[cls] - q.at) < 4 then
            log("story scene: " .. cls .. " -> our game started it itself, nothing to do")
        elseif rsm and not flowRunning(cls, true) and not (flowSkipAt and flowSkipAt >= q.at) then
            -- (12-09 SP study) after a restoration memory the follow-up (here e02430_0370 -> PlaySpecialPoly "Louis_M1") is what turns the
            -- screen black over the trip back and plays the scene; his game never starts it itself there (his museum's end is not run)
            log(string.format("story scene: %s from the host, the scene after the restoration memory -> started here at once (%.1f s)", cls, age))
            pcall(rsPoseStart, "our copy of the host's scene after the memory")
            pcall(flowGuestStart, q.path, cls)
        elseif age < 1.2 then
            keep[#keep + 1] = q
        elseif age > 8 then
            log(string.format("story scene: %s from the host is %.1f s old -> dropped", cls, age))
        elseif flowSkipAt and flowSkipAt >= q.at then
            -- (11-30 23:29:48, Ridge: the host's e06900_Suc ended 2 ms after its start, the guest started his copy 1.2 s later, on top of
            -- e07000) a scene the host ended before our copy started is not started here
            log(string.format("story scene: %s from the host was over there before our copy started (ended %.1f s after it came) -> not started", cls, flowSkipAt - q.at))
        elseif coopLoading then
            log("story scene: " .. cls .. " from the host while we load -> left to our level")
        elseif flowRunning(cls, true) then
            log("story scene: " .. cls .. " is already running here -> nothing to do")
        else
            pcall(flowGuestStart, q.path, cls)
        end
    end
    flowQueue = keep
end
-- (11-30 23:30, Ridge round: the host's post-memory e07000 never played on the guest) the host's copy of a scene actor replicates to
-- the guest (role 1; CoopNative's guest_flow_dedupe keeps it out of his scenario manager), and this check took it for his own running
-- copy: "e07000 is already running here -> nothing to do". localOnly: only copies his own game spawned (role 3) count.
function flowRunning(cls, localOnly)
    for _, o in ipairs(FindAllOf(cls) or {}) do
        if valid(o) and not name(o):find("Default__", 1, true) and (not localOnly or try(function() return o.Role end) == 3) then return true end
    end
    return false
end
-- another story scene of our own game runs (not cls)
function flowOtherLocalRunning(cls)
    for _, o in ipairs(FindAllOf("ScenarioActor") or {}) do
        local c = valid(o) and try(function() return o:GetClass():GetFName():ToString() end) or ""
        if c ~= cls and c:find("^BP_ScenarioFlowDiagram_") and not name(o):find("Default__", 1, true) and try(function() return o.Role end) == 3 then return c end
    end
    return nil
end
function flowGuestStart(path, cls, whose)
    flowOursAt[cls] = os.clock()
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    if not (valid(pc) and valid(sm)) then log("story scene: " .. cls .. " -> no controller or scenario manager here") return end
    local playing = valid(pawn) and try(function() return sm:IsScenarioPlaying(pawn) end)
    local quit = "-"
    if playing then
        local okq, rq = pcall(function() return sm:ForceQuitScenario(pawn, 0) end)
        quit = okq and tostring(rq) or ("ERROR " .. tostring(rq):sub(1, 80))
        pcall(function() pc:ClearAllTemporaryInputMask() end)
    end
    local clsObj = StaticFindObject(path)
    if not valid(clsObj) then
        local pkg = path:match("^(.-)%.[^%.]+$")
        if pkg then pcall(function() LoadAsset(pkg) end) end
        clsObj = StaticFindObject(path)
    end
    if not valid(clsObj) then log("story scene: " .. cls .. " -> class not found here (" .. path .. "), not started") return end
    -- (11-30 22:50) the partner's scene is named for CoopNative's story_scene_gate during the call, so it is never taken for one our own
    -- conversation starts (his press on Louis 2.3 s before had made the gate refuse the host's e02175 here)
    local ap = WIN64 .. "\\plugins\\CoopNative.sceneallow"
    local af = io.open(ap, "w"); if af then af:write(cls .. "\n"); af:close() end
    local okx, rx = pcall(function() return sm:ExecuteFlowDiagram(pc, clsObj) end)
    os.remove(ap)
    flowLastAt = os.clock()
    if okx and rx and grRoleNow() ~= 3 then flowShared = { cls = cls, at = os.clock(), prep = false, done = false } end
    log(string.format("story scene: %s %s -> started here (our conversation open %s, quit %s; ExecuteFlowDiagram %s)", whose or "the host's", cls, tostring(playing), quit,
        okx and tostring(rx) or ("ERROR " .. tostring(rx):sub(1, 80))))
end
function flowHostLineTick()
    if not iniHas("story_scene_share=1") or grRoleNow() == 3 then return end
    local now = os.clock()
    if now - flowPosAt < 2 then return end
    flowPosAt = now
    local pos = stJournalPos()
    if not pos then return end
    if flowPosLast and pos > flowPosLast and now - flowLastAt > 60 and now - flowLineAt > 60 then
        flowLineAt = now
        log(string.format("story scene: our position %d -> %d from the host, no scene here -> indicator line", flowPosLast, pos))
        pcall(hudNotice, "The host continued the story", 5)
    end
    flowPosLast = pos
end
-- (11-30 23:40, owner: "he doesn't see the subtitles"; both PCs have both subtitle options on) subtitle_study=1: 3 s and 8 s after a
-- cutscene starts playing on this PC, every widget and every visible text go to plugins\CoopProbe.uidump-cut<n>-<3|8>s.txt (both PCs)
subStudyQ, subStudyN = {}, 0
-- (12-01) the cutscene subtitles are WDT_CommonDramaDialogWindow's: SetSpeechText -> Speech.Text, ShowCaption/HideCaption -> CaptionSizeBox
-- (story/code); its text widget is not a TextBlock, so the dumps missed it. Every change of each window's speech text and visibilities
subDramaLast = {}
function subDramaTick()
    for _, w in ipairs(FindAllOf("WDT_CommonDramaDialogWindow_C") or {}) do
        if valid(w) and not name(w):find("Default__", 1, true) then
            local sp = try(function() return w.Speech end)
            local tw = valid(sp) and try(function() return sp.Text end)
            local txt = valid(tw) and (try(function() return tw:GetText():ToString() end) or try(function() return tw.Text:ToString() end)) or "?"
            local cap = try(function() return w.CaptionSizeBox end)
            local line = string.format("viewport %s visible %s | speech vis %s '%s' | caption vis %s", tostring(try(function() return w:IsInViewport() end)),
                tostring(try(function() return w:IsVisible() end)), tostring(valid(sp) and try(function() return sp:GetVisibility() end)),
                tostring(txt):gsub("[\r\n]+", " "):sub(1, 80), tostring(valid(cap) and try(function() return cap:GetVisibility() end)))
            local k = name(w)
            if subDramaLast[k] ~= line then subDramaLast[k] = line; log("subtitle study: " .. k .. " " .. line) end
        end
    end
end
function subStudyTick(prev, mine, mkind, now)
    if not iniHas("subtitle_study=1") then return end
    pcall(subDramaTick)
    if prev and prev ~= 0 and mine == 0 and mkind ~= 2 then
        subStudyN = subStudyN + 1
        subStudyQ[#subStudyQ + 1] = { at = now + 3, tag = "-cut" .. subStudyN .. "-3s" }
        subStudyQ[#subStudyQ + 1] = { at = now + 8, tag = "-cut" .. subStudyN .. "-8s" }
    end
    local keep = {}
    for _, q in ipairs(subStudyQ) do
        if now >= q.at then pcall(uiDump, q.tag) else keep[#keep + 1] = q end
    end
    subStudyQ = keep
end
function arrGateTick()
    if not iniHas("arrival_sync=1") then return end
    local role = grRoleNow()
    if not role then return end
    local mine, mkind = arrRead()
    local now = os.clock()
    pcall(subStudyTick, arrMine, mine, mkind, now)
    if role ~= 3 then
        pcall(rsSeqTick, mine)
        if mine ~= arrMine or (mine ~= 0 and now - arrSentAt > 3) then
            if mine ~= arrMine then log("arrival gate: our PC is " .. arrStateText(mine) .. (mkind == 2 and " (memory)" or "") .. " -> telling the host") end
            arrMine, arrSentAt = mine, now
            fsToHost(33, mine + 4 * (mine ~= 0 and mkind or 0))
        end
        return
    end
    if mine ~= arrMine then
        arrMine, arrWhy = mine, nil
        if mine == 2 then arrMineAt = now end
        log("arrival gate: our PC is " .. arrStateText(mine) .. (mkind == 2 and " (memory)" or ""))
    end
    -- (v4, 11-28 21:45) a cutscene: only we hold, his game starts its own when ours starts; the memory start: both hold
    local g = arrGuest
    local gs = (g and now - g.at < 8) and g.s or 0
    local gk = g and g.k or 1
    if mine == 1 then return end
    local why, goOwn, goHis = nil, false, false
    if mine == 2 and mkind == 2 and rsync and now - rsync.at < 75 then
        -- (12-09) a restoration memory (rsyncHostStart): both screens stay until his PC is READY too and his move is done
        if not rsync.seqSent then rsync.seqSent = true; pcall(rsSeqSend) end
        if gs == 2 then why = arrRestoreBusy()
        elseif gs == 1 then why = "his PC is still in its loading screen (loading the memory)"
        else why = "his PC has not reported its loading screen yet" end
        goOwn, goHis = not why, not why
    elseif mine == 2 and mkind == 2 then
        -- (11-28 21:58, owner: "going to memory" still off) his move next to us comes before the memory sequence starts, so both PCs
        -- start it with him already beside us (rec-1128-gate5: sequences 16 ms apart, but he was moved 1.1 s later, black, then beside us)
        if gs == 2 then
            -- (11-29 09:18) the go comes when our loading screen lifts (CoopNative.memlift), so his lifts with ours; his move next to us
            -- waits until our intro is over (memory_intro_direct), his PC plays the intro on his character where ours stands
            local lf = io.open(WIN64 .. "\\plugins\\CoopNative.memlift", "r")
            local lifted = lf ~= nil
            if lf then lf:close() end
            if not iniHas("memory_intro_direct=1") then why = arrRestoreBusy()
            elseif not lifted and now - (arrMineAt or now) < 4 then why = "our loading screen has not lifted yet"
            elseif iniHas("memory_intro_early=1") and now - (arrMineAt or now) < 8 then why = arrRestoreBusy() end
            goOwn, goHis = not why, not why
        elseif gs == 1 then why = "his PC is still loading its memory"
        elseif now - (arrMineAt or now) > 5 then goOwn = true
        else why = "his memory wait has not started yet (5 s)" end
    elseif mine == 2 then
        why = (gs == 1 and "his PC is not ready yet (loading or his move)") or arrRestoreBusy()
        goOwn = not why
        -- (12-09) the scene after a restoration memory: his copy waits for our character's playing state (3.5 s after our start), so
        -- he gets the go too and both start together (CoopNative counts our character as playing on his PC for 8 s from that go)
        if goOwn and gs == 2 and rsFollowAt and now - rsFollowAt < 90 then goHis = true end

    elseif mine == 0 and gs == 2 and gk == 2 then
        if now - (g.readyAt or now) > 5 then goHis = true else why = "our memory wait has not started yet (5 s)" end
    else
        return
    end
    if why then
        if why ~= arrWhy then arrWhy = why; log("arrival gate: " .. (mine == 2 and "we are ready" or "his PC is ready") .. ", the go waits: " .. why) end
        return
    end
    if goHis and now - (arrGoHisAt or -100) >= 1 then
        arrGoHisAt = now
        fsToGuests("CoopArriveGo"); arrGuest = { s = 3, k = gk, at = now }
        for _, k in ipairs(ptKeys("arr")) do ptPut("arr", { s = 3, k = gk, at = now }, k) end
    else goHis = false end
    local ping = arrGuestPing()
    if goOwn and now - (arrGoOwnAt or -100) >= 1 then
        arrGoOwnAt = now
        arrGo((goHis and math.min(300, math.floor(ping / 2))) or 0)
    else goOwn = false end
    if goOwn or goHis then
        arrWhy = nil
        arrGoAt = now
        log(string.format("arrival gate: GO for %s (his ping %d ms)", (goOwn and goHis) and "both PCs" or (goOwn and "our PC" or "his PC"), ping))
    end
end
-- (12-10, party framework) the guest restore's answers per guest: "levels loaded" and "where is your character" of THAT guest
function grReadyOf(pc)
    local r = ptGet("grReady", ptKeyAddr(pc))
    if r then return r.at end
    if not next(ptRoster) then return grReadyAt end
    return nil
end
function grWhereOf(pc)
    local r = ptGet("grWhere", ptKeyAddr(pc))
    if r then return r end
    if not next(ptRoster) then return grWhere end
    return nil
end
function guestRestoreTick()
    -- (11-27 round 10) after the story's trip to Home Base ("hbnpc") the character list for CoopNative's v6 lock reset is written as on
    -- a menu trip (every 2 s, from 8 s to 75 s after)
    -- (11-28 07:51) not every 2 s any more (a full character search each time, during the Home Base arrival): once, when CoopNative asks
    do
        local wq = io.open(WIN64 .. "\\plugins\\CoopNative.wantholders", "r")
        if wq then wq:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.wantholders"); hbHoldersAt = -1000; pcall(hbHolders); log("hb: character list written for CoopNative's lock reset") end
    end
    -- (11-28, log only) 25 s after the Home Base levels came: each Home Base NPC's state here, once (owner: no Coco for the guest)
    if hbNpcSent and not hbNpcLogged and os.clock() - hbNpcSent > 25 then
        hbNpcLogged = true
        local addrs, k = {}, 0
        for _, q in ipairs(FindAllOf("ScenarioCharacter") or {}) do
            local n = valid(q) and name(q) or ""
            if n:find("Base01_", 1, true) and not n:find("AttentionPoint", 1, true) and k < 40 then
                k = k + 1
                local m = try(function() return q.Mesh end)
                local l = try(function() return q:K2_GetActorLocation() end)
                log(string.format("hb npc: %s hidden %s mesh visible %s mesh hiddenInGame %s at %s", n, tostring(try(function() return q.bHidden end)),
                    tostring(valid(m) and try(function() return m.bVisible end)), tostring(valid(m) and try(function() return m.bHiddenInGame end)),
                    l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?"))
                local a = try(function() return q:GetAddress() end)
                if a then addrs[#addrs + 1] = string.format("%X", a) end
            end
        end
        -- (11-28) the seat cameras too (sitting does not work for him): their start state on each PC
        local cams = {}
        for _, q in ipairs(FindAllOf("Character") or {}) do
            local n = valid(q) and name(q) or ""
            if n:find("Sitting", 1, true) and n:find("Camera", 1, true) and #cams < 24 then
                local a = try(function() return q:GetAddress() end)
                if a then cams[#cams + 1] = string.format("%X", a); log("hb seat camera: " .. n .. string.format(" %X", a)) end
            end
        end
        if #addrs > 0 then vmCmd("charflags " .. table.concat(addrs, " ")) end
        if #cams > 0 then vmCmd("charflags " .. table.concat(cams, " ")) end
    end
    -- (11-27 round 5) guest: the host's character on our PC, for CoopNative's scene wait (guest_wait_host_move): "hostchar <addr>" on change
    if os.clock() - grHcAt >= 0.5 then
        grHcAt = os.clock()
        if grRoleNow() and grRoleNow() ~= 3 then
            local me0 = try(function() return localPC().Pawn end)
            local ma0 = valid(me0) and try(function() return me0:GetAddress() end) or nil
            local hc = 0
            if ptMulti() then
                -- (12-12, second 3-player session: "the other character" was any other player, so the value flipped between the host's and
                -- the other guest's character every few seconds) with two or more guests: the game's own host character
                local h = hostCharacter()
                hc = valid(h) and try(function() return h:GetAddress() end) or 0
            else
                for _, x in ipairs(FindAllOf("BP_Player_C") or {}) do
                    if valid(x) and not name(x):find("Default__", 1, true) then
                        local xa = try(function() return x:GetAddress() end)
                        if xa and xa ~= ma0 then hc = xa end
                    end
                end
            end
            if hc ~= ghLast then ghLast = hc; vmCmd(string.format("hostchar %X", hc)) end
            -- (11-28 06:45, owner: at Home Base he "can't interact with anything (including npcs)"; the old menu-trip arrival worked) the
            -- game's Home Base flow sets Home Base mode (SetRestrictedActionInBaseInfo) on the player character of each PC; on his it hit
            -- his OLD character, which our move then replaced. The menu trip's arrival (hbWatch) applied it on his character itself; the
            -- story trip never runs that. So: a new character of ours, walking, in Home Base, outside a menu-trip watch -> the same
            -- Home Base mode and look as there, once per character.
            if valid(me0) and ma0 and ma0 ~= grBaseFor and name(me0):find("BP_Player_C", 1, true) and os.clock() >= hbUntil and
                iniHas("hb_base_mode=1") and try(function() return me0.CharacterMovement.MovementMode end) == 1 and hbInBase() then
                grBaseFor = ma0
                local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                local okb, eb = pcall(function() hlp:SetRestrictedActionInBaseInfo(me0, hbBaseInfo()) end)
                log("hb: Home Base mode on our new character " .. name(me0) .. " (story trip) -> " .. (okb and "ok" or ("ERROR " .. tostring(eb):sub(1, 120))))
                pcall(hbApplyLook, hlp, me0)
            end
        end
    end
    if grWhereAt then
        -- (11-27) the host asks where our own character is after its move next to us: once no scene has played for 1.5 s (15 s at
        -- most), "not with the host's" = more than 40 m from the host's character here, or our movement None (a cutscene's leftover)
        local playing = false
        for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
            if valid(sp) and try(function() return sp:IsPlaying() end) then playing = true; break end
        end
        if playing then grWhereQuiet = nil else grWhereQuiet = grWhereQuiet or os.clock() end
        if (grWhereQuiet and os.clock() - grWhereQuiet >= 1.5) or os.clock() - grWhereAt > 15 then
            local me = try(function() return localPC().Pawn end)
            local ml = valid(me) and name(me):find("BP_Player_C", 1, true) and try(function() return me:K2_GetActorLocation() end) or nil
            local ma = valid(me) and try(function() return me:GetAddress() end)
            local best
            -- (12-13 one-guest audit) "with the host" meant "near any other player": beside the other guest counted as beside the host
            local hostOnly = ptMulti() and hostCharacter() or nil
            for _, x in ipairs(FindAllOf("BP_Player_C") or {}) do
                if valid(x) and not name(x):find("Default__", 1, true) and try(function() return x:GetAddress() end) ~= ma
                    and (not valid(hostOnly) or try(function() return x:GetAddress() end) == try(function() return hostOnly:GetAddress() end)) then
                    local xl = try(function() return x:K2_GetActorLocation() end)
                    if ml and xl then
                        local dd = math.sqrt((ml.X - xl.X) ^ 2 + (ml.Y - xl.Y) ^ 2 + (ml.Z - xl.Z) ^ 2) / 100
                        if not best or dd < best then best = dd end
                    end
                end
            end
            local mode = ml and try(function() return me.CharacterMovement.MovementMode end) or nil
            -- (12-01, owner: the move after the first cutscene in the memory "didn't follow the rule of 'when inside memory, after host has
            -- been forcibly moved somewhere, the guest follows beside him'") 23:59:50 he stood 10 m away, under the 40 m of the field rule:
            -- inside a memory more than 3 m counts as not with the host
            local far = (memRelayInside and os.clock() - memRelayInside < 900) and 3 or 40
            local code = (ml and best and best > far and 1 or 0) + (ml and mode == 0 and 2 or 0)
            fsToHost(32, code)
            log(string.format("guest restore: the host asked where our character is: %s at %s, %s m from the host's, movement %s -> %s",
                valid(me) and name(me) or "none", ml and string.format("%.0f,%.0f,%.0f", ml.X, ml.Y, ml.Z) or "-", best and string.format("%.0f", best) or "?",
                tostring(mode), code == 0 and "with the host" or "NOT with the host (asking for the move)"))
            grWhereAt, grWhereQuiet = nil, nil
        end
    end
    if grWaitAt then
        local me = try(function() return localPC().Pawn end)
        local ok = valid(me) and name(me):find("BP_Player_C", 1, true) ~= nil
        local n = 0
        -- (11-27 staged move) also the host's character must be here on our side (its new one after a move)
        if ok then
            local ma, other = try(function() return me:GetAddress() end), false
            for _, x in ipairs(FindAllOf("BP_Player_C") or {}) do
                if valid(x) and not name(x):find("Default__", 1, true) and try(function() return x:GetAddress() end) ~= ma then other = true end
            end
            -- (12-13 one-guest audit) with two or more guests the other guest's character is no sign that the host's is here
            if other and ptMulti() then other = valid(hostCharacter()) end
            -- (11-28 21:58) while our memory start is held (arrival gate) the host's character may not show on our side before the
            -- memory sequence starts, and the host's go for it now waits for this move: the memory level loaded is enough then
            if not other then
                local ast, akind = arrRead()
                if not (iniHas("arrival_sync=1") and ast ~= 0 and akind == 2) then ok = false end
            end
        end
        if ok then
            for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
                if valid(l) then
                    local sl, sv = try(function() return l.bShouldBeLoaded end), try(function() return l.bShouldBeVisible end)
                    if sl and try(function() return l:IsLevelLoaded() end) ~= true then ok = false end
                    if sv and try(function() return l:IsLevelVisible() end) ~= true then ok = false end
                    if sl then n = n + 1 end
                end
            end
        end
        -- (11-28 06:31) at Home Base his new character came 15 s before CoopNative's v6 cleared the stuck appear lock there (copies of
        -- the host's seat cameras never finish on his PC); v6 cleared its flags but its setup never ran on, so it never started (no
        -- movement, no animation, no interaction, twitching on the host). Within 75 s after the Home Base levels came ("hbnpc") we also
        -- need no character in setup here (CoopNative.setupcount 0), so his move follows v6; the 30 s timeout below still applies.
        if ok and hbNpcSent and os.clock() - hbNpcSent < 75 then
            local sf = io.open(WIN64 .. "\\plugins\\CoopNative.setupcount", "r")
            local sc = sf and tonumber((sf:read("*l") or ""):match("%-?%d+")) or 0
            if sf then sf:close() end
            if sc > 0 then
                ok = false
                if not grSetupLogged then grSetupLogged = true; log("guest restore: " .. sc .. " character(s) still in setup here (Home Base) -> our report waits until the lock is free") end
            end
        end
        if ok and n > 0 then grStable = grStable or os.clock() else grStable = nil end
        local grLimit = (hbNpcSent and os.clock() - hbNpcSent < 75) and 45 or 30   -- (11-28) Home Base: the lock reset may need longer
        if (grStable and os.clock() - grStable >= 1.0) or os.clock() - grWaitAt > grLimit then
            log(string.format("guest restore: our levels are loaded and the host's character is here (%d level(s)%s) -> telling the host", n, grStable and "" or ", timeout"))
            fsToHost(31, 1); grWaitAt, grStable, grSetupLogged = nil, nil, nil
            -- (11-27 21:26) he died, was respawned and moved on before the respawn's appear ended: the death fade stayed (black screen at
            -- Home Base). Our moves come without the appear effect, so after a death we end the fade ourselves on the new character.
            local ma2 = try(function() return me:GetAddress() end)
            if mdAt and os.clock() - mdAt < 180 and ma2 and ma2 ~= mdLast and grUnfadedFor ~= ma2 then
                grUnfadedFor = ma2; unlockUntil, unlockedPawn = os.clock() + 15, nil
                log("guest restore: our character died " .. string.format("%.0f", os.clock() - mdAt) .. " s ago -> its death fade is ended on this one (input unlock)")
            end
        end
    end
    if not iniHas("guest_restore=1") then return end
    if grRoleNow() ~= 3 then return end
    -- (11-28 08:01, owner: at Home Base his character "has that invisible/visible thing again") his PC puts his character into Home Base
    -- mode (walk-only movement, no dash) but our copy of it keeps the field mode, so the two simulate his movement differently. Here the
    -- same Home Base mode goes on our copy of each guest character, once per character, while we are in Home Base.
    if iniHas("hb_base_mode=1") and os.clock() - (grHostBaseAt or -1000) >= 1 then
        grHostBaseAt = os.clock()
        if hbInBase() then
            grHostBaseFor = grHostBaseFor or {}
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
                local ga = valid(g) and name(g):find("BP_Player_C", 1, true) and try(function() return g:GetAddress() end) or nil
                if ga and not grHostBaseFor[ga] and try(function() return g.CharacterMovement.MovementMode end) == 1 then
                    grHostBaseFor[ga] = true
                    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                    local okb, eb = pcall(function() hlp:SetRestrictedActionInBaseInfo(g, hbBaseInfo()) end)
                    log("hb: Home Base mode on our copy of the guest's " .. name(g) .. " -> " .. (okb and "ok" or ("ERROR " .. tostring(eb):sub(1, 100))))
                    -- (12-09 23:43, owner: on the host's screen he wore his memory clothes, veil on, no mask, after his respawn) the mode is
                    -- only data; his own PC makes the game's visibility calls on his character, ours had none for our copy of it
                    pcall(hbApplyLook, hlp, g)
                end
            end
        end
    end
    local path = WIN64 .. "\\plugins\\CoopNative.grestore"
    local f = io.open(path, "r")
    if f then
        local text = f:read("*a") or ""; f:close(); os.remove(path)
        for line in text:gmatch("[^\r\n]+") do
            local pc, old, rest = line:match("^(%x+) (%x+) %d+(.*)$")
            if pc then
                -- (11-27 22:23) a newer move for the same controller replaces any older entry (the blood code floor's move waited for
                -- the scene to end and the Home Base trip came right after): its holds end, the new entry holds him again if it must
                local npc, kept = tonumber(pc, 16), {}
                for _, o in ipairs(grList) do
                    if o.pc == npc then
                        for _, hp in ipairs({ o.held or false, o.oldObj or false }) do
                            local hm = valid(hp) and try(function() return hp.CharacterMovement end) or nil
                            if valid(hm) and try(function() return hm.MovementMode end) == 5 then pcall(function() hm:SetMovementMode(1, 0) end) end
                        end
                        log("guest restore: an older entry for guest controller " .. pc .. " is replaced by the new one")
                    else kept[#kept + 1] = o end
                end
                grList = kept
                local staged = rest:find("S", 1, true) ~= nil
                local check = rest:find("N", 1, true) ~= nil
                -- (12-01 00:29:51, owner: after the first cutscene in the memory "he didnt teleport beside me until 3 seconds and when he did,
                -- he had no control") the game's restore move after the in-memory cutscene left his character at the memory's origin
                -- (0,0,70, 115 m away) with movement None: his own move cannot work there (our PC moves his character). Asking his PC first
                -- (1.5 s quiet + answer) and respawning him cost 3-4 s and gave a new character without movement. Inside a memory his
                -- existing character is put beside ours at once and set walking (memplace)
                local museum = valid(FindFirstOf("MuseumUtilityActor"))
                -- (12-05 18:47 round: at the start of the Mia cutscene the game re-created our character; his staged move then gave HIM a new
                -- character in the middle of the cutscene, which on his PC never finished its setup: invisible, no control, and the joint
                -- move afterwards moved only that empty shell) inside a running memory only the move INTO it (the first after our memory
                -- start) makes him a new character; every later move puts his existing character beside ours (joint move)
                -- (12-09 11:32 round: the museum actor shows up a moment AFTER the move into the memory, so that move was not counted and
                -- the Mia cutscene's move counted as the first: he got a new character mid-cutscene again) counted from our memory start,
                -- without waiting for the museum, per guest controller (each guest has his own move line)
                grLastEntry = grLastEntry or {}
                grLastEntry[npc] = os.clock()
                local inMem = memHostActive
                if inMem then memHostEntries = memHostEntries or {}; memHostEntries[npc] = (memHostEntries[npc] or 0) + 1 end
                local memplace = (check and museum) or (inMem and (memHostEntries[npc] or 0) >= 2)
                if memplace then check = false; staged = false end
                local sx, sy, sz, syaw = rest:match("[SN]%s+(%-?[%d.]+)%s+(%-?[%d.]+)%s+(%-?[%d.]+)%s+(%-?[%d.]+)")
                grList[#grList + 1] = { pc = tonumber(pc, 16), old = tonumber(old, 16), at = os.clock(), staged = staged, check = check, memplace = memplace,
                    spot = sx and { X = tonumber(sx), Y = tonumber(sy), Z = tonumber(sz), Yaw = tonumber(syaw) } or nil }
                grReadyAt = nil
                pcall(ptClear, "grReady", ptKeyAddr(tonumber(pc, 16)))
                log("guest restore: " .. (memplace and ("inside the memory: guest controller " .. pc .. " is put beside our character once it is here") or check and ("our move is next to guest controller " .. pc .. " here -> asking his PC where its own character is") or staged and ("our move is far from guest controller " .. pc .. ": his old character is held where it is; his own move follows once our new character is here and his PC has loaded")
                    or ("the game moves guest controller " .. pc .. " with our move; his new character will be held until his PC has loaded")))
            end
        end
    end
    if #grList == 0 then return end
    local keep = {}
    for _, e in ipairs(grList) do
        local c
        for _, x in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(x) and try(function() return x:GetAddress() end) == e.pc then c = x end
        end
        local p = valid(c) and try(function() return c.Pawn end) or nil
        local pa = valid(p) and name(p):find("BP_Player_C", 1, true) and try(function() return p:GetAddress() end) or nil
        local gm = pa and try(function() return p.CharacterMovement end) or nil
        if e.memplace then
            local our = try(function() return localPC().Pawn end)
            local ol = valid(our) and name(our):find("BP_Player_C", 1, true) and try(function() return our:K2_GetActorLocation() end) or nil
            local playing = false
            for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
                if valid(sp) and try(function() return sp:IsPlaying() end) then playing = true; break end
            end
            -- (12-09 23:42 round: the memory level went away under his character while we waited; it fell for 2 s and died on landing
            -- in Home Base) while we wait, his character is held where it is (as at the memory start); at the move its speed is cleared
            if pa and not (ol and not playing) and valid(gm) and try(function() return gm.MovementMode end) ~= 5 then
                pcall(function() gm:StopMovementImmediately() end); pcall(function() gm:SetMovementMode(5, 0) end)
                if not e.memHeld then e.memHeld = true; log("guest restore: inside the memory " .. name(p) .. " held where it is until we can put him beside us") end
            end
            if ol and pa and not playing then
                if valid(gm) then pcall(function() gm:StopMovementImmediately() end) end
                local yaw = try(function() return our:K2_GetActorRotation().Yaw end) or 0
                local r = { Pitch = 0, Yaw = yaw, Roll = 0 }
                local placed = "at our own spot"
                local order = ptSide(c) < 0 and { -90, 90, 180, 0, -135, 135, -45, 45 } or { 90, -90, 180, 0, 135, -135, 45, -45 }
                for _, a in ipairs(order) do
                    local yr = math.rad(yaw + a)
                    pcall(function() p:K2_TeleportTo({ X = ol.X + math.cos(yr) * 90, Y = ol.Y + math.sin(yr) * 90, Z = ol.Z + 5 }, r) end)
                    if grFloorOk(p) then placed = a .. " degrees from our facing, 0.9 m from us"; break end
                end
                if placed == "at our own spot" then pcall(function() p:K2_TeleportTo({ X = ol.X, Y = ol.Y, Z = ol.Z + 5 }, r) end) end
                local okm = valid(gm) and pcall(function() gm:SetMovementMode(1, 0) end)
                -- (12-01 20:17 round: after the Mia cutscene his own PC had his character at the memory's origin 0,0,70 while ours had it
                -- beside us; a move made only here does not reach his PC, his own movement wins there) joint move: his PC is told the very
                -- spot and puts its own character there too, so both copies agree
                local fl = try(function() return p:K2_GetActorLocation() end)
                local sent = fl and pcall(function() c:ClientMessage(string.format("CoopPlace:%.0f,%.0f,%.0f,%.0f", fl.X, fl.Y, fl.Z, yaw), FName("None"), 0) end)
                log("guest restore: inside the memory " .. name(p) .. " put beside us (" .. placed .. "), walking " .. tostring(okm) ..
                    ", his PC told the spot " .. (fl and string.format("%.0f,%.0f,%.0f", fl.X, fl.Y, fl.Z) or "?") .. " " .. tostring(sent))
            elseif os.clock() - e.at > 20 then
                log("guest restore: inside the memory, our character or his did not come within 20 s -> left as he is")
            else
                keep[#keep + 1] = e
            end
            goto grnext
        end
        if e.check and not e.staged then
            local drop = false
            if not e.checkSent then
                e.checkSent = os.clock()
                pcall(function() c:ClientMessage("CoopWhereCheck", FName("None"), 0) end)
            elseif grWhereOf(e.pc) and grWhereOf(e.pc).at >= e.checkSent then
                local gw = grWhereOf(e.pc)
                if gw.code ~= 0 then
                    e.staged, e.at = true, os.clock()
                    log("guest restore: his PC says its own character is not with ours (" .. ((gw.code % 2 == 1) and "far away" or "") ..
                        ((gw.code >= 2) and " movement None" or "") .. ") -> his move follows")
                else
                    drop = true; log("guest restore: his PC says its own character is with ours -> nothing to do")
                end
            elseif os.clock() - e.checkSent > 25 then
                drop = true; log("guest restore: no answer from his PC within 25 s -> left as he is")
            end
            if not e.staged then
                if not drop then keep[#keep + 1] = e end
                goto grnext
            end
        end
        -- (12-12, third 3-player session: one guest's held old character vanished while we loaded Home Base; his controller had no
        -- character, this step never ran and he was never brought, floating with nothing to control) without a character his move
        -- comes the same way: the game's move works from the controller alone
        if e.staged and not e.movedAt and not valid(p) and e.old and not e.goneLogged then
            e.goneLogged = true
            log("guest restore: his old character is gone (his controller has none) -> his move still comes, from the controller alone")
        end
        if e.staged and not e.movedAt and (pa == e.old or not valid(p)) then
            -- staged (11-27): his old character waits where it is (held, visible); his move comes after ours
            if valid(gm) and try(function() return gm.MovementMode end) ~= 5 then
                pcall(function() gm:StopMovementImmediately() end); pcall(function() gm:SetMovementMode(5, 0) end)
                if not e.oldHeld then e.oldHeld = true; e.oldObj = p; log("guest restore: his old character " .. name(p) .. " held where it is until his move") end
            end
            local our = try(function() return localPC().Pawn end)
            local ourOk = valid(our) and name(our):find("BP_Player_C", 1, true) ~= nil
            if ourOk and not e.askedAt then
                e.askedAt = os.clock()
                pcall(function() c:ClientMessage("CoopRestoreWait", FName("None"), 0) end)
                log("guest restore: our new character " .. name(our) .. " is here -> his PC reports once it has loaded and sees it")
            end
            local gra = grReadyOf(e.pc)
            local rep = e.askedAt and gra and gra >= e.askedAt
            -- (11-29 09:48 round 14: his own character could not be moved onto the intro place, by his PC or by ours, while our restore held
            -- it at its old spot) memory_intro_early=1: at the memory start his move next to us comes at once, before the screens lift: his
            -- memory loaded (his memory gate ready, kind 2) counts as his report
            local memReady = iniHas("memory_intro_early=1") and arrGuest and arrGuest.k == 2 and (arrGuest.s == 2 or arrGuest.s == 3)
                and os.clock() - (arrGuest.readyAt or arrGuest.at or 0) < 20
            if memReady and not rep then rep = true; if not e.memLogged then e.memLogged = true; log("guest restore: his memory is loaded -> his move now, before the screens lift") end end
            -- (11-27 22:23) not while our blood code scene runs: his new character arrived on his PC in the middle of it, his view lost the
            -- scene's overlay and he saw both of us standing in the air (the scene's invisible floor); his move comes when ours ends
            local bcBusy = busySent == true
            -- (11-29) while our memory intro plays (memory_intro_direct) his move waits too: his PC plays the intro on his character
            if iniHas("memory_intro_direct=1") and not iniHas("memory_intro_early=1") and introHostPlaying() then
                if not e.introLogged then e.introLogged = true; log("guest restore: our memory intro plays -> his move waits until it is over") end
                bcBusy = true
            end
            if bcBusy and e.askedAt and not e.bcLogged then e.bcLogged = true; log("guest restore: our blood code scene runs -> his move waits until it has ended") end
            -- (11-27 23:10 round 11) his move came 0.35 s after our blood code scene ended and the game's own trip to Home Base 0.2 s later:
            -- two placeholders at once, our Home Base teleport hung in WaitingForEndStreamingLevel (no Home Base level ever requested).
            -- After the scene his move waits 3 s, so a move that follows it (the Home Base trip) replaces this entry first.
            if bcBusy then e.bcSeen = true; e.bcEndAt = nil elseif e.bcSeen and not e.bcEndAt then e.bcEndAt = os.clock() end
            if e.bcEndAt and os.clock() - e.bcEndAt < 3 then bcBusy = true end
            e.bcWait = bcBusy   -- (11-28) the arrival gate does not wait for a move that waits for the blood code scene
            -- (12-10, party) the game starts one spawn at a time: not while the spawn queue or another move is in its first 1.5 s
            local slotFree = not (psQueue and psQueue[1]) and os.clock() - (psAt or -100) >= 1.5
            if e.askedAt and ourOk and not bcBusy and slotFree and (rep or os.clock() - e.askedAt > 20) and (not e.triedAt or os.clock() - e.triedAt > 5) then
                local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                -- (11-27 21:26) the game's target for our move, not our live place (the post-memory cutscene had us on its stage at
                -- 0,0,40000 and he was put into the air there)
                local loc = e.spot or try(function() return our:K2_GetActorLocation() end)
                local yaw = e.spot and e.spot.Yaw or try(function() return our:K2_GetActorRotation().Yaw end) or 0
                local yr = math.rad(yaw)
                local right = e.spot and { X = -math.sin(yr), Y = math.cos(yr) } or try(function() return our:GetActorRightVector() end)
                if valid(helper) and loc and right and (e.tries or 0) < 3 then
                    local sd = ptSide(c)
                    local at = { X = loc.X + right.X * 120 * sd, Y = loc.Y + right.Y * 120 * sd, Z = loc.Z + 5 }
                    local r = { Pitch = 0, Yaw = yaw, Roll = 0 }
                    local ok, er = pcall(function() helper:RequestPlayerSpawn(our, c, at, r, r, false, true) end)
                    e.tries, e.triedAt = (e.tries or 0) + 1, os.clock()
                    psAt = os.clock()
                    log(string.format("guest restore: his move now (%s, try %d) -> RequestPlayerSpawn(%s) next to us without the appear effect -> %s",
                        rep and "his PC has loaded" or "no report within 20 s", e.tries, name(c), ok and "called" or ("ERROR " .. tostring(er):sub(1, 120))))
                elseif (e.tries or 0) >= 3 and not e.gaveUp then
                    e.gaveUp = true
                    if valid(gm) then pcall(function() gm:SetMovementMode(1, 0) end) end
                    log("guest restore: his move was not taken 3 times -> his old character released where it is")
                end
            end
        end
        if e.staged and not e.movedAt and e.tries and pa ~= e.old then e.movedAt = os.clock() end
        if e.gaveUp then
            -- nothing more to do for this entry
        elseif pa and pa ~= e.old and not e.held then
            e.held = p; e.heldAt = os.clock()
            if valid(gm) then pcall(function() gm:StopMovementImmediately() end); pcall(function() gm:SetMovementMode(5, 0) end) end
            pcall(function() c:ClientMessage("CoopRestoreWait", FName("None"), 0) end)
            log("guest restore: his new character " .. name(p) .. " is here -> held until his PC reports its levels loaded")
        end
        if e.held and valid(gm) and try(function() return gm.MovementMode end) ~= 5 and not (grReadyOf(e.pc) and grReadyOf(e.pc) >= e.heldAt) then
            pcall(function() gm:StopMovementImmediately() end); pcall(function() gm:SetMovementMode(5, 0) end)
        end
        local done = false
        local due = e.held and ((grReadyOf(e.pc) and grReadyOf(e.pc) >= e.heldAt) or os.clock() - e.heldAt > 20)
        if e.held and not due and iniHas("memory_intro_early=1") and arrGuest and arrGuest.k == 2 and os.clock() - e.heldAt > 0.5
            and os.clock() - (arrGuest.readyAt or arrGuest.at or 0) < 25 then due = true end
        if due and valid(e.held) and not grFloorGate(e) then due = false end
        if due then
            if valid(e.held) then
                local hm = try(function() return e.held.CharacterMovement end)
                if valid(hm) then pcall(function() hm:SetMovementMode(1, 0) end) end
                if e.keepHp then
                    -- (12-01) unstuck: the new character gets the health the old one had (the game spawns it at full health)
                    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                    local mx = try(function() return hlp:GetMaxHealth(e.held) end)
                    local v = (type(mx) == "number" and mx > 0) and math.min(e.keepHp, mx) or e.keepHp
                    local okh = pcall(function() hlp:SetHealth(e.held, v) end)
                    log(string.format("unstuck: his health on the new character back to %.0f (of %s) %s", v, tostring(mx), tostring(okh)))
                end
            end
            log("guest restore: " .. (valid(e.held) and name(e.held) or "his character") .. " released (" ..
                ((grReadyOf(e.pc) and grReadyOf(e.pc) >= e.heldAt) and "his PC has the levels" or "no report within 20 s") .. ")")
            done = true
        elseif e.gaveUp or (not e.held and os.clock() - e.at > 120) then
            if not e.gaveUp then
                if e.staged and pa == e.old and valid(gm) then pcall(function() gm:SetMovementMode(1, 0) end) end
                log("guest restore: no new character for guest controller " .. string.format("%X", e.pc) .. " within 120 s -> given up")
            end
            done = true
        end
        if not done then keep[#keep + 1] = e end
        ::grnext::
    end
    grList = keep
end
-- (11-27 owner, temporary: "make it so that his character is invisible on my end ... for now the guests will only see the hosts
-- character for all future cutscenes") host, cutscene_hide_guests=1: while a level sequence plays here, every guest character's mesh and
-- what hangs on it are made invisible on THIS screen only (component visibility, not replicated; his PC is untouched); 1 s after the
-- last sequence ended each part gets back the visibility it had.
-- v2 (11-27 21:58, owner: "constantly fading in and out of existence on my end and walking without an animation" after his new
-- character came in the boss cutscene): v1 recorded each part's visibility once, when the character had just been created and some
-- parts were still off (the game turns them on when its setup ends), and put those back to off after the cutscene, after the game had
-- turned them on (the main mesh off = the clothes / hair that follow its pose freeze). Now only parts that are on are turned off, the
-- walk is repeated while the scene plays (parts the game turns on or attaches later are caught too), and afterwards exactly the parts
-- we turned off are turned on again; nothing else is touched.
chList, chOffAt = {}, nil
function chWalk(comp, rec, depth)
    if not valid(comp) or depth > 5 or #rec > 80 then return end
    rec[#rec + 1] = comp
    local kids = try(function() return comp.AttachChildren end)
    if kids then pcall(function() kids:ForEach(function(_, k) chWalk(k:get(), rec, depth + 1) end) end) end
end
function cutsceneHideTick()
    if not iniHas("cutscene_hide_guests=1") then return end
    if os.clock() - chAt < 0.5 then return end
    chAt = os.clock()
    if grRoleNow() ~= 3 then return end
    local playing = false
    for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
        if valid(sp) and try(function() return sp:IsPlaying() end) then playing = true; break end
    end
    -- (11-29 08:31, owner: "he turns invisible to the host as soon as the dialogue of the memory starts ... he becomes visible later")
    -- the memory's dialogue scenes are level sequences that leave us the camera: a cutscene is only one that has taken our camera
    if playing then
        local pc = localPC()
        local vt = valid(pc) and try(function() return pc:GetViewTarget() end) or nil
        local pw = valid(pc) and try(function() return pc.Pawn end) or nil
        if valid(vt) and valid(pw) and try(function() return vt:GetAddress() end) == try(function() return pw:GetAddress() end) then playing = false end
        -- (11-29) memory_intro_together: the memory intro shows everyone
        if playing and iniHas("memory_intro_together=1") and introHostPlaying() then playing = false end
    end
    local now = os.clock()
    if playing then
        chOffAt = nil
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
            local ga = valid(g) and name(g):find("BP_Player_C", 1, true) and try(function() return g:GetAddress() end) or nil
            if ga then
                local h = chList[ga]
                if not h then h = { p = g, off = {}, n = 0 }; chList[ga] = h end
                local rec, added = {}, 0
                chWalk(try(function() return g.Mesh end), rec, 0)
                for _, comp in ipairs(rec) do
                    local ca = try(function() return comp:GetAddress() end)
                    if ca and try(function() return comp.bVisible end) == true and pcall(function() comp:SetVisibility(false, false) end) then
                        if not h.off[ca] then h.off[ca] = comp; h.n = h.n + 1; added = added + 1 end
                    end
                end
                if added > 0 and not h.logged then h.logged = true; log("cutscene: guest character " .. name(g) .. " made invisible on our screen (" .. added .. " of " .. #rec .. " part(s) were on)") end
            end
        end
    elseif next(chList) then
        chOffAt = chOffAt or now
        if now - chOffAt >= 1.0 then
            for _, h in pairs(chList) do
                local n = 0
                for _, comp in pairs(h.off) do if valid(comp) and pcall(function() comp:SetVisibility(true, false) end) then n = n + 1 end end
                if valid(h.p) then log("cutscene over: " .. name(h.p) .. " visible again on our screen (" .. n .. " of the " .. h.n .. " part(s) we turned off)") end
            end
            chList, chOffAt = {}, nil
        end
    end
end
function chainFollowTick()
    if hostInControlNow() then hicSince = hicSince or os.clock() else hicSince = nil end
    if not iniHas("chain_follow=1") or not iniHas("group_teleport=1") or iniHas("guest_restore=1") then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    if hostInControl(0.2) then cfArmed = true; cfLastCtl = try(function() return p:GetAddress() end); return end
    if not cfArmed or pendingTp or not cfLastCtl then return end
    local guests = 0
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
        if valid(g) and name(g):find("BP_Player_C", 1, true) then guests = guests + 1 end
    end
    if guests == 0 then return end
    local pn = valid(p) and name(p) or "none"
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    local placeholder = pn:find("PlayerSpawner", 1, true) ~= nil
    local double = valid(p) and try(function() return p:GetAddress() end) ~= cfLastCtl and try(function() return p.bHidden end) == true and
        try(function() return sm:IsScenarioPlaying(p) end) == true
    if placeholder or double then
        -- (11-27 15:08 owner: "he was constantly phasing in and out of existence on my side") a new character at about our spot (boss
        -- outro, vestige scene) does not park him: he stays free. Only one more than 40 m away from a guest (memory start/end, the trip
        -- to Home Base), where he would fall, parks him.
        local pa = try(function() return p:GetAddress() end)
        if pa and pa == cfNearAddr then return end
        local tl = try(function() return p:K2_GetActorLocation() end)
        local far, md = (tl == nil), nil
        if tl then
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
                local gl = valid(g) and name(g):find("BP_Player_C", 1, true) and try(function() return g:K2_GetActorLocation() end)
                if gl then
                    local d = math.sqrt((tl.X - gl.X) ^ 2 + (tl.Y - gl.Y) ^ 2 + (tl.Z - gl.Z) ^ 2) / 100
                    md = math.max(md or 0, d)
                    if d > 40 then far = true end
                end
            end
        end
        if not far then
            cfNearAddr = pa
            log(string.format("chain follow: our character was replaced (%s) at about our spot (%.0f m from the guest) -> he stays free", pn, md or -1))
            return
        end
        cfArmed = false
        local f = io.open(TELEPORT_PATH, "w")
        if f then f:write("start quiet chain nofade"); f:close() end
        log("chain follow: our character was replaced (" .. pn .. (placeholder and ", placeholder" or ", cutscene double") .. ") -> " .. guests ..
            " guest(s) parked until we have control of our new character")
    end
end
local function groupTeleport()
    gtPending = pendingTp ~= nil   -- (global copy for groupRespawn, which sits above the pendingTp local)
    pcall(chainFollowTick)
    pcall(guestRestoreTick)
    pcall(arrGateTick)
    pcall(gmTick)
    pcall(hbPhaseTick)
    pcall(memIntroTick)
    pcall(introHostTick)
    if introPending then pcall(introPendingTick) end
    pcall(introGuestTick)
    pcall(autoBossTick)
    pcall(cutsceneHideTick)
    pcall(progressMirrorTick)
    pcall(fallVoiceTick)
    pcall(itemCensusTick)
    pcall(soloTick)
    pcall(ptRosterTick)
    pcall(psTick)
    pcall(lostFightTick)
    pcall(dnTick)
    if not coopLoading then pcall(buttonProbeTick) end
    pcall(lookTick)
    pcall(joinCheckTick)
    pcall(pbTick)
    pcall(voteTick)
    pcall(droppedRpcTick)
    pcall(tgSettleTick)
    pcall(hpRefillTick)
    pcall(arrivalHoldTick)
    local f = io.open(TELEPORT_PATH, "r")
    if f then
        local what = f:read("*a") or ""; f:close(); os.remove(TELEPORT_PATH)
        if not iniHas("group_teleport=1") then
        elseif what:find("^start") and soloHost() then
            log("group teleport: nobody else in the session -> the game's own teleport (no gate, no holds)")
        elseif what:find("^start") then
            local pc0 = localPC()
            local m0 = valid(pc0) and try(function() return pc0.Pawn end) or nil
            -- 2026-11-02: after the memory the host lands in the final cutscene; a guest spawned next to it there fell and died (no
            -- ground at the cutscene spot). For the memory-end teleport ("start memend") the guests follow only once the host can
            -- move again (cutscene over: move input not ignored for 2 s), up to 3 minutes.
            pendingTp = { at = os.clock(), oldHost = valid(m0) and try(function() return m0:GetAddress() end) or nil, memend = what:find("memend") ~= nil,
                          quiet = what:find("quiet") ~= nil, nofade = what:find("nofade") ~= nil, warp = what:find("warp") ~= nil, chain = what:find("chain") ~= nil,
                          hostStart = valid(m0) and try(function() return m0:K2_GetActorLocation() end) or nil }
            -- (kit 252) "quiet" = a restoration memory's teleport: no Mistle teleport animation and no loading-screen gate (the game's own
            -- deferred teleport covers the host); "nofade" = a memory vote runs, his screen stays visible for the vote dialog
            log("group teleport: host teleports, guests follow once the host has arrived")
            if iniHas("tp_gate=1") and not pendingTp.memend and not pendingTp.quiet and not hbInBase() then
                tgCmd("fadehold 1 0")
                tgHolding = true
                log("teleport gate: the game's loading screen is kept until the destination is loaded and shown")
            end
            if fogQuiet then fogQuiet(20) end
            -- (12-09 Io test: the restoration memory's teleport ("quiet") ran the Home Base exit hold: the guest got "CoopHBLeave", hovered
            -- for a stage that never came and both characters floated) a restoration memory is not a trip out of Home Base
            if hbInBase() and not pendingTp.quiet then hbLeaveStart() end
        recTeleportDue = true
        lastMistle = nil   -- the last rest may be in another area now: until the next rest he comes back next to the host
            -- item 8 v2: host -> guest message (PlayerController:ClientMessage is a client RPC): the guest fades now, at the start
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then
                    if not pendingTp.nofade then pcall(function() c:ClientMessage("CoopFadeMode:" .. (iniHas("tp_loading=1") and "64" or "48"), FName("None"), 0) end) end
                    if not pendingTp.memend and not pendingTp.quiet then pcall(tpMontage, try(function() return c.Pawn end), "start", "group teleport") end
                    local okm = pendingTp.nofade and "skipped (vote)" or pcall(function() c:ClientMessage("CoopTeleportFade", FName("None"), 0) end)
                    log("group teleport: fade message to " .. name(c) .. " " .. tostring(okm))
                end
            end
        elseif what:find("^arrived") and pendingTp then
            pendingTp.arrivedAt = os.clock()
            if tgHolding and not pendingTp.memend then
                pcall(tgStart)
            elseif iniHas("arrival_hold=1") and not pendingTp.memend and not pendingTp.quiet and os.clock() - pendingTp.at < 7 then
                arrHold = { at = os.clock() }
                log(string.format("group teleport: arrival after only %.1f s (the target area may still be on its way out) -> host held until the streaming settles", os.clock() - pendingTp.at))
            end
            hbLeaveArrived = true
            log("group teleport: host's characters re-spawned at the target")
        end
    end
    pcall(tpaHostTick)
    if not pendingTp and tpHidden and #tpHidden > 0 then
        local shown = 0
        for _, g in ipairs(tpHidden) do if valid(g) and pcall(function() g:SetActorHiddenInGame(false) end) then shown = shown + 1 end end
        log("group teleport: over -> " .. shown .. " held guest character(s) still there shown again")
        tpHidden = {}
    end
    if not pendingTp then return end
    -- (11-27) with chain_follow also at the memory end: his body was not held there and fell when the memory level went away
    local cfOn = iniHas("chain_follow=1") and (pendingTp.chain or pendingTp.memend)
    if iniHas("tp_hold=1") and (not pendingTp.memend or cfOn) and os.clock() >= hbUntil and not hbLeave and os.clock() - pendingTp.at >= (pendingTp.chain and 0 or 1.2) then
        if not pendingTp.held then
            pendingTp.held = {}
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
                if valid(g) and name(g):find("BP_Player_C", 1, true) then pendingTp.held[#pendingTp.held + 1] = g end
            end
            tpHidden = tpHidden or {}
            local heldSet = {}
            -- (11-27) chain follow / memory end: held where he is but stays visible (no hiding, no blinking on our screen)
            for _, g in ipairs(pendingTp.held) do
                if not cfOn then
                    if pcall(function() g:SetActorHiddenInGame(true) end) then tpHidden[#tpHidden + 1] = g end
                    heldSet[name(g)] = true
                end
            end
            local eq = 0
            for _, e in ipairs(FindAllOf("EquipmentBase") or {}) do
                if valid(e) and try(function() return e.bHidden end) ~= true then
                    local par = try(function() return e:GetAttachParentActor() end)
                    if valid(par) and heldSet[name(par)] and pcall(function() e:SetActorHiddenInGame(true) end) then
                        tpHidden[#tpHidden + 1] = e
                        eq = eq + 1
                    end
                end
            end
            if eq > 0 then log("group teleport: " .. eq .. " equipment actor(s) of the held guests hidden too (weapons)") end
            log("group teleport: " .. #pendingTp.held .. " guest character(s) held in the air " .. (cfOn and "(visible)" or "(hidden)") .. " until they are brought")
        end
        -- (11-27) synced creation (sync_spawn=1): each new character our game creates for us during the chain (cutscene doubles
        -- included) gets one for every guest at the same moment, next to it, parked (hidden, held). His PC then has a fresh character
        -- for each of its own cutscenes as ours does: his blood-code scene crashed twice (11-26 20:56, 11-27 10:59, the same stack) on
        -- the old, parked body from before the memory.
        if cfOn and iniHas("sync_spawn=1") then
            local hp = try(function() return localPC().Pawn end)
            local ha = valid(hp) and name(hp):find("BP_Player_C", 1, true) and try(function() return hp:GetAddress() end)
            if ha and ha ~= pendingTp.syncHost and ha ~= pendingTp.oldHost then
                pendingTp.syncHost = ha
                if not hostInControlNow() then
                    local helper2 = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
                        if valid(g) and name(g):find("BP_Player_C", 1, true) and not try(function() return helper2:IsDeath(g) end) then
                            if respawnGuest(helper2, g, hp, false) then oldPawns[#oldPawns + 1] = { p = g, n = name(g), at = os.clock() } end
                            log("sync spawn: our game made us a new character (" .. name(hp) .. ") -> a new one for the guest next to it (was " .. name(g) .. "), parked")
                        end
                    end
                end
            end
            -- every new guest character (ours or the game's) is parked too
            pendingTp.heldSet = pendingTp.heldSet or {}
            for _, g in ipairs(pendingTp.held) do if valid(g) then pendingTp.heldSet[name(g)] = true end end
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
                if valid(g) and name(g):find("BP_Player_C", 1, true) and not pendingTp.heldSet[name(g)] then
                    pendingTp.held[#pendingTp.held + 1] = g; pendingTp.heldSet[name(g)] = true
                    if pcall(function() g:SetActorHiddenInGame(true) end) then tpHidden = tpHidden or {}; tpHidden[#tpHidden + 1] = g end
                    log("sync spawn: " .. name(g) .. " parked (hidden, held) until we have control")
                end
            end
        end
        for _, g in ipairs(pendingTp.held) do
            local gm = valid(g) and try(function() return g.CharacterMovement end) or nil
            if valid(gm) and try(function() return gm.MovementMode end) ~= 5 then
                pcall(function() gm:StopMovementImmediately() end)
                pcall(function() gm:SetMovementMode(5, 0) end)
            end
        end
    end
    local limit = (pendingTp.memend or pendingTp.chain) and 300 or ((arrHold and arrHold.gate) and 150 or 60)
    if os.clock() - pendingTp.at > limit then
        if pendingTp.chain and not pendingTp.forceBring then
            log("chain follow: no control of a new character within " .. limit .. " s -> bringing the guests anyway"); pendingTp.forceBring = true
        elseif pendingTp.memend and not pendingTp.finishedAt then
            log("group teleport: no finished report within " .. limit .. " s -> bringing the guests anyway")
            pendingTp.finishedAt = os.clock() - 2
        elseif not pendingTp.memend then
            log("group teleport: host did not arrive within " .. limit .. " s, given up"); voteSendAll("CoopTeleportCancel"); pendingTp = nil; return
        end
    end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) or try(function() return helper:IsDeath(mine) end) or try(function() return helper:IsDying(mine) end) then return end
    local addr = try(function() return mine:GetAddress() end)
    -- (kit 255) purple Mistle: arrived when the host stands more than 50 m from where it pressed and no teleport driver of ours runs;
    -- if after 8 s nothing moved (e.g. enemies near: the portal refused), the guests are let go again
    if pendingTp.warp and not pendingTp.arrivedAt then
        local hl = try(function() return mine:K2_GetActorLocation() end)
        local s0 = pendingTp.hostStart
        local moved = hl and s0 and ((hl.X - s0.X) ^ 2 + (hl.Y - s0.Y) ^ 2 + (hl.Z - s0.Z) ^ 2) > 5000 * 5000
        local pcw = localPC()
        local pcwA = valid(pcw) and try(function() return pcw:GetAddress() end)
        local running = false
        for _, d in ipairs(FindAllOf("DeferredTeleportDriver") or {}) do
            if valid(d) and try(function() return d.IsRunning end) == true and vmOwnDriver(d, pcwA, addr) then running = true end
        end
        if (moved or addr ~= pendingTp.oldHost) and not running then
            pendingTp.arrivedAt, pendingTp.warpMoved = os.clock(), true
            log("group teleport: the host arrived through the purple Mistle" .. (moved and " (moved)" or " (new character)"))
        elseif not moved and not running and addr == pendingTp.oldHost and os.clock() - pendingTp.at > 8 then
            log("group teleport: the purple Mistle did not teleport the host within 8 s -> guests let go, their screens come back")
            voteSendAll("CoopTeleportCancel")
            pendingTp = nil
            return
        end
    end
    -- arrived: CoopNative saw the characters re-spawn, and the host's pawn is a new one (the address alone changed during loading)
    -- (11-27) chain follow: the guests come only once we have had control of our new character for 1 s (never to a cutscene spot)
    if iniHas("chain_follow=1") and (pendingTp.chain or pendingTp.memend) then
        if not hostInControl(1.0) and not pendingTp.forceBring then return end
        pendingTp.arrivedAt = pendingTp.arrivedAt or os.clock()
        pendingTp.oldHost = -1
        pendingTp.newSeenAt = pendingTp.newSeenAt or (os.clock() - 3)
        pendingTp.finishedAt = pendingTp.finishedAt or (os.clock() - 2)
        if not pendingTp.ctlLogged then pendingTp.ctlLogged = true; log("chain follow: we have control of our new character -> bringing the guests") end
        -- a short fade on their side first, so his arrival hold covers the new character until his levels are there
        if pendingTp.chain and not pendingTp.fadeAt then
            pendingTp.fadeAt = os.clock()
            -- (11-27 10:58 owner: "really awkward for him to have that spawn effect on him right after the boss fight") a guest who is
            -- already within 40 m of us is un-parked where he is at the bring (no fade, no new character); only the others get the fade
            local hp = try(function() return localPC().Pawn end)
            local hl = valid(hp) and try(function() return hp:K2_GetActorLocation() end)
            pendingTp.near = {}
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then
                    local g = try(function() return c.Pawn end)
                    local gl = valid(g) and try(function() return g:K2_GetActorLocation() end)
                    local near = hl and gl and ((hl.X - gl.X) ^ 2 + (hl.Y - gl.Y) ^ 2 + (hl.Z - gl.Z) ^ 2) < 4000 * 4000
                    pendingTp.near[name(c)] = near and true or false
                    if not near then
                        pcall(function() c:ClientMessage("CoopFadeMode:" .. (iniHas("tp_loading=1") and "64" or "48"), FName("None"), 0) end)
                        pcall(function() c:ClientMessage("CoopTeleportFade", FName("None"), 0) end)
                    end
                end
            end
            return
        end
        if pendingTp.chain and os.clock() - pendingTp.fadeAt < 0.6 then return end
    end
    local arrived = pendingTp.arrivedAt and addr and (addr ~= pendingTp.oldHost or pendingTp.warpMoved)
    if not arrived then return end
    pendingTp.newSeenAt = pendingTp.newSeenAt or os.clock()
    if os.clock() - pendingTp.newSeenAt < 3 then return end   -- let the host's area finish loading
    if arrHold then return end   -- (arrival_hold) the guests come once the host's area has settled
    -- Home Base and leaving it: not before the levels are there, or he falls (and a new character while levels stream is the likely cause of the 11-07 08:55 crash)
    if os.clock() < hbUntil and not hbReady then return end
    if hbLeave and not hbGuestStage and os.clock() - pendingTp.newSeenAt < 25 then return end
    if pendingTp.memend then
        -- 2026-11-05: "can move" came 2 s into the final cutscene (it does not block move input): the guest spawned into the host's
        -- cutscene with the join message. The game's own report of the finished scene is the real end.
        if not pendingTp.finishedAt or os.clock() - pendingTp.finishedAt < 2 then return end
        log("group teleport: the final cutscene finished -> bringing the guests")
        memendBring = true
    end
    local cfHome = iniHas("chain_follow=1") and (pendingTp.chain or pendingTp.memend) and hbInBase()
    local cfB = iniHas("chain_follow=1") and (pendingTp.chain or pendingTp.memend)
    pendingTp = nil
    if cfHome and os.clock() >= hbUntil then hbUntil = os.clock() + 1; log("chain follow: we are in Home Base -> his character is moved, not re-created (Home Base rule)") end
    -- Home Base (2026-11-06): RequestPlayerSpawn gave his new character a teleport driver that hung for good (state 7, no level to wait for: the
    -- host had already loaded everything), with the host behind a loading screen. Move his existing character instead, as the memory
    -- follow does: no driver. His PC loads Home Base itself; he hovers until his geometry is there (CoopHB -> hbWatch on his side).
    if os.clock() < hbUntil and not hbLeave then
        local hp2 = try(function() return mine:K2_GetActorLocation() end)
        local hr2 = try(function() return mine:K2_GetActorRotation() end)
        local right2 = try(function() return mine:GetActorRightVector() end)
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end) or nil
            if valid(g) and hp2 and right2 then
                local sd = ptSide(c)
                local to = { X = hp2.X + right2.X * 150 * sd, Y = hp2.Y + right2.Y * 150 * sd, Z = hp2.Z + 5 }
                pcall(function() c:ClientMessage(string.format("CoopHBAt:%.1f,%.1f,%.1f", to.X, to.Y, to.Z), FName("None"), 0) end)
                local ok, moved = pcall(function() return g:K2_TeleportTo(to, hr2 or { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                log("hb: " .. name(g) .. " moved next to the host (no new character) -> " .. tostring(ok) .. ", answer " .. tostring(moved))
                hbRelease = os.clock() + 2
                -- (11-06 09:10: with this the host stayed on a loading screen and the guest floated; off until understood)
                if iniHas("hb_base_mode=1") then
                    local okb, eb = pcall(function() helper:SetRestrictedActionInBaseInfoHost(g, hbBaseInfo()) end)
                    log("hb: Home Base mode on " .. name(g) .. " -> " .. (okb and "ok" or ("ERROR " .. tostring(eb):sub(1, 120))))
                    hbApplyLook(helper, g)
                end
            end
        end
        return
    end
    -- by remote controller: right after the teleport the host's old pawn still exists and was taken for a guest (spawned twice)
    local n = 0
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            local p = try(function() return c.Pawn end)
            local isPlayer = valid(p) and name(p):find("BP_Player_C", 1, true) ~= nil
            if isPlayer and not try(function() return helper:IsDeath(p) end) then
                -- leaving Home Base (owner 11-07): he went through the spawn effect twice; he is behind his fade there, which then lifts from black
                local dd = nil
                if cfB then
                    local a, b = try(function() return p:K2_GetActorLocation() end), try(function() return mine:K2_GetActorLocation() end)
                    dd = a and b and ((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) or nil
                end
                if cfB and dd and dd < 4000 * 4000 then
                    -- (11-27) un-parked where he is: no new character, no appear effect (he was already with us)
                    if dd > 500 * 500 then
                        local hl, right = try(function() return mine:K2_GetActorLocation() end), try(function() return mine:GetActorRightVector() end)
                        local sd = ptSideChar(p)
                        if hl and right then pcall(function() p:K2_TeleportTo({ X = hl.X + right.X * 150 * sd, Y = hl.Y + right.Y * 150 * sd, Z = hl.Z + 5 }, mine:K2_GetActorRotation()) end) end
                    end
                    local gm = try(function() return p.CharacterMovement end)
                    if valid(gm) then pcall(function() gm:SetMovementMode(1, 0) end) end
                    log(string.format("chain follow: %s un-parked where he is (%.0f m from us, no new character)", name(p), math.sqrt(dd) / 100))
                    n = n + 1
                elseif respawnGuest(helper, p, mine, (not cfB) and not hbLeave and not iniHas("tp_anim=1")) then
                    oldPawns[#oldPawns + 1] = { p = p, n = name(p), at = os.clock() }
                    n = n + 1
                end
            elseif not isPlayer and memendBring then
                -- 2026-11-05: at the end of the final cutscene his character was gone ("0 guests brought") and he stayed out of bounds until
                -- the host's rest: the spawn works from the controller alone, as at a rest
                log("group teleport: guest has no character -> spawning him next to the host")
                if respawnGuest(helper, nil, mine, true) then n = n + 1 end
            end
        end
    end
    log("group teleport: " .. n .. " guest(s) brought to the host")
    if n > 0 and iniHas("hp_refill=1") and not memendBring then
        local old = {}
        for _, e in ipairs(oldPawns) do if os.clock() - e.at < 3 then old[e.n] = true end end
        hpRefill = { untilT = os.clock() + 10, done = {}, first = {}, old = old }
    end
    if n > 0 and iniHas("tp_anim=1") then
        tpaWatch = { at = os.clock(), old = {}, due = {} }
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end)
            local a = valid(g) and try(function() return g:GetAddress() end)
            if a then tpaWatch.old[a] = true end
        end
    end
    if hbLeave then hbBrought, hbBroughtAt, hbGuestFloor = true, os.clock(), false; pcall(ptClear, "hbFloor") end
    memendBring = false
end
-- memory state on the host (set by the scene relay): memHostOn while the memory runs; memFollowAt = a host skip to follow;
-- memRespawnAt = a guest character removed during the memory, to be spawned again next to the host
local memHostOn, memFollowAt, memRespawnAt = false, nil, nil
local memWalkSince = nil
local function keepDying(rested)
    local list = {}
    local gs = appGS()
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local sm = FindFirstOf("AppSessionManager")
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    local function alive(p) return valid(p) and not try(function() return helper:IsDeath(p) end) and not try(function() return helper:IsDying(p) end) end
    if not iniHas("boss_keep=0") and valid(gs) and try(function() return gs.BossAreaState end) == 2 and valid(sm) and try(function() return sm:IsOnlineMultiplay(gs) end) then
        local ps = {}
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do if valid(p) then ps[#ps + 1] = p end end
        for _, p in ipairs(ps) do
            local otherAlive = false
            for _, q in ipairs(ps) do if q ~= p and name(q) ~= name(p) and alive(q) then otherAlive = true end end
            local a = try(function() return p:GetAddress() end)
            if a and otherAlive then list[#list + 1] = string.format("%X", a) end
        end
    end
    if iniHas("keep_dying=1") and valid(gs) and valid(sm) and try(function() return sm:IsOnlineMultiplay(gs) end)
        and valid(mine) and name(mine):find("BP_Player_C", 1, true) then
        local others = {}
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and name(p) ~= name(mine) then others[#others + 1] = p end
        end
        if isHost then
            if alive(mine) then
                for _, p in ipairs(others) do
                    local a = try(function() return p:GetAddress() end)
                    if a then list[#list + 1] = string.format("%X", a) end
                    local vz = try(function() return p:GetVelocity().Z end)
                    if a and type(vz) == "number" and vz < -1200 then guestFallAt[a] = os.clock() end
                end
            end
        else
            local hostAlive, hostPawn = false, nil
            for _, p in ipairs(others) do if alive(p) then hostAlive, hostPawn = true, p end end
            local a = try(function() return mine:GetAddress() end)
            if hostAlive and a then list[#list + 1] = string.format("%X", a) end
            -- a new pawn after the host's respawn: clear our true-death marker
            local tdm = trueDeadAddr()
            if tdm and a and tdm ~= a and alive(mine) then
                sawOwnTrueDeath = false
                local f = io.open(TRUEDEAD_PATH, "w"); if f then f:write("0"); f:close() end
                log("keep dying: new pawn after a true death, marker cleared")
            end
            -- revived after a true death (the host rested): our game moves our own pawn, so teleport next to the host here
            local td = trueDeadAddr()
            if td and td == a and alive(mine) and valid(hostPawn) then
                local ok = pcall(function()
                    local loc = hostPawn:K2_GetActorLocation()
                    local rot = hostPawn:K2_GetActorRotation()
                    local right = hostPawn:GetActorRightVector()
                    local sd = ptMySide()   -- (12-10) our own side beside the host (the host's roster slot)
                    mine:K2_TeleportTo({ X = loc.X + right.X * 150 * sd, Y = loc.Y + right.Y * 150 * sd, Z = loc.Z + 50 }, { Pitch = 0, Yaw = rot.Yaw, Roll = 0 })
                end)
                local f = io.open(WIN64 .. "\\plugins\\CoopNative.truedead", "w")
                if f then f:write("0"); f:close() end
                log("keep dying: revived after a true death -> teleport next to the host " .. (ok and "ok" or "FAILED"))
                makeVisible(helper, mine, "guest")
            end
        end
    end
    if isHost then
        pcall(fsHostIn)   -- the guest's "menu open" (kind 15) comes this way, also outside Home Base
        if hostGuestMenuAt and os.clock() - hostGuestMenuAt < 600 then
            -- (12-10, party framework) with sender-known reports: only the characters of guests whose menu is open
            local openPs = {}
            for k, r in pairs(ptRep.menu or {}) do
                local c = ptCtl(k)
                local ps = c and r.at and os.clock() - r.at < 600 and try(function() return c.PlayerState:GetAddress() end)
                if ps then openPs[ps] = true end
            end
            local anyOpen = next(openPs) ~= nil
            if anyOpen then
                local matched = false
                for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
                    local qps = valid(q) and try(function() return q.PlayerState:GetAddress() end)
                    if qps and openPs[qps] then matched = true; break end
                end
                if not matched then anyOpen = false end
            end
            for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
                local a = valid(p) and p ~= mine and try(function() return p:GetAddress() end)
                local pps = anyOpen and valid(p) and try(function() return p.PlayerState:GetAddress() end) or nil
                if a and a ~= try(function() return mine:GetAddress() end) and (not anyOpen or (pps and openPs[pps])) then
                    local s = string.format("%X", a)
                    for i = #list, 1, -1 do if list[i] == s then table.remove(list, i) end end
                    table.insert(list, 1, s)
                end
            end
        end
    end
    if not isHost and guestMenuOpenAt and os.clock() - guestMenuOpenAt < 600 and valid(mine) then
        local a = try(function() return mine:GetAddress() end)
        if a then
            local s = string.format("%X", a)
            for i = #list, 1, -1 do if list[i] == s then table.remove(list, i) end end
            table.insert(list, 1, s)
        end
    end
    local line = #list > 0 and table.concat(list, " ") or "0"
    if line ~= lastProtect then
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.protect", "w")
        if f then f:write(line); f:close() end
        lastProtect = line
        log("keep dying: protect " .. line)
    end
    -- remove dissolved pawns a few seconds after their replacement was spawned
    for i = #oldPawns, 1, -1 do
        local e = oldPawns[i]
        if os.clock() - e.at > 5 then
            if valid(e.p) then
                local ok = pcall(function() e.p:K2_DestroyActor() end)
                log("keep dying: removed the dissolved " .. e.n .. " " .. (ok and "ok" or "FAILED"))
            end
            table.remove(oldPawns, i)
        end
    end
    -- host: after a true death the dying pawn could still be revived by the partner (IsNeverRevive is not asked, session 8) and it
    -- has dissolved anyway: remove it 3 s after the true death; the guest spectates without a pawn until our next rest
    local td, tdSrc = trueDeadAddr()
    if not td then tdSeen = {} end
    if isHost and td and line ~= "0" then
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            local a = valid(p) and name(p) ~= name(mine) and try(function() return p:GetAddress() end)
            if a and a == td then
                -- 2026-10-28 10:44: Io revived him 2 s after the true death and the removal (then 3 s) deleted his living, controlled
                -- pawn: his game crashed. Remove only a pawn that is still down, almost at once, and detach his controller first.
                local down = try(function() return helper:IsDying(p) end) or try(function() return helper:IsDeath(p) end)
                local st = tdSeen[a]
                if not st then st = { at = os.clock(), down = down }; tdSeen[a] = st end
                local function cancel(why)
                    tdSeen[a] = nil
                    local f = io.open(TRUEDEAD_PATH, "w"); if f then f:write("0"); f:close() end
                    log("keep dying: " .. name(p) .. " " .. why)
                end
                -- session 9: a death request while standing (source T) is an enemy hit (he goes down right after; his true death
                -- comes when the revive window runs out) or a fall (vanilla kills at once; the veto left him standing at the bottom)
                local fall = false
                if tdSrc == "T" then
                    -- a fall only if we saw him falling fast just before; a hit that takes longer to put him down waits
                    local fell = guestFallAt[a] and st.at - guestFallAt[a] < 4
                    -- a fall can also leave him down (session 9: Io revived him in a pit), so after a fast fall "down" is a fall
                    -- death too, at once; standing, wait 1.5 s as before
                    if down and not fell then cancel("went down after the hit; true death when his revive window runs out")
                    elseif fell and (down or st.dissolveAt or os.clock() - st.at > 1.5) then
                        -- owner, session 9: vanishing on impact looked wrong; play the game's dissolve first (both PCs), then remove
                        if not st.dissolveAt then
                            st.dissolveAt = os.clock()
                            -- (2026-10-30: Death:Multicast_MigrationToDeath(true) here changed nothing visible on the guest and
                            --  made his pawn count as revived -> no removal, no respawn at the host's rest; removed again)
                            local okd = pcall(function() p:Multicast_SetEnableDisappearExpression(true) end)
                            log("keep dying: fall death of " .. name(p) .. " -> dissolve " .. tostring(okd) .. ", body removed in 2.5 s")
                        elseif os.clock() - st.dissolveAt > 2.5 then fall = true end
                    elseif not fell and os.clock() - st.at > 10 then cancel("death request without going down or falling; ignored") end
                elseif not down then
                    cancel("was revived before the body was removed; true death cancelled")
                end
                if fall or (tdSrc ~= "T" and tdSeen[a] and down and st.down) then
                    if fall or os.clock() - st.at > 0.5 then
                        local un = false
                        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                            if valid(c) and not try(function() return c:IsLocalController() end) and try(function() return name(c.Pawn) end) == name(p) then
                                un = pcall(function() c:UnPossess() end)
                            end
                        end
                        local ok = pcall(function() p:K2_DestroyActor() end)
                        log("keep dying: " .. (fall and "fall death" or "true death") .. " of " .. name(p) .. " -> unpossess " .. tostring(un) .. ", body removed " .. (ok and "ok" or "FAILED") .. "; back on the host's next rest")
                        pendingRespawn = true
                        -- 2026-11-03: during the memory a follow teleport landed him over no ground (the host was still moving to the
                        -- next part), he died and stayed "gone" until a rest: in the memory he is spawned next to the host again
                        if memHostOn then memRespawnAt = os.clock() + 3; log("keep dying: in the memory -> respawn next to the host in 3 s") end
                        tdSeen[a] = nil
                        local f = io.open(TRUEDEAD_PATH, "w"); if f then f:write("0"); f:close() end
                    end
                end
            end
        end
    end
    if rested and isHost and pendingRespawn and valid(mine) then
        pendingRespawn = false
        respawnGuest(helper, nil, mine, true)
        local f = io.open(TRUEDEAD_PATH, "w"); if f then f:write("0"); f:close() end
    end
    if not rested or not isHost or line == "0" then return end
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        -- a guest whose revive window ran out has dissolved (a material effect that the flags do not undo, session 8): give him a
        -- fresh pawn next to us with the game's appear sequence (owner's idea), like loading in; his death sequence never started
        -- (keep_dying), so the input lock that broke this route before should not come back
        if valid(p) and name(p) ~= name(mine) and td and td == try(function() return p:GetAddress() end) then
            respawnGuest(helper, p, mine, true)
            oldPawns[#oldPawns + 1] = { p = p, n = name(p), at = os.clock() }
            local f = io.open(TRUEDEAD_PATH, "w"); if f then f:write("0"); f:close() end
        elseif valid(p) and name(p) ~= name(mine) and try(function() return helper:IsDying(p) end) then
            local max = try(function() return helper:GetMaxHealth(p) end)
            local ok = type(max) == "number" and pcall(function() helper:SetHealth(p, max) end)
            local tp = pcall(function()
                local loc = mine:K2_GetActorLocation()
                local rot = mine:K2_GetActorRotation()
                local right = mine:GetActorRightVector()
                local sd = ptSideChar(p)
                p:K2_TeleportTo({ X = loc.X + right.X * 150 * sd, Y = loc.Y + right.Y * 150 * sd, Z = loc.Z + 50 }, { Pitch = 0, Yaw = rot.Yaw, Roll = 0 })
            end)
            log("keep dying: host rested -> " .. name(p) .. " set to full health (" .. tostring(max) .. ") " .. (ok and "ok" or "FAILED") .. ", teleport " .. (tp and "ok" or "FAILED"))
            makeVisible(helper, p, "host")
        end
    end
end

-- Names for the native trace (trace_death=1): CoopNative logs only object/class addresses. Every 10 s log the addresses of the
-- objects that appear in a death (fade component, controllers, player pawns) and of their classes, when they change.
local lastWho = ""
local function whoIsWho()
    if not iniHas("trace_death=1") then return end
    local parts = {}
    for _, cls in ipairs({ "BP_FadeUIComponent_C", "ActionPlayerController_C", "BP_Player_C", "WDT_FadeScreen_C", "WDT_DeathParts_C" }) do
        for _, o in ipairs(FindAllOf(cls) or {}) do
            if valid(o) then
                local a = try(function() return o:GetAddress() end)
                local c = try(function() return o:GetClass():GetAddress() end)
                if a then parts[#parts + 1] = string.format("%s=0x%X(class 0x%X)", name(o), a, c or 0) end
            end
        end
    end
    local line = table.concat(parts, " ")
    if line ~= lastWho then lastWho = line; log("WHO " .. line) end
end
local whoTick = 0

-- R6 (guest rest): open the Mistle menu without the vanilla rest, which changes the Mistle actor and asserted on a guest
-- (CheckPointBase.cpp:850). Command file plugins\\CoopProbe.cmd, read every 0.2 s and deleted: "openmenu" (Open), "openmenu2"
-- (OpenTopMenu), "closemenu". Used first to validate on the host, solo.
local PROBE_CMD = WIN64 .. "\\plugins\\CoopProbe.cmd"
local function checkpointMenuClass()
    local path = "/Game/UserInterface/CheckPointMenu/WDT_CheckpointMenu.WDT_CheckpointMenu_C"
    local cls = StaticFindObject(path)
    if not valid(cls) then pcall(function() cls = LoadAsset(path) end) end
    return valid(cls) and cls or nil
end
local function openCheckpointMenu(variant)
    local cp = FindFirstOf("BP_CheckpointUIComponent_C")
    local cls = checkpointMenuClass()
    if not valid(cp) then log("menu: no BP_CheckpointUIComponent_C"); return false end
    local none = FName("None")
    local ok, r
    if variant == 2 then
        ok, r = pcall(function() return cp:OpenTopMenu(FName("CheckPointRootMenu"), cls, 0, true, none, none, 0, "", 0) end)
    else
        ok, r = pcall(function() return cp:Open(none, none, 0, none, cls) end)
    end
    log("menu: " .. (variant == 2 and "OpenTopMenu" or "Open") .. " on " .. name(cp) .. " (class " .. tostring(cls and name(cls)) .. ") -> " ..
        (ok and ("returned " .. tostring(r)) or ("ERROR " .. tostring(r):sub(1, 140))))
    return ok and r
end
-- Guest rest (guest_rest=1): CoopNative skipped the vanilla rest on our E press and wrote CoopNative.restreq; open our Mistle
-- menu and try to refill our health (the host owns it; logged whether it sticks).
local RESTREQ = WIN64 .. "\\plugins\\CoopNative.restreq"
local healCheck
local menuWatch, lastMenuState, menuClosedAt = false, nil, nil   -- declared before guestRestRequest sets it (a later local was a different variable)
-- Entries of the guest's Mistle menu that must not be used (owner, session 8): switching partners put him on a permanent loading
-- screen, and a teleport would pull him away from the host (group teleport with a vote comes later). Their widgets, in screen order:
-- PieceLevelup, PieceLernKetsugi, ..._C_2 storage, ..._C_3 teleport, ..._C_7 switch partner, ..._C_4 presents, PieceTutorialStart,
-- PieceQuitGame. Disabled for 3 s after the menu opens (the menu may set its entries while opening).
local GUEST_MENU_DISABLED = { ["WDT_CommonListTextPiece_C_7"] = "switch partner" }   -- teleport stays open for the later vote
local disableUntil, disabledLogged = 0, false
local function disableGuestMenuEntries()
    if os.clock() > disableUntil then return end
    for _, w in ipairs(FindAllOf("WDT_CommonListTextPiece_C") or {}) do
        local n = valid(w) and name(w)
        local full = n and GUEST_MENU_DISABLED[n] and try(function() return w:GetFullName() end) or ""
        if full:find("Transient", 1, true) and full:find("WDT_CheckpointMenu_C", 1, true) then
            pcall(function() w:SetIsEnabled(false) end)
            if not disabledLogged then log("guest rest: menu entry " .. GUEST_MENU_DISABLED[n] .. " disabled"); disabledLogged = true end
        end
    end
end
-- Item 8 (2026-10-30): group teleport fade on the guest. When the host's character is replaced while it was alive (the host
-- teleported; his characters are re-spawned at the target) and the new one stands more than 30 m from the old spot (cutscenes and
-- the memory also re-spawn him, but close by) our screen gets the game's teleport fade, lifted once our own character
-- has been replaced too (group respawn next to the host), 1.5 s later, or after 25 s. CoopNative runs it on the game thread.
local tpfHost, tpfHostAlive, tpfMine, tpfOnAt, tpfMineAt = nil, false, nil, nil, nil
local tpfHostPos, tpfWaitFrom, tpfWaitAt = nil, nil, nil   -- (unused since v2)
-- v2 (owner 21:1x: the fade came only after the jank, and once his screen went dark for 5 s while standing): the host sends
-- ClientMessage("CoopTeleportFade") at the start of its teleport; the distance trigger is gone
local tpfMessageAt = nil
tpfCancelAt = nil
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text == "CoopTeleportFade" then tpfMessageAt = os.clock() end
        if text == "CoopTeleportCancel" then tpfCancelAt = os.clock() end
        if text == "CoopWhereCheck" then grWhereAt = os.clock(); grWhereQuiet = nil; log("guest restore: the host moved next to us -> it asks where our own character is (after the scene)") end
        if text == "CoopRestoreWait" then grWaitAt = os.clock(); grStable = nil; log("guest restore: the host moved us with its own move -> reporting once our levels are loaded") end
        if text and text:sub(1, 10) == "CoopPlace:" then
            local px, py, pz, pyaw = text:match("^CoopPlace:(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+)")
            if px then
                placeWant = { x = tonumber(px), y = tonumber(py), z = tonumber(pz), yaw = tonumber(pyaw), at = os.clock() }
                log("joint move: the host put our character at " .. px .. "," .. py .. "," .. pz .. " -> ours goes there too")
            end
        end
        if text and text:sub(1, 12) == "CoopUnstuck:" then
            local uc, un = text:match("^CoopUnstuck:(%d+):(%d+)")
            if uc then pcall(unstuckAnswer, tonumber(uc), tonumber(un)) end
        end
        if text and text:sub(1, 9) == "CoopMark:" and jkMarkWant then jkMarkWant[#jkMarkWant + 1] = { tag = text:sub(10), from = "the host's PC" } end
        if text == "CoopArriveGo" and iniHas("arrival_sync=1") then pcall(arrGo, 0); log("arrival gate: the host says GO -> our loading screen lifts") end
        if text and text:find("^CoopMemSeq:") then
            local t = {}
            for n in text:sub(12):gmatch("[^,]+") do t[#t + 1] = n end
            rsSeqWant = { names = t, at = os.clock() }
            log("restoration sync: the host's memory played " .. table.concat(t, ", ") .. " at its start -> checked here once our memory runs")
        end
        if text == "CoopMemModeEnd" or (text and text:find("^CoopMemMode:")) then pcall(rsModeIn, text) end
        if text and text:find("^CoopFlowEnd:") then rsFlowEnd = { cls = text:sub(13), at = os.clock() }; log("restoration sync: the host's " .. text:sub(13) .. " has ended") end
        if text and text:find("^CoopRestoreSync:") then rsMemName = text:sub(17); text = "CoopRestoreSync" end
        if text == "CoopRestoreSync" then
            if iniHas("restore_sync=1") and iniHas("arrival_sync=1") then pcall(rsyncGuestStart)
            else log("restoration sync: the host's memory starts, but restore_sync=1 / arrival_sync=1 is not set here -> no gate") end
        end
        local inm, inp, inb = nil, nil, nil
        if text then inm, inp, inb = text:match("^CoopIntro:([^:]+):([%d%.]+):?(.*)$") end
        if inm and iniHas("memory_intro_guest=1") then pcall(introGuestStart, inm, tonumber(inp), inb) end
        local tps, tpn = nil, nil
        local tpt, tpp = nil, nil
        if text then tps, tpn, tpt = text:match("^CoopTalkPt:([^:]+):([^:]*):?(.*)$") end
        if tpt then local a, b = tpt:match("^([^:]*):(.*)$"); if a then tpt, tpp = a, b end end
        if tps then pcall(sgGuestHold, tps, tpn, tpt, tpp) end
        local bts, btp = nil, nil
        if text then bts, btp = text:match("^CoopTalkBoot:([^:]+):(.+)$") end
        if bts then sgBootQueue = { sym = bts, path = btp, at = os.clock() }; log("story gate: the host's game started the scene of " .. bts .. " on its own -> ours starts it once we have arrived") end
        local imv = text and text:match("^CoopIntroMesh:(.+)$")
        if imv and iniHas("memory_intro_guest=1") then pcall(introMeshFromHost, imv) end
        local flowPath = text and text:match("^CoopFlow:(.+)$")
        if flowPath and rsMemAt and os.clock() - rsMemAt < 1800 then pcall(rsEndHoldStart, "the host's scene after the memory started") end
        if flowPath and iniHas("story_scene_share=1") then
            flowQueue[#flowQueue + 1] = { path = flowPath, at = os.clock() }
            flowHostSeenAt[flowPath:match("%.([^%.]+)$") or flowPath] = os.clock()
            if #sgHolds > 0 then sgSceneRel = { cls = flowPath:match("%.([^%.]+)$") or flowPath, at = os.clock() } end
            log("story scene: the host started " .. (flowPath:match("%.([^%.]+)$") or flowPath))
        end
        local busy = text and text:match("^CoopBusy:(%d)$")
        if busy then vmCmd("otherbusy " .. busy); hostBusyV, hostBusyAt = tonumber(busy), os.clock() end
    end)
end)
local function tpfadeSend(ctx, on)
    return tpfadeSendG(ctx, on)
end
function tpfadeSendG(ctx, on)
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if not c then return false end
    c:write(string.format("tpfade %X %d%s\n", ctx, on and 1 or 0, tpUsageArg())); c:close()
    return true
end
-- 2026-11-05: at the final cutscene his scene started on time, but under this fade, which lifted only when his new character stood
-- next to the host, 6 s later (owner: "not synced"). The game's own reports say when the scene starts: lift the fade when both are in.
tpfReady = {}
pcall(function()
    RegisterHook("/Script/Extensions.ScenarioPlayerComponent:MulticastSetReadyToPlay", function(ctx, b)
        local v = try(function() return b:get() end)
        if v ~= nil then tpfReady[v and "host" or "guest"] = true end
        if iniHas("story_scene_share=1") then log("handshake: MulticastSetReadyToPlay(" .. tostring(v) .. ") on " .. tostring(try(function() return name(ctx:get()) end))) end
    end)
    RegisterHook("/Script/Extensions.ScenarioPlayerComponent:ServerSetReadyToPlay", function(ctx, b)
        if iniHas("story_scene_share=1") then
            log("handshake: ServerSetReadyToPlay(" .. tostring(try(function() return b:get() end)) .. ") on " .. tostring(try(function() return name(ctx:get()) end)))
        end
    end)
end)
local function arrivalTick(helper)
    local r = arrRec
    if not r or os.clock() < r.next then return end
    local dt = os.clock() - r.at
    if dt > 6 or not valid(r.p) then
        log(string.format("arrival: %s recorded for %.1f s", r.n, dt)); arrRec = nil; return
    end
    r.next = os.clock() + 0.25
    local loc = try(function() return r.p:K2_GetActorLocation() end)
    local cm = try(function() return r.p.CharacterMovement end)
    local mode = valid(cm) and try(function() return cm.MovementMode end)
    local vz = valid(cm) and try(function() return cm.Velocity.Z end)
    local hl = try(function() return helper:GetHealth(r.p) end)
    local sig = tostring(mode) .. "|" .. tostring(hl)
    local z = loc and loc.Z or 0
    if sig ~= r.sig or math.abs(z - (r.z or z)) > 30 or r.sig == nil then
        r.sig, r.z = sig, z
        log(string.format("arrival: +%.2f s %s z %.0f mode %s vz %s health %s of %s", dt, r.n, z, tostring(mode), vz and string.format("%.0f", vz) or "?", tostring(hl),
            tostring(try(function() return helper:GetMaxHealth(r.p) end))))
    end
end
local function guestTeleportFade()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local mineName = valid(mine) and name(mine) or nil
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    -- (12-10, party framework) with two guests there are two other characters: the game's own host lookup first
    local host = ptMulti() and hostCharacter() or nil
    if not valid(host) then
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and name(p) ~= mineName then host = p end
        end
    end
    local hostName = valid(host) and name(host) or nil
    pcall(arrivalTick, helper)
    if tpfCancelAt then
        -- (kit 256) the host dropped its teleport (a purple Mistle that did not go, or no arrival): screen back, hold off, now
        tpfCancelAt = nil
        local ctxc = valid(mine) and try(function() return mine:GetAddress() end)
        if not ctxc and valid(pc) then ctxc = try(function() return pc:GetAddress() end) end
        local cmc = valid(mine) and try(function() return mine.CharacterMovement end) or nil
        if valid(cmc) and try(function() return cmc.MovementMode end) == 5 then pcall(function() cmc:SetMovementMode(3, 0) end) end
        local lifted = ctxc and tpfadeSend(ctxc, false)
        log("teleport fade: the host dropped its teleport -> our screen comes back (" .. tostring(lifted) .. ")")
        tpfOnAt, tpfMineAt, tpfMessageAt, tpHoldOn = nil, nil, nil, nil
    end
    if tpHoldOn and not tpfOnAt and memEndHoldUntil and os.clock() < memEndHoldUntil then
        local hl = valid(host) and try(function() return host:K2_GetActorLocation() end)
        local ml = valid(mine) and try(function() return mine:K2_GetActorLocation() end)
        local near = hl and ml and ((hl.X - ml.X) ^ 2 + (hl.Y - ml.Y) ^ 2 + (hl.Z - ml.Z) ^ 2) < 1500 * 1500
        if not near then
            if not memEndHoldLogged then memEndHoldLogged = true; log("teleport hold: memory end -> kept in the air until the host brings us (it does that after its scene)") end
        else
            memEndHoldUntil, memEndHoldLogged = nil, nil
            log("teleport hold: memory end -> we are next to the host, let go")
        end
    end
    if tpHoldOn and not tpfOnAt and not (memEndHoldUntil and os.clock() < memEndHoldUntil) then
        if mineName == tpHoldOn then
            local cmr = valid(mine) and try(function() return mine.CharacterMovement end) or nil
            if valid(cmr) and try(function() return cmr.MovementMode end) == 5 then pcall(function() cmr:SetMovementMode(3, 0) end) end
            log("teleport hold: our screen came back with the old character still held -> let go")
        end
        tpHoldOn = nil
    end
    if tpfOnAt then
        if mineName and mineName ~= tpfMine and not tpfMineAt then tpfMineAt = os.clock() end
        local hbFlowNow = os.clock() < hbUntil or hbLeave or hbEnterAt ~= nil
        if iniHas("tp_hold=1") and mineName and mineName == tpfMine and not hbFlowNow and os.clock() - tpfOnAt >= 1.2 then
            local cmh = valid(mine) and try(function() return mine.CharacterMovement end) or nil
            if valid(cmh) then
                local mode0 = try(function() return cmh.MovementMode end)
                if mode0 ~= 5 then
                    pcall(function() cmh:StopMovementImmediately() end)
                    pcall(function() cmh:SetMovementMode(5, 0) end)
                end
                if tpHoldOn ~= mineName then
                    tpHoldOn = mineName
                    local hp = try(function() return mine:K2_GetActorLocation() end)
                    local hl = try(function() return helper:GetHealth(mine) end)
                    log(string.format("teleport hold: our old character %s held in the air until the new one comes (z %s, was mode %s, health %s)", mineName,
                        hp and string.format("%.0f", hp.Z) or "?", tostring(mode0), tostring(hl)))
                end
                tpHoldLastHp = try(function() return helper:GetHealth(mine) end) or tpHoldLastHp
            end
        end
        if tpHoldOn and mineName ~= tpHoldOn then
            log(string.format("teleport hold: our new character %s is here -> the hold ends (old character's last health %s, new %s of %s)", tostring(mineName),
                tostring(tpHoldLastHp), tostring(try(function() return helper:GetHealth(mine) end)), tostring(try(function() return helper:GetMaxHealth(mine) end))))
            tpHoldLastHp = nil
            tpHoldOn = nil
        end
        if mineName and mineName ~= tpfMine and valid(mine) and (not arrRec or arrRec.n ~= mineName) then
            arrRec = { n = mineName, p = mine, at = os.clock(), next = 0, sig = nil }
        end
        local scene = (tpfReady.host and tpfReady.guest) or (hbReady and os.clock() < hbUntil)
        local leaving = hbLeave and os.clock() < hbUntil and not (hbReady and tpfMineAt and os.clock() - tpfMineAt > 1.5)
        local entering = hbEnterAt and os.clock() - hbEnterAt < 40 and not (hbReady and hbPlacedAt and os.clock() - hbPlacedAt > 1)
        if not entering then hbEnterAt = nil end
        leaving = leaving or entering
        local gate = iniHas("tp_gate=1")
        local done = not leaving and (scene or (tpfMineAt and os.clock() - tpfMineAt > 1.5) or os.clock() - tpfOnAt > (gate and 110 or 25))
        if done and gate and not scene and os.clock() - tpfOnAt <= 110 then
            local ml = valid(mine) and try(function() return mine:K2_GetActorLocation() end)
            local okg, stg = tgCheck("guest", ml)
            if not okg then
                done = false
                if stg ~= tpfGateLast then tpfGateLast = stg; log("teleport fade: waiting for the levels under us: " .. stg) end
            elseif tpfGateLast then
                log("teleport fade: the levels under us are loaded and shown")
                tpfGateLast = nil
            end
        end
        local held = valid(mine) and try(function() return mine.CharacterMovement.MovementMode end) == 5
        if done and held and not (tpfReady.host and tpfReady.guest) and os.clock() - tpfOnAt < 40 then
            done = false
            if not tpfHeldLogged then tpfHeldLogged = true; log("teleport fade: still held in the air -> the screen stays covered until we are let go") end
        end
        if not done then tpfHeldLogged = tpfHeldLogged and held end
        local inFlow = hbFlowAt and math.abs(hbFlowAt - tpfOnAt) < 15
        if done and inFlow and hbFreeAt and hbFreeAt > hbFlowAt and os.clock() - hbFreeAt < 0.8 then done = false end
        if done and inFlow and not (hbFreeAt and hbFreeAt > hbFlowAt) and os.clock() - tpfOnAt < 40 then
            done = false
            if not tpfFreeLogged then tpfFreeLogged = true; log("teleport fade: waiting until the host lets us go") end
        end
        local ctx = valid(mine) and try(function() return mine:GetAddress() end)
        if not ctx and valid(pc) then ctx = try(function() return pc:GetAddress() end) end
        if done and ctx and tpfadeSend(ctx, false) then
            pcall(tpMontage, mine, "finish", "our screen comes back")
            log("teleport fade: lifted (" .. (scene and "both games ready, the scene starts" or (tpfMineAt and "our new character is next to the host" or "timeout")) .. ")")
            tpfOnAt, tpfMineAt = nil, nil
        end
    elseif tpfMessageAt then
        local ctx = valid(mine) and try(function() return mine:GetAddress() end)
        if os.clock() - tpfMessageAt > 5 then tpfMessageAt = nil
        elseif ctx and tpfadeSend(ctx, true) then
            log("teleport fade: host's message -> fade")
            pcall(tpMontage, mine, "start", "the host teleports")
            tpfOnAt, tpfMine, tpfMessageAt = os.clock(), mineName, nil
            tpfReady = {}
            tpfFreeLogged = nil
        end
    elseif false then
        if tpfHost and tpfHostAlive and hostName ~= tpfHost and tpfHostPos and not tpfWaitAt then
            tpfWaitFrom, tpfWaitAt = tpfHostPos, os.clock()
        end
        if tpfWaitAt then
            local pos = valid(host) and try(function() return host:K2_GetActorLocation() end)
            if pos then
                local dx, dy, dz = pos.X - tpfWaitFrom.X, pos.Y - tpfWaitFrom.Y, pos.Z - tpfWaitFrom.Z
                local far = dx * dx + dy * dy + dz * dz > 3000 * 3000
                local ctx = valid(mine) and try(function() return mine:GetAddress() end)
                if not far then tpfWaitAt = nil
                elseif ctx and tpfadeSend(ctx, true) then
                    log(string.format("teleport fade: host character replaced by %s %.0f m away -> fade", tostring(hostName),
                        math.sqrt(dx * dx + dy * dy + dz * dz) / 100))
                    tpfOnAt, tpfMine, tpfWaitAt = os.clock(), mineName, nil
                end
            elseif os.clock() - tpfWaitAt > 8 then tpfWaitAt = nil end
        end
    end
    tpfHost = hostName
    local hp = valid(host) and try(function() return host:K2_GetActorLocation() end)
    if hp then tpfHostPos = { X = hp.X, Y = hp.Y, Z = hp.Z } end
    tpfHostAlive = valid(host) and not try(function() return helper:IsDeath(host) end) and not try(function() return helper:IsDying(host) end)
end

-- Scene relay (2026-10-30, after the Lies of P study): CoopNative appends every RequestEvent / RequestSkipEvent to
-- CoopNative.relay. Host: each line goes to the guests as ClientMessage("CoopEvent:<class>|<actor>|<event>") / ("CoopSkip").
-- Guest: his own lines are remembered (an event his game already ran is not run again); with scene_relay=1 a received event is
-- run on the actor of the same class and name (placed level actors have the same names on both PCs) and a skip is pressed on his
-- skip prompt. Without scene_relay=1 he only logs what arrives.
local relayErr = false
-- 2026-11-02 (owner): a host skip inside the memory moves the host to the next memory part; the guest stayed behind. While the
-- memory runs, a host skip pulls every guest character next to the host (K2_TeleportTo, server side; 2.5 s and 5 s after it).
function baseOf(q)
    local bm = try(function() return q.BasedMovement end)
    local b = bm and try(function() return bm.MovementBase end)
    if not valid(b) then return "none" end
    local o = try(function() return b:GetOwner() end)
    return name(b) .. "@" .. (valid(o) and name(o) or "?")
end
memBaseLogUntil, memBaseLogAt = -1000, -1000
function memoryBaseLog()
    if os.clock() > memBaseLogUntil or os.clock() - memBaseLogAt < 3 then return end
    memBaseLogAt = os.clock()
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) then
            local loc = try(function() return q:K2_GetActorLocation() end)
            local cm = try(function() return q.CharacterMovement end)
            -- (12-01, owner: "he was floating in the air at the start (although for the guest he was on the floor)") his capsule stood on the
            -- floor on the host's PC (z 100, walking): the mesh against the capsule, the character's base offset and the capsule size
            local mesh = try(function() return q.Mesh end)
            local mz = valid(mesh) and try(function() return mesh:K2_GetComponentLocation().Z end)
            local rz = valid(mesh) and try(function() return mesh.RelativeLocation.Z end)
            local bz = try(function() return q.BaseTranslationOffset.Z end)
            local cap = try(function() return q.CapsuleComponent end)
            local hh = valid(cap) and try(function() return cap:GetScaledCapsuleHalfHeight() end)
            local function f1(v) return type(v) == "number" and string.format("%.1f", v) or "?" end
            log(string.format("memory base: %s role=%s z=%s moveMode=%s base=%s | mesh z %s (rel %s, base offset %s, capsule half %s)", name(q),
                tostring(try(function() return q.Role end)), tostring(loc and math.floor(loc.Z)), tostring(valid(cm) and try(function() return cm.MovementMode end)),
                baseOf(q), f1(mz), f1(rz), f1(bz), f1(hh)))
        end
    end
end
memJumpLast = nil
local function memoryFollow()
    local pc = localPC()
    local host = valid(pc) and try(function() return pc.Pawn end) or nil
    -- (kit 252; owner 11-24: "ideally the game's call to teleport me elsewhere during the memory carries over to him as well (ofc not
    -- exactly at where im standing, but beside me)") the host moved more than 15 m within one 0.2-s tick = moved by the game -> follow
    if memHostOn and valid(host) then
        local hp0 = try(function() return host:K2_GetActorLocation() end)
        local ha = try(function() return host:GetAddress() end)
        if hp0 and memJumpLast and memJumpLast.a == ha and not memFollowAt then
            local jx, jy, jz = hp0.X - memJumpLast.X, hp0.Y - memJumpLast.Y, hp0.Z - memJumpLast.Z
            if jx * jx + jy * jy + jz * jz > 1500 * 1500 then
                memFollowAt = os.clock()
                log(string.format("memory follow: the game moved the host %.0f m at once -> the guests follow once the host stands", math.sqrt(jx * jx + jy * jy + jz * jz) / 100))
            end
        end
        memJumpLast = hp0 and { X = hp0.X, Y = hp0.Y, Z = hp0.Z, a = ha } or nil
    else memJumpLast = nil end
    local hcm = valid(host) and try(function() return host.CharacterMovement end)
    local walking = valid(hcm) and try(function() return hcm.MovementMode end) == 1
    -- 2026-11-03: pulling him over 2.5 s after a skip put him next to the host while the host was still moving to the next memory
    -- part (no ground there): he fell and died. Now the host must stand on ground for 2 s first (up to 20 s after the skip).
    if walking then memWalkSince = memWalkSince or os.clock() else memWalkSince = nil end
    -- (owner 2026-11-03: faster; 2 s -> 0.75 s. A landing over no ground is caught by the memory respawn above)
    local steady = memWalkSince and os.clock() - memWalkSince >= 0.75
    if memRespawnAt and os.clock() > memRespawnAt and steady and memHostOn then
        memRespawnAt = nil
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if respawnGuest(helper, nil, host, false) then pendingRespawn = false end
    end
    if not memFollowAt then return end
    local dt = os.clock() - memFollowAt
    if dt > 20 then memFollowAt = nil; return end
    if not steady then return end
    local hp = try(function() return host:K2_GetActorLocation() end)
    local hr = try(function() return host:K2_GetActorRotation() end)
    if not hp then return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        local g = valid(c) and not try(function() return c:IsLocalController() end) and try(function() return c.Pawn end)
        local gp = valid(g) and try(function() return g:K2_GetActorLocation() end)
        if gp then
            local dx, dy, dz = gp.X - hp.X, gp.Y - hp.Y, gp.Z - hp.Z
            if dx * dx + dy * dy + dz * dz > 3000 * 3000 then   -- (10 m pulled him back while he walked nearby)
                local to = { X = hp.X + 150, Y = hp.Y + 150, Z = hp.Z + 50 }
                local ok = pcall(function() g:K2_TeleportTo(to, hr or { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                log(string.format("memory follow: %s was %.0f m from the host (host on ground) -> teleported next to the host %s", name(g),
                    math.sqrt(dx * dx + dy * dy + dz * dz) / 100, tostring(ok)))
            end
        end
    end
    memFollowAt = nil
end
-- Special-mode reset (2026-11-02/03). After the memory his character kept FieldType 3 (memory mode: weapon hidden; his own
-- memory flow does not end normally) -> no weapon. Each player character is checked once, 4 s after it appears: outside Home
-- Base and outside the memory window every special mode (FCharacterRestrictedActionInBaseInfo) is cleared.
-- (The earlier veil-mesh logging and forced veil visibility are gone: the hidden veil was the guest's own game setting, and forcing
--  it visible overrode that setting.)
veilSeen = {}
function veilWatch()
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        local n = valid(p) and name(p)
        if n and not veilSeen[n] then veilSeen[n] = os.clock()
        elseif n and veilSeen[n] ~= true and os.clock() - veilSeen[n] > 4 then
            veilSeen[n] = true
            local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
            local out = {}
            pcall(function() helper:GetRestrictedActionInBaseInfo(p, out) end)
            local info = out.OutInfo or out
            local ft = try(function() return info.FieldType end)
            local fm = FindFirstOf("AppFieldManager")
            local inBase = valid(fm) and try(function() return fm:IsInHideout(fm) end)
            local gmf = io.open(WIN64 .. "\\plugins\\CoopNative.guestmem", "r")
            local inMemory = gmf and ((gmf:read("*a") or ""):match("1") ~= nil) or false
            if gmf then gmf:close() end
            -- the window file exists only on the guest; on the host memHostOn = the host's memory runs (relay memstart..memend)
            if memHostOn then inMemory = true end
            -- 2026-11-25 playthrough: this also cleared the game's own modes on a solo character (mode 4 = the prologue's injured walk at
            -- 18:43:24, mode 1 later): the limp was gone. Only the memory mode (3) is ours to clear, and only in a co-op session.
            local gs0 = appGS()
            local sm0 = FindFirstOf("AppSessionManager")
            local multi0 = valid(gs0) and valid(sm0) and try(function() return sm0:IsOnlineMultiplay(gs0) end) == true
            if ft and ft ~= 0 and ft ~= 3 then
                log("special mode: " .. n .. " has the game's mode " .. tostring(ft) .. " -> left as it is")
            elseif ft == 3 and not multi0 then
                log("special mode: " .. n .. " has mode 3 outside co-op -> left as it is")
            end
            if ft == 3 and multi0 and inBase ~= true and not inMemory then
                local gs = appGS()
                local isHost = valid(gs) and try(function() return gs.Role end) == 3
                local mine = try(function() return localPC().Pawn end)
                local own = valid(mine) and name(mine) == n
                local a = own and pcall(function() helper:ClearRestrictedActionInBaseInfo(p) end)
                local b = isHost and pcall(function() helper:ClearRestrictedActionInBaseInfoHost(p) end)
                log("special mode: " .. n .. " had mode " .. tostring(ft) .. " in the field -> cleared (own " .. tostring(a) .. ", host " .. tostring(b) .. ")")
            end
        end
    end
end
-- Difficulty from the player settings file (2026-11-25, framework; <Win64>\seamless_coop_settings.ini [Difficulty]). Host only: with
-- N players in the world, every living enemy gets (1 + (N-1) * percent/100) times the game's own maximum health
-- (CharacterHelper:SetDefaultMaxHealth, health kept at the same share) and times its own AttackScale (enemy damage). Bosses
-- (CharacterHelper:IsBoss) use the boss_ lines. The game's own values are remembered per enemy and come back when the guests leave;
-- an enemy whose values the game changed (a new enemy at a reused address, a rest reload) is taken as new. All four at 0 = nothing
-- is touched. Every change is logged (first 30) with the maximum health read back, to see that the game uses it.
diffCfg, diffRec, diffAt, diffLogs = nil, {}, -1000, 0
function settingsNumber(text, key)
    local v = text:match("\n%s*" .. key .. "%s*=%s*([^\r\n;]*)")
    local n = v and tonumber((v:gsub("%s+$", "")))
    if not n or n < 0 or n > 1000 then return 0 end
    return n
end
function difficultyTick()
    local now = os.clock()
    if now - diffAt < 1 then return end
    diffAt = now
    if not diffCfg then
        local f = io.open(WIN64 .. "\\seamless_coop_settings.ini", "r")
        local t = f and ("\n" .. (f:read("*a") or "")) or "\n"
        if f then f:close() end
        diffCfg = { eh = settingsNumber(t, "enemy_health_per_player"), ed = settingsNumber(t, "enemy_damage_per_player"),
                    bh = settingsNumber(t, "boss_health_per_player"), bd = settingsNumber(t, "boss_damage_per_player") }
        log(string.format("difficulty: settings file %s: enemy health +%g %%, enemy damage +%g %%, boss health +%g %%, boss damage +%g %% per extra player",
            f and "read" or "not found", diffCfg.eh, diffCfg.ed, diffCfg.bh, diffCfg.bd))
    end
    local c = diffCfg
    if c.eh == 0 and c.ed == 0 and c.bh == 0 and c.bd == 0 then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local players = 0
    for _, pc in ipairs(FindAllOf("ActionPlayerController_C") or {}) do if valid(pc) then players = players + 1 end end
    if players < 1 then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local seen = {}
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        local a = valid(e) and try(function() return e:GetAddress() end)
        if a and try(function() return helper:IsDeath(e) end) ~= true then
            seen[a] = true
            local dflt = try(function() return helper:GetDefaultMaxHealth(e) end)
            local as = try(function() return e.AttackScale end)
            local r = diffRec[a]
            if type(dflt) == "number" and dflt > 0 and type(as) == "number" then
                if not r or (math.abs(dflt - r.appliedH) > 0.5 and math.abs(dflt - r.baseH) > 0.5) or math.abs(as - r.baseD * r.fD) > 0.0005 then
                    r = { baseH = dflt, appliedH = dflt, fH = 1, baseD = as, fD = 1, boss = try(function() return helper:IsBoss(e) end) == true }
                    diffRec[a] = r
                end
                local ph, pd = r.boss and c.bh or c.eh, r.boss and c.bd or c.ed
                local wantH, wantD = 1 + (players - 1) * ph / 100, 1 + (players - 1) * pd / 100
                if math.abs(wantH - r.fH) > 0.0005 then
                    local hp, mx = try(function() return helper:GetHealth(e) end), try(function() return helper:GetMaxHealth(e) end)
                    local share = (type(hp) == "number" and type(mx) == "number" and mx > 0) and hp / mx or 1
                    local ok = pcall(function() helper:SetDefaultMaxHealth(e, r.baseH * wantH) end)
                    local mx2 = try(function() return helper:GetMaxHealth(e) end)
                    if ok and type(mx2) == "number" and share > 0 then pcall(function() helper:SetHealth(e, mx2 * share) end) end
                    r.fH, r.appliedH = wantH, r.baseH * wantH
                    diffLogs = diffLogs + 1
                    if diffLogs <= 30 then
                        log(string.format("difficulty: %s%s health x%.2f (%d players): default max %.0f -> %.0f %s, max health read back %s -> %s",
                            name(e), r.boss and " (boss)" or "", wantH, players, r.baseH, r.baseH * wantH, ok and "set" or "FAILED", tostring(mx), tostring(mx2)))
                    end
                end
                if math.abs(wantD - r.fD) > 0.0005 then
                    local ok = pcall(function() e.AttackScale = r.baseD * wantD end)
                    r.fD = wantD
                    diffLogs = diffLogs + 1
                    if diffLogs <= 30 then
                        log(string.format("difficulty: %s%s damage x%.2f (%d players): AttackScale %.3f -> %.3f %s", name(e), r.boss and " (boss)" or "",
                            wantD, players, r.baseD, r.baseD * wantD, ok and "set" or "FAILED"))
                    end
                end
            end
        end
    end
    for a in pairs(diffRec) do if not seen[a] then diffRec[a] = nil end end
end
-- 2026-11-25 playthrough (owner, as the guest: "cant see weapon after cutscene ... i couldnt see his weapon"; switching weapons brought
-- it back before). A cutscene hides the players' weapons on each PC and shows them again for the own character; the other player's copy
-- stays without one. When a cutscene has been over for 2 s (no level sequence playing, not in Home Base, not in a memory, no group
-- teleport hold), every other player's character gets the game's own weapon-visibility call again (the anim notify the game uses), and
-- the equipment actors on it are logged before and after (only the active weapon is shown by the game; hidden spare ones stay hidden).
-- Off with weapon_reshow=0.
wsPlaying, wsEndAt, wsAt, wsDone, wsLogs = false, nil, -1000, true, 0
function weaponShowTick()
    if iniHas("weapon_reshow=0") then return end
    local now = os.clock()
    if now - wsAt < 0.5 then return end
    wsAt = now
    local playing = false
    for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
        if valid(sp) and try(function() return sp:IsPlaying() end) then playing = true; break end
    end
    if playing then wsPlaying, wsEndAt, wsDone = true, nil, false; return end
    if wsPlaying then wsPlaying, wsEndAt = false, now end
    if wsDone or not wsEndAt or now - wsEndAt < 2 then return end
    if pendingTp or hbInBase() then return end
    local gmf = io.open(WIN64 .. "\\plugins\\CoopNative.guestmem", "r")
    local inMemory = gmf and ((gmf:read("*a") or ""):match("1") ~= nil) or false
    if gmf then gmf:close() end
    if inMemory or memHostOn then return end
    wsDone = true
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local mine = try(function() return localPC().Pawn end)
    local mineN = valid(mine) and name(mine) or ""
    local equip = FindAllOf("EquipmentBase") or {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        local n = valid(p) and name(p) or nil
        if n and n ~= mineN and try(function() return helper:IsDeath(p) end) ~= true then
            local function eqState()
                local vis, hid = 0, 0
                for _, e in ipairs(equip) do
                    if valid(e) then
                        local par = try(function() return e:GetAttachParentActor() end)
                        if valid(par) and name(par) == n then
                            if try(function() return e.bHidden end) == true then hid = hid + 1 else vis = vis + 1 end
                        end
                    end
                end
                return vis .. " shown/" .. hid .. " hidden"
            end
            local out = {}
            pcall(function() helper:GetRestrictedActionInBaseInfo(p, out) end)
            local info = out.OutInfo or out
            local ft = try(function() return info.FieldType end)
            local wv = try(function() return info.bWeaponVisibility end)
            local before = eqState()
            local ok = pcall(function() helper:OnAnimNotifyStateChangeVisibilityOfWeapon(p, true, 0.0) end)
            wsLogs = wsLogs + 1
            if wsLogs <= 40 then
                log("weapon reshow: cutscene over -> " .. n .. " (mode " .. tostring(ft) .. ", weapon visibility " .. tostring(wv) .. "): equipment " .. before ..
                    " -> weapon shown " .. tostring(ok) .. ", now " .. eqState())
            end
        end
    end
end
-- 2026-11-05: the guest was only pulled along on a skip; when a scene in the memory ended by itself he stayed behind. The game's own
-- report of a finished scene starts the same follow.
pcall(function()
    RegisterHook("/Script/Extensions.ScenarioPlayerComponent:MulticastSetReadyToFinish", function(ctx, b)
        if try(function() return b:get() end) ~= true then return end   -- bHost: the guest's report must not count as the host's scene end
        if memHostOn then memFollowAt = os.clock() end
        if pendingTp and pendingTp.memend and not pendingTp.finishedAt then pendingTp.finishedAt = os.clock() end
    end)
end)
local RELAY_PATH = WIN64 .. "\\plugins\\CoopNative.relay"
os.remove(RELAY_PATH)
local relayAt, localEvents, relayIn = -1000, {}, {}
local function fnameText(idx, num)
    local ok, s = pcall(function() return FName(idx):ToString() end)
    if not ok or not s then return nil end
    if num and num > 0 then s = s .. "_" .. (num - 1) end
    return s
end
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text and (text == "CoopSkip" or text:find("^CoopSkip:") or text == "CoopSave" or text == "CoopMemoryStart" or text == "CoopMemoryEnd" or text:find("^CoopEvent:")) then relayIn[#relayIn + 1] = text end
    end)
end)
local function sceneRelay()
    if os.clock() - relayAt < 0.2 then return end
    relayAt = os.clock()
    local gs = appGS()
    local isHost = valid(gs) and try(function() return gs.Role end) == 3
    local work = RELAY_PATH .. ".work"
    if os.rename(RELAY_PATH, work) then
        local f = io.open(work, "r")
        local lines = {}
        if f then for l in f:lines() do lines[#lines + 1] = l end; f:close() end
        os.remove(work)
        for _, l in ipairs(lines) do
            local msg
            local sci, sni, snn = l:match("^skip (%-?%d+) (%-?%d+) (%-?%d+)$")
            if l == "skip" or sci then
                -- (12-09) "skip <class> <name> <number>": the object the prompt handed the skip to (museum while walking, the cutscene while
                -- one plays); the guest's game skips its own copy of it
                msg = sci and ("CoopSkip:" .. (fnameText(tonumber(sci), 0) or "?") .. "|" .. (fnameText(tonumber(sni), tonumber(snn)) or "?")) or "CoopSkip"
                if isHost and memHostOn then memFollowAt = os.clock() end
            elseif l == "save" then msg = "CoopSave"
            elseif l == "memstart" then msg = "CoopMemoryStart"; memHostOn = true; memBaseLogUntil = os.clock() + 60; memHostActive, memHostEntries = true, {}
                -- a move line read just before this start (both come from the same moment) is the move into the memory
                for epc, at in pairs(grLastEntry or {}) do if os.clock() - at < 1.0 then memHostEntries[epc] = 1 end end
            elseif l == "memend" then msg = "CoopMemoryEnd"; memHostOn = false; memFollowAt = nil; memHostActive = false
            else
                local ni, nn, ci, ev = l:match("^event (%-?%d+) (%-?%d+) (%-?%d+) (.+)$")
                if ev then
                    local actor = fnameText(tonumber(ni), tonumber(nn)) or "?"
                    local cls = fnameText(tonumber(ci), 0) or "?"
                    msg = "CoopEvent:" .. cls .. "|" .. actor .. "|" .. ev
                    localEvents[ev] = os.clock()
                end
            end
            if msg and isHost then
                for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                    if valid(c) and not try(function() return c:IsLocalController() end) then
                        pcall(function() c:ClientMessage(msg, FName("None"), 0) end)
                    end
                end
                log("scene relay: sent " .. msg)
            elseif msg then
                log("scene relay: own " .. msg)
            end
        end
    end
    if isHost or #relayIn == 0 then relayIn = {}; return end
    local on = iniHas("scene_relay=1")
    for _, text in ipairs(relayIn) do
        if text == "CoopMemoryStart" or text == "CoopMemoryEnd" then
            postBossUntil = os.clock() + 300
            if text == "CoopMemoryStart" then memBaseLogUntil = os.clock() + 60; memStartRelayAt = os.clock() end
            -- 2026-10-31: his own memory never started (his game was still in its outro when the host's memory pulled him in), so
            -- the memory window comes from the host now: guestMemoryControl unlocks his input on every new character
            local mf = io.open(WIN64 .. "\\plugins\\CoopNative.guestmem", "w")
            if mf then mf:write(text == "CoopMemoryStart" and "1" or "0"); mf:close() end
            log("scene relay: host says " .. text)
            -- (11-26 20:56) after the memory our character was let go in the air when our screen came back for the final scene (the
            -- host brings us only after it), fell and died: until we stand next to the host (3 minutes at most) the hold stays
            if text == "CoopMemoryEnd" then memEndHoldUntil = os.clock() + 180; memEndRelayAt = os.clock() end
            if text == "CoopMemoryEnd" and rsMemAt then pcall(rsEndHoldStart, "the host's memory ended") end
            if text == "CoopMemoryEnd" and rsMemName then rsRewardWant = { mem = rsMemName, at = os.clock() }; rsMemName = nil end
            if text == "CoopMemoryEnd" and rsMemAt then rsMemAt = nil; vmCmd("rsmem 0"); log("restoration sync: the host's restoration memory ended -> our museum's end is ours again") end
            memRelayInside = text == "CoopMemoryStart" and os.clock() or nil
            if text == "CoopMemoryStart" then pcall(guestWalkRelease) end
        elseif text == "CoopSave" then
            if iniHas("guest_save=1") then
                if not guestSaveAsk then guestSaveAsk, guestSaveFrom = os.clock(), "the host's save" end
                log("guest save: the host's game saved -> ours saves too once our world has settled")
            else log("guest save: the host's game saved (guest_save off: ours does not)") end
        elseif text == "CoopSkip" or text:find("^CoopSkip:") then
            local hostCls, hostLis = text:match("^CoopSkip:([^|]*)|(.*)$")
            -- (12-09 22:18:46) in a restoration memory the host's skip of the memory itself (its museum) came 6 ms after the host's follow-up
            -- scene started, and that scene was then taken for one the host had already ended (not started here)
            if rsMemAt and os.clock() - rsMemAt < 1800 and hostCls and hostCls:find("MuseumUtility", 1, true) then
                pcall(rsEndHoldStart, "the host skipped the memory")
            else
                flowSkipAt = os.clock()
            end
            local comp = FindFirstOf("SkipEventUIComponent")
            -- (11-29, the 11-28 08:28 round: the host's skip came 0.9 s late, after his cutscene had ended, and skipped his blood code
            -- screen; he went straight into the Home Base cutscene) skip_only_in_cutscene=1: the host's skip counts only while a cutscene
            -- has our camera and our blood code scene does not run, or within 3 s after the host's memory end (that is how ours ends)
            local why = nil
            if iniHas("skip_only_in_cutscene=1") then
                local pc = localPC()
                local vt = valid(pc) and try(function() return pc:GetViewTarget() end) or nil
                local pw = valid(pc) and try(function() return pc.Pawn end) or nil
                local camTaken = valid(vt) and (not valid(pw) or try(function() return vt:GetAddress() end) ~= try(function() return pw:GetAddress() end))
                local memEnd = memEndRelayAt and os.clock() - memEndRelayAt < 3
                -- (11-30 23:29:48, Ridge, owner: "he was stuck in nothingness after the first skip") the host skipped its memory walk (the
                -- game's own SkipCurrentMuseum); here it was dropped ("no cutscene has our camera"), so his memory went on while the host's
                -- ended and its level went away around him. Inside the memory the host's skip counts: his memory skips the same way
                local inMem = memRelayInside and os.clock() - memRelayInside < 900
                if busySent == true and not memEnd and not inMem then why = "our blood code scene runs"
                elseif not camTaken and not memEnd and not inMem then why = "no cutscene has our camera now" end
            end
            -- (12-09 17:47 his crash) in a restoration memory the host's skip of the memory itself (its museum) ends the memory for both
            -- (the host's end brings us back); his museum's own end is his own trip back and crashed
            if not why and rsMemAt and os.clock() - rsMemAt < 1800 and hostCls and hostCls:find("MuseumUtility", 1, true) then
                why = "the host skipped its restoration memory: its end brings us back, ours is not run"
            end
            if on and not why then local af = io.open(WIN64 .. "\\plugins\\CoopNative.allowskip", "w"); if af then af:write("1"); af:close() end end
            -- (12-05 18:48 round, owner: "he doesnt hear nicola say 'thanks'") inside the memory the skip prompt was not up on his screen
            -- (RequestSkipEvent -> 0), so his memory never ran its own leaving scene (e06900_Suc: Nicola's line, then the end). Inside a
            -- memory his game now skips the way the game's own skip does: MuseumUtilityManager:SkipCurrentMuseum (his museum runs the
            -- scene it holds next, as the host's did)
            -- (12-09 11:32 round: that memory skip also came for the host's SECOND skip, which only skipped the Mia cutscene; his memory
            -- skip ended his whole memory 12 s before the host's: no walk to Nicola, no "thanks", no closing scene) the host's prompt
            -- handed its skip to one object (its listener): the museum while walking (its skip = the memory skip), the cutscene while one
            -- plays. His game now skips the same thing: his own prompt when its listener is of the same kind, otherwise his copy of the
            -- host's listener gets the prompt's call directly (CoopNative "skipnotify", game thread)
            local ok, how = false, "prompt"
            if on and not why then
                local lis = valid(comp) and skipListenerOf(comp) or nil
                local lisCls = valid(lis) and clsNameOf(lis) or nil
                if valid(lis) and (not hostCls or hostCls == "?" or lisCls == hostCls) then
                    ok = pcall(function() comp:RequestSkipEvent() end)
                    how = "prompt, our listener " .. name(lis) .. (hostCls and (" like the host's " .. tostring(hostLis)) or "")
                elseif hostCls and hostCls ~= "?" then
                    local target
                    for _, a in ipairs(FindAllOf(hostCls) or {}) do
                        if valid(a) then if name(a) == hostLis then target = a; break end; target = target or a end
                    end
                    local ta = valid(target) and try(function() return target:GetAddress() end) or nil
                    if ta then
                        local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
                        if c then c:write(string.format("skipnotify %X\n", ta)); c:close(); ok = true end
                        how = "our " .. name(target) .. " told to skip, as the host's prompt told its " .. tostring(hostLis) .. " (our prompt's listener: " .. tostring(lisCls) .. ")"
                    else how = "no " .. hostCls .. " here to skip (our prompt's listener: " .. tostring(lisCls) .. ")" end
                elseif valid(comp) then
                    ok = pcall(function() comp:RequestSkipEvent() end); how = "prompt (the host named no listener)"
                end
            end
            log("scene relay: host skipped -> " .. (why and ("dropped here: " .. why) or on and ("skip " .. tostring(ok) .. " (" .. how .. ")") or "logged only (scene_relay off)"))
        else
            local cls, actorName, ev = text:match("^CoopEvent:([^|]*)|([^|]*)|(.+)$")
            local seen = ev and localEvents[ev] and os.clock() - localEvents[ev] < 20
            if not on or seen then
                log("scene relay: host event " .. tostring(ev) .. " on " .. tostring(actorName) .. (seen and " (already ran here)" or " (logged only)"))
            else
                local target
                for _, a in ipairs(FindAllOf(cls) or {}) do if valid(a) and name(a) == actorName then target = a end end
                local lib = StaticFindObject("/Script/Extensions.Default__ScenarioFunctionLibrary")
                local ok, err = false, "no actor " .. tostring(actorName)
                if valid(target) and valid(lib) then ok, err = pcall(function() lib:RequestEvent(target, ev) end) end
                localEvents[ev] = os.clock()
                log("scene relay: host event " .. ev .. " on " .. tostring(actorName) .. " -> " .. (ok and "run" or ("NOT run: " .. tostring(err):sub(1, 100))))
            end
        end
    end
    relayIn = {}
end

-- memory step (a): on the guest, tell CoopNative our own pawn (every 2 s, on change) so it can release our held memory flow once the
-- host brings us back after the memory
local lastMyPawn, myPawnAt = nil, -1000
local function writeMyPawn()
    if os.clock() - myPawnAt < 2 then return end
    myPawnAt = os.clock()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    local a = valid(p) and try(function() return p:GetAddress() end) or nil
    if a and a ~= lastMyPawn then
        lastMyPawn = a
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.mypawn", "w"); if f then f:write(string.format("%X", a)); f:close() end
    end    -- 2026-11-02: in the memory the HOST's character also floated on this PC until the first skip (it was not started here either);
    -- hand every player character to CoopNative (CoopNative.pawns), whose guest-side v5 checks them all during the memory
    local list = {}
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        local qa = valid(q) and try(function() return q:GetAddress() end)
        if qa then list[#list + 1] = string.format("%X", qa) end
    end
    local pf = io.open(WIN64 .. "\\plugins\\CoopNative.pawns", "w"); if pf then pf:write(table.concat(list, " ")); pf:close() end
end
-- NPC census (2026-11-03): the guest saw story NPCs that should not be there (both saves identical). Both PCs log the NPC-like
-- characters that exist (not players; names with NPC/Npc/Talk/Scenario), with their network role (3 = created on this PC,
-- 1 = replicated from the host) and position: 20 s after joining / after our character changed (teleport, respawn), and
-- every 2 minutes in a session. No component walks (FindAllOf + GetOwner crashed UE4SS before).
npcAt, npcPawn, npcPawnAt = -1000, nil, nil
-- Visibility mirror (2026-11-03, census: the NPCs are the host's replicated actors with the same names on both PCs, but after the
-- boss the host hid BP_ScenarioChara_St09_Cyllene_14 / _Nicolas_92 and the guest still showed them; the fog wall came back on
-- the guest after a rest). The host sends the hidden state of story NPCs and mist/boss walls (by name) whenever it changes or a
-- guest joins: ClientMessage "CoopVis:<name>=<0|1>;..."; the guest applies SetActorHiddenInGame and the collision to the actor
-- with that name.
WALL_CLASSES = {"BP_MistWall_C", "BP_MistWall_St07_C"}
-- v2 (2026-11-03 test): bHidden was the wrong state. Mist walls are local level actors (role 0) whose state is bProcessEnable,
-- set with SetStateMistWall(bEnable, bForce); story NPCs (AScenarioCharacter) use bProgressVisibility / bShouldBeVisible, set
-- with SetProgressVisibility. The host sends those per name ("W" wall enabled, "V" NPC visible); the guest calls the same
-- setters. Io (ActionNPC, the companion) is left alone.
function visActors()
    local out = {}
    -- 11-06 recording: everywhere else both PCs match by themselves. Left over: side-quest NPCs in Home Base, whose host-side value never reaches his
    -- copy (no OnRep there), so his game showed both stages of the same woman. With vis_mirror=0 only those are mirrored.
    if VIS_OFF then
        local fm = FindFirstOf("AppFieldManager")
        local inBase = valid(fm) and try(function() return fm:IsInHideout(fm) end) == true
        if not inBase and not iniHas("subquest_mirror=1") then return out end
    end
    for _, q in ipairs(FindAllOf("Character") or {}) do
        local n = valid(q) and name(q)
        -- (2026-11-03: Sophie is BP_SubQuestChara_08_002_SumikaDevil: side-quest characters are included too)
        if n and (n:find("SubQuestChara", 1, true) or (not VIS_OFF and n:find("ScenarioChara", 1, true))) then out[#out + 1] = {q, "V"} end
    end
    if VIS_OFF then return out end
    for _, c in ipairs(WALL_CLASSES) do
        for _, q in ipairs(FindAllOf(c) or {}) do if valid(q) then out[#out + 1] = {q, "W"} end end
    end
    return out
end
function visState(q, kind)
    if kind == "W" then return try(function() return q.bProcessEnable end) and "1" or "0" end
    local pv = try(function() return q.bProgressVisibility end)
    local hidden = try(function() return q.bHidden end)
    if pv == nil then return hidden and "0" or "1" end   -- classes without progress visibility
    -- (2026-11-03: Cyllene was off by progress on the guest but could be shown again through bHidden; count both)
    -- (11-06: bShouldBeVisible is left out: it belongs to the radar, set by distance)
    return (pv and not hidden) and "1" or "0"
end
visSent, visAt, visGuests = {}, -1000, 0
function visMirrorHost()
    if os.clock() - visAt < 1 then return end   -- (owner: the NPCs/walls changed late; 3 s -> 1 s)
    visAt = os.clock()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local guests = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then guests[#guests + 1] = c end
    end
    if #guests == 0 then visGuests = 0; return end
    if #guests > visGuests or ptSig ~= visSig then visSent = {}; visSig = ptSig end   -- a new guest: send everything again
    visGuests = #guests
    local changed, cur = {}, {}
    for _, e in ipairs(visActors()) do
        local q, kind = e[1], e[2]
        local n = name(q)
        local s = kind .. visState(q, kind)
        if cur[n] ~= kind .. "1" then cur[n] = s end   -- two actors can share a name: on wins
    end
    for n, s in pairs(cur) do
        if visSent[n] ~= s then visSent[n] = s; changed[#changed + 1] = n .. "=" .. s end
    end
    for i = 1, #changed, 15 do
        local msg = "CoopVis:" .. table.concat(changed, ";", i, math.min(i + 14, #changed))
        for _, c in ipairs(guests) do pcall(function() c:ClientMessage(msg, FName("None"), 0) end) end
        log("visibility mirror: sent " .. msg:sub(1, 200))
    end
end
visIn, visWanted, visDone = {}, {}, {}
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text and text:find("^CoopVis:") then visIn[#visIn + 1] = text:sub(9) end
        if text and text:find("^CoopRec") then recIn[#recIn + 1] = text end
        if text and text:find("^CoopFS:piano:") then pcall(pnIn, text)
        elseif text and text:find("^CoopFS:") then fsIn[#fsIn + 1] = text end
    end)
end)
-- the guest keeps the host's last state per name and re-applies it every 3 s (his own logic switched the wall back on before)
visApplyAt = -1000
function visMirrorGuest()
    for _, m in ipairs(visIn) do
        for n, s in m:gmatch("([^;=]+)=([WV][01])") do visWanted[n] = s end
    end
    local fresh = #visIn > 0
    visIn = {}
    if iniHas("vis_settle=1") and (tpfOnAt ~= nil or not streamSettled(os.clock())) then return end
    if not fresh and os.clock() - visApplyAt < 1 then return end
    visApplyAt = os.clock()
    if next(visWanted) == nil then return end
    local applied = {}
    for _, e in ipairs(visActors()) do
        local q, kind = e[1], e[2]
        local n = name(q)
        local want = visWanted[n]
        local dupHidden = memDupHidden[try(function() return q:GetAddress() end) or 0]
        if want and want:sub(1, 1) == kind and not dupHidden then
            local on = want:sub(2, 2) == "1"
            local key = n .. "/" .. want
            if visState(q, kind) ~= (on and "1" or "0") or (kind == "W" and not visDone[key]) then
                visDone[key] = true
                if kind == "W" then
                    -- (102 test: bProcessEnable went false on the guest but the fog stayed: the effect fades in the wall's tick,
                    -- which may not run there) -> tick on, plus the wall's own activate/deactivate and effect functions
                    pcall(function() q:SetActorTickEnabled(true) end)
                    pcall(function() q:SetStateMistWall(on, true) end)
                    if on then pcall(function() q:OnActivate(true) end); pcall(function() q:ConstructEffect() end)
                    else pcall(function() q:OnDeactivate(true) end); pcall(function() q:DestructEffect() end) end
                else
                    pcall(function() q:SetProgressVisibility(on) end)
                    pcall(function() q:SetActorHiddenInGame(not on) end)
                end
                applied[#applied + 1] = n .. (on and " on" or " off")
            end
        end
    end
    if #applied > 0 then log("visibility mirror: " .. table.concat(applied, ", ")) end
end
-- Recording round (11-06, rec=1 in CoopNative.ini): one rich log on both PCs instead of many small tests. Log only, except that vis_mirror=0
-- switches the visibility mirror off so that the game's own behaviour shows. recEvent runs on the host and tells every guest, so both
-- take their snapshots at the same moment; the message carries the host's clock, which also lines up the two logs.
-- "rec npc" lines here; "rec raw" lines with the fields Lua cannot read come from CoopNative for the same addresses.
REC = iniHas("rec=1")
VIS_OFF = iniHas("vis_mirror=0")
REC_PLAN = { join = {3, 15, 30}, boss = {3, 20}, teleport = {15, 30}, hb = {6, 14, 22, 32, 40, 60, 90}, mark = {0}, force = {3, 10, 20} }
REC_DUMP = { join = 20, boss = 25, teleport = 32, hb = 24, mark = 1 }
recDue, recIn, recPeriodAt, recGuests, recGuestsAt = {}, {}, 0, 0, 0
recBossDue, recTeleportDue, recForce, recLayouts = false, false, nil, nil
function recCmd(s)
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(s .. "\n"); c:close() end
end
function recSchedule(why)
    local now, last = os.clock(), 0
    for _, s in ipairs(REC_PLAN[why] or {}) do
        recDue[#recDue + 1] = { at = now + s, why = why .. "+" .. s }
        if s > last then last = s end
    end
    if REC_DUMP[why] then recDue[#recDue + 1] = { at = now + REC_DUMP[why], why = why .. "+" .. REC_DUMP[why], dump = true } end
    if why ~= "hb" then recCmd("recwin " .. (last + 15)) end
end
function recEvent(why)
    if not REC then return end
    log("rec event " .. why .. " at host clock " .. stamp())
    recSchedule(why)
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            pcall(function() c:ClientMessage("CoopRecEvt:" .. why .. ":" .. stamp(), FName("None"), 0) end)
        end
    end
end
function recCensus(why)
    local set, lines = {}, {}
    for _, q in ipairs(FindAllOf("Character") or {}) do
        local n = valid(q) and name(q)
        if n and (n:find("ScenarioChara", 1, true) or n:find("SubQuestChara", 1, true) or n:find("BP_Player", 1, true) or n:find("NPC", 1, true)) then
            local a = try(function() return q:GetAddress() end)
            local full = try(function() return q:GetFullName() end) or ""
            local m = try(function() return q.Mesh end)
            local mesh = valid(m)
            local loc = try(function() return q:K2_GetActorLocation() end)
            if a then set[#set + 1] = string.format("%X", a) end
            lines[#lines + 1] = string.format("%X %s lvl=%s role=%s pv=%s sv=%s hid=%s meshHid=%s meshVis=%s sq=%s at %s", a or 0, n,
                full:match("/([%w_]+)%.[%w_]+:PersistentLevel") or "?", tostring(try(function() return q.Role end)),
                tostring(try(function() return q.bProgressVisibility end)), tostring(try(function() return q.bShouldBeVisible end)),
                tostring(try(function() return q.bHidden end)), tostring(mesh and try(function() return m.bHiddenInGame end)),
                tostring(mesh and try(function() return m.bVisible end)), tostring(try(function() return q.SubQuestState end)),
                loc and string.format("%d,%d,%d", math.floor(loc.X), math.floor(loc.Y), math.floor(loc.Z)) or "?")
        end
    end
    table.sort(lines)
    log("rec census (" .. why .. "): " .. #lines .. " characters")
    for _, l in ipairs(lines) do log("rec npc " .. l) end
    if not recLayouts or why == "hb+6" then
        recLayouts = {}
        for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
            local pkg = valid(l) and try(function() return l:GetWorldAssetPackageFName():ToString() end)
            if type(pkg) == "string" and pkg:find("ScenarioLayout", 1, true) then recLayouts[#recLayouts + 1] = { l = l, n = pkg:match("([^/]+)$") or pkg } end
        end
        log("rec census: " .. #recLayouts .. " layout levels known")
    end
    local lv = {}
    for _, e in ipairs(recLayouts) do
        local il = valid(e.l) and try(function() return e.l:IsLevelLoaded() end)
        local iv = valid(e.l) and try(function() return e.l:IsLevelVisible() end)
        if il or iv then lv[#lv + 1] = e.n .. (iv and ":shown" or ":loaded") end
    end
    table.sort(lv)
    log("rec layouts: " .. table.concat(lv, " "))
    local ld = {}
    for _, l in ipairs(FindAllOf("ScenarioProgressLoader") or {}) do
        if valid(l) then
            ld[#ld + 1] = name(l) .. "=" .. tostring(try(function() return l.ProgressName:ToString() end)) .. " skip=" .. tostring(try(function() return l.bSkipLoadProgress end))
        end
    end
    log("rec loaders: " .. table.concat(ld, " | "))
    local wl = {}
    for _, c in ipairs(WALL_CLASSES) do
        for _, w in ipairs(FindAllOf(c) or {}) do
            if valid(w) and try(function() return w.bProcessEnable end) then wl[#wl + 1] = name(w) end
        end
    end
    table.sort(wl)
    log("rec walls on: " .. table.concat(wl, " "))
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.recset", "w")
    if f then f:write(table.concat(set, " ")); f:close(); recCmd("reccensus") end
end
function recTick()
    if not REC then return end
    if FLAVOR then pcall(flavorTick) end
    local gs = appGS()
    local host = valid(gs) and try(function() return gs.Role end) == 3
    local now = os.clock()
    if not host then
        for _, m in ipairs(recIn) do
            local why, at = m:match("^CoopRecEvt:([%w_]+):(.+)$")
            if why then
                log("rec event " .. why .. " from the host: host clock " .. at .. ", here " .. stamp())
                recSchedule(why)
            end
            local nm = m:match("^CoopRecForce:(.+)$")
            if nm then recForce = nm end
        end
    end
    recIn = {}
    if host and now - recGuestsAt > 2 then
        recGuestsAt = now
        local n = 0
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(c) and not try(function() return c:IsLocalController() end) then n = n + 1 end
        end
        if n > recGuests then recEvent("join") end
        recGuests = n
    end
    if host and recBossDue then recBossDue = false; recEvent("boss") end
    if host and recTeleportDue then recTeleportDue = false; recEvent("teleport") end
    if recForce then
        -- the design's layout correction, through the game's own slot: the loader takes ForcedProgressName instead of SelectMap
        local nm = recForce
        recForce = nil
        for _, l in ipairs(FindAllOf("ScenarioProgressLoader") or {}) do
            if valid(l) and name(l):find("Base0", 1, true) then
                local was = try(function() return l.ProgressName:ToString() end)
                local okS, eS = pcall(function() l.ForcedProgressName = FName(nm) end)
                local got = try(function() return l.ForcedProgressName:ToString() end)
                local okR, eR = pcall(function() l:ReloadProgress() end)
                log("rec force: " .. name(l) .. " was " .. tostring(was) .. ", forced " .. tostring(got) .. " set " .. (okS and "ok" or tostring(eS):sub(1, 100)) ..
                    ", reload " .. (okR and "ok" or tostring(eR):sub(1, 100)))
            end
        end
    end
    if now - recPeriodAt > 60 then recPeriodAt = now; recCensus("periodic"); return end
    for i = #recDue, 1, -1 do
        local e = recDue[i]
        if now >= e.at then
            table.remove(recDue, i)
            if e.dump then
                local f = io.open(WIN64 .. "\\plugins\\CoopProgress.dump", "w")
                if f then f:write(e.why); f:close() end
            else
                recCensus(e.why)
            end
            return
        end
    end
end
-- (11-06: the recording's Lua hooks on LoadStreamLevel and ScenarioStarter:Start* are gone. UE4SS's hook dispatcher, UE4SS.dll +0x4A47A0, walks
-- FFrame::OutParms of the calling Blueprint frame; called from some NPC scripts that list has a bad link: endless loop (host 14:00, guest 12:47) or
-- access violation (host 14:13). So nothing Blueprints call on a conversation may be hooked from Lua.)
-- Flavor recording (11-06, solo in Home Base): what changes when someone sits, plays the piano or uses the jukebox, for the relay to the other PC.
-- Polling only: no hooks on anything Blueprints call (see the OutParms note above).
flavorAt, flavorJukeAt, flavorKey, flavorState, flavorJuke, flavorPianoOn, flavorPianoKey, flavorPianoLogs = 0, 0, nil, nil, nil, false, nil, 0
flavorYaw, flavorPitch, flavorHeadLogs = 0, 0, 0
FLAVOR = iniHas("rec_flavor=1")
PIANO_KEYS = {"IsDecideDown", "IsDirection_DownDown", "IsDirection_LeftDown", "IsDirection_RightDown", "IsDirection_UpDown", "IsFaceLeftDown", "IsFaceTopDown",
              "IsTrigger_L1Down", "IsTrigger_L2Down", "IsTrigger_L3Down", "IsTrigger_R1Down", "IsTrigger_R2Down", "IsTrigger_R3Down"}
function flavorPianoPoll()
    local cam = FindFirstOf("BP_SittingPianoChair_Camera_C")
    if not valid(cam) then return end
    local down = {}
    for _, k in ipairs(PIANO_KEYS) do
        if try(function() return cam[k] end) == true then down[#down + 1] = k:gsub("^Is", ""):gsub("Down$", "") end
    end
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local m = valid(pawn) and try(function() return pawn.Mesh end) or nil
    local anim = valid(m) and try(function() return m:GetAnimInstance() end) or nil
    local key = table.concat(down, "+") .. " play=" .. tostring(valid(anim) and try(function() return anim.IsPianoPlay end)) .. "/" ..
        tostring(valid(anim) and try(function() return anim.IsPianoPlay2 end)) .. " switcher=" .. tostring(try(function() return cam.Switcher end))
    if key ~= flavorPianoKey then
        flavorPianoKey = key
        flavorPianoLogs = flavorPianoLogs + 1
        if flavorPianoLogs <= 500 then log("rec piano: " .. key) end
    end
end
function flavorTick()
    local now = os.clock()
    if now - flavorAt < 0.2 then return end
    flavorAt = now
    if not hbInBase() then flavorPianoOn = false; return end
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(pawn) then return end
    local m = try(function() return pawn.Mesh end)
    local anim = valid(m) and try(function() return m:GetAnimInstance() end) or nil
    local cls = (valid(anim) and name(anim) or "none"):gsub("_%d+$", "")
    local vt = try(function() return pc:GetViewTarget() end)
    local view = valid(vt) and name(vt) or "none"
    flavorPianoOn = cls:find("PianoChair", 1, true) ~= nil   -- (the view target stays the player while sitting)
    local key = cls .. " | " .. view
    if key ~= flavorKey then
        flavorKey = key
        local loc = try(function() return pawn:K2_GetActorLocation() end)
        local rot = try(function() return pawn:K2_GetActorRotation() end)
        local va = valid(vt) and try(function() return vt:GetAddress() end)
        log(string.format("rec sit: anim %s, view %s (%s), pawn %s at %s yaw %s, hidden %s, move mode %s", cls, view, va and string.format("%X", va) or "?", name(pawn),
            loc and string.format("%.0f,%.0f,%.0f", loc.X, loc.Y, loc.Z) or "?", rot and string.format("%.1f", rot.Yaw) or "?",
            tostring(try(function() return pawn.bHidden end)), tostring(try(function() return pawn.CharacterMovement.MovementMode end))))
    end
    if cls:find("Sitting", 1, true) then
        local st = string.format("start=%s loop=%s end=%s state=%s pressX=%s stay=%s/%s/%s", tostring(try(function() return anim.isSittingStart end)), tostring(try(function() return anim.isSittingLoop end)),
            tostring(try(function() return anim.isSittingEnd end)), tostring(try(function() return anim._stateName:ToString() end)), tostring(try(function() return anim.PressX end)),
            tostring(try(function() return anim._isSittingStayDefault end)), tostring(try(function() return anim._isSittingStay1 end)), tostring(try(function() return anim._isSittingStay2 end)))
        if st ~= flavorState then flavorState = st; log("rec sit state: " .. st) end
        -- head following the camera (owner: on E): the sitting animation blueprints have these
        local dy, dp = try(function() return anim.DirectionYaw end), try(function() return anim.DirectionPitch end)
        local d1 = try(function() return anim.DirectionYaw_type1 end)
        if type(dy) == "number" and type(dp) == "number" and (math.abs(dy - flavorYaw) > 4 or math.abs(dp - flavorPitch) > 4) then
            flavorYaw, flavorPitch, flavorHeadLogs = dy, dp, flavorHeadLogs + 1
            if flavorHeadLogs <= 200 then log(string.format("rec head: yaw %.1f pitch %.1f type1 %s", dy, dp, tostring(d1))) end
        end
    end
    if now - flavorJukeAt > 0.5 then
        flavorJukeAt = now
        local parts = {}
        for _, j in ipairs(FindAllOf("BP_FieldTrigger_Jukebox_C") or {}) do
            if valid(j) then
                parts[#parts + 1] = string.format("%s play index %s, select %s, played %s, should play %s, machine %s", name(j), tostring(try(function() return j.PlayIndex end)), tostring(try(function() return j.SelectIndex end)),
                    tostring(try(function() return j.bPlayed end)), tostring(try(function() return j.bShouldPlay end)), tostring(try(function() return j.MachineType end)))
            end
        end
        table.sort(parts)
        local s = table.concat(parts, " | ")
        if s ~= flavorJuke then flavorJuke = s; log("rec jukebox: " .. s) end
    end
end
function npcCensus(reason)
    if REC then return end
    local list, other, others = {}, 0, nil
    for _, q in ipairs(FindAllOf("Character") or {}) do
        local n = valid(q) and name(q)
        if n and not n:find("BP_Player_C", 1, true) then
            if n:find("NPC") or n:find("Npc") or n:find("Talk") or n:find("Scenario") then
                local loc = try(function() return q:K2_GetActorLocation() end)
                list[#list + 1] = string.format("%s role=%s hidden=%s progressVisible=%s/%s at %s", n, tostring(try(function() return q.Role end)),
                    tostring(try(function() return q.bHidden end)), tostring(try(function() return q.bProgressVisibility end)),
                    tostring(try(function() return q.bShouldBeVisible end)),
                    loc and string.format("%d,%d,%d", math.floor(loc.X), math.floor(loc.Y), math.floor(loc.Z)) or "?")
            else other = other + 1; others = others or {}; others[#others + 1] = n .. "/" .. tostring(try(function() return q.Role end)) end
        end
    end
    for _, c in ipairs(WALL_CLASSES) do
        for _, q in ipairs(FindAllOf(c) or {}) do
            if valid(q) then
                list[#list + 1] = string.format("%s role=%s enabled=%s", name(q), tostring(try(function() return q.Role end)),
                    tostring(try(function() return q.bProcessEnable end)))
            end
        end
    end
    table.sort(list)
    log("npc census (" .. reason .. "): " .. #list .. " NPC-like/walls, " .. other .. " other characters")
    if others then table.sort(others); log("npc census: others: " .. table.concat(others, ", "):sub(1, 1500)) end
    for i = 1, math.min(#list, 40) do log("npc census:   " .. list[i]) end
end
function npcCensusTick()
    if not iniHas("npc_census=1") then return end   -- (11-29 stability pass) a diagnostic: off unless asked for
    local gs = appGS()
    local sm = FindFirstOf("AppSessionManager")
    local multi = valid(sm) and valid(gs) and try(function() return sm:IsOnlineMultiplay(gs) end)
    if not multi then npcPawn = nil; return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local mn = valid(mine) and name(mine) or nil
    if mn and mn ~= npcPawn then npcPawn, npcPawnAt = mn, os.clock() end
    if npcPawnAt and os.clock() - npcPawnAt > 20 then npcPawnAt = nil; npcAt = os.clock(); npcCensus("20 s after " .. tostring(mn) .. " appeared") end
    if os.clock() - npcAt > 120 then npcAt = os.clock(); npcCensus("periodic") end
end

-- Memory control (2026-10-31): the guest floated without control in the host's memory. While CoopNative marks the memory window
-- (CoopNative.guestmem = 1, written at his PlayMemoryResidue), every new character of ours (the memory teleport respawns him) gets
-- the input unlock used after a respawn (temporary input masks, ignore-input flags, game-only input mode), and its state is logged
-- every 3 s for a minute: begun play, tick enabled, movement mode, move input ignored.
local memCtlPawn, memCtlAt, memCtlLog = nil, nil, -1000
-- 2026-11-02 (owner's idea, refined): the host's character floated on this PC at the memory start. Its position arrives, but the
-- character does not run here: its tick is off (guest log 20:04: "other character ... tick +0x35 0"), so no animation, gravity or
-- ground. For 90 s after the memory window opens, every player character whose tick is off gets its tick switched back on (actor,
-- body mesh, movement component), the step the game's own character start would have done; each one is logged once.
memWinAt, floatFixed, floatCheckAt, floatZ = nil, {}, -1000, nil
-- (12-01 00:29:55) after the host's move his new character kept movement None (0) and he had no control: inside a memory (the host's
-- CoopMemoryStart..End), our own character in None for 1 s outside any cutscene is set walking
memOwnAt, memOwnNone = -1000, nil
function memOwnMoveFix()
    if not (memRelayInside and os.clock() - memRelayInside < 900) or giIntro or os.clock() - memOwnAt < 0.5 then return end
    memOwnAt = os.clock()
    local me = try(function() return localPC().Pawn end)
    local cm = valid(me) and name(me):find("BP_Player_C", 1, true) and try(function() return me.CharacterMovement end) or nil
    if not valid(cm) or try(function() return cm.MovementMode end) ~= 0 then memOwnNone = nil; return end
    for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
        if valid(sp) and try(function() return sp:IsPlaying() end) then memOwnNone = nil; return end
    end
    memOwnNone = memOwnNone or os.clock()
    if os.clock() - memOwnNone < 1 then return end
    memOwnNone = nil
    local ok = pcall(function() cm:SetMovementMode(1, 0) end)
    log("memory control: our character " .. name(me) .. " had no movement mode (None) outside a cutscene for 1 s -> walking " .. tostring(ok))
end
-- (12-01 00:29:52, owner: "saw two stone nicolas") his own memory spawned its Nicola (role 3) and the host's copy arrived too (role 1):
-- inside a memory, a scenario character of the host's whose class we have spawned ourselves is hidden here (ours plays our memory)
memDupAt, memDupHidden = -1000, {}
function memDupTick()
    if not (memRelayInside and os.clock() - memRelayInside < 900) or os.clock() - memDupAt < 1 then return end
    memDupAt = os.clock()
    local own, rep = {}, {}
    for _, q in ipairs(FindAllOf("ScenarioCharacter") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) then
            local cls = try(function() return q:GetClass():GetFName():ToString() end)
            local role = try(function() return q.Role end)
            if cls and role == 3 then own[cls] = true elseif cls and role == 1 then rep[#rep + 1] = { q = q, cls = cls } end
        end
    end
    for _, e in ipairs(rep) do
        if own[e.cls] then
            local a = try(function() return e.q:GetAddress() end)
            if try(function() return e.q.bHidden end) ~= true then pcall(function() e.q:SetActorHiddenInGame(true) end) end
            if a and not memDupHidden[a] then memDupHidden[a] = true; log("memory: the host's " .. name(e.q) .. " hidden here (our own " .. e.cls .. " plays our memory)") end
        end
    end
end
function memoryFloatFix()
    pcall(memOwnMoveFix)
    pcall(memDupTick)
    if not memWinAt or os.clock() - memWinAt > 90 or os.clock() - floatCheckAt < 1 then return end
    -- (11-28 22:38 intro round 3) not while our memory intro plays: it switched our lead character's movement back on (tick off ->
    -- movement true) and the host's (hidden) one to walking, and the intro's character went up and down
    if giIntro then return end
    floatCheckAt = os.clock()
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        local qn = valid(q) and name(q)
        -- 2026-11-02 floor logs: the host's memory character stood at the right height (z 100, like ours) but in falling mode
        -- (3) with no floor here (its base, StaticMeshActor_15, did not resolve on this PC; ours stands on that same floor):
        -- remote characters (role 1) falling at an unchanged height are put into walking mode (1); position keeps coming from the host
        if qn and try(function() return q.Role end) == 1 then
            local cm = try(function() return q.CharacterMovement end)
            local loc = try(function() return q:K2_GetActorLocation() end)
            if valid(cm) and loc and try(function() return cm.MovementMode end) == 3 then
                floatZ = floatZ or {}
                local last = floatZ[qn]
                floatZ[qn] = loc.Z
                if last and math.abs(last - loc.Z) < 5 then
                    local ok = pcall(function() cm:SetMovementMode(1, 0) end)
                    if not floatFixed[qn .. "/walk"] then
                        floatFixed[qn .. "/walk"] = true
                        log(string.format("memory float fix: %s was falling at a steady height (z %d) -> walking %s", qn, math.floor(loc.Z), tostring(ok)))
                    end
                end
            end
        end
        if qn and try(function() return q:IsActorTickEnabled() end) == false then
            local a = pcall(function() q:SetActorTickEnabled(true) end)
            local m = try(function() return q.Mesh end)
            local b = valid(m) and pcall(function() m:SetComponentTickEnabled(true) end)
            local cm = try(function() return q.CharacterMovement end)
            local c = valid(cm) and pcall(function() cm:SetComponentTickEnabled(true) end)
            if not floatFixed[qn] then
                floatFixed[qn] = true
                log(string.format("memory float fix: %s had its tick off -> actor %s, mesh %s, movement %s; now tick=%s", qn, tostring(a),
                    tostring(b), tostring(c), tostring(try(function() return q:IsActorTickEnabled() end))))
            end
        end
    end
end
local function guestMemoryControl()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.guestmem", "r"); if not f then return end
    local on = (f:read("*a") or ""):match("1") ~= nil; f:close()
    if on and not memWinAt then
        memWinAt, floatFixed = os.clock(), {}
        myPawnAt = -1000   -- hand CoopNative the full character list right now, not up to 2 s later
        pcall(writeMyPawn)
    elseif not on then memWinAt = nil end
    pcall(memoryFloatFix)
    if not on then memCtlPawn = nil; return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return end
    if name(mine) ~= memCtlPawn then
        memCtlPawn, memCtlAt = name(mine), os.clock()
        unlockUntil, unlockedPawn = os.clock() + 20, nil
        log("memory control: our character is " .. memCtlPawn .. " -> input unlock for 20 s")
    end
    if memCtlAt and os.clock() - memCtlAt < 60 and os.clock() - memCtlLog > 3 then
        memCtlLog = os.clock()
        -- 2026-11-02: the host's character floated on this PC at the memory start: log every player character here
        for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(q) and name(q) ~= memCtlPawn then
                local qm = try(function() return q.CharacterMovement end)
                local loc = try(function() return q:K2_GetActorLocation() end)
                log(string.format("memory control: other %s tick=%s moveMode=%s z=%s role=%s", name(q),
                    tostring(try(function() return q:IsActorTickEnabled() end)), tostring(valid(qm) and try(function() return qm.MovementMode end)),
                    tostring(loc and math.floor(loc.Z)), tostring(try(function() return q.Role end))))
            end
        end
        local cm = try(function() return mine.CharacterMovement end)
        log(string.format("memory control: %s begunPlay=%s tick=%s moveMode=%s moveIgnored=%s", memCtlPawn,
            tostring(try(function() return mine:HasActorBegunPlay() end)), tostring(try(function() return mine:IsActorTickEnabled() end)),
            tostring(valid(cm) and try(function() return cm.MovementMode end)), tostring(try(function() return pc:IsMoveInputIgnored() end))))
    end
end

-- Memory spectating (session 10, step c): while the host's memory runs (CoopNative.guestmem = 1, written by CoopNative when our own
-- memory copy is blocked) our camera follows the host's character and our own pawn is hidden (it floats there without control).
-- When it ends (0) the camera goes back to our pawn and it is shown again.
local GUESTMEM_PATH = WIN64 .. "\\plugins\\CoopNative.guestmem"
do local f = io.open(GUESTMEM_PATH, "w"); if f then f:write("0"); f:close() end end
local memSpectating, memHiddenPawn, memSpecAt = false, nil, -1000
local function guestMemorySpectate()
    if not iniHas("guest_memory_block=1") then return end   -- (2026-10-31: the window now means "unlock", see guestMemoryControl)
    if os.clock() - memSpecAt < 1 then return end
    memSpecAt = os.clock()
    local f = io.open(GUESTMEM_PATH, "r"); if not f then return end
    local on = (f:read("*a") or ""):match("1") ~= nil; f:close()
    local pc = localPC()
    if not valid(pc) then return end
    local mine = try(function() return pc.Pawn end)
    if on then
        local target
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) and not (valid(mine) and name(p) == name(mine)) and not try(function() return p.bHidden end) then target = p end
        end
        if valid(target) then
            local vt = try(function() return pc:GetViewTarget() end)
            if not valid(vt) or name(vt) ~= name(target) then
                pcall(function() pc:SetViewTargetWithBlend(target, 0.5, 0, 0, false) end)
                log("memory spectate: camera -> " .. name(target))
            end
        end
        if valid(mine) and memHiddenPawn ~= name(mine) then
            local ok = pcall(function() mine:SetActorHiddenInGame(true) end)
            memHiddenPawn = name(mine)
            log("memory spectate: own pawn " .. name(mine) .. " hidden " .. tostring(ok))
        end
        memSpectating = true
    elseif memSpectating then
        memSpectating = false
        if valid(mine) then
            pcall(function() mine:SetActorHiddenInGame(false) end)
            pcall(function() pc:SetViewTargetWithBlend(mine, 0.3, 0, 0, false) end)
        end
        log("memory spectate: ended, camera back to " .. (valid(mine) and name(mine) or "?"))
        memHiddenPawn = nil
    end
end
-- 2026-10-30 (guest crashes 20:51 and 21:24 at the Mistle, inside UE4SS, null+0x18): looping over every HumanContextComponent and
-- asking each for its owner hit half-destroyed components of characters replaced by a teleport/respawn. Take our own component
-- straight from our character (BP_Player.HumanContext) instead.
local function ownHumanContext()
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return nil end
    local c = try(function() return mine.HumanContext end)
    return valid(c) and c or nil
end
-- tell CoopNative our own HumanContextComponent (for the direct level-up call), written when the menu opens
local function writeMyComponent()
    local c = ownHumanContext()
    if not c then return nil end
    local a = try(function() return c:GetAddress() end)
    local f = a and io.open(WIN64 .. "\\plugins\\CoopNative.mycomp", "w")
    if f then f:write(string.format("%X", a)); f:close(); log(string.format("guest rest: own HumanContextComponent 0x%X handed to CoopNative", a)) end
    return c
end
-- Home Base flavor sync (flavor_sync=1, 11-06): sitting, the head on a seat, the jukeboxes. The game does all of it on one PC only: a seat swaps the local
-- character's anim class and moves it; the seat's camera writes DirectionYaw/Pitch into that anim instance; a jukebox is a local sound with a requested
-- track (SelectIndex) and bShouldPlay. Polling only, no hooks. Host -> guest: ClientMessage "CoopFS:...". Guest -> host: numbers through Server_AddExp, below
-- -3000000: payload = kind * 2^24 + data; CoopNative hands them over in CoopNative.flavorin.
-- kinds: 1 seat, 2 x, 3 y, 4 z, 5 yaw, 6 head, 7 jukebox, 8 hello. The host moves its copy of him to the seat (the host simulates his character).
FS_ON = iniHas("flavor_sync=1")
FS_BASE, FS_KIND = 3000000, 16777216
FS_DIR = "/Game/Cinematics/Scenario/Base01_Hideout/Others/SittingEvent/"
FS_ANIMS = {"base_chair/ABP_ScenarioChara_SittingChair", "base_chair/ABP_ScenarioChara_SittingChair02", "base_chair/ABP_ScenarioChara_SittingChair03",
            "Base_Sofa/ABP_ScenarioChara_SittingSofa", "Base_Sofa/ABP_ScenarioChara_SittingSofa02", "Base_Sofa/ABP_ScenarioChara_SittingSofa03",
            "Base_MiaChair/ABP_ScenarioChara_SittingMiaChair", "Base_MiaChair/ABP_ScenarioChara_SittingMiaChair02", "Base_Bed/ABP_ScenarioChara_SittingBed",
            "Base_PianoChair/ABP_ScenarioChara_SittingPianoChair", "Base_GardenChair/ABP_ScenarioChara_SittingGardenChair", "Base_GardenChair/ABP_ScenarioChara_SittingGardenChair02"}
FS_INDEX = {}
for i, p in ipairs(FS_ANIMS) do FS_INDEX[p:match("([^/]+)$") .. "_C"] = i end
fsIn, fsAt, fsBaseAt, fsInBase, fsJukeAt, fsHello, fsComp, fsErr = {}, 0, 0, false, 0, false, nil, false
fsMine = { idx = 0, since = 0, sent = true }
fsRem = { idx = 0 }
-- (12-10, party framework) one seat record per guest: the dispatcher points fsRem at the sender's (the first guest keeps the old one)
fsRems = {}
function fsRemOf(key)
    key = key or "?"
    local r = fsRems[key]
    if not r then
        r = next(fsRems) == nil and fsRem or { idx = 0 }
        fsRems[key] = r
    end
    return r
end
fsHeadY, fsHeadP, fsHeadX, fsHeadLogs, fsHeadInLogs = 0, 0, false, 0, 0
fsJukeSeen = {}
-- Seats for guests (guest_seats=1, see CoopNative): which triggers and seat cameras CoopNative may treat specially, and which character is ours. While sitting the
-- controller holds the seat's camera (host and guest), so the character is the last BP_Player we had, not pc.Pawn.
FS_SEATS = iniHas("guest_seats=1")
fsSeatOn, fsSeatNew, fsTrigOff, fsHeadOn = {}, 0, {}, false
fsMyChar, fsSeatsAt, fsSeatsSince, fsSeatsSent, fsKitSent = nil, -1000, 0, nil, false
function fsSeatsWrite(text, what)
    if text == fsSeatsSent then return end
    fsSeatsSent = text
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.seats", "w")
    if f then f:write(text); f:close() end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("seats\n"); c:close() end
    log("flavor: seats list for CoopNative: " .. what)
end
-- 11-07: item triggers (seats are) are hidden with no collision on a client (host: hidden false, collision 1; he: hidden true, 0). Setting that by hand brought no overlap (31 units
-- away: overlapping false), nor did calling OnComponentBeginOverlap ourselves. FieldTriggerBase:SetGimmickVisibility is the game's own switch for all of it (0x1406FC510).
fsSeatObjs, fsSeatLogs, fsSeatPeekAt, fsSeatHostLogged, fsSeatSeen, fsSeatIn = {}, 0, 0, false, {}, nil
FS_SEAT_RANGE = 130
function fsSeatState(q)
    local ba = try(function() return q.BindingArea end)
    local prof = valid(ba) and try(function() return ba:GetCollisionProfileName():ToString() end)
    return string.format("hidden %s, gimmick %s, area collision %s, profile %s, radius %s scaled %s, range %s", tostring(try(function() return q.bHidden end)),
        tostring(try(function() return q.bGimmickVisibility end)), tostring(valid(ba) and try(function() return ba:GetCollisionEnabled() end)), tostring(prof),
        tostring(valid(ba) and try(function() return ba.SphereRadius end)), tostring(valid(ba) and try(function() return ba:GetScaledSphereRadius() end)),
        tostring(try(function() return q.BindingRange end)))
end
function fsSeatPeek(now)
    if now < fsSeatPeekAt or not valid(fsMyChar) or fsMine.idx > 0 then return end
    fsSeatPeekAt = now + 0.5
    local at = try(function() return fsMyChar:K2_GetActorLocation() end)
    if not at then return end
    for _, q in ipairs(fsSeatObjs) do
        local l = valid(q) and try(function() return q:K2_GetActorLocation() end)
        if l then
            local dx, dy, dz = l.X - at.X, l.Y - at.Y, l.Z - at.Z
            if dx * dx + dy * dy + dz * dz < FS_SEAT_RANGE * FS_SEAT_RANGE then
                local ba = try(function() return q.BindingArea end)
                local over = valid(ba) and try(function() return ba:IsOverlappingActor(fsMyChar) end)
                local tcl = StaticFindObject("/Script/Extensions.FieldTriggerActionComponent")
                local c = valid(tcl) and try(function() return fsMyChar:GetComponentByClass(tcl) end)
                local tg = valid(c) and try(function() return c:GetTargetFieldTrigger() end)
                local key = name(q) .. tostring(over) .. (valid(tg) and name(tg) or "none")
                if not fsSeatSeen[key] then
                    fsSeatSeen[key] = true
                    log(string.format("flavor: near %s (%.0f away): overlapping %s, target %s, button %s, active %s; %s", name(q), math.sqrt(dx * dx + dy * dy + dz * dz), tostring(over),
                        valid(tg) and name(tg) or "none", tostring(valid(c) and try(function() return c:ExistActionButton() end)),
                        tostring(try(function() return q:IsActionButtonActive(fsMyChar) end)), fsSeatState(q)))
                end
            end
        end
    end
end
function fsSeatsTick(host, now)
    if not FS_SEATS then return end
    pcall(fsSeatPeek, now)
    if fsSeatsSince == 0 then fsSeatsSince = now end
    if now - fsSeatsAt < (now - fsSeatsSince < 30 and 2 or 10) then return end   -- (fsSeatPeek above has its own pace)
    fsSeatsAt = now
    local me = valid(fsMyChar) and try(function() return fsMyChar:GetAddress() end) or 0
    local cams, btns = {}, {}
    for _, q in ipairs(FindAllOf("Character") or {}) do
        if valid(q) and name(q):find("^BP_Sitting") then
            local a = try(function() return q:GetAddress() end)
            if a then cams[#cams + 1] = string.format("%X", a) end
        end
    end
    if not host then
        for _, q in ipairs(FindAllOf("FieldTriggerBase") or {}) do
            local n = valid(q) and name(q) or ""
            if n:find("Sitting", 1, true) or n:find("Jukebox", 1, true) or n:find("JukeBox", 1, true) or n:find("NextGoalItem", 1, true) then
                local a = try(function() return q:GetAddress() end)
                if a then btns[#btns + 1] = string.format("%X", a) end
                -- owner 11-09: the story bulletin board; its text comes from the story state of whoever reads it
                if a and n:find("NextGoalItem", 1, true) and not fsSeatOn[a] then
                    fsSeatOn[a] = true
                    local before = fsSeatState(q)
                    local okv, ev = pcall(function() q:SetGimmickVisibility(true) end)
                    pcall(function() q.bGimmickVisibility = true end)
                    local ba = try(function() return q.BindingArea end)
                    if valid(ba) then
                        pcall(function() ba:SetCollisionProfileName(FName("OverlapAllDynamic")) end)
                        pcall(function() ba:SetCollisionEnabled(1) end)
                    end
                    log("flavor: story board " .. n .. " was: " .. before .. "; SetGimmickVisibility " .. (okv and "ok" or tostring(ev):sub(1, 100)) .. "; now: " .. fsSeatState(q))
                    fsSeatObjs[#fsSeatObjs + 1] = q
                end
                -- 11-06 22:3x: his jukebox prompt came on, no seat's did, and the button check never ran for a seat. BP_FieldTriggerMessage switches its overlap on in
                -- OnProgressFlagUpdated, and the game calls that on the server only.
                if a and n:find("FieldTriggerMessage_Sitting", 1, true) and not fsSeatOn[a] then
                    fsSeatOn[a] = pcall(function() q:SetMessageTriggerActive(true) end) and true or false
                    fsSeatNew = fsSeatNew + 1
                    local before = fsSeatState(q)
                    local okv, ev = pcall(function() q:SetGimmickVisibility(true) end)
                    pcall(function() q.bGimmickVisibility = true end)   -- 12:16: still false after the call on his PC
                    -- on the host: area collision 1, profile OverlapAllDynamic, radius 1: the prompt comes when the capsule touches that point (40 away: yes, 81 away: no)
                    local ba = try(function() return q.BindingArea end)
                    if valid(ba) then
                        pcall(function() ba:SetCollisionProfileName(FName("OverlapAllDynamic")) end)
                        pcall(function() ba:SetCollisionEnabled(1) end)
                    end
                    fsSeatLogs = fsSeatLogs + 1
                    if fsSeatLogs <= 2 then log("flavor: seat " .. n .. " was: " .. before .. "; SetGimmickVisibility " .. (okv and "ok" or tostring(ev):sub(1, 100)) .. "; now: " .. fsSeatState(q)) end
                    fsSeatObjs[#fsSeatObjs + 1] = q
                end
            end
        end
    end
    if fsSeatNew > 0 then log("flavor: " .. fsSeatNew .. " seats turned on for us"); fsSeatNew = 0 end
    if host and not fsSeatHostLogged then
        for _, q in ipairs(FindAllOf("FieldTriggerBase") or {}) do
            if valid(q) and name(q):find("FieldTriggerMessage_Sitting", 1, true) then
                if not fsSeatHostLogged then log("flavor: seat on the host: " .. name(q) .. " " .. fsSeatState(q)) end
                fsSeatHostLogged = true
                fsSeatObjs[#fsSeatObjs + 1] = q
            end
        end
    end
    -- the prompt on the wrong screen (11-06): each character's FieldTriggerActionComponent elects triggers, on every PC, and a jukebox opens its menu when elected. The copy
    -- of the other player has no business electing anything here.
    local tcl = StaticFindObject("/Script/Extensions.FieldTriggerActionComponent")
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        local a = valid(q) and try(function() return q:GetAddress() end)
        if a and a ~= me and not fsTrigOff[a] then
            local c = valid(tcl) and try(function() return q:GetComponentByClass(tcl) end)
            if valid(c) then
                fsTrigOff[a] = true
                local ok = pcall(function() c:SetComponentTickEnabled(false) end)
                log("flavor: trigger choice off for the other player's " .. name(q) .. " -> " .. tostring(ok))
            end
        end
    end
    table.sort(cams); table.sort(btns)
    local pcw = localPC()
    local pca = valid(pcw) and try(function() return pcw:GetAddress() end) or 0
    fsSeatsWrite(string.format("me %X\npc %X\ncam %s\nbtn %s\n", me, pca, table.concat(cams, " "), table.concat(btns, " ")), #cams .. " cameras, " .. #btns .. " triggers")
end
-- 11-07 12:27: he sat (button hook) but the seat's Possess(camera) is BlueprintAuthorityOnly and never ran on his PC, so the camera with the stand-up input was never his
-- and he could not get up. We hand him the nearest seat camera ourselves (CoopNative "seatcam": ClientRestart on his controller), and back to his character when
-- the seat lets him go (its Possess back is skipped the same way). ClearBindFieldTrigger, which the camera does on GetPlayerPawn(0), is done on his character.
fsCamAt, fsCamTries, fsCamLook, fsCamLogUntil, fsCamLogAt = 0, 0, nil, 0, 0
function fsSeatCam(pawnTo)
    local pc = localPC()
    local a = valid(pc) and try(function() return pc:GetAddress() end)
    local b = valid(pawnTo) and try(function() return pawnTo:GetAddress() end)
    if not (a and b) then return false end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if not c then return false end
    c:write(string.format("seatcam %X %X\n", a, b)); c:close()
    log("flavor: our view goes to " .. name(pawnTo))
    return true
end
function fsNearestSeatCam()
    local at = valid(fsMyChar) and try(function() return fsMyChar:K2_GetActorLocation() end)
    if not at then return nil end
    local best, bd = nil, 1200 * 1200
    for _, q in ipairs(FindAllOf("Character") or {}) do
        if valid(q) and name(q):find("^BP_Sitting") then
            local l = try(function() return q:K2_GetActorLocation() end)
            if l then
                local d = (l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + (l.Z - at.Z) ^ 2
                if d < bd then best, bd = q, d end
            end
        end
    end
    return best
end
-- Owner 11-07 13:45: the seat camera for the guest is parked (no handover, no camera control; kits 170-173 tried it). Back to 169: he sits with his own view, and gets up
-- the way he would leave anything: moving, or the seat's Cancel keys (right mouse, Backspace, pad bottom; Escape stays the menu). Then the seat's getting-up animation,
-- and after 3 s what the seat's camera does on the host after its Possess: player animation, the movement values, Home Base mode, ClearBindFieldTrigger.
-- 11-07 20:5x (owner): after getting up he could not sit on that chair again, and he moonwalked (facing one way, walking another; normal on the host's screen).
-- The chair's trigger box, at the sit, sets RotationRate (0,0,0) and the trigger's MessageType false (its button now means "leave": ProcessInputButtonEvent sets
-- Leaving<X>, which the seat's camera watches). The camera, at the stand, sets RotationRate (0,1300,0), Leaving<X> false, MessageType true. His camera never runs.
fsGStand, fsGSeatLogged, fsMySeat, fsGSeatFix = nil, false, nil, nil
function fsNearestSeat(at, maxd)
    local best, bd, bn = nil, maxd * maxd, nil
    for _, q in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        local n = valid(q) and name(q) or ""
        if n:find("FieldTriggerMessage_Sitting", 1, true) then
            local ba = try(function() return q.BindingArea end)
            local l = (valid(ba) and try(function() return ba:K2_GetComponentLocation() end)) or try(function() return q:K2_GetActorLocation() end)
            if l then
                local d = (l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + ((l.Z - at.Z) * 0.5) ^ 2
                if d < bd then best, bd, bn = q, d, n end
            end
        end
    end
    return best, best and math.sqrt(bd) or nil, bn
end
function fsSeatTrigRestore(q, why)
    if not valid(q) then return false end
    local set = {}
    pcall(function()
        q:GetClass():ForEachProperty(function(p)
            local n = p:GetFName():ToString()
            if n:find("^Leaving") or n:find("^Sitting") then set[#set + 1] = n end
        end)
    end)
    if #set == 0 then set = { "LeavingChair", "SittingChair", "LeavingSofa", "SittingSofa" } end
    for _, n in ipairs(set) do pcall(function() q[n] = false end) end
    local ok = pcall(function() q.MessageType = true end)
    local oks = pcall(function() q:SetState(1) end)
    log("flavor: seat " .. name(q) .. " back to 'sit' (" .. why .. "): MessageType " .. tostring(ok) .. ", state Active " .. tostring(oks) .. " (now " ..
        tostring(try(function() return q.State end)) .. "), cleared " .. table.concat(set, "/"))
    return ok
end
function fsGuestSeatTick(host, now, pc, idx)
    if host or not FS_SEATS then return end
    -- once more 2 s after getting up: the trigger box's own 3 s Delay after a sit sets MessageType false again if he got up quickly
    if fsGSeatFix and now >= fsGSeatFix.at then
        local q = fsGSeatFix.q
        fsGSeatFix = nil
        if idx == 0 then pcall(fsSeatTrigRestore, q, "again, 2 s later") end
    end
    if idx == 0 then fsGStand, fsGSeatLogged = nil, false; return end
    if not fsMine.sent or not valid(fsMyChar) then return end
    if fsGStand then
        if now >= fsGStand.done and not fsGStand.finished then
            fsGStand.finished = true
            local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
            local m = try(function() return fsMyChar.Mesh end)
            local cls = fsStandClass(fsMyChar)
            local ok = valid(m) and valid(cls) and pcall(function() m:SetAnimInstanceClass(cls) end)
            local gm = try(function() return fsMyChar.CharacterMovement end)
            if valid(gm) then
                pcall(function() gm.MaxCustomMovementSpeed = 600; gm.MaxWalkSpeed = 600; gm.MaxWalkSpeedCrouched = 300; gm.MaxAcceleration = 2048 end)
                pcall(function() gm:SetMovementMode(1, 0) end)
            end
            if iniHas("hb_base_mode=1") then pcall(function() hlp:SetRestrictedActionInBaseInfo(fsMyChar, hbBaseInfo()) end) end
            pcall(function() hlp:ClearBindFieldTrigger(fsMyChar) end)
            local okr = valid(gm) and pcall(function() gm.RotationRate = { Pitch = 0, Yaw = 1300, Roll = 0 } end)
            log("flavor: up from the seat -> player animation " .. tostring(ok) .. ", turning back " .. tostring(okr))
            if fsMySeat then
                pcall(fsSeatTrigRestore, fsMySeat, "we are up")
                fsGSeatFix = { q = fsMySeat, at = now + 2 }
            else log("flavor: up from the seat, but which seat it was is not known") end
        end
        return
    end
    local function axis(n) return try(function() return fsMyChar:GetInputAxisValue(FName(n)) end) end
    local function key(n) return try(function() return pc:IsInputKeyDown({ KeyName = FName(n) }) end) == true end
    local f, r = axis("MoveForward"), axis("MoveRight")
    if not fsGSeatLogged then
        fsGSeatLogged = true
        log("flavor: seated on our own view; move axes readable: " .. tostring(type(f) == "number") .. ", right mouse readable: " ..
            tostring(try(function() return pc:IsInputKeyDown({ KeyName = FName("RightMouseButton") }) end) ~= nil))
    end
    local move = (type(f) == "number" and math.abs(f) > 0.3) or (type(r) == "number" and math.abs(r) > 0.3)
    if move or key("RightMouseButton") or key("BackSpace") or key("Gamepad_FaceButton_Bottom") then
        local anim = try(function() return fsMyChar.Mesh:GetAnimInstance() end)
        local okA = valid(anim) and pcall(function() anim.isSittingEnd = true end)
        fsGStand = { done = now + 3 }
        if not fsMine.standing then
            fsMine.standing, fsMine.standAt = true, now
            fsToHost(10, 0)
        end
        log("flavor: we are standing up (" .. (move and "moved" or "cancel key") .. "), animation " .. tostring(okA))
    end
end
function fsKitNumber()
    local f = io.open(WIN64 .. "\\plugins\\CoopKitVersion.txt", "r")
    if not f then return 0 end
    local s = f:read("*a") or ""
    f:close()
    -- (11-29) the kit number: "update-<n>" (old kits) or "v0.<n>" (from v0.258 on: 0.<kits so far>; the first number is for releases)
    return tonumber(s:match("update%-(%d+)") or s:match("v%d+%.(%d+)")) or 0
end
function fsClassOf(i)
    local p = FS_ANIMS[i]
    if not p then return nil end
    local leaf = p:match("([^/]+)$")
    local path = FS_DIR .. p .. "." .. leaf .. "_C"
    local c = StaticFindObject(path)
    if not valid(c) then
        pcall(function() LoadAsset(FS_DIR .. p .. "." .. leaf) end)
        c = StaticFindObject(path)
    end
    return c
end
function fsStandClass(pawn)
    local hlp = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local male = try(function() return hlp:IsMaleByAppearance(pawn) end)
    local leaf = male and "ABP_PlayerMale" or "ABP_PlayerFemale"
    return StaticFindObject("/Game/character/BodyBase/Male/" .. leaf .. "." .. leaf .. "_C")
end
function fsGuests()
    local out = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then out[#out + 1] = c end
    end
    return out
end
function fsOther(host)
    if host then
        local own = ptFrom and ptPawn(ptFrom)   -- (12-10) the guest whose message is being handled
        if own then return own end
        local g = fsGuests()[1]
        return g and try(function() return g.Pawn end) or nil
    end
    -- (12-10) a guest's PC with two guests: the seat messages come from the host, so "the other player" is the host's character
    if ptMulti() then
        local hc = hostCharacter()
        if hc then return hc end
    end
    local pc = localPC()
    local mine = valid(fsMyChar) and fsMyChar or (valid(pc) and try(function() return pc.Pawn end) or nil)
    local ma = valid(mine) and try(function() return mine:GetAddress() end)
    for _, q in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(q) and try(function() return q:GetAddress() end) ~= ma and try(function() return q.Role end) ~= 3 then return q end
    end
    return nil
end
fsCompPawn = nil
function fsToHost(kind, data)
    do
        local pcc = localPC()
        local cur = valid(pcc) and try(function() return pcc.Pawn end) or nil
        if valid(cur) and name(cur):find("BP_Player", 1, true) then
            local ca = try(function() return cur:GetAddress() end)
            if ca and ca ~= fsCompPawn then
                if fsCompPawn then log(string.format("flavor: our character changed (0x%X -> 0x%X): fetching its component for the host messages", fsCompPawn, ca)) end
                fsComp, fsCompPawn = nil, ca
            end
        end
    end
    if not valid(fsComp) then
        local ok, c = pcall(writeMyComponent)
        fsComp = ok and c or nil
    end
    if valid(fsComp) then return (pcall(function() fsComp:Server_AddExp(-(FS_BASE + kind * FS_KIND + data)) end)) end
    return false
end
function fsToGuests(text)
    for _, c in ipairs(fsGuests()) do pcall(function() c:ClientMessage(text, FName("None"), 0) end) end
end
function fsHeadWrite(anim, pt, y)
    if not anim and not fsHeadOn then return end
    fsHeadOn = anim ~= nil
    local a = anim and try(function() return anim:GetAddress() end) or 0
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.head", "w")
    if f then f:write(string.format("%X %d %d\n", a, pt or 0, y or 0)); f:close() end
end
function fsApplyStand(host)
    fsRem.standing = true
    local p = fsOther(host)
    local m = valid(p) and try(function() return p.Mesh end) or nil
    local cls = (fsRem.idx or 0) > 0 and fsClassOf(fsRem.idx) or nil
    -- the same two steps as the seat's camera: a fresh instance, then the end flag
    if valid(m) and valid(cls) then pcall(function() m:SetAnimInstanceClass(cls) end) end
    local anim = valid(m) and try(function() return m:GetAnimInstance() end) or nil
    if not valid(anim) then return end
    local ok = pcall(function() anim.isSittingEnd = true end)
    fsHeadWrite(nil)
    log("flavor: other player stands up " .. tostring(ok))
end
function fsApplySit(host, idx)
    -- no word of him getting up: play it now and let him go after it
    if idx == 0 and (fsRem.idx or 0) > 0 and not fsRem.standing then
        fsApplyStand(host)
        fsRem.swapAt, fsRem.swapHost = os.clock() + 3, host
        return
    end
    fsRem.idx, fsRem.standing = idx, false
    if idx == 0 then fsHeadWrite(nil) end
    local p = fsOther(host)
    local m = valid(p) and try(function() return p.Mesh end) or nil
    if not valid(m) then log("flavor: no character for the other player's seat " .. idx); return end
    -- 11-07: seen on his screen 50 units above the sofa. The seat takes the character out of collision on the sitter's PC only; on the other one it stays a walking capsule.
    if idx == 0 then
        pcall(function() p:SetActorEnableCollision(true) end)
        local gm0 = try(function() return p.CharacterMovement end)
        if valid(gm0) then pcall(function() gm0:SetMovementMode(1, 0) end) end
        fsRem.x, fsRem.y, fsRem.z = nil, nil, nil
    end
    local cls = idx > 0 and fsClassOf(idx) or fsStandClass(p)
    if not valid(cls) then log("flavor: animation class for seat " .. idx .. " not found"); return end
    local ok, e = pcall(function() m:SetAnimInstanceClass(cls) end)
    if idx > 0 then
        local anim = try(function() return m:GetAnimInstance() end)
        if valid(anim) then
            pcall(function() anim.isSittingLoop = true end)
            -- until his first numbers come: looking straight ahead, not where our own camera looks
            fsHeadWrite(anim, 0, math.floor(try(function() return p:K2_GetActorRotation().Yaw end) or 0))
        end
        if fsRem.x and fsRem.y and fsRem.z then
            -- the host simulates his character: without this he stays where he stood, here and after the next correction on his PC too
            local to, rot = { X = fsRem.x, Y = fsRem.y, Z = fsRem.z }, { Pitch = 0, Yaw = fsRem.yaw or 0, Roll = 0 }
            local gm = try(function() return p.CharacterMovement end)
            if valid(gm) then
                pcall(function() gm:StopMovementImmediately() end)
                pcall(function() gm:SetMovementMode(0, 0) end)
            end
            pcall(function() p:SetActorEnableCollision(false) end)
            local okm = pcall(function() p:K2_SetActorLocationAndRotation(to, rot, false, {}, true) end)
            if not okm then pcall(function() p:K2_TeleportTo(to, rot) end) end
            local at = try(function() return p:K2_GetActorLocation() end)
            log(string.format("flavor: the other player sits at %d,%d,%d, his copy here at %s", fsRem.x, fsRem.y, fsRem.z, at and string.format("%.0f,%.0f,%.0f", at.X, at.Y, at.Z) or "?"))
        end
    end
    log("flavor: other player's seat -> " .. idx .. " " .. (ok and "ok" or tostring(e):sub(1, 100)))
end
function fsApplyHead(host, y, pt, px)
    if fsRem.idx == 0 then return end
    local p = fsOther(host)
    local m = valid(p) and try(function() return p.Mesh end) or nil
    local anim = valid(m) and try(function() return m:GetAnimInstance() end) or nil
    if not valid(anim) then return end
    fsHeadWrite(anim, pt, y)
    pcall(function() anim.PressX = px end)
    fsHeadInLogs = fsHeadInLogs + 1
    if fsHeadInLogs <= 6 then log(string.format("flavor: head in: yaw %d pitch %d press %s", y, pt, tostring(px))) end
end
function fsJukes()
    local out = {}
    for _, j in ipairs(FindAllOf("BP_FieldTrigger_Jukebox_C") or {}) do if valid(j) then out[#out + 1] = { n = name(j), j = j } end end
    table.sort(out, function(a, b) return a.n < b.n end)
    return out
end
function fsApplyJuke(id, idx, on)
    local e = fsJukes()[id]
    if not e then return end
    fsJukeSeen[id] = idx .. ":" .. tostring(on)
    pcall(function() e.j.SelectIndex = idx end)
    local ok, er = pcall(function() if on then e.j:RequestPlay() else e.j:RequestStop() end end)
    log("flavor: jukebox " .. e.n .. " -> track " .. idx .. ", " .. (on and "on" or "off") .. " " .. (ok and "ok" or tostring(er):sub(1, 100)))
end
function fsHostIn()
    local path = WIN64 .. "\\plugins\\CoopNative.flavorin"
    local f = io.open(path, "r")
    if not f then return end
    local text = f:read("*a") or ""
    f:close(); os.remove(path)
    for line in text:gmatch("[^\r\n]+") do
        -- (12-10, party framework) "<number> <component>": the component tells whose message it is (an older CoopNative: number only)
        local vs, hex = line:match("^(%-?%d+)%s*(%x*)")
        local v = tonumber(vs or "")
        if v then
            ptFrom = ptSender(hex ~= "" and hex or nil)
            voteFrom = ptFrom   -- any vote a guest's message starts is named after him
            fsRem = fsRemOf(ptFrom)
            local kind, data = v // FS_KIND, v % FS_KIND
            if kind == 1 then fsApplySit(true, data)
            elseif kind == 2 then fsRem.x = data - 8388608
            elseif kind == 3 then fsRem.y = data - 8388608
            elseif kind == 4 then fsRem.z = data - 8388608
            elseif kind == 5 then fsRem.yaw = data / 10 - 360
            elseif kind == 6 then
                local px = data >= 4194304
                if px then data = data - 4194304 end
                fsApplyHead(true, data // 2048 - 512, data % 2048 - 512, px)
            elseif kind == 10 then fsApplyStand(true)
            elseif kind == 15 then
                ptPut("menu", { at = data == 1 and os.clock() or nil })
                log("level-up: " .. ptWho(ptFrom) .. "'s Mistle menu is " .. (data == 1 and "open (his character goes first on our protect list for the level-up relay)" or "closed"))
            elseif kind == 23 then
                voteFrom = ptFrom
                if voteState then voteSendAll("CoopVoteEnd:0,another vote is running")
                else pcall(rvStart, nil, true, data == 2) end
            elseif kind == 21 or kind == 22 then
                pcall(vestigeRelayHostIn, kind, data)
            elseif kind == 50 then
                ptPut("join", { v = data, at = os.clock() })   -- join check (join_check=1): his password's number
            elseif kind == 28 then
                local pty, pstory = data % 256, data >= 256
                if not iniHas("partner_vote=1") then
                    log("partner vote: off -> the guest's choice " .. partnerName(pty) .. " is applied without asking")
                    pcall(pvApply, pty, pstory)
                elseif voteState then voteSendAll("CoopVoteEnd:0,another vote is running")
                else voteFrom = ptFrom; pcall(pvStart, pty, true, pstory) end
            elseif kind == 30 then
                ptPut("busy", { v = data, at = os.clock() })
            elseif kind == 32 then
                grWhere = { at = os.clock(), code = data }
                ptPut("grWhere", { at = os.clock(), code = data })
                log("guest restore: " .. ptWho(ptFrom) .. "'s PC answers where its character is: " .. tostring(data))
            elseif kind == 33 then
                local mine = ptGet("arr")
                local prev = mine and mine.s
                local gst, gk = data % 4, data // 4
                if prev == 3 and gst == 2 and os.clock() - arrGoAt < 3 then mine.at = os.clock(); pcall(ptView, "arr")   -- the go is on its way
                else
                    ptPut("arr", { s = gst, k = gk, at = os.clock(), readyAt = gst == 2 and os.clock() or nil })
                    if prev ~= gst then log("arrival gate: " .. ptWho(ptFrom) .. "'s PC is " .. arrStateText(gst) .. (gk == 2 and " (memory)" or "")) end
                end
            elseif kind == 43 then
                local was = ptGet("sg")
                if not was or data ~= was.n then log("story gate: " .. ptWho(ptFrom) .. " reports " .. data .. " conversation(s) still to hear") end
                ptPut("sg", { n = data, at = os.clock() })
            elseif kind == 40 or kind == 41 or kind == 42 then
                pcall(fsStrInMsg, kind, data)
            elseif kind == 34 then
                local oku, eu = pcall(unstuckHost, true, ptFrom)
                if not oku then log("unstuck ERROR " .. tostring(eu):sub(1, 160)) end
            elseif kind == 35 then
                -- (12-31) a guest's mark key: the same mark here and on the other guests
                jkMarkWant[#jkMarkWant + 1] = { tag = string.format("%06d-guest", data), from = ptWho(ptFrom) .. "'s mark" }
            elseif kind == 31 then
                grReadyAt = os.clock()
                ptPut("grReady", { at = os.clock() })
                log("guest restore: " .. ptWho(ptFrom) .. "'s PC reports its levels loaded")
            elseif kind == 24 or kind == 25 or kind == 26 or kind == 27 or kind == 29 then
                local okd, ed = pcall(hostDoorIn, kind, data)
                if not okd then log("door/Mistle relay ERROR " .. tostring(ed):sub(1, 160)) end
            elseif kind == 19 then
                local prev = ptGet("rr")
                local cur = { done = data // 2, busy = data % 2 == 1, at = os.clock() }
                -- (11-30, Rikka's 11-29 session: after 19:01:47 every rest said "the guest's game is still loading the enemies of the last
                -- reset") the guest's game had restarted at 19:04, so his count began at 0 again while we waited for 5+: a count that goes
                -- DOWN is a restart of his game, and a reset we were waiting for can no longer be finished there
                if prev and cur.done < prev.done then
                    log(string.format("rest reload: %s's count went down (%d -> %d): his game restarted -> no longer waiting for an older reset", ptWho(ptFrom), prev.done, cur.done))
                    rrNeedOf[ptFrom or "?"] = nil
                end
                ptPut("rr", cur)
                if (not prev or prev.done ~= cur.done or prev.busy ~= cur.busy) and rrLines < 150 then
                    rrLines = rrLines + 1
                    log("rest reload: " .. ptWho(ptFrom) .. "'s game reports " .. cur.done .. " reset(s) done" .. (cur.busy and ", characters still in setup" or ", ready"))
                end
            elseif kind == 17 then
                -- one answer per guest (the second copy of a number, or a guest answering twice, must not count as another player's yes)
                local vst = voteState
                local key = ptFrom or "?"
                if vst and vst.answered and vst.answered[key] then log("vote: a second answer from " .. ptWho(key) .. " -> ignored")
                else
                    if vst then vst.answered = vst.answered or {}; vst.answered[key] = true end
                    voteAnswer(data == 1, ptName(key) or votePlayerName(voteGuests()[1]) or "your partner")
                end
            elseif kind == 18 then
                if voteState then log("teleport vote: " .. ptWho(ptFrom) .. " proposed while a vote runs, ignored")
                else voteFrom = ptFrom; voteStart(data // 256, data % 256, true) end
            elseif kind == 16 then
                local var, num = data // 1000000, data % 1000000
                local want = "BP_ItemBox" .. (var > 0 and tostring(var) or "") .. "_" .. num
                local found
                for _, ch in ipairs(FindAllOf("ChestBase") or {}) do
                    if valid(ch) and name(ch) == want then found = ch; break end
                end
                if found and iniHas("guest_chest=1") then
                    chestHostCopy[want] = true
                    chestSaveQueue[want] = { ch = found, at = os.clock() }
                    if chestGranted[want] then pcall(chestCopyToHost, found, want) end
                end
                local st = found and try(function() return found.ChestState end)
                if found and st == 0 then
                    local okc = pcall(function() found:Server_SetChestState(1) end)
                    log("chest sync: the guest opened " .. want .. " -> opened here as the host " .. tostring(okc))
                else
                    log("chest sync: the guest opened " .. want .. " -> " .. (found and ("already state " .. tostring(st)) or "not found here"))
                end
            elseif kind == 13 then
                ptPut("hbFloor", true)
                log("hb: " .. ptWho(ptFrom) .. "'s floor is there" .. (hbGuestFloor and "" or " (waiting for the other guest(s))"))
            elseif kind == 11 then
                ptPut("hbStage", true)
                log("hb: leaving, " .. ptWho(ptFrom) .. "'s stage is there" .. (hbGuestStage and "" or " (waiting for the other guest(s))"))
            elseif kind == 7 then fsApplyJuke(data // 4096, (data % 4096) // 2, data % 2 == 1)
            elseif kind == 9 then
                local ours = fsKitNumber()
                log("flavor: " .. ptWho(ptFrom) .. " runs kit " .. data .. ", we run " .. ours .. (data == ours and "" or "  *** DIFFERENT KITS ***"))
            elseif kind == 8 then
                log("flavor: the guest is in Home Base, sending our state")
                for id, e in ipairs(fsJukes()) do
                    local idx, on = try(function() return e.j.SelectIndex end), try(function() return e.j.bShouldPlay end)
                    if idx then fsToGuests(string.format("CoopFS:juke:%d:%d:%d", id, idx, on and 1 or 0)) end
                end
                if fsMine.idx > 0 then fsToGuests("CoopFS:sit:" .. fsMine.idx) end
            end
        end
    end
    ptFrom = nil
end
function fsGuestIn()
    for _, m in ipairs(fsIn) do
        local sx, sy, sz, syaw = m:match("^CoopFS:seatpos:(-?%d+):(-?%d+):(-?%d+):(-?%d+)$")
        if sx then fsRem.x, fsRem.y, fsRem.z, fsRem.yaw = tonumber(sx), tonumber(sy), tonumber(sz), tonumber(syaw) end
        local s = m:match("^CoopFS:sit:(%d+)$")
        if s then fsApplySit(false, tonumber(s)) end
        local y, pt, px = m:match("^CoopFS:head:(-?%d+):(-?%d+):(%d)$")
        if y then fsApplyHead(false, tonumber(y), tonumber(pt), px == "1") end
        if m == "CoopFS:stand" then fsApplyStand(false) end
        local id, idx, on = m:match("^CoopFS:juke:(%d+):(%d+):(%d)$")
        if id then fsApplyJuke(tonumber(id), tonumber(idx), on == "1") end
    end
end
-- Piano (11-07, see CoopNative "Piano"): the game plays a key only on the pianist's PC (PoseChise on his animation, SE_PIANO_KEY_* on the piano camera's AkComponent).
-- CoopNative hears our own notes (PostAkEvent hook) and plays the other player's on our piano camera, with the hand pose on our copy of him. Lua gives it the
-- objects (CoopNative.piano), sends our presses (CoopNative.pianoout) and hands over the host's ("CoopFS:piano:<ms/4 mod 2048>:<mask>", CoopNative.pianoin).
-- The guest -> host way is Server_AddExp kind 12 (t4 * 8192 + mask), which CoopNative on the host takes itself. The guest's piano camera never gets his input
-- (no possession), so for him CoopNative reads the keys of the 13 actions, from his own key mappings.
PN_SEAT = 10
PN_DIR = "/Game/Sound/Environment/Base01/PIANO/"
PN_NOTES = {"RE_D4", "MI_E4", "FA_F4", "SO_G4", "RA_A4", "SI_B4", "DO_C5", "RE_D5", "MI_E5", "FA_F5", "SO_G5", "RA_A5", "SI_B5"}
PN_ACTIONS = {"Trigger_L2", "Trigger_L1", "Direction_Left", "Direction_Up", "Direction_Right", "FaceButton_Left", "FaceButton_Top", "Decide", "Trigger_R1",
              "Trigger_R2", "Direction_Down", "Trigger_L3", "Trigger_R3"}
-- DefaultInput.ini, if the game has no mappings to read
PN_DEFAULT_KEYS = {{"Gamepad_LeftTrigger"}, {"Gamepad_LeftShoulder"}, {"Gamepad_DPad_Left", "Left"}, {"Gamepad_DPad_Up", "Up"}, {"Gamepad_DPad_Right", "Right"},
                   {"Gamepad_FaceButton_Left", "J"}, {"Gamepad_FaceButton_Top", "I"}, {"Gamepad_FaceButton_Right", "E", "Enter"}, {"Gamepad_RightShoulder"},
                   {"Gamepad_RightTrigger"}, {"Gamepad_DPad_Down", "Down"}, {"Gamepad_LeftThumbstick"}, {"Gamepad_RightThumbstick"}}
PN_ABP = FS_DIR .. "Base_PianoChair/ABP_ScenarioChara_SittingPianoChair.ABP_ScenarioChara_SittingPianoChair_C"
pnBase, pnTryAt, pnSent, pnSentId, pnRecOn, pnHost, pnKeys, pnSentN, pnErr = nil, 0, nil, 0, false, false, nil, 0, false
function pnPoseOffset(cls)
    local off
    pcall(function()
        cls:ForEachProperty(function(p)
            if p:GetFName():ToString() == "PoseChise" then off = p:GetOffset_Internal(); return true end
        end)
    end)
    if not off then
        local p = StaticFindObject(PN_ABP .. ":PoseChise")
        if valid(p) then off = try(function() return p:GetOffset_Internal() end) end
    end
    return off
end
function pnSetup()
    local cam = FindFirstOf("BP_SittingPianoChair_Camera_C")
    if not valid(cam) then return nil end
    local ak = try(function() return cam.Ak end)
    local akA = valid(ak) and try(function() return ak:GetAddress() end) or nil
    local ev = {}
    for i, n in ipairs(PN_NOTES) do
        local e = StaticFindObject(PN_DIR .. "SE_PIANO_KEY_" .. n .. "_Play.SE_PIANO_KEY_" .. n .. "_Play")
        ev[i] = valid(e) and try(function() return e:GetAddress() end) or nil
        if not ev[i] then log("piano: note " .. n .. " not loaded"); return nil end
    end
    local cls = StaticFindObject(PN_ABP)
    local clsA = valid(cls) and try(function() return cls:GetAddress() end) or nil
    local off = valid(cls) and pnPoseOffset(cls) or nil
    if not akA or not clsA then log("piano: no camera component (" .. tostring(akA) .. ") or animation class (" .. tostring(clsA) .. ")"); return nil end
    log(string.format("piano: found the piano (camera %s), 13 notes, hand pose at +0x%X", name(cam), off or 0))
    return { ak = akA, ev = ev, cls = clsA, off = off or 0 }
end
function pnKeyLines(pc)
    local want, lines, src = {}, {}, "defaults"
    for i, a in ipairs(PN_ACTIONS) do want[a] = i end
    local function scan(arr)
        local n = 0
        pcall(function()
            arr:ForEach(function(_, el)
                local m = el:get()
                local an = try(function() return m.ActionName:ToString() end)
                local kn = try(function() return m.Key.KeyName:ToString() end)
                local i = an and want[an]
                if i and kn and kn ~= "None" then lines[#lines + 1] = "key " .. (i - 1) .. " " .. kn; n = n + 1 end
            end)
        end)
        return n
    end
    local pi = valid(pc) and try(function() return pc.PlayerInput end) or nil
    if valid(pi) and scan(pi.ActionMappings) > 0 then src = "the player's mappings" end
    if #lines == 0 then
        local is = StaticFindObject("/Script/Engine.Default__InputSettings")
        if valid(is) and scan(is.ActionMappings) > 0 then src = "the input settings" end
    end
    if #lines == 0 then
        for i, ks in ipairs(PN_DEFAULT_KEYS) do for _, k in ipairs(ks) do lines[#lines + 1] = "key " .. (i - 1) .. " " .. k end end
    end
    local shown = {}
    for _, l in ipairs(lines) do
        local i, k = l:match("^key (%d+) (%S+)$")
        local a = PN_ACTIONS[tonumber(i) + 1]
        shown[a] = (shown[a] and shown[a] .. "/" or "") .. k
    end
    local s = {}
    for _, a in ipairs(PN_ACTIONS) do s[#s + 1] = a .. "=" .. (shown[a] or "-") end
    log("piano: our keys from " .. src .. ": " .. table.concat(s, " "))
    return lines
end
function pnWrite(lines, what)
    local text = table.concat(lines, "\n") .. "\n"
    if text == pnSent then return end
    pnSent = text
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.piano", "w")
    if f then f:write(text); f:close() end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("piano\n"); c:close() end
    log("piano: " .. what)
end
function pnMaxOutId()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.pianoout", "r")
    if not f then return 0 end
    local text = f:read("*a") or ""
    f:close()
    local mx = 0
    for id in text:gmatch("(%d+) %d+ %d+\n") do mx = math.max(mx, tonumber(id)) end
    return mx
end
-- Hands (11-09): the camera does more than PoseChise per press: Switcher alternates IsPianoPlay / IsPianoPlay2 = true (the animation's state machine enters the
-- playing state on it and clears the flag itself), OnSleep1 and SleepCancel keep it awake. CoopNative hands over every note it plays (CoopNative.pianofx).
pnFlip, pnFxN = false, 0
function pnPose(mask)
    local a, b
    for i = 0, 12 do
        if mask & (1 << i) ~= 0 then
            if not a then a = i elseif not b then b = i end
        end
    end
    if not a then return 0 end
    if not b then return a + 1 end
    local base = 13
    for i = 0, a - 1 do base = base + (12 - i) end
    return base + (b - a)
end
function pnHands(anim, mask, who)
    if not valid(anim) then return false end
    local pose = pnPose(mask)
    pnFlip = not pnFlip
    local okp = pcall(function() anim.PoseChise = pose end)
    local okf = pcall(function() if pnFlip then anim.IsPianoPlay = true else anim.IsPianoPlay2 = true end end)
    local oks = pcall(function() anim:SleepCancel() end)
    pnFxN = pnFxN + 1
    if pnFxN <= 12 or pnFxN % 40 == 0 then
        log(string.format("piano: hands %s: pose %d (%s), flag %s %s, SleepCancel %s | now play %s/%s pose %s", who, pose, tostring(okp), pnFlip and "IsPianoPlay" or "IsPianoPlay2", tostring(okf), tostring(oks),
            tostring(try(function() return anim.IsPianoPlay end)), tostring(try(function() return anim.IsPianoPlay2 end)), tostring(try(function() return anim.PoseChise end))))
    end
    return okp and okf
end
function pnFxTick(host, anim)
    local path = WIN64 .. "\\plugins\\CoopNative.pianofx"
    local take = path .. ".take"
    os.remove(take)
    if not os.rename(path, take) then return end
    local f = io.open(take, "r")
    if not f then return end
    local text = f:read("*a") or ""
    f:close()
    os.remove(take)
    local other
    for kind, mask in text:gmatch("(%a) (%d+)") do
        mask = tonumber(mask)
        if kind == "l" then
            pnHands(anim, mask, "ours")
        else
            if other == nil then
                local p = fsOther(host)
                local a = valid(p) and try(function() return p.Mesh:GetAnimInstance() end) or nil
                other = (valid(a) and name(a):find("SittingPianoChair", 1, true)) and a or false
            end
            if other then pnHands(other, mask, "the other player's") end
        end
    end
end
function pnTick(host, now, pc, anim, idx)
    pnHost = host
    if not pnBase then
        if now < pnTryAt then return end
        pnTryAt = now + 5
        pnBase = pnSetup()
        if not pnBase then return end
    end
    local mine = idx == PN_SEAT and not fsMine.standing
    local keys = mine and not host
    if mine or (fsRem.idx or 0) == PN_SEAT then
        local okx, ex = pcall(pnFxTick, host, anim)
        if not okx and not pnFxErr then pnFxErr = true; log("piano hands ERROR " .. tostring(ex):sub(1, 160)) end
    else
        os.remove(WIN64 .. "\\plugins\\CoopNative.pianofx")
    end
    if keys and not pnKeys then pnKeys = pnKeyLines(pc) end
    local ranim = 0
    if (fsRem.idx or 0) == PN_SEAT and not fsRem.standing then
        local p = fsOther(host)
        local a = valid(p) and try(function() return p.Mesh:GetAnimInstance() end) or nil
        if valid(a) and name(a):find("SittingPianoChair", 1, true) then ranim = try(function() return a:GetAddress() end) or 0 end
    end
    local manim = keys and valid(anim) and try(function() return anim:GetAddress() end) or 0
    if mine and not pnRecOn then pnSentId = pnMaxOutId() end
    pnRecOn = mine
    local L = { string.format("ak %X", pnBase.ak) }
    for i, a in ipairs(pnBase.ev) do L[#L + 1] = string.format("ev %d %X", i - 1, a) end
    L[#L + 1] = string.format("cls %X", pnBase.cls)
    L[#L + 1] = "off " .. pnBase.off
    L[#L + 1] = "rec " .. (mine and 1 or 0)
    L[#L + 1] = "keys " .. (keys and 1 or 0)
    L[#L + 1] = string.format("ranim %X", ranim)
    L[#L + 1] = string.format("manim %X", manim)
    if keys then for _, l in ipairs(pnKeys) do L[#L + 1] = l end end
    pnWrite(L, (mine and (keys and "we play (our keys read by CoopNative)" or "we play") or "we listen") .. (ranim ~= 0 and ", the other player is at the piano" or ""))
end
function pnClear()
    if pnSent then pnWrite({ "rec 0", "keys 0" }, "off (not in Home Base)") end
    pnBase, pnRecOn, pnSent, pnKeys, pnTryAt = nil, false, nil, nil, 0
end
function pnSendNew()
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.pianoout", "r")
    if not f then return end
    local text = f:read("*a") or ""
    f:close()
    local mx = 0
    for id in text:gmatch("(%d+) %d+ %d+\n") do mx = math.max(mx, tonumber(id)) end
    if mx < pnSentId then
        log("piano: press counter started over (" .. mx .. " < " .. pnSentId .. "): sending from the start")
        pnSentId = 0
    end
    for id, ms, mask in text:gmatch("(%d+) (%d+) (%d+)\n") do
        id = tonumber(id)
        if id > pnSentId then
            pnSentId = id
            local t4, m = (tonumber(ms) // 4) % 2048, tonumber(mask) % 8192
            if pnHost then fsToGuests(string.format("CoopFS:piano:%d:%d", t4, m)) else fsToHost(12, t4 * 8192 + m) end
            pnSentN = pnSentN + 1
            if pnSentN <= 10 or pnSentN % 50 == 0 then log("piano: press " .. id .. " sent (mask " .. m .. ", " .. pnSentN .. " so far)") end
        end
    end
end
-- Taken seats (owner 11-07: he could sit on the chair the other player was sitting on). While the other player sits (fsRem.idx > 0, until his "up" with seat 0,
-- so also during his getting-up animation) the seat trigger nearest to where his copy stood when he sat is closed on this PC (CoopNative "taken").
-- Picked once per sitting, from his position at the "sit" message (he stands at the trigger point then; the seat move comes 0.5 s later), retried each second
-- while none is found within 200.
fsTaken = { a = 0, idx = 0, tryAt = 0, sent = 0 }
function fsTakenSend(a, why)
    if a == fsTaken.sent then return end
    fsTaken.sent = a
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("taken %X\n", a)); c:close() end
    log("flavor: " .. why)
end
function fsTakenTick(host, now)
    local ri = fsRem.idx or 0
    if ri == 0 then
        fsTaken.a, fsTaken.idx = 0, 0
        fsTakenSend(0, "no seat taken by the other player")
        return
    end
    if fsTaken.idx == ri and (fsTaken.a ~= 0 or now < fsTaken.tryAt) then return end
    fsTaken.idx, fsTaken.tryAt = ri, now + 1
    local p = fsOther(host)
    local at = valid(p) and try(function() return p:K2_GetActorLocation() end) or nil
    if not at then return end
    local best, bd, bn = nil, 200 * 200, nil
    for _, q in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        local n = valid(q) and name(q) or ""
        if n:find("FieldTriggerMessage_Sitting", 1, true) then
            -- the trigger point is the binding sphere (the prompt comes when the capsule touches it), not always the actor's root
            local ba = try(function() return q.BindingArea end)
            local l = (valid(ba) and try(function() return ba:K2_GetComponentLocation() end)) or try(function() return q:K2_GetActorLocation() end)
            if l then
                local d = (l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + ((l.Z - at.Z) * 0.5) ^ 2
                if d < bd then best, bd, bn = q, d, n end
            end
        end
    end
    if not best then return end
    fsTaken.a = try(function() return best:GetAddress() end) or 0
    if fsTaken.a ~= 0 then fsTakenSend(fsTaken.a, string.format("the other player sits at %s (%.0f away): closed for us", bn, math.sqrt(bd))) end
end
function pnIn(text)
    local t4, m = text:match("^CoopFS:piano:(%d+):(%d+)$")
    if not t4 then return end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.pianoin", "a")
    if f then f:write("p " .. t4 .. " " .. m .. "\n"); f:close() end
end
function flavorSyncTick()
    if not FS_ON then return end
    local now = os.clock()
    if now - fsAt < 0.2 then return end
    fsAt = now
    local gs = appGS()
    if not valid(gs) then return end
    local host = try(function() return gs.Role end) == 3
    if host then fsHostIn() else fsGuestIn() end
    fsIn = {}
    if fsRem.swapAt and now >= fsRem.swapAt then
        fsRem.swapAt = nil
        fsApplySit(fsRem.swapHost, 0)
    end
    if now - fsBaseAt > 1 then fsBaseAt = now; fsInBase = hbInBase() end
    if not fsInBase then
        if fsRem.idx ~= 0 then fsRem.idx = 0 end
        fsMine = { idx = 0, since = 0, sent = true }
        fsHello, fsJukeSeen = false, {}
        if fsSeatsSent then fsSeatsWrite("me 0\n", "cleared"); fsSeatsSent = nil end
        pcall(pnClear)
        if fsTaken.sent ~= 0 then pcall(fsTakenSend, 0, "no seat taken (not in Home Base)") end
        fsTaken.a, fsTaken.idx = 0, 0
        fsSeatsSince, fsMyChar = 0, nil
        fsSeatOn, fsTrigOff, fsSeatObjs, fsSeatSeen, fsSeatIn = {}, {}, {}, {}, nil
        fsRem.swapAt = nil
        fsHeadWrite(nil)
        return
    end
    if host and #fsGuests() == 0 then return end
    if not host and not fsHello then fsHello = true; fsToHost(8, 0) end
    if not host and not fsKitSent then fsKitSent = fsToHost(9, fsKitNumber()) end
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    if valid(pawn) and name(pawn):find("BP_Player", 1, true) then fsMyChar = pawn end
    pawn = fsMyChar
    if not valid(pawn) then return end
    fsSeatsTick(host, now)
    local m = try(function() return pawn.Mesh end)
    local anim = valid(m) and try(function() return m:GetAnimInstance() end) or nil
    if not valid(anim) then return end
    local idx = FS_INDEX[(name(anim):gsub("_%d+$", ""))] or 0
    pcall(fsGuestSeatTick, host, now, pc, idx)
    if idx ~= fsMine.idx then
        fsMine = { idx = idx, since = now, sent = idx == 0 }
        if idx == 0 then
            if host then fsToGuests("CoopFS:sit:0") else fsToHost(1, 0) end
            log("flavor: we stood up")
        else
            -- owner 11-07: the other screen should react to the press. The animation class changes the moment the seat takes us; the exact place comes 0.5 s later, with the sit again.
            if host then fsToGuests("CoopFS:sit:" .. idx) else fsToHost(1, idx) end
            log("flavor: we sit down, seat " .. idx)
            if not host then
                local at = try(function() return pawn:K2_GetActorLocation() end)
                local q, d, n = nil, nil, nil
                if at then q, d, n = fsNearestSeat(at, 250) end
                fsMySeat = q
                log("flavor: our seat is " .. tostring(n) .. (d and string.format(" (%.0f away)", d) or ""))
            end
        end
    end
    local okp, ep = pcall(pnTick, host, now, pc, anim, idx)
    if WSV and not trErr then
        local okq, eq = pcall(trigSurveyTick)
        if not okq then trErr = true; log("trigger survey ERROR " .. tostring(eq):sub(1, 160)) end
    end
    local okt, et = pcall(fsTakenTick, host, now)
    if not okt and not fsTakenErr then fsTakenErr = true; log("taken seats ERROR " .. tostring(et):sub(1, 160)) end
    if not okp and not pnErr then pnErr = true; log("piano ERROR " .. tostring(ep):sub(1, 160)) end
    if fsMine.idx > 0 and not fsMine.sent and now - fsMine.since >= 0.5 then   -- the seat move comes a moment after the animation
        fsMine.sent = true
        if host then
            local loc0 = try(function() return pawn:K2_GetActorLocation() end)
            local rot0 = try(function() return pawn:K2_GetActorRotation() end)
            if loc0 and rot0 then fsToGuests(string.format("CoopFS:seatpos:%d:%d:%d:%d", math.floor(loc0.X), math.floor(loc0.Y), math.floor(loc0.Z), math.floor(rot0.Yaw))) end
            fsToGuests("CoopFS:sit:" .. fsMine.idx)
        else
            local loc = try(function() return pawn:K2_GetActorLocation() end)
            local rot = try(function() return pawn:K2_GetActorRotation() end)
            if loc and rot then
                fsToHost(2, math.floor(loc.X) + 8388608)
                fsToHost(3, math.floor(loc.Y) + 8388608)
                fsToHost(4, math.floor(loc.Z) + 8388608)
                fsToHost(5, math.floor((rot.Yaw + 360) * 10))
            end
            fsToHost(1, fsMine.idx)
        end
        log("flavor: we sat down, seat " .. fsMine.idx)
        fsHeadY, fsHeadP = 100000, 100000
        os.remove(WIN64 .. "\\plugins\\CoopNative.stand")
    end
    if fsMine.idx > 0 and fsMine.sent then
        -- our camera, which is what the animation reads; 11-06 22:3x: DirectionYaw written from here was overwritten every frame
        local cmr = valid(pc) and try(function() return pc.PlayerCameraManager end) or nil
        local r = valid(cmr) and try(function() return cmr:GetCameraRotation() end) or nil
        local y, pt = r and try(function() return r.Yaw end), r and try(function() return r.Pitch end)
        local px = try(function() return anim.PressX end) == true
        if type(y) == "number" and type(pt) == "number" then
            y, pt = (y + 180) % 360 - 180, (pt + 180) % 360 - 180
            if math.abs(y - fsHeadY) > 2 or math.abs(pt - fsHeadP) > 2 or px ~= fsHeadX then
                fsHeadY, fsHeadP, fsHeadX = y, pt, px
                local yi, pi = math.floor(y), math.floor(pt)
                fsHeadLogs = fsHeadLogs + 1
                if fsHeadLogs <= 6 then log(string.format("flavor: head out: yaw %d pitch %d press %s", yi, pi, tostring(px))) end
                if host then fsToGuests(string.format("CoopFS:head:%d:%d:%d", yi, pi, px and 1 or 0))
                else fsToHost(6, (px and 4194304 or 0) + (yi + 512) * 2048 + pi + 512) end
            end
        end
        if type(y) ~= "number" and fsHeadLogs == 0 then
            fsHeadLogs = 1
            log("flavor: no camera numbers: manager " .. tostring(valid(cmr)) .. ", rotation " .. tostring(r))
        end
        local sf = not fsMine.standing and io.open(WIN64 .. "\\plugins\\CoopNative.stand", "r")
        if sf then sf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.stand") end
        if not fsMine.standing and (sf or try(function() return anim.isSittingEnd end) == true) then
            fsMine.standing, fsMine.standAt = true, now
            if host then fsToGuests("CoopFS:stand") else fsToHost(10, 0) end
            log("flavor: we are standing up")
        end
    end
    if now - fsJukeAt > 0.5 then
        fsJukeAt = now
        for id, e in ipairs(fsJukes()) do
            local jx, on = try(function() return e.j.SelectIndex end), try(function() return e.j.bShouldPlay end)
            if type(jx) == "number" then
                local key = jx .. ":" .. tostring(on == true)
                if fsJukeSeen[id] == nil then fsJukeSeen[id] = key
                elseif key ~= fsJukeSeen[id] then
                    fsJukeSeen[id] = key
                    if host then fsToGuests(string.format("CoopFS:juke:%d:%d:%d", id, jx, on and 1 or 0)) else fsToHost(7, id * 4096 + jx * 2 + (on and 1 or 0)) end
                    log("flavor: our jukebox " .. e.n .. " -> track " .. jx .. ", " .. (on and "on" or "off"))
                end
            end
        end
    end
end
local function guestRestRequest()
    local f = io.open(RESTREQ, "r"); if not f then return end
    f:close(); os.remove(RESTREQ)
    local okc, comp = pcall(writeMyComponent)
    -- item 6b (2026-10-30): ask the host for an enemy reset (its CoopNative takes Server_AddExp(-2601) as "the guest rested")
    if okc and valid(comp) then
        local oks = pcall(function() comp:Server_AddExp(-2601) end)
        log("guest rest: enemy reset asked from the host " .. tostring(oks))
    end
    local opened = openCheckpointMenu(1)
    disableUntil, disabledLogged = os.clock() + 3, false
    menuWatch = opened and true or false
    guestMenuOpenAt = opened and os.clock() or nil
    if opened then menuClosedAt = nil end
    if opened then pcall(fsToHost, 15, 1) end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if valid(mine) then
        local before = try(function() return helper:GetHealth(mine) end)
        local max = try(function() return helper:GetMaxHealth(mine) end)
        local ok = type(max) == "number" and pcall(function() helper:SetHealth(mine, max) end)
        healCheck = { p = mine, at = os.clock() }
        log("guest rest: menu " .. tostring(opened) .. ", health " .. tostring(before) .. " -> " .. tostring(max) .. " " .. (ok and "set" or "FAILED"))
        pcall(guestRestRefill, mine)
    end
end
-- 2026-11-25 playthrough (owner: "the rest doesn't seem to restore everything like Ichor ... study up on what the rest function actually
-- does for the player"; "after leveling up, you should be put back to full health"). A guest's rest skips the Mistle's own rest (it runs
-- host-only parts), so the player part of a rest is done here with the game's own calls: health and Ichor to their maximum, the Regen
-- charges back (ResetRegenerationUsageCount), status effects cleared (ClearAllCondition), items topped up from storage
-- (ReplenishItemsFromStorage, the auto-replenish of a rest). While his Mistle menu is open, health and Ichor are kept at their maximum,
-- so a level-up there (it raises the maximum) also ends at full health. Off with guest_rest_full=0.
function guestRestRefill(mine)
    if iniHas("guest_rest_full=0") then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not valid(mine) or not valid(helper) then return end
    local i0 = try(function() return helper:GetIchor(mine, false) end)
    local imax = try(function() return helper:GetMaxIchor(mine) end)
    local oki = type(imax) == "number" and imax > 0 and pcall(function() helper:SetIchor(mine, imax) end)
    local r0 = try(function() return helper:GetRegenerationUsageCount(mine) end)
    local okr = pcall(function() helper:ResetRegenerationUsageCount(mine) end)
    local r1 = try(function() return helper:GetRegenerationUsageCount(mine) end)
    local okc = pcall(function() helper:ClearAllCondition(mine) end)
    local okp = false
    local icls = StaticFindObject("/Script/Extensions.ItemComponent")
    local ic = valid(icls) and try(function() return mine:GetComponentByClass(icls) end) or nil
    if valid(ic) then okp = pcall(function() ic:ReplenishItemsFromStorage() end) end
    log(string.format("guest rest: Ichor %s -> %s %s, Regen uses %s -> %s %s, status effects cleared %s, items from storage %s",
        tostring(i0), tostring(imax), oki and "set" or "FAILED", tostring(r0), tostring(r1), okr and "reset" or "FAILED", tostring(okc),
        valid(ic) and tostring(okp) or "no item component"))
    grFullAt, grFullPawn = os.clock(), mine
end
grFullAt, grFullPawn, grFullLogs = -1000, nil, 0
function guestRestKeepFull()
    if not menuWatch or iniHas("guest_rest_full=0") then return end
    local now = os.clock()
    if now - grFullAt < 0.5 then return end
    grFullAt = now
    local mine = try(function() return localPC().Pawn end)
    if not valid(mine) then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local hp, hmax = try(function() return helper:GetHealth(mine) end), try(function() return helper:GetMaxHealth(mine) end)
    local ic, imax = try(function() return helper:GetIchor(mine, false) end), try(function() return helper:GetMaxIchor(mine) end)
    local did = {}
    if type(hp) == "number" and type(hmax) == "number" and hp < hmax - 0.5 and pcall(function() helper:SetHealth(mine, hmax) end) then
        did[#did + 1] = string.format("health %.0f -> %.0f", hp, hmax)
    end
    if type(ic) == "number" and type(imax) == "number" and ic < imax - 0.05 and pcall(function() helper:SetIchor(mine, imax) end) then
        did[#did + 1] = string.format("Ichor %.1f -> %.1f", ic, imax)
    end
    if #did > 0 then
        grFullLogs = grFullLogs + 1
        if grFullLogs <= 30 then log("guest rest: menu open, kept full (a level-up raises the maximum): " .. table.concat(did, ", ")) end
    end
end
local function guestRestHealCheck()
    if not healCheck or os.clock() - healCheck.at < 3 then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    log("guest rest: health 3 s later " .. tostring(valid(healCheck.p) and try(function() return helper:GetHealth(healCheck.p) end)))
    healCheck = nil
end
-- Guest level-up: CoopNative noted a LevelUpPlayer(+N) on our side (it does not stick on a guest); ask the host to do it for our
-- character by sending Server_AddExp(0) once per level from our own HumanContextComponent.
local lvlWatch
local LEVELUP_FILE = WIN64 .. "\\plugins\\CoopNative.levelup"
local function guestLevelUpRelay()
    local f = io.open(LEVELUP_FILE, "r"); if not f then return end
    local n = tonumber((f:read("*a") or ""):match("%d+") or "0") or 0; f:close(); os.remove(LEVELUP_FILE)
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    local comp = ownHumanContext()
    local sent = 0
    if valid(comp) then
        for _ = 1, n do if pcall(function() comp:Server_AddExp(0) end) then sent = sent + 1 end end
    end
    log("guest level-up: +" .. n .. " asked the host (" .. sent .. " x Server_AddExp(0) from " .. (valid(comp) and name(comp) or "no component") .. ")")
    -- research (session 8): measure our component's level right away and over the next seconds (does it revert, and when?)
    if valid(comp) then lvlWatch = { a = try(function() return comp:GetAddress() end), at = os.clock(), step = 0 } end
end
-- Resync after the guest's Mistle menu (session 8): level, gifts and equipment are synced only once, at the join, per component
-- (ServerInitialDataSync; bIsInitialSynced). When his menu closes, clear the flags on his pawn and its components so the game sends
-- the initial sync again with his changed data; CoopNative logs the SYNC calls on both PCs.
local function resyncAfterMenu()
    if not menuWatch then return end
    local m = FindFirstOf("WDT_CheckpointMenu_C")
    -- IsMenuOpen stayed true after the menu was closed (update 35): use visibility, and log the state when it changes
    local st = valid(m) and (tostring(try(function() return m:IsMenuOpen() end)) .. "/" .. tostring(try(function() return m:IsMenuVisible() end)) ..
        "/" .. tostring(try(function() return m:GetVisibility() end))) or "gone"
    if st ~= lastMenuState then lastMenuState = st; log("guest rest: menu open/visible/visibility = " .. st) end
    local open = valid(m) and try(function() return m:IsMenuVisible() end)
    -- a submenu (level up etc.) hides the main menu: count as open while any checkpoint submenu is visible, and wait 2 s
    for _, cls in ipairs({ "WDT_LevelUpMenu_C", "WDT_KetsugiSkillReleaseMenu_C", "WDT_StorageMenu_C", "WDT_PresentBoxMenu_C", "WDT_TeleportMenu_C" }) do
        local sm = FindFirstOf(cls)
        if valid(sm) and try(function() return sm:IsMenuVisible() end) then open = true end
    end
    if open then menuClosedAt = nil; return end
    menuClosedAt = menuClosedAt or os.clock()
    if os.clock() - menuClosedAt < 2 then return end
    if guestMenuOpenAt and os.clock() - guestMenuOpenAt < 2.5 then menuClosedAt = nil; return end
    menuClosedAt = nil
    menuWatch = false
    guestMenuOpenAt = nil
    pcall(fsToHost, 15, 0)
    -- 11-06 22:21: the host's game had crashed, he was back in his own world and this resync still ran: the game's join-time sender never returned (realloc fatal error).
    -- Only with a host: the game state has role 1 on a guest and 3 when he is alone.
    local gsr = appGS()
    if not valid(gsr) or tostring(try(function() return gsr.Role end)) ~= "1" then log("guest rest: no host any more, no resync"); return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return end
    local before = tostring(try(function() return mine.bIsInitialSynced end))
    local ok = pcall(function() mine.bIsInitialSynced = false end)
    -- only our own components (update 37 walked every AppActorComponent in the world and UE4SS crashed)
    local n = 0
    local cls = StaticFindObject("/Script/Extensions.AppActorComponent")
    local comps = valid(cls) and try(function() return mine:GetComponentsByClass(cls) end) or {}
    for _, c in ipairs(comps) do
        local cc = try(function() return c:get() end) or c
        if valid(cc) and pcall(function() cc.bIsInitialSynced = false end) then n = n + 1 end
    end
    log("guest rest: menu closed -> resync: character flag " .. before .. " -> false (" .. tostring(ok) .. "), " .. n .. " component flag(s) cleared")
    -- clearing the flags alone sends nothing (update 38): have CoopNative call the game's join-time sender on our pawn
    local addr = try(function() return mine:GetAddress() end)
    local f = addr and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if f then f:write(string.format("syncall %X\n", addr)); f:close() end
    log("guest rest: syncall " .. (f and "requested" or "FAILED"))
end
local LVL_STEPS = { 0, 1, 3, 6 }
local function guestLevelWatch()
    -- CoopNative writes CoopNative.lvlwatch after a redirected level-up: watch our own HumanContextComponent
    local wf = io.open(WIN64 .. "\\plugins\\CoopNative.lvlwatch", "r")
    if wf then
        wf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.lvlwatch")
        local pc = localPC()
        local mine = valid(pc) and try(function() return pc.Pawn end) or nil
        local c = ownHumanContext()
        if c then lvlWatch = { a = try(function() return c:GetAddress() end), at = os.clock(), step = 0 } end
    end
    if not lvlWatch or not lvlWatch.a then return end
    local due = LVL_STEPS[lvlWatch.step + 1]
    if not due then lvlWatch = nil; return end
    if os.clock() - lvlWatch.at < due then return end
    lvlWatch.step = lvlWatch.step + 1
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if f then f:write(string.format("lvlinfo %X\n", lvlWatch.a)); f:close() end
end
-- Test helper (host, test copy only; session 10 prep): "bosshp1" in CoopProbe.cmd sets the bosses of the running fight to 1
-- health, so the next hit kills them through the normal death path. Boss lookup after Rikka230's CoopDevTools: the boss areas
-- whose CurrentPhase is 1 or 2 and their Enemies; if none is listed, every living spawned boss (a second phase is not listed).
local function bossesInFight()
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local found, fighting = {}, false
    for _, a in ipairs(FindAllOf("BossAreaBase") or {}) do
        local phase = valid(a) and try(function() return a.CurrentPhase end)
        if phase == 1 or phase == 2 then
            fighting = true
            pcall(function()
                a.Enemies:ForEach(function(_, e)
                    local x = e:get()
                    if valid(x) and try(function() return helper:IsBoss(x) end) and not try(function() return helper:IsDeath(x) end) then
                        found[#found + 1] = x
                    end
                end)
            end)
        end
    end
    if fighting and #found == 0 then
        for _, x in ipairs(FindAllOf("EnemyCommonBase") or {}) do
            if valid(x) and try(function() return helper:IsBoss(x) end) and not try(function() return helper:IsDeath(x) end) then
                found[#found + 1] = x
            end
        end
    end
    return found, helper
end
-- (11-29, owner: "try and create a script that auto sets the boss to 1 hp (only for debugging purposes)") test switch auto_boss_hp1=1
-- (host, test copies only): once a boss fight runs, each boss in it is set to 1 health once (the same as the "bosshp1" command)
autoBossDone, autoBossAt = {}, 0
function autoBossTick()
    if not iniHas("auto_boss_hp1=1") or os.clock() - autoBossAt < 1 then return end
    autoBossAt = os.clock()
    if grRoleNow() ~= 3 then return end
    local list, helper = bossesInFight()
    for _, x in ipairs(list) do
        local xa = try(function() return x:GetAddress() end)
        if xa and not autoBossDone[xa] then
            autoBossDone[xa] = true
            local ok, e = pcall(function() helper:SetHealth(x, 1) end)
            log("auto boss: " .. name(x) .. " -> 1 health " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 120))) .. " (test switch auto_boss_hp1)")
        end
    end
end
-- Guest in the post-boss cutscene (guest_outro=1, guest; session 10): the boss intro reaches the guest through the boss area's
-- MulticastExecuteFlowDiagramWithCallback(PrePhase1Event); the post-boss cutscene (FinishEvent, type 3) never started on his side.
-- When CoopNative reports the boss battle's finish (CoopNative.outro = the area's address), call the multicast with type 3 on that
-- area here: on a client a multicast called locally runs locally, so his game starts the same cutscene as the host.
local OUTRO_PATH = WIN64 .. "\\plugins\\CoopNative.outro"
do local f = io.open(OUTRO_PATH, "r"); if f then f:close(); os.remove(OUTRO_PATH) end end
-- Boss door after the kill (2026-11-03, owner: on the guest the fog wall at the boss room entrance stayed after the boss died;
-- in single player it is gone). When the guest's outro starts (the boss is dead), remember that boss area; from then on, for the
-- rest of the game run, every boss wall (ABossWallBase: BlockWall +0x380 blocking volume, MistWall +0x388) within 120 m of that
-- area is switched off every 3 s: mist off (SetStateMistWall false, OnDeactivate, DestructEffect, hidden) and the blocking
-- volume without collision. His own logic switched walls back on before, hence the repetition.
deadBossAreas, bossWallAt = {}, -1000
function bossWallsOff()
    -- (12-10) CoopNative names every boss area that starts on a guest's PC with its boss already beaten (the host's check): its walls
    -- go off at once and stay off, like those of a boss he saw die (before: only those, so beaten bosses from the save kept their mist)
    local bf = io.open(WIN64 .. "\\plugins\\CoopNative.arenabeaten", "r")
    if bf then
        local t = bf:read("*a") or ""; bf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.arenabeaten")
        for hex in t:gmatch("%x+") do
            local want = tonumber(hex, 16)
            for _, a in ipairs(FindAllOf("BossAreaBase") or {}) do
                if valid(a) and try(function() return a:GetAddress() end) == want then
                    local al = try(function() return a:K2_GetActorLocation() end)
                    local known = false
                    for _, d in ipairs(deadBossAreas) do
                        if al and (d.X - al.X) ^ 2 + (d.Y - al.Y) ^ 2 + (d.Z - al.Z) ^ 2 < 100 * 100 then known = true end
                    end
                    -- quiet: a boss beaten before - the host's game has these walls simply off (no dissolve effect, which belongs to the kill)
                    if al and not known then deadBossAreas[#deadBossAreas + 1] = { X = al.X, Y = al.Y, Z = al.Z, quiet = true } end
                    log("boss door: " .. name(a) .. " started here with its boss beaten (the host's check) -> its walls go off" .. (known and " (known)" or ""))
                    bossWallAt = -1000
                    bossWallFastUntil = os.clock() + 5   -- the first 5 s: every tick (his copy turns them back on at its intro)
                    bossArenaStart = os.clock()
                    -- (12-10 v0.403: Oliver's footsteps, bark and landing came from the hidden SK_OliverEvil_14 on his PC, never on the
                    -- host's) his copies of a beaten boss's pre-fight figures are made as inert as the host's: no anim notifies, the
                    -- animation stopped, the mesh not ticking
                    local inert = 0
                    pcall(function()
                        a.PreStartSKActorList:ForEach(function(_, e)
                            local sk = e:get()
                            if valid(sk) then
                                pcall(function() sk.bShouldDoAnimNotifies = false end)
                                local mc = try(function() return sk.SkeletalMeshComponent end)
                                if valid(mc) then
                                    pcall(function() mc:Stop() end)
                                    pcall(function() mc:SetComponentTickEnabled(false) end)
                                end
                                pcall(function() sk:SetActorTickEnabled(false) end)
                                inert = inert + 1
                            end
                        end)
                    end)
                    log("boss door: " .. inert .. " pre-fight figure(s) of " .. name(a) .. " made inert (no animation, no sounds)")
                end
            end
        end
    end
    if bossWallFastUntil and os.clock() < bossWallFastUntil then bossWallAt = -1000 end
    if #deadBossAreas == 0 or os.clock() - bossWallAt < 1 then return end
    bossWallAt = os.clock()
    for _, w in ipairs(FindAllOf("BossWallBase") or {}) do
        local wl = valid(w) and try(function() return w:K2_GetActorLocation() end)
        local near, loud = false, false
        if wl then
            for _, a in ipairs(deadBossAreas) do
                local dx, dy, dz = wl.X - a.X, wl.Y - a.Y, wl.Z - a.Z
                if dx * dx + dy * dy + dz * dz < 12000 * 12000 then near = true; if not a.quiet then loud = true end end
            end
        end
        if near then
            local mist = try(function() return w.MistWall end)
            local block = try(function() return w.BlockWall end)
            local changed = false
            if valid(mist) and (try(function() return mist.bProcessEnable end) ~= false or not try(function() return mist.bHidden end)) then
                -- (12-10 v0.401: "the fog wall appears for a split second but then disappears") the dissolve (tick on, OnDeactivate,
                -- DestructEffect) only for a boss he saw die; a boss beaten before just has its mist off, as on the host's PC
                if loud then pcall(function() mist:SetActorTickEnabled(true) end) end
                pcall(function() mist:SetStateMistWall(false, true) end)
                if loud then
                    pcall(function() mist:OnDeactivate(true) end)
                    pcall(function() mist:DestructEffect() end)
                end
                pcall(function() mist:SetActorHiddenInGame(true) end)
                changed = true
            end
            if valid(block) and try(function() return block:GetActorEnableCollision() end) ~= false then
                pcall(function() block:SetActorEnableCollision(false) end)
                changed = true
            end
            if changed then log("boss door: " .. name(w) .. " off" .. (loud and " with the dissolve" or " quietly") .. (bossArenaStart and string.format(" %.2f s after the arena start", os.clock() - bossArenaStart) or "") .. " (mist " .. (valid(mist) and name(mist) or "-") .. ", block " .. (valid(block) and name(block) or "-") .. ")") end
        end
    end
end
local function guestOutro()
    local f = io.open(OUTRO_PATH, "r"); if not f then return end
    local t = f:read("*a") or ""; f:close(); os.remove(OUTRO_PATH)
    if not iniHas("guest_outro=1") then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end   -- guests only
    local want = tonumber(t:match("%x+") or "", 16)
    for _, a in ipairs(FindAllOf("BossAreaBase") or {}) do
        if valid(a) and try(function() return a:GetAddress() end) == want then
            local ok, e = pcall(function() a:MulticastExecuteFlowDiagramWithCallback(3) end)
            local al = try(function() return a:K2_GetActorLocation() end)
            if al then deadBossAreas[#deadBossAreas + 1] = { X = al.X, Y = al.Y, Z = al.Z }; log("boss door: " .. name(a) .. " is done, its walls go off") end
            log("guest outro: " .. name(a) .. ":MulticastExecuteFlowDiagramWithCallback(FinishEvent) -> " .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 140))))
            return
        end
    end
    log("guest outro: boss area 0x" .. t .. " not found")
end
-- Test start position (owner, 2026-11-03): walking to the boss took long. test_mark=X,Y,Z in CoopNative.ini; with
-- test_mark_autotp=1 our character is moved there once per game run, 8 s after it first appears; "tp" in CoopProbe.cmd any time.
-- Blood code sync (2026-11-03, owner: after the boss the guest saw the "blood code acquired" message, but the code was not in
-- his list; the Get_<X>BC flag alone does not unlock it). The host watches its own acquired blood codes
-- (CharacterHelper:GetAcquiredBloodCodeList) and sends every new one by asset path (ClientMessage "CoopBC:<path>"); the guest
-- loads that asset and calls CharacterHelper:AcquireBloodCode(his character, article, forced, no indication).
bcKnown, bcAt, bcIn = nil, -1000, {}
-- entries may come wrapped (RemoteUnrealParam): unwrap with :get()
local function bcObj(v)
    if valid(v) then return v end
    local g = try(function() return v:get() end)
    if valid(g) then return g end
    return nil
end
local function bcPath(a)
    local full = try(function() return a:GetFullName() end)
    return full and full:match("^%S+%s+(.+)$") or full
end
function bloodCodeSyncHost()
    if os.clock() - bcAt < 2 then return end
    bcAt = os.clock()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local ok, list = pcall(function() return helper:GetAcquiredBloodCodeList(mine) end)
    local now = {}
    -- (2026-11-03: nothing was logged; the result may be a Lua table or a TArray object, and the call may need an out table)
    if ok and type(list) == "table" then
        for _, v in pairs(list) do local a = bcObj(v); local pth = a and bcPath(a); if pth then now[pth] = true end end
    elseif ok and list then
        pcall(function() list:ForEach(function(_, e) local a = e:get(); local pth = valid(a) and bcPath(a); if pth then now[pth] = true end end) end)
    end
    if next(now) == nil then
        local out = {}
        pcall(function() helper:GetAcquiredBloodCodeList(mine, out) end)
        local arr = out.ReturnValue or out[1]
        if type(arr) == "table" then for _, a in pairs(arr) do local pth = valid(a) and bcPath(a); if pth then now[pth] = true end end
        elseif arr then pcall(function() arr:ForEach(function(_, e) local a = e:get(); local pth = valid(a) and bcPath(a); if pth then now[pth] = true end end) end) end
    end
    if next(now) == nil then
        if not bcWarned then
            bcWarned = true
            local n, first = 0, nil
            if type(list) == "table" then for k, v in pairs(list) do n = n + 1; if not first then first = tostring(k) .. ":" .. type(v) .. ":" .. tostring(v) end end end
            log("blood code sync: list unreadable (call ok=" .. tostring(ok) .. ", type " .. type(list) .. ", " .. n .. " entries, first " .. tostring(first) .. ")")
        end
        return
    end
    if not bcKnown then
        local n = 0
        for _ in pairs(now) do n = n + 1 end
        bcKnown = now
        log("blood code sync: " .. n .. " codes known at the start")
        return
    end
    for pth in pairs(now) do
        if not bcKnown[pth] then
            bcKnown[pth] = true
            -- (11-30 22:30, owner: "when the host gets the blood code, the guest gets it too ... awkward for when you get a blood code via
            -- dialogue. make it so that dialogue blood codes like this one are gotten independently") story_mode=host: a code our game
            -- gave during one of our conversations goes with that conversation's name; the guest's PC keeps it until he has heard it
            local talk = iniHas("story_mode=host") and sgTalkSeen and os.clock() - sgTalkSeen.at < 4 and sgTalkSeen.cls or nil
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then
                    pcall(function() c:ClientMessage("CoopBC:" .. pth .. (talk and ("\t" .. talk) or ""), FName("None"), 0) end)
                end
            end
            log("blood code sync: new blood code " .. pth .. (talk and (" from our conversation " .. talk .. " -> sent to the guests for when they hear it themselves") or " -> sent to the guests"))
        end
    end
end
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text and text:find("^CoopBC:") then bcIn[#bcIn + 1] = text:sub(8) end
    end)
end)
-- story_mode=host: a code from a host conversation waits while that conversation is held here (his own game gives it when he hears it);
-- once nothing of it is held any more (heard, or caught up without hearing it: leaving Home Base, a shared scene) and 6 s have passed,
-- it is given if he still does not have it
bcTalkWait = {}
function bcTalkWaitTick(pc, mine, helper)
    if #bcTalkWait == 0 then return end
    local keep = {}
    for _, d in ipairs(bcTalkWait) do
        local held = false
        for _, h in ipairs(sgHolds or {}) do if h.talk == d.talk then held = true end end
        if held or os.clock() - d.at < 6 then keep[#keep + 1] = d
        else
            local a = StaticFindObject(d.pth)
            if not valid(a) then pcall(function() a = LoadAsset(d.pth) end) end
            local had = valid(a) and try(function() return helper:IsAcquiredBloodCode(mine, a) end)
            local ok = valid(a) and not had and pcall(function() helper:AcquireBloodCode(mine, a, true, false) end)
            log("blood code sync: " .. d.pth .. " (the host's conversation " .. d.talk .. ") " .. (not valid(a) and "NOT FOUND" or (had and "already ours from our own conversation" or ("not heard here, given now: " .. tostring(ok)))))
        end
    end
    bcTalkWait = keep
end
-- (12-01, Rikka's issue #1 point 6: his save took the host's look and code name after a session ended) save_identity_guard=1, both PCs:
-- while we are alone (no online multiplay) our character's code name, name and body type are taken as ours (again after every session
-- that ended with them unchanged); alone after a session with something different, plugins\CoopNative.saveblock stops the game's saves
-- (CoopNative) and a message asks to restart the game, which loads the character from the save on disk. Removed when they match again.
os.remove(WIN64 .. "\\plugins\\CoopNative.saveblock")
idRec, idSession, idBlocked, idAt, idMsgAt = nil, false, false, -1000, -1000
idInBlock = false   -- (12-13) saves held during a session while our identity is not ours
function idRead(me)
    local h = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    if not valid(h) then return nil end
    local function str(v) if v == nil then return nil end local ok, x = pcall(function() return v:ToString() end); if ok and x then return x end return tostring(v) end
    local cn = str(try(function() return h:GetCodeName(me) end))
    local nm = str(try(function() return h:GetCharacterName(me) end))
    local male = try(function() return h:IsMaleByAppearance(me) end)
    if cn == nil and nm == nil then return nil end
    return string.format("code name '%s', name '%s', male %s", tostring(cn), tostring(nm), tostring(male))
end
function idMessage(msg)
    local comp = FindFirstOf("BP_NetworkIndicatorUIComponent_C")
    local ok = valid(comp) and pcall(function() comp:ShowActiveUserMessage(FText(msg), 8.0) end)
    if not ok then pcall(hudNotice, msg, 3) end
end
-- Unstuck key (12-01, owner: "a debugging option/unstuck button for the guest/host to respawn the guest character beside the host by
-- pressing one of the function buttons ... useful in the early stages of its release"). unstuck_key (seamless_coop_settings.ini, F8 in the
-- kit): CoopNative reads the key while our window is in front and writes CoopNative.unstuck. Either player's press puts the guest
-- beside the host, done on the host with the guest restore's own staged move (his character held where it is, the game's
-- RequestPlayerSpawn next to us, held until his PC has the levels, floor check, 3 tries); inside a memory his character is put beside
-- ours instead (memplace), as the game's own move cannot work there. His health is kept on the new character (no free heal). Not while a
-- scene plays, while a move for him is under way, while he is down (the game's restore brings him back), and once per 20 s. A guest's
-- press goes to the host (kind 34), the host answers CoopUnstuck:<code>:<n> for his notice. Each press logs both characters' state, so
-- the moment a player got stuck is easy to find in the logs.
UNSTUCK_COOLDOWN = 20
unstuckLast, unstuckAskAt, unstuckPressAt, unstuckFileAt = {}, nil, -1000, -1000
function unstuckState(p)
    if not valid(p) then return "none" end
    local l = try(function() return p:K2_GetActorLocation() end)
    return string.format("%s at %s, movement %s, hidden %s", name(p), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?",
        tostring(try(function() return p.CharacterMovement.MovementMode end)), tostring(try(function() return p.bHidden end)))
end
function unstuckSeqPlaying()
    for _, sp in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
        if valid(sp) and try(function() return sp:IsPlaying() end) then return true end
    end
    return false
end
function unstuckHost(fromGuest, fromKey)
    local our = try(function() return localPC().Pawn end)
    local ourOk = valid(our) and name(our):find("BP_Player_C", 1, true) ~= nil
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local hp = ourOk and valid(helper) and try(function() return helper:GetHealth(our) end) or nil
    local guests = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then guests[#guests + 1] = c end
    end
    -- (12-10, party framework) a guest's press: only that guest
    if fromGuest and fromKey and ptRoster[fromKey] then
        local only = {}
        for _, c in ipairs(guests) do if ptKeyOf(c) == fromKey then only[1] = c end end
        if #only == 1 then guests = only end
    end
    log("unstuck: " .. (fromGuest and (ptWho(fromKey) .. " pressed his unstuck key") or "our unstuck key") .. " | our " .. unstuckState(our) ..
        ", health " .. tostring(hp) .. " | " .. #guests .. " guest(s)")
    if #guests == 0 then hudNotice("No partner in your world", 3); return end
    local code, why
    if not iniHas("guest_restore=1") then code, why = 3, "the guest restore is off in CoopNative.ini"
    elseif not ourOk or (type(hp) == "number" and hp <= 0) then code, why = 3, "your character is not ready"
    elseif unstuckSeqPlaying() then code, why = 2, "a scene is playing" end
    local memplace = valid(FindFirstOf("MuseumUtilityActor"))
    for _, c in ipairs(guests) do
        local ca = try(function() return c:GetAddress() end)
        local g = try(function() return c.Pawn end)
        local gOk = valid(g) and name(g):find("BP_Player_C", 1, true) ~= nil
        local ghp = gOk and valid(helper) and try(function() return helper:GetHealth(g) end) or nil
        local ol = ourOk and try(function() return our:K2_GetActorLocation() end) or nil
        local gl = gOk and try(function() return g:K2_GetActorLocation() end) or nil
        local dist = (ol and gl) and math.sqrt((ol.X - gl.X) ^ 2 + (ol.Y - gl.Y) ^ 2 + (ol.Z - gl.Z) ^ 2) / 100 or nil
        log("unstuck: guest controller " .. name(c) .. " | his " .. unstuckState(g) .. ", health " .. tostring(ghp) ..
            (dist and string.format(", %.1f m from us", dist) or ""))
        local ccode, cwhy, wait = code, why, 0
        if not ccode then
            for _, o in ipairs(grList) do if o.pc == ca then ccode, cwhy = 4, "a move for your partner is already under way" end end
        end
        if not ccode and type(ghp) == "number" and ghp <= 0 then ccode, cwhy = 6, "your partner is down" end
        if not ccode and unstuckLast[ca] and os.clock() - unstuckLast[ca] < UNSTUCK_COOLDOWN then
            wait = math.ceil(UNSTUCK_COOLDOWN - (os.clock() - unstuckLast[ca]))
            ccode, cwhy = 5, "again in " .. wait .. " s"
        end
        if ccode then
            log("unstuck: not now for " .. name(c) .. ": " .. cwhy)
            if fromGuest then pcall(function() c:ClientMessage("CoopUnstuck:" .. ccode .. ":" .. wait, FName("None"), 0) end)
            else hudNotice("Unstuck: " .. cwhy, 3) end
        else
            unstuckLast[ca] = os.clock()
            local ga = gOk and try(function() return g:GetAddress() end) or nil
            grList[#grList + 1] = { pc = ca, old = ga, at = os.clock(), staged = not memplace, check = false, memplace = memplace,
                unstuck = true, keepHp = (type(ghp) == "number" and ghp > 0) and ghp or nil }
            grReadyAt = nil
            pcall(ptClear, "grReady", ptKeyAddr(ca))
            phaseArm = os.clock()
            pcall(function() c:ClientMessage("CoopUnstuck:1:" .. (memplace and 1 or 0), FName("None"), 0) end)
            hudNotice(fromGuest and "Your partner is stuck: bringing them beside you" or "Bringing your partner beside you", 3)
            log("unstuck: " .. name(c) .. " -> " .. (memplace and "inside a memory: his character is put beside ours (memplace)"
                or "the restore's staged move: his character held, the game's RequestPlayerSpawn beside us, held until his PC has the levels"))
        end
    end
end
-- (12-01, owner: "does it rebuild the character too? because we've had instances where the guest gets no control over their character")
-- Outside a memory the move is a new character (RequestPlayerSpawn), which renews the character's own movement. "No control" also came
-- from locks on our controller that a new character keeps (a scene's temporary input mask, ignore-move flags, UI-only input mode after
-- a hidden death screen, a death fade that never counted down), so once the move is done here the respawn's own unlock (unlockInput:
-- view back on our character, masks and ignore flags cleared, input enabled, game input mode, the fade ended once) runs for 3 s.
-- Not while a scene plays here or our memory intro runs; with no new character within 30 s it runs on the one we have.
unstuckMove = nil
function unstuckMoveTick()
    local m = unstuckMove
    if not m then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local meOk = valid(me) and name(me):find("BP_Player_C", 1, true) ~= nil
    local ma = meOk and try(function() return me:GetAddress() end) or nil
    local ready
    if m.memplace then ready = os.clock() - m.at > 2 and "put beside the host"
    elseif ma and ma ~= m.old then ready = "new character"
    elseif os.clock() - m.at > 30 then ready = "no new character within 30 s, the one we have" end
    if not ready or not meOk then return end
    if unstuckSeqPlaying() or giIntro then
        if not m.waitLogged then m.waitLogged = true; log("unstuck: a scene plays here -> our input unlock waits for its end") end
        if os.clock() - m.at < 90 then return end
    end
    unstuckMove = nil
    local cm = try(function() return me.CharacterMovement end)
    local mm = valid(cm) and try(function() return cm.MovementMode end) or nil
    local before = string.format("move input ignored %s, look input ignored %s, movement %s",
        tostring(try(function() return pc:IsMoveInputIgnored() end)), tostring(try(function() return pc:IsLookInputIgnored() end)), tostring(mm))
    if mm == 0 then pcall(function() cm:SetMovementMode(1, 0) end) end
    unlockUntil, unlockedPawn = os.clock() + 3, nil
    log("unstuck: after the move (" .. ready .. "): our " .. unstuckState(me) .. " | " .. before .. " -> input unlock for 3 s" .. (mm == 0 and ", walking again" or ""))
end
function unstuckAnswer(code, n)
    unstuckAskAt = nil
    if code == 1 then
        local pc = localPC()
        local me = valid(pc) and try(function() return pc.Pawn end) or nil
        unstuckMove = { at = os.clock(), memplace = n == 1, old = valid(me) and try(function() return me:GetAddress() end) or nil }
    end
    local msgs = { [1] = "Moving you beside the host", [2] = "A scene is playing: try again after it",
        [3] = "The host's character isn't ready: try again in a moment", [4] = "A move is already under way",
        [5] = "Unstuck again in " .. tostring(n) .. " s", [6] = "You're down: the game brings you back itself" }
    log("unstuck: the host's PC answers " .. tostring(code) .. " (" .. (msgs[code] or "?") .. ")")
    hudNotice(msgs[code] or "Unstuck: the host's game said no", 3)
end
function unstuckTick(world)
    if unstuckAskAt and os.clock() - unstuckAskAt > 8 then
        unstuckAskAt = nil
        log("unstuck: no answer from the host's PC within 8 s")
        hudNotice("The host's game did not answer", 3)
    end
    if os.clock() - unstuckFileAt < 0.2 then return end
    unstuckFileAt = os.clock()
    local path = WIN64 .. "\\plugins\\CoopNative.unstuck"
    local f = io.open(path, "r")
    if not f then return end
    f:close(); os.remove(path)
    if not world then log("unstuck: key pressed outside the game world -> nothing to do"); return end
    if os.clock() - unstuckPressAt < 1 then return end
    unstuckPressAt = os.clock()
    local gs, sm = appGS(), FindFirstOf("AppSessionManager")
    local multi = valid(sm) and valid(gs) and try(function() return sm:IsOnlineMultiplay(gs) end)
    if not multi then log("unstuck: key pressed outside a co-op session"); hudNotice("Unstuck works in a co-op session only", 3); return end
    if grRoleNow() == 3 then pcall(unstuckHost, false); return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local ma = valid(me) and try(function() return me:GetAddress() end) or nil
    local hostP = ptMulti() and hostCharacter() or nil
    if not valid(hostP) then
        for _, b in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(b) and try(function() return b:GetAddress() end) ~= ma then hostP = b; break end
        end
    end
    log("unstuck: our key | our " .. unstuckState(me) .. ", move input ignored " .. tostring(valid(pc) and try(function() return pc:IsMoveInputIgnored() end)) ..
        ", look input ignored " .. tostring(valid(pc) and try(function() return pc:IsLookInputIgnored() end)) ..
        ", scene playing " .. tostring(unstuckSeqPlaying()) .. " | the host's " .. unstuckState(hostP))
    if unstuckAskAt then hudNotice("Already asked the host's game", 2); return end
    local ok = fsToHost(34, 0)
    unstuckAskAt = os.clock()
    log("unstuck: asked the host's PC to bring us beside the host -> " .. tostring(ok))
    hudNotice("Asking the host's game to bring you over", 3)
end
-- Guest saving (12-09, owner priority 3 "check the saving of progress/items/character for the guest"; round 12:52: in a whole
-- session his game asked for no save at all). The game saves at the end of a Mistle rest's fade (native, the rest-fade notice ->
-- SaveASync, no guest check) and in the Mistle menu's quit (WDT_CheckpointMenu: SaveASync(self, -1), no guest check); a group rest
-- gives his game no rest fade (the enemy reload replaces it), so it never got there. guest_save=1: whenever the host's game saves
-- (CoopNative relays it as CoopSave), his game asks its own normal save the way the Mistle menu does (AppSaveManager.SaveASync,
-- slot -1) once his world has settled: not loading or streaming, not inside a memory, no cutscene on his camera, his character
-- alive and standing, no save still running; given up after 120 s. Owner's decision (A): he loads where the group last rested.
-- The save guard (save_identity_guard) still refuses the save if his character's look or name changed after a session.
-- (12-09 owner: "make his mistle save his game too, it only makes sense. him leaving the game should also force a save somehow so
-- that his progress doesnt get lost") his own press at a Mistle (FieldTriggerBase:ProcessInputButtonEvent on a BP_CheckPoint_*) asks
-- the same save; for leaving, CoopNative saves at once (synchronous Save) when his game ends the session (SwitchToEndCoop /
-- EndCooperativeMode) or its window is closed, using plugins\CoopNative.savectx: our controller and whether a save is safe now
-- (the same conditions), rewritten every second while we are a guest. Not safe (memory, loading, dead ...) = his last save stands.
guestSaveAsk, guestSaveWhy, guestSaveFrom, gsCtxAt, gsHooked, gsHookTry = nil, nil, nil, -10, false, -100
function guestSaveBlocker(now)
    local why
    local pc = localPC()
    local pw = valid(pc) and try(function() return pc.Pawn end) or nil
    if coopLoading then why = "our world is loading"
    elseif not streamSettled(now) then why = "levels are still streaming"
    elseif memRelayInside and now - memRelayInside < 900 then why = "we are inside the host's memory"
    elseif not valid(pw) or not name(pw):find("BP_Player_C", 1, true) then why = "no character of ours"
    else
        local vt = try(function() return pc:GetViewTarget() end)
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if valid(vt) and try(function() return vt:GetAddress() end) ~= try(function() return pw:GetAddress() end) then why = "a cutscene has our camera"
        elseif valid(helper) and try(function() return helper:IsDeath(pw) end) == true then why = "our character is dead"
        elseif try(function() return pw.CharacterMovement.MovementMode end) ~= 1 then why = "our character is not standing on the ground" end
    end
    local asm = StaticFindObject("/Script/Extensions.Default__AppSaveManager")
    if not why and not valid(asm) then why = "no save manager" end
    if not why and try(function() return asm:SaveASyncIsDone(pc) end) == false then why = "a save is still running" end
    return why, pc, asm
end
function guestSaveCtxTick()
    if not iniHas("guest_save=1") or grRoleNow() ~= 1 then return end
    if not gsHooked and os.clock() - gsHookTry > 10 then
        gsHookTry = os.clock()
        gsHooked = pcall(function()
            RegisterHook("/Script/Extensions.FieldTriggerBase:ProcessInputButtonEvent", function(ctx)
                local t = ctx:get()
                local cn = valid(t) and clsNameOf(t) or ""
                if grRole == 1 and cn:find("^BP_CheckPoint") and not guestSaveAsk and os.clock() - (guestSaveDoneAt or -100) > 5 then
                    guestSaveAsk, guestSaveFrom = os.clock(), "our own Mistle (" .. name(t) .. ")"
                    log("guest save: we used the Mistle " .. name(t) .. " -> our game saves once our world has settled")
                end
            end)
        end)
        if gsHooked then log("guest save: our own Mistle use saves our game too (hook on FieldTriggerBase:ProcessInputButtonEvent)") end
    end
    local now = os.clock()
    if now - gsCtxAt < 1 then return end
    gsCtxAt = now
    local why, pc = guestSaveBlocker(now)
    local a = valid(pc) and try(function() return pc:GetAddress() end) or nil
    if not a then return end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.savectx", "w")
    if f then f:write(string.format("%X %d %s\n", a, why and 0 or 1, why or "ok")); f:close() end
end
function guestSaveTick()
    pcall(guestSaveCtxTick)
    if not guestSaveAsk then return end
    local now = os.clock()
    if grRoleNow() ~= 1 then log("guest save: we play alone again -> dropped (our game saves on its own)"); guestSaveAsk, guestSaveWhy = nil, nil; return end
    local why, pc, asm = guestSaveBlocker(now)
    if why then
        if now - guestSaveAsk > 120 then log("guest save: given up after 120 s (" .. why .. ")"); guestSaveAsk, guestSaveWhy = nil, nil
        elseif guestSaveWhy ~= why then guestSaveWhy = why; log("guest save: waiting (" .. why .. ")") end
        return
    end
    local ok, e = pcall(function() asm:SaveASync(pc, -1) end)
    log(string.format("guest save: our game saves now (AppSaveManager.SaveASync slot -1, as the game's Mistle menu does), %.1f s after %s%s",
        now - guestSaveAsk, guestSaveFrom or "the host's save", ok and "" or (" -> ERROR " .. tostring(e):sub(1, 120))))
    guestSaveAsk, guestSaveWhy, guestSaveFrom, guestSaveDoneAt = nil, nil, nil, now
end
-- Boss wall watch (12-09, owner: "let's go ahead with the boss fog wall"; log only, boss_wall_watch=1, both PCs). What the game does
-- (study 12-09): the arena starts its fight only for the host's own character (BossAreaBase:OnActorBeginOverlap 0x146A0E770: authority,
-- not active yet, OtherActor = the host's pawn, the AreaActivate volume); the fog's BossWallBase:OnActorHit (0x1406B2BE0) pushes a
-- player who walks into it through to the arena only while the host's pawn is inside the arena's AreaActivate volume (plus one more
-- check, 0x1404234C0, not read yet); MulticastStartBossBattle(Phase2) on a guest's PC moves him to GuestActorLocationOffset only if
-- he is inside AreaActivate. Logged here: every OnActorHit (wall, who, role, where, and where he is 0.5 s later) and, while our
-- character is within 25 m of a boss wall, the wall's state (block collision + profile, mist), its arena (active, phase) and for
-- every player whether he is inside the arena's AreaActivate volume and how far from the wall - on each change.
bwwHooked, bwwHookTry, bwwHits, bwwState, bwwAt, bwwCheck = false, -100, {}, {}, 0, nil
function bwwDist(a, b) local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z; return math.sqrt(dx * dx + dy * dy + dz * dz) / 100 end
function bwwFmt(l) return l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?" end
function bossWallWatchTick()
    if not iniHas("boss_wall_watch=1") then return end
    local now = os.clock()
    if not bwwHooked and now - bwwHookTry > 10 then
        bwwHookTry = now
        bwwHooked = pcall(function()
            RegisterHook("/Script/Extensions.BossWallBase:OnActorHit", function(ctx, selfA, other)
                local w = ctx:get()
                local o = other and try(function() return other:get() end) or nil
                local key = (valid(w) and name(w) or "?") .. "|" .. (valid(o) and name(o) or "?")
                local t = os.clock()
                if (bwwHits[key] or -10) + 1 < t then
                    bwwHits[key] = t
                    local l = valid(o) and try(function() return o:K2_GetActorLocation() end) or nil
                    log(string.format("boss wall: %s hit by %s (role %s) at %s", valid(w) and name(w) or "?", valid(o) and name(o) or "?",
                        tostring(valid(o) and try(function() return o.Role end)), bwwFmt(l)))
                    if valid(o) and l then bwwCheck = { o = o, at = t, l = l, n = name(o) } end
                end
            end)
        end)
        if bwwHooked then log("boss wall watch: on (hook on BossWallBase:OnActorHit)") end
    end
    if bwwCheck and now - bwwCheck.at > 0.5 then
        local l = valid(bwwCheck.o) and try(function() return bwwCheck.o:K2_GetActorLocation() end) or nil
        log(string.format("boss wall: 0.5 s after the hit %s is at %s (%.1f m from the hit)", bwwCheck.n, bwwFmt(l), l and bwwDist(l, bwwCheck.l) or -1))
        bwwCheck = nil
    end
    if now - bwwAt < 0.25 then return end
    bwwAt = now
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local ml = valid(me) and try(function() return me:K2_GetActorLocation() end) or nil
    if not ml then return end
    local players = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        local pl = valid(p) and try(function() return p:K2_GetActorLocation() end) or nil
        if pl then players[#players + 1] = { p = p, l = pl, n = name(p), r = try(function() return p.Role end) } end
    end
    local areas = FindAllOf("BossAreaBase") or {}
    for _, w in ipairs(FindAllOf("BossWallBase") or {}) do
        local wl = valid(w) and try(function() return w:K2_GetActorLocation() end) or nil
        if wl and bwwDist(ml, wl) < 25 then
            local block = try(function() return w.BlockWall end)
            local mist = try(function() return w.MistWall end)
            local bc = valid(block) and try(function() return block.BrushComponent end) or nil
            local prof = valid(bc) and try(function() return bc:GetCollisionProfileName():ToString() end) or "?"
            local st = string.format("block collision %s profile %s, mist hidden %s enable %s", tostring(valid(block) and try(function() return block:GetActorEnableCollision() end)),
                tostring(prof), tostring(valid(mist) and try(function() return mist.bHidden end)), tostring(valid(mist) and try(function() return mist.bProcessEnable end)))
            local area, ad
            for _, a in ipairs(areas) do
                local al = valid(a) and try(function() return a:K2_GetActorLocation() end) or nil
                if al and (not ad or bwwDist(al, wl) < ad) then area, ad = a, bwwDist(al, wl) end
            end
            if valid(area) then
                local act = try(function() return area.AreaActivate end)
                st = st .. string.format(" | arena %s active %s phase %s", name(area), tostring(try(function() return area.bIsActiveBossArea end)), tostring(try(function() return area.CurrentPhase end)))
                for _, e in ipairs(players) do
                    local inside = valid(act) and try(function() return act:IsOverlappingActor(e.p) end)
                    st = st .. string.format(" | %s(role %s) inside %s, %.0f m from the wall", e.n, tostring(e.r), tostring(inside), bwwDist(e.l, wl))
                end
            end
            local k = valid(w) and name(w) or "?"
            local onlyDist = st:gsub("%d+ m from the wall", "")
            if not bwwState[k] or bwwState[k].key ~= onlyDist or now - bwwState[k].at > 5 then
                if not bwwState[k] or bwwState[k].key ~= onlyDist then log("boss wall: " .. k .. " | " .. st) end
                bwwState[k] = { key = onlyDist, at = (bwwState[k] and bwwState[k].key == onlyDist) and bwwState[k].at or now }
            end
        end
    end
end
-- (12-09) the object a skip prompt hands its skip to (SkipEventUIComponent.SkipListener, a weak pointer) and an object's class name
function skipListenerOf(comp)
    local w = try(function() return comp.SkipListener end)
    if w == nil then return nil end
    local o = try(function() return w:Get() end)
    if o ~= nil and valid(o) then return o end
    if valid(w) then return w end
    return nil
end
function clsNameOf(o) return try(function() return o:GetClass():GetFName():ToString() end) end
-- Boss watch (12-05, owner: single player never shows the defeated boss at a rest, co-op does: "my suspicion lies in our logic behind
-- resting ... the rest first respawns all the enemies, and then checks which ones are not supposed to be there") boss_watch=1: for 12 s
-- from a rest start (the host's or a single player's own rest; on a guest's PC from the moment the host's reset reloads his enemy levels)
-- every boss object is logged when it appears, changes and goes: enemies for which CharacterHelper:IsBoss says yes (name, level it
-- belongs to, hidden, mesh visible, dead, health, place) and the boss area actors (BossAreaBase). Sampled every 0.1 s; the same logging
-- in single player shows where co-op differs.
bwUntil, bwStart, bwNext, bwSeen, bwIsBoss, bwAreas = nil, 0, 0, {}, {}, {}
function bossWatchStart(why)
    if not iniHas("boss_watch=1") then return end
    if bwUntil and os.clock() - bwStart < 2 then return end   -- both start signals of one rest
    bwUntil, bwStart, bwNext, bwSeen, bwAreas, bwBusy, bwSk = os.clock() + 12, os.clock(), 0, {}, {}, {}, {}
    bwArenaLevels = bwArenaLevels or {}
    log("boss watch: on for 12 s (" .. why .. ")")
    -- (12-10 12:07: the UE4SS hooks on the Wwise post functions crashed the host inside UE4SS) the sound log is CoopNative's now
    tgCmd("soundlog 12")
end
-- (12-10, owner: on his PC "he could still hear the boss approaching (or a monster attacking for a split second)" at the rests) every
-- sound a Blueprint posts during the boss watch is logged with its event and actor (sounds started from C++ code, e.g. animation
-- notifies, do not pass here)
function bwSoundLog(kind, ev, actor)
    if not bwUntil or os.clock() > bwUntil or (bwSounds or 0) >= 60 then return end
    bwSounds = (bwSounds or 0) + 1
    local e = try(function() return ev:get() end)
    local a = try(function() return actor:get() end)
    local en = (valid(e) and name(e)) or tostring(try(function() return e:ToString() end))
    log(string.format("boss watch: +%.2f s sound %s %s on %s", os.clock() - bwStart, kind, tostring(en), valid(a) and (name(a) .. " (level " .. bwLevel(a) .. ")") or "-"))
end
function bwSoundHooks()
    if true then return end   -- (12-10 12:07) retired: crashed the host inside UE4SS; CoopNative logs the sounds (sound_log=1)
    if bwSoundHooked then return end
    bwSoundHooked = true
    local n = 0
    for _, h in ipairs({
        { "/Script/AkAudio.AkGameplayStatics:PostEvent", function(_, ev, actor) pcall(bwSoundLog, "PostEvent", ev, actor) end },
        { "/Script/AkAudio.AkGameplayStatics:PostEventAttached", function(_, ev, actor) pcall(bwSoundLog, "PostEventAttached", ev, actor) end },
        { "/Script/AkAudio.AkGameplayStatics:PostEventAtLocation", function(_, ev) pcall(bwSoundLog, "PostEventAtLocation", ev, nil) end },
        { "/Script/AkAudio.AkComponent:PostAkEvent", function(ctx, ev) local c = try(function() return ctx:get() end); pcall(bwSoundLog, "PostAkEvent", ev, valid(c) and { get = function() return try(function() return c:GetOwner() end) end } or nil) end },
    }) do
        local ok = pcall(function() RegisterHook(h[1], h[2]) end)
        if ok then n = n + 1 end
    end
    log("boss watch: " .. n .. " sound hook(s) registered")
end
function bwLevel(a)
    local lv = try(function() return a:GetOuter() end)
    local w = valid(lv) and try(function() return lv:GetOuter() end) or nil
    return valid(w) and name(w) or "?"
end
bwFileAt = -1000
function bossWatchTick()
    if not bwUntil then
        if not iniHas("boss_watch=1") or os.clock() - bwFileAt < 0.25 then return end
        bwFileAt = os.clock()
        local path = WIN64 .. "\\plugins\\CoopNative.reststart"
        local f = io.open(path, "r")
        if not f then return end
        f:close(); os.remove(path)
        pcall(bossWatchStart, "CoopNative: a Mistle rest started")
        return
    end
    local now = os.clock()
    if now > bwUntil then
        local n = 0
        for _ in pairs(bwSeen) do n = n + 1 end
        log(string.format("boss watch: over (%d boss object(s) seen)", n))
        bwUntil = nil
        return
    end
    if now < bwNext then return end
    bwNext = now + 0.1
    local t = now - bwStart
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local present = {}
    for _, e in ipairs(FindAllOf("EnemyCommonBase") or {}) do
        local a = valid(e) and try(function() return e:GetAddress() end) or nil
        if a then
            if bwIsBoss[a] == nil then bwIsBoss[a] = try(function() return helper:IsBoss(e) end) == true end
            if bwIsBoss[a] then
                present[a] = true
                local mesh = try(function() return e.Mesh end)
                local l = try(function() return e:K2_GetActorLocation() end)
                local hp = try(function() return helper:GetHealth(e) end)
                local st = string.format("hidden %s, mesh visible %s, dead %s, health %s, at %s", tostring(try(function() return e.bHidden end)),
                    tostring(valid(mesh) and try(function() return mesh:IsVisible() end)), tostring(try(function() return helper:IsDeath(e) end)),
                    type(hp) == "number" and string.format("%.0f", hp) or "?", l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?")
                local o = bwSeen[a]
                if not o then
                    bwSeen[a] = { st = st, n = name(e) }
                    log(string.format("boss watch: +%.2f s NEW %s (0x%X, level %s) | %s", t, name(e), a, bwLevel(e), st))
                elseif o.st ~= st then
                    o.st = st
                    log(string.format("boss watch: +%.2f s %s | %s", t, o.n, st))
                end
            end
        end
    end
    for a, o in pairs(bwSeen) do
        if not present[a] and not o.gone then o.gone = true; log(string.format("boss watch: +%.2f s GONE %s", t, o.n)) end
    end
    -- (12-09, single-player reference: no boss object at all, and the boss area was left out by the load guard) objects the engine still
    -- builds or removes: only the name is read (as the load guard itself does), boss-named enemies and every boss area
    if FindAllOfRaw then
        bwBusy = bwBusy or {}
        local busyNow = {}
        for _, cls in ipairs({ "EnemyCommonBase", "BossAreaBase" }) do
            local shown = {}
            for _, o in ipairs(FindAllOf(cls) or {}) do local a = try(function() return o:GetAddress() end); if a then shown[a] = true end end
            for _, o in ipairs(FindAllOfRaw(cls) or {}) do
                local a = try(function() return o:GetAddress() end)
                if a and not shown[a] then
                    local n = try(function() return o:GetFName():ToString() end) or "?"
                    if cls == "BossAreaBase" or n:lower():find("boss", 1, true) then
                        busyNow[a] = n
                        if not bwBusy[a] then log(string.format("boss watch: +%.2f s BUSY (being built or removed) %s 0x%X", t, n, a)) end
                    end
                end
            end
        end
        for a, n in pairs(bwBusy) do if not busyNow[a] then log(string.format("boss watch: +%.2f s no longer busy %s 0x%X", t, n, a)) end end
        bwBusy = busyNow
    end
    local areas = {}
    for _, b in ipairs(FindAllOf("BossAreaBase") or {}) do
        local a = valid(b) and try(function() return b:GetAddress() end) or nil
        if a then
            areas[a] = true
            -- (12-09) ABossAreaBase::BeginPlay (vtable 0x142D06FD0 slot 94, 0x14694D400) runs the arena's setup (walls, the defeat check
            -- 0x1469771E0 on BossDefeatSymbol, burying) only with authority; on a guest it only sets bIsActiveBossArea. Logged: what
            -- the arena and its pre-fight models (PreStartSKActorList) look like on each PC while it lives
            local st = string.format("hidden %s, role %s, active %s, defeated %s, phase %s", tostring(try(function() return b.bHidden end)),
                tostring(try(function() return b.Role end)), tostring(try(function() return b.bIsActiveBossArea end)),
                tostring(try(function() return b.bIsBossDefeated end)), tostring(try(function() return b.CurrentPhase end)))
            local parts = {}
            pcall(function()
                b.PreStartSKActorList:ForEach(function(_, e)
                    local sk = e:get()
                    if valid(sk) then
                        local mc = try(function() return sk.SkeletalMeshComponent end)
                        parts[#parts + 1] = string.format("%s hidden %s visible %s", name(sk), tostring(try(function() return sk.bHidden end)),
                            tostring(valid(mc) and try(function() return mc:IsVisible() end)))
                        bwArenaLevels[bwLevel(sk)] = true
                    else parts[#parts + 1] = "(none)" end
                end)
            end)
            st = st .. ", pre-fight models [" .. table.concat(parts, "; ") .. "]"
            -- (12-10 Collins: the owner also saw the fog walls) the arena's own walls: shown / collision on each PC
            local walls = {}
            pcall(function()
                b.Walls:ForEach(function(_, e)
                    local wl = e:get()
                    if valid(wl) then
                        walls[#walls + 1] = string.format("%s hidden %s collision %s", name(wl), tostring(try(function() return wl.bHidden end)),
                            tostring(try(function() return wl:GetActorEnableCollision() end)))
                    end
                end)
            end)
            if #walls > 0 then st = st .. ", walls [" .. table.concat(walls, "; ") .. "]" end
            bwArenaLevels[bwLevel(b)] = true
            if not bwAreas[a] then bwAreas[a] = { st = st, n = name(b) }; log(string.format("boss watch: +%.2f s boss area %s (level %s) | %s", t, name(b), bwLevel(b), st))
            elseif bwAreas[a].st ~= st then bwAreas[a].st = st; log(string.format("boss watch: +%.2f s boss area %s | %s", t, bwAreas[a].n, st)) end
        end
    end
    for a, o in pairs(bwAreas) do
        if not areas[a] and not o.gone then o.gone = true; log(string.format("boss watch: +%.2f s boss area GONE %s", t, o.n)) end
    end
    -- every finished skeletal mesh actor in an arena's level (the pre-fight boss model is one): appears / changes / goes
    local sks = {}
    for _, k in ipairs(FindAllOf("SkeletalMeshActor") or {}) do
        local a = valid(k) and try(function() return k:GetAddress() end) or nil
        local lv = a and bwLevel(k)
        if a and lv and (bwArenaLevels[lv] or lv:find("_Enemy$")) then
            sks[a] = true
            local mc = try(function() return k.SkeletalMeshComponent end)
            local l = try(function() return k:K2_GetActorLocation() end)
            local st = string.format("hidden %s, visible %s, at %s", tostring(try(function() return k.bHidden end)),
                tostring(valid(mc) and try(function() return mc:IsVisible() end)), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?")
            local o = bwSk[a]
            if not o then bwSk[a] = { st = st, n = name(k) }; log(string.format("boss watch: +%.2f s model %s (level %s) | %s", t, name(k), lv, st))
            elseif o.st ~= st then o.st = st; log(string.format("boss watch: +%.2f s model %s | %s", t, o.n, st)) end
        end
    end
    for a, o in pairs(bwSk) do
        if not sks[a] and not o.gone then o.gone = true; log(string.format("boss watch: +%.2f s model GONE %s", t, o.n)) end
    end
end
-- Skip prompt on the guest's screen (12-05, owner: "hide the skip prompt"): only the host's skip counts (relayed to us), our own press
-- is ignored (CoopNative), so the game's prompt (WDT_CommonDialogSkipTrigger) only looked broken here. guest_skip_prompt_hidden=1:
-- while we are a guest in a session (our GameState's role 1) the prompt widget is hidden the moment the game enables it (hook on its
-- EnableSkipIndicator, plus a once-a-second look); when we play alone again every prompt we hid gets its visibility back.
skipHid, skipHideHooked, skipHideTry, skipHideAt = {}, false, -1000, -1000
function skipHideOne(w)
    local a = valid(w) and try(function() return w:GetAddress() end)
    if not a then return end
    local v = try(function() return w:GetVisibility() end)
    if v == nil or v == 1 or v == 2 then return end
    if skipHid[a] == nil then skipHid[a] = { w = w, v = v } end
    pcall(function() w:SetVisibility(2) end)
end
function skipHideGuestTick()
    if not iniHas("guest_skip_prompt_hidden=1") then return end
    if grRoleNow() ~= 1 then
        if next(skipHid) then
            local n = 0
            for _, e in pairs(skipHid) do if valid(e.w) then pcall(function() e.w:SetVisibility(e.v) end); n = n + 1 end end
            skipHid = {}
            log("skip prompt: we play alone again -> " .. n .. " prompt(s) shown as before")
        end
        return
    end
    if not skipHideHooked and os.clock() - skipHideTry > 5 then
        skipHideTry = os.clock()
        skipHideHooked = pcall(function()
            RegisterHook("/Game/UserInterface/Event/WDT_CommonDialogSkipTrigger.WDT_CommonDialogSkipTrigger_C:EnableSkipIndicator", function(ctx)
                if grRole == 1 then pcall(skipHideOne, ctx:get()) end
            end)
        end)
        if skipHideHooked then log("skip prompt: hidden on our screen while we are a guest (only the host's skip counts)") end
    end
    if os.clock() - skipHideAt < 1 then return end
    skipHideAt = os.clock()
    for _, w in ipairs(FindAllOf("WDT_CommonDialogSkipTrigger_C") or {}) do pcall(skipHideOne, w) end
end
-- Memory zones (12-05: the native search of the object list found none of them in the 18:47 round): once a memory runs, the zone
-- events of its level script (BndEvt__*ActorBeginOverlap* functions of the "Memory_e*" level script class) are listed with UE4SS's own
-- ForEachFunction and handed to CoopNative (plugins\CoopNative.mzfuncs, one address per line), which gates each one (memory_zone_host)
mzSentFor, mzAt, mzTries = nil, -1000, 0
function mzTick()
    if not iniHas("memory_zone_host=1") then return end
    if os.clock() - mzAt < 2 then return end
    mzAt = os.clock()
    local mu = FindFirstOf("MuseumUtilityActor")
    local ma = valid(mu) and try(function() return mu:GetAddress() end) or nil
    if not ma then mzSentFor, mzTries = nil, 0; return end
    if ma == mzSentFor or mzTries >= 15 then return end
    mzTries = mzTries + 1
    local list, classes = {}, {}
    for _, a in ipairs(FindAllOf("LevelScriptActor") or {}) do
        local cls = valid(a) and try(function() return a:GetClass() end) or nil
        local cn = valid(cls) and try(function() return cls:GetFName():ToString() end) or ""
        if cn:find("^Memory_e") then
            classes[#classes + 1] = cn
            pcall(function() cls:ForEachFunction(function(f)
                local fname = try(function() return f:GetFName():ToString() end) or ""
                if fname:find("^BndEvt__") and fname:find("ActorBeginOverlap", 1, true) then
                    local fa = try(function() return f:GetAddress() end)
                    if fa then list[#list + 1] = string.format("%X", fa) end
                end
            end) end)
        end
    end
    if #list == 0 then
        if mzTries == 1 or mzTries == 15 then log("memory zones: the memory runs, its level script " .. (#classes > 0 and ("(" .. table.concat(classes, ",") .. ") has no zone event") or "is not here yet") .. " (try " .. mzTries .. ")") end
        return
    end
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.mzfuncs", "w")
    if f then f:write(table.concat(list, "\n") .. "\n"); f:close() end
    mzSentFor = ma
    log("memory zones: " .. #list .. " zone event(s) of " .. table.concat(classes, ",") .. " handed to CoopNative " .. tostring(f ~= nil))
end
-- Joint move, guest side (12-01 20:17 round: a move the host makes on our character does not reach this PC inside a memory; ours made
-- alone is put back by the host): CoopPlace:x,y,z,yaw from the host after it put our character there -> our own character is put on
-- the same spot here, walking, the camera back on it, the input unlock for 3 s; checked again 1 s later (our own copy of a scene can
-- still move it, e.g. its restore move to the memory's origin), 4 tries in 10 s. Not while a scene plays here.
placeWant = nil
function placeTick()
    local w = placeWant
    if not w then return end
    if os.clock() - w.at > 10 then placeWant = nil; log("joint move: given up after 10 s (" .. (w.tries or 0) .. " tries)"); return end
    if w.next and os.clock() < w.next then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    if unstuckSeqPlaying() then return end
    local l = try(function() return me:K2_GetActorLocation() end)
    local d = l and math.sqrt((l.X - w.x) ^ 2 + (l.Y - w.y) ^ 2 + (l.Z - w.z) ^ 2) or 99999
    if d < 150 and (w.tries or 0) > 0 then
        placeWant = nil
        log(string.format("joint move: our %s is on the host's spot (%.1f m off) after %d try/tries", name(me), d / 100, w.tries))
        return
    end
    w.tries = (w.tries or 0) + 1
    if w.tries > 4 then placeWant = nil; log(string.format("joint move: still %.1f m from the spot after 4 tries -> left", d / 100)); return end
    local r = { Pitch = 0, Yaw = w.yaw, Roll = 0 }
    local ok, er = pcall(function() me:K2_TeleportTo({ X = w.x, Y = w.y, Z = w.z }, r) end)
    local cm = try(function() return me.CharacterMovement end)
    if valid(cm) then pcall(function() cm:SetMovementMode(1, 0) end) end
    pcall(function() pc:SetViewTargetWithBlend(me, 0.2, 0, 0, false) end)
    unlockUntil, unlockedPawn = os.clock() + 3, nil
    w.next = os.clock() + 1
    log(string.format("joint move: try %d: our %s from %s (%.1f m away) to the host's spot %.0f,%.0f,%.0f -> %s, walking, camera on it, input unlock 3 s",
        w.tries, name(me), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?", d / 100, w.x, w.y, w.z, ok and "ok" or tostring(er):sub(1, 80)))
end
-- Mistle refresh, host side (12-01 20:20 round, owner: "the mistle is interactable for him but visibly its as though its still not
-- activated (no glow, mistle is also closed)"): the boss Mistle opened in our world by the game's own flow; his game saved it as open but
-- its copy was never told (Multicast_InitState only came with his own presses). Every 2 s while guests are here, a Mistle of ours whose
-- state became open (2) gets Multicast_InitState(true), so every PC shows it open.
mrState, mrAt = {}, -1000
function mistleRefreshTick()
    if os.clock() - mrAt < 2 then return end
    mrAt = os.clock()
    if grRoleNow() ~= 3 then return end
    local guests = 0
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then guests = guests + 1 end
    end
    if guests == 0 then mrState = {}; return end
    for _, m in ipairs(FindAllOf("BP_CheckPoint_C") or {}) do
        local a = valid(m) and try(function() return m:GetAddress() end)
        local st = a and try(function() return m.CheckPointState end)
        if a and st ~= nil then
            local was = mrState[a]
            mrState[a] = st
            if was ~= nil and was ~= 2 and st == 2 then
                local ok, er = pcall(function() m:Multicast_InitState(true) end)
                log("Mistle refresh: " .. name(m) .. " opened in our world (state " .. tostring(was) .. " -> 2) -> shown open on every PC " .. (ok and "ok" or tostring(er):sub(1, 80)))
            end
        end
    end
end
-- (12-01, Rikka's issue #1 point 3: the host's CodeVein.log had 6950 "Network saturated" warnings, 100-400 a minute for the whole session;
-- our own traffic is small: his numbers reports go to the host, and the story multicasts are few) the engine's own bandwidth per guest
-- (UE4 defaults: MaxClientRate 15000, MaxInternetClientRate 10000 bytes/s; the guest asks with ConfiguredInternetSpeed / "netspeed") is
-- logged once per session on both PCs; net_rate_boost=1: the host raises both caps to 100000 and the guest asks for 100000 (the game's
-- own console command, which the host clamps to its cap)
netRateSession, netRateAt = false, -1000
-- (12-12, second 3-player session: both guests "Connection TIMED OUT ... Elapsed: 5.01 ... Threshold: 5.00" at the memory end, the
-- host's game thread busy for 7.4 s loading the field back (CoopProbe silent 11:08:30.3 - 37.7 host time), and both were sent home;
-- the 04:01:47 drop in the same session was one too) the game's connections give up after 5 s without a packet, so any long load on one
-- PC (the host's field after a memory, a slow disk) ends the session for the others. In a session every net driver here waits 30 s
-- (the engine's ConnectionTimeout; a real disconnect is noticed later, the rejoin then works as before). net_timeout=0 switches it off.
NET_TIMEOUT = 30
ntSet = {}
function netTimeoutTick()
    if iniHas("net_timeout=0") then return end
    local seen, all = {}, {}
    for _, cls in ipairs({ "SteamNetDriver", "IpNetDriver", "NetDriver" }) do
        for _, d in ipairs(FindAllOf(cls) or {}) do
            local a = valid(d) and try(function() return d:GetAddress() end)
            if a and not seen[a] then seen[a] = true; all[#all + 1] = d end
        end
    end
    for _, d in ipairs(all) do
        local a = try(function() return d:GetAddress() end)
        local t = a and try(function() return d.ConnectionTimeout end)
        if type(t) == "number" and t > 0 and t < NET_TIMEOUT then
            local ok = pcall(function() d.ConnectionTimeout = NET_TIMEOUT end)
            if ntSet[a] ~= true then
                ntSet[a] = true
                log(string.format("net timeout: %s gave up after %.0f s without a packet -> %d s (%s)", name(d), t, NET_TIMEOUT, tostring(ok)))
            end
        end
    end
end
function netRateTick()
    if os.clock() - netRateAt < 3 then return end
    netRateAt = os.clock()
    local gs = appGS()
    local sm = FindFirstOf("AppSessionManager")
    local multi = valid(sm) and valid(gs) and try(function() return sm:IsOnlineMultiplay(gs) end)
    if not multi then netRateSession, netRateAgainAt = false, nil; return end
    pcall(netTimeoutTick)
    if netRateAgainAt and os.clock() >= netRateAgainAt and iniHas("net_rate_boost=1") and grRoleNow() ~= 3 then
        -- the host raises its caps at its own session start; asked again 10 s later in case ours came first
        netRateAgainAt = nil
        local pc, ksl = localPC(), StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local ok = valid(pc) and valid(ksl) and pcall(function() ksl:ExecuteConsoleCommand(pc, "netspeed 100000", pc) end)
        log("net rate: guest asks for 100000 again (10 s later): " .. tostring(ok))
    end
    if netRateSession then return end
    netRateSession = true
    netRateAgainAt = os.clock() + 10
    local host = grRoleNow() == 3
    local nd = FindFirstOf("SteamNetDriver") or FindFirstOf("IpNetDriver") or FindFirstOf("NetDriver")
    local lp = FindFirstOf("LocalPlayer")
    local function num(o, f) return valid(o) and try(function() return o[f] end) or nil end
    local before = string.format("net driver %s: MaxClientRate %s, MaxInternetClientRate %s, NetServerMaxTickRate %s | our player: ConfiguredInternetSpeed %s, ConfiguredLanSpeed %s",
        valid(nd) and name(nd) or "-", tostring(num(nd, "MaxClientRate")), tostring(num(nd, "MaxInternetClientRate")), tostring(num(nd, "NetServerMaxTickRate")),
        tostring(num(lp, "ConfiguredInternetSpeed")), tostring(num(lp, "ConfiguredLanSpeed")))
    log("net rate: " .. (host and "host" or "guest") .. ", session start: " .. before)
    if not iniHas("net_rate_boost=1") then return end
    if host then
        local a = valid(nd) and pcall(function() nd.MaxClientRate = 100000 end)
        local b = valid(nd) and pcall(function() nd.MaxInternetClientRate = 100000 end)
        log(string.format("net rate: host caps -> 100000 (%s, %s): now %s / %s", tostring(a), tostring(b), tostring(num(nd, "MaxClientRate")), tostring(num(nd, "MaxInternetClientRate"))))
    else
        local pc = localPC()
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local ok = valid(pc) and valid(ksl) and pcall(function() ksl:ExecuteConsoleCommand(pc, "netspeed 100000", pc) end)
        log(string.format("net rate: guest asks for 100000 (netspeed %s): ConfiguredInternetSpeed now %s", tostring(ok), tostring(num(lp, "ConfiguredInternetSpeed"))))
    end
end
function idGuardTick()
    if not iniHas("save_identity_guard=1") or os.clock() - idAt < 2 then return end
    idAt = os.clock()
    local gs = appGS()
    local sm = FindFirstOf("AppSessionManager")
    local multi = valid(sm) and valid(gs) and try(function() return sm:IsOnlineMultiplay(gs) end)
    if multi then
        idSession = true
        -- (12-13, save compare of the 12-10 3-player session: the owner's guest save had the friend's code name, name, voice, mask and
        -- look) the guest's game also saves during the session (guest_save); a save made while our character carries someone else's
        -- identity (a character the host made for us after a respawn) would write it. During the session too: saves wait while the
        -- identity is not the one we had alone, and go on as soon as it is again.
        if idRec and try(function() return gs.Role end) ~= 3 and not coopLoading and streamSettled(os.clock()) then
            local me0 = try(function() return localPC().Pawn end)
            local id0 = valid(me0) and name(me0):find("BP_Player_C", 1, true) and idRead(me0) or nil
            if id0 and id0 ~= idRec and not idInBlock then
                idInBlock = true
                local f = io.open(WIN64 .. "\\plugins\\CoopNative.saveblock", "w")
                if f then f:write(idRec .. "\n" .. id0 .. "\n"); f:close() end
                log("save guard: in the session our character is " .. id0 .. ", not ours (" .. idRec .. ") -> our saves wait until it is ours again")
            elseif id0 and id0 == idRec and idInBlock then
                idInBlock = false
                if not idBlocked then os.remove(WIN64 .. "\\plugins\\CoopNative.saveblock") end
                log("save guard: in the session our character is ours again -> saves go on")
            end
        end
        return
    end
    if idInBlock then idInBlock = false; if not idBlocked then os.remove(WIN64 .. "\\plugins\\CoopNative.saveblock") end end
    if coopLoading or not streamSettled(os.clock()) then return end
    local me = try(function() return localPC().Pawn end)
    if not (valid(me) and name(me):find("BP_Player_C", 1, true)) then return end
    local id = idRead(me)
    if not id then return end
    if not idRec or not idSession or id == idRec then
        if idRec ~= id then log("save guard: our character while alone: " .. id .. (idRec and (" (was " .. idRec .. ")") or "")) end
        if idBlocked then
            idBlocked = false; os.remove(WIN64 .. "\\plugins\\CoopNative.saveblock")
            log("save guard: our character matches again -> saves allowed")
        elseif idSession then log("save guard: after the session our character is still " .. id) end
        idRec, idSession = id, false
        return
    end
    if not idBlocked then
        idBlocked = true
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.saveblock", "w")
        if f then f:write(idRec .. "\n" .. id .. "\n"); f:close() end
        log("save guard: AFTER THE SESSION OUR CHARACTER CHANGED: " .. id .. " (before: " .. idRec .. ") -> the game's saves are stopped until the game is restarted")
    end
    if os.clock() - idMsgAt > 30 then
        idMsgAt = os.clock()
        pcall(idMessage, "Your character's data got mixed up in co-op. Saving is paused: restart the game to load your own character.")
    end
end
function bloodCodeSyncGuest()
    if #bcIn == 0 and #bcTalkWait == 0 then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return end
    -- (2026-11-03: unlocked during the host's final cutscene, the game showed no message) -> wait only while we cannot move;
    -- otherwise unlock at once, so the message comes at the host's moment like in vanilla (the 2 s wait felt late, owner)
    if try(function() return pc:IsMoveInputIgnored() end) ~= false then return end
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    pcall(bcTalkWaitTick, pc, mine, helper)
    if #bcIn == 0 then return end
    local direct = {}
    for _, e in ipairs(bcIn) do
        local pth, talk = e:match("^([^\t]+)\t?(.*)$")
        if pth and talk ~= "" and iniHas("story_mode=host") then
            bcTalkWait[#bcTalkWait + 1] = { pth = pth, talk = talk, at = os.clock() }
            log("blood code sync: " .. pth .. " came from the host's conversation " .. talk .. " -> ours when we hear it ourselves")
        elseif pth then direct[#direct + 1] = pth end
    end
    for _, pth in ipairs(direct) do
        local a = StaticFindObject(pth)
        if not valid(a) then pcall(function() a = LoadAsset(pth) end) end
        local had = valid(a) and try(function() return helper:IsAcquiredBloodCode(mine, a) end)
        local ok = valid(a) and not had and pcall(function() helper:AcquireBloodCode(mine, a, true, false) end)   -- with the game's message (owner 2026-11-03)
        log("blood code sync: " .. pth .. (not valid(a) and " NOT FOUND" or (had and " already acquired" or (" acquired " .. tostring(ok)))))
    end
    bcIn = {}
end
-- Chest loot for the guest (R8 step 1, 2026-11-04). The host watches the chests' ChestState (0 closed, 1 opening, 2 opened); when one
-- leaves 0, its fixed contents go to the guests by asset path (ClientMessage "CoopChest:<chest>|<class>|<path>|<count>|<degeneration>|
-- <grind>"). Weapons and blood veils have their own functions; RPCClient_GainItem crashes on them (test 19:48). Entries with a
-- weight under 100 or a progress symbol may be random or conditional: logged and skipped until we know how they work.
chestSeen, chestAt, chestIn, chestGot = {}, -1000, {}, {}
chestQueue, chestGranted, chestHooks = {}, {}, 0
for _, spec in ipairs({
    { "/Script/Extensions.ChestBase:Server_SetChestState", true }, { "/Script/Extensions.ItemChestBase:Server_SetChestState", true },
}) do
    local path, isState = spec[1], spec[2]
    local ok, e = pcall(function()
        RegisterHook(path, function(ctx, st)
            local v = isState and try(function() return st:get() end) or nil
            if isState then
                chestStateLogs = (chestStateLogs or 0) + 1
                if chestStateLogs <= 60 then log("chest sync: " .. tostring(valid(ctx:get()) and name(ctx:get())) .. " Server_SetChestState(" .. tostring(v) .. ")") end
                if v ~= 1 then return end
                if iniHas("guest_chest=1") then
                    local gsc = appGS()
                    if valid(gsc) and try(function() return gsc.Role end) ~= 3 then
                        local cn = valid(ctx:get()) and name(ctx:get()) or ""
                        local var, num = cn:match("^BP_ItemBox(%d*)_(%d+)$")
                        if num and tonumber(num) < 1000000 then
                            local code = (tonumber(var) or 0) * 1000000 + tonumber(num)
                            log("chest sync: we opened " .. cn .. " -> asking the host to open it (" .. tostring(fsToHost(16, code)) .. ")")
                        else
                            log("chest sync: we opened " .. cn .. " (no number for the host)")
                        end
                        return
                    end
                end
            end
            chestQueue[#chestQueue + 1] = { ch = try(function() return ctx:get() end), why = path:match("[^:]+$") }
        end)
    end)
    if ok then chestHooks = chestHooks + 1 end
    log("chest sync: hook " .. path .. " " .. (ok and "registered" or ("not available (" .. tostring(e):sub(1, 80) .. ")")))
end
local chestGrantInner
local function chestGrant(ch, n, why)
    local t0 = os.clock()
    chestGrantInner(ch, n, why)
    local dt = os.clock() - t0
    if dt > 0.03 then log(string.format("chest sync: granting %s took %.0f ms", n, dt * 1000)) end
end
chestHostCopy, chestHostGot, chestSaveQueue, chestWatch = {}, {}, {}, {}
function chestWatchTick()
    local now = os.clock()
    for n, w in pairs(chestWatch) do
        if not valid(w.ch) or not valid(w.hs) then
            log("chest sync: " .. n .. " (watched) unloaded; last HoldState bool/int " .. tostring(w.last))
            chestWatch[n] = nil
        elseif now >= w.next then
            w.next = now + 10
            local cur = tostring(try(function() return w.hs:GetBooldata(w.fname) end)) .. "/" .. tostring(try(function() return w.hs:GetInt32data(w.fname) end))
            local st = try(function() return w.ch.ChestState end)
            if cur ~= w.last then log("chest sync: " .. n .. " HoldState changed " .. w.last .. " -> " .. cur .. " (ChestState " .. tostring(st) .. ")") end
            w.last = cur
            if now - w.at > 120 then chestWatch[n] = nil; log("chest sync: " .. n .. " HoldState after 2 min: " .. cur .. ", ChestState " .. tostring(st)) end
        end
    end
end
function chestSaveTick()
    for n, e in pairs(chestSaveQueue) do
        local st = valid(e.ch) and try(function() return e.ch.ChestState end)
        if st == 2 then
            chestSaveQueue[n] = nil
            local hs = try(function() return e.ch.HoldState end)
            local fname = try(function() return e.ch.HoldStateFlagName:ToString() end) or "State"
            local function hsRead()
                return tostring(try(function() return hs:GetBooldata(fname) end)) .. "/" .. tostring(try(function() return hs:GetInt32data(fname) end))
            end
            local before = valid(hs) and hsRead() or "no HoldState"
            local okb = valid(hs) and pcall(function() hs:SetBooldata(fname, true, true) end)
            local oki = valid(hs) and pcall(function() hs:SetInt32data(fname, 2, true) end)
            log("chest sync: " .. n .. " HoldState '" .. fname .. "' bool/int " .. before .. " -> set opened (bool " .. tostring(okb) .. ", int " .. tostring(oki) .. ") -> " .. (valid(hs) and hsRead() or "?"))
            chestWatch[n] = { ch = e.ch, hs = hs, fname = fname, at = os.clock(), next = os.clock() + 10, last = valid(hs) and hsRead() or "" }
            local ok, er = pcall(function() e.ch:HoldStateEvent_OnNotifySave() end)
            log("chest sync: " .. n .. " (opened by the guest) saved as opened on the host: HoldStateEvent_OnNotifySave " .. (ok and "called" or ("ERROR " .. tostring(er):sub(1, 100))) ..
                " (flag " .. tostring(try(function() return e.ch.HoldStateFlagName:ToString() end)) .. ")")
        elseif not valid(e.ch) or os.clock() - e.at > 30 then
            chestSaveQueue[n] = nil
            log("chest sync: " .. n .. " never reached the opened state here (" .. tostring(st) .. ") -> not saved")
        end
    end
end
function chestCopyToHost(ch, n)
    if chestHostGot[n] then return end
    chestHostGot[n] = true
    local lines = 0
    pcall(function()
        ch.SpawnItemInfos:ForEach(function(_, x)
            local r = x:get()
            local art = try(function() return r.ItemArticle end)
            local weight = try(function() return r.Weight end) or 0
            local sym = try(function() return r.DropProgressSymbol:ToString() end) or ""
            local pth = valid(art) and bcPath(art)
            if pth and weight >= 100 and sym == "" then
                chestIn[#chestIn + 1] = string.format("%s|%s|%s|%s|%s|%s", n .. "@host", tostring(try(function() return name(art:GetClass()) end)), pth,
                    tostring(try(function() return r.ItemCount end) or 1), tostring(try(function() return r.DegenerationType end) or 0),
                    tostring(try(function() return r.Grind end) or 0))
                lines = lines + 1
            end
        end)
    end)
    log("chest sync: " .. n .. " was opened by the guest -> " .. lines .. " entr" .. (lines == 1 and "y" or "ies") .. " for the host too")
    pcall(chestSyncGuest)
end
chestGrantInner = function(ch, n, why)
    if chestHostCopy[n] then pcall(chestCopyToHost, ch, n) end
    local guests = {}
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then guests[#guests + 1] = c end
    end
    local sent, skipped = 0, 0
    pcall(function()
        ch.SpawnItemInfos:ForEach(function(_, x)
            local r = x:get()
            local art = try(function() return r.ItemArticle end)
            local weight = try(function() return r.Weight end) or 0
            local sym = try(function() return r.DropProgressSymbol:ToString() end) or ""
            local pth = valid(art) and bcPath(art)
            if pth and weight >= 100 and sym == "" then
                local msg = string.format("CoopChest:%s|%s|%s|%s|%s|%s", n, tostring(try(function() return name(art:GetClass()) end)), pth,
                    tostring(try(function() return r.ItemCount end) or 1), tostring(try(function() return r.DegenerationType end) or 0),
                    tostring(try(function() return r.Grind end) or 0))
                for _, c in ipairs(guests) do pcall(function() c:ClientMessage(msg, FName("None"), 0) end) end
                sent = sent + 1
            else
                skipped = skipped + 1
                log("chest sync: " .. n .. " entry skipped: " .. tostring(pth) .. " weight=" .. tostring(weight) .. " sym=" .. sym)
            end
        end)
    end)
    log("chest sync: " .. n .. " opened (" .. why .. "): " .. sent .. " entries to " .. #guests .. " guest(s), " .. skipped .. " skipped")
end
function chestSyncHost()
    pcall(chestSaveTick)
    pcall(chestWatchTick)
    if os.clock() - chestAt < 2 then return end
    chestAt = os.clock()
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then chestQueue = {}; return end
    if chestHooks > 0 then
        local q = chestQueue
        chestQueue = {}
        for _, e in ipairs(q) do
            local n = valid(e.ch) and name(e.ch)
            if n and not chestGranted[n] then
                chestGranted[n] = true
                chestGrant(e.ch, n, e.why)
            end
        end
        -- safety net: a chest that sat closed in the world (6 s+) and turned opened without any hook reporting it within 4 s is still sent
        chestPending = chestPending or {}
        chestSeenAt = chestSeenAt or {}
        for _, ch in ipairs(FindAllOf("BP_ItemBox_C") or {}) do
            local n = valid(ch) and name(ch)
            local st = n and try(function() return ch.ChestState end)
            if st ~= nil then
                local old = chestSeen[n]
                chestSeen[n] = st
                chestSeenAt[n] = chestSeenAt[n] or os.clock()
                if old == 0 and st == 1 and os.clock() - chestSeenAt[n] >= 6 and not chestGranted[n] then chestPending[n] = { ch = ch, at = os.clock() } end
            end
        end
        for n, e in pairs(chestPending) do
            if chestGranted[n] then chestPending[n] = nil
            elseif os.clock() - e.at >= 4 then
                chestPending[n], chestGranted[n] = nil, true
                log("chest sync: " .. n .. " opened but no hook reported it -> sending from the state change")
                if valid(e.ch) then chestGrant(e.ch, n, "state change, no hook") end
            end
        end
        return
    end
    -- fallback (no hook registered): a state change from 0 to opened on a chest seen for 6 s or longer
    for _, ch in ipairs(FindAllOf("BP_ItemBox_C") or {}) do
        local n = valid(ch) and name(ch)
        local st = n and try(function() return ch.ChestState end)
        if st ~= nil then
            local old = chestSeen[n]
            chestSeen[n] = st
            chestSeenAt = chestSeenAt or {}
            chestSeenAt[n] = chestSeenAt[n] or os.clock()
            if old == 0 and st ~= 0 and os.clock() - chestSeenAt[n] >= 6 and not chestGranted[n] then
                chestGranted[n] = true
                chestGrant(ch, n, "state watch, fallback")
            end
        end
    end
end
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, s)
        local text = try(function() return s:get():ToString() end)
        if text and text:find("^CoopChest:") then chestIn[#chestIn + 1] = text:sub(11) end
    end)
end)
function chestSyncGuest()
    if #chestIn == 0 then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then return end
    if try(function() return pc:IsMoveInputIgnored() end) ~= false then return end   -- in a cutscene the game shows no message
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    for _, line in ipairs(chestIn) do
        local chest, cls, pth, cnt, deg, grind = line:match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$")
        local key = tostring(chest) .. "|" .. tostring(pth)
        if not pth then log("chest sync: bad line " .. line:sub(1, 120))
        elseif chestGot[key] then log("chest sync: " .. key .. " already received")
        else
            chestGot[key] = true
            local a = StaticFindObject(pth)
            if not valid(a) then pcall(function() a = LoadAsset(pth) end) end
            local n, d, g = tonumber(cnt) or 1, tonumber(deg) or 0, tonumber(grind) or 0
            local ok, e = false, "article not found"
            if valid(a) then
                if cls:find("Weapon", 1, true) then ok, e = pcall(function() helper:UpdateWeaponInventoryInfo(mine, a, n, d, g, false) end)
                elseif cls:find("Jinkaku", 1, true) then ok, e = pcall(function() helper:UpdateJinkakuInventoryInfo(mine, a, n, d, g, false) end)
                elseif cls:find("Item", 1, true) then ok, e = pcall(function() helper:GainItem(mine, a, n) end)
                else e = "unknown class " .. cls end
            end
            log("chest sync: " .. pth .. " x" .. n .. " from " .. chest .. " -> " .. (ok and "received" or ("FAILED " .. tostring(e):sub(1, 120))))
        end
    end
    chestIn = {}
end
-- Cutscene sync trace (2026-11-05, log only): CoopNative samples the scenario manager's ready flags, it only needs the address.
sceneMgrAt, sceneMgrSent = -1000, nil
-- (12-12, third 3-player session: every cutscene start held the host 15 s, "PLAY after 15.0 s held (15 s without a go)") the arrival
-- gate's "ready apart from the host's start" on a guest's PC reads the manager's ready flags through this address, which was sent
-- only with the trace switch on: the test copies had it, a kit guest never reported READY for a cutscene. Sent with the gate too.
function sceneMgrSend()
    if not (iniHas("scene_trace=1") or iniHas("arrival_sync=1")) or os.clock() - sceneMgrAt < 5 then return end
    sceneMgrAt = os.clock()
    local m = FindFirstOf("ScenarioManager")
    local ad = valid(m) and try(function() return m:GetAddress() end)
    if not ad or ad == sceneMgrSent then return end
    sceneMgrSent = ad
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write(string.format("scenmgr %X\n", ad)); c:close() end
    log(string.format("scene flags: manager %X %s", ad, name(m)))
end
-- Co-op version on the title screen (owner 2026-11-03: to see that both PCs run the same kit). The game's version text on the
-- title gets "  /  seamless co-op <kit>" appended (plugins\\CoopKitVersion.txt).
-- v2 (2026-11-03, after title-screen crashes inside UE4SS): no search while menus are being built. Every 2 s only a cheap check
-- whether the title menu component exists; once it has existed for 5 s, ONE pass over the text blocks; at most 3 passes per
-- title visit, and nothing while a world (our player character) exists. The first pass logs the title's texts once.
titleVerAt, titleVerLogged, titleSeenAt, titlePasses, titleDone = -1000, false, nil, 0, false
function titleVersion()
    if titleDone or os.clock() - titleVerAt < 2 then return end
    titleVerAt = os.clock()
    local tm = FindFirstOf("TitleMenuUIComponent")
    if not valid(tm) then titleSeenAt, titlePasses = nil, 0; return end
    titleSeenAt = titleSeenAt or os.clock()
    -- it did not show up in the first passes on 11-03, so it may be filled later: a pass every 10 s, 6 at most
    if os.clock() - titleSeenAt < 5 or titlePasses >= 6 or os.clock() < (titleNextAt or 0) then return end
    titleNextAt = os.clock() + 10
    titlePasses = titlePasses + 1
    if titlePasses == 6 then log("title version: last pass, the version line was not found in any text block so far") end
    local vf = io.open(WIN64 .. "\\plugins\\CoopKitVersion.txt", "r")
    local ver = vf and (vf:read("*l") or ""):gsub("CodeVein%-guest%-update%-", ""):gsub("%.zip", ""):gsub("%s", "") or "?"
    if vf then vf:close() end
    local seen = {}
    for _, tb in ipairs(FindAllOf("TextBlock") or {}) do
        local txt = valid(tb) and try(function() return tb:GetText():ToString() end)
        if txt and txt ~= "" then
            -- only what is really on screen (2026-11-04: the line changed so far was never seen on the title)
            local vis = try(function() return tb:IsVisible() end)
            if not titleVerLogged and vis == true and #seen < 60 then seen[#seen + 1] = name(tb) .. "=" .. txt:sub(1, 40) end
            if txt:find("co-op", 1, true) then titleDone = true
            -- the real line is "Game client ver. 1.53.93354" (owner 2026-11-04); "Version: First Blood" was another text
            -- 19:15 test: no text block holds that line, so the version goes behind the copyright line the owner can see
            elseif #txt < 60 and (txt:lower():find("ver%.%s*%d") or txt:find("BANDAI NAMCO", 1, true)) then
                local ok = pcall(function() tb:SetText(FText(txt .. "  /  seamless co-op " .. ver)) end)
                log("title version: '" .. txt .. "' -> seamless co-op " .. ver .. " " .. tostring(ok) .. " visible=" .. tostring(vis) .. " " .. tostring(try(function() return tb:GetFullName() end)):sub(1, 160))
                if ok then titleDone = true end
            end
        end
    end
    if not titleVerLogged then titleVerLogged = true; log("title version: pass " .. titlePasses .. ", texts: " .. table.concat(seen, " | "):sub(1, 3000)) end
end
function teleportToMark(why)
    local v = iniValue("test_mark")
    if not v then log("tp: no test_mark in CoopNative.ini"); return end
    -- (2026-11-03: "v and v:match(...)" kept only the first capture -> y/z nil -> the log line failed inside pcall, silently)
    local x, y, z = v:match("(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+)")
    if not z then log("tp: test_mark unreadable: " .. tostring(v)); return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) then log("tp: no character"); return end
    local rot = try(function() return mine:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }
    local ok = pcall(function() mine:K2_TeleportTo({ X = tonumber(x), Y = tonumber(y), Z = tonumber(z) + 50 }, rot) end)
    log("tp (" .. why .. "): " .. name(mine) .. " -> " .. x .. "," .. y .. "," .. z .. " " .. tostring(ok))
end
autoTpDone, autoTpSeen = false, nil
function autoTeleportToMark()
    if autoTpDone or not iniHas("test_mark_autotp=1") then return end
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) ~= 3 then return end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not (valid(mine) and name(mine):find("BP_Player_C", 1, true)) then return end
    autoTpSeen = autoTpSeen or os.clock()
    if os.clock() - autoTpSeen < 8 then return end
    autoTpDone = true
    local okt, et = pcall(teleportToMark, "save loaded")
    if not okt then log("tp ERROR " .. tostring(et):sub(1, 160)) end
end
-- 2026-11-03: UE4SS crashed inside its object hash tables (+0xC77xxx) on the title screen and while loading, more often since
-- the per-second object searches grew. The world-only checks in probeCommands run only while our own player character exists.
-- Trigger survey (11-09, walls_survey=1): 11-09 20:04 the host could not talk to NPCs or open the appearance editor after the stage trip. Every 2 s in Home Base:
-- the field triggers within 4 m of us that are not seats, on change: state, gimmick, message flag, overlap, button, what our trigger component has elected.
trSeen, trAt, trLines = {}, 0, 0
function trigSurveyTick()
    if not WSV or not fsInBase or not valid(fsMyChar) then return end
    local now = os.clock()
    if now - trAt < 2 or now < hbUntil + 10 then return end
    trAt = now
    local at = try(function() return fsMyChar:K2_GetActorLocation() end)
    if not at then return end
    local tcl = StaticFindObject("/Script/Extensions.FieldTriggerActionComponent")
    local c = valid(tcl) and try(function() return fsMyChar:GetComponentByClass(tcl) end)
    local tg = valid(c) and try(function() return c:GetTargetFieldTrigger() end)
    local tgn = valid(tg) and name(tg) or "none"
    local ex = tostring(valid(c) and try(function() return c:ExistActionButton() end))
    local tick = tostring(valid(c) and try(function() return c:IsComponentTickEnabled() end))
    local ckey = "component:" .. tgn .. "/" .. ex .. "/" .. tick
    if trSeen.__c ~= ckey then
        trSeen.__c = ckey
        trLines = trLines + 1
        if trLines <= 300 then log(string.format("triggers: our trigger component (%s): target %s, button shown %s, tick %s", name(fsMyChar), tgn, ex, tick)) end
    end
    for _, q in ipairs(FindAllOf("FieldTriggerBase") or {}) do
        if valid(q) then
            local n = name(q)
            if not n:find("Sitting", 1, true) then
                local l = try(function() return q:K2_GetActorLocation() end)
                if l then
                    local d = math.sqrt((l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + (l.Z - at.Z) ^ 2)
                    if d < 400 then
                        local ba = try(function() return q.BindingArea end)
                        local over = valid(ba) and try(function() return ba:IsOverlappingActor(fsMyChar) end)
                        local key = table.concat({ tostring(try(function() return q.State end)), tostring(try(function() return q.bGimmickVisibility end)),
                            tostring(try(function() return q.bCanShowMessage end) == true), tostring(over), tostring(try(function() return q:IsActionButtonActive(fsMyChar) end)),
                            tostring(try(function() return q.bHidden end)), tgn == n and "elected" or "-" }, "/")
                        if trSeen[n] ~= key then
                            trSeen[n] = key
                            trLines = trLines + 1
                            if trLines <= 300 then
                                log(string.format("triggers: %s (%.0f cm): state/gimmick/canShow/overlap/active/hidden/target = %s | class %s", n, d, key, name(q:GetClass())))
                            end
                        end
                    end
                end
            end
        end
    end
end
-- Co-op fog (fog_open=1, both PCs; 11-10): BP_BarrierWall with ForMultiplay (the *_Multi walls; mist + blocking collision only, no level volumes) switch themselves on within
-- about 60-96 m of a player. Switched off here every second: the barrier (SetStateBarrierWall false), its mist (SetStateMistWall false, hidden), the blocking collision, and the wall's tick
-- stopped so its distance logic does not switch it on again. CoopNative fog_free=1 lets the area-entry check pass for the field change that follows.
fogAt, fogLines, fogDone = 0, 0, {}
fogQuietUntil = 0
function fogQuiet(sec)
    fogQuietUntil = math.max(fogQuietUntil, os.clock() + sec)
end
spList, spSince, spLast, spChangeAt, spStallLogged, spLines, spRes, spResAt = nil, nil, -1, 0, false, 0, nil, -1000
-- number of levels this PC is still loading, showing or hiding (wanted loaded but not loaded, wanted shown but not shown, shown but not wanted)
function streamPending()
    if not spList then
        spList = {}
        for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do if valid(l) then spList[#spList + 1] = l end end
    end
    local n, ex = 0, nil
    for _, l in ipairs(spList) do
        if valid(l) then
            local sl = try(function() return l.bShouldBeLoaded end)
            local sv = try(function() return l.bShouldBeVisible end)
            local iv = try(function() return l:IsLevelVisible() end)
            local busy = (sv and not iv) or (iv and not sv)
            if not busy and sl then busy = not try(function() return l:IsLevelLoaded() end) end
            if busy then
                n = n + 1
                if not ex then
                    local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
                    ex = type(pkg) == "string" and (pkg:match("[^/]+$") or pkg) or "?"
                end
            end
        end
    end
    return n, ex
end
-- settled: nothing pending for 1.5 s, or the same count for 10 s (a level that never finishes must not lock the walls for good)
function streamSettled(now)
    if spRes and now - spResAt < 0.5 then return spRes[1], spRes[2] end
    local n, ex = streamPending()
    if n ~= spLast then
        if spLines < 200 and ((n == 0 and spLast > 0) or (n > 0 and spLast <= 0)) then
            spLines = spLines + 1
            log(n == 0 and "streaming: settled on our side" or ("streaming: " .. n .. " level(s) busy on our side (e.g. " .. tostring(ex) .. ")"))
        end
        spLast, spChangeAt, spStallLogged = n, now, false
    end
    if n > 0 then spSince = nil else spSince = spSince or now end
    local ok = spSince ~= nil and now - spSince >= 1.5
    if not ok and n > 0 and now - spChangeAt >= 10 then
        ok = true
        if not spStallLogged then spStallLogged = true; log("streaming: " .. n .. " level(s) unchanged for 10 s (e.g. " .. tostring(ex) .. ") -> treated as settled") end
    end
    spRes, spResAt = { ok, n }, now
    return ok, n
end
-- the game's own walls (not _Multi) within 80 m: every change logged, to see when the game switches its loading walls
function fogGameWalls(list)
    if gwSentPending then gwSentAt, gwSentPending = os.clock(), false end
    if os.clock() - (gwSentAt or -1000) > 10 then gwSentPending = true end
    local pcw = localPC()
    local me = valid(pcw) and try(function() return pcw.Pawn end) or nil
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    fogGame = fogGame or {}
    for _, w in ipairs(list) do
        if valid(w) and try(function() return w.ForMultiplay end) ~= true then
            local wl = try(function() return w:K2_GetActorLocation() end)
            if wl and (pl.X - wl.X) ^ 2 + (pl.Y - wl.Y) ^ 2 + (pl.Z - wl.Z) ^ 2 < 8000 * 8000 then
                local n = name(w)
                local mist = try(function() return w.MistWall end)
                local iw = try(function() return w.InvisibleWall end)
                local sig = string.format("enabled %s mist %s hidden %s collision %s", tostring(try(function() return w.IsEnabled end)),
                    tostring(valid(mist) and try(function() return mist.bProcessEnable end)), tostring(valid(mist) and try(function() return mist.bHidden end)),
                    tostring(valid(iw) and try(function() return iw:GetCollisionEnabled() end)))
                if iniHas("gwall_mirror=1") then
                    local on = try(function() return w.IsEnabled end) == true or (valid(mist) and try(function() return mist.bProcessEnable end) == true)
                        or (valid(iw) and (try(function() return iw:GetCollisionEnabled() end) or 0) ~= 0)
                    gwState = gwState or {}
                    local gsg = appGS()
                    if valid(gsg) and try(function() return gsg.Role end) == 3 and (gwState[n] ~= on or (on and os.clock() - (gwSentAt or -1000) > 10)) then
                        gwState[n] = on
                        for _, cg in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                            if valid(cg) and not try(function() return cg:IsLocalController() end) then
                                pcall(function() cg:ClientMessage("CoopGWall:" .. n .. ":" .. (on and "1" or "0"), FName("None"), 0) end)
                            end
                        end
                    end
                end
                if fogGame[n] ~= sig then
                    local first = fogGame[n] == nil
                    fogGame[n] = sig
                    fogGameLines = (fogGameLines or 0) + 1
                    if fogGameLines <= 150 then
                        log(string.format("fog: game wall %s %s: %s (%.0f m, field %s)", n, first and "seen" or "changed", sig,
                            math.sqrt((pl.X - wl.X) ^ 2 + (pl.Y - wl.Y) ^ 2 + (pl.Z - wl.Z) ^ 2) / 100, tostring(alCur)))
                    end
                end
            end
        end
    end
end
fogVisChecks = {}
function fogVisOn(mist, n)
    fogFadeHide[n] = nil
    pcall(function() mist:SetActorTickEnabled(true) end)
    local meshes = try(function() return mist.MeshArray:GetArrayNum() end) or 0
    if meshes == 0 then pcall(function() mist:ConstructEffect() end) end
    pcall(function() mist.bProcessEnable = true end)
    pcall(function() mist.bProcess = true end)
    fogVisChecks[#fogVisChecks + 1] = { m = mist, n = n, at = os.clock() + 2 }
end
function fogVisCheckTick()
    if #fogVisChecks == 0 then return end
    local keep = {}
    for _, c in ipairs(fogVisChecks) do
        if os.clock() < c.at then
            keep[#keep + 1] = c
        elseif valid(c.m) then
            fogVisLines = (fogVisLines or 0) + 1
            if fogVisLines <= 60 then
                log(string.format("fog: %s 2 s after switching on: enable %s process %s weight %s hidden %s tick %s, plates %s effects %s", c.n,
                    tostring(try(function() return c.m.bProcessEnable end)), tostring(try(function() return c.m.bProcess end)),
                    tostring(try(function() return c.m.ProcessWeight end)), tostring(try(function() return c.m.bHidden end)),
                    tostring(try(function() return c.m:IsActorTickEnabled() end)), tostring(try(function() return c.m.MeshArray:GetArrayNum() end)),
                    tostring(try(function() return c.m.EffectArray:GetArrayNum() end))))
            end
        end
    end
    fogVisChecks = keep
end
function alShownFields()
    if not alMain then pcall(alUpdateCur) end
    local s = {}
    for _, e in ipairs(alMain or {}) do
        if valid(e.l) then
            local v = try(function() return e.l:IsLevelVisible() end) == true
            s[e.f] = (s[e.f] == true) or v
        end
    end
    return s
end
-- 2) fog fade-out (fog_fade=1, owner 11-17: "it just vanishes instantly, in single player it slowly dissipates"): only the mist's own switches
-- are flipped and its tick fades it out (ProcessStateMistWall); the actor is hidden 3 s later. Collision goes off at once as before.
fogFadeHide = {}
function fogFadeOff(mist, n)
    pcall(function() mist:SetActorTickEnabled(true) end)
    pcall(function() mist.bProcessEnable = false end)
    pcall(function() mist.bProcess = true end)
    fogFadeHide[n] = { m = mist, at = os.clock() + 3 }
end
function fogFadeTick()
    for n, e in pairs(fogFadeHide) do
        if os.clock() >= e.at then
            fogFadeHide[n] = nil
            if valid(e.m) and try(function() return e.m.bProcessEnable end) ~= true then pcall(function() e.m:SetActorHiddenInGame(true) end) end
        end
    end
end
rgAt, rgLines = -1000, 0
function radarGuestTick()
    local now = os.clock()
    if now - rgAt < 1 then return end
    rgAt = now
    if tpfOnAt ~= nil or (iniHas("wall_settle=1") and not streamSettled(now)) then return end   -- (no NPC changes while loading)
    local gs = appGS()
    if not valid(gs) or try(function() return gs.Role end) == 3 then return end
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
    if not pl then return end
    local on, off = {}, 0
    for _, q in ipairs(FindAllOf("ScenarioCharacter") or {}) do
        if valid(q) then
            local loc = try(function() return q:K2_GetActorLocation() end)
            if loc then
                local pv = try(function() return q.bProgressVisibility end)
                local hid = try(function() return q.bHidden end)
                local dist = try(function() return q.RadarDistanceThreshold end)
                local ht = try(function() return q.RadarHeightThreshold end)
                if type(dist) ~= "number" or dist <= 0 then dist = 5000 end
                local dx, dy, dz = loc.X - pl.X, loc.Y - pl.Y, loc.Z - pl.Z
                local want = pv ~= false and hid ~= true and dx * dx + dy * dy <= dist * dist and (type(ht) ~= "number" or ht <= 0 or math.abs(dz) <= ht)
                if try(function() return q.bShouldBeVisible end) ~= want then
                    pcall(function() q.bShouldBeVisible = want end)
                    if want then on[#on + 1] = name(q) else off = off + 1 end
                end
            end
        end
    end
    if (#on > 0 or off > 0) and rgLines < 200 then
        rgLines = rgLines + 1
        log("radar: map icons on for " .. (#on > 0 and table.concat(on, ", ") or "-") .. (off > 0 and (", " .. off .. " off (out of range or hidden)") or ""))
    end
end
dropTraceDone, dropLines = false, 0
function dropTraceSetup()
    if dropTraceDone or not iniHas("drop_trace=1") then return end
    dropTraceDone = true
    for _, fn in ipairs({ "RPCServer_DropItemEvent", "RPCMulticast_DropItemEvent", "RPCClient_DropItemEvent", "SpawnFieldTriggerItem" }) do
        local ok, e = pcall(function()
            RegisterHook("/Script/Extensions.DropItemComponent:" .. fn, function(ctx, p)
                dropLines = dropLines + 1
                if dropLines > 200 then return end
                local c = try(function() return ctx:get() end)
                local full = valid(c) and try(function() return c:GetFullName() end) or "?"
                log("drop: " .. fn .. "(" .. tostring(try(function() return p:get() end)) .. ") on " .. tostring(full):sub(1, 160))
            end)
        end)
        log("drop trace: hook " .. fn .. " " .. (ok and "registered" or ("not available (" .. tostring(e):sub(1, 80) .. ")")))
    end
end
pcall(dropTraceSetup)
ccAt, ccLast, ccLines = -1000, {}, 0
function compCensusTick()
    local now = os.clock()
    if now - ccAt < 20 or now < hbUntil + 10 or tpfOnAt ~= nil or pendingTp ~= nil then return end
    if iniHas("wall_settle=1") and not streamSettled(now) then return end
    ccAt = now
    local cls = StaticFindObject("/Script/Engine.ActorComponent")
    if not valid(cls) then return end
    local rows = {}
    for _, q in ipairs(FindAllOf("Character") or {}) do
        if valid(q) then
            local comps = try(function() return q:GetComponentsByClass(cls) end)
            if type(comps) == "table" then rows[#rows + 1] = { n = name(q), c = #comps, comps = comps, a = try(function() return q:GetAddress() end) } end
        end
    end
    table.sort(rows, function(a, b) return a.c > b.c end)
    local top = {}
    for i = 1, math.min(5, #rows) do top[#top + 1] = rows[i].n .. "=" .. rows[i].c end
    ccLines = ccLines + 1
    if ccLines > 600 then return end
    log("census: " .. #rows .. " characters, most components: " .. table.concat(top, " "))
    do
        local tf = io.open(WIN64 .. "\\plugins\\CoopNative.traitscan", "w")
        if tf then
            for _, r in ipairs(rows) do if r.a then tf:write(string.format("%X\n", r.a)) end end
            tf:close()
            local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
            if c then c:write("traitscan\n"); c:close() end
        end
    end
    for _, r in ipairs(rows) do
        local old = ccLast[r.n]
        if old and r.c - old >= 15 then log(string.format("census: %s grew %d -> %d components in 20 s", r.n, old, r.c)) end
        ccLast[r.n] = r.c
    end
    ccHist = ccHist or {}
    for ri = 1, math.min(3, #rows) do
    local t1 = rows[ri]
    if t1 and not ccHist[t1.n] then
        ccHist[t1.n] = true
        local hist = {}
        for _, c in ipairs(t1.comps) do
            local cc = try(function() return c:get() end) or c
            local cn = valid(cc) and try(function() return cc:GetClass():GetFName():ToString() end) or "?"
            hist[cn] = (hist[cn] or 0) + 1
        end
        local hl = {}
        for k, v in pairs(hist) do hl[#hl + 1] = { k = k, v = v } end
        table.sort(hl, function(a, b) return a.v > b.v end)
        local s = {}
        for i = 1, math.min(14, #hl) do s[#s + 1] = hl[i].k .. "=" .. hl[i].v end
        log("census: " .. t1.n .. " (" .. t1.c .. " components) by class: " .. table.concat(s, " "))
    end
    end
end
function fogOpenTick()
    local now = os.clock()
    if now - fogAt < 1 or now < hbUntil + 10 then return end
    fogAt = now
    if iniHas("wall_settle=1") then
        local settled, pend = streamSettled(now)
        if not settled then
            if not fogWaitLogged then
                fogWaitLogged = true
                fogWaitLines = (fogWaitLines or 0) + 1
                if fogWaitLines <= 100 then log("fog: " .. pend .. " level(s) still streaming here -> walls untouched until it settles") end
            end
            return
        end
        if fogWaitLogged then
            fogWaitLogged = false
            if (fogWaitLines or 0) <= 100 then log("fog: streaming settled -> walls checked again") end
        end
        if wnPending then
            wnPending = false
            local pw = io.open(WIN64 .. "\\plugins\\CoopProbe.cmd", "a")
            if pw then pw:write("wallsnear\n"); pw:close() end
        end
    end
    local wallList = FindAllOf("BP_BarrierWall_C") or {}
    pcall(fogGameWalls, wallList)
    pcall(fogVisCheckTick)
    pcall(fogFadeTick)
    if (gwWant and iniHas("gwall_mirror=1")) or iniHas("gwall_guard=1") then
        gwWant = gwWant or {}
        local gsm = appGS()
        if valid(gsm) and try(function() return gsm.Role end) ~= 3 then
            local shown = iniHas("gwall_guard=1") and alShownFields() or nil
            gwGuard = gwGuard or {}
            for _, w in ipairs(wallList) do
                local n = valid(w) and try(function() return w.ForMultiplay end) ~= true and name(w) or nil
                local want = n and gwWant[n]
                if n and shown then
                    local a, b = n:match("^BarrierWall_(%a+%d+)_(%a+%d+)")
                    local guard = a and (n:find("_Halfway", 1, true) and b or a)
                    if guard and shown[guard] ~= nil then
                        local localOn = not shown[guard]
                        if gwGuard[n] ~= localOn then
                            gwGuard[n] = localOn
                            gwGuardLines = (gwGuardLines or 0) + 1
                            if gwGuardLines <= 120 then log("fog: loading wall " .. n .. " guards " .. guard .. ": " .. (localOn and "not loaded here -> on" or "loaded here -> off (unless the host has it on)")) end
                        end
                        want = (want == true) or localOn
                    end
                end
                if want ~= nil then
                    local mist = try(function() return w.MistWall end)
                    local iw = try(function() return w.InvisibleWall end)
                    local on = try(function() return w.IsEnabled end) == true or (valid(mist) and try(function() return mist.bProcessEnable end) == true)
                        or (valid(iw) and (try(function() return iw:GetCollisionEnabled() end) or 0) ~= 0)
                    if on ~= want then
                        pcall(function() w:SetStateBarrierWall(want) end)
                        if valid(mist) then
                            if want then
                                pcall(function() mist:SetActorHiddenInGame(false) end)
                                pcall(function() mist:SetStateMistWall(true, true) end)
                                pcall(function() mist:OnActivate(true) end)
                                if iniHas("fog_visual=1") then fogVisOn(mist, n) end
                            elseif iniHas("fog_fade=1") then
                                fogFadeOff(mist, n)
                            else
                                pcall(function() mist:SetStateMistWall(false, true) end)
                                pcall(function() mist:OnDeactivate(true) end)
                                pcall(function() mist:SetActorHiddenInGame(true) end)
                            end
                        end
                        if valid(iw) then pcall(function() iw:SetCollisionEnabled(want and 3 or 0) end) end
                        gwLines = (gwLines or 0) + 1
                        if gwLines <= 120 then log("fog: game wall " .. n .. " mirrored from the host: " .. (want and "on" or "off")) end
                    end
                end
            end
        end
    end
    for _, w in ipairs(wallList) do
        if valid(w) and try(function() return w.ForMultiplay end) == true then
            local n = name(w)
            local mist = try(function() return w.MistWall end)
            local mon = valid(mist) and try(function() return mist.bProcessEnable end)
            local iw = try(function() return w.InvisibleWall end)
            local col = valid(iw) and try(function() return iw:GetCollisionEnabled() end)
            local wx = n:match("^BarrierWall_(%a+%d+)_")
            local allowed = not iniHas("airlock=1") or (wx ~= nil and wx == alCur)
            local en = try(function() return w.IsEnabled end)
            local mhid = valid(mist) and try(function() return mist.bHidden end)
            local mvis = en == true and mhid == false
            do
                local pcw = localPC()
                local me = valid(pcw) and try(function() return pcw.Pawn end) or nil
                local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
                local wl = try(function() return w:K2_GetActorLocation() end)
                if pl and wl and (pl.X - wl.X) ^ 2 + (pl.Y - wl.Y) ^ 2 + (pl.Z - wl.Z) ^ 2 < 3000 * 3000 then
                    local sig = string.format("enabled %s mist %s hidden %s collision %s allowed %s (field %s)", tostring(en), tostring(mon), tostring(mhid), tostring(col), tostring(allowed), tostring(alCur))
                    fogNear = fogNear or {}
                    if fogNear[n] ~= sig then
                        fogNear[n] = sig
                        fogNearLines = (fogNearLines or 0) + 1
                        if fogNearLines <= 300 then log("fog: near " .. n .. ": " .. sig) end
                    end
                end
            end
            fogOffSet = fogOffSet or {}
            if not allowed and fogOffSet[n] and iniHas("airlock=1") then
                fogOffSet[n] = nil
                pcall(function() w:SetStateBarrierWall(true) end)
                if valid(mist) then
                    pcall(function() mist:SetActorHiddenInGame(false) end)
                    pcall(function() mist:SetStateMistWall(true, true) end)
                    pcall(function() mist:OnActivate(true) end)
                    if iniHas("fog_visual=1") then fogVisOn(mist, n) end
                end
                if valid(iw) then pcall(function() iw:SetCollisionEnabled(3) end) end
                log(string.format("fog: %s switched on again (field %s), now mist %s, collision %s", n, tostring(alCur),
                    tostring(valid(mist) and try(function() return mist.bProcessEnable end)), tostring(valid(iw) and try(function() return iw:GetCollisionEnabled() end))))
            end
            if allowed and not fogFadeHide[n] and (mon == true or mvis or (type(col) == "number" and col ~= 0)) then
                fogOffSet[n] = true
                pcall(function() w:SetStateBarrierWall(false) end)
                if valid(mist) and iniHas("fog_fade=1") then
                    fogFadeOff(mist, n)
                elseif valid(mist) then
                    pcall(function() mist:SetStateMistWall(false, true) end)
                    pcall(function() mist:OnDeactivate(true) end)
                    pcall(function() mist:SetActorHiddenInGame(true) end)
                end
                if valid(iw) then pcall(function() iw:SetCollisionEnabled(0) end) end
                fogDone[n] = (fogDone[n] or 0) + 1
                fogLines = fogLines + 1
                if fogLines <= 60 then
                    log(string.format("fog: %s switched off (mist %s, collision %s), now mist %s, collision %s (%d times)", n, tostring(mon), tostring(col),
                        tostring(valid(mist) and try(function() return mist.bProcessEnable end)), tostring(valid(iw) and try(function() return iw:GetCollisionEnabled() end)), fogDone[n]))
                end
            end
        end
    end
end
lvlAt, lvlPawn, lvlLines = 0, nil, 0
function lvlWatchTick(force)
    local now = os.clock()
    if coopWorldQuiet and coopWorldQuiet() then return end
    if not force and (now < hbUntil + 10 or (fogQuietUntil and now < fogQuietUntil - 50)) then return end
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local pa = valid(pawn) and name(pawn):find("BP_Player", 1, true) and try(function() return pawn:GetAddress() end) or nil
    if not pa then return end
    local due = 15
    if pa ~= lvlPawn then lvlPawn, lvlAt = pa, now - 15 + 6 end   -- a new character: look again in 6 s
    if now - lvlAt < due then return end
    lvlAt = now
    local addrs, who = {}, {}
    for _, comp in ipairs(FindAllOf("HumanContextComponent") or {}) do
        local o = valid(comp) and try(function() return comp:GetOwner() end)
        if valid(o) and name(o):find("BP_Player_C", 1, true) then
            local a = try(function() return comp:GetAddress() end)
            if a then
                addrs[#addrs + 1] = string.format("%X", a)
                who[#who + 1] = string.format("%s=0x%X%s", name(o), a, (try(function() return o:GetAddress() end) == pa) and "(ours)" or "")
            end
        end
    end
    if #addrs == 0 then return end
    lvlLines = lvlLines + 1
    if lvlLines <= 200 then
        log("level watch: " .. table.concat(who, " "))
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if f then f:write("lvlinfo " .. table.concat(addrs, " ") .. "\n"); f:close() end
    end
end
-- Fog streaming v3 (11-13; fog_stream=1, both PCs). Owner's rule: Area 2 | tunnel | Area 1, a co-op fog wall at each end; Area 1 loads (and Area 2
-- unloads) where the players are, on every area. 11-13 07:15, co-op, read on the host: all 76 volumes enabled, IsAllForceDisabled false, both players
-- in LSV_St05_St07a (wants its levels), and the host's game sent the guest NO level streaming update during the whole crossing (his log), while it
-- did for St09 and Home Base before. 11-12: on the guest the volumes beyond the walls were found switched off again and again. So each PC looks after
-- the volumes its own world uses: the host for every player, the guest for himself; a disabled one is switched on with the game's own bytes (CoopNative
-- "lsvon"). For every volume found, the levels it streams and their state on this PC are logged on change, so the logs show which PC lacks which level.
-- Never touches LevelStreaming flags. Quiet during teleports / Home Base flows / the guest's teleport fade, in Home Base, 10 s after a new character.
alCur, alMain, alPlayer, alSwitch, alSentAt, alCurAt = nil, nil, {}, nil, 0, 0
-- the field a streaming zone belongs to, from its name: LSV_St05_St07b -> St05, LSV_PDFixed09 -> PDFixed09, LSV_DLC_PDFixed12 -> DLC_PDFixed12, LSV_MilCamp -> MilCamp
function alZoneField(n)
    local d = n:match("^LSV_DLC_(%w+)")
    if d then return "DLC_" .. d end
    return n:match("^LSV_(%a+%d+)") or n:match("^LSV_(%a+)")
end
local function alCmd(s)
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if f then f:write(s .. "\n"); f:close() end
end
function alAbort(why)
    if alSwitch then
        alCmd("fieldstream 0")
        log("airlock: zone streaming closed (" .. why .. ")")
        alSwitch = nil
    end
end
-- the current field on this PC = the field whose stage main level (St05_City_SM, St07_Duomo_SM, ...) is the only one shown
function alUpdateCur()
    if not alMain then
        alMain = {}
        for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
            if valid(l) then
                local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
                local nm = type(pkg) == "string" and (pkg:match("[^/]+$") or pkg) or nil
                local f, rest
                if nm then f, rest = nm:match("^(St%d+)_(.+)_SM$") end
                if f and not rest:match("^St%d") then alMain[#alMain + 1] = { f = f, l = l, n = nm } end
            end
        end
        log("airlock: " .. #alMain .. " stage main levels found")
    end
    local vis, nvis = {}, 0
    for _, e in ipairs(alMain) do
        if not vis[e.f] and valid(e.l) and try(function() return e.l:IsLevelVisible() end) then vis[e.f] = true; nvis = nvis + 1 end
    end
    if nvis == 1 then
        local f = next(vis)
        if f ~= alCur then
            log("airlock: current field " .. tostring(alCur) .. " -> " .. f .. " (its main level is the one shown)")
            alCur, alSentAt = f, 0
        end
    end
end
-- one player's field: F when every zone he stands in belongs to F, nil in an overlap of two fields or outside all zones
function alNote(key, zones, now)
    local e = alPlayer[key] or {}
    local f1, mixed = nil, false
    for _, n in ipairs(zones) do
        local f = alZoneField(n)
        if f then
            if f1 == nil then f1 = f elseif f ~= f1 then mixed = true end
        end
    end
    local touch = {}
    for _, n in ipairs(zones) do
        local f = alZoneField(n)
        if f then touch[f] = true end
    end
    e.touch = touch
    e.own = (not mixed) and f1 or nil
    local shown = tostring(e.own or (mixed and "both (overlap)" or "no zone"))
    if shown ~= e.logged then
        e.logged = shown
        log("airlock: " .. key .. " is in " .. shown .. " (zones: " .. table.concat(zones, " ") .. ")")
    end
    e.at = now
    alPlayer[key] = e
end
function alDecide2(players, now)
    local cand, allCur, n = nil, true, 0
    for _, p in ipairs(players) do
        local e = alPlayer[name(p)]
        if not e or not e.at or now - e.at > 6 or not e.touch then return end
        n = n + 1
        if e.own ~= alCur then allCur = false end
        local set = {}
        for f in pairs(e.touch) do if f ~= alCur then set[f] = true end end
        if cand == nil then cand = set else for f in pairs(cand) do if not set[f] then cand[f] = nil end end end
    end
    if n == 0 then return end
    local target = cand and next(cand) or nil
    if alSwitch then
        if alCur == alSwitch.to and not alSwitch.loadedAt then
            alSwitch.loadedAt = now
            log(string.format("airlock: %s is the loaded field on our side after %.1f s", alSwitch.to, now - alSwitch.at))
        end
        local okS = streamSettled(now)
        local why
        if allCur and okS then
            alSwitch.doneAt = alSwitch.doneAt or now
            if now - alSwitch.doneAt >= 3 and (not alSwitch.resettle or now - alSwitch.at >= 10) then
                why = (alSwitch.resettle and ("re-settled, everyone in " .. alCur)) or ((alCur == alSwitch.to) and ("done, everyone in " .. alCur)) or ("everyone back in " .. alCur)
            end
        else
            alSwitch.doneAt = nil
        end
        if not why and not allCur and not target then
            alSwitch.splitAt = alSwitch.splitAt or now
            if now - alSwitch.splitAt > 5 then why = "players split for 5 s" end
        elseif not why then
            alSwitch.splitAt = nil
        end
        if why then
            if why == "players split for 5 s" and iniHas("airlock_resettle=1") then alResettle = true end
            alCmd("fieldstream 0")
            log(string.format("airlock: zone streaming closed again (%s, streaming settled, %.1f s after the start)", why, now - alSwitch.at))
            local pw = io.open(WIN64 .. "\\plugins\\CoopProbe.cmd", "a")
            if pw then pw:write("wallsnear\n"); pw:close() end
            alSwitch, alSentAt = nil, 0
        end
        return
    end
    if alResettle and allCur and not target then
        alResettle = false
        alSwitch = { to = alCur, at = now, resettle = true }
        alCmd("fieldstream 1")
        log("airlock: everyone is together in " .. alCur .. " again after a split -> zone streaming on once more, so the game settles its walls")
        return
    end
    if target then
        alSwitch = { to = target, at = now }
        alCmd("fieldstream 1")
        log("airlock: every player reaches into " .. target .. " (current field " .. alCur .. ") -> zone streaming on, as when playing alone")
    end
end
function alDecide(players, now)
    if not alCur then return end
    if iniHas("airlock_overlap=1") then return alDecide2(players, now) end
    if alSwitch then
        if alCur == alSwitch.to and not alSwitch.loadedAt then
            alSwitch.loadedAt = now
            log(string.format("airlock: %s is the loaded field on our side after %.1f s", alSwitch.to, now - alSwitch.at))
        end
        local okS, pendS = true, 0
        if alSwitch.loadedAt and iniHas("wall_settle=1") then okS, pendS = streamSettled(now) end
        if (alSwitch.loadedAt and now - alSwitch.loadedAt >= 3 and okS) or now - alSwitch.at > 45 then
            alCmd("fieldstream 0")
            log("airlock: zone streaming closed again (" .. (alSwitch.loadedAt and (okS and ("done, current field " .. alCur .. ", streaming settled")
                or ("45 s cap, " .. pendS .. " level(s) still streaming")) or "no switch within 45 s") .. string.format(", %.1f s after the start)", now - alSwitch.at))
            local pw = io.open(WIN64 .. "\\plugins\\CoopProbe.cmd", "a")
            if pw then pw:write("wallsnear\n"); pw:close() end
            alSwitch, alSentAt = nil, 0
        end
        return
    end
    local target
    for _, p in ipairs(players) do
        local e = alPlayer[name(p)]
        if not e or not e.at or now - e.at > 6 or not e.own then return end
        if target == nil then target = e.own elseif target ~= e.own then return end
    end
    if target and target ~= alCur then
        alSwitch = { to = target, at = now }
        alCmd("fieldstream 1")
        log("airlock: every player is in " .. target .. " (current field " .. alCur .. ") -> zone streaming on until " .. target .. " is loaded")
    end
end
coopTravelAt, coopGs = -1000, nil
pcall(function() RegisterHook("/Script/Engine.PlayerController:ClientTravelInternal", function() coopTravelAt = os.clock() end) end)
-- true during and 20 s after a world change: cached object addresses (volumes, levels, components) belong to the old world
function coopWorldQuiet()
    local now = os.clock()
    local gs = appGS()
    local a = valid(gs) and try(function() return gs:GetAddress() end) or nil
    if a ~= coopGs then coopGs = a; coopTravelAt = math.max(coopTravelAt, now) end
    return a == nil or now - coopTravelAt < 20
end
fsvAt, fsvPending, fsvMap, fsvOn, fsvPawn, fsvPawnAt, fsvAskAt, fsvTurn, fsvWho, lsNear, fsvLvMap, fsvVolState, fsvLines, fsvNearAt =
    0, false, nil, false, nil, 0, 0, 0, "?", false, nil, {}, 0, 0
local function fsvWalls()
    local walls = {}
    for _, w in ipairs(FindAllOf("BP_BarrierWall_C") or {}) do
        if valid(w) and try(function() return w.ForMultiplay end) == true then
            local l = try(function() return w:K2_GetActorLocation() end)
            if l then walls[#walls + 1] = { n = name(w), l = l } end
        end
    end
    return walls
end
local function fsvNear(walls, p, r)
    local pl = valid(p) and try(function() return p:K2_GetActorLocation() end)
    if not pl then return nil end
    for _, w in ipairs(walls) do
        if (w.l.X - pl.X) ^ 2 + (w.l.Y - pl.Y) ^ 2 + (w.l.Z - pl.Z) ^ 2 < r * r then return w.n end
    end
    return nil
end
local function fsvLevels(v)
    if not fsvLvMap then
        fsvLvMap = {}
        for _, l in ipairs(FindAllOf("LevelStreamingKismet") or {}) do
            if valid(l) then
                local pkg = try(function() return l:GetWorldAssetPackageFName():ToString() end)
                if type(pkg) == "string" then fsvLvMap[pkg:match("[^/]+$") or pkg] = l end
            end
        end
    end
    local tot, loaded, shown, missing = 0, 0, 0, {}
    pcall(function() v.StreamingLevelNames:ForEach(function(_, e)
        local s = e:get():ToString()
        s = s:match("[^/]+$") or s
        tot = tot + 1
        local l = fsvLvMap[s]
        if try(function() return l:IsLevelLoaded() end) then loaded = loaded + 1 end
        if try(function() return l:IsLevelVisible() end) then shown = shown + 1
        elseif #missing < 6 then
            missing[#missing + 1] = s .. (valid(l) and string.format("(L%s V%s)", (try(function() return l.bShouldBeLoaded end) and "1" or "0"),
                (try(function() return l.bShouldBeVisible end) and "1" or "0")) or " (no streaming object)")
        end
    end) end)
    return string.format("%d levels, %d loaded, %d shown%s", tot, loaded, shown, #missing > 0 and (", not shown: " .. table.concat(missing, ", ")) or "")
end
local function fsvLog(s)
    fsvLines = fsvLines + 1
    if fsvLines <= 400 then log(s) end
end
function fogStreamTick()
    local now = os.clock()
    if now - fsvAt < 1 then return end
    fsvAt = now
    if coopWorldQuiet() then
        alAbort("world change")
        alMain, alPlayer = nil, {}
        spList, spRes, spSince, spLast = nil, nil, nil, -1
        if fsvOn or fsvMap or fsvPending then
            fsvOn, fsvPending, fsvMap, fsvLvMap, fsvVolState = false, false, nil, nil, {}
            log("fog streaming: world change -> paused, cached volumes dropped")
        end
        return
    end
    do
        local fm = FindFirstOf("AppFieldManager")
        local cf = valid(fm) and try(function() return fm:GetCurrentField(fm) end)
        local cfs = cf ~= nil and tostring(try(function() return cf:ToString() end) or cf) or "?"
        if cfs ~= fsvField then
            fsvField = cfs
            log("fog streaming: current field is now " .. cfs:sub(1, 60) .. " (field tracking " .. tostring(valid(fm) and try(function() return fm:IsFieldTrackingActive(fm) end)) .. ")")
        end
    end
    local pc = localPC()
    local mine = valid(pc) and try(function() return pc.Pawn end) or nil
    if not valid(mine) or not name(mine):find("BP_Player", 1, true) then return end
    local gs = appGS()
    local host = valid(gs) and try(function() return gs.Role end) == 3
    if not host and iniHas("airlock=1") and now - alCurAt >= 2 then
        alCurAt = now
        local before = alCur
        pcall(alUpdateCur)
        if alCur ~= before then
            log("airlock: our own loaded field is " .. tostring(alCur) .. " (host says " .. tostring(alHostField) .. "); our co-op walls follow it")
            wnPending = true
        end
    end
    if not host and now - fsvNearAt >= 2 then
        fsvNearAt = now
        local wn = fsvNear(fsvWalls(), mine, 15000)
        if (wn ~= nil) ~= lsNear then lsNear = wn ~= nil; log("fog: " .. (lsNear and ("near " .. wn .. " -> logging what the host tells us to load") or "away from the co-op walls")) end
    end
    if now < hbUntil + 10 or now < (fogQuietUntil or 0) or hbAskPending or hbInBase() or (host and pendingTp) or tpfOnAt then fsvPending = false; alAbort("teleport / Home Base / quiet time"); return end
    if host and iniHas("airlock=1") and now - alCurAt >= 2 then
        alCurAt = now
        pcall(alUpdateCur)
        if alCur and now - alSentAt > 10 then
            alSentAt = now
            for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(c) and not try(function() return c:IsLocalController() end) then pcall(function() c:ClientMessage("CoopField:" .. alCur, FName("None"), 0) end) end
            end
        end
    end
    local ma = try(function() return mine:GetAddress() end)
    if ma ~= fsvPawn then
        if fsvOn then log("fog streaming: our new character -> off until a player is near a co-op wall again") end
        alAbort("new character")
        alPlayer = {}
        fsvPawn, fsvPawnAt, fsvOn, fsvPending, fsvMap, fsvLvMap, fsvVolState = ma, now, false, false, nil, nil, {}
    end
    if now - fsvPawnAt < 10 then return end
    local players = { mine }
    if host then
        for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(c) and not try(function() return c:IsLocalController() end) then
                local g = try(function() return c.Pawn end)
                if valid(g) and name(g):find("BP_Player", 1, true) then players[#players + 1] = g end
            end
        end
    end
    if host and #players < 2 and not iniHas("fog_stream_solo=1") then
        if fsvOn then fsvOn, fsvPending, fsvMap, fsvLvMap = false, false, nil, nil; log("fog streaming: no guest any more -> off") end
        alAbort("no guest")
        return
    end
    if host and iniHas("airlock=1") then pcall(alDecide, players, now) end
    if fsvPending then
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.volsout", "r")
        local s = f and (f:read("*a") or "") or ""
        if f then f:close() end
        if not s:find("done", 1, true) then
            if now - fsvAskAt > 10 then fsvPending = false end
            return
        end
        fsvPending = false
        local cmd, zones = {}, {}
        for a in s:gmatch("(%x+)%s") do
            local v = fsvMap and fsvMap[a]
            if valid(v) and not name(v):find("Base", 1, true) then
                local n = name(v)
                zones[#zones + 1] = n
                local off = try(function() return v.bDisabled end) == true
                if off and host then
                    cmd[#cmd + 1] = "lsvon " .. a
                    fsvLog("fog streaming: " .. fsvWho .. " stands in " .. n .. " (switched off) -> switching it on")
                end
                local st = fsvLevels(v)
                local key = fsvWho .. ":" .. n
                if fsvVolState[key] ~= st then
                    if not fsvVolState["props:" .. n] then
                        fsvVolState["props:" .. n] = true
                        local props = lsvPropDump(v)
                        local keep = {}
                        for _, pr in ipairs(props) do if pr:find("^AppLevelStreamingVolume%.") then keep[#keep + 1] = pr end end
                        fsvLog("fog streaming: " .. n .. " properties: " .. table.concat(keep, " "))
                    end
                    fsvVolState[key] = st
                    fsvLog("fog streaming: " .. fsvWho .. " in " .. n .. (off and " (was off)" or "") .. ": " .. st)
                end
            end
        end
        if #cmd > 0 then
            local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
            if c then for _, l in ipairs(cmd) do c:write(l .. "\n") end; c:close() end
        end
        if host and iniHas("airlock=1") and fsvWhoKey then pcall(alNote, fsvWhoKey, zones, now) end
        return
    end
    if not fsvOn then
        local walls = fsvWalls()
        for _, p in ipairs(players) do
            local wn = fsvNear(walls, p, 12000)
            if wn then
                fsvOn, fsvLvMap = true, nil
                local cw = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
                if cw then cw:write("mpwatch\n"); cw:close() end
                local fm = FindFirstOf("AppFieldManager")
                local cf = valid(fm) and try(function() return fm:GetCurrentField(fm) end)
                local cfs = cf ~= nil and (try(function() return cf:ToString() end) or tostring(cf)) or "?"
                log("fog streaming: " .. name(p) .. " is near " .. wn .. " -> keeping the volumes under " .. (host and "every player" or "us") .. " on, with their levels logged; current field "
                    .. tostring(cfs):sub(1, 60) .. ", field tracking " .. tostring(valid(fm) and try(function() return fm:IsFieldTrackingActive(fm) end)))
                break
            end
        end
        if not fsvOn then return end
    end
    fsvTurn = fsvTurn % #players + 1
    local p = players[fsvTurn]
    local loc = valid(p) and try(function() return p:K2_GetActorLocation() end)
    if not loc then return end
    if not fsvMap then
        fsvMap = {}
        for _, v in ipairs(FindAllOf("AppLevelStreamingVolume") or {}) do
            local a = valid(v) and try(function() return v:GetAddress() end)
            if a then fsvMap[string.format("%X", a)] = v end
        end
    end
    os.remove(WIN64 .. "\\plugins\\CoopNative.volsout")
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.vols", "w")
    if not f then return end
    f:write(string.format("%.0f %.0f %.0f\n", loc.X, loc.Y, loc.Z))
    for a, v in pairs(fsvMap) do if valid(v) then f:write(a .. "\n") end end
    f:close()
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("vols\n"); c:close() end
    fsvPending, fsvAskAt, fsvWho, fsvWhoKey = true, now, name(p) .. (p == mine and "(us)" or ""), name(p)
end
-- guest: what the host's game tells us to load (only near a co-op wall; 300 lines at most)
lsLines = 0
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientUpdateLevelStreamingStatus", function(ctx, pkg, load, vis, block)
        -- (11-27 22:34) the host's game tells ours to load Home Base levels: before its characters are created, CoopNative's Home Base
        -- NPC solo setup window opens (the story's trip there never opened it; 21 of them stayed in setup and our character never started)
        if os.clock() - (hbNpcSent or -1000) > 60 and try(function() return load:get() end) == true then
            local pn0 = try(function() return pkg:get():ToString() end) or ""
            if pn0:find("Base01_Hideout", 1, true) then
                hbNpcSent = os.clock()
                vmCmd("hbnpc")
                log("hb: the host's game loads Home Base here (" .. pn0 .. ") -> its NPCs take the solo setup")
            end
        end
        if not lsNear or lsLines >= 300 then return end
        lsLines = lsLines + 1
        local pn = try(function() return pkg:get():ToString() end) or "?"
        log("fog: the host tells us " .. tostring(pn) .. " load " .. tostring(try(function() return load:get() end)) .. " show " .. tostring(try(function() return vis:get() end)))
    end)
end)
lsvAsk, lsvMap, lsvPendingAt, mwUntil, mwLast = false, nil, 0, 0, nil
function lsvPropDump(obj)
    local out = {}
    local cls = valid(obj) and try(function() return obj:GetClass() end)
    local guard = 0
    while valid(cls) and guard < 8 do
        guard = guard + 1
        local cn = name(cls)
        pcall(function()
            cls:ForEachProperty(function(p)
                local pn = try(function() return p:GetFName():ToString() end) or "?"
                local off = try(function() return p:GetOffset_Internal() end)
                local val = try(function() return obj[pn] end)
                if type(val) == "userdata" then
                    val = (valid(val) and name(val)) or (try(function() return "array of " .. val:GetArrayNum() end))
                        or (try(function() return val:ToString() end)) or "struct"
                end
                out[#out + 1] = string.format("%s.%s@0x%X=%s", cn, pn, off or -1, tostring(val))
            end)
        end)
        if cn == "Volume" or cn == "Actor" then break end
        cls = try(function() return cls:GetSuperStruct() end)
    end
    return out
end
function lsvInfo()
    local ws
    for _, cn in ipairs({ "AppWorldSettings", "WorldSettings" }) do
        local w = FindFirstOf(cn)
        if valid(w) then ws = w; break end
    end
    log("lsvinfo: world settings " .. (valid(ws) and name(ws) or "none") .. ", bUseClientSideLevelStreamingVolumes = " ..
        tostring(valid(ws) and try(function() return ws.bUseClientSideLevelStreamingVolumes end)) .. ", bEnableWorldComposition = " ..
        tostring(valid(ws) and try(function() return ws.bEnableWorldComposition end)))
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) then
            log("lsvinfo: " .. name(c) .. " local " .. tostring(try(function() return c:IsLocalController() end)) .. ", bIsUsingStreamingVolumes = " ..
                tostring(try(function() return c.bIsUsingStreamingVolumes end)))
        end
    end
    local vols = FindAllOf("AppLevelStreamingVolume") or {}
    local v1 = vols[1]
    local okA, all = pcall(function() return v1:IsAllForceDisabled(v1) end)
    local dis, tot = 0, 0
    for _, v in ipairs(vols) do
        if valid(v) then tot = tot + 1; if try(function() return v.bDisabled end) == true then dis = dis + 1 end end
    end
    log("lsvinfo: IsAllForceDisabled = " .. tostring(okA and all) .. (okA and "" or (" (ERROR " .. tostring(all):sub(1, 100) .. ")")) .. "; volumes " .. tot .. ", disabled " .. dis)
    if valid(v1) then
        local props = lsvPropDump(v1)
        for i = 1, #props, 6 do log("lsvinfo: props " .. table.concat(props, " ", i, math.min(#props, i + 5))) end
    end
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local loc = valid(pawn) and try(function() return pawn:K2_GetActorLocation() end)
    if not loc then log("lsvinfo: no character -> no volume check"); return end
    lsvMap = {}
    os.remove(WIN64 .. "\\plugins\\CoopNative.volsout")
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.vols", "w")
    if not f then return end
    f:write(string.format("%.0f %.0f %.0f\n", loc.X, loc.Y, loc.Z))
    for _, v in ipairs(vols) do
        local a = valid(v) and try(function() return v:GetAddress() end)
        if a then lsvMap[string.format("%X", a)] = v; f:write(string.format("%X\n", a)) end
    end
    f:close()
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("vols\n"); c:close() end
    lsvAsk, lsvPendingAt = true, os.clock()
end
function lsvTick()
    if lsvAsk then
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.volsout", "r")
        local s = f and (f:read("*a") or "") or ""
        if f then f:close() end
        if s:find("done", 1, true) then
            lsvAsk = false
            local parts = {}
            for a in s:gmatch("(%x+)%s") do
                local v = lsvMap and lsvMap[a]
                if valid(v) then
                    parts[#parts + 1] = name(v) .. " disabled=" .. tostring(try(function() return v.bDisabled end)) .. " wants=" .. tostring(try(function() return v:IsEitherLevelShouldBeLoaded() end))
                end
            end
            log("lsvinfo: volumes around us: " .. (#parts > 0 and table.concat(parts, " | ") or "none"))
        elseif os.clock() - lsvPendingAt > 10 then lsvAsk = false; log("lsvinfo: no answer from CoopNative vols") end
    end
    if os.clock() < mwUntil then
        local pc = localPC()
        local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
        local anim = valid(pawn) and try(function() return pawn.Mesh:GetAnimInstance() end)
        local m = valid(anim) and try(function() return anim:GetCurrentActiveMontage() end)
        local mn = valid(m) and (try(function() return m:GetFullName() end) or name(m)) or "none"
        if mn ~= mwLast then
            mwLast = mn
            log("montagewatch: active montage " .. mn .. (valid(pawn) and (" on " .. name(pawn)) or ""))
        end
    end
end
TP_MONTAGE = {
    start = "/Game/Characters/AnimationSets/TStdUnisex/Montages/AM_TStdUnisex_TCmn_TriggerAc_Checkpoint_Start.AM_TStdUnisex_TCmn_TriggerAc_Checkpoint_Start",
    finish = "/Game/Characters/AnimationSets/TStdUnisex/Montages/AM_TStdUnisex_TCmn_TriggerAc_Checkpoint_End.AM_TStdUnisex_TCmn_TriggerAc_Checkpoint_End",
}
tpaWatch = nil   -- host: {at, old = {pawn addresses}, due = {addr = time}}
function tpMontage(pawn, which, why)
    if not iniHas("tp_anim=1") or not valid(pawn) then return end
    local path = TP_MONTAGE[which]
    local m = StaticFindObject(path)
    if not valid(m) and LoadAsset then pcall(function() m = LoadAsset(path) end) end
    if not valid(m) then log("teleport animation: " .. which .. " is not loaded, skipped"); return end
    local ok, r = pcall(function() return pawn:PlayAnimMontage(m, 1.0, FName("None")) end)
    log(string.format("teleport animation: %s on %s (%s) -> %s %s", which, name(pawn), why, tostring(ok), tostring(r)))
end
function tpaHostTick()
    if not tpaWatch then return end
    local now = os.clock()
    if now - tpaWatch.at > 30 then tpaWatch = nil; return end
    for _, c in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
        if valid(c) and not try(function() return c:IsLocalController() end) then
            local g = try(function() return c.Pawn end)
            local a = valid(g) and name(g):find("BP_Player", 1, true) and try(function() return g:GetAddress() end)
            if a and not tpaWatch.old[a] then
                tpaWatch.due[a] = tpaWatch.due[a] or (now + 1.5)
                if tpaWatch.due[a] ~= true and now >= tpaWatch.due[a] then
                    tpaWatch.due[a] = true
                    tpMontage(g, "finish", "the guest arrived next to us")
                end
            end
        end
    end
end
-- Environment watch (11-10, walls_survey=1, read-only; research for the hot spring, the appearance editor and the portals, run alone): one line whenever any of this changes:
-- pawn, view target, field flags (hideout / hot spring), the character's Home Base info (FieldType, CameraType, ClothType, ...), anim flags (spa / editor), movement mode,
-- input ignore flags, the editor's character and UI state, whether a small poly scene plays.
ewLast, ewAt, ewLines = "", 0, 0
function envWatchTick()
    local now = os.clock()
    if now - ewAt < 1.5 then return end
    ewAt = now
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local p = {}
    p[#p + 1] = "pawn " .. (valid(pawn) and name(pawn) or "none")
    local cmr = valid(pc) and try(function() return pc.PlayerCameraManager end) or nil
    local vt = valid(cmr) and (try(function() return cmr.ViewTarget.Target end) or try(function() return cmr:GetViewTarget() end)) or nil
    p[#p + 1] = "view " .. (valid(vt) and name(vt) or "?")
    local fm = FindFirstOf("AppFieldManager")
    if valid(fm) then
        p[#p + 1] = string.format("hideout %s spa %s", tostring(try(function() return fm:IsInHideout(fm) end)), tostring(try(function() return fm:IsInHotSpring(fm) end)))
        local cf = try(function() return fm:GetCurrentField(fm) end)
        if cf ~= nil then
            local s = try(function() return cf:ToString() end) or tostring(cf)
            p[#p + 1] = "field " .. tostring(s):sub(1, 40)
        end
    end
    if valid(pawn) then
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local bi = nil
        if valid(helper) then
            -- the getter's struct comes back as a return value or through an out parameter: try both
            bi = try(function() return helper:GetRestrictedActionInBaseInfo(pawn) end)
            if bi == nil or try(function() return bi.FieldType end) == nil then
                local out = {}
                local okg = pcall(function() helper:GetRestrictedActionInBaseInfo(pawn, out) end)
                if okg and (out.FieldType ~= nil or (out.ReturnValue and out.ReturnValue.FieldType ~= nil)) then bi = out.ReturnValue or out else bi = nil end
            end
        end
        if bi ~= nil then
            local function g(k) return tostring(try(function() return bi[k] end)) end
            p[#p + 1] = string.format("base[field %s cam %s cloth %s move %s dash %s atk %s step %s weapon %s menu %s hud %s mask %s/%s avatar %s special %s]", g("FieldType"), g("CameraType"), g("ClothType"),
                g("LimitMoveType"), g("bCanDash"), g("bCanAttack"), g("bCanStep"), g("bWeaponVisibility"), g("bCanFieldMenu"), g("HeadUpDisplayType"), g("bToxicGuardMaskInnerVisibility"),
                g("bToxicGuardMaskOuterVisibility"), g("bNowAvatarCustomizing"), g("bSpecialGimmickActive"))
        else
            p[#p + 1] = "base ?"
        end
        local anim = try(function() return pawn.Mesh:GetAnimInstance() end)
        if valid(anim) then
            p[#p + 1] = string.format("anim %s spa %s editing %s", name(anim), tostring(try(function() return anim:IsSpaMode() end)), tostring(try(function() return anim:IsAvatarCustomizing() end)))
        end
        local cm = try(function() return pawn.CharacterMovement end)
        p[#p + 1] = "mode " .. tostring(valid(cm) and try(function() return cm.MovementMode end))
        local l = try(function() return pawn:K2_GetActorLocation() end)
        if l then p[#p + 1] = string.format("at %.0f,%.0f,%.0f", l.X, l.Y, l.Z) end
    end
    if valid(pc) then
        p[#p + 1] = string.format("ignore move %s look %s", tostring(try(function() return pc:IsMoveInputIgnored() end)), tostring(try(function() return pc:IsLookInputIgnored() end)))
    end
    local ac = FindFirstOf("BP_AvatarCustomizeCharacter_C")
    local au = FindFirstOf("BP_AvatarCustomizeUIComponent_C")
    p[#p + 1] = string.format("editor[char %s ui %s appearing %s finish %s]", valid(ac) and name(ac) or "-", valid(au) and "yes" or "-",
        tostring(valid(au) and try(function() return au.bAvatarAppearing end)), tostring(valid(au) and try(function() return au.bReserveFinish end)))
    local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
    p[#p + 1] = "smallpoly " .. tostring(valid(sm) and try(function() return sm:IsSmallPolyPlaying() end))
    -- the position changes all the time: compare without it
    local sig = table.concat(p, " | "):gsub("at %-?%d+,%-?%d+,%-?%d+", "")
    if sig ~= ewLast then
        ewLast = sig
        ewLines = ewLines + 1
        if ewLines <= 400 then log("env: " .. table.concat(p, " | ")) end
    end
end
-- Wall survey (11-09, walls_survey=1, read-only, both PCs). The co-op end-of-area fog: BP_BarrierWall (ForMultiplay, IsEnabled, InvisibleWall collision, MistWall = the fog,
-- LevelStreaming) next to BP_MistWall_*_Multi. FieldMeta_Full: every co-op field has MultiplayFlagName Reached_<St> and ProhibitHostingFlagName Boss_<St>. What we need to see:
-- which barrier walls exist in the loaded levels, which are on for the host and for the guest, where they are, and what changes when the players walk up to them.
-- Every 5 s (game thread, in the world only), logs on change; "walls" in CoopProbe.cmd lists everything again. 500 lines at most.
WSV = iniHas("walls_survey=1")
wsLast, wsAt, wsLines, wsForce, wsKnown = {}, -1000, 0, false, -1
local function wsLog(s)
    wsLines = wsLines + 1
    if wsLines <= 500 then log("walls: " .. s) end
end
function wallSurveyTick()
    if not WSV then return end
    local now = os.clock()
    if now < hbUntil + 10 then return end
    if not wsForce and now - wsAt < 5 then return end
    wsAt = now
    local force = wsForce
    wsForce = false
    local pc = localPC()
    local pawn = valid(pc) and try(function() return pc.Pawn end) or nil
    local pl = valid(pawn) and try(function() return pawn:K2_GetActorLocation() end) or nil
    local function dist(l)
        if not (pl and l) then return -1 end
        return math.floor(math.sqrt((l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 + (l.Z - pl.Z) ^ 2) / 100 + 0.5)
    end
    local function at(a)
        local l = valid(a) and try(function() return a:K2_GetActorLocation() end) or nil
        return l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?", l
    end
    local bws = FindAllOf("BP_BarrierWall_C") or {}
    local mws = FindAllOf("BP_MistWall_C") or {}
    local count = #bws * 1000 + #mws
    if count ~= wsKnown then
        wsKnown, force = count, true
        wsLog(string.format("%.0f barrier walls, %.0f mist walls in the loaded levels; we are at %s", #bws, #mws, pl and string.format("%.0f,%.0f,%.0f", pl.X, pl.Y, pl.Z) or "?"))
    end
    local seenMist = {}
    for _, w in ipairs(bws) do
        if valid(w) then
            local n = name(w)
            local mist = try(function() return w.MistWall end)
            local iw = try(function() return w.InvisibleWall end)
            local mn = valid(mist) and name(mist) or "-"
            if valid(mist) then seenMist[mn] = true end
            local col = valid(iw) and (try(function() return iw:GetCollisionEnabled() end) or try(function() return iw:GetActorEnableCollision() end)) or nil
            local lvls = try(function() return w.LevelStreaming:GetArrayNum() end)
            local sig = table.concat({ tostring(try(function() return w.IsEnabled end)), tostring(valid(mist) and try(function() return mist.bProcessEnable end)),
                tostring(col), tostring(valid(mist) and try(function() return mist.bHidden end)) }, "/")
            if force or wsLast[n] ~= sig then
                local first = wsLast[n] == nil
                wsLast[n] = sig
                local pos, l = at(w)
                wsLog(string.format("barrier %s%s: multi=%s enabled=%s dynamic=%s | mist %s on=%s hidden=%s | blocking collision=%s | %s level volume(s) | at %s (%.0fm)%s", n, first and " (new)" or "",
                    tostring(try(function() return w.ForMultiplay end)), tostring(try(function() return w.IsEnabled end)), tostring(try(function() return w.IsDynamic end)),
                    mn, tostring(valid(mist) and try(function() return mist.bProcessEnable end)), tostring(valid(mist) and try(function() return mist.bHidden end)),
                    tostring(col), tostring(lvls), pos, dist(l), first and "" or "  *** CHANGED ***"))
            end
        end
    end
    for _, m in ipairs(mws) do
        if valid(m) then
            local n = name(m)
            if not seenMist[n] then
                local on = try(function() return m.bProcessEnable end)
                local sig = tostring(on) .. "/" .. tostring(try(function() return m.bHidden end))
                if wsLast[n] ~= sig and (force or wsLast[n] ~= nil or on == true or n:find("Multi", 1, true)) then
                    local first = wsLast[n] == nil
                    wsLast[n] = sig
                    local pos, l = at(m)
                    wsLog(string.format("mist %s%s: on=%s hidden=%s initial=%s at %s (%.0fm)%s", n, first and " (new)" or "", tostring(on), tostring(try(function() return m.bHidden end)),
                        tostring(try(function() return m.bInitialEnable end)), pos, dist(l), first and "" or "  *** CHANGED ***"))
                elseif wsLast[n] == nil then
                    wsLast[n] = sig
                end
            end
        end
    end
    -- the warp portals (native WarpPortalBase, in the stages) and the portal points (DLC, FieldTriggers with a dialog, e.g. next to the Home Base Mistle)
    for _, cls in ipairs({ "WarpPortalBase", "BP_WarpPortalPointBase_C" }) do
        for _, w in ipairs(FindAllOf(cls) or {}) do
            if valid(w) then
                local n = name(w)
                local st = tostring(try(function() return w.WarpPortalState end))
                local fs = tostring(try(function() return w.State end))
                local hid = tostring(try(function() return w.bHidden end))
                local dest = try(function() return w.Destination:ToString() end)
                local hold = try(function() return w.HoldStateFlagName:ToString() end) or try(function() return w.VisibleFormula end)
                local sig = st .. "/" .. fs .. "/" .. hid
                if force or wsLast[n] ~= sig then
                    local first = wsLast[n] == nil
                    wsLast[n] = sig
                    local pos, l = at(w)
                    wsLog(string.format("portal %s%s (%s): warp state %s, trigger state %s, hidden %s, destination %s, flag %s | at %s (%.0fm)%s", n, first and " (new)" or "", name(w:GetClass()), st, fs, hid,
                        tostring(dest), tostring(hold), pos, dist(l), first and "" or "  *** CHANGED ***"))
                end
            end
        end
    end
end
local function inWorldNow()
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    return valid(p) and name(p):find("BP_Player_C", 1, true) ~= nil
end
-- 11-07: the controller holds the seat's camera while we sit, so "in the world" was false and the seat sync stopped a second after sitting down: the head stopped, the getting-up
-- signal never went out, in every round so far.
local function inSeatNow()
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    return valid(p) and name(p):find("BP_Sitting", 1, true) ~= nil
end
local function probeCommands()
    local world = inWorldNow()
    do
        local gsk = appGS()
        if valid(gsk) and try(function() return gsk.Role end) == 3 then
            local guests = {}
            for _, ck in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(ck) and not try(function() return ck:IsLocalController() end) then guests[#guests + 1] = ck end
            end
            if #guests > 0 and (os.clock() - (clockSentAt or -1000) > 30 or #guests ~= (clockGuests or 0)) then
                clockSentAt, clockGuests = os.clock(), #guests
                local st = stamp()
                for _, ck in ipairs(guests) do pcall(function() ck:ClientMessage("CoopClock:" .. st, FName("None"), 0) end) end
            end
        end
    end
    if lsvAsk or os.clock() < mwUntil then pcall(lsvTick) end
    if loadTest and os.clock() - loadTest.at > 6 then
        local fl = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if fl then fl:write(string.format("tpfade %X 0\n", loadTest.a)); fl:close() end
        log("loadtest: lift asked for")
        loadTest = nil
    end
    if WSV and not ewErr and iniHas("env_watch=1") then
        local oke, ee = pcall(envWatchTick)
        if not oke then ewErr = true; log("env watch ERROR " .. tostring(ee):sub(1, 160)) end
    end
    pcall(guestOutro)
    pcall(writeMyPawn)
    if world then pcall(guestMemorySpectate) end
    if world then pcall(npcCensusTick) end
    if world then pcall(visMirrorHost) end
    if world then pcall(visMirrorGuest) end
    if world then pcall(hbRescueTick) end
    if world or inSeatNow() then
        local okf, ef = pcall(flavorSyncTick)
        if not okf and not fsErr then fsErr = true; log("flavor sync ERROR " .. tostring(ef):sub(1, 160)) end
        if iniHas("level_watch=1") and not lvlErr then
            local okl, el = pcall(lvlWatchTick)
            if not okl then lvlErr = true; log("level watch ERROR " .. tostring(el):sub(1, 160)) end
        end
        if iniHas("fog_open=1") and not fogErr then
            local okg, eg = pcall(fogOpenTick)
            if not okg then fogErr = true; log("fog open ERROR " .. tostring(eg):sub(1, 160)) end
        end
        if iniHas("radar_guest=1") and not rgErr then
            local okr, er = pcall(radarGuestTick)
            if not okr then rgErr = true; log("radar ERROR " .. tostring(er):sub(1, 160)) end
        end
        if iniHas("comp_census=1") and not ccErr then
            local okc, ec = pcall(compCensusTick)
            if not okc then ccErr = true; log("census ERROR " .. tostring(ec):sub(1, 160)) end
        end
        if iniHas("fog_stream=1") and not fsvErr then
            local oks, es = pcall(fogStreamTick)
            if not oks then fsvErr = true; log("fog streaming ERROR " .. tostring(es):sub(1, 160)) end
        end
        if WSV and not wsErr then
            local okw, ew = pcall(wallSurveyTick)
            if not okw then wsErrN = (wsErrN or 0) + 1; log("wall survey ERROR " .. tostring(ew):sub(1, 160)); if wsErrN >= 5 then wsErr = true end end
        end
        if pnRecOn then
            local okp, ep = pcall(pnSendNew)
            if not okp and not pnErr then pnErr = true; log("piano send ERROR " .. tostring(ep):sub(1, 160)) end
        end
    end
    if world then
        local okr, er = pcall(recTick)
        if not okr and not recErr then recErr = true; log("rec ERROR " .. tostring(er):sub(1, 160)) end
    end
    if world then pcall(bossWallsOff) end
    pcall(autoTeleportToMark)
    if not world then pcall(titleVersion) else titleDone = false end
    if world then pcall(bloodCodeSyncHost) end
    if world then pcall(bloodCodeSyncGuest) end
    if world then pcall(idGuardTick) end
    if world then pcall(netRateTick) end
    pcall(unstuckTick, world)
    if world then pcall(unstuckMoveTick) end
    if world then pcall(placeTick) end
    if world then pcall(mzTick) end
    if world then pcall(skipHideGuestTick) end
    pcall(bossWatchTick)
    pcall(guestSaveTick)
    pcall(bossWallWatchTick)
    if world then pcall(mistleRefreshTick) end
    if world then pcall(chestSyncHost) end
    pcall(bossKillRevive)   -- not "world": a dead host may have no character
    pcall(bossForceTick)
    pcall(hbWatch)
    pcall(talkFnSend)
    pcall(bossDeadMark)
    if world then pcall(chestSyncGuest) end
    if world then pcall(sceneMgrSend) end
    pcall(guestMemoryControl)
    pcall(guestTeleportFade)
    if world then pcall(memoryFollow) end
    if world then pcall(memoryBaseLog) end
    if world then pcall(veilWatch) end
    if world then pcall(weaponShowTick) end
    local okr, er = pcall(sceneRelay)
    if not okr and not relayErr then relayErr = true; log("scene relay ERROR " .. tostring(er):sub(1, 160)) end
    guestLevelWatch()
    guestRestRequest()
    pcall(guestRestKeepFull)
    resyncAfterMenu()
    guestLevelUpRelay()
    if os.clock() <= disableUntil then disableGuestMenuEntries() elseif not disabledLogged and disableUntil > 0 then disabledLogged = true end
    guestRestHealCheck()
    probeQueue = probeQueue or {}
    -- (prototype 2026-11-25) the command file is a test channel: only with test_commands=1
    local fq = iniHas("test_commands=1") and io.open(PROBE_CMD, "r") or nil
    if fq then
        local text = fq:read("*a") or ""
        fq:close(); os.remove(PROBE_CMD)
        for line in text:gmatch("[^\r\n]+") do
            local l = line:match("^%s*(.-)%s*$")
            if l ~= "" then probeQueue[#probeQueue + 1] = l end
        end
    end
    pcall(tcDelayedChecks)
    if #probeQueue == 0 then return end
    local c = table.remove(probeQueue, 1)
    -- (12-31) a test command that moves characters is the jank watch's last change (its jumps and falls are the test's own)
    if jkEvent and (c == "tp" or c == "bringspawn" or c:find("^t_goto") or c:find("^t_putguest") or c:find("^t_walkin") or c:find("^t_ladder")) then
        jkEvent("the test command " .. c)
    end
    if c == "uidump" or c:find("^t_") then
        local okt, et = pcall(testCommand, c)
        if not okt then log("test: command ERROR " .. tostring(et):sub(1, 200)) end
        return
    end
    if c == "openmenu" then openCheckpointMenu(1)
    elseif c == "openmenu2" then openCheckpointMenu(2)
    elseif c == "closemenu" then
        local cp = FindFirstOf("BP_CheckpointUIComponent_C")
        local ok, r = pcall(function() return cp:Close(false, true) end)
        log("menu: Close -> " .. (ok and tostring(r) or ("ERROR " .. tostring(r):sub(1, 140))))
    elseif c == "levelme" then
        -- solo test of the level-up call path: the host levels itself up by one through CoopNative, without the menu
        local cp = FindFirstOf("BP_CheckpointUIComponent_C")
        local a = valid(cp) and try(function() return cp:GetAddress() end)
        local f = a and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if f then f:write(string.format("levelup %X 1 0\n", a)); f:close() end
        log("levelme: " .. (f and "sent" or "no checkpoint component"))
    elseif c == "memrespawn" or c == "memrespawn2" then
        -- Memory with a guest (session 10): the museum spawns the host's memory character but never starts it (its tick is not
        -- registered, no BeginPlay), so its appear never ends and the memory's loading fade stays. Give the host a fresh character
        -- at the same spot with RequestPlayerSpawn (the path the group respawn uses; its characters tick and appear normally).
        local gs = appGS()
        if not valid(gs) or try(function() return gs.Role end) ~= 3 then log("memrespawn: host only"); return end
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local pc = localPC()
        local old = valid(pc) and try(function() return pc.Pawn end) or nil
        if not valid(old) then log("memrespawn: no pawn on the host controller"); return end
        local loc = try(function() return old:K2_GetActorLocation() end)
        local rot = try(function() return old:K2_GetActorRotation() end)
        if not loc or not rot then log("memrespawn: no location"); return end
        local at = { X = loc.X, Y = loc.Y, Z = loc.Z + 20 }
        local r = { Pitch = 0, Yaw = rot.Yaw, Roll = 0 }
        -- memrespawn2: SkipAppear = true (no PlayerSpawner; the group respawn spawns the guest this way and those characters start)
        local skip = c == "memrespawn2"
        local ok, e = pcall(function() helper:RequestPlayerSpawn(old, pc, at, r, r, true, skip) end)
        log(c .. ": RequestPlayerSpawn(host controller, skipAppear " .. tostring(skip) .. ") at " .. string.format("%.0f %.0f %.0f", at.X, at.Y, at.Z) .. " -> " ..
            (ok and "called" or ("ERROR " .. tostring(e):sub(1, 140))) .. "; old pawn " .. name(old))
    elseif c:find("^fname") then
        -- resolve FName indexes for the native CGP trace: "fname 123 456 ..."
        local out = {}
        for n in c:gmatch("(%d+)") do out[#out + 1] = n .. "=" .. tostring(try(function() return FName(tonumber(n)):ToString() end)) end
        log("fname: " .. table.concat(out, " "))
    elseif c == "rec" then
        recEvent("mark")
    elseif c == "recforcehost" then
        -- solo: the game's own "force this layout" slot on the host, to the other layout of the same group
        for _, l in ipairs(FindAllOf("ScenarioProgressLoader") or {}) do
            if valid(l) and name(l):find("Base0", 1, true) then
                local cur = try(function() return l.ProgressName:ToString() end) or ""
                if cur:find("ScenarioLayout", 1, true) then
                    local nm = cur:sub(1, -2) .. (cur:sub(-1) == "2" and "1" or "2")
                    local okS, eS = pcall(function() l.ForcedProgressName = FName(nm) end)
                    local got = try(function() return l.ForcedProgressName:ToString() end)
                    local okR, eR = pcall(function() l:ReloadProgress() end)
                    log("rec force: " .. name(l) .. " was " .. cur .. ", forced " .. tostring(got) .. " set " .. (okS and "ok" or tostring(eS):sub(1, 100)) .. ", reload " .. (okR and "ok" or tostring(eR):sub(1, 100)))
                end
            end
        end
        recEvent("force")
    elseif c == "recforce" then
        local nm
        for _, l in ipairs(FindAllOf("ScenarioProgressLoader") or {}) do
            local pn = valid(l) and try(function() return l.ProgressName:ToString() end)
            if type(pn) == "string" and pn:find("Base0", 1, true) then nm = pn end
        end
        log("rec force: host layout " .. tostring(nm))
        if nm then
            for _, g in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(g) and not try(function() return g:IsLocalController() end) then pcall(function() g:ClientMessage("CoopRecForce:" .. nm, FName("None"), 0) end) end
            end
            recEvent("force")
        end
    elseif c == "tp" then
        phaseArm = os.clock()
        -- 2026-11-03 (owner): the test start position near the boss, test_mark=X,Y,Z in CoopNative.ini (host test copy)
        local okt, et = pcall(teleportToMark, "command")
        if not okt then log("tp ERROR " .. tostring(et):sub(1, 160)) end
    elseif c == "walls" then
        wsForce = true
        log("walls: full list asked for")
    elseif c:sub(1, 12) == "fieldstream " then
        local v = tonumber(c:sub(13)) or 0
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if f then f:write("fieldstream " .. (v > 0 and 1 or 0) .. "\n"); f:close() end
        local n = 0
        if v == 2 or v == 0 then
            for _, pc in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(pc) and not try(function() return pc:IsLocalController() end) then
                    if pcall(function() pc:ClientMessage("CoopFieldStream:" .. (v > 0 and 1 or 0), FName("None"), 0) end) then n = n + 1 end
                end
            end
        end
        log("fieldstream: " .. (v > 0 and "on" or "off") .. " here" .. (n > 0 and (", told " .. n .. " guest(s)") or ""))
    elseif c:sub(1, 6) == "guest " then
        local cmd = c:sub(7)
        local k = 0
        for _, cg in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            if valid(cg) and not try(function() return cg:IsLocalController() end) then
                if pcall(function() cg:ClientMessage("CoopCmd:" .. cmd, FName("None"), 0) end) then k = k + 1 end
            end
        end
        log("guest command '" .. cmd .. "' sent to " .. k .. " guest(s)")
    elseif c == "wallsnear" then
        local pcn = localPC()
        local me = valid(pcn) and try(function() return pcn.Pawn end) or nil
        local pl = valid(me) and try(function() return me:K2_GetActorLocation() end)
        if not pl then log("wallsnear: no character"); return end
        log(string.format("wallsnear: we are at %.0f %.0f %.0f, field %s", pl.X, pl.Y, pl.Z, tostring(alCur)))
        for _, cls in ipairs({ "BP_BarrierWall_C", "BP_MistWall_C", "BP_MistWall_St07_C" }) do
            for _, w in ipairs(FindAllOf(cls) or {}) do
                local wl = valid(w) and try(function() return w:K2_GetActorLocation() end)
                local d = wl and math.sqrt((pl.X - wl.X) ^ 2 + (pl.Y - wl.Y) ^ 2 + (pl.Z - wl.Z) ^ 2) / 100
                if d and d < 80 then
                    local s
                    if cls == "BP_BarrierWall_C" then
                        local mist = try(function() return w.MistWall end)
                        local iw = try(function() return w.InvisibleWall end)
                        s = string.format("multi %s enabled %s dynamic %s | mist %s on %s hidden %s | collision %s", tostring(try(function() return w.ForMultiplay end)),
                            tostring(try(function() return w.IsEnabled end)), tostring(try(function() return w.IsDynamic end)), valid(mist) and name(mist) or "-",
                            tostring(valid(mist) and try(function() return mist.bProcessEnable end)), tostring(valid(mist) and try(function() return mist.bHidden end)),
                            tostring(valid(iw) and try(function() return iw:GetCollisionEnabled() end)))
                    else
                        s = string.format("on %s hidden %s collision %s", tostring(try(function() return w.bProcessEnable end)), tostring(try(function() return w.bHidden end)),
                            tostring(try(function() return w:GetActorEnableCollision() end)))
                    end
                    log(string.format("wallsnear: %s %s (%.0f m): %s", cls, name(w), d, s))
                end
            end
        end
    elseif c:find("^flow ") then
        -- (11-29 15:45 study) start a story scene on THIS PC with the game's own call
        local path = c:match("^flow%s+(%S+)")
        local cls = path and path:match("%.([^%.]+)$")
        local clsObj = path and StaticFindObject(path)
        if path and not valid(clsObj) then local pkg = path:match("^(.-)%.[^%.]+$"); if pkg then pcall(function() LoadAsset(pkg) end) end; clsObj = StaticFindObject(path) end
        local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
        local pc = localPC()
        if cls then flowOursAt[cls] = os.clock() end
        local ok, r = false, nil
        if valid(clsObj) and valid(sm) and valid(pc) then ok, r = pcall(function() return sm:ExecuteFlowDiagram(pc, clsObj) end) end
        log("flow (command): " .. tostring(cls) .. " -> " .. (valid(clsObj) and (ok and tostring(r) or ("ERROR " .. tostring(r):sub(1, 100))) or "class not found"))
    elseif c:find("^scenready ") then
        local own = c:match("^scenready%s+(%d)")
        local ctx = try(function() return localPC().Pawn:GetAddress() end)
        local f = ctx and own and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if f then f:write(string.format("scenready %X %s\n", ctx, own)); f:close() end
        log("scenready (command): " .. tostring(own) .. " -> " .. tostring(f ~= nil))
    elseif c == "scenstate" then
        local st, kd = arrRead()
        local pc = localPC()
        local vt = valid(pc) and try(function() return name(pc:GetViewTarget()) end) or "?"
        local sm = StaticFindObject("/Script/Extensions.Default__ScenarioManager")
        local pw = valid(pc) and try(function() return pc.Pawn end) or nil
        log(string.format("scenstate: arrival %s kind %s | view %s | pawn %s | scenario playing %s | move input ignored %s", tostring(st), tostring(kd), tostring(vt),
            valid(pw) and name(pw) or "none", tostring(valid(pw) and try(function() return sm:IsScenarioPlaying(pw) end)),
            tostring(valid(pc) and try(function() return pc:IsMoveInputIgnored() end))))
    elseif c == "bringspawn" then
        phaseArm = os.clock()
        -- (11-27 test aid) bring each guest next to us with the game's own move (RequestPlayerSpawn, no appear effect): a host-side
        -- teleport ("bringto") does not reach his client (it kept its own position, the two fought: "invisible/visible twitching")
        local gsb = appGS()
        local our = try(function() return localPC().Pawn end)
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        if not valid(gsb) or try(function() return gsb.Role end) ~= 3 or not valid(our) then log("bringspawn: host with a character only")
        else
            local loc, yaw = our:K2_GetActorLocation(), try(function() return our:K2_GetActorRotation().Yaw end) or 0
            local k = 0
            for _, cb in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                if valid(cb) and not try(function() return cb:IsLocalController() end) then
                    k = k + 1
                    local yr = math.rad(yaw)
                    local at = { X = loc.X - math.sin(yr) * 120 * k, Y = loc.Y + math.cos(yr) * 120 * k, Z = loc.Z + 5 }
                    local r = { Pitch = 0, Yaw = yaw, Roll = 0 }
                    psSpawn(our, cb, at, r, false, true, "bringspawn")
                    log(string.format("bringspawn: %s -> %.0f %.0f %.0f queued", name(cb), at.X, at.Y, at.Z))
                end
            end
            if k == 0 then log("bringspawn: no guest") end
        end
    elseif c:sub(1, 8) == "bringto " then
        local x, y, z = c:match("^bringto%s+(%-?[%d.]+)[,%s]+(%-?[%d.]+)[,%s]+(%-?[%d.]+)")
        local gsb = appGS()
        if not x then log("bringto: give X Y Z")
        elseif not valid(gsb) or try(function() return gsb.Role end) ~= 3 then log("bringto: host only")
        else
            local k = 0
            for _, cb in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
                local g = valid(cb) and not try(function() return cb:IsLocalController() end) and try(function() return cb.Pawn end) or nil
                if valid(g) then
                    k = k + 1
                    local to = { X = tonumber(x) + 150 * (k - 1), Y = tonumber(y), Z = tonumber(z) + 30 }
                    local rot = try(function() return g:K2_GetActorRotation() end) or { Pitch = 0, Yaw = 0, Roll = 0 }
                    local ok, moved = pcall(function() return g:K2_TeleportTo(to, rot) end)
                    log(string.format("bringto: %s -> %.0f %.0f %.0f %s %s", name(g), to.X, to.Y, to.Z, tostring(ok), tostring(moved)))
                end
            end
            if k == 0 then log("bringto: no guest character") end
        end
    elseif c == "bring" then
        local gs = appGS()
        if not valid(gs) or try(function() return gs.Role end) ~= 3 then log("bring: host only"); return end
        local pcb = localPC()
        local me = valid(pcb) and try(function() return pcb.Pawn end) or nil
        local hp = valid(me) and try(function() return me:K2_GetActorLocation() end)
        local right = valid(me) and try(function() return me:GetActorRightVector() end)
        local rot = valid(me) and try(function() return me:K2_GetActorRotation() end)
        if not hp or not right then log("bring: no character"); return end
        local k = 0
        for _, cb in ipairs(FindAllOf("ActionPlayerController_C") or {}) do
            local g = valid(cb) and not try(function() return cb:IsLocalController() end) and try(function() return cb.Pawn end) or nil
            if valid(g) then
                k = k + 1
                local to = { X = hp.X + right.X * 150 * k, Y = hp.Y + right.Y * 150 * k, Z = hp.Z + 30 }
                local ok, moved = pcall(function() return g:K2_TeleportTo(to, rot or { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                log(string.format("bring: %s -> %.0f %.0f %.0f %s %s", name(g), to.X, to.Y, to.Z, tostring(ok), tostring(moved)))
            end
        end
        if k == 0 then log("bring: no guest") end
    elseif c == "lsvinfo" then
        local ok, e = pcall(lsvInfo)
        if not ok then log("lsvinfo ERROR " .. tostring(e):sub(1, 160)) end
    elseif c == "montagewatch" or c:sub(1, 9) == "funcinfo " then
        local paths = c == "montagewatch" and { "/Script/Engine.Character:PlayAnimMontage", "/Script/Engine.AnimInstance:Montage_Play" } or { c:sub(10) }
        for _, path in ipairs(paths) do
            local fn = StaticFindObject(path)
            if not valid(fn) then log("funcinfo: " .. path .. " not found")
            else
                local parts = {}
                pcall(function() fn:ForEachProperty(function(p)
                    parts[#parts + 1] = (try(function() return p:GetFName():ToString() end) or "?") .. ":" .. (try(function() return p:GetClass():GetFName():ToString() end) or "?")
                end) end)
                log("funcinfo: " .. path .. " -> " .. #parts .. " parameter(s): " .. table.concat(parts, ", "))
            end
        end
        if c == "montagewatch" then mwUntil, mwLast = os.clock() + 120, nil; log("montagewatch: on for 120 s") end
    elseif c == "loadtest" then
        -- 11-11: the join loading screen (usage 64) on our own screen for 6 s, then lifted: checks the lift before the guest gets it
        local pcl = localPC()
        local pl = valid(pcl) and try(function() return pcl.Pawn end) or nil
        local al = valid(pl) and try(function() return pl:GetAddress() end)
        local fl = al and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if fl then fl:write(string.format("tpfade %X 1 64\n", al)); fl:close(); loadTest = { a = al, at = os.clock() } end
        log("loadtest: loading screen " .. (fl and "asked for, lifted in 6 s" or "FAILED (no character)"))
    elseif c == "bosshp1" then
        local gs = appGS()
        if not valid(gs) or try(function() return gs.Role end) ~= 3 then log("bosshp1: host only"); return end
        local list, helper = bossesInFight()
        if #list == 0 then log("bosshp1: no boss fight running") end
        for _, x in ipairs(list) do
            local ok, e = pcall(function() helper:SetHealth(x, 1) end)
            log("bosshp1: " .. name(x) .. " -> 1 health " .. (ok and "ok" or ("ERROR " .. tostring(e):sub(1, 120))))
        end
    elseif c == "chests" or c == "chestgive" or c == "chestgivew" then
        -- R8 (2026-11-04): what chests really hold, and does UItemComponent:RPCClient_GainItem take it. chests = log only;
        -- chestgive / chestgivew = give up to 3 item / non-item articles to our own character (test save only).
        local mine = try(function() return localPC().Pawn end)
        local comp = valid(mine) and try(function() return mine.Item end) or nil
        local n, items, others = 0, {}, {}
        for _, ch in ipairs(FindAllOf("BP_ItemBox_C") or {}) do
            if valid(ch) then
                n = n + 1
                local parts = {}
                local ok, e = pcall(function()
                    ch.SpawnItemInfos:ForEach(function(_, x)
                        local r = x:get()
                        local art = try(function() return r.ItemArticle end)
                        local cls = valid(art) and try(function() return name(art:GetClass()) end) or "?"
                        local cnt = try(function() return r.ItemCount end) or 1
                        parts[#parts + 1] = string.format("%s[%s] x%s drop=%s weight=%s grind=%s sym=%s", valid(art) and name(art) or "?", tostring(cls), tostring(cnt),
                            tostring(try(function() return r.DropType end)), tostring(try(function() return r.Weight end)), tostring(try(function() return r.Grind end)),
                            tostring(try(function() return r.DropProgressSymbol:ToString() end)))
                        if valid(art) then
                            local list = tostring(cls):find("Item", 1, true) and items or others
                            list[#list + 1] = {art, cnt > 0 and cnt or 1, try(function() return r.DegenerationType end), try(function() return r.Grind end)}
                        end
                    end)
                end)
                log("chests: " .. name(ch) .. " state=" .. tostring(try(function() return ch.ChestState end)) .. " flag=" ..
                    tostring(try(function() return ch.HoldStateFlagName:ToString() end)) .. " | " .. (ok and table.concat(parts, " ; ") or ("unreadable " .. tostring(e):sub(1, 100))))
            end
        end
        log("chests: " .. n .. " chest(s), " .. #items .. " item article(s), " .. #others .. " other article(s), item component " .. tostring(valid(comp)))
        if c ~= "chests" and valid(comp) then
            local list = c == "chestgive" and items or others
            for i = 1, math.min(3, #list) do
                -- RPCClient_GainItem takes item articles only: a weapon article crashed the game (2026-11-04, 0x146302C4E)
                local art, cnt = list[i][1], list[i][2]
                local cls = tostring(try(function() return name(art:GetClass()) end))
                local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                local ok, e = pcall(function()
                    if cls:find("Weapon", 1, true) then helper:UpdateWeaponInventoryInfo(mine, art, cnt, list[i][3] or 0, list[i][4] or 0, false)
                    elseif cls:find("Jinkaku", 1, true) then helper:UpdateJinkakuInventoryInfo(mine, art, cnt, list[i][3] or 0, list[i][4] or 0, false)
                    else comp:RPCClient_GainItem(art, cnt) end
                end)
                log("chests: give " .. name(list[i][1]) .. " x" .. tostring(list[i][2]) .. " -> " .. (ok and "called" or ("ERROR " .. tostring(e):sub(1, 120))))
            end
        end
    elseif c == "deathvt" then
        -- fall presentation: the address of our DeathComponent, to read its vtable (Multicast_MigrationToDeath_Implementation = slot +0x430)
        local p = try(function() return localPC().Pawn end)
        local d = valid(p) and try(function() return p.Death end) or nil
        log(string.format("deathvt: pawn %X death %X", valid(p) and p:GetAddress() or 0, valid(d) and d:GetAddress() or 0))
    elseif c == "starters" then
        -- (11-30 study: which talk a main-story NPC offers follows the host's world; NPCs have several ScenarioStarters and one is
        -- elected) every conversation starter here: name, class, owner, elected, state, role, hidden, place; and every scenario actor
        local n = 0
        for _, st in ipairs(FindAllOf("ScenarioStarter") or {}) do
            if valid(st) and not name(st):find("Default__", 1, true) then
                n = n + 1
                local cls = try(function() return st:GetClass():GetFName():ToString() end) or "?"
                local own = try(function() return st:GetOwner() end)
                local par = try(function() return st:GetAttachParentActor() end)
                local l = try(function() return st:K2_GetActorLocation() end)
                log(string.format("starters: %s (%s) owner %s attach %s elected %s state %s role %s hidden %s at %s", name(st), cls,
                    valid(own) and name(own) or "-", valid(par) and name(par) or "-", tostring(try(function() return st.bElected end)),
                    tostring(try(function() return st.State end)), tostring(try(function() return st.Role end)),
                    tostring(try(function() return st.bHidden end)), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?"))
            end
        end
        local m = 0
        for _, sa in ipairs(FindAllOf("ScenarioActor") or {}) do
            if valid(sa) and not name(sa):find("Default__", 1, true) then
                local cls = try(function() return sa:GetClass():GetFName():ToString() end) or "?"
                if cls:find("_talk", 1, true) or cls:find("_menu", 1, true) then
                    m = m + 1
                    local own = try(function() return sa:GetOwner() end)
                    log(string.format("starters: scenario %s (%s) owner %s role %s hidden %s", name(sa), cls, valid(own) and name(own) or "-",
                        tostring(try(function() return sa.Role end)), tostring(try(function() return sa.bHidden end))))
                end
            end
        end
        log("starters: " .. n .. " starter(s), " .. m .. " talk/menu scenario actor(s)")
    elseif c == "baseinfo" then
        -- Home Base mode research (item 1): the game's "restricted action in base" info (weapon visibility, attack, dash, menu, ...)
        -- per player, plus the field manager's IsInHideout and each player's anim instance bIsBaseMode
        local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
        local fields = {"FieldType", "HeadUpDisplayType", "LimitMoveType", "bCanDash", "bCanAttack", "bWeaponVisibility", "bCanStep",
            "UseItemType", "bCanFieldMenu", "CameraType", "ClothType", "bToxicGuardMaskInnerVisibility", "bToxicGuardMaskOuterVisibility",
            "bJinkakuVisibility", "CameraLightIntensity", "bNowAvatarCustomizing", "bSpecialGimmickActive"}
        for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
            if valid(p) then
                local out = {}
                local ok, e = pcall(function() helper:GetRestrictedActionInBaseInfo(p, out) end)
                local info = out.OutInfo or out
                local parts = {}
                for _, k in ipairs(fields) do
                    local v = try(function() return info[k] end)
                    if v ~= nil then parts[#parts + 1] = k .. "=" .. tostring(v) end
                end
                local anim = try(function() return p.Mesh:GetAnimInstance() end)
                local bm = valid(anim) and try(function() return anim.bIsBaseMode end)
                log("baseinfo: " .. name(p) .. (ok and "" or (" ERROR " .. tostring(e):sub(1, 100))) .. " bIsBaseMode=" .. tostring(bm)
                    .. " " .. table.concat(parts, " "))
            end
        end
        local fm = FindFirstOf("AppFieldManager")
        if valid(fm) then
            local out = {}
            local ok, r = pcall(function() return fm:IsInHideout(fm) end)
            log("baseinfo: IsInHideout -> " .. tostring(ok) .. " " .. tostring(r) .. " " .. tostring(out.ReturnValue))
        end
    elseif c == "lvlinfo" then
        -- level-up check values of every player's HumanContextComponent (CoopNative logs level, max, cost, haze)
        local addrs = {}
        for _, comp in ipairs(FindAllOf("HumanContextComponent") or {}) do
            local o = valid(comp) and try(function() return comp:GetOwner() end)
            if valid(o) and name(o):find("BP_Player_C", 1, true) then
                local a = try(function() return comp:GetAddress() end)
                if a then addrs[#addrs + 1] = string.format("%X", a); log("lvlinfo: " .. name(o) .. " component 0x" .. addrs[#addrs]) end
            end
        end
        local f = #addrs > 0 and io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
        if f then f:write("lvlinfo " .. table.concat(addrs, " ") .. "\n"); f:close() end
    elseif c == "guesthaze" then
        -- haze test (session 8): give the guest's character copy in our world 100000 haze, to see whether the host-side level-up
        -- for him was refused for lack of haze (his haze is spent only on his PC)
        local pc = localPC()
        local mine = valid(pc) and try(function() return pc.Pawn end) or nil
        local n = 0
        for _, comp in ipairs(FindAllOf("HumanContextComponent") or {}) do
            local o = valid(comp) and try(function() return comp:GetOwner() end)
            if valid(o) and name(o) ~= name(mine) and name(o):find("BP_Player_C", 1, true) then
                if pcall(function() comp:Server_AddExp(100000) end) then n = n + 1 end
            end
        end
        log("guesthaze: +100000 haze on " .. n .. " guest character(s)")
    elseif c == "pieces" then
        -- list the widgets inside the open Mistle menu (to find the partner-switch entry)
        local n = 0
        for _, w in ipairs(FindAllOf("UserWidget") or {}) do
            local full = valid(w) and try(function() return w:GetFullName() end) or ""
            if full:find("WDT_CheckpointMenu_C", 1, true) and not full:find("^WidgetBlueprintGeneratedClass") then
                n = n + 1
                log("menu piece: " .. full:sub(1, 200) .. " enabled=" .. tostring(try(function() return w:GetIsEnabled() end)) ..
                    " vis=" .. tostring(try(function() return w:GetVisibility() end)))
            end
        end
        log("menu pieces listed: " .. n)
    elseif c ~= "" then log("probe command unknown: " .. c) end
end

local last = ""
-- World-change guard (2026-10-30, item 5): polling session functions while a map travel tears the old world down crashed the game
-- (18:55, the owner joining the other player's world: null read inside IsSendRescueSignal from a Lua poll). Session polls pause from a
-- ClientTravel until the new world's game state has existed for 5 s (or 30 s at most), and for 5 s after any game state change.
local wgTravelAt, wgGs, wgGsAt = -1000, nil, -1000
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientTravelInternal", function() wgTravelAt = os.clock() end)
end)
local function worldSettled()
    local gs = appGS()
    local ok, a = pcall(function() return gs:IsValid() and gs:GetAddress() end)
    a = ok and a or nil
    if a ~= wgGs then
        wgGs, wgGsAt = a, os.clock()
        if wgTravelAt > 0 and os.clock() - wgTravelAt < 30 then wgTravelAt = -1000 end
    end
    if not a then return false end
    if os.clock() - wgTravelAt < 30 then return false end
    return os.clock() - wgGsAt > 5
end

-- 2026-11-04: with these mods polling during the load the first engine tick came after 80 s, without them after 22 s. Nothing here
-- is needed before the first tick, so the loops wait for CoopNative's signal (or 120 s, should CoopNative be missing).
local coopReadyFile = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]ue4ss[/\\]Mods[/\\]") or ".") .. "\\plugins\\CoopNative.ticked"
local coopReadyStart, coopReady = os.time(), false
local function coopEngineReady()
    if coopReady then return true end
    local f = io.open(coopReadyFile, "r")
    if f then f:close(); coopReady = true elseif os.time() - coopReadyStart > 120 then coopReady = true end
    return coopReady
end
-- (11-29 20:55) UE4SS v3.0.1-1181 runs a LoopAsync callback on its own thread WITHOUT its Lua lock (LuaMod::process_delayed_actions:
-- the lock only guards the queue, then async_lua()->call_function), in a lua_newthread of the same Lua state the game-thread hooks use
-- (lua_unreal_script_function_hook_pre takes no lock either): two OS threads in one Lua state, same heap and GC. Guest crashes with the
-- matching UE4SS.pdb: 20:06 +0xC77370 getgeneric <- luaH_next <- luaL_traceback on a table node holding our string "grDone"; 20:41
-- +0xC692ED lua_getiuservalue <- FString:ToString in our ClientMessage hook; the 11-07 piano crash came with a 50 ms LoopAsync too.
-- lua_game_thread_loop=1 (CoopNative.ini): the loop runs on the game thread only (LoopInGameThreadWithDelay, re-armed by UE4SS);
-- no Lua runs on the async thread at all. Without it: the old LoopAsync + ExecuteInGameThread.
function coopLoopGT(ms, body)
    local f = io.open(WIN64 .. "\\plugins\\CoopNative.ini", "r")
    local s = f and f:read("*a") or ""
    if f then f:close() end
    if s:find("lua_game_thread_loop=1", 1, true) and LoopInGameThreadWithDelay then
        local errs = 0
        LoopInGameThreadWithDelay(ms, function()
            if not coopEngineReady() then return end
            local ok, e = pcall(body)
            if not ok then errs = errs + 1; if errs <= 5 then print("[coop loop] error: " .. tostring(e):sub(1, 200) .. "\n") end end
        end)
        print("[coop loop] " .. ms .. " ms loop on the game thread (lua_game_thread_loop=1)\n")
        return true
    end
    LoopAsync(ms, function()
        if not coopEngineReady() then return false end
        ExecuteInGameThread(body)
        return false
    end)
    return false
end
-- (12-26) the boss wall nearest to l (its block profile) and who is inside the arena's AreaActivate volume, for t_walkin's log
function tcWallInfo(l, act)
    local best, bd
    for _, w in ipairs(FindAllOf("BossWallBase") or {}) do
        local wl = valid(w) and try(function() return w:K2_GetActorLocation() end)
        if wl then local d = tcDist(l, wl); if not bd or d < bd then best, bd = w, d end end
    end
    local s = "no boss wall within 15 m"
    if best and bd < 1500 then
        local block = try(function() return best.BlockWall end)
        local bc = valid(block) and try(function() return block.BrushComponent end) or nil
        s = string.format("%.0f m from %s (block profile %s)", bd / 100, name(best),
            tostring(valid(bc) and try(function() return bc:GetCollisionProfileName():ToString() end) or "?"))
    end
    local ins = {}
    for _, o in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(o) and valid(act) and try(function() return act:IsOverlappingActor(o) end) then ins[#ins + 1] = name(o) end
    end
    return s .. ", inside the arena: " .. (#ins > 0 and table.concat(ins, " ") or "nobody")
end
function tcWalkTick()
    local w = tcWalk
    local now = os.clock()
    -- our character now: a story scene can swap it (the host's at the first-area arena: e01700 parks the old one at the world origin
    -- and gives him a new one), so it is read every tick
    local pc = localPC()
    local p = valid(pc) and try(function() return pc.Pawn end) or nil
    local l = valid(p) and try(function() return p:K2_GetActorLocation() end) or nil
    if l and math.abs(l.X) + math.abs(l.Y) < 100 then l = nil end
    local act = valid(w.area) and try(function() return w.area.AreaActivate end) or nil
    local why
    if l and name(p) ~= w.pn then
        if w.inAt then why = "inside the arena, then a story scene took over"
        else log(string.format("test: walkin: our character is now %s (was %s), walking on", name(p), w.pn)); w.pn, w.last, w.stuck = name(p), l, 0 end
    end
    if not l then
        if w.inAt then why = "inside the arena, then a story scene took over" end
        w.chk = now
    elseif not why then
        local dx, dy = w.al.X - l.X, w.al.Y - l.Y
        local d = math.sqrt(dx * dx + dy * dy)
        local inside = valid(act) and try(function() return act:IsOverlappingActor(p) end) or false
        if inside then w.inAt = w.inAt or now else w.inAt = nil end
        if d < 400 then why = "at the arena"
        elseif w.inAt and now - w.inAt >= 1.5 then why = "inside the arena"
        else pcall(function() p:AddMovementInput({ X = dx / d, Y = dy / d, Z = 0 }, 1.0, false) end) end
        if now - w.chk >= 1 then
            local moved = tcDist(l, w.last)
            if moved < 30 then w.stuck = w.stuck + 1
            else
                if w.blockedAt then
                    log(string.format("test: walkin: moving again after %.1f s blocked (%.1f m in the last second), %s", now - w.blockedAt, moved / 100, tcWallInfo(l, act)))
                    w.blockedAt = nil
                end
                w.stuck = 0
            end
            w.chk, w.last = now, l
            if w.stuck == 3 and not w.blockedAt then
                w.blockedAt = now - 3
                log(string.format("test: walkin: blocked at %.0f,%.0f,%.0f, %s -> walking on", l.X, l.Y, l.Z, tcWallInfo(l, act)))
            end
        end
    end
    if why or now - w.t0 > w.secs then
        tcWalk = nil
        local gs = appGS()
        log(string.format("test: walkin: done after %.1f s (%s), %s, %.0f m from %s, %s, boss area state %s", now - w.t0,
            why or (w.blockedAt and "time up, blocked" or "time up"), l and string.format("at %.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "no character",
            l and tcDist(l, w.al) / 100 or -1, w.an, l and tcWallInfo(l, act) or "-", tostring(valid(gs) and try(function() return gs.BossAreaState end))))
    end
end
coopLoopGT(50, function() if tcWalk then tcWalkTick() end end)

-- ---- Jank watch and marks (12-31, owner: "go ahead with the jank measuring and the mark key") ----
-- jank_watch=1 (test copies; log only, nothing on the screen). Every 50 ms on the game thread, every player character this PC shows:
-- its spot, movement mode, hidden state and the floor under it (CharacterMovement:K2_FindFloor). It logs "jank:" lines:
--   hover  a visible character in the air (no walkable floor within 50 cm) that does not fall (vertical speed under 150 cm/s) for
--          0.25 s or more: the floating the owner reported (Home Base, the memory's camera tilt)
--   fall   a visible character falling for 0.25 s or more within 5 s after a change (a new character, loading, a scene, a memory, a
--          big move of ours): the "lands for a second" kind. Falls in normal play are not logged
--   pop    a visible character moved more than 3 m in one step (50 ms) while our screen showed a picture
--   flash  a story character, a boss's pre-fight model or a boss wall's fog shown for less than 3 s, then hidden again
-- Each line names the last change on this PC and how long before it was (a test command that moves characters counts as one). Left
-- out: ladders, swimming, flying (movement modes 4-6), characters a scene poses (mode None while a scene has our camera) and jumps
-- farther than 50 m from our camera or in the moment of a camera cut, flashes that came and went while our screen was black. A long stay in the air is logged at 3 s ("so far") and when it ends ("in all"). The picture itself comes from CoopNative's screen watch (screen_watch=1: "screen:" lines in CoopNative.log, black / cut / fade /
-- bright; its current black-or-picture state in CoopNative.screen). The test command t_jank logs the counts (t_jank reset: from now).
-- Marks: mark_key in CoopNative.ini (F9 in the test copies; CoopNative writes CoopNative.mark on the press) or the test command
-- t_mark. Logged as "MARK <tag>" with every character's state; plugins\mark-<tag>.txt gets the last 20 s of readings and the last jank
-- lines, plugins\mark-<tag>-screen.txt CoopNative's screen samples. The other PCs of the session do the same with the same tag (a
-- guest's mark goes to the host as kind 35, the host sends CoopMark:<tag> to every guest). The pressing PC shows "Mark <n>" for 2 s.
JK_RING = 400
jkChars, jkList, jkListAt, jkHostAddr, jkRing, jkRingN, jkLines = {}, {}, -10, nil, {}, 0, {}
jkCtx, jkCtxAt, jkOurAddr, jkLoading, jkCam, jkMem, jkSeq, jkSlowAt = "the start", os.clock(), nil, nil, nil, nil, nil, -10
jkWatch, jkWatchAt, jkScreen, jkScreenAt, jkFloorErr, jkFlip, jkOn, jkIniAt, jkCamLoc = {}, -10, nil, -10, nil, false, false, -10, nil
jkCount, jkCountFrom, jkMarkN, jkMarksDone, jkMarkWant, jkMarkFileAt, jkCamCutAt = {}, os.clock(), 0, {}, {}, -10, -10
os.remove(WIN64 .. "\\plugins\\CoopNative.mark")
function jkEvent(what) jkCtx, jkCtxAt = what, os.clock() end
function jkSince(at, what) return string.format("%s +%.1f s", what or jkCtx, os.clock() - (at or jkCtxAt)) end
function jkLine(kind, text, ctx)
    jkCount[kind] = (jkCount[kind] or 0) + 1
    local s = "jank: " .. kind .. " " .. text .. ", after " .. (ctx or jkSince())
    log(s)
    jkLines[#jkLines + 1] = stamp() .. " " .. s
    if #jkLines > 40 then table.remove(jkLines, 1) end
end
function jkPicture() return jkScreen ~= 0 and coopLoading ~= true end
function jkWho(a)
    if a == jkOurAddr then return "our" end
    if jkHostAddr then return a == jkHostAddr and "the host's" or "another guest's" end
    return grRoleNow() == 3 and "a guest's" or "another player's"
end
function jkShownChara(x) return try(function() return x.bHidden end) == false and try(function() return x.bProgressVisibility end) ~= false end
function jkShownModel(x)
    local mc = try(function() return x.SkeletalMeshComponent end)
    return try(function() return x.bHidden end) == false and valid(mc) and try(function() return mc:IsVisible() end) == true
end
function jkShownFog(x)
    local m = try(function() return x.MistWall end)
    return try(function() return x.bHidden end) == false and valid(m) and try(function() return m:IsVisible() end) == true
end
function jkRefresh(now)
    jkListAt = now
    local list, seen = {}, {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and not name(p):find("Default__", 1, true) then
            local a = try(function() return p:GetAddress() end)
            if a then list[#list + 1] = p; seen[a] = true end
        end
    end
    for a in pairs(jkChars) do if not seen[a] then jkChars[a] = nil end end
    jkList = list
    if grRoleNow() == 1 then
        local h = hostCharacter()
        jkHostAddr = valid(h) and try(function() return h:GetAddress() end) or nil
    else jkHostAddr = nil end
end
function jkWatchRefresh(now)
    jkWatchAt = now
    local new = {}
    local function add(o, kind, get)
        local a = valid(o) and try(function() return o:GetAddress() end)
        if a then local w = jkWatch[a] or { n = name(o), kind = kind, get = get }; w.o = o; new[a] = w end
    end
    for _, q in ipairs(FindAllOf("ScenarioCharacter") or {}) do
        if valid(q) and not name(q):find("Default__", 1, true) then add(q, "story character", jkShownChara) end
    end
    for _, b in ipairs(FindAllOf("BossAreaBase") or {}) do
        if valid(b) and not name(b):find("Default__", 1, true) then
            pcall(function() b.PreStartSKActorList:ForEach(function(_, e) local sk = e:get(); if valid(sk) then add(sk, "boss model", jkShownModel) end end) end)
        end
    end
    for _, w in ipairs(FindAllOf("BossWallBase") or {}) do
        if valid(w) and not name(w):find("Default__", 1, true) then add(w, "boss wall fog", jkShownFog) end
    end
    jkWatch = new
end
function jkWatchTick(now)
    for _, w in pairs(jkWatch) do
        local shown = valid(w.o) and w.get(w.o) == true
        if w.shown == nil then w.shown, w.since, w.pic = shown, now, jkPicture()
        elseif shown ~= w.shown then
            if not shown and now - w.since < 3 and (w.pic or jkPicture()) then
                jkLine("flash", string.format("%s %s shown %.2f s, then %s%s", w.kind, w.n, now - w.since, valid(w.o) and "hidden" or "gone",
                    w.pic and "" or " (our screen was black when it came, a picture when it went)"), jkSince(w.ctxAt, w.ctx))
            end
            w.shown, w.since, w.pic, w.ctx, w.ctxAt = shown, now, jkPicture(), jkCtx, jkCtxAt
        end
    end
end
function jkAirEnd(a, c, now, still)
    local e = c.air
    if not still then c.air = nil end
    if not e or now - e.t0 < 0.25 then return end
    local kind = e.fall and "fall" or "hover"
    if kind == "fall" and e.t0 - e.ctxAt > 5 then return end
    if still then e.early = true end
    jkLine(kind, string.format("%s %s %.2f s in the air%s, z %.0f..%.0f, %.1f m down, floor %s, mode %s", jkWho(a), c.n, now - e.t0,
        still and " so far" or (e.early and " in all" or ""), e.zmin, e.zmax, (e.z0 - (c.z or e.z0)) / 100,
        e.fd and string.format("%.0f cm below", e.fd) or "not within reach", tostring(e.mode)), jkSince(e.ctxAt, e.ctx))
end
function jkCharTick(now)
    for _, p in ipairs(jkList) do
        local a = valid(p) and try(function() return p:GetAddress() end)
        local l = a and try(function() return p:K2_GetActorLocation() end)
        if l then
            local c = jkChars[a]
            if not c then c = { n = name(p) }; jkChars[a] = c end
            local vis = try(function() return p.bHidden end) == false
            local cm = try(function() return p.CharacterMovement end)
            local mode = valid(cm) and try(function() return cm.MovementMode end) or -1
            local fd, walk = nil, false
            if valid(cm) and not jkFloorErr then
                local res = {}
                local ok, er = pcall(function() cm:K2_FindFloor(l, res) end)
                if not ok or res.bBlockingHit == nil then
                    jkFloorErr = ok and "no result fields" or tostring(er):sub(1, 80)
                    log("jank watch: floor check unavailable (" .. jkFloorErr .. "): in the air = movement mode Falling only")
                elseif res.bBlockingHit == true then fd, walk = res.FloorDist, res.bWalkableFloor == true end
            end
            local dt = c.t and math.max(now - c.t, 0.001) or nil
            local vz = dt and (l.Z - c.z) / dt or 0
            local moved = dt and math.sqrt((l.X - c.x) ^ 2 + (l.Y - c.y) ^ 2 + (l.Z - c.z) ^ 2) or 0
            -- a character a scene poses (movement mode None while a scene has our camera) is left to the scene
            local posed = mode == 0 and jkCam == false
            if dt and dt < 0.2 and moved > 300 then
                local near = jkCamLoc and math.min((l.X - jkCamLoc.X) ^ 2 + (l.Y - jkCamLoc.Y) ^ 2 + (l.Z - jkCamLoc.Z) ^ 2,
                    (c.x - jkCamLoc.X) ^ 2 + (c.y - jkCamLoc.Y) ^ 2 + (c.z - jkCamLoc.Z) ^ 2) < 5000 * 5000
                if vis and c.vis and jkPicture() and not posed and near ~= false and now - jkCamCutAt > 0.3 then
                    jkLine("pop", string.format("%s %s moved %.1f m in %.2f s while shown (mode %s)", jkWho(a), c.n, moved / 100, dt, tostring(mode)))
                end
                if a == jkOurAddr then jkEvent(string.format("our character moved %.0f m", moved / 100)) end
            end
            local exempt = mode == 4 or mode == 5 or mode == 6 or posed
            local inAir
            if jkFloorErr then inAir = mode == 3 else inAir = not (walk and type(fd) == "number" and fd < 50) end
            if vis and inAir and not exempt then
                local e = c.air
                if not e then e = { t0 = now, z0 = l.Z, zmin = l.Z, zmax = l.Z, mode = mode, fd = fd, ctx = jkCtx, ctxAt = jkCtxAt }; c.air = e end
                if l.Z < e.zmin then e.zmin = l.Z end
                if l.Z > e.zmax then e.zmax = l.Z end
                if vz < -150 then e.fall = true end
                c.z = l.Z
                if now - e.t0 >= 3 and not e.early then jkAirEnd(a, c, now, true) end
            elseif c.air then c.z = l.Z; jkAirEnd(a, c, now) end
            c.x, c.y, c.z, c.t, c.vis, c.mode, c.fd = l.X, l.Y, l.Z, now, vis, mode, fd
        end
    end
end
function jkCtxTick(now)
    local pc = localPC()
    local me = valid(pc) and try(function() return pc.Pawn end) or nil
    local ma = valid(me) and try(function() return me:GetAddress() end) or nil
    if ma ~= jkOurAddr then
        if ma then jkEvent("our new character " .. name(me)) end
        jkOurAddr = ma
    end
    local ld = coopLoading == true
    if ld ~= jkLoading then if jkLoading ~= nil then jkEvent(ld and "loading started" or "loading ended") end; jkLoading = ld end
    local vt = valid(pc) and try(function() return pc:GetViewTarget() end) or nil
    local cam = ma ~= nil and valid(vt) and try(function() return vt:GetAddress() end) == ma
    local pcm = valid(pc) and try(function() return pc.PlayerCameraManager end) or nil
    local cl = valid(pcm) and try(function() return pcm:GetCameraLocation() end) or nil
    -- a camera cut (the camera 5 m+ away in one step, or the camera given to a scene or back): characters placed in that moment are
    -- not seen moving
    if cam ~= jkCam or (cl and jkCamLoc and (cl.X - jkCamLoc.X) ^ 2 + (cl.Y - jkCamLoc.Y) ^ 2 + (cl.Z - jkCamLoc.Z) ^ 2 > 500 * 500) then jkCamCutAt = now end
    jkCamLoc = cl
    if cam ~= jkCam then if jkCam ~= nil then jkEvent(cam and "our camera back on our character" or "a scene took our camera") end; jkCam = cam end
    if now - jkSlowAt >= 0.5 then
        jkSlowAt = now
        local mem = valid(FindFirstOf("MuseumUtilityActor"))
        if mem ~= jkMem then if jkMem ~= nil then jkEvent(mem and "a memory started" or "the memory ended") end; jkMem = mem end
        local seq = unstuckSeqPlaying()
        if seq ~= jkSeq then if jkSeq ~= nil then jkEvent(seq and "a scene started" or "a scene ended") end; jkSeq = seq end
    end
    if now - jkScreenAt >= 0.25 then
        jkScreenAt = now
        local f = io.open(WIN64 .. "\\plugins\\CoopNative.screen", "r")
        if f then jkScreen = tonumber(f:read("l") or ""); f:close() else jkScreen = nil end
    end
end
function jkRingAdd(now)
    local parts = {}
    for _, c in pairs(jkChars) do
        if c.t == now then
            parts[#parts + 1] = string.format("%s %.0f,%.0f,%.0f m%s %s f%s", c.n, c.x, c.y, c.z, tostring(c.mode), c.vis and "shown" or "hidden",
                c.fd and string.format("%.0f", c.fd) or "-")
        end
    end
    jkRingN = jkRingN + 1
    jkRing[(jkRingN - 1) % JK_RING + 1] = stamp() .. " screen " .. tostring(jkScreen) .. (coopLoading and " loading" or "") .. " | " ..
        table.concat(parts, " | ") .. " | after " .. jkSince()
end
function jkMark(tag, from)
    local role = grRoleNow()
    -- a mark without a tag starts here (our key or t_mark): a guest sends it to the host; one with a tag came from another PC
    local ours = tag == nil
    if ours then tag = os.date("%H%M%S") .. "-" .. (role == 1 and "guest" or "host") end
    tag = tag:gsub("[^%w%-_]", "")
    if jkMarksDone[tag] then return end
    jkMarksDone[tag] = true
    jkMarkN = jkMarkN + 1
    local st = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if valid(p) and not name(p):find("Default__", 1, true) then st[#st + 1] = unstuckState(p) end
    end
    local why = from or "our mark key"
    log(string.format("MARK %s (%s, mark %d here) | %s | screen %s | after %s", tag, why, jkMarkN, table.concat(st, " | "), tostring(jkScreen), jkSince()))
    local f = io.open(WIN64 .. "\\plugins\\mark-" .. tag .. ".txt", "w")
    if f then
        f:write("MARK " .. tag .. " (" .. why .. "), " .. os.date("%Y-%m-%d") .. " " .. stamp() .. ", role " .. tostring(role) .. ", jank watch " .. (jkOn and "on" or "off") .. "\n")
        f:write("now: " .. table.concat(st, " | ") .. "\nlast change: " .. jkSince() .. "\n\n-- jank lines (newest last)\n")
        for _, s in ipairs(jkLines) do f:write(s, "\n") end
        f:write("\n-- readings every 50 ms, the last " .. math.min(jkRingN, JK_RING) .. " (newest last; m = movement mode, f = floor below in cm,"
            .. " screen 1 = picture, 0 = black)\n")
        for k = math.max(1, jkRingN - JK_RING + 1), jkRingN do f:write(jkRing[(k - 1) % JK_RING + 1] or "", "\n") end
        f:close()
    end
    local c = io.open(WIN64 .. "\\plugins\\CoopNative.cmd", "a")
    if c then c:write("screendump " .. tag .. "\n"); c:close() end
    if role == 3 then pcall(fsToGuests, "CoopMark:" .. tag)
    elseif role == 1 and ours then
        local ok = pcall(fsToHost, 35, tonumber(tag:sub(1, 6)) or 0)
        log("MARK " .. tag .. ": sent to the host's PC -> " .. tostring(ok))
    end
    if ours and not from then pcall(hudNotice, "Mark " .. jkMarkN, 2) end
end
function jkReport(c)
    if c:find("reset", 1, true) then jkCount, jkCountFrom = {}, os.clock(); log("test: jank: counts reset"); return end
    local parts = {}
    for _, k in ipairs({ "hover", "fall", "pop", "flash" }) do parts[#parts + 1] = k .. " " .. (jkCount[k] or 0) end
    log(string.format("test: jank: %s in %.0f s (watch %s)", table.concat(parts, ", "), os.clock() - jkCountFrom, jkOn and "on" or "off"))
end
function jankTick()
    local now = os.clock()
    if now - jkIniAt >= 2 then
        jkIniAt = now
        local on = iniHas("jank_watch=1")
        if on ~= jkOn then jkOn = on; log("jank watch: " .. (on and "on (every 50 ms: floating, falls after a change, visible jumps, short flashes; log only)" or "off")) end
    end
    if now - jkMarkFileAt >= 0.2 then
        jkMarkFileAt = now
        local mf = io.open(WIN64 .. "\\plugins\\CoopNative.mark", "r")
        if mf then mf:close(); os.remove(WIN64 .. "\\plugins\\CoopNative.mark"); jkMarkWant[#jkMarkWant + 1] = {} end
    end
    while #jkMarkWant > 0 do
        local m = table.remove(jkMarkWant, 1)
        local ok, er = pcall(jkMark, m.tag, m.from)
        if not ok then log("MARK ERROR " .. tostring(er):sub(1, 160)) end
    end
    if not jkOn then return end
    if now - jkListAt >= 1 then jkRefresh(now) end
    jkCtxTick(now)
    jkCharTick(now)
    if now - jkWatchAt >= 2 then jkWatchRefresh(now) end
    jkFlip = not jkFlip
    if jkFlip then jkWatchTick(now) end
    jkRingAdd(now)
end
coopLoopGT(50, jankTick)
coopLoopGT(200, function()
        -- (11-29 stability pass) our world still loading = only what must run now (see the skipped ticks below)
        coopLoading = not (try(worldSettled) or false)
        if coopLoading ~= coopLoadingLogged then
            coopLoadingLogged = coopLoading
            pcall(function() log(coopLoading and "stability: our world is loading -> doors, chests, items, maps, censuses and names wait" or "stability: our world has settled -> everything runs again") end)
        end
        pcall(autoContinueTick)
        if not coopLoading then pcall(tableGuardSend) end
        if not coopLoading then pcall(chestBtnTick) end
        do
            local okt, et = true, nil
            if not coopLoading then okt, et = pcall(trigGuestTick) end
            if not okt and not trigErr then trigErr = true; log("door/Mistle list ERROR " .. tostring(et):sub(1, 160)) end
        end
        if not coopLoading then pcall(hostDoorTick) end
        if not coopLoading then pcall(hostVestigeTick) end
        pcall(hostGuestMeshTick)   -- (11-29) not paused while loading: it keeps the guest's animation ticking here (phasing)
        if not coopLoading then pcall(trigCensusTick) end
        local line = worldSettled() and (try(stateLine) or "state error") or last
        -- (11-29 10:38 guest: after a UE4SS "Ref was not function" error even this log failed every tick and took the rest of the loop
        -- with it: no restore report, no Home Base mode, no seats) a failing line no longer stops the loop
        if line ~= last then pcall(function() log("STATE " .. tostring(line)) end); last = line end
        local w = try(spectateWindow) or false
        writeWindow(w)
        pcall(spectateCam, w)
        pcall(unlockInput)
        local rested = try(restEdge) or false
        if rested then pcall(bossWatchStart, "our rest started") end
        if rested then pcall(restCensusStart); pcall(levelResetProbe, true) end
        pcall(levelResetProbe)
        pcall(restCensusTick)
        pcall(restReloadTick)
        if not coopLoading then pcall(mapCensusTick) end
        if not coopLoading then pcall(mapMirrorHostTick) end
        if not coopLoading then pcall(mapMirrorGuestTick) end
        if not coopLoading then pcall(itemMirrorHostTick) end
        if not coopLoading then pcall(itemGateHostTick) end
        if not coopLoading then pcall(itemMirrorGuestTick) end
        if not coopLoading then pcall(itemOwnTick) end
        if not coopLoading then pcall(mapOwnTick) end
        pcall(vestigeRelayGuestTick)
        pcall(vmemTick)
        pcall(restUiTick)
        pcall(rvTick)
        pcall(partnerTick)
        pcall(memIntroGuestTick)
        pcall(busyTick)
        pcall(myDeathTick)
        if not coopLoading then pcall(storyTimelineTick) end
        if not coopLoading then pcall(hudTraceTick) end
        pcall(flowShareTick)
        if floatRecAt then pcall(floatRecTick) end
        if not coopLoading then pcall(flowHostLineTick) end
        if next(introBaseCheck) then pcall(introBaseCheckTick) end
        if not coopLoading then pcall(namesTick) end
        if not coopLoading then pcall(enemyStateTick) end
        if not coopLoading then pcall(difficultyTick) end
        if rested then reviveDue = { why = "the host's rest", at = os.clock() } end
        local ok, e = pcall(groupRest, rested)
        if not ok and not groupRestErr then groupRestErr = true; log("group rest ERROR " .. tostring(e):sub(1, 160)) end
        local okc, ec = true, nil
        if not coopLoading then okc, ec = pcall(combatProbe) end
        if not okc and not combatErr then combatErr = true; log("combat probe ERROR " .. tostring(ec):sub(1, 160)) end
        if not coopLoading then pcall(sendMenuClass) end
        if not coopLoading then pcall(sendRestoreClass) end
        if not coopLoading then pcall(sendVestMenus) end
        local okc2, ec2 = pcall(probeCommands)
        if not okc2 then log("probe command ERROR " .. tostring(ec2):sub(1, 160)) end
        whoTick = whoTick + 1; if whoTick % 50 == 1 and not coopLoading then pcall(whoIsWho) end
        local okr, er = pcall(groupRespawn, rested)
        local okk, ek = pcall(keepDying, rested)
        pcall(sendTpInfo)
        local okt, et = pcall(groupTeleport)
        if not okt and not teleportErr then teleportErr = true; log("group teleport ERROR " .. tostring(et):sub(1, 160)) end
        if not okk and not keepErr then keepErr = true; log("keep dying ERROR " .. tostring(ek):sub(1, 160)) end
        if not okr and not respawnErr then respawnErr = true; log("group respawn ERROR " .. tostring(er):sub(1, 160)) end
end)

-- key presses at the piano are short: 50 ms, only while sitting there
-- (off by default: the only crash at the piano, UE4SS.dll +0x2AE933 on standing up, 17:38, came with this poll; two stand-ups without it were fine)
if FLAVOR then
    coopLoopGT(50, function() if flavorPianoOn then pcall(flavorPianoPoll) end end)
end

-- (piano presses go out from probeCommands, on the game thread; a 50 ms LoopAsync for them crashed the guest on 11-07 21:23)

-- engine leave/kick/travel paths (client RPCs run on the guest; game mode calls on the host)
local HOOKS = {
    "/Script/Engine.PlayerController:ClientWasKicked",
    "/Script/Engine.PlayerController:ClientReturnToMainMenu",
    "/Script/Engine.PlayerController:ClientTravel",
    "/Script/Engine.PlayerController:ClientTravelInternal",
    "/Script/Engine.PlayerController:ServerNotifyLoadedWorld",
    "/Script/Engine.GameModeBase:ReturnToMainMenuHost",
    "/Script/Engine.GameModeBase:K2_OnLogout",
}
-- Death trace (trace_death=1, log only, read once at load): the death/fade/respawn natives, to see the order a death goes
-- through on each PC (session 8: the group respawn leaves the guest without input because his own death sequence never ends).
-- Lua hooks on GetRescueSignalState and FieldTriggerBase:IsAuthorization froze the game, and with Controller:Possess/UnPossess and
-- PlayerController:ClientRestart in this list the game crashed at the title screen (2026-10-28 08:32); it still crashed there with
-- BaseInputController:Set/ClearTemporaryInputMask hooked (08:34), and still with the FadeUIComponentIF Request*/FinishCurrentFadeKind
-- statics hooked (08:35; calling RequestUnfade from Lua also crashed the guest): none of them are hooked.
if iniHas("trace_death_lua=1") then   -- crashes at the title screen (see above); the native trace uses trace_death=1
    for _, fn in ipairs({
        "/Script/Extensions.CharacterHelper:TryExecuteDeath",
        "/Script/Extensions.CharacterHelper:RequestTryExecuteDeath",
        "/Script/Extensions.DeathComponent:Multicast_MigrationToDeath",
        "/Script/Extensions.AIDataManager:OnPlayerDeath",
        "/Script/Extensions.UIHelper:RequestDeathFade",
        "/Script/Extensions.CharacterHelper:RequestPlayerRespawn",
        "/Script/Extensions.CharacterHelper:RequestPlayerSpawn",
        "/Script/Extensions.BaseInputController:ServerRequestGuestPlayerSpawn",
        "/Script/Extensions.HumanCommonBase:RPCServer_RequestRespawn",
        "/Script/Extensions.CheckPointUIComponent:RequestPlayerSpawnToLastCheckPoint",
    }) do HOOKS[#HOOKS + 1] = fn end
end
for _, fn in ipairs(HOOKS) do
    local short = fn:match("[^.]+:[^:]+$") or fn
    local ok, err = pcall(function()
        RegisterHook(fn, function(ctx, ...)
            local args = {}
            for _, p in ipairs({...}) do
                local v = try(function() return p:get() end)
                if type(v) == "userdata" then v = try(function() return v:ToString() end) or try(function() return v:GetFName():ToString() end) or "obj" end
                args[#args + 1] = tostring(v)
            end
            log("CALL " .. short .. "(" .. table.concat(args, ", ") .. ") on " .. name(try(function() return ctx:get() end)))
        end)
    end)
    log("hook " .. short .. (ok and " ok" or (" FAILED " .. tostring(err):sub(1, 90))))
end
log("loaded")
