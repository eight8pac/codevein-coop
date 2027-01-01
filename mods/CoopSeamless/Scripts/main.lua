-- CoopSeamless: automatic "step out and rejoin" for Code Vein co-op. Host and guests run the same mod.
-- Host: once you have hosted in this game run (or host=always), the mod re-sends the distress signal
--   and opens the Field channel whenever the session is gone or closed and the game is calm (no boss
--   fight, no cutscene, no Home Base, no loading). It also lets the menu send a signal in areas whose
--   boss is dead.
-- Guest: once you have joined a host in this game run (or guest=always), the mod searches and joins
--   again after a disconnect (boss kill, death).
-- Cancelling the signal or leaving through the menu turns auto mode off until you host or join again by hand.
-- config.txt in the mod folder (read every second):  enabled=1  host=auto|always|off  guest=auto|always|off
-- Proposal 2026-11-03, all off by default (solo offline test 2026-11-04: sessiondiag signatures and remember; the rest untested):
--   sessiondiag=1   log only: signatures of the search/join functions, and after any search the info string of each found signal
--   remember=1      keep the role and the host's name in state.txt, so auto mode is back after a crash or a restart
-- (lockhost, "rejoin only this host", was dropped on 2026-11-05: the info string of a found signal is a lobby ID, which a
-- re-host changes, and the session now stays alive through deaths and boss kills; #4)
--   versioncheck=1  host sends his kit number (plugins\CoopKitVersion.txt) and a fingerprint of CoopSeamless/CoopProbe/
--                   CoopProgress to a guest who joins; the guest logs what differs
local TAG = "[CoopSeamless] "
local SETTLE_S, HOST_RETRY_S, OPEN_RETRY_S, GUEST_RETRY_S = 8, 30, 10, 25
local FIELD, BOSSAREA, CINEMATICS, ENEMYRESET = 1, 2, 4, 8   -- ESessionOpenness
local ROLE_AUTHORITY = 3

local MOD_DIR = debug.getinfo(1, "S").source:match("^@(.*)[/\\]Scripts[/\\]main%.lua$") or "."
WIN64_DIR = MOD_DIR:match("^(.*)[/\\]ue4ss[/\\]Mods[/\\]") or "."   -- (12-10) the game's Win64 folder (plugins\CoopNative.cmd)
gameOpenSent, gameOpenAt = nil, nil
local function log(s) print(TAG .. os.date("%H:%M:%S ") .. tostring(s) .. "\n") end
local function valid(o) return o ~= nil and o:IsValid() end
local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end return nil end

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

local cfg = {enabled = "1", host = "auto", guest = "auto", sessiondiag = "0", remember = "0", versioncheck = "0"}
local function readConfig()
    local f = io.open(MOD_DIR .. "\\config.txt", "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*(%w+)%s*=%s*(%w+)")
        if k then cfg[k] = v end
    end
    f:close()
end

-- sticky intent, set by what the player did in this game run
local hostSticky, guestSticky, hostName = false, false, nil
local allowSend = false            -- read by the IsSendRescueSignal override
local allowReceive = false         -- read by the IsReceiveRescueSignal override (hb_session=1, Home Base only)
local publicConnections = 3        -- what the vanilla field menu passes (BP_FieldMenuUIComponent bytecode); likely unused
local calmSince, lastCreate, lastOpen, lastSearch = nil, -1e9, -1e9, -1e9
local lastLine, lastPawnName = "", ""
local wasHosting, wasJoined = false, false   -- previous tick, for start-of-session detection
local savedHost = nil              -- remember: the host's PlayerName (Steam name), written to state.txt and logged

local function localName()         -- our own PlayerName (Steam name), nil while there is no local PlayerState
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if try(function() return pc:IsLocalPlayerController() end) then
            return try(function() return pc.PlayerState.PlayerName:ToString() end)
        end
    end
end

-- remember: role and host name survive a crash or restart (state.txt next to config.txt; names can hold spaces, so not in config).
-- The file also holds our own name: a guest kit zipped from the host's game folder could carry the host's state.txt, and a
-- state.txt written by another player is ignored.
local STATE_PATH = MOD_DIR .. "\\state.txt"
local function saveState(role, host)
    local f = io.open(STATE_PATH, "w")
    if not f then return end
    f:write("role=" .. role .. "\n")
    local me = localName()
    if me then f:write("me=" .. me .. "\n") end
    if host then f:write("host=" .. host .. "\n") end
    f:close()
end
local function loadState()
    local f = io.open(STATE_PATH, "r")
    if not f then return nil end
    local st = {}
    for line in f:lines() do
        local k, v = line:match("^(%w+)=(.*)$")
        if k then st[k] = v end
    end
    f:close()
    return st
end

-- (11-29 22:45, owner: "let's stage another save from the home base for the next run. this naturally also means we have to allow for
-- distress signals in the home base ... if it proves too difficult to implement, then we just continue with what we have been doing")
-- hb_session=1 (CoopNative.ini, test copies): at Home Base the game reports session operations as prohibited
-- (IsSessionOperationProhibition true, the Field channel closed), so the auto host never created a lobby there and a guest could not
-- join. In Home Base (AppFieldManager:IsInHideout) that answer is taken as "allowed" for our own decisions (calm check, menu send): the
-- host creates its lobby and opens the Field channel the usual way. Whether the game itself goes along is what the test shows.
local hbIniAt, hbIniOn = -100, false
local function hbSessionOn()
    if os.clock() - hbIniAt > 5 then
        hbIniAt = os.clock()
        local base = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]ue4ss[/\\]Mods[/\\]")) or "."
        local f = io.open(base .. "\\plugins\\CoopNative.ini", "r")
        local txt = f and f:read("*a") or ""
        if f then f:close() end
        hbIniOn = txt:find("hb_session=1", 1, true) ~= nil
    end
    return hbIniOn
end
local hbLogged = nil
local function snapshot()
    local sm = FindFirstOf("AppSessionManager")
    local gs = FindFirstOf("BP_AppGameState_C")
    local gi = FindFirstOf("App_GameInstance_C")
    if not (valid(sm) and valid(gs) and valid(gi)) then return nil end
    local s = {sm = sm, gs = gs, gi = gi}
    s.online = try(function() return sm:BPIsOnlineMode(gi) end)
    s.busy = try(function() return sm:IsOnlineSessionBusy() end)
    s.multi = try(function() return sm:IsOnlineMultiplay(gs) end)
    s.created = try(function() return sm:IsCreateSession(gs) end)
    s.public = try(function() return sm:IsPublicSession(gs) end)
    s.prohib = try(function() return sm:IsSessionOperationProhibition(gs) end)
    if s.prohib == true and hbSessionOn() then
        local fm = FindFirstOf("AppFieldManager")
        s.hideout = valid(fm) and try(function() return fm:IsInHideout(fm) end) == true
        if s.hideout then
            s.prohib = false
            if not hbLogged then hbLogged = true; log("hb_session: at Home Base the game prohibits session operations -> allowed for our hosting (lobby, Field channel)") end
        end
    end
    s.searching = try(function() return sm:IsSearchingSessions(gs) end)
    s.signal = try(function() return sm:GetRescueSignalState(gs) end)
    s.others = try(function() return sm:GetOnlineOtherPlayerNum(gs) end)
    s.boss = try(function() return gs.BossAreaState end)
    s.authority = try(function() return gs.Role end) == ROLE_AUTHORITY
    s.ch = {}
    for _, bit in ipairs({FIELD, BOSSAREA, CINEMATICS, ENEMYRESET}) do
        s.ch[bit] = try(function() return sm:ExpectsBeOpenRaw(bit) end)
    end
    -- on death the old pawn stays valid (IsDeath true) until the respawn spawns a new one
    s.pawn, s.pawnName, s.dead, s.downed = false, "", false, false
    local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
    local function life(p)   -- "dead", "downed" (revivable) or "ok"
        if try(function() return helper:IsDeath(p) end) or try(function() return helper:IsDying(p) end) then return "dead" end
        if try(function() return helper:IsDowned(p) end) then return "downed" end
        return "ok"
    end
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if try(function() return pc:IsLocalPlayerController() end) then
            local p = try(function() return pc.Pawn end)
            if try(function() return valid(p) end) then
                s.pawn = true
                s.pawnName = try(function() return p:GetFName():ToString() end) or ""
                local l = life(p)
                s.dead, s.downed = l == "dead", l == "downed"
            end
        end
    end
    -- every player character this game knows about (own + replicated), for boss-fight death analysis
    local players = {}
    for _, p in ipairs(FindAllOf("BP_Player_C") or {}) do
        if try(function() return valid(p) end) then
            players[#players + 1] = (try(function() return p:GetFName():ToString() end) or "?") .. ":" .. life(p)
        end
    end
    s.players = table.concat(players, ",")
    s.cutscene = false
    for _, p in ipairs(FindAllOf("LevelSequencePlayer") or {}) do
        if try(function() return p:IsPlaying() end) then s.cutscene = true; break end
    end
    return s
end

local function stateLine(s)
    local function b(v) if v == nil then return "?" end return v and "1" or "0" end
    return string.format("auth=%s online=%s busy=%s multi=%s others=%s created=%s signal=%s public=%s prohib=%s searching=%s boss=%s ch[F,B,C,E]=%s%s%s%s pawn=%s dead=%s downed=%s cutscene=%s players=[%s] | host=%s guest=%s",
        b(s.authority), b(s.online), b(s.busy), b(s.multi), tostring(s.others), b(s.created), tostring(s.signal),
        b(s.public), b(s.prohib), b(s.searching), tostring(s.boss), b(s.ch[FIELD]), b(s.ch[BOSSAREA]),
        b(s.ch[CINEMATICS]), b(s.ch[ENEMYRESET]), s.pawn and s.pawnName or "0", b(s.dead), b(s.downed), b(s.cutscene), s.players, b(hostSticky), b(guestSticky))
end

-- calm: nothing the game is doing that a session change could disturb
local function isCalm(s)
    return s.online and not s.busy and s.prohib == false and s.boss == 0 and s.pawn and not s.dead and not s.downed and not s.cutscene
        and s.ch[BOSSAREA] ~= false and s.ch[CINEMATICS] ~= false and s.ch[ENEMYRESET] ~= false
end

local function callWithCaller(what, f)
    -- the game passes a menu object as Caller and reports back through IF_SessionEvent; we want no callback
    local ok, err = pcall(f, nil)
    if not ok then log(what .. " with nil caller failed (" .. tostring(err) .. "), retrying with the game state")
        ok, err = pcall(f, FindFirstOf("BP_AppGameState_C")) end
    log(what .. (ok and " sent" or (" FAILED " .. tostring(err))))
end

-- Session diagnostics (proposal 2026-11-03). App_GameInstance has Event_SearchLobby(MaxResult, UseLAN, Caller) and
-- Event_JoinSession(SearchResult: BlueprintSessionResult, Caller) next to Event_FindAndJoinSession. The game's session manager
-- (AppSessionManager_0, an AppOnlineWrapper) has GetFoundOnlineSessionsCount() -> int, GetFoundOnlineSessionInfo(index) ->
-- string and JoinOnlineSessionLatent(WorldContextObject, LatentInfo, index, ConnectOption). GetOnlineSessionResult() returns a
-- bool, not a session (solo offline test 2026-11-04), so no BlueprintSessionResult can be read from Lua. On two PCs
-- (2026-11-04) the info string of a found signal was an 18-digit number starting with 109775, most likely the Steam lobby ID.
-- Parameter names and order are read from the UFunctions at run time: an unknown parameter stops the call.
-- ShowInviteUI (Steam invite) is listed by sessiondiag, never called.
local GI_PATH = "/Game/Modes/App_GameInstance.App_GameInstance_C:"
local IF_OWNERS = {"/Script/Extensions.AppSessionManager:", "/Script/Extensions.AppOnlineWrapper:", "/Script/Extensions.AppOnlineWrapperIF:"}
local function paramNames(path)
    local fn = StaticFindObject(path)
    if not valid(fn) then return nil end
    local names = {}
    fn:ForEachProperty(function(p) names[#names + 1] = p:GetFName():ToString() end)
    return names
end
local function findFn(name)        -- first owner class that has this UFunction
    for _, o in ipairs(IF_OWNERS) do
        local n = paramNames(o .. name)
        if n then return o .. name, n end
    end
end
-- call obj:fname with arguments picked by parameter name from `values` (a value of false is passed as is; "nil" means nil)
local function callByNames(obj, fname, names, values)
    local args, n = {}, 0
    for _, p in ipairs(names) do
        if p ~= "ReturnValue" then
            local v = values[p]
            if v == nil then return false, "unknown parameter " .. p end
            n = n + 1
            if v ~= "nil" then args[n] = v end
        end
    end
    return pcall(function() return obj[fname](obj, table.unpack(args, 1, n)) end)
end

local function logSignatures()
    for _, e in ipairs({"Event_SearchLobby", "Event_JoinSession", "Event_FindAndJoinSession", "Event_CreateLobby"}) do
        local n = paramNames(GI_PATH .. e)
        log("diag: " .. e .. "(" .. (n and table.concat(n, ", ") or "NOT FOUND") .. ")")
    end
    for _, f in ipairs({"GetFoundOnlineSessionsCount", "GetOnlineSessionResult", "GetFoundOnlineSessionInfo", "FindOnlineSessionsLatent",
                        "JoinOnlineSessionLatent", "ShowInviteUI", "CancelFindOnlineSessions"}) do
        local path, n = findFn(f)
        log("diag: " .. (path or f) .. "(" .. (n and table.concat(n, ", ") or "NOT FOUND") .. ")")
    end
    local n = paramNames("/Script/OnlineSubsystemUtils.FindSessionsCallbackProxy:GetServerName")
    log("diag: FindSessionsCallbackProxy:GetServerName(" .. (n and table.concat(n, ", ") or "NOT FOUND") .. ")")
end

-- the found signals after a search: { {index = i, info = <GetFoundOnlineSessionInfo string>}, ... } or nil + reason
local function foundSessions(s)
    local cPath, cNames = findFn("GetFoundOnlineSessionsCount")
    local iPath, iNames = findFn("GetFoundOnlineSessionInfo")
    if not (cPath and iPath) then return nil, "count/info functions not found" end
    local ok, count = callByNames(s.sm, "GetFoundOnlineSessionsCount", cNames, {WorldContextObject = s.gs})
    if not ok or type(count) ~= "number" then return nil, "count: " .. tostring(count) end
    local list = {}
    for i = 0, count - 1 do
        local okI, info = callByNames(s.sm, "GetFoundOnlineSessionInfo", iNames, {WorldContextObject = s.gs, InSearchResultsIndex = i})
        if not okI then return nil, "info " .. i .. ": " .. tostring(info) end
        info = type(info) == "string" and info or try(function() return info:ToString() end)
        list[#list + 1] = {index = i, info = info}
    end
    return list
end

-- versioncheck: the kit number (plugins\CoopKitVersion.txt, read the way CoopProbe shows it on the title screen) and FNV-1a of
-- each mod's main.lua; the host sends "CoopVersion:kit=<n>,<mod>=<hash>,..." with ClientMessage (a client RPC, already used by
-- CoopProbe as a host -> guest channel); the guest compares with his own files. Like CoopProbe, the hook only queues the text;
-- the files are read in tick.
local MODS_DIR = MOD_DIR:match("^(.*)[/\\][^/\\]+$") or "."
local WIN64 = debug.getinfo(1, "S").source:match("^@(.*)[/\\]ue4ss[/\\]Mods[/\\]") or "."
local function kitVersion()
    local vf = io.open(WIN64 .. "\\plugins\\CoopKitVersion.txt", "r")
    if not vf then return "none" end
    local ver = (vf:read("*l") or ""):gsub("CodeVein%-guest%-update%-", ""):gsub("%.zip", ""):gsub("[%s,=]", "")
    vf:close()
    return ver ~= "" and ver or "?"
end
local function fingerprint()
    local parts = {"kit=" .. kitVersion()}
    for _, m in ipairs({"CoopSeamless", "CoopProbe", "CoopProgress"}) do
        local f = io.open(MODS_DIR .. "\\" .. m .. "\\Scripts\\main.lua", "rb")
        local h = "absent"
        if f then
            local data = f:read("a"); f:close()
            local x = 2166136261
            for i = 1, #data do x = ((x ~ data:byte(i)) * 16777619) & 0xFFFFFFFF end
            h = string.format("%08x", x)
        end
        parts[#parts + 1] = m .. "=" .. h
    end
    return table.concat(parts, ",")
end
local myPrint = nil
local lastOthers = 0
local function sendVersion()
    myPrint = myPrint or fingerprint()
    for _, c in ipairs(FindAllOf("PlayerController") or {}) do
        if valid(c) and not try(function() return c:IsLocalPlayerController() end) then
            pcall(function() c:ClientMessage("CoopVersion:" .. myPrint, FName("None"), 0) end)
        end
    end
    log("versioncheck: sent " .. myPrint)
end
local versionIn = nil              -- the host's fingerprint, queued by the hook
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, msg)
        local text = try(function() return msg:get():ToString() end)
        local theirs = text and text:match("^CoopVersion:(.*)$")
        if theirs then versionIn = theirs end
    end)
end)
local function checkVersion(theirs)
    myPrint = myPrint or fingerprint()
    if theirs == myPrint then log("versioncheck: same kit and mods as the host (" .. theirs .. ")"); return end
    local mine = {}
    for m, h in myPrint:gmatch("([^,=]+)=([^,]*)") do mine[m] = h end
    for m, h in theirs:gmatch("([^,=]+)=([^,]*)") do
        if mine[m] ~= h then log("versioncheck: MISMATCH " .. m .. " host=" .. h .. " here=" .. tostring(mine[m])) end
    end
end

-- Player settings file (2026-11-25): cooperative_password in <Win64>\seamless_coop_settings.ini becomes the game's own matchmaking
-- password (ConfigurationManager, the object behind Options > the password setting), so only players with the same password see each
-- other's distress signals. Empty = the game's own setting stays. Checked every 5 s and set again when the game's value differs (e.g.
-- after it loaded its options). The password itself is never written to the log.
local SETTINGS_PATH = (MOD_DIR:match("^(.*)[/\\]ue4ss[/\\]Mods[/\\]") or ".") .. "\\seamless_coop_settings.ini"
local pwAt, pwLogged = -1000, nil
local function settingsPassword()
    local f = io.open(SETTINGS_PATH, "r")
    if not f then return nil end
    local pw
    for line in f:lines() do
        local v = line:match("^%s*cooperative_password%s*=%s*(.-)%s*$")
        if v then pw = v end
    end
    f:close()
    return pw
end
local function applyPassword()
    if os.clock() - pwAt < 5 then return end
    pwAt = os.clock()
    local pw = settingsPassword()
    if not pw or pw == "" then
        if pwLogged ~= "none" then pwLogged = "none"; log("password: none in seamless_coop_settings.ini -> the game's own matchmaking password setting is used") end
        return
    end
    local cm = FindFirstOf("BP_ConfigurationManager_C")
    if not valid(cm) then cm = FindFirstOf("ConfigurationManager") end
    if not valid(cm) then return end
    local cur = try(function() return cm:GetMatchingPassword():ToString() end)
    local on = try(function() return cm:IsMatchingPasswordEnabled() end)
    if cur == pw and on == true then
        if pwLogged ~= "same" then pwLogged = "same"; log("password: the game's matchmaking password matches the settings file (" .. #pw .. " characters)") end
        return
    end
    local a, ea = pcall(function() cm:SetMatchingPasswordEnabled(true) end)
    local b, eb = pcall(function() cm:SetMatchingPassword(pw) end)
    local now = try(function() return cm:GetMatchingPassword():ToString() end)
    pwLogged = "set"
    log("password: game's matchmaking password " .. (cur == nil and "unknown" or (cur == "" and "empty" or "different")) .. ", enabled " .. tostring(on) ..
        " -> set from the settings file (" .. #pw .. " characters): enable " .. (a and "ok" or tostring(ea):sub(1, 80)) .. ", password " ..
        (b and "ok" or tostring(eb):sub(1, 80)) .. ", reads back " .. (now == pw and "the same" or "DIFFERENT"))
end

local stateLoaded, sigLogged, wasSearching, versionAt = false, false, false, nil
local function tick()
    readConfig()
    pcall(applyPassword)
    if cfg.enabled == "0" then allowSend = false; return end
    local s = snapshot()
    if not s then return end
    local now = os.time()

    local me = (not stateLoaded and cfg.remember == "1") and localName() or nil
    if not stateLoaded and (cfg.remember ~= "1" or me) then
        stateLoaded = true
        local st = cfg.remember == "1" and loadState() or nil
        if st and st.role ~= "none" and st.me ~= me then
            log("remember: state.txt is from " .. tostring(st.me) .. ", not " .. me .. " -> ignored"); st = nil
        end
        if st and st.role == "host" and cfg.host ~= "off" then
            hostSticky = true; log("remember: host mode on from state.txt")
        elseif st and st.role == "guest" and cfg.guest ~= "off" then
            guestSticky = true; savedHost = st.host; log("remember: guest mode on from state.txt (host: " .. tostring(st.host) .. ")")
        end
    end
    if cfg.sessiondiag == "1" and not sigLogged then sigLogged = true; logSignatures() end
    if wasSearching and not s.searching and cfg.sessiondiag == "1" then
        local list, why = foundSessions(s)
        if list then
            local infos = {}
            for _, e in ipairs(list) do infos[#infos + 1] = e.index .. ": " .. tostring(e.info) end
            log("diag: search over, " .. #list .. " signal(s): [" .. table.concat(infos, " | ") .. "]")
        else
            log("diag: search over, results not readable (" .. tostring(why) .. ")")
        end
    end
    wasSearching = s.searching and true or false
    if cfg.versioncheck == "1" and s.authority and s.created then
        local others = s.others or 0
        if others > lastOthers then versionAt = now + 5 end   -- a guest arrived: give his controller a moment
        lastOthers = others
        if versionAt and now >= versionAt then versionAt = nil; sendVersion() end
    else
        lastOthers = 0
    end
    if versionIn then
        local theirs = versionIn; versionIn = nil
        if cfg.versioncheck == "1" then checkVersion(theirs) end
    end

    -- learn intent from what happens, only when a session or connection starts: right after a leave
    -- through the menu the game still reports the old connection for a moment (2-PC test 2026-10-26)
    local hosting = (s.authority and s.created and s.signal ~= 0) and true or false
    local joined = (s.multi and not s.authority) and true or false
    local hostingStarted, joinStarted = hosting and not wasHosting, joined and not wasJoined
    wasHosting, wasJoined = hosting, joined
    if hostingStarted and not hostSticky and cfg.host ~= "off" then
        hostSticky = true; guestSticky = false; log("host mode on (session created here)")
        if cfg.remember == "1" then saveState("host") end
    end
    if joinStarted and not guestSticky and cfg.guest ~= "off" then
        guestSticky = true; hostSticky = false
        local names = {}
        for _, ps in ipairs(FindAllOf("PlayerState") or {}) do
            local n = try(function() return ps.PlayerName:ToString() end)
            if n then names[#names + 1] = n end
        end
        hostName = table.concat(names, " + ")   -- everyone in the session; logged only
        log("guest mode on (joined a host; players: " .. hostName .. ")")
        if cfg.remember == "1" then
            -- with one guest (vanilla cap) the one other name is the host
            local me = localName()
            local others = {}
            for _, n in ipairs(names) do if n ~= me then others[#others + 1] = n end end
            savedHost = #others == 1 and others[1] or nil
            -- (12-10, party framework) with two guests there are two other names: the host is the game's own host actor
            if not savedHost then
                local helper = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
                local h = valid(helper) and try(function() return helper:GetHostActor(s.gs) end) or nil
                local hn = valid(h) and try(function() return h.PlayerState.PlayerName:ToString() end) or nil
                if type(hn) == "string" and hn ~= "" and hn ~= me then savedHost = hn end
            end
            saveState("guest", savedHost)
        end
    end
    local wantHost = s.authority and (cfg.host == "always" or (cfg.host == "auto" and hostSticky))
    local wantGuest = cfg.guest == "always" or (cfg.guest == "auto" and guestSticky)

    local line = stateLine(s)
    if line ~= lastLine then log("STATE " .. line); lastLine = line end
    -- (12-10, party framework) the host's game's own wish for the session (public, every channel open) for CoopNative's lobby rules:
    -- room for another guest only while the game itself would take one; on change and every 3 s
    if s.authority then
        local open = s.public == true and s.ch[FIELD] == true and s.ch[BOSSAREA] == true and s.ch[CINEMATICS] == true and s.ch[ENEMYRESET] == true
        if open ~= gameOpenSent or now - (gameOpenAt or 0) >= 3 then
            local f = io.open(WIN64_DIR .. "\\plugins\\CoopNative.cmd", "a")
            if f then f:write("gameopen " .. (open and "1" or "0") .. "\n"); f:close(); gameOpenSent, gameOpenAt = open, now end
        end
    end

    -- un-grey the menu entry wherever hosting makes sense, also before the first (manual) signal
    allowSend = cfg.host ~= "off" and s.online and s.prohib == false and s.boss == 0
    -- (11-29 23:45, owner: "'search for distress signals' is greyed out so i cant start it manually") at Home Base, with hb_session=1, the
    -- menu's search for other players' signals is allowed too (the game's IsReceiveRescueSignal says no there)
    allowReceive = s.hideout == true and s.online and hbSessionOn()
    if isCalm(s) then calmSince = calmSince or now else calmSince = nil end
    if s.pawnName ~= lastPawnName then   -- respawn or travel: wait the full settle time again
        lastPawnName = s.pawnName
        if calmSince then calmSince = now end
    end
    if not calmSince or now - calmSince < SETTLE_S then return end

    if wantHost then
        if not s.created then
            if now - lastCreate >= HOST_RETRY_S then
                lastCreate = now
                log("host: no session -> Event_CreateLobby(" .. publicConnections .. ")")
                callWithCaller("Event_CreateLobby", function(c) s.gi:Event_CreateLobby(publicConnections, false, c) end)
            end
        elseif s.ch[FIELD] == false and now - lastOpen >= OPEN_RETRY_S then
            lastOpen = now
            -- (12-09 22:19:34) a memory closes the session's Field channel; reopening it with a guest connected started the session over
            -- (created 0, signal 0) and his co-op ended (SwitchToEndCoop). With anyone connected the channel stays as the game left it;
            -- it is reopened once we are alone again.
            if (s.others or 0) > 0 or s.multi then
                if not fieldKeptLogged then fieldKeptLogged = true; log("host: session closed for Field while a guest is connected -> left as it is (reopening would end his co-op)") end
            else
                fieldKeptLogged = false
                log("host: session closed for Field -> OpenOnlineSession(Field)")
                local ok, err = pcall(function() s.sm:OpenOnlineSession(s.gs, FIELD) end)
                if not ok then log("OpenOnlineSession FAILED " .. tostring(err)) end
            end
        end
    elseif wantGuest and s.authority and not s.multi and not s.created and not s.searching then
        if now - lastSearch >= GUEST_RETRY_S then
            lastSearch = now
            log("guest: not connected -> Event_FindAndJoinSession (last host: " .. tostring(hostName) .. ")")
            callWithCaller("Event_FindAndJoinSession", function(c) s.gi:Event_FindAndJoinSession(c) end)
        end
    end
end

-- Allow "send distress signal" in beaten areas while host mode wants it (vanilla greys it out there).
local okSend, errSend = pcall(function()
    RegisterHook("/Script/Extensions.AppSessionManager:IsSendRescueSignal",
        function() if allowSend then return true end end,
        function() if allowSend then return true end end)
end)
log("IsSendRescueSignal override " .. (okSend and "registered" or ("FAILED " .. tostring(errSend))))
local okRecv, errRecv = pcall(function()
    RegisterHook("/Script/Extensions.AppSessionManager:IsReceiveRescueSignal",
        function() if allowReceive then return true end end,
        function() if allowReceive then return true end end)
end)
log("IsReceiveRescueSignal override " .. (okRecv and "registered" or ("FAILED " .. tostring(errRecv))))

-- Leaving: the menu's "cancel signal" / "leave" ends in the native DestroyOnlineSessionLatent (seen
-- 2026-10-25), while vanilla boss and wipe teardowns do not call it (session 2). Hooks on Blueprint
-- functions (the menu, the game instance's Event_*) cannot be registered on this UE4SS build.
-- On the guest it fired only when the player left through the menu, not on the boss-end kick or on
-- deaths (2-PC session, 2026-10-26). So on either side a destroy means "I chose to stop".
local okDestroy, errDestroy = pcall(function()
    RegisterHook("/Script/Extensions.AppOnlineWrapper:DestroyOnlineSessionLatent", function()
        if hostSticky then
            hostSticky = false; log("session destroyed through the game's menu flow -> host auto mode off")
        elseif guestSticky then
            guestSticky = false; log("left the host through the game's menu flow -> guest auto mode off")
        else
            log("DestroyOnlineSessionLatent seen (auto mode already off)")
        end
        if cfg.remember == "1" then saveState("none") end
    end)
end)
log("DestroyOnlineSessionLatent hook " .. (okDestroy and "registered" or ("FAILED " .. tostring(errDestroy))))

-- World-change guard (2026-10-30, item 5): polling session functions while a map travel tears the old world down crashed the game
-- (18:55, the owner joining the other player's world: null read inside IsSendRescueSignal from a Lua poll). Session polls pause from a
-- ClientTravel until the new world's game state has existed for 5 s (or 30 s at most), and for 5 s after any game state change.
local wgTravelAt, wgGs, wgGsAt = -1000, nil, -1000
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:ClientTravelInternal", function() wgTravelAt = os.clock() end)
end)
local function worldSettled()
    local gs = FindFirstOf("BP_AppGameState_C")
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
coopLoopGT(1000, function()
        if not worldSettled() then return end
        local ok, err = pcall(tick)
        if not ok then log("tick error: " .. tostring(err)) end
end)
log("loaded from " .. MOD_DIR)
