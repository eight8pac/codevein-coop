-- CoopProgress: what a guest misses in Code Vein co-op (cranebeaker/coop-anything#207, eight8pac/codevein-coop#1).
-- Step 1, always on, read-only: logs boss rewards, progress flag changes and the main story position.
-- Steps 2 and 3, off by default, guest side only, triggered by the boss area's MulticastGainRewards on the guest's own
-- game (the boss area is a level actor, so the guest has its reward lists and defeat symbol without any network channel):
--   guest_rewards=1   give the guest the host's BossAreaRewards when the guest list is empty, once per boss (ledger.txt)
--   guest_progress=1  move the guest's main story position up to the boss's defeat symbol, never down; also up to the
--                     host's position when the host publishes it
--   host_publish=1    (host) send the host's story position to the guests through the game's co-op symbol sync
-- Both copy every .sav in the game's Saved\SaveGames folder to backups\<time>\ before their first write of a
-- game run, and write nothing if that copy fails. solo_as_guest=1 runs the guest side in solo play, for tests only.
-- Output: the UE4SS log, plus one line per event in journal.txt next to config.txt.
-- config.txt (read at load): enabled=1 journal=1 guest_rewards=0 guest_progress=0 host_publish=0 solo_as_guest=0 guest_save=1 progress_save=1
-- Status 2026-10-28: all of it tested in solo play only (steps 2 and 3 and the position channel with solo_as_guest=1,
-- the channel as a loopback on one PC). Nothing has run in a two-player session yet.
local TAG = "[CoopProgress] "
local ROLE_AUTHORITY = 3

local MOD_DIR = debug.getinfo(1, "S").source:match("^@(.*)[/\\]Scripts[/\\]main%.lua$") or "."
local function log(s) print(TAG .. os.date("%H:%M:%S ") .. tostring(s) .. "\n") end
local function try(f) local ok, v = pcall(f); if ok then return v end return nil end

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
local function valid(o) return o ~= nil and try(function() return o:IsValid() end) end
-- (11-29 22:20, three guest crashes 22:00 / 22:04 / 22:17, all UE4SS.dll+0x2AED17 with identical registers; CoopNative's Lua lines:
-- GetFName <- name() <- unlockInput's "waiting for our new character (controller holds <name>)" while his controller had NO character
-- during the memory's character swap) GetFName on an empty object reads address 0x18 inside UE4SS, an access violation that pcall
-- cannot catch. name() checks the object first.
local function name(o) if not valid(o) then return "?" end return try(function() return o:GetFName():ToString() end) or "?" end

local cfg = {enabled = "1", journal = "1", guest_rewards = "0", guest_progress = "0", host_publish = "0", solo_as_guest = "0", guest_save = "1", progress_save = "1"}
local f = io.open(MOD_DIR .. "\\config.txt", "r")
if f then
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*([%w_]+)")
        if k then cfg[k] = v end
    end
    f:close()
end
if cfg.enabled == "0" then log("disabled in config.txt"); return end

-- one line per event, tab-separated: time, role, kind, details
local function role()
    local gs = FindFirstOf("BP_AppGameState_C")
    local sm = FindFirstOf("AppSessionManager")
    if not valid(gs) then return "noworld" end
    local auth = try(function() return gs.Role end) == ROLE_AUTHORITY
    local multi = valid(sm) and try(function() return sm:IsOnlineMultiplay(gs) end)
    if not multi then return "solo" end
    return auth and "host" or "guest"
end
local function journal(kind, details)
    log(kind .. " " .. details)
    if cfg.journal == "0" then return end
    local j = io.open(MOD_DIR .. "\\journal.txt", "a")
    if j then j:write(os.date("%Y-%m-%d %H:%M:%S") .. "\t" .. role() .. "\t" .. kind .. "\t" .. details .. "\n"); j:close() end
end

-- any parameter as text: numbers and bools as is, FName/FString/FText through ToString, objects by name
local function text(v)
    if type(v) ~= "userdata" then return tostring(v) end
    return try(function() return v:ToString() end) or (valid(v) and name(v)) or "obj"
end
local function args(...)
    local out = {}
    for _, p in ipairs({...}) do out[#out + 1] = text(try(function() return p:get() end)) end
    return table.concat(out, ", ")
end

-- a reward array as "Item xCount; ...". Field names from the Dumper-7 SDK (RoeanAigis/CodeVein-SDK, UE 4.18.3):
-- FBossAreaReward { ItemArticle, ItemCount, DegenerationType }, FBossAreaCooperativePlayReward { RewardArticle, Count }.
local function rewards(arr, itemField, countField)
    if arr == nil then return "nil" end
    local out = {}
    local ok, err = pcall(function()
        arr:ForEach(function(_, e)
            local r = e:get()
            local item = try(function() return r[itemField] end)
            local count = try(function() return r[countField] end)
            out[#out + 1] = (valid(item) and name(item) or "?") .. " x" .. tostring(count or "?")
        end)
    end)
    if not ok then return "unreadable (" .. tostring(err):sub(1, 80) .. ")" end
    return #out == 0 and "empty" or table.concat(out, "; ")
end

local hooked = {}
local function hook(path, fn)
    local ok, err = pcall(function() RegisterHook(path, fn) end)
    hooked[#hooked + 1] = path:match("[^.]+$") .. (ok and " ok" or " FAILED")
    if not ok then log("hook " .. path .. " FAILED " .. tostring(err):sub(1, 90)) end
end

-- Main story line (main_progress.txt, from DT_ProgressSymbol's MainProgress rows): position = last true symbol.
local line, lineIndex = {}, {}
local lf = io.open(MOD_DIR .. "\\main_progress.txt", "r")
if lf then
    for l in lf:lines() do
        local row, sym = l:match("^([^#\t]+)\t(%S+)")
        if sym then line[#line + 1] = {row = row, sym = sym}; lineIndex[sym] = #line end
    end
    lf:close()
end
local function saveManager() return StaticFindObject("/Script/Extensions.Default__AppSaveManager") end
local function helper() return StaticFindObject("/Script/Extensions.Default__CharacterHelper") end
local function currentPosition()
    local sm, ctx = saveManager(), FindFirstOf("BP_AppGameState_C")
    if not (valid(sm) and valid(ctx)) then return nil end
    local pos, gap = 0, nil
    for i, e in ipairs(line) do
        if try(function() return sm:CheckGameProgress(e.sym, ctx) end) then
            if pos < i - 1 and not gap then gap = line[pos + 1].sym .. " false before " .. e.sym end
            pos = i
        end
    end
    return pos, gap
end
local function localPawn()
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if try(function() return pc:IsLocalPlayerController() end) then
            local p = try(function() return pc.Pawn end)
            if valid(p) then return p end
        end
    end
end

-- Save backup, once per game run, before the first write. Copies every .sav under SaveGames (byte for byte, with io)
-- to backups\<time>\ in the mod folder. Any failure means no backup, and then nothing is written.
local backupDone = nil
-- (11-27) CoopNative makes this backup at game start without console windows (the dir / mkdir below each flashed one) and leaves
-- plugins\CoopNative.savebackup = "ok <files> <unix time> <dest>". It counts only when written during this game run (os.clock is
-- the time since the game started); otherwise the old way below runs.
local function nativeBackup()
    local w64 = MOD_DIR:match("^(.*)[/\\]ue4ss[/\\]Mods[/\\]")
    local f = w64 and io.open(w64 .. "\\plugins\\CoopNative.savebackup", "r")
    if not f then return false end
    local l = f:read("*l") or ""; f:close()
    local n, at, dest = l:match("^ok (%d+) (%d+) (.+)$")
    if not n or tonumber(at) < os.time() - os.clock() - 10 then return false end
    journal("BACKUP", n .. " save files -> " .. dest .. " (CoopNative, at game start)")
    return true
end
-- (11-29) the fallback asks the game for its Saved folder (KismetSystemLibrary:GetProjectSavedDirectory) instead of building the
-- path itself; a relative answer is taken from the game's Win64 folder. No .sav there = no backup = nothing written, as before.
local function gameSaveGamesDir()
    local k = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not valid(k) then return nil end
    local r = try(function() return k:GetProjectSavedDirectory() end)
    local d = type(r) == "string" and r or (r and try(function() return r:ToString() end)) or nil
    if not d or d == "" then return nil end
    d = d:gsub("/", "\\")
    if not d:match("^%a:\\") and not d:match("^\\\\") then
        local w64 = MOD_DIR:match("^(.*)[/\\]ue4ss[/\\]Mods[/\\]")
        if not w64 then return nil end
        d = w64 .. "\\" .. d
    end
    if d:sub(-1) ~= "\\" then d = d .. "\\" end
    return d .. "SaveGames"
end
local function ensureBackup()
    if backupDone ~= nil then return backupDone end
    if nativeBackup() then backupDone = true; return true end
    backupDone = false
    local root = gameSaveGamesDir()
    if not root then journal("BACKUP", "FAILED, nothing will be written: the game did not name its Saved folder"); return false end
    local dest = MOD_DIR .. "\\backups\\" .. os.date("%Y%m%d-%H%M%S")
    local ok, err = pcall(function()
        local list = assert(io.popen('dir /b /s "' .. root .. '\\*.sav"'))
        local files = {}
        for p in list:lines() do files[#files + 1] = p end
        list:close()
        assert(#files > 0, "no .sav under " .. root)
        local made = {}
        for _, p in ipairs(files) do
            local rel = p:sub(#root + 2)
            local dir = (dest .. "\\" .. rel):match("^(.*)\\[^\\]+$")
            if not made[dir] then made[dir] = true; os.execute('mkdir "' .. dir .. '" 2>nul') end
            local i = assert(io.open(p, "rb")); local data = i:read("a"); i:close()
            local o = assert(io.open(dest .. "\\" .. rel, "wb")); o:write(data); o:close()
            local c = assert(io.open(dest .. "\\" .. rel, "rb")); local back = c:read("a"); c:close()
            assert(#back == #data, "copy size differs for " .. rel)
        end
        journal("BACKUP", #files .. " save files -> " .. dest)
    end)
    if not ok then journal("BACKUP", "FAILED, nothing will be written: " .. tostring(err):sub(1, 160)) end
    backupDone = ok
    return ok
end

-- Ledger of rewards already given, one "defeatSymbol|article" per line, so a boss with two phases (two multicasts) or a
-- second kill gives its rewards once. It is per installation, not per save slot.
local ledger = {}
local lg = io.open(MOD_DIR .. "\\ledger.txt", "r")
if lg then for l in lg:lines() do ledger[l] = true end; lg:close() end
local function remember(key)
    ledger[key] = true
    local w = io.open(MOD_DIR .. "\\ledger.txt", "a"); if w then w:write(key .. "\n"); w:close() end
end

local function isGuestSide()
    local r = role()
    return r == "guest" or (r == "solo" and cfg.solo_as_guest == "1")
end

-- Guest save (2026-11-28 two-PC session): the guest closed his game 7 min after getting the boss weapon and his story
-- position, before the game had saved, and both were gone at his next start while ledger.txt still said "given". Every write
-- below now asks for the game's own save a few seconds later (AppSaveManager:SaveASync on the slot GetContinueSlotIndex
-- returns, the loaded one; solo test 11-29: the slot file was rewritten in 0.3 s with the changed flag). guest_save=0 switches it off.
-- Own progress (2026-11-29 session): the guest played 10 min alone in Home Base (position 23 -> 27, talks with Louis and the
-- companions), the game wrote nothing in that time, and his game crashed while joining the host: all of it was lost. Any story
-- flag the game itself changes, in any role, now asks for the same save SAVE_DELAY_OWN seconds after the last change, so the
-- save is on disk before a join or a crash. progress_save=0 switches it off.
local SAVE_DELAY, SAVE_DELAY_OWN = 3, 10
local saveAt, saveWhy = nil, {}
local function requestSave(why, delay, key)
    if cfg[key or "guest_save"] == "0" then return end
    saveAt = os.time() + (delay or SAVE_DELAY)
    saveWhy[#saveWhy + 1] = why
end
local function saveIfAsked()
    if not saveAt or os.time() < saveAt then return end
    local p, sm = localPawn(), saveManager()
    if not (p and valid(sm)) then return end   -- loading or no character yet: try again on the next pass
    local slot = try(function() return sm:GetContinueSlotIndex(p) end)
    local ok, err = false, "no slot"
    if slot then ok, err = pcall(function() sm:SaveASync(p, slot) end) end
    journal("SAVE", string.format("after %s: slot %s %s", table.concat(saveWhy, ", "), tostring(slot),
        ok and "started" or ("FAILED " .. tostring(err):sub(1, 100))))
    saveAt, saveWhy = nil, {}
end

-- Step 2: the host's boss items for the guest. Weapons go through UpdateWeaponInventoryInfo, items through GainItem
-- (each tested on its own from a test-only helper on 2026-10-28).
local function giveRewards(area, defeat)
    local toGuest = try(function() return area.BossAreaRewardsToGuest:GetArrayNum() end) or 0
    if toGuest > 0 then journal("GUEST", defeat .. ": the game has its own guest rewards here, none added"); return end
    local p, h = localPawn(), helper()
    if not (p and valid(h)) then journal("GUEST", "no pawn, rewards skipped"); return end
    local entries = {}
    pcall(function()
        area.BossAreaRewards:ForEach(function(_, e)
            local r = e:get()
            entries[#entries + 1] = {article = try(function() return r.ItemArticle end), count = try(function() return r.ItemCount end) or 0,
                degeneration = try(function() return r.DegenerationType end) or 0}
        end)
    end)
    for _, e in ipairs(entries) do
        if valid(e.article) and e.count > 0 then
            local art = name(e.article)
            local key = defeat .. "|" .. art
            if ledger[key] then
                journal("GUEST", "already given: " .. key)
            elseif ensureBackup() then
                local cls = name(try(function() return e.article:GetClass() end))
                local ok, err
                if cls:find("Weapon", 1, true) then
                    ok, err = pcall(function() h:UpdateWeaponInventoryInfo(p, e.article, e.count, e.degeneration, 0, false) end)
                else
                    ok, err = pcall(function() return h:GainItem(p, e.article, e.count) end)
                end
                journal("GUEST", "give " .. art .. " x" .. e.count .. " (" .. cls .. ") " .. (ok and "ok" or ("FAILED " .. tostring(err):sub(1, 100))))
                if ok then remember(key); requestSave("reward " .. art) end
            end
        end
    end
end

-- Step 3: a symbol on the guest's story line (a boss's defeat symbol, or the host's position), only forward, only for
-- symbols on the main line.
local function moveProgress(symbol)
    local target = lineIndex[symbol]
    if not target then journal("GUEST", symbol .. " is not on the main story line, progress unchanged"); return end
    local pos = currentPosition()
    if not pos then journal("GUEST", "position unreadable, progress unchanged"); return end
    if pos >= target then journal("GUEST", string.format("position %d already at or past %s (%d)", pos, symbol, target)); return end
    if not ensureBackup() then return end
    local ctx = localPawn() or FindFirstOf("BP_AppGameState_C")
    local ok, err = pcall(function() saveManager():SetGameProgress(symbol, ctx, true) end)
    journal("GUEST", string.format("progress %d -> %s (%d) %s", pos, symbol, target, ok and "ok" or ("FAILED " .. tostring(err):sub(1, 100))))
    if ok then requestSave("progress " .. symbol) end
end

-- Story flags outside the main line (2026-11-03, two-PC test): after the host's boss kill and final cutscene, flags such as
-- Boss_St09_Suc (boss done: fog wall, NPCs), <map>.BP_CheckPoint_Boss (Mistle), Get_BreathBC (blood code) and
-- St09_Scenario1_FirstTime flipped on the host only; the position channel moves the main line alone. The host also publishes
-- every BoolMap flag that turns true (except IAF_* item pickups, which stay per player) with the marker "CoopProgress.flag";
-- the guest sets it with SetGameProgress(flag, ctx, true), only false -> true, after the same save backup.
local lastFlags, flagErr = nil, false
local fullApplied, reloadAt = 0, nil
local FLAG_MARKER = "CoopProgress.flag"
local function setFlag(flag)
    local cur = lastFlags and lastFlags["BoolMap:" .. flag]
    if cur == "true" then journal("GUEST", "flag " .. flag .. " already true"); return end
    if not ensureBackup() then return end
    local ctx = localPawn() or FindFirstOf("BP_AppGameState_C")
    local ok, err = pcall(function() saveManager():SetGameProgress(flag, ctx, true) end)
    journal("GUEST", "flag " .. flag .. " -> true " .. (ok and "ok" or ("FAILED " .. tostring(err):sub(1, 100))))
    if ok then reloadAt = os.time() + 3; requestSave("flag " .. flag) end
end

-- Full flag sync (2026-11-03, two-PC test: the flips during the session arrived, but older differences between the two saves
-- and the ValMap numbers were never synced; NPCs and the fog wall stayed). When a guest joins, the host sends its whole flag
-- state in batches of FULL_BATCH entries with the marker "CoopProgress.full": "B:<flag>" for every true BoolMap flag (no IAF_*
-- item pickups) and "V:<name>=<n>" for every non-zero ValMap value. The guest applies only what is ahead of his own state
-- (false -> true, a smaller number -> the host's), after the same save backup, then asks AScenarioProgressLoader to reload
-- the story-dependent world (ReloadProgress), so objects that read the flags when they were loaded can catch up.
local FULL_MARKER, FULL_BATCH = "CoopProgress.full", 40
local function applyFull(entries)
    local n = 0
    local ctx = localPawn() or FindFirstOf("BP_AppGameState_C")
    for _, e in ipairs(entries) do
        local b = e:match("^B:(.+)$")
        local vname, vval = e:match("^V:(.+)=(%-?%d+)$")
        if b and not b:find("^IAF_") and not b:find("^WAF_") and (not lastFlags or lastFlags["BoolMap:" .. b] ~= "true") then
            if not ensureBackup() then return end
            if pcall(function() saveManager():SetGameProgress(b, ctx, true) end) then n = n + 1 end
        elseif vname then
            local cur = tonumber(lastFlags and lastFlags["ValMap:" .. vname] or "0") or 0
            local want = tonumber(vval) or 0
            if want > cur then
                if not ensureBackup() then return end
                if pcall(function() saveManager():SetGameProgressInt(vname, ctx, want) end) then n = n + 1 end
            end
        end
    end
    fullApplied = fullApplied + n
    if n > 0 then
        journal("GUEST", "full sync batch: " .. n .. " of " .. #entries .. " entries applied (" .. fullApplied .. " so far)")
        reloadAt = os.time() + 3   -- after the last batch: reload the story-dependent world once
        requestSave("full sync")
    end
end
-- recording round (11-06): progress_reload=0 keeps this reload out of the picture; flag dumps on request from CoopProbe, for comparing the two PCs
local PLUGINS = MOD_DIR .. "\\..\\..\\..\\plugins\\"
local function iniHas(key)
    local f = io.open(PLUGINS .. "CoopNative.ini", "r"); if not f then return false end
    local s = f:read("*a") or ""; f:close()
    return s:find(key, 1, true) ~= nil
end
local function reloadWorldProgress()
    if not reloadAt or os.time() < reloadAt then return end
    reloadAt = nil
    if iniHas("progress_reload=0") then journal("GUEST", "world progress reload skipped (progress_reload=0)"); return end
    -- (11-29 15:20, codevein-coop hb8) at Home Base the reload rebuilt the guest's NPC layout with the host's newest story state in the
    -- middle of the visit (5 times; after e02300 the later layout: other NPCs, Louis and Yakumo moved, 18 -> 11 seats open), while the
    -- host's Home Base keeps the layout it loaded with, as in single player. hb_keep_layout=1: no reload at Home Base; the next load
    -- of a level reads the flags anyway.
    if iniHas("hb_keep_layout=1") then
        local fm = FindFirstOf("AppFieldManager")
        if valid(fm) and try(function() return fm:IsInHideout(fm) end) == true then
            journal("GUEST", "world progress reload skipped at Home Base (hb_keep_layout=1: it keeps the layout it loaded with, like the host's)")
            return
        end
    end
    local loaders = FindAllOf("ScenarioProgressLoader") or {}
    local done = 0
    for _, l in ipairs(loaders) do
        if valid(l) and pcall(function() l:ReloadProgress() end) then done = done + 1 end
    end
    journal("GUEST", "world progress reload: " .. done .. " of " .. #loaders .. " ScenarioProgressLoader(s); " .. fullApplied .. " entries applied in total")
end

-- Host -> guest story position, for progress outside boss kills. The host calls the game's own co-op symbol sync,
-- ScenarioPlayerComponent:MulticastSetSyncedSymbols(symbols, results), on its character, with the marker below first and
-- its position second. Solo test 2026-10-28: the call works from Lua, the hook reads both arrays, and it does not change
-- CheckGameProgress. Whether it reaches the guest's copy of the host's character is untested (needs two PCs).
local MARKER = "CoopProgress.pos"
local PUBLISH_S = 10
local function hostPublishes() return cfg.host_publish == "1" and (role() == "host" or (role() == "solo" and cfg.solo_as_guest == "1")) end
local lastPublished, lastPublishAt = nil, 0
local flagQueue = {}
local flagQueuedAt = {}
local function publishFlags(comp)
    while #flagQueue > 0 do
        local f = flagQueue[1]
        -- (11-29 22:35, story_mode=host) a new flag waits 1 s, so CoopProbe's conversation report (every 0.5 s) reaches the guest first
        if iniHas("story_mode=host") then
            flagQueuedAt[f] = flagQueuedAt[f] or os.clock()
            if os.clock() - flagQueuedAt[f] < 1.0 then return end
        end
        flagQueuedAt[f] = nil
        local ok, err = pcall(function() comp:MulticastSetSyncedSymbols({FLAG_MARKER, f}, {true, true}) end)
        if not ok then journal("HOST", "flag publish FAILED " .. tostring(err):sub(1, 100)); return end
        journal("HOST", "published flag " .. f)
        table.remove(flagQueue, 1)
    end
end
local fullQueue, guestCount = {}, 0
local function queueFullState()
    if not lastFlags then return false end
    local entries = {}
    for k, v in pairs(lastFlags) do
        local b = k:match("^BoolMap:(.+)$")
        local vn = k:match("^ValMap:(.+)$")
        if b and v == "true" and not b:find("^IAF_") and not b:find("^WAF_") then entries[#entries + 1] = "B:" .. b
        elseif vn and v ~= "0" and tonumber(v) then entries[#entries + 1] = "V:" .. vn .. "=" .. v end
    end
    table.sort(entries)
    for i = 1, #entries, FULL_BATCH do
        local batch = {FULL_MARKER}
        for j = i, math.min(i + FULL_BATCH - 1, #entries) do batch[#batch + 1] = entries[j] end
        fullQueue[#fullQueue + 1] = batch
    end
    journal("HOST", "full flag state queued for the guest: " .. #entries .. " entries in " .. #fullQueue .. " batch(es)")
    return true
end
local function remoteControllers()
    local n = 0
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if valid(pc) and try(function() return pc:IsLocalPlayerController() end) == false then n = n + 1 end
    end
    return n
end
local function publishFull(comp)
    -- a new guest -> send everything (once per join), one batch per publish tick
    local n = remoteControllers()
    if n > guestCount then
        if queueFullState() then guestCount = n end
    elseif n < guestCount then guestCount = n end
    local batch = table.remove(fullQueue, 1)
    if not batch then return end
    local results = {}
    for i = 1, #batch do results[i] = true end
    local ok, err = pcall(function() comp:MulticastSetSyncedSymbols(batch, results) end)
    if not ok then journal("HOST", "full sync batch FAILED " .. tostring(err):sub(1, 100)); table.insert(fullQueue, 1, batch) end
end
local function publishPosition()
    if not hostPublishes() then return end
    local pos = currentPosition()
    if not pos or pos == 0 then return end
    if pos == lastPublished and os.time() - lastPublishAt < 60 and #flagQueue == 0 and #fullQueue == 0 and remoteControllers() <= guestCount then return end   -- resend every minute for late joiners
    local p = localPawn()
    -- FindAllOf + GetOwner on every ScenarioPlayerComponent crashed UE4SS (null read at UE4SS.dll+0x2AED17) when a skip had just
    -- replaced characters: half-destroyed components are still listed (2026-11-03, host; same crash as codevein-coop's guest
    -- Mistle crashes). Take the component straight from our own character (BP_Player.ScenarioPlayer).
    local comp = valid(p) and try(function() return p.ScenarioPlayer end) or nil
    if not valid(comp) then return end
    publishFlags(comp)
    publishFull(comp)
    local ok, err = pcall(function() comp:MulticastSetSyncedSymbols({MARKER, line[pos].sym}, {true, true}) end)
    if ok then
        if pos ~= lastPublished then journal("HOST", "published position " .. pos .. " " .. line[pos].sym) end
        lastPublished, lastPublishAt = pos, os.time()
    else
        journal("HOST", "publish FAILED " .. tostring(err):sub(1, 100))
    end
end

-- Host decides the ending (2026-11-04). The Successor bosses end in Boss_StXX_Ret when every ReturnFlags vestige is broken, else in
-- Boss_StXX_Suc (memory map IsReturn; table by Rikka, #1). The host's game sets that flag in the step after the memory, which the
-- guest's game never runs, and BP hooks do not register on this UE4SS build. So the host works the result out at the kill and
-- sends the flag on the normal flag channel; the guest has it well before his final cutscene.
local RETURN_FLAGS = {Boss_St07 = {10, 13, 14, 15, 16}, Boss_St09 = {19, 20, 22, 23},
                      Boss_St11 = {25, 28, 29, 31, 32}, Boss_St12 = {34, 37, 38, 40, 41}}
local function hostEnding(defeat)
    local need = RETURN_FLAGS[defeat]
    if not need then return end
    -- the game's own question, the same one IsReturn asks; a plain call is safe (only hooking it froze the load, Rikka); the flag
    -- copy is the fallback
    local gs = FindFirstOf("BP_AppGameState_C")
    local ret, missing, source = true, {}, "game"
    for _, n in ipairs(need) do
        local sym = "IAF_BloodCrystal_BrokenNormal_" .. n
        local ok, v = pcall(function() return saveManager():CheckGameProgress(sym, gs) end)
        if not ok or type(v) ~= "boolean" then
            source = "copy"
            if not lastFlags then journal("HOST", "ending " .. defeat .. ": no answer for " .. sym .. " and no flag copy, nothing sent"); return end
            v = lastFlags["BoolMap:" .. sym] == "true"
        end
        if not v then ret = false; missing[#missing + 1] = n end
    end
    local flag = defeat .. (ret and "_Ret" or "_Suc")
    flagQueue[#flagQueue + 1] = flag
    journal("HOST", "ending " .. defeat .. " decided at the kill: " .. flag .. " (missing vestiges: " .. (#missing > 0 and table.concat(missing, " ") or "none") .. ", from the " .. source .. ")")
end

-- Boss kill. Runs on host and guest in co-op, and in solo play (solo tests, 2026-10-28), once per boss phase.
hook("/Script/Extensions.BossAreaBase:MulticastGainRewards", function(ctx, ...)
    local area = try(function() return ctx:get() end)
    if not valid(area) then journal("REWARDS", "area unreadable"); return end
    local defeat = text(try(function() return area.BossDefeatSymbol end))
    local last = try(function() return area:IsLastPhase() end)
    journal("REWARDS", string.format("area=%s id=%s defeat=%s lastPhase=%s host=[%s] guest=[%s] coopHost=[%s] coopGuest=[%s]",
        name(area), text(try(function() return area.BossAreaId end)), defeat, tostring(last),
        rewards(try(function() return area.BossAreaRewards end), "ItemArticle", "ItemCount"),
        rewards(try(function() return area.BossAreaRewardsToGuest end), "ItemArticle", "ItemCount"),
        rewards(try(function() return area.CooperativePlayRewardToHost end), "RewardArticle", "Count"),
        rewards(try(function() return area.CooperativePlayRewardToGuest end), "RewardArticle", "Count")))
    -- 2026-11-03 (Rikka, #1): the post-memory ending is chosen by the memory map's IsReturn: every ReturnFlags entry (the
    -- Successor's broken vestiges, IAF_BloodCrystal_BrokenNormal_*) true -> Boss_StXX_Ret, else Boss_StXX_Suc. Log those flags
    -- on both PCs at each boss phase, plus the _Ret/_Suc flags, to compare host and guest.
    if lastFlags then
        local broken, branch = {}, {}
        for k, v in pairs(lastFlags) do
            local n = k:match("^BoolMap:IAF_BloodCrystal_BrokenNormal_(%d+)$")
            if n then broken[#broken + 1] = {tonumber(n), v} end
            local b = k:match("^BoolMap:(Boss_St%d+_[RS][eu][tc])$")
            if b and b:find(tostring(defeat), 1, true) == 1 then branch[#branch + 1] = b .. "=" .. v end
        end
        table.sort(broken, function(x, y) return x[1] < y[1] end)
        local parts = {}
        for _, e in ipairs(broken) do parts[#parts + 1] = e[1] .. "=" .. e[2] end
        table.sort(branch)
        journal("VESTIGES", defeat .. " broken vestiges: " .. table.concat(parts, " ") .. " | " .. table.concat(branch, " "))
    end
    if hostPublishes() and last ~= false then
        local ok, err = pcall(hostEnding, tostring(defeat))
        if not ok then journal("HOST", "ending error: " .. tostring(err):sub(1, 120)) end
    end
    if not isGuestSide() or (cfg.guest_rewards ~= "1" and cfg.guest_progress ~= "1") then return end
    if last == false then journal("GUEST", defeat .. ": not the last phase, waiting"); return end
    if cfg.guest_rewards == "1" then
        local ok, err = pcall(giveRewards, area, defeat)
        if not ok then journal("GUEST", "rewards error: " .. tostring(err):sub(1, 120)) end
    end
    if cfg.guest_progress == "1" then
        local ok, err = pcall(moveProgress, defeat)
        if not ok then journal("GUEST", "progress error: " .. tostring(err):sub(1, 120)) end
        -- 2026-11-03: the host's <defeat>_Suc flips right before its final cutscene and reached the guest ~5 s later; when his
        -- final cutscene started first, his game chose the other ending. Set it here, at the kill, if his flag store has it.
        -- (the four Successor bosses: the host's decision arrives on the flag channel instead, see hostEnding)
        local suc = tostring(defeat) .. "_Suc"
        if not RETURN_FLAGS[tostring(defeat)] and lastFlags and lastFlags["BoolMap:" .. suc] ~= nil then
            local ok2, err2 = pcall(setFlag, suc)
            if not ok2 then journal("GUEST", "early " .. suc .. " error: " .. tostring(err2):sub(1, 120)) end
        end
    end
end)

-- Story flags. Hooks on the UAppSaveManager setters register but saw nothing while Boss_St07's flags changed (solo test
-- 2026-10-28): the game sets them natively. They stay as a cheap signal; the flag store itself is diffed below.
-- Removed 11-06: the game thread froze for good inside the UE4SS hook on SetGameProgressInt when the Blueprint closeness check ran on talking to an
-- NPC (host alone at 14:00, guest at 12:47, same stack). The flag diff below sees the changes anyway.

-- The game's own co-op symbol sync and Haze RPCs (SDK), logged to learn when vanilla uses them in a two-player session:
-- (11-29 22:00, story_mode=host) the conversation gate: while CoopProbe holds a story point of the host's for the guest to hear
-- himself (plugins\CoopProgress.hold exists), the host's flags and position are collected here instead of set, and applied in the order
-- they came once the file is gone (the position last, as the newest one; it implies the earlier main story points).
local heldQueue, heldLogged = {}, {}
-- (11-29 23:35) the hold file names each held story point and whether it is a main point ("<symbol>\t<npc>\tmain|flag"): a flag waits
-- only while that flag is held, the position only while a main point is held; everything else goes through as before
local function gateRead()
    local f = io.open(PLUGINS .. "CoopProgress.hold", "r")
    if not f then return nil end
    local s = f:read("*a") or ""; f:close()
    local held, main = {}, false
    for line in s:gmatch("[^\r\n]+") do
        local sym, kind = line:match("^([^\t]+)\t[^\t]*\t?(%a*)")
        if sym then held[sym] = true; if kind ~= "flag" then main = true end end
    end
    return next(held) and { held = held, main = main } or nil
end
local function gateHeld(kind, sym)
    local g = gateRead()
    if not g then return false end
    if kind == "pos" then return g.main end
    return g.held[sym] == true
end
local function gateQueue(kind, sym)
    if kind == "pos" then
        for i = #heldQueue, 1, -1 do if heldQueue[i].kind == "pos" then table.remove(heldQueue, i) end end
    else
        for _, e in ipairs(heldQueue) do if e.kind == kind and e.sym == sym then return end end
    end
    heldQueue[#heldQueue + 1] = { kind = kind, sym = sym }
    local key = kind .. ":" .. sym
    if not heldLogged[key] then heldLogged[key] = true; journal("GUEST", "held while the guest hears the host's conversation first: " .. key) end
end
-- (11-30 23:10) the guest's session ended while host conversations were still held for him: CoopProbe writes
-- plugins\CoopProgress.holddrop before it removes the hold file, and the collected host changes are dropped instead of applied
-- (he did not hear them; his own world keeps those conversations for him)
local function gateDropCheck()
    local p = PLUGINS .. "CoopProgress.holddrop"
    local f = io.open(p, "r")
    if not f then return false end
    f:close(); os.remove(p)
    local n = #heldQueue
    heldQueue, heldLogged = {}, {}
    journal("GUEST", "session over: " .. n .. " held story change(s) of the host dropped, not applied (not heard here)")
    return true
end
local function gateApply()
    if #heldQueue == 0 then return end
    local keep, done, pos = {}, 0, nil
    for _, e in ipairs(heldQueue) do
        if gateHeld(e.kind, e.sym) then keep[#keep + 1] = e
        elseif e.kind == "flag" then pcall(setFlag, e.sym); done = done + 1; heldLogged["flag:" .. e.sym] = nil
        else pos = e.sym; done = done + 1; heldLogged["pos:" .. e.sym] = nil end
    end
    heldQueue = keep
    if pos then pcall(moveProgress, pos) end
    if done > 0 then journal("GUEST", "released: " .. done .. " held story change(s) applied (position " .. tostring(pos) .. "), " .. #keep .. " still held") end
end
-- the guest asks with ServerSetSyncedSymbols, the host answers everyone with MulticastSetSyncedSymbols (symbols, results).
-- (11-06: ServerSetSyncedSymbols and the two FlowDiagram ones were logging only and are called from conversation scripts: see the freeze note above)
for _, fn in ipairs({"ScenarioPlayerComponent:MulticastSetSyncedSymbols",
                     "HumanContextComponent:Client_AddExp", "HumanContextComponent:Server_AddExp"}) do
    hook("/Script/Extensions." .. fn, function(ctx, ...)
        local parts = {}
        for _, p in ipairs({...}) do
            local v = try(function() return p:get() end)
            local list = {}
            if type(v) == "userdata" and pcall(function() v:ForEach(function(_, e) list[#list + 1] = text(e:get()) end) end) and #list > 0 then
                parts[#parts + 1] = "[" .. table.concat(list, ",") .. "]"
            else
                parts[#parts + 1] = text(v)
            end
        end
        journal("SYNC", fn:match(":(.+)$") .. "(" .. table.concat(parts, "; ") .. ") on " .. name(try(function() return ctx:get() end)))
        -- the host's full flag state, published by publishFull() on the host's PC (on his join)
        if fn:find("MulticastSetSyncedSymbols", 1, true) and parts[1] and parts[1]:find("^%[" .. FULL_MARKER:gsub("%.", "%%.") .. ",")
           and isGuestSide() and cfg.guest_progress == "1" then
            local entries = {}
            for e in parts[1]:sub(2, -2):gmatch("[^,]+") do entries[#entries + 1] = e end
            table.remove(entries, 1)   -- the marker
            local ok, err = pcall(applyFull, entries)
            if not ok then journal("GUEST", "full sync error: " .. tostring(err):sub(1, 120)) end
        end
        -- a host flag, published by publishFlags() on the host's PC
        if fn:find("MulticastSetSyncedSymbols", 1, true) and parts[1] and parts[1]:find("^%[" .. FLAG_MARKER:gsub("%.", "%%.") .. ",")
           and isGuestSide() and cfg.guest_progress == "1" then
            local fl = parts[1]:match("^%[[^,]+,([^%]]+)%]")
            if fl and iniHas("story_mode=host") and gateHeld("flag", fl) then gateQueue("flag", fl); fl = nil end
            if fl then
                local ok, err = pcall(setFlag, fl)
                if not ok then journal("GUEST", "host flag error: " .. tostring(err):sub(1, 120)) end
            end
        end
        -- the host's position, published by publishPosition() on the host's PC
        if fn:find("MulticastSetSyncedSymbols", 1, true) and parts[1] and parts[1]:find("^%[" .. MARKER:gsub("%.", "%%.") .. ",")
           and isGuestSide() and cfg.guest_progress == "1" then
            local sym = parts[1]:match("^%[[^,]+,([^,%]]+)")
            if sym and iniHas("story_mode=host") and gateHeld("pos", sym) then gateQueue("pos", sym); sym = nil end
            if sym then
                local ok, err = pcall(moveProgress, sym)
                if not ok then journal("GUEST", "host position error: " .. tostring(err):sub(1, 120)) end
            end
        end
    end)
end

-- The flag store (SDK): UGameProgressFlagTable { TMap<FString,int32> ValMap; TMap<FString,bool> BoolMap; ... }.
-- Every DIFF_S seconds the two maps are read and every change since the last read is journaled as FLAG lines.
local DIFF_S = 2
local function readFlags()
    local t = FindFirstOf("GameProgressFlagTable")
    if not valid(t) then return nil end
    local flags = {}
    for _, m in ipairs({"BoolMap", "ValMap"}) do
        local ok = pcall(function()
            t[m]:ForEach(function(k, v) flags[m .. ":" .. text(k:get())] = text(v:get()) end)
        end)
        if not ok then return nil end
    end
    return flags
end
local function flagDump()
    local p = PLUGINS .. "CoopProgress.dump"
    local f = io.open(p, "r"); if not f then return end
    local why = f:read("*l") or "?"; f:close(); os.remove(p)
    local now = readFlags()
    if not now then log("rec flags (" .. why .. "): store unreadable"); return end
    local list, h = {}, 5381
    for k, v in pairs(now) do
        local b, vn = k:match("^BoolMap:(.+)$"), k:match("^ValMap:(.+)$")
        if b and v == "true" then list[#list + 1] = "B:" .. b
        elseif vn and v ~= "0" then list[#list + 1] = "V:" .. vn .. "=" .. v end
    end
    table.sort(list)
    for _, e in ipairs(list) do
        if not e:find("^B:IAF_") and not e:find("^B:WAF_") then
            for i = 1, #e do h = (h * 33 + e:byte(i)) % 4294967296 end
        end
    end
    log(string.format("rec flags (%s): %d entries, story hash %08X", why, #list, h))
    for i = 1, #list, 40 do log("rec flags: " .. table.concat(list, " ", i, math.min(i + 39, #list))) end
end
local function diffFlags()
    local now = readFlags()
    if not now then
        if not flagErr then flagErr = true; log("flag store unreadable (not loaded yet, or TMap reads unsupported)") end
        return
    end
    flagErr = false
    -- loading a save fills the store at once (219 FLAG lines on the second solo test): a jump in size is a new baseline
    local count, lastCount = 0, 0
    for _ in pairs(now) do count = count + 1 end
    if lastFlags then for _ in pairs(lastFlags) do lastCount = lastCount + 1 end end
    if lastFlags and math.abs(count - lastCount) > 50 then
        log("flag store changed size " .. lastCount .. " -> " .. count .. " (save loaded?): new baseline, no diff")
        lastFlags = now
        return
    end
    if lastFlags then
        -- the keys exist from the title screen on, so loading a save changes values, not the size: a burst of
        -- changes in one read is a load (third solo test), journaled as one line
        local changes = {}
        for k, v in pairs(now) do
            if lastFlags[k] ~= v then changes[#changes + 1] = k .. " " .. tostring(lastFlags[k]) .. " -> " .. v end
        end
        for k, v in pairs(lastFlags) do
            if now[k] == nil then changes[#changes + 1] = k .. " " .. v .. " -> removed" end
        end
        if #changes > 50 then
            journal("LOAD", #changes .. " flag changes at once: new baseline")
        else
            for _, c in ipairs(changes) do journal("FLAG", c) end
            if #changes > 0 then requestSave(#changes .. " flag change(s)", SAVE_DELAY_OWN, "progress_save") end
            if hostPublishes() then
                for k, v in pairs(now) do
                    local fl = k:match("^BoolMap:(.+)$")
                    if fl and v == "true" and lastFlags[k] == "false" and not fl:find("^IAF_") and not fl:find("^WAF_") then flagQueue[#flagQueue + 1] = fl end
                end
            end
        end
    else
        log("flag store read: " .. count .. " entries")
    end
    lastFlags = now
end
-- Main story position. The MainProgress symbols are not in the two maps; CheckGameProgress reads them as one position on
-- an ordered line (solo tests: setting Reached_St07_Boss also made Vol_St07_A and SubBoss_St07 true). A true symbol after
-- a false one is reported, since it would break the one-position model.
local lastPos, gapReported = nil, false
local function position()
    if #line == 0 then return end
    local pos, gap = currentPosition()
    if not pos then return end
    if gap and not gapReported then gapReported = true; journal("GAP", gap) end
    if pos ~= lastPos then
        local e = line[pos]
        journal("POSITION", string.format("%d/%d %s", pos, #line, e and (e.row .. ":" .. e.sym) or "start"))
        lastPos = pos
    end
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
    local f = io.open(PLUGINS .. "CoopNative.ini", "r")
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
coopLoopGT(DIFF_S * 1000, function()
        pcall(gateDropCheck)
        if #heldQueue > 0 then pcall(gateApply) end
        if backupDone == nil and isGuestSide() and (cfg.guest_progress == "1" or cfg.guest_rewards == "1") and localPawn() then
            local t0 = os.clock()
            pcall(ensureBackup)
            log(string.format("save backup made right after loading (%.2f s), before any write", os.clock() - t0))
        end
        local ok, err = pcall(diffFlags)
        if not ok then log("flag diff error: " .. tostring(err):sub(1, 120)) end
        ok, err = pcall(position)
        if not ok then log("position error: " .. tostring(err):sub(1, 120)) end
        ok, err = pcall(reloadWorldProgress)
        if not ok then log("reload error: " .. tostring(err):sub(1, 120)) end
        ok, err = pcall(saveIfAsked)
        if not ok then log("save error: " .. tostring(err):sub(1, 120)) end
        ok, err = pcall(flagDump)
        if not ok then log("flag dump error: " .. tostring(err):sub(1, 120)) end
        -- while full-sync batches or flags are queued, publish every DIFF_S instead of every PUBLISH_S
        if os.time() % PUBLISH_S < DIFF_S or #fullQueue > 0 or #flagQueue > 0 then
            ok, err = pcall(publishPosition)
            if not ok then log("publish error: " .. tostring(err):sub(1, 120)) end
        end
end)

log("loaded from " .. MOD_DIR .. " | hooks: " .. table.concat(hooked, ", "))
