-- (2027-01-01) a simulated second guest: a PlayerController without a connection on the host's PC. The game counts it as a remote player
-- (own PlayerState, own character from the game's own spawn), every message to it goes nowhere. Host only.
if not valid(simG) then
local pc = localPC(); local real
for _, c in ipairs(voteGuests()) do real = c end
local st = StaticFindObject("/Script/Engine.Default__GameplayStatics")
local t = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = me():K2_GetActorLocation(), Scale3D = { X = 1, Y = 1, Z = 1 } }
t.Translation = { X = t.Translation.X, Y = t.Translation.Y, Z = t.Translation.Z }
local a = st:BeginDeferredActorSpawnFromClass(pc, real:GetClass(), t, 1, nil)
if not valid(a) then return "no controller" end
simG = st:FinishSpawningActor(a, t)
print("controller " .. name(simG) .. ", local " .. tostring(simG:IsLocalController()) .. ", player state " .. tostring(valid(simG.PlayerState) and name(simG.PlayerState)))
if valid(simG.PlayerState) then pcall(function() simG.PlayerState.PlayerName = "SimGuest" end) end
vmCmd("simguest 1")   -- from here on CoopNative keeps the real guest's starting data: he gets a new character first
local m = me(); local p, r = m:K2_GetActorLocation(), m:K2_GetActorRotation()
psSpawn(pc, real, { X = p.X - 150, Y = p.Y + 150, Z = p.Z + 10 }, { Pitch = 0, Yaw = r.Yaw, Roll = 0 }, false, true, "real guest again")
psSpawn(pc, simG, { X = p.X - 150, Y = p.Y - 150, Z = p.Z + 10 }, { Pitch = 0, Yaw = r.Yaw, Roll = 0 }, false, true, "simulated guest")
end
-- (2027-01-01) the simulated second guest's autopilot (after simguest.lua; host): stats again on every new character, stays beside the real
-- guest (teleport, only while both live and he is > 600 away), and the real guest's answers to every gate count for him too.
simP = { at = 0 }; local r = simP
local h = StaticFindObject("/Script/Extensions.Default__CharacterHelper")
coopLoopGT(200, function()
  if simP ~= r or not valid(simG) then return end
  local now = os.clock(); local real
  for _, c in ipairs(voteGuests()) do if c:GetAddress() ~= simG:GetAddress() then real = c end end
  if not real then return end
  local rk, sk = ptKeyOf(real), ptKeyOf(simG)
  for kind, t in pairs(ptRep) do if t[rk] ~= t[sk] then t[sk] = t[rk]; pcall(ptView, kind) end end
  local p = try(function() return simG.Pawn end)
  local q = try(function() return real.Pawn end)
  local pn = valid(p) and name(p) or "none"
  if pn ~= r.pn then r.pn = pn; if pn:find("BP_Player", 1, true) then vmCmd(string.format("simguest 1 %X", p:GetAddress())) end; r.newAt = now; r.stats = false; log("sim guest: character now " .. pn) end
  if not valid(p) or not pn:find("BP_Player", 1, true) then return end
  -- the starting data his own game would send for a new character: the character itself (the game's own call 0x1409EC150), weapon and
  -- blood veil (empty: no gear), level and blood code (sent empty: CoopNative puts in
  -- the real guest's last ones), the look (the game's own 0x140485360)
  if r.synced ~= pn and now - r.newAt > 0.4 then r.synced = pn
    local pa = p:GetAddress(); vmCmd(string.format("ncall 1409EC150 %X %X", pa, pa + 0xB80)); local sent = {}
    for _, c in ipairs(p:GetComponentsByClass(StaticFindObject("/Script/Extensions.AppActorComponent")) or {}) do
      local cc = try(function() return c:get() end) or c; local cl = valid(cc) and cc:GetClass():GetFName():ToString() or ""
      local ok
      if cl == "WeaponComponent" then ok = pcall(function() cc:ServerCustomInitialDataSync({ Inventory = {}, MainEquipmentSlot = 0 }) end)
      elseif cl == "JinkakuComponent" then ok = pcall(function() cc:ServerCustomInitialDataSync({ Inventory = {} }) end)
      elseif cl == "AvatarCustomizeComponent" then r.look = { a = cc:GetAddress(), at = now + 1.2, pn = pn }; ok = true
      elseif cl == "HumanContextComponent" or cl == "BloodCodeComponent" then
        ok = pcall(function() cc:ServerInitialDataSync({ IntegerList = {} }) end) end
      if ok ~= nil then sent[#sent + 1] = cl .. (ok and "" or " FAILED") end
    end
    log("sim guest: starting data sent for " .. pn .. ": " .. table.concat(sent, ", "))
  end
  if r.look and now >= r.look.at then   -- the look last: its handler reads the blood code part (crash 20:47)
    if r.look.pn == pn then vmCmd(string.format("ncall 140485360 %X", r.look.a)) end; r.look = nil
  end
  if not r.stats and now - r.newAt > 1 and valid(me()) then
    local mx = h:GetMaxHealth(me())
    if mx and mx > 0 then r.stats = true
      for _, c in ipairs(FindAllOf("BloodCodeComponent") or {}) do if valid(c) and try(function() return c:GetOwner():GetAddress() end) == p:GetAddress() then
        for _, c2 in ipairs(FindAllOf("BloodCodeComponent")) do if valid(c2) and try(function() return c2:GetOwner():GetAddress() end) == me():GetAddress() then pcall(function() c:Multicast_EquipBloodCode(c2.CurrentBloodCodeArticle) end) end end end end
      pcall(function() h:SetDefaultMaxHealth(p, mx) end); pcall(function() p.HumanContext:Multicast_SyncTotalMaxHealth(mx) end); pcall(function() h:SetHealth(p, mx) end)
      log(string.format("sim guest: stats set on %s: %.0f of %.0f", pn, h:GetHealth(p), h:GetMaxHealth(p)))
    end
  end
  -- a player's own game notices that his health is gone and reports his fall: 3.5 s (nobody revived him) later he is down for good
  if r.stats and (h:GetHealth(p) or 1) <= 0 and h:IsDeath(p) ~= true and h:IsDying(p) ~= true then
    r.zeroAt = r.zeroAt or now
    if now - r.zeroAt > 3.5 then r.zeroAt = now; log("sim guest: " .. pn .. " falls for good -> " .. tostring(try(function() return h:RequestTryExecuteDeath(p, p, 0, false, true) end))) end
  else r.zeroAt = nil end
  local st = h:IsDeath(p) == true and "dead" or h:IsDying(p) == true and "dying" or "up"
  if st ~= r.st then r.st = st; log("sim guest: " .. pn .. " " .. st .. " (health " .. tostring(math.floor(h:GetHealth(p) or -1)) .. ")") end
  if st == "up" and valid(q) and name(q):find("BP_Player", 1, true) and h:IsDeath(q) ~= true and now - r.at > 1.5 then
    local a, b = p:K2_GetActorLocation(), q:K2_GetActorLocation()
    local d = math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
    if d > 600 then r.at = now; pcall(function() p:K2_SetActorLocation({ X = b.X + 60, Y = b.Y - 120, Z = b.Z + 20 }, false, {}, true) end); log(string.format("sim guest: %.0f away -> beside the real guest", d)) end
  end
end)
return "autopilot on"
