--[[
    营地 (PlaceId 70977185278486) — 客户端测试菜单
    ------------------------------------------------------------------
    结构:
      1) 框架地基   : __namecall 拦截层, 掐断 AuraFarm 上报通道
      2) 单位层     : Unit 标签 / Humanoid / 队伍 / 状态属性
      3) ESP        : Drawing 方框 / 名字 / 血条 / 距离 / 追踪线 / 状态
      4) 强锁       : camLock + aimTarget + RE.Champions.* CFrame 重写
      5) 资源       : Workspace.cdr 冷却削减 + energyMods 回复倍率
      6) UI         : Project UAI UI LIB
    ------------------------------------------------------------------
    游戏底层要点(实测):
      * 客户端权威伤害: RE.DamageRequest(buffer(attackId u16), st, attackerCF, misc..., 目标...)
        服务器用 AttackIds 表校验, 回发 CheckAttack 确认; 未知 id -> AuraFarm("invalid attack")
      * 反作弊上报: AuraFarm 写 Debounce.mogged, 下一次任意 remote 调用时以
        buffer("mog"), buffer(msg), buffer(arg) 前缀夹带; 10s 内没夹带则单独 RE.Mog:FireServer
      * 瞄准: RunService.AimAssist 读 Variables.aimTarget + Debounce.camLock/aimAssist
        RunService.CustomLock 让角色朝向目标, RunService.Cursor 把准星贴到角色上方
      * 冷却: Client.Cooldown.Wait 读 Workspace:GetAttribute("cdr"), 纯客户端计时
      * 能量: 0.1.Funcs.EnergyRegen 每 0.1s 调 AddEnergy(dt*50*(1+ΣenergyMods))
]]

local Players    = game:GetService("Players")
local RS         = game:GetService("ReplicatedStorage")
local CS         = game:GetService("CollectionService")
local WS         = game:GetService("Workspace")
local RunService = game:GetService("RunService")

local LP = Players.LocalPlayer
local PS = LP:WaitForChild("PlayerScripts")

local Deb = require(PS:WaitForChild("Debounce"))
local Var = require(PS:WaitForChild("Variables"))

local Util      = RS:WaitForChild("Util")
local GetEnemies = require(Util:WaitForChild("GetEnemies"))
local IsInvis    = require(Util:WaitForChild("IsInvis"))

local Client   = PS:WaitForChild("Client")
local Cooldown = require(Client:WaitForChild("Cooldown"))
local AddEnergy = require(Client:WaitForChild("AddEnergy"))

local RE           = RS:WaitForChild("RE")
local Mog          = RE:WaitForChild("Mog")
local ChampionsRE  = RE:WaitForChild("Champions")

local TeleportService = game:GetService("TeleportService")
local ScriptContext   = game:GetService("ScriptContext")
local HttpService     = game:GetService("HttpService")

-- =====================================================================
-- 配置
-- =====================================================================
local cfg = {
	esp = false,
	box = true, name = true, health = true, distance = true,
	tracer = true, headDot = true, status = true, chams = false,
	teammates = true, npcs = true, maxDist = 600,

	colorEnemy = Color3.fromRGB(255, 72, 72),
	colorTeam  = Color3.fromRGB(96, 255, 140),
	colorSelf  = Color3.fromRGB(96, 176, 255),
	colorNpc   = Color3.fromRGB(255, 208, 96),
	colorAim   = Color3.fromRGB(255, 255, 255),

	aim = false,
	aimMode = "crosshair",   -- crosshair | nearest
	fov = 260,
	aimDist = 450,
	lead = 0.08,

	cdr = false, cdrAmount = 1.0, forceCast = true,
	energy = false, energyMult = 6,
	ult = false, ultRate = 30,
	noEnergy = false, noJump = false,
	autoRejoin = true,
	rejoinOnCharLoss = false,

	blockMog = true, stripMog = true,
}

local orig = {
	camLock = Deb.camLock,
	aimAssist = Deb.aimAssist,
	aimAssistStrength = Var.aimAssistStrength,
}

local aim = { target = nil, active = false }
local stats = { blocked = 0, stripped = 0, rewritten = 0, lastRewrite = nil, lastStrip = nil }

-- =====================================================================
-- 1) 框架地基 — 反作弊上报拦截
-- =====================================================================
-- AuraFarm 的两条上报路径都走 __namecall 的 FireServer/InvokeServer:
--   a) 夹带: 首参是 buffer("mog") 的三元前缀
--   b) 直发: RE.Mog:FireServer(buffer(msg), buffer(arg))
-- 掐掉 a 的前缀 + 丢弃 b, 服务器就永远收不到 "invalid attack" / "cd mod" / "false energy"。

local function isMogBuffer(v)
	if typeof(v) ~= "buffer" then return false end
	if buffer.len(v) ~= 3 then return false end
	return buffer.readu8(v, 0) == 109 and buffer.readu8(v, 1) == 111 and buffer.readu8(v, 2) == 103
end

local oldNamecall
local ourHook
local hooked = false

local function installHook()
	if hooked then return true end
	local ok, err = pcall(function()
		local mt = getrawmetatable(game)
		oldNamecall = mt.__namecall
		setreadonly(mt, false)
		ourHook = newcclosure(function(self, ...)
			local method = getnamecallmethod()
			if method == "FireServer" or method == "InvokeServer" then
				local n = select("#", ...)
				if n > 0 then
					local first = ...

					-- b) 直发上报
					if self == Mog and cfg.blockMog then
						stats.blocked = stats.blocked + 1
						return
					end

					-- a) 夹带前缀
					if cfg.stripMog and isMogBuffer(first) then
						stats.stripped = stats.stripped + 1
						if n <= 3 then return end
						local packed = table.pack(...)
						local out = table.create(n - 3)
						for i = 4, n do out[i - 3] = packed[i] end
						stats.lastStrip = out
						return oldNamecall(self, table.unpack(out, 1, n - 3))
					end

					-- 4) 强锁: 重写 RE.Champions.* 的 CFrame 朝向锁定目标
					if aim.active and aim.target and typeof(first) == "CFrame" then
						local parent = self.Parent
						if parent and parent.Parent == ChampionsRE then
							local tp = aim.target.PrimaryPart
							if tp then
								local packed = table.pack(...)
								local aimAt = tp.Position + tp.AssemblyLinearVelocity * cfg.lead
								packed[1] = CFrame.new(first.Position, aimAt)
								stats.rewritten = stats.rewritten + 1
								stats.lastRewrite = packed[1]
								return oldNamecall(self, table.unpack(packed, 1, n))
							end
						end
					end
				end
			end
			return oldNamecall(self, ...)
		end)
		setreadonly(mt, true)
		hooked = true
	end)
	return ok, err
end

local function removeHook()
	if not hooked then return end
	pcall(function()
		local mt = getrawmetatable(game)
		setreadonly(mt, false)
		-- 只恢复自己装的那一层, 不踩后装的
		if mt.__namecall == ourHook then mt.__namecall = oldNamecall end
		setreadonly(mt, true)
	end)
	hooked = false
end

-- AuraFarm 的死循环陷阱: mogged 存在但 [1]/[2]/[3] 不全时, 它会 while true do for 1..1e9 end
local function guardMogged()
	local m = Deb.mogged
	if m ~= nil and (type(m) ~= "table" or not (m[1] and m[2] and m[3])) then
		Deb.mogged = nil
	end
end

-- 拦截层完整性: 被别的脚本覆盖就重装
local function integrityTick()
	if not hooked then return end
	local ok, mt = pcall(getrawmetatable, game)
	if ok and mt.__namecall ~= ourHook then
		removeHook()
		installHook()
	end
end

-- 反作弊 remote 扫描
local AC_WORDS = { "anti", "check", "verify", "report", "mog", "flag", "ban", "kick", "detect", "guard" }
local function scanRemotes()
	local found = {}
	for _, d in RE:GetDescendants() do
		if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") then
			local low = d.Name:lower()
			for _, w in AC_WORDS do
				if string.find(low, w, 1, true) then
					found[#found + 1] = d:GetFullName()
					break
				end
			end
		end
	end
	return found
end

-- 调试探针: 客户端实例, 不复制, 供外部读取状态
for _, c in game:GetChildren() do
	if c.Name == "__camp_debug" then c:Destroy() end
end
local dbg = Instance.new("Folder")
dbg.Name = "__camp_debug"
dbg.Parent = game

-- =====================================================================
-- 2) 防闪退 / 断线重进
-- =====================================================================
local crash = {
	rejoining = false,
	lastRejoin = 0,
	attempts = 0,
	reason = "",
	errors = 0,
	lastError = "",
	charLostAt = nil,
	hadCharacter = false,
	lastBeat = os.clock(),
	maxGap = 0,
}

local REJOIN_COOLDOWN = 30
local CHAR_GRACE = 25

ScriptContext.Error:Connect(function(msg)
	crash.errors = crash.errors + 1
	crash.lastError = string.sub(tostring(msg), 1, 140)
end)

local function canRejoin()
	if crash.rejoining then return false end
	local last = math.max(crash.lastRejoin, game:GetAttribute("__lastRejoin") or 0)
	if os.time() - last < REJOIN_COOLDOWN then return false end
	return true
end

local function rejoin(reason)
	if not canRejoin() then return false end
	crash.rejoining = true
	crash.lastRejoin = os.time()
	crash.attempts = crash.attempts + 1
	crash.reason = reason or ""
	crash.charLostAt = nil
	game:SetAttribute("__lastRejoin", os.time())
	local ok = pcall(function()
		TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, LP)
	end)
	if not ok then
		pcall(function() TeleportService:Teleport(game.PlaceId, LP) end)
	end
	task.delay(6, function() crash.rejoining = false end)
	return true
end

local function crashTick()
	local now = os.clock()
	local gap = now - crash.lastBeat
	if gap > crash.maxGap then crash.maxGap = gap end
	crash.lastBeat = now

	if not cfg.autoRejoin then return end

	if LP.Character then
		crash.hadCharacter = true
		crash.charLostAt = nil
		return
	end

	if not LP.Parent then
		rejoin("disconnected")
		return
	end

	if not crash.hadCharacter then return end
	if not cfg.rejoinOnCharLoss then return end
	if not crash.charLostAt then
		crash.charLostAt = now
		return
	end
	if now - crash.charLostAt > CHAR_GRACE then
		rejoin("character lost")
	end
end

-- 配置持久化
local CFG_FILE = "camp_menu_cfg.json"
local function saveCfg()
	local ok = pcall(function()
		local t = {}
		for k, v in cfg do
			if type(v) ~= "Color3" then t[k] = v end
		end
		writefile(CFG_FILE, HttpService:JSONEncode(t))
	end)
	return ok
end

local function loadCfg()
	if not (isfile and isfile(CFG_FILE)) then return false end
	local ok, data = pcall(function() return HttpService:JSONDecode(readfile(CFG_FILE)) end)
	if not ok or type(data) ~= "table" then return false end
	for k, v in data do
		if cfg[k] ~= nil and type(cfg[k]) == type(v) then cfg[k] = v end
	end
	return true
end

-- =====================================================================
-- 3) 单位层
-- =====================================================================
local function serverNow()
	local ok, v = pcall(function() return WS:GetServerTimeNow() end)
	if ok and type(v) == "number" then return v end
	return os.clock()
end

local function unitInfo(model)
	local hum = model:FindFirstChildOfClass("Humanoid")
	local root = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
	local head = model:FindFirstChild("Head")
	if not (hum and root and head) then return nil end
	if hum.Health <= 0 then return nil end
	if model:GetAttribute("Lobby") then return nil end
	local player = Players:GetPlayerFromCharacter(model)
	local isTeam = player and player.Team and player.Team == LP.Team
	return {
		model = model, hum = hum, root = root, head = head,
		player = player, isNpc = player == nil, isTeam = isTeam and true or false,
	}
end

-- =====================================================================
-- 3) ESP
-- =====================================================================
local espPool = {}
local FONT = Drawing.Fonts and Drawing.Fonts.Plex or 0

local function mk(class, props)
	local d = Drawing.new(class)
	for k, v in props do d[k] = v end
	return d
end

local function ensureEntry(model)
	local e = {
		box    = mk("Square", { Thickness = 1, Filled = false, Visible = false }),
		hpBg   = mk("Square", { Thickness = 1, Filled = true, Color = Color3.new(0, 0, 0), Visible = false }),
		hpFill = mk("Square", { Thickness = 1, Filled = true, Visible = false }),
		name   = mk("Text",   { Size = 13, Center = true, Outline = true, OutlineColor = Color3.new(0, 0, 0), Font = FONT, Visible = false }),
		dist   = mk("Text",   { Size = 12, Center = true, Outline = true, OutlineColor = Color3.new(0, 0, 0), Font = FONT, Visible = false }),
		stat   = mk("Text",   { Size = 11, Center = true, Outline = true, OutlineColor = Color3.new(0, 0, 0), Font = FONT, Visible = false }),
		tracer = mk("Line",   { Thickness = 1, Visible = false }),
		dot    = mk("Circle", { Thickness = 1, Filled = true, NumSides = 12, Visible = false }),
		cham   = nil,
	}
	espPool[model] = e
	return e
end

local function destroyEntry(model)
	local e = espPool[model]
	if not e then return end
	for _, d in { e.box, e.hpBg, e.hpFill, e.name, e.dist, e.stat, e.tracer, e.dot } do
		pcall(function() d:Remove() end)
	end
	if e.cham then pcall(function() e.cham:Destroy() end) end
	espPool[model] = nil
end

local function clearESP()
	for m in espPool do destroyEntry(m) end
end

local function unitColor(info)
	if info.isNpc then return cfg.colorNpc end
	if info.isTeam then return cfg.colorTeam end
	return cfg.colorEnemy
end

local function updateESP()
	if not cfg.esp then
		if next(espPool) then clearESP() end
		return
	end

	local cam = WS.CurrentCamera
	if not cam then return end
	local vp = cam.ViewportSize
	local char = LP.Character
	local now = serverNow()
	local seen = {}

	for _, model in CS:GetTagged("Unit") do
		if model:IsA("Model") and model ~= char then
			local info = unitInfo(model)
			if info and (not info.isNpc or cfg.npcs) and (not info.isTeam or cfg.teammates) then
				local dist = (info.root.Position - cam.CFrame.Position).Magnitude
				if dist <= cfg.maxDist then
					local hs, onHead = cam:WorldToViewportPoint(info.head.Position + Vector3.new(0, 0.9, 0))
					local fs, onFoot = cam:WorldToViewportPoint(info.root.Position - Vector3.new(0, 2.9, 0))
					if onHead and onFoot and hs.Z > 0 then
						seen[model] = true
						local e = espPool[model] or ensureEntry(model)
						local col = unitColor(info)

						local h = math.max(fs.Y - hs.Y, 10)
						local w = math.max(h * 0.55, 6)
						local x = hs.X - w / 2
						local y = hs.Y

						e.box.Visible = cfg.box
						e.box.Color = col
						e.box.Position = Vector2.new(x, y)
						e.box.Size = Vector2.new(w, h)

						local ratio = math.clamp(info.hum.Health / math.max(info.hum.MaxHealth, 1), 0, 1)
						e.hpBg.Visible = cfg.health
						e.hpBg.Position = Vector2.new(x - 5, y)
						e.hpBg.Size = Vector2.new(2, h)
						e.hpFill.Visible = cfg.health
						e.hpFill.Color = Color3.fromRGB(120, 255, 120):Lerp(Color3.fromRGB(255, 60, 60), 1 - ratio)
						e.hpFill.Position = Vector2.new(x - 5, y + h * (1 - ratio))
						e.hpFill.Size = Vector2.new(2, h * ratio)

						e.name.Visible = cfg.name
						e.name.Color = col
						e.name.Text = info.player and info.player.DisplayName or model.Name
						e.name.Position = Vector2.new(hs.X, y - 15)

						e.dist.Visible = cfg.distance
						e.dist.Color = Color3.fromRGB(220, 220, 220)
						e.dist.Text = string.format("%d m", math.floor(dist))
						e.dist.Position = Vector2.new(hs.X, y + h + 2)

						local tags = {}
						local ifv = model:GetAttribute("IF")
						if ifv and ifv > now then tags[#tags + 1] = "IF" end
						if model:GetAttribute("S") then tags[#tags + 1] = "盾" end
						local stun = model:GetAttribute("Stun")
						if stun and stun > now then tags[#tags + 1] = "硬直" end
						if IsInvis(model) then tags[#tags + 1] = "隐身" end
						e.stat.Visible = cfg.status and #tags > 0
						e.stat.Color = Color3.fromRGB(255, 230, 120)
						e.stat.Text = table.concat(tags, " ")
						e.stat.Position = Vector2.new(hs.X, y + h + 16)

						e.tracer.Visible = cfg.tracer
						e.tracer.Color = col
						e.tracer.From = Vector2.new(vp.X / 2, vp.Y)
						e.tracer.To = Vector2.new(hs.X, y + h)

						e.dot.Visible = cfg.headDot
						e.dot.Color = col
						e.dot.Position = Vector2.new(hs.X, hs.Y)
						e.dot.Radius = 2

						if cfg.chams then
							if not e.cham or e.cham.Parent ~= model then
								if e.cham then e.cham:Destroy() end
								local hl = Instance.new("Highlight")
								hl.Name = "__camp_esp"
								hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
								hl.FillTransparency = 0.65
								hl.OutlineTransparency = 0
								hl.Adornee = model
								hl.Parent = model
								e.cham = hl
							end
							e.cham.FillColor = col
							e.cham.OutlineColor = col
						elseif e.cham then
							e.cham:Destroy()
							e.cham = nil
						end
					end
				end
			end
		end
	end

	for m in espPool do
		if not seen[m] then destroyEntry(m) end
	end
end

-- =====================================================================
-- 4) 强锁
-- =====================================================================
local function pickTarget()
	local char = LP.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if not root then return nil end
	local cam = WS.CurrentCamera
	if not cam then return nil end
	local vp = cam.ViewportSize
	local center = Vector2.new(vp.X / 2, vp.Y / 2)

	local best, bestScore
	for _, model in GetEnemies(char) do
		local info = unitInfo(model)
		if info and not IsInvis(model) then
			local d = (info.root.Position - root.Position).Magnitude
			if d <= cfg.aimDist then
				local sp, on = cam:WorldToViewportPoint(info.root.Position)
				if on and sp.Z > 0 then
					if cfg.aimMode == "crosshair" then
						local sd = (Vector2.new(sp.X, sp.Y) - center).Magnitude
						if sd <= cfg.fov and (not bestScore or sd < bestScore) then
							best, bestScore = model, sd
						end
					elseif not bestScore or d < bestScore then
						best, bestScore = model, d
					end
				end
			end
		end
	end
	return best
end

local function restoreAim()
	Var.aimTarget = nil
	Var.aimAssistStrength = orig.aimAssistStrength
	Deb.camLock = orig.camLock
	Deb.aimAssist = orig.aimAssist
	aim.target = nil
	aim.active = false
end

local function updateAim()
	if not cfg.aim then
		if aim.active then restoreAim() end
		return
	end
	local t = pickTarget()
	aim.target = t
	aim.active = true
	if t then
		Var.aimTarget = t
		Var.aimAssistStrength = 1
		Deb.camLock = true
		Deb.aimAssist = true
	else
		Var.aimTarget = nil
	end
end

-- =====================================================================
-- 5) 资源
-- =====================================================================
local function applyResources(dt)
	if cfg.cdr then
		WS:SetAttribute("cdr", cfg.cdrAmount)
		Cooldown.Reduce(999)
	elseif WS:GetAttribute("cdr") ~= nil then
		WS:SetAttribute("cdr", nil)
	end

	-- 全角色通用: 清掉能力占用标记, 让任意角色都能立刻再施放
	if cfg.forceCast then
		local a = Deb.ability
		local char = LP.Character
		if a and char and a.Champion == char.Name then
			Deb.ability = nil
		end
	end

	if cfg.energy then
		Var.energyMods["camp"] = cfg.energyMult - 1
	elseif Var.energyMods["camp"] ~= nil then
		Var.energyMods["camp"] = nil
	end

	if cfg.ult then
		local char = LP.Character
		local u = char and char:FindFirstChild("Ultimate")
		if u and u.Value < 100 then
			local nv = math.min(100, u.Value + cfg.ultRate * dt)
			u.Value = nv
			Var.ultimate = nv
		end
	end
end

-- 能量不消耗: 跳跃/技能都走 AddEnergy(-cost), 直接把 Energy 顶回 100
local function topUpEnergy()
	if not (cfg.noEnergy or cfg.noJump) then return end
	local char = LP.Character
	if not char then return end
	local e = char:FindFirstChild("Energy")
	if e and e.Value < 100 then
		e.Value = 100
		Var.energy = 100
	end
end

local function fillUltimate()
	local char = LP.Character
	local u = char and char:FindFirstChild("Ultimate")
	if u then
		u.Value = 100
		Var.ultimate = 100
	end
end

-- =====================================================================
-- 6) UI
-- =====================================================================
local UI = loadstring(game:HttpGet(
	"https://raw.githubusercontent.com/Project-Ptolemy/ProjectUAI/main/dist/uai-ui.lua"
))()

local window = UI:CreateWindow({
	Id = "camp-test-menu",
	Title = "营地 · 测试菜单",
	Subtitle = "ESP / 强锁 / 资源",
})

-- 视觉
local tabVisual = window:Tab({ Title = "视觉" })
local secEsp = tabVisual:Section({ Title = "ESP" })
secEsp:Toggle({ Id = "esp", Text = "启用 ESP", Default = false, Callback = function(v) cfg.esp = v end })
secEsp:Toggle({ Id = "box", Text = "方框", Default = true, Callback = function(v) cfg.box = v end })
secEsp:Toggle({ Id = "name", Text = "名字", Default = true, Callback = function(v) cfg.name = v end })
secEsp:Toggle({ Id = "health", Text = "血条", Default = true, Callback = function(v) cfg.health = v end })
secEsp:Toggle({ Id = "distance", Text = "距离", Default = true, Callback = function(v) cfg.distance = v end })
secEsp:Toggle({ Id = "tracer", Text = "追踪线", Default = true, Callback = function(v) cfg.tracer = v end })
secEsp:Toggle({ Id = "headDot", Text = "头顶点", Default = true, Callback = function(v) cfg.headDot = v end })
secEsp:Toggle({ Id = "status", Text = "状态标记", Default = true, Callback = function(v) cfg.status = v end })
secEsp:Toggle({ Id = "chams", Text = "变色高亮", Default = false, Callback = function(v) cfg.chams = v end })

local secFilter = tabVisual:Section({ Title = "过滤" })
secFilter:Toggle({ Id = "teammates", Text = "显示队友", Default = true, Callback = function(v) cfg.teammates = v end })
secFilter:Toggle({ Id = "npcs", Text = "显示 NPC", Default = true, Callback = function(v) cfg.npcs = v end })
secFilter:Slider({ Id = "maxDist", Text = "最大距离", Min = 50, Max = 2000, Step = 50, Default = 600, Suffix = "m", Callback = function(v) cfg.maxDist = v end })

local secColor = tabVisual:Section({ Title = "颜色" })
secColor:ColorPicker({ Id = "cEnemy", Text = "敌人", Default = cfg.colorEnemy, Callback = function(c) cfg.colorEnemy = c end })
secColor:ColorPicker({ Id = "cTeam", Text = "队友", Default = cfg.colorTeam, Callback = function(c) cfg.colorTeam = c end })
secColor:ColorPicker({ Id = "cNpc", Text = "NPC", Default = cfg.colorNpc, Callback = function(c) cfg.colorNpc = c end })

-- 战斗
local tabAim = window:Tab({ Title = "战斗" })
local secAim = tabAim:Section({ Title = "强锁" })
secAim:Toggle({ Id = "aim", Text = "启用强锁", Default = false, Callback = function(v) cfg.aim = v end })
secAim:Keybind({ Id = "aimKey", Text = "强锁按住键", Default = Enum.KeyCode.X, Mode = "Hold", Callback = function(active)
	cfg.aim = active
	local c = window:Get("aim")
	if c then c:Set(active, true) end
end })
secAim:Segmented({ Id = "aimMode", Text = "选择方式", Options = {
	{ Label = "准星最近", Value = "crosshair" },
	{ Label = "距离最近", Value = "nearest" },
}, Default = "crosshair", Callback = function(v) cfg.aimMode = v end })
secAim:Slider({ Id = "fov", Text = "准星范围", Min = 40, Max = 800, Step = 10, Default = 260, Suffix = "px", Callback = function(v) cfg.fov = v end })
secAim:Slider({ Id = "aimDist", Text = "锁定距离", Min = 20, Max = 1000, Step = 10, Default = 450, Suffix = "m", Callback = function(v) cfg.aimDist = v end })
secAim:Slider({ Id = "lead", Text = "预判量", Min = 0, Max = 0.3, Step = 0.01, Default = 0.08, Callback = function(v) cfg.lead = v end })
secAim:Label({ Text = "强锁只取 GetEnemies 的结果, 天然排除队友; 技能 CFrame 会被重写成指向目标。" })

-- 资源
local tabRes = window:Tab({ Title = "资源" })
local secCd = tabRes:Section({ Title = "冷却" })
secCd:Toggle({ Id = "cdr", Text = "技能无冷却", Default = false, Callback = function(v) cfg.cdr = v end })
secCd:Slider({ Id = "cdrAmount", Text = "冷却削减比例", Min = 0.1, Max = 1.0, Step = 0.05, Default = 1.0, Callback = function(v) cfg.cdrAmount = v end })
secCd:Button({ Text = "立即清空冷却", ActionText = "清空", Callback = function()
	Cooldown.Reduce(999)
	Deb.ability = nil
	window:Notify({ Title = "冷却", Content = "已清空", Kind = "Success" })
end })
secCd:Label({ Text = "写 Workspace.cdr 并持续清空客户端冷却计时; 1.0 = 无冷却。" })

local secEn = tabRes:Section({ Title = "能量" })
secEn:Toggle({ Id = "energy", Text = "能量回复加速", Default = false, Callback = function(v) cfg.energy = v end })
secEn:Slider({ Id = "energyMult", Text = "回复倍率", Min = 2, Max = 50, Step = 1, Default = 6, Suffix = "x", Callback = function(v) cfg.energyMult = v end })
secEn:Toggle({ Id = "noEnergy", Text = "能量不消耗 (技能)", Default = false, Callback = function(v) cfg.noEnergy = v end })
secEn:Toggle({ Id = "noJump", Text = "能量不消耗 (跳跃/空中跳)", Default = false, Callback = function(v) cfg.noJump = v end })
secEn:Button({ Text = "立即回满能量", ActionText = "回满", Style = "Primary", Callback = function()
	local char = LP.Character
	local e = char and char:FindFirstChild("Energy")
	if e then e.Value = 100 end
	Var.energy = 100
	window:Notify({ Title = "能量", Content = "已回满", Kind = "Success" })
end })
secEn:Label({ Text = "跳跃与技能都走 AddEnergy(-cost); 顶住 Energy 就同时覆盖技能、跳跃、空中跳。" })

local secUlt = tabRes:Section({ Title = "终极技能" })
secUlt:Toggle({ Id = "ult", Text = "终极快速恢复", Default = false, Callback = function(v) cfg.ult = v end })
secUlt:Slider({ Id = "ultRate", Text = "恢复速度", Min = 5, Max = 200, Step = 5, Default = 30, Suffix = "/s", Callback = function(v) cfg.ultRate = v end })
secUlt:Button({ Text = "立即充满终极", ActionText = "充满", Style = "Primary", Callback = function()
	fillUltimate()
	window:Notify({ Title = "终极", Content = "已充满", Kind = "Success" })
end })

-- 框架
local tabCore = window:Tab({ Title = "框架" })
local secCore = tabCore:Section({ Title = "反作弊上报拦截" })
local badgeHook = secCore:Badge({ Text = "未安装", Kind = "Warning" })
secCore:Toggle({ Id = "blockMog", Text = "丢弃 RE.Mog 直发上报", Default = true, Callback = function(v) cfg.blockMog = v end })
secCore:Toggle({ Id = "stripMog", Text = "剥离 remote 上的 mog 夹带", Default = true, Callback = function(v) cfg.stripMog = v end })
local badgeStat = secCore:Badge({ Text = "拦截 0 / 剥离 0 / 重写 0", Kind = "Secondary" })
secCore:Button({ Text = "重新安装拦截层", ActionText = "安装", Callback = function()
	local ok, err = installHook()
	if ok then
		badgeHook:Set("已安装")
		window:Notify({ Title = "框架", Content = "拦截层已安装", Kind = "Success" })
	else
		badgeHook:Set("失败")
		window:Notify({ Title = "框架", Content = tostring(err), Kind = "Danger" })
	end
end })
secCore:Label({ Text = "AuraFarm 的 invalid attack / cd mod / false energy 全部走这两条通道, 掐断后服务器收不到上报。" })

-- 稳定
local tabStable = window:Tab({ Title = "稳定" })
local secCrash = tabStable:Section({ Title = "防闪退 / 重进" })
secCrash:Toggle({ Id = "autoRejoin", Text = "掉线自动重进", Default = true, Callback = function(v) cfg.autoRejoin = v end })
secCrash:Toggle({ Id = "rejoinOnCharLoss", Text = "角色缺失也重进 (默认关)", Default = false, Callback = function(v) cfg.rejoinOnCharLoss = v end })
local badgeCrash = secCrash:Badge({ Text = "错误 0 · 重进 0 · 最大卡顿 0.00s", Kind = "Secondary" })
secCrash:Button({ Text = "立即重进本服务器", ActionText = "重进", Style = "Danger", Callback = function()
	rejoin("manual")
end })
secCrash:Button({ Text = "清空计数", ActionText = "清空", Callback = function()
	crash.errors = 0
	crash.maxGap = 0
	crash.lastError = ""
	crash.attempts = 0
	crash.reason = ""
end })
secCrash:Label({ Text = "只在 LocalPlayer 真的掉线时重进, 两次之间至少 30 秒; 角色缺失默认不重进, 避免反复重进。" })

-- 安装
local okHook, hookErr = installHook()
if okHook then
	badgeHook:Set("已安装")
else
	badgeHook:Set("失败")
	window:Notify({ Title = "框架", Content = tostring(hookErr), Kind = "Danger" })
end

-- 循环
window:Give(RunService.RenderStepped:Connect(function()
	pcall(updateAim)
	pcall(updateESP)
	pcall(topUpEnergy)
end))

local tickAcc = 0
local tickLast = os.clock()
window:Give(RunService.Heartbeat:Connect(function()
	local now = os.clock()
	local dt = now - tickLast
	tickLast = now
	tickAcc = tickAcc + dt
	if tickAcc < 0.1 then return end
	tickAcc = 0
	local ok, err = pcall(function()
			guardMogged()
			integrityTick()
			crashTick()
			applyResources(dt)
			badgeStat:Set(string.format("拦截 %d / 剥离 %d / 重写 %d", stats.blocked, stats.stripped, stats.rewritten))
			badgeCrash:Set(string.format("错误 %d · 重进 %d · 最大卡顿 %.2fs", crash.errors, crash.attempts, crash.maxGap))
			if not (dbg and dbg.Parent) then
				local old = game:FindFirstChild("__camp_debug")
				if old then old:Destroy() end
				dbg = Instance.new("Folder")
				dbg.Name = "__camp_debug"
				dbg.Parent = game
			end
			dbg:SetAttribute("esp", cfg.esp)
			dbg:SetAttribute("aim", cfg.aim)
			dbg:SetAttribute("target", aim.target and aim.target.Name or "")
			dbg:SetAttribute("blocked", stats.blocked)
			dbg:SetAttribute("stripped", stats.stripped)
			dbg:SetAttribute("rewritten", stats.rewritten)
			dbg:SetAttribute("errors", crash.errors)
			dbg:SetAttribute("hooked", hooked)
			dbg:SetAttribute("cdr", WS:GetAttribute("cdr"))
			dbg:SetAttribute("energy", Var.energy)
			dbg:SetAttribute("rejoinAttempts", crash.attempts)
			dbg:SetAttribute("rejoinReason", crash.reason)
			dbg:SetAttribute("rejoining", crash.rejoining)
			dbg:SetAttribute("hasCharacter", LP.Character ~= nil)
		end)
		if not ok then
			crash.lastError = "loop: " .. tostring(err)
		end
end))

window:OnDestroy(function()
	-- 只拆自己那一层, 避免旧实例的清理把新实例的钩子拆掉
	pcall(function()
		local mt = getrawmetatable(game)
		if mt.__namecall == ourHook then removeHook() end
	end)
	clearESP()
	restoreAim()
	WS:SetAttribute("cdr", nil)
	Var.energyMods["camp"] = nil
end)

window:Notify({ Title = "营地菜单", Content = "框架已就绪", Kind = "Success" })

-- 调试导出(不影响正常使用)
if shared then
	shared.__CAMP = {
		cfg = cfg, stats = stats, espPool = espPool, aim = aim,
		window = window, UI = UI, installHook = installHook, removeHook = removeHook,
		pickTarget = pickTarget, updateESP = updateESP, updateAim = updateAim,
		applyResources = applyResources, clearESP = clearESP, restoreAim = restoreAim,
		topUpEnergy = topUpEnergy, fillUltimate = fillUltimate,
	}
end

-- 自检模式
if shared and shared.__CAMP_TEST then
	shared.__CAMP_TEST = nil
	local report = {}
	local ok, err = pcall(function()
	print("[camp-test] start")
	cfg.esp = true
	cfg.cdr = true
	cfg.cdrAmount = 1.0
	cfg.energy = true
	cfg.ult = true
	cfg.noEnergy = true
	cfg.noJump = true
	cfg.chams = true
	task.wait(0.4)
	cfg.aim = true
	task.wait(1.6)
	print("[camp-test] after wait")

	local n, vis = 0, 0
	for _, e in espPool do
		n = n + 1
		if e.box.Visible then vis = vis + 1 end
	end
	report[#report+1] = "cfg.aim=" .. tostring(cfg.aim) .. " aim.active=" .. tostring(aim.active)
	report[#report+1] = "esp entries=" .. n .. " visible=" .. vis
	report[#report+1] = "aim target=" .. tostring(aim.target and aim.target.Name)
	report[#report+1] = "cdr=" .. tostring(WS:GetAttribute("cdr"))
	report[#report+1] = "energyMod=" .. tostring(Var.energyMods["camp"])

	-- 能量不消耗: 手动扣 30 后看是否被顶回
	local char = LP.Character
	local e = char and char:FindFirstChild("Energy")
	local u = char and char:FindFirstChild("Ultimate")
	if e then
		e.Value = 40
		Var.energy = 40
		task.wait(0.15)
		report[#report+1] = "energy after drain=" .. tostring(e.Value)
	end
	if u then
		u.Value = 0
		Var.ultimate = 0
		task.wait(1.2)
		report[#report+1] = "ultimate after 1.2s=" .. string.format("%.1f", u.Value)
	end

	local b0 = stats.blocked
	Mog:FireServer(buffer.fromstring("test report"))
	report[#report+1] = "mog blocked delta=" .. (stats.blocked - b0)

	local s0 = stats.stripped
	RE.AntiAFK:FireServer(buffer.fromstring("mog"), buffer.fromstring("msg"), buffer.fromstring("arg"), "real1", 42)
	report[#report+1] = "strip delta=" .. (stats.stripped - s0)
	if stats.lastStrip then
		report[#report+1] = "strip kept=" .. tostring(stats.lastStrip[1]) .. "," .. tostring(stats.lastStrip[2]) .. " count=" .. #stats.lastStrip
	end

	if aim.target and aim.target.PrimaryPart then
		local r0 = stats.rewritten
		local tp = aim.target.PrimaryPart
		ChampionsRE.Alina.Skill1:FireServer(CFrame.new(tp.Position + Vector3.new(0, 0, 10), tp.Position + Vector3.new(0, 0, 100)), 0)
		report[#report+1] = "rewrite delta=" .. (stats.rewritten - r0)
		if stats.lastRewrite then
			local toT = (tp.Position - stats.lastRewrite.Position).Unit
			report[#report+1] = string.format("rewrite dot=%.4f", stats.lastRewrite.LookVector:Dot(toT))
		end
	end

	local left = 0
	for _ in pairs(espPool) do left = left + 1 end
	report[#report+1] = "espPool before destroy=" .. left
	report[#report+1] = "cdr before=" .. tostring(WS:GetAttribute("cdr"))
	report[#report+1] = "energyMod before=" .. tostring(Var.energyMods["camp"])
	getgenv().__CAMP_REPORT = table.concat(report, "\n")
	shared.__CAMP_REPORT = table.concat(report, "\n")
	print("[camp-test] report ready")
	pcall(function() UI:DestroyAll() end)
	print("[camp-test] destroyed")
	return table.concat(report, "\n")
	end)
	report[#report+1] = "pcall ok=" .. tostring(ok) .. " err=" .. tostring(err)
	getgenv().__CAMP_REPORT = table.concat(report, "\n")
	return table.concat(report, "\n")
end

return window
