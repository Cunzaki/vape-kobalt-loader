--[[
	Vape V4 local loader with universal NPC detection patch.

	Drop this into your executor and run it. It fetches the same compiled build the official loadstring uses, then
	injects the NPC detection patch into games/universal.lua before executing it, so the patch survives upstream
	updates instead of being clobbered by them.

	Why not a raw GitHub loadstring: VapeV4ForRoblox is the source-only repo. The client runs code from the
	VapeCompiled repo (published by CI from the private upstream), and main.lua fetches games/universal.lua directly.
	Editing src/ on this machine cannot affect the running client unless you republish VapeCompiled yourself.
]]

local PATCH = [==[
--[[ VAPE-NPC-PATCH-BEGIN ]]
-- Humanoid-less rigs have no health signals to subscribe to.
local vapeUpdateConnections = entitylib.getUpdateConnections
entitylib.getUpdateConnections = function(entity)
	if not entity.Humanoid then return {} end
	return vapeUpdateConnections(entity)
end

run(function()
	-- An NPC is any Model in workspace with a HumanoidRootPart that no Player owns. There is no global NPC
	-- toggle to gate on: each module filters entity.NPC through its own Targets setting.
	local lib = entitylib
	local candidates = {}
	local running = true

	local function teamCheck(entity)
		local mine = lplr.Character and lplr.Character:GetAttribute('TeamId')
		return mine == nil or entity.Character:GetAttribute('TeamId') ~= mine
	end

	local function addCandidate(obj)
		if obj.Name == 'HumanoidRootPart' and obj.Parent and obj.Parent:IsA('Model') then
			candidates[obj.Parent] = true
		end
	end

	local function isPending(model)
		local thread = lib.EntityThreads[model]
		return thread ~= nil and coroutine.status(thread) ~= 'dead'
	end

	local function update(model)
		local entity = lib.getEntity(model)
		if not model:IsDescendantOf(workspace) or not model:FindFirstChild('HumanoidRootPart') then
			candidates[model] = nil
			if (entity and entity.NPC) or (not entity and isPending(model)) then
				lib.removeEntity(model)
			end
			return
		end

		local owner = playersService:GetPlayerFromCharacter(model)
		if owner then
			-- Character can be assigned after the model replicates; hand a misfiled rig back to its player.
			if owner ~= lplr and ((entity and entity.NPC) or (not entity and not isPending(model))) then
				lib.refreshEntity(model, owner)
			end
		elseif model:GetAttribute('IsBot') == false or model:IsDescendantOf(gameCamera) then
			return
		elseif not entity then
			if not isPending(model) then
				lib.addEntity(model, nil, teamCheck)
			end
		elseif entity.NPC and (entity.RootPart.Parent ~= model or entity.Targetable ~= teamCheck(entity)) then
			lib.refreshEntity(model)
		end
	end

	local connection = workspace.DescendantAdded:Connect(addCandidate)
	-- ponytail: full GetDescendants on the main thread during inject freezes big maps; seed async.
	task.defer(function()
		for _, obj in workspace:GetDescendants() do
			addCandidate(obj)
		end
	end)

	vape:Clean(function()
		running = false
		connection:Disconnect()
		table.clear(candidates)
	end)

	-- Polled rather than purely event driven: streaming, late Character assignment, removal at any depth and
	-- team changes are all covered by one reconcile pass over the known rigs.
	task.spawn(function()
		while running and lib.Running do
			for model in table.clone(candidates) do
				local ok, err = pcall(update, model)
				if not ok then
					warn('NPC scanner: '..tostring(err))
				end
			end
			task.wait(0.5)
		end
	end)
end)
--[[ VAPE-NPC-PATCH-END ]]
]==]

-- The patch goes right after this call: it must be at chunk scope, and start() wipes entities registered earlier.
local ANCHOR = "\nentitylib.start()\n"

local isfile = isfile or function(path)
	local ok, body = pcall(readfile, path)
	return ok and body ~= nil and body ~= ''
end

local offline = isfile('newvape/games/universal.lua') and isfile('newvape/guis/new.lua')

local function replaceAllPlain(source, needle, repl)
	local from = 1
	local limit = 0
	while limit < 32 do
		local startPos = source:find(needle, from, true)
		if not startPos then
			break
		end
		source = source:sub(1, startPos - 1) .. repl .. source:sub(startPos + #needle)
		from = startPos + #repl
		limit += 1
	end
	return source
end

-- Prefer executor workspace cache (newvape/*) when VapeCompiled is unreachable.
local function fetchAsset(relativePath)
	local localPath = 'newvape/' .. relativePath
	if isfile(localPath) then
		return readfile(localPath)
	end
	if offline then
		error('Offline cache missing: ' .. localPath)
	end
	local url = base .. relativePath
	local ok, body = pcall(function()
		return game:HttpGet(url, true)
	end)
	if not ok or not body or body == '404: Not Found' or body == '' then
		error('Requested asset failed to download: ' .. url .. ' (also missing ' .. localPath .. ')')
	end
	return body
end

local function report(text)
	if shared.vape and shared.vape.CreateNotification then
		shared.vape:CreateNotification('Vape Patch', text, 10, 'info')
	else
		warn('Vape Patch: '..text)
	end
end

-- Commit id labels the build; workspace cache wins when GitHub is gone.
local commit = 'main'
if isfile('newvape/profiles/commit.txt') then
	local cached = readfile('newvape/profiles/commit.txt'):gsub('%s+', '')
	if #cached == 40 then
		commit = cached
	end
end
if commit == 'main' and not offline then
	local ok, html = pcall(function()
		return game:HttpGet('https://github.com/7GrandDadPGN/VapeCompiled')
	end)
	if ok and html then
		local found = html:find('currentOid')
		if found then
			local hash = html:sub(found + 13, found + 52)
			if #hash == 40 then
				commit = hash
			end
		end
	end
end

local base = 'https://raw.githubusercontent.com/7GrandDadPGN/VapeCompiled/'..commit..'/'

local VAPE_CDN = "return game:HttpGet('https://raw.githubusercontent.com/7GrandDadPGN/VapeCompiled/'..readfile('newvape/profiles/commit.txt')..'/'..select(1, path:gsub('newvape/', '')), true)"
-- Never fall through to HttpGet offline: dead CDN calls can hang the client for a long time.
local VAPE_CDN_OFFLINE = "local _rel=select(1, path:gsub('newvape/', '')); local _disk='newvape/'.._rel; if isfile(_disk) then return readfile(_disk) end; error('offline cache missing: '.._disk)"
local WHITELIST_FETCH = "whitelist.textdata = game:HttpGet('https://raw.githubusercontent.com/7GrandDadPGN/whitelists/'..commit..'/PlayerWhitelist.json', true)"
local WHITELIST_OFFLINE = "whitelist.textdata = isfile('newvape/profiles/whitelist.json') and readfile('newvape/profiles/whitelist.json') or '{}'"

local ESP_VIS_2D = "local rootPos, rootVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position)\n\t\t\t\tfor _, obj in EntityESP do\n\t\t\t\t\tobj.Visible = rootVis\n\t\t\t\tend\n\t\t\t\tif not rootVis then continue end"
local ESP_VIS_2D_FIX = "local rootPos, rootVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position)\n\t\t\t\tlocal showEsp = rootVis or rootPos.Z > 0\n\t\t\t\tfor _, obj in EntityESP do\n\t\t\t\t\tobj.Visible = showEsp\n\t\t\t\tend\n\t\t\t\tif not showEsp then continue end"
local ESP_VIS_3D = "local _, rootVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position)\n\t\t\t\tfor _, obj in EntityESP do\n\t\t\t\t\tobj.Visible = rootVis\n\t\t\t\tend\n\t\t\t\tif not rootVis then continue end"
local ESP_VIS_3D_FIX = "local rootPos, rootVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position)\n\t\t\t\tlocal showEsp = rootVis or rootPos.Z > 0\n\t\t\t\tfor _, obj in EntityESP do\n\t\t\t\t\tobj.Visible = showEsp\n\t\t\t\tend\n\t\t\t\tif not showEsp then continue end"
local NAMETAG_NORMAL = "local headPos, headVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position + Vector3.new(0, entity.HipHeight + 1, 0))\n\t\t\t\tnametag.Visible = headVis\n\t\t\t\tif not headVis then\n\t\t\t\t\tcontinue\n\t\t\t\tend"
local NAMETAG_NORMAL_FIX = "local headPos, headVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position + Vector3.new(0, entity.HipHeight + 1, 0))\n\t\t\t\tlocal showTag = headVis or headPos.Z > 0\n\t\t\t\tnametag.Visible = showTag\n\t\t\t\tif not showTag then\n\t\t\t\t\tcontinue\n\t\t\t\tend"
local NAMETAG_DRAWING = "local headPos, headVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position + Vector3.new(0, entity.HipHeight + 1, 0))\n\t\t\t\tnametag.Text.Visible = headVis\n\t\t\t\tnametag.BG.Visible = headVis\n\t\t\t\tif not headVis then\n\t\t\t\t\tcontinue\n\t\t\t\tend"
local NAMETAG_DRAWING_FIX = "local headPos, headVis = gameCamera:WorldToViewportPoint(entity.RootPart.Position + Vector3.new(0, entity.HipHeight + 1, 0))\n\t\t\t\tlocal showTag = headVis or headPos.Z > 0\n\t\t\t\tnametag.Text.Visible = showTag\n\t\t\t\tnametag.BG.Visible = showTag\n\t\t\t\tif not showTag then\n\t\t\t\t\tcontinue\n\t\t\t\tend"

-- FOV changer: BindToRenderStep at priority 300 fires AFTER the game's Camera service (priority 200) so vape's
-- FOV override wins every frame. Priority 1 fired before the game, letting the game reset it afterwards.
-- RenderStepped (priority 100+) fires after all BindToRenderStep, so ESP's WorldToViewportPoint reads the
-- already-overridden FOV and positions match what the camera actually renders.
local FOV_RS = "\t\t\t\tFOV:Clean(runService.RenderStepped:Connect(function()\n\t\t\t\t\tgameCamera.FieldOfView = Value.Value\n\t\t\t\tend))"
local FOV_RS_FIX = "\t\t\t\tlocal _fovKey = 'vapeFOV_'..tostring(math.random(1000000000))\n\t\t\t\trunService:BindToRenderStep(_fovKey, 300, function()\n\t\t\t\t\tgameCamera.FieldOfView = Value.Value\n\t\t\t\tend)\n\t\t\t\tFOV:Clean(function() runService:UnbindFromRenderStep(_fovKey) end)"

local function patchCompiledChunk(source)
	source = replaceAllPlain(source, VAPE_CDN, VAPE_CDN_OFFLINE)
	source = replaceAllPlain(source, WHITELIST_FETCH, WHITELIST_OFFLINE)
	source = replaceAllPlain(
		source,
		'if whitelist.data.Announcement.expiretime > os.time() then',
		'if whitelist.data.Announcement and whitelist.data.Announcement.expiretime > os.time() then'
	)
	-- ponytail: Scriptable cameras (KOBALT) often set onScreen=false while Z>0; stock render hides Drawing/UI overlays.
	source = replaceAllPlain(source, ESP_VIS_2D, ESP_VIS_2D_FIX)
	source = replaceAllPlain(source, ESP_VIS_3D, ESP_VIS_3D_FIX)
	source = replaceAllPlain(source, NAMETAG_NORMAL, NAMETAG_NORMAL_FIX)
	source = replaceAllPlain(source, NAMETAG_DRAWING, NAMETAG_DRAWING_FIX)
	source = replaceAllPlain(source, 'EntityTracer.Visible = rootVis', 'EntityTracer.Visible = rootVis or rootPos.Z > 0')
	-- FOV circle: gui size can be wrong offline; SilentAim hid the circle unless Mode was Mouse.
	source = replaceAllPlain(source, 'CircleObject.Position = vape.gui.AbsoluteSize / 2', 'CircleObject.Position = gameCamera.ViewportSize / 2')
	source = replaceAllPlain(source, 'CircleObject.Visible = callback and Mode.Value == \'Mouse\'', 'CircleObject.Visible = callback')
	source = replaceAllPlain(source, 'CircleObject.Visible = SilentAim.Enabled and val == \'Mouse\'', 'CircleObject.Visible = SilentAim.Enabled')
	source = replaceAllPlain(source, 'CircleObject.Visible = SilentAim.Enabled and Mode.Value == \'Mouse\'', 'CircleObject.Visible = SilentAim.Enabled')
	-- FOV w2s fix: bind at priority 1 so FOV is set before ESP's RenderStepped reads it.
	source = replaceAllPlain(source, FOV_RS, FOV_RS_FIX)
	-- Reinject button: load this loader instead of the upstream one, which would drop the KOBALT build.
	source = replaceAllPlain(source, "loadstring(game:HttpGet('https://raw.githubusercontent.com/7GrandDadPGN/VapeCompiled/'..readfile('newvape/profiles/commit.txt')..'/loader.lua', true))()", "loadstring(game:HttpGet('https://raw.githubusercontent.com/Cunzaki/vape-kobalt-loader/main/local_loadstring.lua?t='..os.time(), true))()")
	return source
end

-- Resolve the game-specific port for this place, if one exists.
local gameScript
do
	local placePath = 'games/' .. game.PlaceId .. '.lua'
	if isfile('newvape/' .. placePath) then
		gameScript = readfile('newvape/' .. placePath)
	elseif not offline then
		local ok, body = pcall(function()
			return game:HttpGet(base .. placePath, true)
		end)
		if ok and body and body ~= '404: Not Found' and body ~= '' then
			gameScript = body
		end
	end
end

-- Patch the universal before it executes. If the anchor ever moves upstream we patch nothing and say so loudly
-- rather than silently running an unpatched build.
local universal = patchCompiledChunk(fetchAsset('games/universal.lua'))
local function escapePattern(text)
	return (text:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%0'))
end

-- Reported after the GUI exists, otherwise the message has nowhere to show.
local anchorStart, anchorEnd = universal:find(ANCHOR, 1, true)
if universal:find('VAPE-NPC-PATCH-BEGIN', 1, true) then
	anchorStart = anchorStart or 1
elseif anchorStart then
	universal = universal:sub(1, anchorEnd)..PATCH..universal:sub(anchorEnd + 1)
else
	warn('Vape Patch: NPC patch anchor not found in universal.lua ('..commit:sub(1, 7)..'), running unpatched.')
end

--[[
	Mirror of NewMainScript.lua from here down.
]]
local playersService = cloneref(game:GetService('Players'))
local lplr = playersService.LocalPlayer

-- The universal loads entitylib with downloadFile, which reads the on-disk copy when one exists. entity.lua is a
-- separate compiled asset and its addEntity still requires a Humanoid, which would discard every humanoid-less NPC
-- the scanner just found. Pre-seed the cache with a patched copy so downloadFile picks it up.
local ENTITY_ANCHOR = "\t\tlocal hum = waitForChildOfType(char, 'Humanoid', 10)\n\t\tlocal humrootpart = hum and waitForChildOfType(hum, 'RootPart', workspace.StreamingEnabled and math.huge or 10, true, 'HumanoidRootPart')\n\t\tlocal head = cloneref(char:WaitForChild('Head', 10) or humrootpart or workspace)\n\n\t\tif hum and humrootpart then\n\t\t\tlocal entity = {\n\t\t\t\tConnections = {},\n\t\t\t\tCharacter = char,\n\t\t\t\tHealth = hum.Health,\n\t\t\t\tHead = head,\n\t\t\t\tHumanoid = hum,\n\t\t\t\tHumanoidRootPart = humrootpart,\n\t\t\t\tHipHeight = hum.HipHeight + (humrootpart.Size.Y / 2) + (hum.RigType == Enum.HumanoidRigType.R6 and 2 or 0),\n\t\t\t\tMaxHealth = hum.MaxHealth,"

local ENTITY_PATCH = "\t\t-- Look the root up by name; it is not a class. Detection keys on the HumanoidRootPart, and the Humanoid is\n\t\t-- only needed for player characters, so an NPC never waits on one that may never exist.\n\t\tlocal humrootpart = char:WaitForChild('HumanoidRootPart', workspace.StreamingEnabled and 9e9 or 10)\n\t\thumrootpart = humrootpart and cloneref(humrootpart)\n\t\tlocal hum = humrootpart and char:FindFirstChildWhichIsA('Humanoid')\n\t\tif not hum and plr then\n\t\t\thum = waitForChildOfType(char, 'Humanoid', 10)\n\t\tend\n\t\t-- A character with a Humanoid still gets its Head awaited, so skeleton ESP does not bind to the root by accident.\n\t\tlocal head = cloneref(hum and char:WaitForChild('Head', 10) or char:FindFirstChild('Head') or humrootpart or workspace)\n\n\t\tif humrootpart and (hum or not plr) then\n\t\t\tlocal entity = {\n\t\t\t\tConnections = {},\n\t\t\t\tCharacter = char,\n\t\t\t\tHealth = hum and hum.Health or 1,\n\t\t\t\tHead = head,\n\t\t\t\tHumanoid = hum,\n\t\t\t\tHumanoidRootPart = humrootpart,\n\t\t\t\tHipHeight = hum and (hum.HipHeight + (humrootpart.Size.Y / 2) + (hum.RigType == Enum.HumanoidRigType.R6 and 2 or 0)) or humrootpart.Size.Y / 2,\n\t\t\t\tMaxHealth = hum and hum.MaxHealth or 1,"

local entitySource = fetchAsset('libraries/entity.lua')
if entitySource:find('Look the root up by name', 1, true) then
	-- Already patched in workspace cache.
elseif entitySource:find(ENTITY_ANCHOR, 1, true) then
	entitySource = entitySource:gsub(escapePattern(ENTITY_ANCHOR..'\n'), (ENTITY_PATCH..'\n'):gsub('%%', '%%%%'), 1)
	entitySource = entitySource:gsub(escapePattern('entity.Health = hum.Health\n\t\t\t\t\t\tentity.MaxHealth = hum.MaxHealth'), 'if hum then\n\t\t\t\t\t\t\tentity.Health = hum.Health\n\t\t\t\t\t\t\tentity.MaxHealth = hum.MaxHealth\n\t\t\t\t\t\tend', 1)
else
	report('entity.lua anchor not found ('..commit:sub(1, 7)..'); humanoid-less NPCs will be skipped.')
end

for _, folder in {'newvape', 'newvape/profiles', 'newvape/libraries', 'newvape/assets', 'newvape/assets/new', 'newvape/games', 'newvape/guis'} do
	if not isfolder(folder) then
		makefolder(folder)
	end
end

-- Reuse the official cache-busting rule: if the commit changed, drop the cached libraries so hash/prediction are not
-- served from a previous build. entity.lua is rewritten immediately after, with the patch applied.
local stamp = 'newvape/profiles/commit.txt'
local storedCommit = isfile(stamp) and readfile(stamp) or nil
if storedCommit and storedCommit ~= commit and listfiles then
	for _, file in listfiles('newvape/libraries') do
		delfile(file)
	end
end

writefile(stamp, commit)
writefile('newvape/libraries/entity.lua', entitySource)

if shared.vape then
	shared.vape:Uninject()
end
shared.__kobaltGen = (shared.__kobaltGen or 0) + 1
-- Pinned to the commit that carries this build. The ?t= buster is useless here: raw.githubusercontent
-- ignores query strings for its cache key and keeps serving the old main for up to 5 minutes (longer
-- on a warm edge node), so a fresh push used to load the previous build. Bump this sha on every push.
shared.vapeLoader = "loadstring(game:HttpGet('https://raw.githubusercontent.com/Cunzaki/vape-kobalt-loader/b590360c1f5751b1f0280c4bd99668eeaab3939e/local_loadstring.lua', true))()"

local vape = loadstring(patchCompiledChunk(fetchAsset('guis/new.lua')), 'gui')()
shared.vape = vape

loadstring(universal, 'universal')()

-- KOBALT: the compiled game script predates the local src/ fixes, so run the full local build instead.
if game.PlaceId == 116409709288055 then
	local kobaltBuild = [==========[-- ===== base.lua =====
local loadstring = function(...)
	local res, err = loadstring(...)
	if err and vape then
		vape:CreateNotification('Vape', 'Failed to load : '..err, 30, 'alert')
	end
	return res
end
local isfile = isfile or function(file)
	local suc, res = pcall(function()
		return readfile(file)
	end)
	return suc and res ~= nil and res ~= ''
end
local function downloadFile(path, func)
	if not isfile(path) then
		local suc, res = pcall(function()
			return game:HttpGet('https://raw.githubusercontent.com/7GrandDadPGN/VapeCompiled/'..readfile('newvape/profiles/commit.txt')..'/'..select(1, path:gsub('newvape/', '')), true)
		end)
		if not suc or res == '404: Not Found' then
			error(res)
		end
		if path:find('.lua') then
			res = '--This watermark is used to delete the file if its cached, remove it to make the file persist after vape updates.\n'..res
		end
		writefile(path, res)
	end
	return (func or readfile)(path)
end
local run = function(func)
	func()
end
local cloneref = cloneref or function(obj)
	return obj
end

local playersService = cloneref(game:GetService('Players'))
local inputService = cloneref(game:GetService('UserInputService'))
local runService = cloneref(game:GetService('RunService'))

local gameCamera = workspace.CurrentCamera
local lplr = playersService.LocalPlayer
local vape = shared.vape
local entitylib = vape.Libraries.entity
local targetinfo = vape.Libraries.targetinfo
local sessioninfo = vape.Libraries.sessioninfo
local whitelist = vape.Libraries.whitelist
local kobalt = {}
local GEN = shared.__kobaltGen
local function alive() return GEN == shared.__kobaltGen end

-- ── RemoteEvent send chokepoint ──────────────────────────────────────────────
-- RemoteEvent.FireServer is one shared function behind every remote, so hookfunction on it sees
-- every send the game makes, not just the one remote it was taken from. Hooking it per module
-- therefore stacked filters on each other and ran MoveState's accounting over unrelated traffic.
--
-- One hook, dispatched on the remote. A filter may edit the payload in place and returns false to
-- drop the send. kobalt.fireServer sends without re-entering the filters, for a module that needs
-- to originate a message of its own.
do
	-- The hook is installed once and outlives every reinjection, so it reads the filter table out
	-- of shared rather than closing over this generation's kobalt -- a captured upvalue would
	-- still point at the previous generation's table and quietly ignore every new filter.
	local filters = shared.__kobaltRemoteFilters
	if not filters then
		filters = {}
		shared.__kobaltRemoteFilters = filters
	end
	table.clear(filters)
	kobalt.remoteFilters = filters

	local store = shared.__kobaltRemoteHook
	if not store then
		local probe = Instance.new('RemoteEvent')
		local ok, real = pcall(function()
			local hooked
			hooked = hookfunction(probe.FireServer, function(self, ...)
				local active = shared.__kobaltRemoteFilters
				local filter = active and active[self]
				-- The origin holder lives in shared because this hook outlives the generation that
				-- installed it; a captured kobalt would be the previous generation's table.
				if shared.__kobaltShot then
					-- Stale walk state from a previous shot; filters do not take this as an argument.
					shared.__kobaltShot.pendingOrigin = nil
				end
				if filter then
					local allowed, verdict = pcall(filter, self, ...)
					if allowed and verdict == false then return end
				end
				return hooked(self, ...)
			end)
			return hooked
		end)
		probe:Destroy()
		if ok and real then
			store = {real = real}
			shared.__kobaltRemoteHook = store
		end
	end

	-- hookfunction on FireServer does not see `remote:FireServer(...)` on every executor: on
	-- Potassium a namecall goes straight past it, and that is how the game sends WeaponFire, so no
	-- filter ever ran (no origin shift, no force hit). A __namecall hook catches that form. After
	-- filtering it sends through the unhooked FireServer, so an executor where both hooks fire
	-- does not filter the same send twice.
	if not shared.__kobaltNamecallHook and hookmetamethod and getnamecallmethod then
		local oldNamecall
		local ok = pcall(function()
			oldNamecall = hookmetamethod(game, '__namecall', (newcclosure or function(f) return f end)(function(self, ...)
				if getnamecallmethod() == 'FireServer' then
					local active = shared.__kobaltRemoteFilters
					local filter = active and active[self]
					-- Consumed on every FireServer, filter or not: a stale origin would otherwise be
					-- picked up by whatever position() call happened to run next.
					if shared.__kobaltShot then
						shared.__kobaltShot.pendingOrigin = nil
					end
					if filter then
						local allowed, verdict = pcall(filter, self, ...)
						if allowed and verdict == false then return end
						local hook = shared.__kobaltRemoteHook
						if hook and hook.real then return hook.real(self, ...) end
					end
				end
				return oldNamecall(self, ...)
			end))
		end)
		if ok and oldNamecall then shared.__kobaltNamecallHook = true end
	end

	kobalt.fireServer = store and function(remote, ...)
		return store.real(remote, ...)
	end or function(remote, ...)
		return remote:FireServer(...)
	end
end

-- ── Ballistics chokepoint ────────────────────────────────────────────────────
-- WeaponClientService.fireOne calls Ballistics.elevate then Ballistics.cone exactly once each per
-- shot, and cone's result is both what WeaponFire sends the server and what the client's own bullet
-- simulation walks to produce WeaponHit claims. Redirecting here is therefore the only way to make
-- the server and the client agree on where the bullet went.
--
-- One owner, because two modules need these: GunMods (No Spread / No Drop) and SilentAim (aim
-- redirect). Both used to assign Ballistics.cone directly, so whichever applied last silently
-- removed the other's hook. They now set the fields below and this installs a single chain.
do
	-- No cloneref on the path to a module we hook: require caches per instance, and a reference
	-- the game would not resolve to could hand back a second copy that nothing else reads.
	local okBallistics, ballistics = pcall(function()
		return require(game:GetService('ReplicatedStorage').RELOCATED_MODULES.Systems.Gameplay.WeaponSystem.SystemPackage.Ballistics)
	end)
	kobalt.ballistics = okBallistics and ballistics or nil

	if kobalt.ballistics then
		-- Stock copies survive reinjection: re-requiring returns the already-hooked table.
		local store = shared.__kobaltBallisticsOriginals
		if not store then
			store = {
				cone = ballistics.cone,
				elevate = ballistics.elevate,
				position = ballistics.position
			}
			shared.__kobaltBallisticsOriginals = store
		end
		kobalt.ballisticsOriginal = store

		-- Set by the modules. aimSolve(dir) returns a replacement direction, or nil to leave the
		-- shot alone. noSpread / noDrop are plain flags.
		kobalt.aimSolve = nil
		-- Set together with aimSolve when SilentAim moves a shot's origin. fireOne builds the walk
		-- this same frame, so the first position() call with the real origin claims it: that one
		-- and every later call this frame are walked from the shifted point, the same point
		-- WeaponFire sends. base.lua owns it because Ballistics.position is the only shared
		-- chokepoint between the payload and the claim. Held in shared: the remote hook outlives
		-- the generation that installed it and has to read the current one.
		local shot = shared.__kobaltShot
		if not shot then
			shot = {}
			shared.__kobaltShot = shot
		end
		shot.pendingOrigin = nil
		kobalt.noSpread = false
		kobalt.noDrop = false
		-- SilentAim solves bullet drop itself, from the same Ballistics the server replays. A drop-free
		-- client simulation under it would aim high and claim hits the server's arc never makes, so
		-- No Drop yields while an aim redirect is active.
		kobalt.aimActive = false
		local function dropOff() return alive() and kobalt.noDrop and not kobalt.aimActive end

		local pending

		ballistics.elevate = function(dir, angle)
			pending = nil
			if alive() and kobalt.aimSolve then
				local ok, solved = pcall(kobalt.aimSolve, dir)
				pending = ok and solved or nil
			end
			-- A redirect already solves drop for the real distance, so the zeroing tilt would
			-- double-count it; No Drop removes gravity outright.
			if pending or dropOff() then return dir end
			return store.elevate(dir, angle)
		end

		ballistics.cone = function(dir, spread, rng)
			local redirect = pending
			pending = nil
			if redirect then return redirect end
			if alive() and kobalt.noSpread then return dir end
			return store.cone(dir, spread, rng)
		end

		ballistics.position = function(origin, dir, v0, drag, t)
			-- A solved shot that moved its origin: the client walk must start where the claim says
			-- it started, or the server rejects a hit the walk never claimed. Every consumer of this
			-- table (the walk, BulletTracers) then follows the same path.
			local pending = shot.pendingOrigin
			if pending then
				if typeof(origin) == 'Vector3' and (origin - pending.from).Magnitude < 0.02 then
					-- The shot's own origin. The rest of this frame walks from the shifted point,
					-- including the muzzle-LOS ray in third person so the claim and the walk agree.
					pending.from = pending.to
					origin = pending.to
				elseif pending.from == pending.to and (origin - pending.to).Magnitude > 0.02 then
					-- A different point on a path already shifted once: something else is still
					-- walking the real muzzle. Let it go rather than distort an unrelated arc.
					shot.pendingOrigin = nil
				end
			end
			if not dropOff() then
				return store.position(origin, dir, v0, drag, t)
			end
			local drop = store.position(origin, Vector3.zero, v0, drag, t) - origin
			return store.position(origin, dir, v0, drag, t) - drop
		end
	end
end

local vapeEvents = setmetatable({}, {
	__index = function(self, index)
		self[index] = Instance.new('BindableEvent')
		return self[index]
	end
})

local function isFriend(plr, recolor)
	if vape.Categories.Friends.Options['Use friends'].Enabled then
		local friend = table.find(vape.Categories.Friends.ListEnabled, plr.Name) and true
		if recolor then
			friend = friend and vape.Categories.Friends.Options['Recolor visuals'].Enabled
		end
		return friend
	end
	return nil
end

run(function()
	-- KOBALT uses a Scriptable camera; WorldToViewportPoint returns onScreen=false for valid positions.
	-- The local_loadstring patch already corrects this via rootPos.Z > 0 checks.

	-- Team check: KOBALT sets a TeamId attribute on each character.
	entitylib.targetCheck = function(entity)
		if entity.NPC then return true end
		if isFriend(entity.Player) then return false end
		if not select(2, whitelist:get(entity.Player)) then return false end
		local myTeam = lplr.Character and lplr.Character:GetAttribute('TeamId')
		if myTeam == nil then return true end
		local theirTeam = entity.Character and entity.Character:GetAttribute('TeamId')
		return theirTeam ~= myTeam
	end

	entitylib.refresh()
end)

for _, v in {'Killaura', 'Reach', 'Velocity', 'AutoClicker', 'NoClickDelay', 'TriggerBot', 'Spider', 'NoSlowdown', 'KeepSprint', 'SafeWalk', 'Parkour', 'MouseTP', 'Disabler', 'HumSpoofer', 'AntiRagdoll', 'TargetStrafe', 'Desync', 'Invisible', 'Jesus', 'Swim', 'MurderMystery'} do
	vape:Remove(v)
end

local kills = sessioninfo:AddItem('Kills')
local deaths = sessioninfo:AddItem('Deaths')
local games = sessioninfo:AddItem('Games')
local wins = sessioninfo:AddItem('Wins')

run(function()
	vape:Clean(lplr.PlayerGui.ChildAdded:Connect(function(obj)
		if obj.Name == 'MatchResultsScreen' or obj.Name == 'ResultsScreen' then
			local label = obj:FindFirstChildWhichIsA('TextLabel', true)
			if label then
				label:GetPropertyChangedSignal('Text'):Wait()
				vapeEvents.MatchEnded:Fire(label.Text:lower():find('win') or label.Text:lower():find('victory'))
			end
		end
	end))

	vape:Clean(vapeEvents.MatchEnded.Event:Connect(function(won)
		if won then wins:Increment() end
	end))
end)
-- ===== Combat/SilentAim.lua =====
local relocated, SilentAim, status, ballistics, net = (function()

--[[
	SilentAim.

	Why this hooks ballistics and not a raycast. WeaponClientService.fireOne builds a shot like this:

		origin  = FPP and camPos + camDir * 0.3, or the muzzle attachment in third person
		dir     = Ballistics.elevate(camDir, zeroAngle)
		dir     = Ballistics.cone(dir, currentSpread(), rng)
		WeaponFire:FireServer{shotId, origin, dir, t, ...}
		-- and separately, the client walks that same origin/dir and fires WeaponHit claims

	Two things follow. First, the camera raycast at WeaponClientService:1363 only exists to pick a
	muzzle direction in third person -- in first person it never runs at all, which is why hooking
	it did nothing. Second, the server re-simulates the shot from the origin/dir it was sent and
	has its own Ballistics (see RE/kobalt/ANTICHEAT.md section 2.2), so a hit claim only lands if
	the fired direction genuinely points at the target. Moving the ray's origin could never work.

	Ballistics.cone is the one value both paths read, so that is where the direction is replaced.
	base.lua owns the hook because GunMods needs the same functions. Aim itself is unvalidated
	(ANTICHEAT.md section 6: "Silent aim produces zero strikes because no aim validator exists"),
	so the redirect is free.

	The origin is the other half, and the old version got it wrong. fireOne captures one origin
	(v154) and uses it for both the WeaponFire payload (:1417) and the bullet walk that produces
	the WeaponHit claim (:1526). Moving only the payload left the walk at the real muzzle, so the
	shot claimed nothing. Origin Shift now moves both -- see the section header further down.
]]

-- No cloneref: require caches per instance, and Hitbox is hooked, so this has to resolve to the
-- same module object WeaponClientService already holds.
relocated = game:GetService('ReplicatedStorage').RELOCATED_MODULES.Systems
local weaponPackage = relocated.Gameplay.WeaponSystem.SystemPackage

local weaponService, cameraService, hitbox, ballisticsFx, vehicleService
pcall(function() weaponService = require(weaponPackage.WeaponClientService) end)
pcall(function() cameraService = require(relocated.Presentation.CameraSystem.SystemPackage.CameraClientService) end)
pcall(function() hitbox = require(weaponPackage.Hitbox) end)
-- Same module object fireOne uses; only its excludeList is read.
pcall(function() ballisticsFx = require(weaponPackage.BallisticsFx) end)
pcall(function() vehicleService = require(relocated.Gameplay.VehicleSystem.SystemPackage.VehicleClientService) end)

ballistics = kobalt.ballistics

local FALLBACK_SPEED = 2222
local SilentAim, Target, Range, MaxAngle, HitChance, Wallbang, AimPart, VisibleOnly
local OriginShift, ShiftDistance, ShiftSteps
local ShiftBar
local Priority, Sticky
local FovCircle, FovColor, FollowMouse, StatusText, Marker, MarkerColor, Snapline, Debug

local currentTarget, currentPoint, currentDist
-- Wallbang's pass-through only applies to a shot that could not be resolved any other way.
local wallbangUntil = 0
-- Last time origin shift actually rewrote a payload. The status line reads it; without it there is
-- no way to tell an armed shift from one that is being applied.
local shiftAt = 0
local lockedTarget, lockedUntil = nil, 0
local rollUntil, rollPass = 0, false
-- A Default = true toggle runs its Function during creation, before the local it is being
-- assigned to exists, and before any option declared after it exists at all. Nothing that reads
-- an option may run until the module is fully built; the last line of the file flips this.
local optionsReady = false

-- ── Aim reference ────────────────────────────────────────────────────────────
--
-- The angle test is measured from wherever the cursor is rather than from the middle of the
-- screen, so the circle drawn around the cursor is genuinely the set of targets that can be
-- taken. While the mouse is locked -- which is every first-person moment -- GetMouseLocation
-- already sits at the centre, so this changes nothing there and only shows up with a free cursor.

local guiService = cloneref(game:GetService('GuiService'))

local function aimScreenPoint(camera)
	local viewport = camera.ViewportSize
	local centre = Vector2.new(viewport.X / 2, viewport.Y / 2)
	if not (optionsReady and FollowMouse.Enabled) then return centre end
	local point = inputService:GetMouseLocation()
	-- (0, 0) is what comes back before the cursor has ever moved.
	if point.X <= 0 and point.Y <= 0 then return centre end
	return point
end

-- The direction the angle limit is measured along. ViewportPointToRay takes coordinates with the
-- topbar inset already removed, which GetMouseLocation includes.
local function aimReference(camera, camDir)
	local point = aimScreenPoint(camera)
	local inset = guiService:GetGuiInset()
	local ok, ray = pcall(camera.ViewportPointToRay, camera, point.X - inset.X, point.Y - inset.Y)
	if ok and typeof(ray) == 'Ray' and ray.Direction.Magnitude > 0.0001 then
		return ray.Direction.Unit
	end
	return camDir
end

-- ── Target selection ─────────────────────────────────────────────────────────

local function isEnemy(ent)
	if not ent.Character then return false end
	if ent.NPC then return true end
	if not ent.Player then return false end
	local myTeam = lplr.Character and lplr.Character:GetAttribute('TeamId')
	if myTeam == nil then return ent.Targetable end
	local theirTeam = ent.Character:GetAttribute('TeamId')
	if theirTeam == nil then return ent.Targetable end
	return theirTeam ~= myTeam
end

local function weaponStats()
	if not weaponService then return nil end
	local ok, stats = pcall(weaponService.getStats)
	return ok and type(stats) == 'table' and stats or nil
end

-- fireOne caps the walk at stats.range (WeaponStats / fireOne:1535). Match that so targets past it
-- are never taken while a gun is out.
local function aimRange()
	local stats = weaponStats()
	if stats and type(stats.range) == 'number' and stats.range > 0 then
		return stats.range
	end
	return Range.Value
end

local shiftParams = RaycastParams.new()
shiftParams.FilterType = Enum.RaycastFilterType.Exclude

-- Judged the way the bullet walk judges it: parts the game's own passThrough accepts (non-colliding
-- props, dead bodies) do not stop a bullet, and neither does Glass -- stepSegment claims the pane
-- and keeps going -- so none of them may count as cover. Every line-of-sight test in this file goes
-- through here, so targeting, zone choice, the status text and the origin scan all agree with what
-- the shot will actually do. `ignore` defaults to the origin scan's filter list.
local collectionService = game:GetService('CollectionService')

-- `solid` stops at anything the game would physically stop a player on, ignoring the passThrough
-- list a bullet uses. `point` is where on the part to look; the part's own position when omitted.
local clearParams = RaycastParams.new()
clearParams.FilterType = Enum.RaycastFilterType.Exclude

-- The first hit a bullet (or, with solid, a body) stops at on the way from `from` to `to`; nil when the
-- line is clear. Running out of pass-through budget counts as blocked, reported at `from`.
local function segmentBlocker(from, to, ignore, solid)
	local offset = to - from
	if offset.Magnitude < 0.05 then return nil end
	local store = shared.__kobaltPassThrough
	local pass = store and store.original
	local list = table.clone(ignore or shiftParams.FilterDescendantsInstances)
	local params = clearParams
	-- Bullets defer to passThrough for non-colliding parts; only the physical test honours CanCollide.
	params.RespectCanCollide = solid == true
	for _ = 1, 8 do
		params.FilterDescendantsInstances = list
		local hit = workspace:Raycast(from, to - from, params)
		if not hit then return nil end
		local passes = not solid and collectionService:HasTag(hit.Instance, 'Glass')
		if not passes and not solid and pass then
			local ok, value = pcall(pass, hit.Instance)
			passes = ok and value
		end
		if not passes then return hit end
		list[#list + 1] = hit.Instance
	end
	return {Position = from}
end

local function segmentClear(from, to, ignore, solid)
	return segmentBlocker(from, to, ignore, solid) == nil
end

-- What the game's own bullet walk ignores. stepSegment casts against BallisticsFx.excludeList: its
-- effects folder, Loot, Projectiles, the camera, your character, your vehicle, and every ghost part
-- (Hitbox.addGhosts: HumanoidRootPart, WallHull, SpaceRing). Testing against anything else calls a
-- line blocked by something the real bullet flies straight through. The list is rebuilt by the
-- game on a 0.25 s ghost cache, so it is held for a short time here rather than per ray.
local excludeCache, excludeAt = nil, 0

local function bulletExclude()
	local now = os.clock()
	if excludeCache and now - excludeAt < 0.25 then return excludeCache end
	local list
	if ballisticsFx and ballisticsFx.excludeList then
		-- Driving or riding: the game adds your vehicle to the list, so the shot leaves through it.
		local vehicle
		local char = lplr.Character
		if vehicleService and char and char:GetAttribute('InVehicle') == true then
			local okV, found = pcall(vehicleService.getVehicle)
			vehicle = okV and found or nil
		end
		local ok, value = pcall(ballisticsFx.excludeList, vehicle)
		if ok and type(value) == 'table' then list = value end
	end
	if not list then
		list = {}
		for _, inst in {lplr.Character, workspace.CurrentCamera, workspace:FindFirstChild('Loot'), workspace:FindFirstChild('Projectiles')} do
			list[#list + 1] = inst
		end
	end
	excludeCache, excludeAt = list, now
	return list
end

-- The bullet exclusions plus the target's own body (a line is judged up to the target, and the
-- aim point sits inside it) and our tracer parts. Built without nils, which RaycastParams rejects.
local function ignoreList(part)
	local list = table.clone(bulletExclude())
	for _, inst in {part.Parent, workspace:FindFirstChild('__vapeTracers')} do
		if inst then
			list[#list + 1] = inst
		end
	end
	return list
end

-- `point` is where on the part to look; the part's own position when omitted.
local function canSee(origin, part, point)
	return segmentClear(origin, point or part.Position, ignoreList(part))
end

-- ── Hitbox Expander ──────────────────────────────────────────────────────────
-- The universal HitBoxes module inflates the client-side Size of an entity's Head or RootPart.
-- The server judges claims against the real part, so everything here that picks or sends a point
-- on a body works from the size with the inflation taken back out. Only Head matters for bullets:
-- Hitbox.passThrough lets shots through a HumanoidRootPart, so an expanded RootPart catches nothing.

local function expandedBy(ent, part)
	local mod = vape.Modules.HitBoxes
	if not (mod and mod.Enabled and mod.Options) then return 0 end
	local amount, which = mod.Options['Expand amount'], mod.Options['Part']
	amount = amount and amount.Value or 0
	if amount <= 0 or not which then return 0 end
	if (which.Value == 'Head' and part == ent.Head) or (which.Value == 'RootPart' and part == ent.RootPart) then
		return amount
	end
	return 0
end

local function trueSize(ent, part)
	local size, grown = part.Size, expandedBy(ent, part)
	if grown <= 0 then return size end
	return Vector3.new(math.max(size.X - grown, 0.1), math.max(size.Y - grown, 0.1), math.max(size.Z - grown, 0.1))
end

local function clampToTrueBox(ent, part, world)
	local half = trueSize(ent, part) * 0.5
	local local_ = part.CFrame:PointToObjectSpace(world)
	return part.CFrame * Vector3.new(
		math.clamp(local_.X, -half.X, half.X),
		math.clamp(local_.Y, -half.Y, half.Y),
		math.clamp(local_.Z, -half.Z, half.Z)
	)
end

-- ── Aim point ────────────────────────────────────────────────────────────────
-- A point is a body part plus a fraction of its real half-height (the same normalised Y the
-- game's Hitbox.zoneFromNormalized turns into a damage zone). Fixed modes aim at a part's centre.
-- Auto ranks every body part's best zone by Hitbox.mult for the equipped weapon's damage class,
-- so an SMG and a sniper do not want the same spot, and takes the best one that has a clear line.

local function pointOn(ent, part, frac)
	if not frac or frac == 0 then return part.Position end
	return part.CFrame * Vector3.new(0, frac * trueSize(ent, part).Y * 0.5, 0)
end

local function fixedPart(ent)
	local part = AimPart.Value
	if part == 'Torso' then
		return (ent.Character and ent.Character:FindFirstChild('Torso')) or ent.RootPart or ent.Head
	elseif part == 'Root' then
		return ent.RootPart or ent.Head
	end
	return ent.Head or ent.RootPart
end

local AUTO_FRACS = {0, 0.5, -0.5}

-- Best zone per body part, highest damage first.
local function zoneOptions(ent, stats)
	local list = {}
	if not (hitbox and ent.Character) then return list end
	local class = (stats and (stats.damageClass or stats.class)) or 'AR'
	for _, name in hitbox.BodyParts do
		local part = ent.Character:FindFirstChild(name)
		if not (part and part:IsA('BasePart')) then continue end
		local bestFrac, bestMult, bestZone = 0, -1, nil
		for _, frac in AUTO_FRACS do
			local okZone, zone = pcall(hitbox.zoneFromNormalized, name, frac)
			if not okZone then continue end
			local okMult, mult = pcall(hitbox.mult, class, zone)
			if okMult and type(mult) == 'number' and mult > bestMult + 1e-6 then
				bestFrac, bestMult, bestZone = frac, mult, zone
			end
		end
		if bestMult > 0 then
			list[#list + 1] = {part = part, frac = bestFrac, mult = bestMult, zone = bestZone}
		end
	end
	table.sort(list, function(a, b) return a.mult > b.mult end)
	return list
end

local aimCache = setmetatable({}, {__mode = 'k'})

-- Returns part, frac, clear. `clear` is nil when nothing was tested (fixed modes).
local function aimPart(ent, origin, stats)
	if AimPart.Value ~= 'Auto' then return fixedPart(ent), 0, nil end

	local now = os.clock()
	local cached = aimCache[ent]
	if cached and now - cached.at < 0.1 and cached.part.Parent and cached.part:IsDescendantOf(ent.Character) then
		return cached.part, cached.frac, cached.clear
	end

	local options = zoneOptions(ent, stats)
	local choice
	for _, option in options do
		if canSee(origin, option.part, pointOn(ent, option.part, option.frac)) then
			choice = option
			break
		end
	end
	local clear = choice ~= nil
	choice = choice or options[1]
	if not choice then return fixedPart(ent), 0, nil end

	aimCache[ent] = {at = now, part = choice.part, frac = choice.frac, clear = clear}
	return choice.part, choice.frac, clear
end

local function eligible(ent)
	if ent.Character == lplr.Character then return false end
	if not ent.Head or not ent.RootPart then return false end
	if not (ent.Head.Parent and ent.RootPart.Parent and ent.Character.Parent) then return false end
	if ent.Alive == false then return false end
	local humanoid = ent.Humanoid
	if humanoid and humanoid.Health <= 0 then return false end
	-- Hitbox.passThrough lets bullets through an Eliminated character, so there is nothing to hit.
	if ent.Character:GetAttribute('Eliminated') == true then return false end
	if ent.NPC and not Target.NPCs.Enabled then return false end
	if ent.Player and not Target.Players.Enabled then return false end
	return isEnemy(ent)
end

-- ── Target motion ────────────────────────────────────────────────────────────
-- The replicated AssemblyLinearVelocity of another player lags and steps, so the last third of a
-- second of the root's position is kept and blended in. A target that is airborne also keeps falling
-- under workspace gravity while the bullet is in flight, which a constant-velocity lead misses.
local motion = setmetatable({}, {__mode = 'k'})

local function trackMotion(ent)
	local root = ent.RootPart
	if not (root and root.Parent) then return end
	local now = os.clock()
	local samples = motion[ent]
	if not samples then
		samples = {}
		motion[ent] = samples
	end
	local last = samples[#samples]
	if last and now - last.t < 0.015 then return end
	samples[#samples + 1] = {t = now, p = root.Position}
	while #samples > 1 and now - samples[1].t > 0.35 do
		table.remove(samples, 1)
	end
end

-- Returns velocity and whether the target is in the air.
local function motionOf(ent)
	local root = ent.RootPart
	local velocity = root.AssemblyLinearVelocity
	local samples = motion[ent]
	if samples and #samples >= 3 then
		local first, last = samples[1], samples[#samples]
		local span = last.t - first.t
		if span > 0.08 and os.clock() - last.t < 0.2 then
			velocity = (velocity + (last.p - first.p) / span) * 0.5
		end
	end
	local airborne = false
	local humanoid = ent.Humanoid
	if humanoid then
		local ok, floor = pcall(function() return humanoid.FloorMaterial end)
		airborne = ok and floor == Enum.Material.Air
	end
	-- FloorMaterial reads Air on ladders, vehicles and some custom movement states, and projecting a fall
	-- from there aims far below a target that is not falling. Only a real vertical speed counts as air.
	if airborne and math.abs(velocity.Y) < 4 then airborne = false end
	if not airborne then velocity = Vector3.new(velocity.X, 0, velocity.Z) end
	return velocity, airborne
end

-- The game's gravity constant, read back from its own Ballistics: position at t = 1 with no speed.
local gravityCache
local function gravityConst()
	if gravityCache then return gravityCache end
	local source = kobalt.ballisticsOriginal and kobalt.ballisticsOriginal.position
	if source then
		local ok, point = pcall(source, Vector3.zero, Vector3.new(0, 0, 1), 0, 0, 1)
		if ok and typeof(point) == 'Vector3' and point.Y < 0 then
			gravityCache = -2 * point.Y
		end
	end
	return gravityCache
end

-- Collects every eligible enemy with the numbers each priority mode needs, so the scan walks the
-- entity list once no matter which mode is selected and the vision ray is only paid for when
-- something actually depends on it.
local function candidates(origin, aimDir)
	local limit = math.rad(MaxAngle.Value / 2)
	local range = aimRange()
	local needVision = VisibleOnly.Enabled and not Wallbang.Enabled
	local found = {}
	local stats = weaponStats()
	if AimPart.Value ~= 'Auto' then stats = nil end

	for _, ent in entitylib.List do
		if not eligible(ent) then continue end
		local part, frac, clear = aimPart(ent, origin, stats)
		if not part then continue end
		trackMotion(ent)

		local point = pointOn(ent, part, frac)
		local offset = point - origin
		local dist = offset.Magnitude
		if dist < 0.5 or dist > range then continue end

		local angle = math.acos(math.clamp(aimDir:Dot(offset / dist), -1, 1))
		if angle > limit then continue end
		if needVision then
			if clear == nil then clear = canSee(origin, part, point) end
			if not clear then continue end
		end

		found[#found + 1] = {
			entity = ent,
			part = part,
			frac = frac,
			dist = dist,
			angle = angle,
			health = (ent.Humanoid and ent.Humanoid.Health) or math.huge
		}
	end

	return found
end

local function better(a, b, mode)
	if mode == 'Distance' then return a.dist < b.dist end
	if mode == 'Health' then
		if a.health ~= b.health then return a.health < b.health end
		return a.angle < b.angle
	end
	return a.angle < b.angle
end

-- Same fields as candidates() returns; built for one entity (sticky / marker) without the cone
-- filter. Aim still only fires through pickTarget() when the entity is inside the cone.
local function entityPick(ent, origin, aimDir)
	if not eligible(ent) then return nil end
	local stats = AimPart.Value == 'Auto' and weaponStats() or nil
	local part, frac = aimPart(ent, origin, stats)
	if not (part and part.Parent) then return nil end
	local point = pointOn(ent, part, frac)
	local offset = point - origin
	local dist = offset.Magnitude
	if dist < 0.5 then return nil end
	return {
		entity = ent,
		part = part,
		frac = frac,
		dist = dist,
		angle = math.acos(math.clamp(aimDir:Dot(offset / dist), -1, 1)),
		health = (ent.Humanoid and ent.Humanoid.Health) or math.huge
	}
end

-- Keeps the chosen enemy for a moment after they stop being the best pick. Without this the
-- target flickers between two people standing near each other, every shot goes somewhere
-- different, and the indicator is unreadable.
local function pickTarget(origin, aimDir)
	local list = candidates(origin, aimDir)
	local now = os.clock()
	if #list == 0 then
		-- Weapon sway / getStats can empty the cone for a frame. Keep the lock for the marker; do not
		-- return a pick here or aimSolve would shoot outside Max Angle.
		if not (lockedTarget and now < lockedUntil and eligible(lockedTarget)) then
			lockedTarget = nil
			lockedUntil = 0
		end
		return nil
	end

	local mode = Priority.Value
	local best = list[1]
	local held
	for _, option in list do
		if option ~= best and better(option, best, mode) then best = option end
		if option.entity == lockedTarget then held = option end
	end

	-- The hold window only refreshes while the locked target is still the natural pick. This runs
	-- every frame now, so refreshing it unconditionally would hold a target forever.
	if best.entity == lockedTarget then
		lockedUntil = now + Sticky.Value
	elseif held and now < lockedUntil then
		best = held
	else
		lockedTarget = best.entity
		lockedUntil = now + Sticky.Value
	end
	return best
end

-- Rerolled on a timer rather than per shot so a burst is all-hit or all-miss, which looks like
-- aim rather than like a filter.
local function rollPassed()
	local now = os.clock()
	if now >= rollUntil then
		rollPass = math.random() * 100 <= HitChance.Value
		rollUntil = now + 0.25
	end
	return rollPass
end

-- ── Shot origin ──────────────────────────────────────────────────────────────
-- Mirrors WeaponClientService.fireOne:1305-1397. The solved direction is only correct if it is
-- solved from the same point the game is about to tell the server the bullet left.

local muzzleParams = RaycastParams.new()
muzzleParams.FilterType = Enum.RaycastFilterType.Exclude

local function firstPerson()
	if not cameraService then return false end
	local ok, mode = pcall(cameraService.getMode)
	mode = ok and mode or 'TPP'
	if mode ~= 'ADS' and mode ~= 'FPP' then return false end
	local okAlpha, alpha = pcall(cameraService.getEyeAlpha)
	if not okAlpha or type(alpha) ~= 'number' then return true end
	return alpha >= 0.97
end

local function muzzleAttachment(char)
	local arm = char:FindFirstChild('Right Arm')
	local root = arm and arm:FindFirstChild('RootPart')
	local weapon = root and root:IsA('Motor6D') and root.Part1
	if not weapon then return nil end
	return weapon:FindFirstChild('MuzzleTip') or weapon:FindFirstChild('Muzzle')
end

-- Same source fireOne uses for v150/v151 before it builds v154 (:1322-1352).
local function aimRay()
	local char = lplr.Character
	if char and char:GetAttribute('InVehicle') == true and vehicleService then
		local ok, pos, dir = pcall(vehicleService.getAimRay)
		if ok and typeof(pos) == 'Vector3' and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 then
			return pos, dir.Unit
		end
	end
	if cameraService then
		local ok, pos, dir = pcall(cameraService.getAimRay)
		if ok and typeof(pos) == 'Vector3' and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 then
			return pos, dir.Unit
		end
	end
	local camera = workspace.CurrentCamera
	if camera then return camera.CFrame.Position, camera.CFrame.LookVector end
	return nil, nil
end

local function shotOrigin(camPos, camDir)
	local char = lplr.Character
	if not char or not char.Parent then return camPos end
	if firstPerson() then
		return camPos + camDir * 0.3
	end
	local head = char:FindFirstChild('Head')
	local muzzle = muzzleAttachment(char)
	local origin = (muzzle and muzzle.WorldPosition) or (head and head.Position) or camPos
	-- The game falls back to the head when the muzzle is behind cover, so a third-person shot
	-- cannot be fired out of a wall.
	if muzzle and head then
		muzzleParams.FilterDescendantsInstances = {char, workspace.CurrentCamera}
		if workspace:Raycast(head.Position, origin - head.Position, muzzleParams) then
			origin = head.Position
		end
	end
	return origin
end

-- ── Solver ───────────────────────────────────────────────────────────────────

-- Solves the shot the way the game's own arc is built. Ballistics.position puts the bullet at
--   origin + dir * dist(v0, drag, t) - (0, G t^2 / 2, 0)
-- so a bullet reaches a point P at time t exactly when dir points at P raised by G t^2 / 2 and t is the
-- time to cover that raised distance. The target is where it will be at that same t, so the lead and
-- the drop depend on each other and are solved together (the game's separate intercept + aimDir
-- passes each estimate time from a different distance). Moving targets use the blended velocity, and
-- one in the air keeps falling under gravity. Falls back to the game's helpers if G cannot be read.
local function solveDirection(origin, part, frac, ent, stats)
	local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
	local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
	local point = pointOn(ent, part, frac)
	local g = gravityConst()

	if g and ballistics and ballistics.timeFor and ent.RootPart then
		local velocity, airborne = motionOf(ent)
		local accel = airborne and Vector3.new(0, -workspace.Gravity, 0) or Vector3.zero
		local flight = 0
		local predicted, raised = point, point
		for _ = 1, 10 do
			predicted = point + velocity * flight + accel * (0.5 * flight * flight)
			if airborne then
				-- A falling target lands; it does not keep falling through the ground.
				local ray = workspace:Raycast(point, Vector3.new(0, -400, 0), shiftParams)
				if ray and predicted.Y < ray.Position.Y + 1 then
					predicted = Vector3.new(predicted.X, ray.Position.Y + 1, predicted.Z)
				end
			end
			raised = predicted + Vector3.new(0, 0.5 * g * flight * flight, 0)
			local distance = (raised - origin).Magnitude
			local ok, time = pcall(ballistics.timeFor, v0, drag, distance)
			if not (ok and type(time) == 'number') then time = distance / math.max(v0, 1) end
			local settled = math.abs(time - flight) < 1e-4
			flight = time
			if settled then break end
		end
		local offset = raised - origin
		if offset.Magnitude > 0.0001 then
			return offset.Unit, predicted
		end
	end

	if ballistics and ballistics.intercept then
		local velocity = ent.RootPart and ent.RootPart.AssemblyLinearVelocity or Vector3.zero
		local ok, lead = pcall(ballistics.intercept, origin, point, velocity, v0, drag)
		if ok and typeof(lead) == 'Vector3' then point = lead end
	end
	if ballistics and ballistics.aimDir then
		local ok, dir = pcall(ballistics.aimDir, origin, point, v0, drag)
		if ok and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 then
			return dir.Unit, point
		end
	end
	local offset = point - origin
	if offset.Magnitude < 0.0001 then return nil end
	return offset.Unit, point
end

-- Set by aimSolve, read by the WeaponFire / WeaponHit hooks further down. One shot's worth.
local pendingShot

-- The per-frame pick from liveScan, so a shot fires at what the marker shows.
local livePick

-- Called from base.lua at the shot's first ballistics call, with the camera direction the weapon
-- is about to fire along. Returning nil leaves the shot exactly as the game built it.
local function aimSolve(camDir)
	currentTarget, currentPoint = nil, nil
	pendingShot = nil
	if not (alive() and SilentAim.Enabled) then return nil end
	if typeof(camDir) ~= 'Vector3' or camDir.Magnitude < 0.0001 then return nil end
	if not rollPassed() then return nil end

	local camera = workspace.CurrentCamera
	if not camera then return nil end
	local camPos, unit = aimRay()
	if not camPos then return nil end
	local origin = shotOrigin(camPos, unit)

	-- Selection is judged against the cursor; the shot still leaves along the direction the game
	-- built, which is what the solver replaces below.
	-- Fire at the target the marker is showing. Re-picking here with the shot's elevated direction
	-- could choose someone else, which is why the shot and the marker used to disagree.
	local pick = livePick
	if not (pick and not pick.stickyOnly and os.clock() - pick.at < 0.15 and pick.part.Parent
		and pick.entity.Alive ~= false and eligible(pick.entity)) then
		pick = pickTarget(origin, aimReference(camera, unit))
	end
	if not pick then return nil end

	local stats = weaponStats()
	local dir, point = solveDirection(origin, pick.part, pick.frac, pick.entity, stats)
	if not dir then return nil end

	currentTarget, currentPoint, currentDist = pick.entity, point, pick.dist
	targetinfo.Targets[pick.entity] = os.clock() + 1

	-- Handed to the remote hooks below, which run later in the same shot.
	pendingShot = {
		entity = pick.entity,
		part = pick.part,
		frac = pick.frac,
		point = point,
		origin = origin,
		dir = dir,
		stats = stats,
		at = os.clock()
	}

	if Debug.Enabled then
		print(('[KOBALT] aim -> %s %s at %.0f studs'):format(
			pick.entity.Player and pick.entity.Player.Name or 'npc',
			pick.part.Name,
			pick.dist
		))
	end
	return dir
end

-- ── Origin shift ────────────────────────────────────────────────────────────
--
-- The server re-simulates the shot from the origin and direction WeaponFire carries, then checks
-- the WeaponHit claim against that simulation. Origins are *assertions*, so moving one changes what
-- the replay starts from -- but a moved origin only lands if the client's own walk agrees with it.
--
-- Why the old version failed, from the decompile (WeaponClientService:1414-1540):
--
--   local v154, v155           -- v154 is the shot origin, fixed before any hook runs
--   local t_14 = { origin = v154, dir = v165, ... }   Fire:FireServer(t_14)   (:1417)
--   local t_15 = { origin = v154, dir = val_1, ... }  table.insert(t_5, t_15)  (:1526)
--                                                            ^ the claim source
--
-- stepSegment computes every point of the walk from t_15.origin (:1016,:1023), and that is what
-- produces WeaponHit. Rewriting only t_14 sent the server an origin the walk never used, the walk
-- still stopped at the same wall, and no claim went out: a shifted shot was a WeaponFire with no
-- matching WeaponHit.
--
-- What actually makes it land: redirect the walk's trajectory too. The walk is built after the
-- remote send but in the same frame, and both read Ballistics.position. base.lua's position hook
-- claims the first call made with the real origin and walks that call and the rest of the frame
-- from the shifted point -- the same point WeaponFire carries. So the claim is derived from the
-- shifted start and is consistent with what the server replays.
--
-- The one thing this cannot fix is the other side of the trade: a shifted origin contradicts your
-- replicated position, and the server may bound where a shot may start (unverified; see
-- RE/kobalt/ANTICHEAT.md §6.1 and tests/kobalt_hitclaim_probe.luau). Shift Distance is the knob.
--
-- There is still no Force Hit. A hand-built WeaponHit needs fly/hitPos/hitNormal that match the
-- server's replay; the walk's own claim already does, so overriding it only creates disagreement.

pcall(function()
	net = require(game:GetService('ReplicatedStorage').RELOCATED_MODULES.Utilities.Net)
end)

local function flightTime(stats, distance)
	local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
	local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
	if ballistics and ballistics.timeFor then
		local ok, value = pcall(ballistics.timeFor, v0, drag, distance)
		if ok and type(value) == 'number' then return value end
	end
	return distance / v0
end

-- ── Origin scan ──────────────────────────────────────────────────────────────
-- Everything that decides whether a shot can reach its aim point from a given origin, and where
-- to move the claimed origin when it cannot.

-- Walks the shot the way both simulations do: Ballistics.position in short time slices from the
-- origin along the solved direction, each slice tested as a segment. A straight line from the
-- origin to the target ignores drop, so at range it calls an arc clear that clips a ledge.
local ARC_SLICE = (ballistics and type(ballistics.MAX_SEG) == 'number' and ballistics.MAX_SEG > 0) and ballistics.MAX_SEG or 0.05
-- Slices are spread evenly over the whole flight rather than stepping a fixed 0.05 s and giving up
-- after N, so a long shot is judged end to end and a short one is not over-sampled. Bounded because
-- v0/drag come from the weapon stats table and this runs inside the FireServer hook.
local ARC_MIN_STEPS, ARC_MAX_STEPS = 4, 20

-- The game despawns a bullet at maxT = min(timeFor(v0, drag, stats.range), 4) (fireOne:1535). A point
-- that takes longer than that to reach is out of range for the shot no matter what is in the way.
local function maxFlight(stats, v0, drag)
	local range = stats and type(stats.range) == 'number' and stats.range or nil
	local limit = 3
	if range and ballistics and ballistics.timeFor then
		local ok, value = pcall(ballistics.timeFor, v0, drag, range)
		if ok and type(value) == 'number' then limit = value end
	end
	return math.min(limit, 4)
end

-- Walks the solved arc the way both simulations do. Returns nil when it reaches `distance` clear (or
-- cannot be evaluated), false when the flight is longer than the shot can last, and otherwise the
-- point where the arc is stopped.
local function arcStop(origin, dir, stats, distance)
	if not (ballistics and ballistics.position) then return nil end
	local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
	local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
	local total = flightTime(stats, distance)
	if type(total) ~= 'number' or total ~= total or total <= 0 then return nil end
	if total > maxFlight(stats, v0, drag) + 1e-3 then return false end
	local steps = math.clamp(math.ceil(total / ARC_SLICE), ARC_MIN_STEPS, ARC_MAX_STEPS)
	local previous = origin
	for step = 1, steps do
		local ok, point = pcall(ballistics.position, origin, dir, v0, drag, total * step / steps)
		if not (ok and typeof(point) == 'Vector3') then return nil end
		local hit = segmentBlocker(previous, point)
		if hit then return hit.Position end
		previous = point
	end
	return nil
end

-- Whether a shot leaving `origin` along its solved arc reaches the aim point unobstructed.
local function pointReachable(origin, ent, part, frac, stats)
	shiftParams.FilterDescendantsInstances = ignoreList(part)
	local dir, lead = solveDirection(origin, part, frac, ent, stats)
	if not dir then return false end
	return arcStop(origin, dir, stats, (lead - origin).Magnitude) == nil
end

-- Picks what to shoot at when the chosen point is behind cover. With Auto aim, first any other
-- zone that is already clear from the real origin (no shift needed), then the best zone that a
-- shifted origin can reach. Returns origin, part, frac, moved.
--
-- Cost matters here: this runs inside the FireServer hook, so every ray is delay on the shot. One
-- origin scan for the chosen zone is the common case and is tried first; the other zones are only
-- searched when that misses and only the two best are considered.
local function resolveBlocked(origin, ent, part, frac, stats)
	if pointReachable(origin, ent, part, frac, stats) then return origin, part, frac, nil end

	-- Another zone of the same body with a clear line from the origin we are actually firing from.
	-- This is the one part of the old origin search that could land, because it changes which part
	-- the shot is aimed at rather than where the server is told the shot started.
	local options = AimPart.Value == 'Auto' and zoneOptions(ent, stats) or {}
	for _, option in ipairs(options) do
		if (option.part ~= part or option.frac ~= frac)
			and pointReachable(origin, ent, option.part, option.frac, stats) then
			return origin, option.part, option.frac, nil
		end
	end
	return nil
end

-- Where to claim the shot started when it cannot leave from your muzzle. Starts just past the wall
-- the arc hits and steps toward the target, up to Shift Steps, and takes the first origin with a
-- clear line and arc: the closest one to you that the server's replay can carry to the target.
--
-- Two limits keep a through-wall shot as unremarkable as it can be. The origin never lands inside
-- the target's own body -- one touching a player is not a hidden wallbang, it reads as a teleport --
-- and it never goes further out than the weapon's own range.
local SHIFT_HYSTERESIS = 1.5

-- Clear gap kept past the target: half its real body depth (trueSize, so an expanded hitbox does not
-- count) plus a margin, and never less than 5 studs.
local function bodyGap(ent, part)
	local half = trueSize(ent, part) * 0.5
	return math.max(half.X, half.Z) + SHIFT_HYSTERESIS
end

-- Live state for the shift bar. cells[i] is the verdict on candidate i ('ok', 'blocked', 'inside');
-- found is the 1-based candidate that landed (0 = none) and past is how far beyond the wall it sits.
local shiftPreview = {
	at = 0,
	steps = 4,
	found = 0,
	tested = 0,
	blocked = false,
	reason = nil,
	cells = {},
	past = 0
}

-- Why the last search gave up, for the status line. 'ok' and 'clear' need no note.
local SHIFT_REASON = {
	range = 'NO LINE  out of range',
	noRoom = 'NO LINE  no room past wall',
	blocked = 'NO LINE  no clear origin'
}
-- Closest an origin may sit to the wall face, so it is out of the wall rather than inside it.
local SHIFT_EDGE = 0.75

local insideParams = OverlapParams.new()
insideParams.FilterType = Enum.RaycastFilterType.Exclude
local terrain = workspace.Terrain

-- Whether a point is inside solid terrain. Terrain is not a part, so the part overlap query cannot see
-- it; read the voxel the point sits in instead. Water and air are open.
local function insideTerrain(point)
	local ok, solid = pcall(function()
		local cell = terrain:WorldToCell(point)
		local min = terrain:CellCenterToWorld(cell.X, cell.Y, cell.Z) - Vector3.new(2, 2, 2)
		local materials, occupancy = terrain:ReadVoxels(Region3.new(min, min + Vector3.new(4, 4, 4)), 4)
		local material = materials[1][1][1]
		return occupancy[1][1][1] > 0.5 and material ~= Enum.Material.Air and material ~= Enum.Material.Water
	end)
	return ok and solid == true
end

-- Whether a point is buried in something solid: map parts or terrain. A candidate inside a wall passes
-- every ray test (a ray that starts inside a part never hits it) yet is a nonsense place to claim a
-- shot started. Glass and anything the game's passThrough lets a bullet through do not count.
local function insideSolid(point, ignore)
	insideParams.FilterDescendantsInstances = ignore
	local store = shared.__kobaltPassThrough
	local pass = store and store.original
	for _, hit in workspace:GetPartBoundsInRadius(point, 0.6, insideParams) do
		if hit ~= terrain and hit.CanCollide and not collectionService:HasTag(hit, 'Glass') then
			local ok, passes = true, false
			if pass then ok, passes = pcall(pass, hit) end
			if not (ok and passes) then return true end
		end
	end
	return insideTerrain(point)
end

-- Marches along the line to the target from just outside the wall face, one stud at a time, up to
-- Shift Distance past the wall. Samples inside geometry (parts or terrain) or without a line to the
-- target are skipped for free; each open sample with a line gets the full arc test, up to Shift Steps
-- of them, and the first that passes is taken, so the claimed origin is the nearest honest one. Works
-- through any number of walls and over terrain, because it looks for open space rather than assuming
-- the first point past the wall is it.
-- Returns candidate, its 1-based index, how many arcs were judged, a reason, the per-candidate
-- verdicts and how far past the wall it landed. nil when nothing blocks the arc or nothing works.
--
-- Cost: one arc walk for the wall, at most 48 cheap samples and Shift Steps arc walks. This runs inside
-- the FireServer hook, so it stays bounded by the settings.
local SHIFT_SAMPLE = 1
local SHIFT_MAX_SAMPLES = 48

local function shiftOrigin(origin, part, frac, target, ent, stats)
	local reach = ShiftDistance.Value
	if reach <= 0 then return nil, nil, 0, 'off' end
	local tests = ignoreList(part)
	shiftParams.FilterDescendantsInstances = tests
	local dir, lead = solveDirection(origin, part, frac, ent, stats)
	if not dir then return nil, nil, 0, 'off' end
	local wall = arcStop(origin, dir, stats, (lead - origin).Magnitude)
	if wall == false then return nil, nil, 0, 'range' end
	if typeof(wall) ~= 'Vector3' then return nil, nil, 0, 'clear' end
	local line = target - origin
	local length = line.Magnitude
	if length < 1 then return nil, nil, 0, 'off' end
	local unit = line / length
	local gap = math.max(bodyGap(ent, part), 5)
	local wallDist = math.max((wall - origin):Dot(unit), 0)
	local first = wallDist + SHIFT_EDGE
	local last = math.min(length - gap, wallDist + reach)
	if length - gap <= first then return nil, nil, 0, 'noRoom' end
	local budget = math.max(ShiftSteps.Value, 1)
	local cells = {}
	local buried = 0
	local dist = first
	for _ = 1, SHIFT_MAX_SAMPLES do
		if dist > last + 1e-3 or #cells >= budget then break end
		local candidate = origin + unit * dist
		if insideSolid(candidate, tests) then
			buried += 1
		elseif segmentClear(candidate, target, tests) then
			if pointReachable(candidate, ent, part, frac, stats) then
				cells[#cells + 1] = 'ok'
				return candidate, #cells, #cells, 'ok', cells, dist - wallDist
			end
			cells[#cells + 1] = 'blocked'
		end
		dist += SHIFT_SAMPLE
	end
	if #cells == 0 then cells[1] = buried > 0 and 'inside' or 'blocked' end
	return nil, nil, #cells, 'blocked', cells
end

local function installWeaponHooks()
	if not net or not kobalt.remoteFilters then return end

	local okFire, fireRemote = pcall(net.event, 'WeaponFire')
	local okHit, hitRemote = pcall(net.event, 'WeaponHit')
	if not (okFire and fireRemote and okHit and hitRemote) then return end

	-- Shots the game has already claimed a hit for, so Thick Bullet never sends a second claim.
	local claimedShots, claimedCount = {}, 0

	-- The game's own claim for a shot on an expanded hitbox lands on the inflated surface, which is
	-- outside the part the server checks. Pull it back inside the real box. Headshot Override moves a
	-- body claim onto the head of the same character first.
	kobalt.remoteFilters[hitRemote] = function(_, payload)
		if type(payload) ~= 'table' then return end
		if payload.shotId ~= nil then
			claimedCount += 1
			if claimedCount > 200 then
				table.clear(claimedShots)
				claimedCount = 1
			end
			claimedShots[payload.shotId] = true
		end
		local part = payload.part
		if typeof(part) == 'Instance' and part:IsA('BasePart') and typeof(payload.hitPos) == 'Vector3' then
			local ent = entitylib.getEntity(part.Parent)
			if ent then
				local head = ent.Head
				if kobalt.headshotOverride and head and head.Parent and part ~= head and isEnemy(ent) then
					payload.part = head
					payload.hitPos = clampToTrueBox(ent, head, payload.hitPos)
					part = head
				end
				if expandedBy(ent, part) > 0 then
					payload.hitPos = clampToTrueBox(ent, part, payload.hitPos)
				end
			end
		end
	end

	-- Thick Bullet: the game's walk is a hairline ray, so a shot that passes beside a body claims
	-- nothing. This walks the same arc with a sphere of the chosen radius and, if the game made no claim
	-- of its own, sends one for the first enemy part the thick bullet touches before cover.
	local function thickAssist(payload)
		local radius = kobalt.thickBullet
		if not (radius and radius > 0 and type(payload) == 'table' and ballistics) then return end
		local origin, dir, id = payload.origin, payload.dir, payload.shotId
		if not (typeof(origin) == 'Vector3' and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 and id ~= nil) then return end
		local stats = weaponStats()
		local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
		local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
		dir = dir.Unit
		task.spawn(function()
			local params = RaycastParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			local ignore = table.clone(bulletExclude())
			local tracers = workspace:FindFirstChild('__vapeTracers')
			if tracers then ignore[#ignore + 1] = tracers end
			local store = shared.__kobaltPassThrough
			local pass = store and store.original
			local limit = maxFlight(stats, v0, drag)
			local previous, t = origin, 0
			while t < limit - 1e-4 do
				local nextT = math.min(t + 0.06, limit)
				local ok, point = pcall(ballistics.position, origin, dir, v0, drag, nextT)
				if not (ok and typeof(point) == 'Vector3') then return end
				local from = previous
				for _ = 1, 6 do
					local offset = point - from
					if offset.Magnitude < 0.001 then break end
					params.FilterDescendantsInstances = ignore
					local hit = workspace:Spherecast(from, radius, offset, params)
					if not hit then break end
					local inst = hit.Instance
					local passes = collectionService:HasTag(inst, 'Glass')
					if not passes and pass then
						local okPass, value = pcall(pass, inst)
						passes = okPass and value
					end
					if not passes then
						local model = inst:FindFirstAncestorOfClass('Model')
						local ent = model and entitylib.getEntity(model)
						if ent and inst:IsA('BasePart') and eligible(ent) then
							local span = (point - previous).Magnitude
							local share = span > 0.0001 and math.clamp((hit.Position - previous).Magnitude / span, 0, 1) or 1
							local fly = t + (nextT - t) * share
							-- Give the game's own walk the time it needs to claim first.
							task.wait(fly + 0.3)
							if claimedShots[id] or not alive() then return end
							claimedShots[id] = true
							kobalt.fireServer(hitRemote, {
								shotId = id,
								part = inst,
								hitPos = hit.Position,
								hitNormal = hit.Normal,
								fly = fly,
								pellet = 1
							})
						end
						return
					end
					ignore[#ignore + 1] = inst
					from = hit.Position + offset.Unit * 0.05
				end
				previous, t = point, nextT
			end
		end)
	end

	local function shape(_, payload)
		local shot = pendingShot
		pendingShot = nil
		kobalt.tracerHint = nil

		if not (SilentAim.Enabled and shot and type(payload) == 'table') then return end
		-- A solve whose shot never reached the remote; do not attach it to someone else's.
		if os.clock() - shot.at > 0.5 then return end
		-- The target can die or despawn between the solve and the send; do not claim on a corpse.
		if not (shot.part.Parent and eligible(shot.entity)) then return end

		-- What the walk was solved from. The claim is only consistent if the server is told the same.
		local claimed = typeof(payload.origin) == 'Vector3' and payload.origin or shot.origin
		local origin = claimed
		-- The direction was solved from a mirror of the game's origin. If the real one differs (muzzle
		-- animation, a different camera frame), lead and drop are solved from the wrong point; redo
		-- them from what is actually being sent.
		if (origin - shot.origin).Magnitude > 0.05 then
			local dir, point = solveDirection(origin, shot.part, shot.frac, shot.entity, shot.stats)
			if dir then
				payload.dir = dir
				shot.point = point or shot.point
			end
		end
		local target = shot.point
		local moved

		-- A blocked shot first tries the free fix: another zone of the same body with a clear line
		-- from where you actually stand. That costs the server's observation nothing.
		if Wallbang.Enabled and typeof(target) == 'Vector3' and shot.part.Parent then
			local _, part, frac = resolveBlocked(origin, shot.entity, shot.part, shot.frac, shot.stats)
			if part and part.Parent and (part ~= shot.part or frac ~= shot.frac) then
				shot.part, shot.frac = part, frac
				-- Re-solve from the same origin so lead and drop still land on the new zone.
				local dir, point = solveDirection(origin, shot.part, shot.frac, shot.entity, shot.stats)
				payload.dir = dir or (pointOn(shot.entity, shot.part, shot.frac) - origin).Unit
				target = point or target
				shot.point = target
			end
		end

		-- Still blocked: claim it started somewhere the arc is clear, and have the walk agree.
		--
		-- The origin goes out in WeaponFire and, through base.lua's position hook, into the walk
		-- fireOne builds a few lines later in this same frame -- that walk derives the WeaponHit
		-- claim from the shifted point, which is the half the old origin shift was missing. The
		-- direction is re-solved from the shifted origin so lead and drop still land on the target.
		if not moved and OriginShift.Enabled and typeof(target) == 'Vector3' and shot.part.Parent
			and not pointReachable(origin, shot.entity, shot.part, shot.frac, shot.stats) then
			local candidate, index, _, _, cells, past = shiftOrigin(origin, shot.part, shot.frac, target, shot.entity, shot.stats)
			if candidate then
				local dir, point = solveDirection(candidate, shot.part, shot.frac, shot.entity, shot.stats)
				if dir then
					payload.origin, payload.dir = candidate, dir
					origin, target = candidate, point or target
					shot.point = target
					-- from must be the real muzzle (v154), not the shifted origin — see base position hook.
					moved = {from = claimed, to = candidate}
					shiftAt = os.clock()
					shiftPreview.found, shiftPreview.tested, shiftPreview.steps = index, index, ShiftSteps.Value
					shiftPreview.reason, shiftPreview.cells, shiftPreview.past = 'ok', cells, past
				end
			end
		end

		-- No zone and no clear origin reaches: arm the client's pass-through for this shot only.
		if not moved and Wallbang.Enabled and typeof(target) == 'Vector3'
			and not pointReachable(origin, shot.entity, shot.part, shot.frac, shot.stats) then
			wallbangUntil = os.clock() + math.min(flightTime(shot.stats, (target - origin).Magnitude) + 0.4, 4.5)
		end

		-- Handed to base.lua's position hook, which the walk hits on the next lines of fireOne.
		if moved and shared.__kobaltShot then
			shared.__kobaltShot.pendingOrigin = moved
		end

		-- The client draws its tracer from the muzzle along the path the game built, so a Wallbang
		-- shot would look like a miss. BulletTracers reads this at the tracer call that follows this
		-- send in fireOne and pierces cover only when Wallbang was armed for this shot.
		if typeof(payload.dir) == 'Vector3' then
			kobalt.tracerHint = {
				origin = origin,
				dir = payload.dir,
				wallbang = Wallbang.Enabled and not moved and os.clock() < wallbangUntil,
				orange = moved ~= nil,
				at = os.clock()
			}
		end
		-- For hit effects, when the tracer's own endpoint is not the target (blocked, pierced).
		kobalt.lastShotTarget = {entity = shot.entity, point = target, at = os.clock()}
	end

	kobalt.remoteFilters[fireRemote] = function(self, payload)
		shape(self, payload)
		pcall(thickAssist, payload)
	end
end

-- ── Wallbang ─────────────────────────────────────────────────────────────────
-- The client walks its own bullet and stops at the first part Hitbox.passThrough rejects. Letting
-- everything except enemy bodies and vehicles through means the walk reaches the target and the
-- WeaponHit claim is sent. The server still arbitrates; this only removes the client's own veto.

local realPassThrough
local wallbangActive = false

local function belongsToEntity(part)
	local model = part:FindFirstAncestorOfClass('Model')
	while model do
		if entitylib.getEntity(model) then return true end
		model = model:FindFirstAncestorOfClass('Model')
	end
	return false
end

if hitbox then
	local store = shared.__kobaltPassThrough
	if not store then
		store = {original = hitbox.passThrough}
		shared.__kobaltPassThrough = store
	end
	realPassThrough = store.original
	hitbox.passThrough = function(part)
		if not (wallbangActive and alive() and os.clock() < wallbangUntil) then return realPassThrough(part) end
		if realPassThrough(part) then return true end
		if typeof(part) ~= 'Instance' or not part:IsA('BasePart') then return false end
		local vehicles = workspace:FindFirstChild('Vehicles')
		if vehicles and part:IsDescendantOf(vehicles) then return false end
		return not belongsToEntity(part)
	end
end

local function setWallbang(on)
	if on and not realPassThrough then
		vape:CreateNotification('Wallbang', 'Hitbox unavailable, wallbang inactive', 8, 'alert')
	end
	wallbangActive = on and realPassThrough ~= nil
end

-- ── Drawings ─────────────────────────────────────────────────────────────────
--
-- The indicator tracks the locked target every frame rather than only redrawing on a shot, so it
-- reads as a lock you can trust before you pull the trigger. Corner brackets rather than a full
-- box, because a box around a player at distance is the same few pixels as the player.

local drawConn, fovCircle
local marker = {}
status = {}
local shiftBar = {}
local SHIFT_BAR_CELLS = 8

local CLEAR_COLOUR = Color3.fromRGB(120, 230, 140)
local WARN_COLOUR = Color3.fromRGB(240, 190, 90)
local BLOCKED_COLOUR = Color3.fromRGB(235, 110, 110)
local IDLE_COLOUR = Color3.fromRGB(150, 160, 175)

-- Whether the locked target can actually be shot from where the bullet will leave. Worth saying
-- out loud: with Wallbang on, "no line" is not a miss, which is why the two read differently.
local function visibilityState()
	local ent = lockedTarget
	if not (SilentAim.Enabled and ent) then return nil end
	if not (ent.Character and ent.Character.Parent) then return nil end
	local camera = workspace.CurrentCamera
	if not camera then return nil end

	local camPos, camDir = aimRay()
	if not camPos then return nil end
	local origin = shotOrigin(camPos, camDir)
	local part, frac = aimPart(ent, origin, AimPart.Value == 'Auto' and weaponStats() or nil)
	if not (part and part.Parent) then return nil end
	if canSee(origin, part, pointOn(ent, part, frac)) then
		return 'VISIBLE', CLEAR_COLOUR
	end
	if wallbangActive then return 'THROUGH WALL', WARN_COLOUR end
	return 'NO LINE', BLOCKED_COLOUR
end

-- Whether the locked target can be hit at all, for the status line. There is no origin search to
-- report any more: the shot leaves from your real muzzle, so the only question is whether a zone
-- with a clear line exists from there. pointReachable is one arc walk, cheap enough per frame.
local aimStatus = {at = 0, clear = false, zone = nil, target = nil}
local AIM_STATUS_INTERVAL = 0.12
local SHIFT_PREVIEW_INTERVAL = 0.14

local function updateAimStatus()
	if not SilentAim.Enabled then
		aimStatus.target = nil
		return
	end
	local pick = livePick
	if not (pick and pick.part and pick.part.Parent and not pick.stickyOnly) then
		if lockedTarget and os.clock() < lockedUntil then
			aimStatus.target = lockedTarget
		else
			aimStatus.target = nil
		end
		return
	end
	local now = os.clock()
	if aimStatus.target == pick.entity and now - aimStatus.at < AIM_STATUS_INTERVAL then return end
	aimStatus.at, aimStatus.target = now, pick.entity

	local camera = workspace.CurrentCamera
	if not camera then return end
	local camPos, camDir = aimRay()
	if not camPos then return end
	local origin = shotOrigin(camPos, camDir)
	local stats = weaponStats()
	if pointReachable(origin, pick.entity, pick.part, pick.frac, stats) then
		aimStatus.clear, aimStatus.zone = true, nil
		return
	end
	-- Not clear where it is aimed: name the zone that would be, if one is.
	local options = AimPart.Value == 'Auto' and zoneOptions(pick.entity, stats) or {}
	if type(options) ~= 'table' then options = {} end
	for _, option in ipairs(options) do
		if (option.part ~= pick.part or option.frac ~= pick.frac)
			and pointReachable(origin, pick.entity, option.part, option.frac, stats) then
			aimStatus.clear, aimStatus.zone = true, option.part.Name
			return
		end
	end
	aimStatus.clear = false
end

local function updateShiftBarPreview()
	shiftPreview.blocked = false
	if not (optionsReady and SilentAim.Enabled and OriginShift.Enabled and ShiftBar.Enabled) then
		return
	end
	local pick = livePick
	if not (pick and pick.part and pick.part.Parent and not pick.stickyOnly) then return end
	if aimStatus.clear then return end

	-- The bar holds the shot that just fired for a moment, so it shows what happened, not a new search.
	local now = os.clock()
	if now - shiftAt < 0.65 then
		shiftPreview.blocked = true
		return
	end
	if now - shiftPreview.at < SHIFT_PREVIEW_INTERVAL then
		shiftPreview.blocked = true
		return
	end
	shiftPreview.at = now
	shiftPreview.blocked = true

	local camPos, camDir = aimRay()
	if not camPos then return end
	local origin = shotOrigin(camPos, camDir)
	local target = currentPoint or pointOn(pick.entity, pick.part, pick.frac)
	local _, index, tested, reason, cells, past = shiftOrigin(origin, pick.part, pick.frac, target, pick.entity, weaponStats())
	shiftPreview.steps = ShiftSteps.Value
	shiftPreview.found = index or 0
	shiftPreview.tested = tested or 0
	shiftPreview.reason = reason
	shiftPreview.cells = cells or {}
	shiftPreview.past = past or 0
end

-- Text and colour for the status line. nil hides it.
local function aimState()
	if not SilentAim.Enabled then return nil end
	if not aimStatus.target then return 'LOCK  no target', IDLE_COLOUR end
	if aimStatus.clear and not aimStatus.zone then return 'LINE  clear', CLEAR_COLOUR end
	if aimStatus.clear then return ('LINE  clear on %s'):format(aimStatus.zone), CLEAR_COLOUR end
	if OriginShift.Enabled then
		-- Says whether the last blocked shot actually moved, not just that the option is on.
		if os.clock() - shiftAt < 0.6 then return 'NO LINE  shifted', WARN_COLOUR end
		if shiftPreview.blocked and SHIFT_REASON[shiftPreview.reason] then
			return SHIFT_REASON[shiftPreview.reason], BLOCKED_COLOUR
		end
		return 'NO LINE  shift armed', WARN_COLOUR
	end
	if wallbangActive then return 'NO LINE  wallbang', WARN_COLOUR end
	return 'NO LINE', BLOCKED_COLOUR
end

local function removeDrawings()
	if drawConn then
		drawConn:Disconnect()
		drawConn = nil
	end
	if fovCircle then
		pcall(function() fovCircle:Remove() end)
		fovCircle = nil
	end
	for _, obj in marker do
		pcall(function() obj:Remove() end)
	end
	table.clear(marker)
	for _, obj in status do
		pcall(function() obj:Remove() end)
	end
	table.clear(status)
	for _, obj in shiftBar do
		pcall(function() obj:Remove() end)
	end
	table.clear(shiftBar)
end

local function hideMarker()
	for key, obj in marker do
		if key ~= 'label' or obj then obj.Visible = false end
	end
end

-- WorldToViewportPoint's onScreen flag comes back nil on some executors, and Drawing.Visible
-- rejects nil. Derive it from the camera frame instead.
local function onScreen(point2, world, cf, viewport)
	return (world - cf.Position):Dot(cf.LookVector) > 0
		and point2.X >= 0 and point2.X <= viewport.X
		and point2.Y >= 0 and point2.Y <= viewport.Y
end

-- Screen-space extents of a character, from the root and head rather than every part: two
-- projections per frame instead of fifteen, and the result is stable while limbs animate.
local function screenBox(camera, ent)
	local root, head = ent.RootPart, ent.Head
	if not (root and head and root.Parent and head.Parent) then return nil end
	local cf = camera.CFrame
	local viewport = camera.ViewportSize

	local top = head.Position + Vector3.new(0, head.Size.Y, 0)
	local bottom = root.Position - Vector3.new(0, (ent.HipHeight or 3), 0)
	if (top - cf.Position):Dot(cf.LookVector) <= 0 then return nil end

	local topScreen = camera:WorldToViewportPoint(top)
	local bottomScreen = camera:WorldToViewportPoint(bottom)
	local height = math.abs(bottomScreen.Y - topScreen.Y)
	if height < 4 then height = 4 end
	local width = height * 0.6
	local centreX = (topScreen.X + bottomScreen.X) / 2
	local minY = math.min(topScreen.Y, bottomScreen.Y)

	local box = {
		x = centreX - width / 2,
		y = minY,
		w = width,
		h = height
	}
	if box.x + box.w < 0 or box.x > viewport.X or box.y + box.h < 0 or box.y > viewport.Y then
		return nil
	end
	return box
end

local function drawBrackets(box, colour)
	local arm = math.clamp(math.min(box.w, box.h) * 0.3, 3, 14)
	local corners = {
		{Vector2.new(box.x, box.y), Vector2.new(arm, 0), Vector2.new(0, arm)},
		{Vector2.new(box.x + box.w, box.y), Vector2.new(-arm, 0), Vector2.new(0, arm)},
		{Vector2.new(box.x, box.y + box.h), Vector2.new(arm, 0), Vector2.new(0, -arm)},
		{Vector2.new(box.x + box.w, box.y + box.h), Vector2.new(-arm, 0), Vector2.new(0, -arm)}
	}
	for index, corner in corners do
		local origin, across, down = corner[1], corner[2], corner[3]
		local a, b = marker['c' .. index .. 'a'], marker['c' .. index .. 'b']
		if not (a and b) then return end
		a.From, a.To, a.Color, a.Visible = origin, origin + across, colour, true
		b.From, b.To, b.Color, b.Visible = origin, origin + down, colour, true
	end
end

local function hideShiftBar()
	for _, obj in shiftBar do
		obj.Visible = false
	end
end

-- Fixed palette: dark glass track, one cell per tested origin.
local BAR_WIDTH, BAR_HEIGHT, BAR_PAD, BAR_GAP = 156, 8, 3, 3
local BAR_TRACK = Color3.fromRGB(12, 14, 20)
local BAR_IDLE = Color3.fromRGB(44, 50, 64)
local BAR_LANDED = Color3.fromRGB(72, 224, 168)
local BAR_BLOCKED = Color3.fromRGB(232, 92, 104)
local BAR_BURIED = Color3.fromRGB(244, 176, 66)

local function drawShiftBar(aim, y, radius)
	if not shiftBar.track then return y end
	if not (SilentAim.Enabled and OriginShift.Enabled and ShiftBar.Enabled) then
		hideShiftBar()
		return y
	end

	pcall(updateShiftBarPreview)
	local now = os.clock()
	local fired = now - shiftAt < 0.65
	if not (fired or shiftPreview.blocked) then
		hideShiftBar()
		return y
	end

	local count = math.clamp(shiftPreview.steps, 1, SHIFT_BAR_CELLS)
	local cells = shiftPreview.cells
	local found = shiftPreview.found
	local flash = fired and math.clamp(1 - (now - shiftAt) / 0.65, 0, 1) or 0

	local text, textColour
	if found > 0 then
		text, textColour = ('SHIFT  +%.1f studs'):format(shiftPreview.past), BAR_LANDED:Lerp(Color3.new(1, 1, 1), flash * 0.5)
	elseif SHIFT_REASON[shiftPreview.reason] then
		text, textColour = SHIFT_REASON[shiftPreview.reason]:gsub('NO LINE  ', 'NO ORIGIN  '), BAR_BLOCKED
	else
		text, textColour = 'SHIFT  scanning', Color3.fromRGB(170, 180, 198)
	end
	local label = shiftBar.label
	label.Text = text
	label.Color = textColour
	label.Position = Vector2.new(aim.X - label.TextBounds.X / 2, y + 4)
	label.Visible = true

	local top = y + 4 + 16
	local totalH = BAR_HEIGHT + BAR_PAD * 2
	local x = aim.X - BAR_WIDTH / 2
	local halo = found > 0 and BAR_LANDED or (cells[1] == 'inside' and BAR_BURIED or (shiftPreview.tested > 0 and BAR_BLOCKED or BAR_IDLE))

	shiftBar.glow.Size = Vector2.new(BAR_WIDTH + 4, totalH + 4)
	shiftBar.glow.Position = Vector2.new(x - 2, top - 2)
	shiftBar.glow.Color = halo
	shiftBar.glow.Transparency = 0.3 + 0.45 * flash
	shiftBar.glow.Visible = true

	shiftBar.track.Size = Vector2.new(BAR_WIDTH, totalH)
	shiftBar.track.Position = Vector2.new(x, top)
	shiftBar.track.Color = BAR_TRACK
	shiftBar.track.Transparency = 0.94
	shiftBar.track.Visible = true

	local cellW = (BAR_WIDTH - BAR_PAD * 2 - BAR_GAP * (count - 1)) / count
	for index = 1, SHIFT_BAR_CELLS do
		local cell = shiftBar['cell' .. index]
		if cell then
			cell.Visible = index <= count
			if index <= count then
				local verdict = cells[index]
				local colour = BAR_IDLE
				if verdict == 'ok' then
					colour = BAR_LANDED:Lerp(Color3.new(1, 1, 1), flash * 0.4)
				elseif verdict == 'blocked' then
					colour = BAR_BLOCKED
				elseif verdict == 'inside' then
					colour = BAR_BURIED
				end
				cell.Size = Vector2.new(math.max(cellW, 2), BAR_HEIGHT)
				cell.Position = Vector2.new(x + BAR_PAD + (index - 1) * (cellW + BAR_GAP), top + BAR_PAD)
				cell.Color = colour
				cell.Transparency = verdict and 1 or 0.5
			end
		end
	end

	return top + totalH + 6
end

-- The same pick a shot would make right now, solved the same way, so the marker, snapline and
-- status line show the lock before the trigger is pulled instead of only after a shot.
local function liveScan(camera)
	if not SilentAim.Enabled then
		livePick = nil
		lockedTarget, currentTarget, currentPoint, currentDist = nil, nil, nil, nil
		return
	end
	local camPos, camDir = aimRay()
	if not camPos then
		livePick = nil
		currentTarget, currentPoint, currentDist = nil, nil, nil
		return
	end
	local origin = shotOrigin(camPos, camDir)
	local pick = pickTarget(origin, aimReference(camera, camDir))
	if not pick and lockedTarget and os.clock() < lockedUntil then
		local hold = entityPick(lockedTarget, origin, camDir)
		if hold then
			hold.stickyOnly = true
			pick = hold
		end
	end
	if not pick then
		livePick = nil
		if not lockedTarget then
			currentTarget, currentPoint, currentDist = nil, nil, nil
		end
		return
	end
	pick.at = os.clock()
	pick.stickyOnly = pick.stickyOnly == true
	livePick = pick
	local _, point = solveDirection(origin, pick.part, pick.frac, pick.entity, weaponStats())
	currentTarget, currentPoint, currentDist = pick.entity, point or pointOn(pick.entity, pick.part, pick.frac), pick.dist
end

local function drawFrame()
	if not alive() then return removeDrawings() end
	if not optionsReady then return end
	local camera = workspace.CurrentCamera
	if not camera then return end
	local viewport = camera.ViewportSize
	local centre = Vector2.new(viewport.X / 2, viewport.Y / 2)
	local aim = aimScreenPoint(camera)
	local radius = 0

	liveScan(camera)

	if fovCircle then
		-- A cone at or past 180 degrees covers the whole screen, so there is no circle to draw.
		local show = SilentAim.Enabled and MaxAngle.Value < 180
		fovCircle.Visible = show
		if show then
			local halfFov = math.rad(camera.FieldOfView / 2)
			radius = math.tan(math.rad(MaxAngle.Value / 2)) / math.tan(halfFov) * (viewport.Y / 2)
			fovCircle.Position = aim
			fovCircle.Radius = radius
			fovCircle.Color = Color3.fromHSV(FovColor.Hue, FovColor.Sat, FovColor.Value)
		end
	end

	-- Stacked under the circle, so both lines sit with the cone they describe rather than in a
	-- corner you have to look away to read.
	local stackY = aim.Y + math.max(radius, 14) + 6
	if status.vis or shiftBar.track then
		pcall(updateAimStatus)
	end
	if status.vis then
		local y = stackY
		local visText, visColour = visibilityState()
		status.vis.Visible = visText ~= nil
		if visText then
			status.vis.Text = visText
			status.vis.Color = visColour
			status.vis.Position = Vector2.new(aim.X - status.vis.TextBounds.X / 2, y)
			y += 15
		end
		local aimText, aimColour = aimState()
		status.shift.Visible = aimText ~= nil
		if aimText then
			status.shift.Text = aimText
			status.shift.Color = aimColour
			status.shift.Position = Vector2.new(aim.X - status.shift.TextBounds.X / 2, y)
			y += 15
		end
		stackY = y
	end

	if shiftBar.track then
		drawShiftBar(aim, stackY, radius)
	end

	if not marker.label then return end
	if not (SilentAim.Enabled and lockedTarget) then return hideMarker() end

	local ent = lockedTarget
	local character = ent.Character
	if not (character and character.Parent) or ent.Alive == false then return hideMarker() end

	local box = screenBox(camera, ent)
	if not box then return hideMarker() end

	local colour = Color3.fromHSV(MarkerColor.Hue, MarkerColor.Sat, MarkerColor.Value)
	drawBrackets(box, colour)

	local name = ent.Player and (ent.Player.DisplayName or ent.Player.Name) or 'NPC'
	local distance = currentDist
	if not distance then
		local root = ent.RootPart
		distance = root and (root.Position - camera.CFrame.Position).Magnitude or 0
	end
	local health = ent.Humanoid and math.floor(ent.Humanoid.Health) or nil
	marker.label.Text = health
		and ('%s  %dm  %dhp'):format(name, distance, health)
		or ('%s  %dm'):format(name, distance)
	marker.label.Position = Vector2.new(box.x + box.w / 2 - marker.label.TextBounds.X / 2, box.y - 16)
	marker.label.Color = colour
	marker.label.Visible = true

	-- Aim point, so a shot that lands somewhere unexpected is visible as a lead or drop problem
	-- rather than just a miss.
	local point = currentPoint
	if point then
		local screen = camera:WorldToViewportPoint(point)
		local flat = Vector2.new(screen.X, screen.Y)
		local show = onScreen(flat, point, camera.CFrame, viewport)
		marker.dot.Visible = show
		if show then
			marker.dot.Position = flat
			marker.dot.Color = colour
		end
	else
		marker.dot.Visible = false
	end

	if Snapline.Enabled then
		marker.line.From = Vector2.new(centre.X, viewport.Y)
		marker.line.To = Vector2.new(box.x + box.w / 2, box.y + box.h)
		marker.line.Color = colour
		marker.line.Visible = true
	else
		marker.line.Visible = false
	end
end

-- Everything drawn, hidden in one go. A Drawing keeps showing whatever it last held, so if a frame
-- errors halfway the marker, brackets and text would otherwise sit on screen until the next
-- successful frame -- which never comes if the same error repeats.
local function hideAll()
	if fovCircle then fovCircle.Visible = false end
	for _, obj in marker do obj.Visible = false end
	for _, obj in status do obj.Visible = false end
	hideShiftBar()
end

local warnedAt = 0
local function redraw()
	local ok, err = pcall(drawFrame)
	if ok then return end
	pcall(hideAll)
	-- Keep the lock; a one-frame draw error should not wipe the target until sticky expires.
	if os.clock() - warnedAt > 5 then
		warnedAt = os.clock()
		warn('[KOBALT] SilentAim draw error: ' .. tostring(err))
	end
end

local function syncDrawings()
	if not optionsReady then return end
	local barOn = optionsReady and ShiftBar and ShiftBar.Enabled and OriginShift and OriginShift.Enabled
	local want = alive() and (FovCircle.Enabled or Marker.Enabled or StatusText.Enabled or barOn)
	if not want then return removeDrawings() end

	if FovCircle.Enabled and not fovCircle then
		fovCircle = Drawing.new('Circle')
		fovCircle.Thickness = 1
		fovCircle.NumSides = 64
		fovCircle.Filled = false
		fovCircle.Transparency = 1
	elseif not FovCircle.Enabled and fovCircle then
		pcall(function() fovCircle:Remove() end)
		fovCircle = nil
	end

	if StatusText.Enabled and not status.vis then
		for _, key in {'vis', 'shift'} do
			local text = Drawing.new('Text')
			text.Size = 13
			text.Center = false
			text.Outline = true
			text.Transparency = 1
			text.Visible = false
			status[key] = text
		end
	elseif not StatusText.Enabled and status.vis then
		for _, obj in status do
			pcall(function() obj:Remove() end)
		end
		table.clear(status)
	end

	if Marker.Enabled and not marker.label then
		for index = 1, 4 do
			for _, half in {'a', 'b'} do
				local line = Drawing.new('Line')
				line.Thickness = 2
				line.Transparency = 1
				line.Visible = false
				marker['c' .. index .. half] = line
			end
		end
		marker.line = Drawing.new('Line')
		marker.line.Thickness = 1
		marker.line.Transparency = 1
		marker.line.Visible = false
		marker.dot = Drawing.new('Circle')
		marker.dot.Radius = 3
		marker.dot.Filled = true
		marker.dot.NumSides = 12
		marker.dot.Transparency = 1
		marker.dot.Visible = false
		marker.label = Drawing.new('Text')
		marker.label.Size = 13
		marker.label.Center = false
		marker.label.Outline = true
		marker.label.Transparency = 1
		marker.label.Visible = false
	elseif not Marker.Enabled and marker.label then
		for _, obj in marker do
			pcall(function() obj:Remove() end)
		end
		table.clear(marker)
	end

	if ShiftBar and ShiftBar.Enabled and OriginShift and OriginShift.Enabled and not shiftBar.track then
		for _, key in {'glow', 'track'} do
			local sq = Drawing.new('Square')
			sq.Filled = true
			sq.Visible = false
			shiftBar[key] = sq
		end
		for index = 1, SHIFT_BAR_CELLS do
			local sq = Drawing.new('Square')
			sq.Filled = true
			sq.Visible = false
			shiftBar['cell' .. index] = sq
		end
		local text = Drawing.new('Text')
		text.Size = 12
		text.Center = false
		text.Outline = true
		text.Transparency = 1
		text.Visible = false
		shiftBar.label = text
	elseif not (ShiftBar and ShiftBar.Enabled) and shiftBar.track then
		for _, obj in shiftBar do
			pcall(function() obj:Remove() end)
		end
		table.clear(shiftBar)
	end

	if not drawConn then
		drawConn = runService.RenderStepped:Connect(redraw)
	end
end

-- ── Module ───────────────────────────────────────────────────────────────────

SilentAim = vape.Categories.Combat:CreateModule({
	Name = 'SilentAim',
	Function = function(callback)
		kobalt.aimActive = callback and true or false
		setWallbang(callback and Wallbang and Wallbang.Enabled)
		if not callback then
			currentTarget, currentPoint = nil, nil
		end
		syncDrawings()
	end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Redirects each shot onto the best enemy, solving lead and bullet drop the same way the game does'
})
Target = SilentAim:CreateTargets({Players = true})
Range = SilentAim:CreateSlider({
	Name = 'Range',
	Min = 10,
	Max = 1000,
	Default = 400,
	Suffix = ' studs',
	Tooltip = 'Used only without a ranged weapon equipped. With a gun out, max distance is that weapon\'s stats.range'
})
MaxAngle = SilentAim:CreateSlider({
	Name = 'Max Angle',
	Min = 5,
	Max = 360,
	Default = 180,
	Suffix = ' deg',
	Tooltip = '360 takes targets in any direction; lower values only take targets near your aim'
})
HitChance = SilentAim:CreateSlider({
	Name = 'Hit Chance',
	Min = 0,
	Max = 100,
	Default = 100,
	Suffix = '%'
})
AimPart = SilentAim:CreateDropdown({
	Name = 'Aim Part',
	List = {'Auto', 'Head', 'Torso', 'Root'},
	Tooltip = 'Auto picks the highest-damage zone for your weapon class that has a clear line, and falls back to other zones when cover or Origin Shift allow one. Works against expanded hitboxes: points are kept inside the real part'
})
Wallbang = SilentAim:CreateToggle({
	Name = 'Wallbang',
	Default = true,
	Function = function(callback)
		setWallbang(SilentAim.Enabled and callback)
	end,
	Tooltip = 'Last resort, after Origin Shift: when no zone and no clear origin reaches, that one shot ignores walls on the client. The server replays the shot itself and may still reject a through-wall hit'
})
VisibleOnly = SilentAim:CreateToggle({
	Name = 'Visible Only',
	Tooltip = 'Skip targets behind cover. Ignored while Wallbang is on'
})
Priority = SilentAim:CreateDropdown({
	Name = 'Priority',
	List = {'Crosshair', 'Distance', 'Health'},
	Tooltip = 'Crosshair takes whoever is nearest your aim, Health finishes the weakest first'
})
Sticky = SilentAim:CreateSlider({
	Name = 'Stickiness',
	Min = 0,
	Max = 3,
	Default = 0.7,
	Decimal = 10,
	Suffix = 's',
	Tooltip = 'Holds the current target this long after someone else becomes the better pick'
})
-- Origin Shift moves a blocked shot's claimed origin to the nearest point along the firing line
-- whose arc is clear, and redirects the client's own bullet walk to start there -- see the section
-- header above. Off by default: an origin far from your replicated position is the one claim the
-- server can contradict, and how far it tolerates that is unverified.
OriginShift = SilentAim:CreateToggle({
	Name = 'Origin Shift',
	Default = false,
	Function = syncDrawings,
	Tooltip = 'Blocked shot: claim it started just past the cover, and start the bullet walk there too so the hit claim agrees. The server may reject an origin far from where it sees you'
})
ShiftDistance = SilentAim:CreateSlider({
	Name = 'Shift Distance',
	Min = 1,
	Max = 40,
	Default = 6,
	Decimal = 10,
	Suffix = ' studs',
	Tooltip = 'How far past the wall the origin may go. Thicker walls need more'
})
ShiftSteps = SilentAim:CreateSlider({
	Name = 'Shift Steps',
	Min = 1,
	Max = 8,
	Default = 4,
	Tooltip = 'How many origins to test between the wall face and Shift Distance past it'
})
ShiftBar = SilentAim:CreateToggle({
	Name = 'Shift Bar',
	Default = true,
	Function = syncDrawings,
	Tooltip = 'One cell per tested origin: red blocked, amber inside cover, green where it landed'
})
FovCircle = SilentAim:CreateToggle({
	Name = 'FOV Circle',
	Default = true,
	Function = syncDrawings,
	Tooltip = 'Draws the Max Angle cone around the crosshair'
})
FovColor = SilentAim:CreateColorSlider({
	Name = 'FOV Color',
	Function = function() end,
	Darker = true
})
FollowMouse = SilentAim:CreateToggle({
	Name = 'FOV Follows Mouse',
	Default = true,
	Function = function() end,
	Darker = true,
	Tooltip = 'Measures the angle from the cursor instead of the screen centre. No effect while the mouse is locked'
})
StatusText = SilentAim:CreateToggle({
	Name = 'Status Text',
	Default = true,
	Function = syncDrawings,
	Tooltip = 'Shows under the circle whether the target has a clear line, and what origin shift is doing'
})
Marker = SilentAim:CreateToggle({
	Name = 'Target Marker',
	Default = true,
	Function = syncDrawings,
	Tooltip = 'Brackets the locked target with its name, distance and health, and marks the aim point'
})
Snapline = SilentAim:CreateToggle({
	Name = 'Snapline',
	Function = function() end,
	Darker = true,
	Tooltip = 'Line from the bottom of the screen to the locked target'
})
MarkerColor = SilentAim:CreateColorSlider({
	Name = 'Marker Color',
	Function = function() end,
	Darker = true
})

Debug = vape.Categories.Combat:CreateModule({
	Name = 'KOBALT Debug',
	Function = function() end,
	Tooltip = 'Prints each redirected shot to the console'
})

if ballistics then
	kobalt.aimSolve = aimSolve
else
	vape:CreateNotification('SilentAim', 'Ballistics unavailable, SilentAim inactive', 10, 'alert')
end

vape:Clean(function()
	kobalt.aimSolve = nil
	kobalt.aimActive = false
	wallbangActive = false
	pendingShot = nil
	removeDrawings()
end)

installWeaponHooks()

optionsReady = true
setWallbang(SilentAim.Enabled and Wallbang.Enabled)
syncDrawings()
return relocated, SilentAim, status, ballistics, net
end)()
-- ===== Combat/GunMods.lua =====
local relocated, Ballistics, loaded, store, GunMods = (function()

relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems
local Ballistics, WeaponStats, CameraService, WeaponService
loaded = pcall(function()
	local weapons = relocated.Gameplay.WeaponSystem.SystemPackage
	Ballistics = require(weapons.Ballistics)
	WeaponStats = require(weapons.WeaponStats)
end)
pcall(function()
	CameraService = require(relocated.Presentation.CameraSystem.SystemPackage.CameraClientService)
end)

-- Used to reach the live, already-equipped stats table. Failure must not block other mods.
local getLiveStats
pcall(function()
	if not WeaponService then
		WeaponService = require(relocated.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
	end
	getLiveStats = WeaponService.getStats
end)

store = shared.__kobaltGunOriginals or {}
shared.__kobaltGunOriginals = store
if CameraService and not store.camera then
	store.camera = {addRecoil = CameraService.addRecoil, kick = CameraService.kick, shake = CameraService.shake}
end
local cameraOriginal = store.camera or {}
-- Movement spread multipliers live in one config table that the weapon service reads on every shot.
-- The pristine copy is kept in shared so a reload cannot snapshot an already-edited table.
local WeaponConfig
pcall(function() WeaponConfig = require(relocated.Gameplay.WeaponSystem.SystemPackage.WeaponConfig) end)
local moveSaved = shared.__kobaltMoveSpread
if not moveSaved and WeaponConfig and type(WeaponConfig.MoveSpread) == 'table' then
	moveSaved = table.clone(WeaponConfig.MoveSpread)
	shared.__kobaltMoveSpread = moveSaved
end
-- Penalties only. Crouch and Prone are bonuses, and ADSMoveScale / VehicleRecoil are not spread.
local MOVE_PENALTIES = {'Walk', 'Run', 'Jump', 'VehicleSpread'}

local STAT_KEYS = {'recoil', 'aimPunch', 'v0', 'drag', 'sway', 'equipTime', 'adsTime', 'tbs', 'tbsByMode'}
local savedStats = {}
local flags = {spread = false, recoil = false, drop = false, flinch = false, instant = false, sway = false, equip = false, ads = false, rate = 1, bloom = false, moveSpread = false, speed = 1, headshot = false, thick = 0}
local ready = false
local NoMoveSpread
local GunMods, NoSpread, NoRecoil, NoDrop, NoFlinch, NoSway, InstantEquip, InstantADS, InstantBullet, FireRate, NoBloom, Zeroing
local FastBullet, BulletSpeed, HeadshotOverride, ThickBullet, BulletThickness

-- Also used for Zeroing slider
local WeaponService
pcall(function()
	WeaponService = require(relocated.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
end)

local function noop() end

local function zeroRecoil(recoil)
	local zeroed = table.clone(recoil)
	zeroed.V, zeroed.H, zeroed.Kick, zeroed.Bias, zeroed.Random, zeroed.KickMul = 0, 0, 0, 0, 0, 0
	-- WeaponClientService type-guards both of these (`#Recoil.Up > 0` / `#Recoil.Pattern > 0`)
	-- before `patternAt`, so clearing them is safe.
	zeroed.Pattern, zeroed.Up = {}, {}
	return zeroed
end

local function scaleTable(saved, fn)
	if type(saved) == 'number' then
		return fn(saved)
	elseif type(saved) == 'table' then
		local copy = table.clone(saved)
		for key, value in pairs(copy) do
			if type(value) == 'number' then
				copy[key] = fn(value)
			end
		end
		return copy
	end
	return saved
end

local function patch(stats)
	if type(stats) ~= 'table' then return end
	local saved = savedStats[stats]
	if not saved then
		saved = {}
		for _, key in STAT_KEYS do
			saved[key] = stats[key]
		end
		savedStats[stats] = saved
	end
	-- Snapshot spread table on first encounter (it's a nested table, needs a clone)
	if not saved.spread and type(stats.spread) == 'table' then
		saved.spread = table.clone(stats.spread)
	end
	-- Restore only the keys we snapshot; the stats table carries many fields we never touch
	-- (zoom, optic, damage...) and clearing it would break the weapon.
	for _, key in STAT_KEYS do
		stats[key] = saved[key]
	end
	-- Restore spread to pristine before applying any mod
	if saved.spread then
		stats.spread = table.clone(saved.spread)
	end
	if flags.recoil and saved.recoil then
		stats.recoil = zeroRecoil(saved.recoil)
		stats.aimPunch = 0
	end
	-- NoBloom: zero Bloom (amount added per shot) and BloomMax (ceiling).
	-- t_4.bloom += spread.Bloom each shot; with Bloom=0 it never grows. BloomMax=0 also clamps any
	-- residual accumulation to 0 on the next shot's min() call.
	if flags.bloom and stats.spread then
		stats.spread.Bloom = 0
		stats.spread.BloomMax = 0
	end
	if flags.instant and saved.v0 then
		stats.v0, stats.drag = 100000, 0
	elseif flags.speed > 1 and saved.v0 then
		-- Faster, not instant: the same arc and drag, started at a higher muzzle speed.
		stats.v0 = saved.v0 * flags.speed
	end
	if flags.sway and saved.sway then stats.sway = 0 end
	if flags.equip and saved.equipTime then stats.equipTime = 0 end
	if flags.ads and saved.adsTime then stats.adsTime = 0 end
	if flags.rate > 1 then
		-- ponytail: WeaponStats folds attachment modifiers into the value it returns, so dividing a
		-- modded gun's tbs by the fire rate stacks with those modifiers instead of replacing them.
		stats.tbs = scaleTable(saved.tbs, function(v) return v / flags.rate end)
		stats.tbsByMode = scaleTable(saved.tbsByMode, function(v) return v / flags.rate end)
	end
end

-- Root hook: WeaponStats.get is memoised per attachment set (sig = id|Muzzle|Grip|Optic|Mag|Stock),
-- so patching only `get(id)` leaves the equipped, attachment-keyed table untouched and every toggle
-- silently does nothing while wearing attachments. Wrapping get() patches each table as the game
-- first asks for it, with no polling and no need to rebuild the sig ourselves.
store.statsGet = store.statsGet or (loaded and WeaponStats.get)
if store.statsGet then
	WeaponStats.get = function(id, attachments)
		local stats = store.statsGet(id, attachments)
		if ready and alive() then patch(stats) end
		return stats
	end
end

local function applyFunctions()
	-- base.lua owns Ballistics.cone/elevate/position; assigning them here would drop SilentAim's
	-- aim redirect, which shares the same chokepoint.
	kobalt.noSpread = flags.spread
	kobalt.noDrop = flags.drop
	kobalt.headshotOverride = flags.headshot
	kobalt.thickBullet = flags.thick > 0 and flags.thick or nil
	if moveSaved and WeaponConfig then
		for _, key in MOVE_PENALTIES do
			if moveSaved[key] ~= nil then
				WeaponConfig.MoveSpread[key] = flags.moveSpread and 1 or moveSaved[key]
			end
		end
	end
	if CameraService then
		CameraService.addRecoil = flags.recoil and noop or cameraOriginal.addRecoil
		CameraService.kick = flags.recoil and noop or cameraOriginal.kick
		CameraService.shake = flags.flinch and noop or cameraOriginal.shake
	end
end

local function applyAll()
	if not (loaded and ready) then return end
	local on = GunMods.Enabled
	flags = {
		spread = on and NoSpread.Enabled or false,
		recoil = on and NoRecoil.Enabled or false,
		drop = on and NoDrop.Enabled or false,
		flinch = on and NoFlinch.Enabled or false,
		instant = on and InstantBullet.Enabled or false,
		sway = on and NoSway.Enabled or false,
		equip = on and InstantEquip.Enabled or false,
		ads = on and InstantADS.Enabled or false,
		rate = on and FireRate.Value or 1,
		bloom = on and NoBloom.Enabled or false,
		moveSpread = on and NoMoveSpread.Enabled or false,
		speed = (on and FastBullet.Enabled) and BulletSpeed.Value or 1,
		headshot = on and HeadshotOverride.Enabled or false,
		thick = (on and ThickBullet.Enabled) and BulletThickness.Value or 0
	}
	applyFunctions()
	-- A weapon equipped before we loaded never went through our get() wrapper, so patch it directly.
	if getLiveStats then
		pcall(function() patch(getLiveStats()) end)
	end
	-- Re-apply to every table we have already seen (toggling off must restore them).
	for stats in pairs(savedStats) do
		patch(stats)
	end
end

GunMods = vape.Categories.Combat:CreateModule({
	Name = 'Gun Mods',
	Function = function()
		applyAll()
	end,
	Tooltip = 'Client-side weapon tweaks'
})
NoSpread = GunMods:CreateToggle({Name = 'No Spread', Function = applyAll})
NoRecoil = GunMods:CreateToggle({Name = 'No Recoil', Function = applyAll, Tooltip = 'Zeroes weapon recoil and camera kick'})
NoDrop = GunMods:CreateToggle({Name = 'No Drop', Function = applyAll})
NoFlinch = GunMods:CreateToggle({Name = 'No Flinch', Function = applyAll, Tooltip = 'Removes camera shake when you take damage'})
NoSway = GunMods:CreateToggle({Name = 'No Sway', Function = applyAll})
InstantEquip = GunMods:CreateToggle({Name = 'Instant Equip', Function = applyAll})
InstantADS = GunMods:CreateToggle({Name = 'Instant ADS', Function = applyAll})
InstantBullet = GunMods:CreateToggle({Name = 'Instant Bullet', Function = applyAll})
FireRate = GunMods:CreateSlider({
	Name = 'Fire Rate',
	Min = 1,
	Max = 3,
	Decimal = 10,
	Default = 1,
	Function = applyAll,
	Suffix = 'x'
})
NoBloom = GunMods:CreateToggle({
	Name = 'No Bloom',
	Function = applyAll,
	Tooltip = 'Prevents spread from growing during sustained fire'
})
NoMoveSpread = GunMods:CreateToggle({
	Name = 'No Move Spread',
	Function = applyAll,
	Tooltip = 'Walking, running, jumping and vehicles stop widening spread. Crouch and prone bonuses stay'
})
FastBullet = GunMods:CreateToggle({
	Name = 'Fast Bullet',
	Function = applyAll,
	Tooltip = 'Raises muzzle speed by the Bullet Speed multiplier. Faster than stock but not instant; ignored while Instant Bullet is on'
})
BulletSpeed = GunMods:CreateSlider({
	Name = 'Bullet Speed',
	Min = 1,
	Max = 4,
	Decimal = 10,
	Default = 2,
	Function = applyAll,
	Suffix = 'x',
	Darker = true
})
HeadshotOverride = GunMods:CreateToggle({
	Name = 'Headshot Override',
	Function = applyAll,
	Tooltip = 'A hit claim on an enemy body is rewritten to land on that enemy\'s head. The server may still judge it against its own replay'
})
ThickBullet = GunMods:CreateToggle({
	Name = 'Thick Bullet',
	Function = applyAll,
	Tooltip = 'Walks the bullet arc with a sphere instead of a hairline; if it brushes an enemy the game missed, sends the claim itself'
})
BulletThickness = GunMods:CreateSlider({
	Name = 'Thickness',
	Min = 0.2,
	Max = 2,
	Decimal = 10,
	Default = 0.6,
	Function = applyAll,
	Suffix = ' studs',
	Darker = true
})
Zeroing = GunMods:CreateSlider({
	Name = 'Zeroing',
	Min = 25,
	Max = 800,
	Default = 100,
	Suffix = 'm',
	Tooltip = 'Bullet drop compensation distance',
	Function = function(val)
		if GunMods.Enabled and WeaponService and type(WeaponService.setZeroing) == 'function' then
			pcall(WeaponService.setZeroing, val)
		end
	end
})
-- The config table outlives this script, so leaving it edited after unload would keep the
-- movement spread mod on with no toggle to turn it off.
vape:Clean(function()
	if moveSaved and WeaponConfig then
		for _, key in MOVE_PENALTIES do
			if moveSaved[key] ~= nil then WeaponConfig.MoveSpread[key] = moveSaved[key] end
		end
	end
end)
ready = true
applyAll()
return relocated, Ballistics, loaded, store, GunMods
end)()
-- ===== Combat/BulletTracers.lua =====
local ballistics = (function()

-- Bullet tracers that fly the bullet's real arc in real time.
--
-- BallisticsFx.tracer is called once per pellet from fireOne with the muzzle position, the final
-- direction (after spread and SilentAim's redirect) and the weapon's real v0 and drag. Those are the
-- same inputs the game's own bullet walk uses, so the arc is rebuilt with Ballistics.position and
-- walked in the same 0.05 s slices stepSegment uses: it drops the way the bullet drops, ends where
-- the bullet ends (first solid, glass and ghost parts passed), and the streak travels at the bullet's
-- speed rather than appearing whole. Hooking this rather than a raycast means first person works,
-- because the camera ray the old version watched never runs there (WeaponClientService:1363).

ballistics = kobalt.ballistics
local runService = cloneref(game:GetService('RunService'))
local collectionService = game:GetService('CollectionService')

local BulletTracers, TracerColor, CoreWidth, GlowWidth, FadeTime, MissTracers, RealTime, TravelSpeed

local fx, weaponService
-- No cloneref: these are hooked, so they must be the module objects fireOne calls.
local weaponPackage = game:GetService('ReplicatedStorage').RELOCATED_MODULES.Systems.Gameplay.WeaponSystem.SystemPackage
pcall(function() fx = require(weaponPackage.BallisticsFx) end)
pcall(function() weaponService = require(weaponPackage.WeaponClientService) end)

local tracerFolder
local function ensureFolder()
	if tracerFolder and tracerFolder.Parent then return tracerFolder end
	tracerFolder = workspace:FindFirstChild('__vapeTracers') or Instance.new('Folder')
	tracerFolder.Name = '__vapeTracers'
	tracerFolder.Parent = workspace
	return tracerFolder
end

-- ── Segments ─────────────────────────────────────────────────────────────────
-- One manager fades every live segment, instead of a thread per segment.

local segments = {}
local MAX_SEGMENTS = 600
local managerConn

local function stepSegments()
	local now = os.clock()
	for index = #segments, 1, -1 do
		local seg = segments[index]
		local t = (now - seg.born) / seg.life
		if t >= 1 or not seg.core.Parent then
			seg.core:Destroy()
			seg.glow:Destroy()
			table.remove(segments, index)
		else
			seg.core.Transparency = t
			seg.glow.Transparency = 0.55 + t * 0.45
		end
	end
end

local function addSegment(from, to, color, coreWidth, glowWidth, life)
	local offset = to - from
	local dist = offset.Magnitude
	if dist < 0.05 then return end
	if #segments >= MAX_SEGMENTS then
		local old = table.remove(segments, 1)
		old.core:Destroy()
		old.glow:Destroy()
	end
	local folder = ensureFolder()
	local cf = CFrame.lookAt(from + offset / 2, to)

	local function part(name, width, transparency)
		local p = Instance.new('Part')
		p.Name = name
		p.Size = Vector3.new(width, width, dist)
		p.CFrame = cf
		p.Material = Enum.Material.Neon
		p.Color = color
		p.Transparency = transparency
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.CastShadow = false
		p.Parent = folder
		return p
	end

	segments[#segments + 1] = {
		core = part('TracerCore', coreWidth, 0),
		glow = part('TracerGlow', glowWidth, 0.55),
		born = os.clock(),
		life = life
	}
	if not managerConn then
		managerConn = runService.Heartbeat:Connect(stepSegments)
	end
end

-- ── Flight ───────────────────────────────────────────────────────────────────

local function realPassThrough()
	local store = shared.__kobaltPassThrough
	return store and store.original
end

local function excludeList()
	local list = {}
	if fx and fx.excludeList then
		local ok, value = pcall(fx.excludeList, nil)
		if ok and type(value) == 'table' then list = table.clone(value) end
	end
	if #list == 0 then
		for _, inst in {lplr.Character, workspace.CurrentCamera, workspace:FindFirstChild('Loot'), workspace:FindFirstChild('Projectiles')} do
			list[#list + 1] = inst
		end
	end
	list[#list + 1] = ensureFolder()
	return list
end

-- How long the game lets a bullet live: min(timeFor(v0, drag, range), 4) (fireOne:1535).
local function flightLimit(v0, drag)
	local limit = 3
	local stats
	if weaponService then
		local ok, value = pcall(weaponService.getStats)
		stats = ok and type(value) == 'table' and value or nil
	end
	if stats and type(stats.range) == 'number' and ballistics and ballistics.timeFor then
		local ok, value = pcall(ballistics.timeFor, v0, drag, stats.range)
		if ok and type(value) == 'number' then limit = value end
	end
	return math.min(limit, 4)
end

-- Walks the arc the way stepSegment does and returns the time and place the bullet ends.
-- `pierce` lets the walk run through everything but bodies, for a shot SilentAim armed Wallbang on.
-- Returns endT, endPos, hitPart (nil when the bullet runs out of range instead of hitting).
local function walkArc(origin, dir, v0, drag, pierce)
	local limit = flightLimit(v0, drag)
	local seg = (type(ballistics.MAX_SEG) == 'number' and ballistics.MAX_SEG > 0) and ballistics.MAX_SEG or 0.05
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local ignore = excludeList()
	local pass = realPassThrough()

	local previous, t = origin, 0
	while t < limit - 1e-4 do
		local nextT = math.min(t + seg, limit)
		local target = ballistics.position(origin, dir, v0, drag, nextT)
		local from = previous
		for _ = 1, 8 do
			local offset = target - from
			if offset.Magnitude < 0.001 then break end
			params.FilterDescendantsInstances = ignore
			local hit = workspace:Raycast(from, offset, params)
			if not hit then break end
			local inst = hit.Instance
			local passes = collectionService:HasTag(inst, 'Glass')
			if not passes and pass then
				local ok, value = pcall(pass, inst)
				passes = ok and value
			end
			if not passes and pierce then
				-- Only bodies stop a bullet Wallbang is carrying through cover.
				local model = inst:FindFirstAncestorOfClass('Model')
				passes = not (model and entitylib.getEntity(model))
			end
			if not passes then
				local span = (target - previous).Magnitude
				local frac = span > 0.0001 and math.clamp((hit.Position - previous).Magnitude / span, 0, 1) or 1
				return t + (nextT - t) * frac, hit.Position, inst
			end
			table.insert(ignore, inst)
			from = hit.Position + offset.Unit * 0.05
		end
		previous, t = target, nextT
	end
	return limit, ballistics.position(origin, dir, v0, drag, limit), nil
end

-- What the hit effects read to find where a hit landed. Recorded when the streak arrives.
kobalt.lastImpact = nil

local function entityOf(part)
	if not part then return nil end
	local model = part:FindFirstAncestorOfClass('Model')
	while model do
		local ent = entitylib.getEntity(model)
		if ent then return ent, model end
		model = model:FindFirstAncestorOfClass('Model')
	end
	return nil
end

local function tracerColour(saturationScale)
	return Color3.fromHSV(TracerColor.Hue or 0.6, (TracerColor.Sat or 1) * (saturationScale or 1), TracerColor.Value or 1)
end

local function fly(origin, dir, v0, drag, hint)
	if not (ballistics and ballistics.position) then return end
	if typeof(origin) ~= 'Vector3' or typeof(dir) ~= 'Vector3' or dir.Magnitude < 0.0001 then return end
	dir = dir.Unit
	v0 = type(v0) == 'number' and v0 > 1 and v0 or 2222
	drag = type(drag) == 'number' and drag or 0

	-- A tracer must always appear. A walk that errors falls back to a plain flight to the weapon's
	-- range, and a shot that hits nothing is still drawn (faintly) rather than skipped.
	local okWalk, endT, endPos, hitPart = pcall(walkArc, origin, dir, v0, drag, hint and hint.wallbang)
	if not okWalk then
		endT, endPos, hitPart = 0.6, nil, nil
		endPos = ballistics.position(origin, dir, v0, drag, endT)
	end

	local orange = hint and hint.orange
	local color = orange and Color3.fromRGB(255, 150, 40) or tracerColour(hitPart and 1 or (MissTracers.Enabled and 1 or 0.4))
	local faint = (hitPart or MissTracers.Enabled) and 1 or 0.5
	local core = (CoreWidth.Value or 3) / 100 * faint
	local glow = (GlowWidth.Value or 8) / 100 * faint
	local life = (FadeTime.Value or 4) / 10 * (hitPart and 1 or (MissTracers.Enabled and 1 or 0.6))
	if orange then core, glow, life = 0.06, 0.18, 0.8 end

	local function pointAt(t)
		if t >= endT then return endPos end
		return ballistics.position(origin, dir, v0, drag, t)
	end

	if RealTime.Enabled then
		local speed = math.max((TravelSpeed.Value or 100) / 100, 0.02)
		local start = os.clock()
		local previousPos = origin
		repeat
			runService.Heartbeat:Wait()
			if not alive() then return end
			local t = math.min((os.clock() - start) * speed, endT)
			local pos = pointAt(t)
			addSegment(previousPos, pos, color, core, glow, life)
			previousPos = pos
		until t >= endT
	else
		-- Whole arc at once, still curved: chunked along the flight rather than one straight line.
		local chunks = math.clamp(math.ceil(endT / 0.05), 1, 40)
		local previousPos = origin
		for index = 1, chunks do
			local pos = pointAt(endT * index / chunks)
			addSegment(previousPos, pos, color, core, glow, life)
			previousPos = pos
		end
	end

	if hitPart then
		local ent, model = entityOf(hitPart)
		kobalt.lastImpact = {
			position = endPos,
			part = hitPart,
			entity = ent,
			model = model,
			at = os.clock()
		}
	end
end

-- ── Module ───────────────────────────────────────────────────────────────────

BulletTracers = vape.Categories.Render:CreateModule({
	Name = 'Bullet Tracers',
	Function = function(callback)
		if not callback then
			for _, seg in segments do
				seg.core:Destroy()
				seg.glow:Destroy()
			end
			table.clear(segments)
		end
	end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Flies each bullet along its real arc at its real speed, so drop and travel time are visible'
})
TracerColor = BulletTracers:CreateColorSlider({
	Name = 'Tracer Color',
	Function = function() end
})
RealTime = BulletTracers:CreateToggle({
	Name = 'Real Time',
	Default = true,
	Tooltip = 'The streak travels at the bullet speed. Off draws the whole arc at once'
})
TravelSpeed = BulletTracers:CreateSlider({
	Name = 'Travel Speed',
	Min = 2,
	Max = 100,
	Default = 100,
	Suffix = '%',
	Darker = true,
	Tooltip = '100 is true bullet speed. Lower slows the tracer so the drop is easy to watch'
})
CoreWidth = BulletTracers:CreateSlider({
	Name = 'Core Width',
	Min = 1,
	Max = 10,
	Default = 3,
	Decimal = 10,
	Suffix = 'cm'
})
GlowWidth = BulletTracers:CreateSlider({
	Name = 'Glow Width',
	Min = 1,
	Max = 20,
	Default = 8,
	Decimal = 10,
	Suffix = 'cm'
})
FadeTime = BulletTracers:CreateSlider({
	Name = 'Fade Time',
	Min = 1,
	Max = 20,
	Default = 4,
	Decimal = 10,
	Suffix = '0ms',
	Tooltip = 'How long each part of the streak lingers; longer shows more of the arc'
})
MissTracers = BulletTracers:CreateToggle({
	Name = 'Miss Tracers',
	Tooltip = 'Draw misses at full strength instead of faint'
})

local lastDraw = 0

if fx and ballistics then
	-- Stock copy is kept across reinjection, since re-requiring hands back the hooked table.
	local store = shared.__kobaltTracerFx
	if not store then
		store = {original = fx.tracer}
		shared.__kobaltTracerFx = store
	end
	fx.tracer = function(origin, direction, v0, drag, ...)
		if alive() and BulletTracers.Enabled then
			-- SilentAim knows the origin and direction it actually sent and whether Wallbang is carrying
			-- the shot, which the muzzle position and unshifted path here cannot say.
			local hint = kobalt.tracerHint
			hint = hint and os.clock() - hint.at < 0.25 and hint or nil
			local now = os.clock()
			-- fireOne calls this once per pellet in the same instant; draw one.
			if now - lastDraw > 0.02 then
				lastDraw = now
				local from = hint and hint.origin or origin
				local dir = hint and hint.dir or direction
				task.spawn(function()
					local ok, err = pcall(fly, from, dir, v0, drag, hint)
					if not ok then warn('[KOBALT] tracer error: ' .. tostring(err)) end
				end)
			end
		end
		return store.original(origin, direction, v0, drag, ...)
	end
else
	vape:CreateNotification('Bullet Tracers', 'BallisticsFx unavailable, tracers inactive', 10, 'alert')
end

vape:Clean(function()
	if managerConn then managerConn:Disconnect() managerConn = nil end
	for _, seg in segments do
		seg.core:Destroy()
		seg.glow:Destroy()
	end
	table.clear(segments)
end)
return ballistics
end)()
-- ===== Combat/HitEffects.lua =====
;(function()

-- Hit sounds and hit effects.
--
-- Both hang off WeaponClientService.HitMarker, which fires with ("Hit" | "Headshot" | "Knock" | "Kill",
-- data) from the server's HitConfirm event (onHitConfirm, WeaponClientService:2011). That is the
-- server telling you a hit landed, so these only react to real hits, not to a bullet that merely
-- flew near someone. A Kill or Knock that was also a headshot arrives as "Kill"/"Knock" with
-- data.headshot set, so the headshot flag is read off the data as well as the kind.

local tweenService = cloneref(game:GetService('TweenService'))
local lighting = cloneref(game:GetService('Lighting'))
local soundService = cloneref(game:GetService('SoundService'))

local weaponService
pcall(function()
	weaponService = require(game:GetService('ReplicatedStorage').RELOCATED_MODULES.Systems.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
end)

local function classify(kind, data)
	if type(data) == 'table' and data.blocked then return nil end
	local headshot = kind == 'Headshot' or (type(data) == 'table' and data.headshot == true)
	if kind == 'Kill' then return headshot and 'KillHead' or 'Kill' end
	if kind == 'Knock' then return headshot and 'KnockHead' or 'Knock' end
	return headshot and 'Headshot' or 'Hit'
end

-- ── Hit sounds ───────────────────────────────────────────────────────────────

local HitSounds, SoundHead, SoundBody, SoundKill, SoundVolume, SoundPitch, CustomFile

local SOUND_FILE = 'newvape/assets/kobalt/headshot.mp3'
-- The Rust headshot clip. Used only to fetch the file once if it is not already in the workspace.
local SOUND_URL = 'https://www.myinstants.com/media/sounds/eaolwpzhgsba.mp3'
local getAsset = getcustomasset or getsynasset

local assetCache = {}
local fetching = {}

local function hasFile(path)
	local ok, found = pcall(isfile, path)
	return ok and found == true
end

local function ensureFolders()
	for _, folder in {'newvape', 'newvape/assets', 'newvape/assets/kobalt'} do
		pcall(function()
			if not isfolder(folder) then makefolder(folder) end
		end)
	end
end

-- Resolves a workspace file to a playable asset id. Never blocks the caller: the download, when one
-- is needed, runs on its own thread and the first hit after it finishes is the first to play.
local function resolve(path)
	if assetCache[path] then return assetCache[path] end
	if not getAsset then return nil end
	if not hasFile(path) then
		if path == SOUND_FILE and not fetching[path] then
			fetching[path] = true
			task.spawn(function()
				ensureFolders()
				local ok, body = pcall(function() return game:HttpGet(SOUND_URL, true) end)
				if ok and type(body) == 'string' and #body > 1000 then
					pcall(writefile, path, body)
				else
					vape:CreateNotification('Hit Sounds', 'Rust headshot sound is missing from ' .. path, 8, 'alert')
				end
				fetching[path] = nil
			end)
		end
		return nil
	end
	local ok, asset = pcall(getAsset, path)
	if ok and asset then
		assetCache[path] = asset
		return asset
	end
	return nil
end

local function play(path, volume, pitch)
	local asset = resolve(path)
	if not asset then return end
	local sound = Instance.new('Sound')
	sound.SoundId = asset
	sound.Volume = volume
	sound.PlaybackSpeed = pitch
	sound.Parent = soundService
	sound:Play()
	sound.Ended:Once(function() sound:Destroy() end)
	-- A clip that never reports Ended (failed load) must not stay behind.
	task.delay(5, function() if sound.Parent then sound:Destroy() end end)
end

local function playFor(class)
	local path = SOUND_FILE
	local custom = CustomFile.Value
	if type(custom) == 'string' and custom ~= '' and hasFile(custom) then path = custom end

	local volume = SoundVolume.Value / 100
	local pitch = SoundPitch.Value / 100
	if class == 'Headshot' or class == 'KillHead' or class == 'KnockHead' then
		if SoundHead.Enabled then play(path, volume, pitch) end
	elseif class == 'Kill' or class == 'Knock' then
		-- A body kill reuses the clip lower and louder, so it reads as a different event.
		if SoundKill.Enabled then play(path, math.min(volume * 1.2, 10), pitch * 0.8) end
	else
		if SoundBody.Enabled then play(path, volume * 0.6, pitch * 1.4) end
	end
end

HitSounds = vape.Categories.Combat:CreateModule({
	Name = 'Hit Sounds',
	Function = function(callback)
		-- Warm the asset so the first hit is not the one that waits on it. resolve never yields.
		if callback then resolve(SOUND_FILE) end
	end,
	ExtraText = function() return 'Rust' end,
	Tooltip = 'Plays the Rust headshot sound when the server confirms a hit'
})
SoundHead = HitSounds:CreateToggle({Name = 'Headshot', Default = true})
SoundKill = HitSounds:CreateToggle({Name = 'Kill / Knock', Default = true, Tooltip = 'Body kills and knocks, at a lower pitch'})
SoundBody = HitSounds:CreateToggle({Name = 'Body Hit', Default = false, Tooltip = 'Ordinary hits, quieter and higher pitched'})
SoundVolume = HitSounds:CreateSlider({Name = 'Volume', Min = 0, Max = 300, Default = 100, Suffix = '%'})
SoundPitch = HitSounds:CreateSlider({Name = 'Pitch', Min = 50, Max = 200, Default = 100, Suffix = '%'})
CustomFile = HitSounds:CreateTextBox({
	Name = 'Custom File',
	Default = '',
	Function = function() end,
	Tooltip = 'Workspace path of your own sound (mp3 / ogg). Empty uses the Rust headshot clip'
})

-- ── Hit effects ──────────────────────────────────────────────────────────────

local HitEffects, FxHighlight, FxParticles, FxShockwave, FxScreen, FxBloom, FxColor, FxHeadColor, FxScale

local effectFolder
local function folder()
	if effectFolder and effectFolder.Parent then return effectFolder end
	effectFolder = workspace:FindFirstChild('__vapeTracers') or Instance.new('Folder')
	effectFolder.Name = '__vapeTracers'
	effectFolder.Parent = workspace
	return effectFolder
end

local function colourOf(slider)
	return Color3.fromHSV(slider.Hue, slider.Sat, slider.Value)
end

-- Where the hit landed. The tracer records where its streak arrived when that was a body; if the
-- bullet ended on cover (Wallbang, a shifted origin) SilentAim's aim point is the better answer.
local function impactFor()
	local now = os.clock()
	local impact = kobalt.lastImpact
	if impact and impact.entity and now - impact.at < 2 and impact.model and impact.model.Parent then
		return impact.position, impact.model
	end
	local aimed = kobalt.lastShotTarget
	if aimed and now - aimed.at < 2 and aimed.entity and aimed.entity.Character and aimed.entity.Character.Parent then
		return aimed.point, aimed.entity.Character
	end
	return nil, nil
end

local function tweenOut(instance, seconds, goal, style)
	local tween = tweenService:Create(instance, TweenInfo.new(seconds, style or Enum.EasingStyle.Quad, Enum.EasingDirection.Out), goal)
	tween:Play()
	return tween
end

local function highlightEffect(model, colour, head)
	local light = Instance.new('Highlight')
	light.Adornee = model
	light.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	light.FillColor = colour
	light.OutlineColor = colour
	light.FillTransparency = head and 0.15 or 0.4
	light.OutlineTransparency = 0
	light.Parent = folder()
	local life = head and 0.45 or 0.3
	tweenOut(light, life, {FillTransparency = 1, OutlineTransparency = 1})
	task.delay(life + 0.1, function() light:Destroy() end)
end

local function particleEffect(position, colour, scale, head)
	local anchor = Instance.new('Part')
	anchor.Anchored = true
	anchor.CanCollide = false
	anchor.CanQuery = false
	anchor.CanTouch = false
	anchor.Transparency = 1
	anchor.Size = Vector3.one * 0.2
	anchor.Position = position
	anchor.Parent = folder()

	local emitter = Instance.new('ParticleEmitter')
	emitter.Texture = 'rbxasset://textures/particles/sparkles_main.dds'
	emitter.Color = ColorSequence.new(colour)
	emitter.LightEmission = 1
	emitter.Lifetime = NumberRange.new(0.25, 0.55)
	emitter.Speed = NumberRange.new(14 * scale, 32 * scale)
	emitter.SpreadAngle = Vector2.new(180, 180)
	emitter.Drag = 5
	emitter.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.5 * scale),
		NumberSequenceKeypoint.new(1, 0)
	})
	emitter.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(1, 1)
	})
	emitter.Rate = 0
	emitter.Parent = anchor
	emitter:Emit(head and 36 or 18)
	task.delay(1.2, function() anchor:Destroy() end)
end

local function shockwaveEffect(position, colour, scale, head)
	local ring = Instance.new('Part')
	ring.Shape = Enum.PartType.Ball
	ring.Material = Enum.Material.Neon
	ring.Color = colour
	ring.Anchored = true
	ring.CanCollide = false
	ring.CanQuery = false
	ring.CanTouch = false
	ring.CastShadow = false
	ring.Transparency = 0.2
	ring.Size = Vector3.one * 0.3
	ring.Position = position
	ring.Parent = folder()
	local life = head and 0.4 or 0.28
	tweenOut(ring, life, {Size = Vector3.one * (head and 7 or 4.5) * scale, Transparency = 1})
	task.delay(life + 0.1, function() ring:Destroy() end)
end

-- The screen effects are Lighting post-processing, which is as close to a shader as a Roblox
-- client script gets. Each is created per hit and removed, so nothing is left behind in Lighting.
local function screenEffect(colour, head)
	local flash = Instance.new('ColorCorrectionEffect')
	flash.Name = '__vapeHitFlash'
	flash.TintColor = colour:Lerp(Color3.new(1, 1, 1), 0.35)
	flash.Saturation = head and 0.35 or 0.15
	flash.Brightness = head and 0.12 or 0.06
	flash.Parent = lighting
	local life = head and 0.28 or 0.18
	tweenOut(flash, life, {TintColor = Color3.new(1, 1, 1), Saturation = 0, Brightness = 0})
	task.delay(life + 0.1, function() flash:Destroy() end)
end

local function bloomEffect(head)
	local bloom = Instance.new('BloomEffect')
	bloom.Name = '__vapeHitBloom'
	bloom.Intensity = head and 1.6 or 0.8
	bloom.Size = head and 32 or 20
	bloom.Threshold = 0.8
	bloom.Parent = lighting
	local life = head and 0.35 or 0.22
	tweenOut(bloom, life, {Intensity = 0, Size = 0})
	task.delay(life + 0.1, function() bloom:Destroy() end)
end

local function onHit(kind, data)
	if not (HitEffects.Enabled and alive()) then return end
	local class = classify(kind, data)
	if not class then return end
	local head = class == 'Headshot' or class == 'KillHead' or class == 'KnockHead'
	local colour = colourOf(head and FxHeadColor or FxColor)
	local scale = FxScale.Value / 100

	local position, model = impactFor()
	if position then
		if FxHighlight.Enabled and model then highlightEffect(model, colour, head) end
		if FxParticles.Enabled then particleEffect(position, colour, scale, head) end
		if FxShockwave.Enabled then shockwaveEffect(position, colour, scale, head) end
	end
	if FxScreen.Enabled then screenEffect(colour, head) end
	if FxBloom.Enabled then bloomEffect(head) end
end

HitEffects = vape.Categories.Combat:CreateModule({
	Name = 'Hit Effects',
	Function = function() end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Highlight, particles, shockwave and screen effects on a server-confirmed hit'
})
FxHighlight = HitEffects:CreateToggle({Name = 'Highlight', Default = true, Tooltip = 'Glows the enemy through walls for a moment'})
FxParticles = HitEffects:CreateToggle({Name = 'Particles', Default = true})
FxShockwave = HitEffects:CreateToggle({Name = 'Shockwave', Default = true})
FxScreen = HitEffects:CreateToggle({Name = 'Screen Flash', Default = true, Tooltip = 'Quick colour-correction pulse'})
FxBloom = HitEffects:CreateToggle({Name = 'Bloom Pulse', Default = false, Tooltip = 'Quick bloom pulse; stronger on a headshot'})
FxScale = HitEffects:CreateSlider({Name = 'Size', Min = 25, Max = 300, Default = 100, Suffix = '%'})
FxColor = HitEffects:CreateColorSlider({Name = 'Hit Color', Function = function() end})
FxHeadColor = HitEffects:CreateColorSlider({Name = 'Headshot Color', Function = function() end})

if weaponService and weaponService.HitMarker then
	vape:Clean(weaponService.HitMarker:Connect(function(kind, data)
		local ok, err = pcall(onHit, kind, data)
		if not ok then warn('[KOBALT] hit effect error: ' .. tostring(err)) end
		local okSound, errSound = pcall(function()
			if HitSounds.Enabled and alive() then
				local class = classify(kind, data)
				if class then playFor(class) end
			end
		end)
		if not okSound then warn('[KOBALT] hit sound error: ' .. tostring(errSound)) end
	end))
else
	vape:CreateNotification('Hit Effects', 'HitMarker unavailable, hit sounds and effects inactive', 10, 'alert')
end
end)()
-- ===== Combat/HitConfirm.lua =====
;(function()

-- Hit confirmation flash: draws a brief crosshair burst whenever a hit registers.
-- Uses WeaponClientService.HitMarker (Signal) which fires on every confirmed hit.

local relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems
local WeaponService
pcall(function()
	WeaponService = require(relocated.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
end)

local HitConfirm, FlashColor, FlashSize, FlashThickness, FlashDuration

local lines = {}
local function destroyLines()
	for _, l in ipairs(lines) do
		pcall(function() l:Remove() end)
	end
	lines = {}
end

local function flash()
	if not (HitConfirm and HitConfirm.Enabled) then return end
	destroyLines()
	local vp = workspace.CurrentCamera.ViewportSize
	local cx, cy = vp.X / 2, vp.Y / 2
	local size = FlashSize.Value
	local thick = FlashThickness.Value
	local h, s, v = FlashColor.Hue, FlashColor.Sat, FlashColor.Value
	local color = Color3.fromHSV(h or 0, s or 0, v or 1)
	local gap = size * 0.3

	-- 4 lines: top, bottom, left, right
	local offsets = {
		{Vector2.new(0, -(gap)), Vector2.new(0, -(gap + size))},
		{Vector2.new(0,  (gap)), Vector2.new(0,  (gap + size))},
		{Vector2.new(-(gap), 0), Vector2.new(-(gap + size), 0)},
		{Vector2.new( (gap), 0), Vector2.new( (gap + size), 0)},
	}
	for _, o in ipairs(offsets) do
		local line = Drawing.new('Line')
		line.From = Vector2.new(cx + o[1].X, cy + o[1].Y)
		line.To = Vector2.new(cx + o[2].X, cy + o[2].Y)
		line.Color = color
		line.Thickness = thick
		line.Transparency = 1
		line.Visible = true
		lines[#lines + 1] = line
	end

	local duration = FlashDuration.Value / 10
	task.spawn(function()
		local start = os.clock()
		repeat
			local t = math.clamp((os.clock() - start) / duration, 0, 1)
			for _, l in ipairs(lines) do
				pcall(function() l.Transparency = 1 - t end)
			end
			task.wait()
		until t >= 1
		destroyLines()
	end)
end

HitConfirm = vape.Categories.Combat:CreateModule({
	Name = 'Hit Confirm',
	Function = function(callback)
		if not callback then destroyLines() end
	end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Flashes a crosshair burst on confirmed hits'
})
FlashColor = HitConfirm:CreateColorSlider({Name = 'Color', Function = function() end})
FlashSize = HitConfirm:CreateSlider({
	Name = 'Size',
	Min = 5,
	Max = 40,
	Default = 15,
	Decimal = 1,
	Suffix = 'px'
})
FlashThickness = HitConfirm:CreateSlider({
	Name = 'Thickness',
	Min = 1,
	Max = 5,
	Default = 2,
	Decimal = 10,
	Suffix = 'px'
})
FlashDuration = HitConfirm:CreateSlider({
	Name = 'Duration',
	Min = 1,
	Max = 10,
	Default = 3,
	Decimal = 10,
	Suffix = '0ms'
})

if WeaponService and WeaponService.HitMarker then
	vape:Clean(WeaponService.HitMarker:Connect(flash))
end
end)()
-- ===== Render/SpreadIndicator.lua =====
;(function()

-- Live spread circle: converts the weapon's current Hip/ADS spread angle to screen-space pixels
-- and draws a circle at the crosshair. Formula:
--   radius_px = tan(spreadRad) / tan(halfFovRad) * (viewportY / 2)

local relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems
local WeaponService
pcall(function()
	WeaponService = require(relocated.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
end)

local circle

local function getSpreadDeg()
	if not WeaponService then return nil end
	local ok, stats = pcall(WeaponService.getStats)
	if not ok or type(stats) ~= 'table' or type(stats.spread) ~= 'table' then return nil end
	local cam = workspace.CurrentCamera
	-- ADS when the camera is zoomed in (FieldOfView below default ~70)
	local isADS = cam and cam.FieldOfView < 60
	return isADS and stats.spread.ADS or stats.spread.Hip
end

local function spreadToRadius(deg)
	if not deg or deg <= 0 then return 0 end
	local cam = workspace.CurrentCamera
	if not cam then return 0 end
	local vp = cam.ViewportSize
	local halfFovRad = math.rad(cam.FieldOfView / 2)
	local spreadRad = math.rad(deg / 2)
	return math.tan(spreadRad) / math.tan(halfFovRad) * (vp.Y / 2)
end

local SpreadIndicator, IndicatorColor, IndicatorThickness, ShowWhenADS

SpreadIndicator = vape.Categories.Render:CreateModule({
	Name = 'Spread Indicator',
	Function = function(callback)
		if not callback then
			if circle then
				pcall(function() circle.Visible = false end)
			end
			return
		end
		if not circle then
			circle = Drawing.new('Circle')
			circle.Filled = false
			circle.NumSides = 64
		end
		repeat
			local deg = getSpreadDeg()
			local cam = workspace.CurrentCamera
			local isADS = cam and cam.FieldOfView < 60
			local visible = SpreadIndicator.Enabled and (not isADS or ShowWhenADS.Enabled) and deg and deg > 0
			circle.Visible = visible or false
			if visible then
				local vp = cam.ViewportSize
				circle.Position = Vector2.new(vp.X / 2, vp.Y / 2)
				circle.Radius = spreadToRadius(deg)
				local h, s, v = IndicatorColor.Hue, IndicatorColor.Sat, IndicatorColor.Value
				circle.Color = Color3.fromHSV(h or 0, s or 0, v or 1)
				circle.Thickness = IndicatorThickness.Value
				circle.Transparency = 1
			end
			task.wait(0.05)
		until not SpreadIndicator.Enabled or not alive()
		circle.Visible = false
	end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Draws a circle showing the current weapon spread cone'
})
IndicatorColor = SpreadIndicator:CreateColorSlider({Name = 'Color', Function = function() end})
IndicatorThickness = SpreadIndicator:CreateSlider({
	Name = 'Thickness',
	Min = 1,
	Max = 4,
	Default = 1,
	Decimal = 10,
	Suffix = 'px'
})
ShowWhenADS = SpreadIndicator:CreateToggle({
	Name = 'Show When ADS',
	Default = true,
	Tooltip = 'Show the circle while aiming down sights'
})
end)()
-- ===== Render/ViewmodelChanger.lua =====
;(function()

-- Viewmodel changer: separate material, color, and transparency settings for the weapon
-- and arms, in third person and first person alike.
--
-- Third person: char["Right Arm"]["RootPart"] Motor6D .Part1 (weapon), char arms.
-- First person: ViewmodelClientService builds workspace.CurrentCamera.Viewmodel. The arms are
-- the FPHands model inside it (ViewmodelArms.lua:143); everything else in it is the held item.
-- It is rebuilt on every equip, so new parts are caught as they are added, not on a timer.
--
-- The game keeps writing to these parts: ADS swaps Transparency between 1 and 0.011, tints the
-- sight Color, and setSkin rewrites sleeve TextureID and Color. A value saved once at first sight
-- goes stale, so each part remembers what was last written; a property that no longer matches
-- was changed by the game, and that becomes the new value to restore and to respect.

local function getWeaponModel(char)
	if not char then return nil end
	local arm = char:FindFirstChild('Right Arm')
	local root = arm and arm:FindFirstChild('RootPart')
	-- In KOBALT's rig 'RootPart' inside 'Right Arm' IS the Motor6D (confirmed in decompile:
	-- `return v29 and v29:IsA("Motor6D") and v29.Part1`). Do not search for a child Motor6D.
	return root and root:IsA('Motor6D') and root.Part1
end

local function getViewmodel()
	local cam = workspace.CurrentCamera
	return cam and cam:FindFirstChild('Viewmodel')
end

local function addParts(list, model)
	if not model then return end
	if model:IsA('BasePart') then list[#list + 1] = model end
	for _, desc in model:GetDescendants() do
		if desc:IsA('BasePart') then list[#list + 1] = desc end
	end
end

local function weaponParts()
	local list = {}
	addParts(list, getWeaponModel(lplr.Character))
	local vm = getViewmodel()
	if vm then
		for _, child in vm:GetChildren() do
			if child.Name ~= 'FPHands' then addParts(list, child) end
		end
	end
	return list
end

local function armParts()
	local list = {}
	local char = lplr.Character
	if char then
		for _, name in {'Right Arm', 'Left Arm'} do
			local arm = char:FindFirstChild(name)
			if arm then
				-- The arm is a BasePart in R6, but the weapon hangs off Right Arm's Motor6D and
				-- is a separate model, so only the arm and its accessories belong here.
				if arm:IsA('BasePart') then list[#list + 1] = arm end
				for _, desc in arm:GetDescendants() do
					if desc:IsA('BasePart') then list[#list + 1] = desc end
				end
			end
		end
	end
	local vm = getViewmodel()
	addParts(list, vm and vm:FindFirstChild('FPHands'))
	return list
end

local vmState = shared.__kobaltVmState or setmetatable({}, {__mode = 'k'})
shared.__kobaltVmState = vmState

local PROPS = {'Material', 'Color', 'Transparency'}

local function track(part)
	local s = vmState[part]
	if not s then
		s = {orig = {Material = part.Material, Color = part.Color, Transparency = part.Transparency}}
		if part:IsA('MeshPart') then s.orig.TextureID = part.TextureID end
		vmState[part] = s
	elseif s.wrote then
		for _, prop in PROPS do
			if part[prop] ~= s.wrote[prop] then s.orig[prop] = part[prop] end
		end
		if s.orig.TextureID ~= nil and part.TextureID ~= '' then s.orig.TextureID = part.TextureID end
	end
	return s
end

local function restorePart(part)
	local s = vmState[part]
	if not s then return end
	vmState[part] = nil
	if not part.Parent then return end
	if s.wrote then
		-- Leave anything the game changed since our last write alone.
		for _, prop in PROPS do
			if part[prop] == s.wrote[prop] then part[prop] = s.orig[prop] end
		end
	end
	if s.orig.TextureID ~= nil and part.TextureID == '' then
		pcall(function() part.TextureID = s.orig.TextureID end)
	end
	if s.appearance then
		for _, sa in s.appearance do pcall(function() sa.Parent = part end) end
	end
end

local function restoreAll()
	local parts = {}
	for part in vmState do parts[#parts + 1] = part end
	for _, part in parts do restorePart(part) end
end

local MATERIALS = {
	ForceField    = Enum.Material.ForceField,
	Neon          = Enum.Material.Neon,
	Glass         = Enum.Material.Glass,
	SmoothPlastic = Enum.Material.SmoothPlastic,
}

-- Returns active material enum for a toggle group, or nil for Default.
local function activeMaterial(group)
	for name, mat in MATERIALS do
		if group[name] and group[name].Enabled then
			return mat
		end
	end
	return nil
end

local ViewmodelChanger
local WepEnabled, WepFF, WepNeon, WepGlass, WepSmooth, WepColor, WepTransparency
local ArmEnabled, ArmFF, ArmNeon, ArmGlass, ArmSmooth, ArmColor, ArmTransparency
local weaponGroup, armGroup

local function paint(part, group)
	local s = track(part)
	local mat = activeMaterial(group.materials)
	local slider = group.color
	part.Material = mat or s.orig.Material
	part.Color = Color3.fromHSV(slider.Hue, slider.Sat, slider.Value)
	-- Parts the game is hiding right now (hitboxes, the ADS copy while hip-firing, hidden
	-- sleeves) stay hidden, and translucent ones (scope lenses) never become more opaque.
	if s.orig.Transparency < 0.99 then
		part.Transparency = math.max(s.orig.Transparency, group.transparency.Value or 0)
	else
		part.Transparency = s.orig.Transparency
	end
	-- A texture or SurfaceAppearance draws over Color entirely, so the chosen color would never
	-- show on KOBALT's meshes without lifting them while the changer is on.
	if s.orig.TextureID ~= nil and part.TextureID ~= '' then
		pcall(function() part.TextureID = '' end)
	end
	for _, child in part:GetChildren() do
		if child:IsA('SurfaceAppearance') then
			s.appearance = s.appearance or {}
			table.insert(s.appearance, child)
			pcall(function() child.Parent = nil end)
		end
	end
	-- Read back rather than storing what was assigned: Color and Transparency are quantized on
	-- write, and comparing against the unquantized value would look like a game change.
	s.wrote = {Material = part.Material, Color = part.Color, Transparency = part.Transparency}
end

local function applyGroup(parts, group)
	if not group.enabled.Enabled then
		for _, part in parts do restorePart(part) end
		return
	end
	for _, part in parts do
		if part.Parent then paint(part, group) end
	end
end

local function apply()
	if not (ViewmodelChanger and ViewmodelChanger.Enabled and weaponGroup and armGroup) then return end
	applyGroup(weaponParts(), weaponGroup)
	applyGroup(armParts(), armGroup)
end

-- Which group a newly added part belongs to, or nil if it is neither weapon nor arm.
local function groupFor(part)
	local vm = getViewmodel()
	if vm and part:IsDescendantOf(vm) then
		local hands = vm:FindFirstChild('FPHands')
		if hands and part:IsDescendantOf(hands) then return armGroup end
		return weaponGroup
	end
	local wep = getWeaponModel(lplr.Character)
	if wep and (part == wep or part:IsDescendantOf(wep)) then return weaponGroup end
	return nil
end

local function onAdded(desc)
	if not (ViewmodelChanger.Enabled and desc:IsA('BasePart')) then return end
	-- Deferred so the game finishes building the part (skin, TextureID, transparency) first.
	task.defer(function()
		if not (alive() and ViewmodelChanger.Enabled and desc.Parent) then return end
		local group = groupFor(desc)
		if group and group.enabled.Enabled then paint(desc, group) end
	end)
end

local loopToken = 0

ViewmodelChanger = vape.Categories.Render:CreateModule({
	Name = 'Viewmodel Changer',
	Function = function(callback)
		loopToken += 1
		if not callback then
			restoreAll()
			return
		end
		local token = loopToken
		local cam = workspace.CurrentCamera
		if cam then ViewmodelChanger:Clean(cam.DescendantAdded:Connect(onAdded)) end
		if lplr.Character then ViewmodelChanger:Clean(lplr.Character.DescendantAdded:Connect(onAdded)) end
		ViewmodelChanger:Clean(lplr.CharacterAdded:Connect(function(char)
			ViewmodelChanger:Clean(char.DescendantAdded:Connect(onAdded))
			task.wait(0.5)
			apply()
		end))
		-- The game rewrites Transparency and Color on ADS transitions, so re-assert often.
		repeat
			apply()
			task.wait(0.15)
		until token ~= loopToken or not alive()
		if not alive() then restoreAll() end
	end,
	ExtraText = function() return 'KOBALT' end,
	Tooltip = 'Change weapon and arm material, color, and transparency in first and third person'
})

-- ── Weapon group ────────────────────────────────────────────────────────────
WepEnabled = ViewmodelChanger:CreateToggle({Name = 'Weapon', Function = apply})
WepFF     = ViewmodelChanger:CreateToggle({Name = 'ForceField', Function = apply, Darker = true})
WepNeon   = ViewmodelChanger:CreateToggle({Name = 'Neon', Function = apply, Darker = true})
WepGlass  = ViewmodelChanger:CreateToggle({Name = 'Glass', Function = apply, Darker = true})
WepSmooth = ViewmodelChanger:CreateToggle({Name = 'SmoothPlastic', Function = apply, Darker = true})
WepColor  = ViewmodelChanger:CreateColorSlider({
	Name = 'Weapon Color',
	Function = function() apply() end,
	Darker = true
})
WepTransparency = ViewmodelChanger:CreateSlider({
	Name = 'Weapon Transparency',
	Min = 0, Max = 1, Decimal = 10, Default = 0,
	Function = apply, Darker = true
})

-- ── Arms group ───────────────────────────────────────────────────────────────
ArmEnabled = ViewmodelChanger:CreateToggle({Name = 'Arms', Function = apply})
ArmFF     = ViewmodelChanger:CreateToggle({Name = 'Arms ForceField', Function = apply, Darker = true})
ArmNeon   = ViewmodelChanger:CreateToggle({Name = 'Arms Neon', Function = apply, Darker = true})
ArmGlass  = ViewmodelChanger:CreateToggle({Name = 'Arms Glass', Function = apply, Darker = true})
ArmSmooth = ViewmodelChanger:CreateToggle({Name = 'Arms SmoothPlastic', Function = apply, Darker = true})
ArmColor  = ViewmodelChanger:CreateColorSlider({
	Name = 'Arms Color',
	Function = function() apply() end,
	Darker = true
})
ArmTransparency = ViewmodelChanger:CreateSlider({
	Name = 'Arms Transparency',
	Min = 0, Max = 1, Decimal = 10, Default = 0,
	Function = apply, Darker = true
})

weaponGroup = {
	enabled = WepEnabled, color = WepColor, transparency = WepTransparency,
	materials = {ForceField = WepFF, Neon = WepNeon, Glass = WepGlass, SmoothPlastic = WepSmooth}
}
armGroup = {
	enabled = ArmEnabled, color = ArmColor, transparency = ArmTransparency,
	materials = {ForceField = ArmFF, Neon = ArmNeon, Glass = ArmGlass, SmoothPlastic = ArmSmooth}
}

vape:Clean(restoreAll)

-- Options built while the module was already on (profile load) need one pass now that the
-- groups exist.
apply()
end)()
-- ===== Blatant/MovementMods.lua =====
local MovementConfig, MovementService, MovementMods = (function()

local movementPackage = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay.MovementSystem.SystemPackage
local MovementConfig, MovementService
local movementLoaded = pcall(function()
	MovementConfig = require(movementPackage.MovementConfig)
	MovementService = require(movementPackage.MovementClientService)
end)

local function deepClone(source)
	local copy = {}
	for key, value in pairs(source) do
		copy[key] = type(value) == 'table' and deepClone(value) or value
	end
	return copy
end

-- Write into the table that is already there, never replace it.
--
-- MovementClientService copies these tables into upvalues once, at module init:
--   local Speeds  = MovementConfig.Speeds    (MovementClientService:64)
--   local Stamina = MovementConfig.Stamina   (MovementClientService:101)
-- Assigning `config.Stamina = {...}` therefore changes nothing the service ever reads, which is
-- why Infinite Stamina and No ADS Slowdown silently did nothing. SprintByClass, JumpCooldown and
-- Lean are read live off the module (:3482, :3406, :4836) and did work -- that mismatch is what
-- made the failure look random.
--
-- Values are still always derived from the pristine snapshot rather than multiplied in place, so
-- applying twice is a no-op. The old in-place multiply is what compounded across reloads and fed
-- the server movement guard.
-- UsingItem is deliberately excluded: the service caps speed at `math.min(speed, Speeds.UsingItem)`
-- while the UsingItem attribute is set (healing/consuming), so scaling it would make a stationary
-- player read as moving at 1.5x+ the intended rate.
local function scaleInto(target, source, mult, skip)
	if type(target) ~= 'table' or type(source) ~= 'table' then return end
	for key, value in pairs(source) do
		if type(value) == 'table' then
			if type(target[key]) ~= 'table' then target[key] = {} end
			scaleInto(target[key], value, mult, skip)
		elseif type(value) == 'number' and not skip[key] then
			target[key] = value * mult
		else
			target[key] = value
		end
	end
end
local NEVER_SCALE = {BackwardFactor = true, UsingItem = true, MinToSprint = true, ResumeAt = true}

local movementSaved = movementLoaded and {
	speeds = deepClone(MovementConfig.Speeds),
	sprintByClass = deepClone(MovementConfig.SprintByClass),
	stamina = deepClone(MovementConfig.Stamina),
	jumpCooldown = MovementConfig.JumpCooldown,
	leanRequire = MovementConfig.Lean.RequireWeapon,
	drain = MovementService.drainStamina,
	setStance = MovementService.setStance
}

-- The module cache survives a Vape reload, and a reload re-runs this file while the previous edits
-- are still applied -- so the snapshot above can capture already-modded values and "restoring" would
-- restore the cheat. If the live config disagrees with a previously stored pristine copy, the stored
-- copy is the real original; trust it.
local pristineKey = '__vapeOriginalMovementConfig'
if movementLoaded then
	local pristine = shared[pristineKey]
	if type(pristine) == 'table' then
		movementSaved.speeds = pristine.speeds
		movementSaved.sprintByClass = pristine.sprintByClass
		movementSaved.stamina = pristine.stamina
		movementSaved.jumpCooldown = pristine.jumpCooldown
		movementSaved.leanRequire = pristine.leanRequire
		movementSaved.drain = pristine.drain or movementSaved.drain
		movementSaved.setStance = pristine.setStance or movementSaved.setStance
	else
		shared[pristineKey] = {
			speeds = movementSaved.speeds,
			sprintByClass = movementSaved.sprintByClass,
			stamina = movementSaved.stamina,
			jumpCooldown = movementSaved.jumpCooldown,
			leanRequire = movementSaved.leanRequire,
			drain = movementSaved.drain,
			setStance = movementSaved.setStance
		}
	end
end
local movementReady = false
local MovementMods, InfiniteStamina, NoAdsSlowdown, NoJumpCooldown, LeanAnywhere, SpeedBoost, InstantDrop, ProneAnywhere, SpoofStamina

-- Shadow stamina ledger. Runs the stock drain and regen rules against the pristine snapshot so
-- the number reported to the server keeps falling while you sprint, even though the local bar
-- never moves. Mirrors stepStamina (MovementClientService:3879).
local shadow = {value = nil, clock = os.clock(), restAt = 0}

local function shadowStamina()
	if not movementSaved then return nil end
	local stock = movementSaved.stamina
	local maximum = stock.Max or 100
	if shadow.value == nil then shadow.value = maximum end

	local now = os.clock()
	local step = math.clamp(now - shadow.clock, 0, 0.5)
	shadow.clock = now

	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	local sprinting = false
	if root and char:GetAttribute('Sprinting') == true then
		local velocity = root.AssemblyLinearVelocity
		sprinting = Vector2.new(velocity.X, velocity.Z).Magnitude > 1
	end

	if sprinting then
		shadow.value = math.max(0, shadow.value - (stock.SprintDrain or 12) * step)
		shadow.restAt = now
	elseif now - shadow.restAt >= (stock.RegenDelay or 1) then
		shadow.value = math.min(maximum, shadow.value + (stock.Regen or 10) * step)
	end
	return math.floor(shadow.value)
end

local function applyMovement()
	if not (movementLoaded and movementReady) then return end
	local config = MovementConfig
	local rate = MovementMods.Enabled and SpeedBoost.Value or 1

	-- Everything derives from the pristine snapshot, so applying twice is a no-op instead of a stack.
	scaleInto(config.Speeds, movementSaved.speeds, rate, NEVER_SCALE)
	scaleInto(config.SprintByClass, movementSaved.sprintByClass, rate, NEVER_SCALE)
	scaleInto(config.Stamina, movementSaved.stamina, 1, NEVER_SCALE)
	config.JumpCooldown = movementSaved.jumpCooldown
	config.Lean.RequireWeapon = movementSaved.leanRequire
	MovementService.drainStamina = movementSaved.drain
	MovementService.setStance = movementSaved.setStance
	if not MovementMods.Enabled then return end

	if NoAdsSlowdown.Enabled then
		config.Speeds.Aim = config.Speeds.Stand.Run
		config.Speeds.AimCrouch = config.Speeds.Crouch.Run
	end
	if InfiniteStamina.Enabled then
		local stamina = config.Stamina
		stamina.SprintDrain, stamina.SwimSprintDrain, stamina.JumpCost = 0, 0, 0
		if type(stamina.VaultCost) == 'table' then
			for kind in pairs(stamina.VaultCost) do
				stamina.VaultCost[kind] = 0
			end
		end
		MovementService.drainStamina = function() end
		-- The server runs its own stamina ledger with ServerSlack = 25 (RE/kobalt/ANTICHEAT.md
		-- section 2.2), so claiming a full bar while sprinting diverges from it without limit and
		-- is exactly the shape the guard looks for. Report a believable bar instead; MoveState
		-- Governor applies this when it forwards the payload.
		shared.__kobaltStaminaClaim = SpoofStamina.Enabled and shadowStamina or nil
	else
		shared.__kobaltStaminaClaim = nil
	end
	if NoJumpCooldown.Enabled then config.JumpCooldown = 0 end
	if LeanAnywhere.Enabled then config.Lean.RequireWeapon = false end
	if ProneAnywhere.Enabled then
		local savedSetStance = movementSaved.setStance
		MovementService.setStance = function(stance, ...)
			savedSetStance(stance, ...)
			-- canProne may block the transition; force the attribute so the server sees Prone regardless.
			if stance == 'Prone' then
				local char = lplr.Character
				if char then char:SetAttribute('Stance', 'Prone') end
			end
		end
	end
end

MovementMods = vape.Categories.Blatant:CreateModule({
	Name = 'Movement Mods',
	Function = function()
		applyMovement()
	end,
	Tooltip = 'Edits the game\'s movement config. Speed is capped inside the server guard tolerance.'
})
InfiniteStamina = MovementMods:CreateToggle({
	Name = 'Infinite Stamina',
	Default = true,
	Function = applyMovement,
	Tooltip = 'Zeroes sprint, jump and vault drain in the live config'
})
SpoofStamina = MovementMods:CreateToggle({
	Name = 'Report Drained Stamina',
	Default = true,
	Function = applyMovement,
	Darker = true,
	Tooltip = 'Keeps the stamina sent to the server believable. Needs MoveState Governor on'
})
NoAdsSlowdown = MovementMods:CreateToggle({Name = 'No ADS Slowdown', Default = true, Function = applyMovement})
NoJumpCooldown = MovementMods:CreateToggle({Name = 'No Jump Cooldown', Default = true, Function = applyMovement})
LeanAnywhere = MovementMods:CreateToggle({Name = 'Lean Without Weapon', Function = applyMovement})
ProneAnywhere = MovementMods:CreateToggle({Name = 'Prone Anywhere', Function = applyMovement, Tooltip = 'Bypasses the geometry checks that normally block going prone'})
SpeedBoost = MovementMods:CreateSlider({
	Name = 'Speed',
	Min = 1,
	Max = 1.5,
	Decimal = 100,
	Default = 1.3,
	Function = applyMovement,
	Suffix = 'x'
})
-- Option toggles call Function synchronously: on creation when Default is set, and again from
-- vape:Load() for every saved toggle. A loop here never returned, which froze the build mid-way and
-- stopped vape:Load() from finishing (no profile, no saves, dead toggles). The loop gets its own
-- thread; the token ends the old loop on toggle-off and stops duplicates on rapid re-toggles.
local dropToken = 0
InstantDrop = MovementMods:CreateToggle({
	Name = 'Instant Drop',
	Default = true,
	Function = function(callback)
		dropToken += 1
		if not callback then return end
		local token = dropToken
		task.spawn(function()
			repeat
				local char = lplr.Character
				local root = char and char:FindFirstChild('HumanoidRootPart')
				if root then
					local vy = root.AssemblyLinearVelocity.Y
					local inDeploy = char:GetAttribute('Deploy')
					if vy < -80 or inDeploy then
						local rcParams = RaycastParams.new()
						rcParams.FilterDescendantsInstances = {char}
						rcParams.FilterType = Enum.RaycastFilterType.Exclude
						local result = workspace:Raycast(root.Position, Vector3.new(0, -5000, 0), rcParams)
						if result then
							root.CFrame = CFrame.new(result.Position + Vector3.new(0, 3, 0))
						end
						task.wait(3)
					end
				end
				task.wait(0.1)
			until dropToken ~= token or not alive()
		end)
	end,
	Tooltip = 'Automatically teleports to ground when falling fast (>80 studs/s) or during skydive'
})
movementReady = true
return MovementConfig, MovementService, MovementMods
end)()
-- ===== Utility/Trolls.lua =====
local Trolls = (function()

local trollRelocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES
local trollMovement, trollCamera, moveRemote
pcall(function()
	trollMovement = require(trollRelocated.Systems.Gameplay.MovementSystem.SystemPackage.MovementClientService)
	moveRemote = require(trollRelocated.Utilities.Net).event('MoveState')
end)
pcall(function()
	trollCamera = require(trollRelocated.Systems.Presentation.CameraSystem.SystemPackage.CameraClientService)
end)

local Trolls, StanceSpam, LeanWiggle, TrollRate

local function sendLean(lean)
	if not (moveRemote and trollMovement) then return end
	local state = trollMovement.getState()
	if type(state) ~= 'table' then return end
	-- MoveState is the channel the server movement guard samples (Guard.Interval 0.5, Tolerance 1.6).
	-- Let the governor spend the shared budget so trolls and the game's own stance updates together
	-- stay under it, instead of each pacing itself and the sum going over.
	local allow = shared.__kobaltAllowMoveState
	if allow and not allow() then return end
	moveRemote:FireServer({
		stance = state.stance,
		lean = lean,
		sprint = state.sprinting,
		stamina = math.floor((state.stamina or 100) + 0.5),
		fpp = trollCamera ~= nil and trollCamera.isFPP() == true
	})
end

local function resetTrolls()
	if trollMovement then
		pcall(trollMovement.setStance, 'Stand')
	end
	sendLean(0)
end

Trolls = vape.Categories.Utility:CreateModule({
	Name = 'KOBALT Trolls',
	Function = function(callback)
		if not callback then
			resetTrolls()
			return
		end
		local flip = false
		repeat
			flip = not flip
			if StanceSpam.Enabled and trollMovement then
				pcall(trollMovement.setStance, flip and 'Crouch' or 'Stand')
			end
			if LeanWiggle.Enabled then
				sendLean(flip and 1 or -1)
			end
			task.wait(1 / TrollRate.Value)
		until not Trolls.Enabled or not alive()
		resetTrolls()
	end,
	Tooltip = 'Movement trolls other players can see, capped below the game\'s own network rate'
})
StanceSpam = Trolls:CreateToggle({Name = 'Stance Spam'})
LeanWiggle = Trolls:CreateToggle({Name = 'Lean Wiggle'})
TrollRate = Trolls:CreateSlider({
	Name = 'Rate',
	Min = 1,
	Max = 10,
	Default = 4,
	Suffix = '/s'
})
return Trolls
end)()
-- ===== Utility/MoveStateGovernor.lua =====
local relocated, MovementConfig, loaded, status, stats, Governor, maxRate, ceiling = (function()

relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES
loaded = pcall(function()
	MovementConfig = require(relocated.Systems.Gameplay.MovementSystem.SystemPackage.MovementConfig)
end)

--[[
	MoveState governor.

	Why this and not the usual Disabler: the stock `Utility/Disabler` kills
	`GetPropertyChangedSignal` connections so the *local* script stops noticing movement. That defends
	against a client that inspects itself. KOBALT does not work that way -- it replicates your position
	and re-runs Ballistics/Hitbox/DamageConfig from its own server copies, so nothing the client stops
	watching changes what the server can see. Disabling local detections here would protect nothing.

	The one movement-relevant thing the client controls is how often it talks: MovementClientService
	rate-limits its own MoveState sends to `MovementConfig.Net.MaxRate` (20/s), and that is the channel
	the server guard samples (`Guard.Interval = 0.5`, `Guard.Tolerance = 1.6`). Every extra send is
	another sample the guard can score. So this module spends a strict budget instead of a rate, and
	holds off entirely while the server has you in a state where a contradictory claim stands out.

	Nothing here can hide position, velocity, ground state, or server-set attributes. Those are
	replicated or server-authored; see RE/kobalt/FLOODING.md and the client dump.
]]

-- Share one hook so RiskWatch and anything else reads the same counters instead of double-hooking.
local STORE_KEY = '__kobaltMoveState'
shared[STORE_KEY] = shared[STORE_KEY] or {sends = 0, windowStart = os.clock(), ours = 0, budget = 0}

local Governor, Budget, HoldUnsafe, ShowCounters, DropUnsafe, DropRepeat
local installed = false
status = ''

function stats()
	return shared[STORE_KEY]
end

function maxRate()
	return (MovementConfig and MovementConfig.Net and MovementConfig.Net.MaxRate) or 20
end

local function tolerance()
	return (MovementConfig and MovementConfig.Guard and MovementConfig.Guard.Tolerance) or 1.6
end

-- The guard's own budget, minus headroom. Sitting exactly at the ceiling is unsafe because one frame
-- of jitter in the server's sample could tip it over.
function ceiling()
	return maxRate() * tolerance() * (Budget and Budget.Value or 0.75)
end

local function currentRate()
	local s = stats()
	local elapsed = os.clock() - s.windowStart
	if elapsed <= 0 then return maxRate() end
	return s.sends / elapsed
end

-- States where the server already knows something specific about you. Claiming a different stance or
-- lean during these contradicts a fact the server authored, so stay quiet rather than add noise.
local UNSAFE = {'Deploy', 'InVehicle', 'Knocked', 'Eliminated', 'UsingItem'}
local function unsafeState()
	local char = lplr.Character
	if not char then return nil end
	for _, attr in ipairs(UNSAFE) do
		local value = char:GetAttribute(attr)
		if value ~= nil and value ~= false then
			return attr
		end
	end
	return nil
end

-- Called by Trolls (and anything else) before it fires. Returns true if the send is allowed.
local function allow()
	if not Governor.Enabled then return false end
	if HoldUnsafe.Enabled and unsafeState() then return false end

	-- Pre-check only. The hook does the real counting, so do NOT increment here or every Trolls send
	-- gets counted twice and the budget runs out at half rate.
	local s = stats()
	local now = os.clock()
	if now - s.windowStart >= 1 then
		s.sends, s.windowStart = 0, now
	end
	if s.sends >= ceiling() then
		return false
	end
	s.ours += 1
	return true
end

local lastKey

local function installHook()
	if installed then return end
	if not kobalt.remoteFilters then return end
	-- relocated.Utilities.Net is a ModuleScript; require() it to get the module value and call .event()
	local ok, remote = pcall(function()
		return require(relocated.Utilities.Net).event('MoveState')
	end)
	if not ok or not remote then return end
	installed = true

	-- Registered with base.lua's one FireServer hook rather than hooking it here. FireServer is a
	-- single shared function behind every remote, so the old local hook saw -- and counted, and
	-- could drop -- every other remote in the game as well as this one.
	kobalt.remoteFilters[remote] = function(_, payload)
		if not Governor.Enabled then return end
		local s = stats()
		local now = os.clock()
		if now - s.windowStart >= 1 then
			s.sends, s.windowStart = 0, now
		end

		s.seen = (s.seen or 0) + 1

		-- HOLD: while the server has us in a state it authored itself, a stance/lean claim is a
		-- contradiction it can check. Dropping the send costs nothing correct -- MovementClientService
		-- re-sends the moment anything actually changes, and it never depends on a prior send landing.
		if DropUnsafe and DropUnsafe.Enabled and unsafeState() then
			s.dropped = (s.dropped or 0) + 1
			return false
		end

		-- DEDUPE: suppress a payload identical to the last one we forwarded. This is the honest half of
		-- a disabler -- we are not hiding anything, just refusing to repeat ourselves. The server saw
		-- this exact claim already.
		if DropRepeat and DropRepeat.Enabled and type(payload) == 'table' then
			local key = ('%s|%s|%s|%s|%s'):format(
				tostring(payload.stance), tostring(payload.lean), tostring(payload.sprint),
				tostring(payload.stamina), tostring(payload.fpp))
			if key == lastKey then
				s.deduped = (s.deduped or 0) + 1
				return false
			end
			lastKey = key
		end

		-- Infinite Stamina keeps the local bar full; this replaces the number it would otherwise
		-- claim with one that still drains, so the payload stays inside the server's ServerSlack.
		local claim = shared.__kobaltStaminaClaim
		if claim and type(payload) == 'table' and payload.stamina ~= nil then
			local ok, value = pcall(claim)
			if ok and type(value) == 'number' then
				payload.stamina = value
			end
		end

		if s.sends >= ceiling() then
			s.blocked = (s.blocked or 0) + 1
			return false
		end
		s.sends += 1
	end
end

Governor = vape.Categories.Utility:CreateModule({
	Name = 'MoveState Governor',
	Function = function(callback)
		if not callback then
			status = ''
			return
		end
		if not loaded then
			status = 'NOCFG'
			return
		end
		installHook()
		repeat
			local s = stats()
			if ShowCounters.Enabled then
				local dropped = (s.dropped or 0) + (s.deduped or 0) + (s.blocked or 0)
				status = ('%d/%d -%d'):format(s.sends, math.floor(ceiling() + 0.5), dropped)
			else
				status = ('%d/s'):format(math.floor(maxRate() + 0.5))
			end
			task.wait(0.5)
		until not Governor.Enabled or not alive()
		status = ''
	end,
	ExtraText = function()
		return status ~= '' and status or nil
	end,
	Tooltip = 'Caps how often MoveState is sent, under the server movement guard budget. Does not hide position.'
})
Budget = Governor:CreateSlider({
	Name = 'Budget',
	Min = 0.25,
	Max = 1,
	Decimal = 100,
	Default = 0.75,
	Suffix = 'x',
	Tooltip = 'Fraction of MaxRate x Tolerance to spend'
})
HoldUnsafe = Governor:CreateToggle({Name = 'Hold In Server States', Default = true})
DropUnsafe = Governor:CreateToggle({Name = 'Disable In Server States', Default = false, Tooltip = 'Drops MoveState entirely while Deploy/Knocked/InVehicle/UsingItem'})
DropRepeat = Governor:CreateToggle({Name = 'Drop Repeated Sends', Default = false, Tooltip = 'Suppresses a payload identical to the last one forwarded'})
ShowCounters = Governor:CreateToggle({Name = 'Show Counters', Default = false})

-- Export for other modules (Trolls) to gate their sends.
shared.__kobaltAllowMoveState = allow
shared.__kobaltMoveStateCeiling = ceiling
shared.__kobaltMoveStateMaxRate = maxRate
return relocated, MovementConfig, loaded, status, stats, Governor, maxRate, ceiling
end)()
-- ===== Utility/RiskWatch.lua =====
local loaded, status, STOCK, Dashboard = (function()

local relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems
local Bands, MovementConfig, MovementService
-- AntiCheatBands may be server-only; a failed require here must not block the movement modules.
pcall(function()
	Bands = require(game:GetService('ReplicatedStorage').RELOCATED_MODULES.Systems.Core.AntiCheatSystem.SystemPackage.AntiCheatBands)
end)
loaded = pcall(function()
	MovementConfig = require(relocated.Gameplay.MovementSystem.SystemPackage.MovementConfig)
	MovementService = require(relocated.Gameplay.MovementSystem.SystemPackage.MovementClientService)
end)

--[[
	Local risk read.

	This is NOT the game's anti-cheat. Everything that decides a ban is server-side: check
	definitions only arrive as rendered staff rows (AdminQuery op "acState"), strikes and `banAt` are
	server counters, and MovementClientService has no correction handling at all (grep:
	correct|snap|revert|rollback|desync -> only Turn.SnapOnFire, unrelated camera yaw). The client
	never learns it was corrected, so no score can be reproduced locally.

	What this does:
	  * CONFIG DRIFT - the important one. Compares the live MovementConfig against the stock values
	    recorded in the decompile and shouts if they differ. Leftover modification in the module cache
	    is exactly what compounded into a speed ban; this catches it before the server does.
	  * Speed as a multiple of the stock ceiling, where 0% = at the stock max and 100% = double.
	    Deliberately NOT a ratio to the live config, because the live config may itself be tampered.

	ponytail: hand-rolled heuristic. The band cut-offs mirror the shipped shape (AntiCheatBands
	Low/Watch/Review) but the percentage fed in is ours, not the server's score -- the two are not
	comparable. Ceiling: says "you are outside the visible envelope", never "you are safe". No upgrade
	path from the client; the data is not replicated.
]]

-- Ground truth from MovementConfig as decompiled, before any of our edits.
STOCK = {
	Sprint = 6.68,
	Run = 4,
	CrouchRun = 3.4,
	UsingItem = 1.7,
	MaxSprint = 7.21,
	JumpCost = 5,
	SprintDrain = 2.272727272727273,
}

-- Band thresholds, read from AntiCheat.lua's bands(): Review defaults to 60, Watch to 30. These are
-- overridable per server via `conf.review` / `conf.watch`, which is why Risk Watch still labels its
-- output an estimate -- the live cut-offs may differ from these defaults.
local BAND = {Watch = 30, Review = 60}
local LAG_BAND = {Low = 25, Medium = 60}
local DRIFT_EPSILON = 0.015 -- ignore sub-1.5% noise from float round-tripping

local Dashboard, SpeedCheck, TeleportCheck, RateCheck, DriftCheck, ShowDetail
local lastPosition, lastMoveSend, moveSends = nil, 0, 0
local lastPrint = 0
status = ''

local function pctBand(pct)
	if Bands then return Bands.band(pct, BAND) end
	return pct >= BAND.Review and 'Review' or (pct >= BAND.Watch and 'Watch' or 'Low')
end

local function lagBand(pct)
	if pct >= LAG_BAND.Medium then return 'High' end
	if pct >= LAG_BAND.Low then return 'Medium' end
	return 'Low'
end

-- 0% == at the stock ceiling, 100% == twice the stock ceiling. Stock movement therefore reads Low,
-- which a plain ratio to MaxSprint does not (stock sprint is ~93% of MaxSprint).
local function overStockPct(speed)
	return math.clamp(((speed / STOCK.MaxSprint) - 1) * 100, 0, 999)
end

local function differs(a, b)
	return type(a) == 'number' and type(b) == 'number' and math.abs(a - b) > math.max(DRIFT_EPSILON * b, 1e-6)
end

-- Every place our own modules have historically written to the live config.
local function findDrift()
	local found = {}
	local speeds = MovementConfig.Speeds
	if speeds then
		local stand = speeds.Stand or {}
		if differs(stand.Sprint, STOCK.Sprint) then
			found[#found + 1] = ('Stand.Sprint %.2f (stock %.2f)'):format(stand.Sprint, STOCK.Sprint)
		end
		if differs(stand.Run, STOCK.Run) then
			found[#found + 1] = ('Stand.Run %.2f (stock %.2f)'):format(stand.Run, STOCK.Run)
		end
		if differs(speeds.UsingItem, STOCK.UsingItem) then
			found[#found + 1] = ('UsingItem %.2f (stock %.2f)'):format(speeds.UsingItem, STOCK.UsingItem)
		end
		local crouch = speeds.Crouch or {}
		if differs(crouch.Run, STOCK.CrouchRun) then
			found[#found + 1] = ('Crouch.Run %.2f (stock %.2f)'):format(crouch.Run, STOCK.CrouchRun)
		end
	end
	if differs(MovementConfig.JumpCooldown, 0.35) then
		found[#found + 1] = ('JumpCooldown %.2f (stock 0.35)'):format(MovementConfig.JumpCooldown)
	end
	local stamina = MovementConfig.Stamina
	if stamina then
		if differs(stamina.JumpCost, STOCK.JumpCost) then
			found[#found + 1] = ('Stamina.JumpCost %.1f (stock %.1f)'):format(stamina.JumpCost, STOCK.JumpCost)
		end
		if differs(stamina.SprintDrain, STOCK.SprintDrain) then
			found[#found + 1] = ('Stamina.SprintDrain %.2f (stock %.2f)'):format(stamina.SprintDrain, STOCK.SprintDrain)
		end
	end
	if MovementConfig.Lean and MovementConfig.Lean.RequireWeapon ~= true then
		found[#found + 1] = 'Lean.RequireWeapon = false (stock true)'
	end
	return found
end

local function readPing()
	local ok, value = pcall(function()
		local statsService = game:GetService('Stats')
		local serverStats = statsService and statsService.Network and statsService.Network.ServerStatsItem
		local item = serverStats and serverStats['Data Ping']
		return item and item:GetValue() or 0
	end)
	return ok and value or 0
end

local function update()
	if not (loaded and Dashboard.Enabled) then return end
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	if not root then return end

	local velocity = root.AssemblyLinearVelocity
	local speed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
	local overP = overStockPct(speed)
	local worst = math.max(overP, 0)
	local lines = {}

	if DriftCheck.Enabled then
		local drift = findDrift()
		if #drift > 0 then
			worst = math.max(worst, 100)
			lines[#lines + 1] = ('CONFIG DRIFT (%d): live movement config is not stock'):format(#drift)
			for _, d in ipairs(drift) do lines[#lines + 1] = '  * ' .. d end
			lines[#lines + 1] = '  -> leftover modification; reload to clear'
		end
	end

	local usingItem = char:GetAttribute('UsingItem')
	if usingItem ~= nil then
		local cap = (MovementConfig.Speeds and MovementConfig.Speeds.UsingItem) or STOCK.UsingItem
		lines[#lines + 1] = ('using %-10s speed pinned to %.2f'):format(tostring(usingItem), cap)
	end

	if SpeedCheck.Enabled then
		lines[#lines + 1] = ('speed %5.1f  %+.0f%% over stock ceiling  [%s]'):format(
			speed, overP, pctBand(overP))
	end

	if RateCheck.Enabled then
		local now = os.clock()
		if now - lastMoveSend >= 1 and lastMoveSend > 0 then
			local rate = moveSends / (now - lastMoveSend)
			local maxRate = (MovementConfig.Net and MovementConfig.Net.MaxRate) or 20
			local tol = (MovementConfig.Guard and MovementConfig.Guard.Tolerance) or 1.6
			local rateP = math.clamp((rate / (maxRate * tol)) * 100, 0, 999)
			worst = math.max(worst, rateP)
			lines[#lines + 1] = ('movestate %4.1f/s  %3.0f%% of guarded  [%s]'):format(
				rate, rateP, pctBand(rateP))
			moveSends = 0
			lastMoveSend = now
		end
	end

	if TeleportCheck.Enabled and lastPosition then
		local delta = (root.Position - lastPosition).Magnitude
		if delta > 40 then
			lines[#lines + 1] = ('teleport %5.1f studs/sample'):format(delta)
			worst = math.max(worst, 100)
		end
	end
	lastPosition = root.Position

	local ping = readPing()
	if ping > 0 then
		lines[#lines + 1] = ('ping %4d ms  lag risk %s'):format(ping, lagBand(math.clamp(ping / 3, 0, 100)))
	end

	local key = pctBand(worst)
	status = ('%s %d%%'):format(key, math.floor(worst + 0.5))

	if ShowDetail.Enabled then
		local now = os.clock()
		if now - lastPrint >= 1 then
			for _, line in ipairs(lines) do print('[RISK] ' .. line) end
			print(('[RISK] overall %s  (Low<%d Watch %d-%d Review %d+)  local estimate, server strikes hidden')
				:format(key, BAND.Watch, BAND.Watch, BAND.Review - 1, BAND.Review))
			lastPrint = now
		end
	end
end

Dashboard = vape.Categories.Utility:CreateModule({
	Name = 'Risk Watch',
	Function = function(callback)
		if not callback then
			status = ''
			return
		end
		if not loaded then
			status = 'NOCFG'
			return
		end
		lastMoveSend = os.clock()
		moveSends = 0
		-- Read the governor's shared counters rather than hooking the remote a second time. Two hooks
		-- on one FireServer means either one can swallow the other's send and the rate reads wrong.
		repeat
			local store = shared.__kobaltMoveState
			if store then moveSends = store.sends end
			update()
			task.wait(0.25)
		until not Dashboard.Enabled or not alive()
		status = ''
	end,
	ExtraText = function()
		return status ~= '' and status or nil
	end,
	Tooltip = 'Local read on the movement envelope + leftover config drift. Cannot see server strikes - not a safety check.'
})
SpeedCheck = Dashboard:CreateToggle({Name = 'Speed', Default = true, Function = function() end})
RateCheck = Dashboard:CreateToggle({Name = 'Send Rate', Default = true, Function = function() end})
TeleportCheck = Dashboard:CreateToggle({Name = 'Teleport', Default = true, Function = function() end})
DriftCheck = Dashboard:CreateToggle({Name = 'Config Drift', Default = true, Function = function() end, Tooltip = 'Alarms when the live movement config differs from stock'})
ShowDetail = Dashboard:CreateToggle({Name = 'Console Output', Default = false, Function = function() end})
return loaded, status, STOCK, Dashboard
end)()
-- ===== Utility/LootFilter.lua =====
;(function()

local lootService, lootConfig, itemConfig
local loaded = pcall(function()
	local pkg = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay
	lootService = require(pkg.LootSystem.SystemPackage.LootClientService)
	lootConfig = require(pkg.LootSystem.SystemPackage.LootConfig)
	itemConfig = require(pkg.InventorySystem.SystemPackage.ItemConfig)
end)

--[[
	Loot Filter.

	Zero new traffic. This changes nothing the server sees: it only decides which nearby items the
	game's OWN pickup path is allowed to act on. The pickup itself still goes through
	LootClientService.pickUp(uid), exactly as pressing the interact key would.

	Why this is safe where the other modules were not: there is no claim to forge. The server already
	replicates each loot item's position and uid; picking one up is a legitimate action it validates by
	range. Nothing here is asserted to the server, so there is nothing an anti-cheat can score.

	Rarity source: LootConfig.Attachments weights, where HIGHER weight == MORE common.
	Correction worth recording -- LootConfig.AttachmentTierMult looks like a rarity table and rises
	with tier (0.5, 1.3, 1.8), but it is referenced NOWHERE else in the client dump. It is dead data in
	this build, so it is deliberately not used here. Using it would have produced nonsense ordering.
	Also note Scope8x and Scope15x carry weight 0 and never spawn, and AngledGrip is 0.
]]

local ATTACH_WEIGHT = (lootConfig and lootConfig.Attachments) or {}

-- Higher weight -> more common. Anything at or below this is worth stopping for.
local COMMON_THRESHOLD = 4

local function weightOf(itemId)
	local weight = ATTACH_WEIGHT[itemId]
	if type(weight) ~= 'number' or weight <= 0 then return nil end
	return weight
end

local function isRare(itemId)
	local weight = weightOf(itemId)
	return weight ~= nil and weight <= COMMON_THRESHOLD
end

local LootFilter, OnlyRare, SkipJunk, AutoTake, ShowNearby
local stats = {seen = 0, taken = 0, skipped = 0}
local status = ''

local function categoryOf(itemId)
	if not itemConfig or type(itemConfig.categoryOf) ~= 'function' then return nil end
	local ok, cat = pcall(itemConfig.categoryOf, itemId)
	return ok and cat or nil
end

local function shouldTake(entry)
	local itemId = entry.itemId or entry.id
	if not itemId then return false end
	local cat = categoryOf(itemId)

	if OnlyRare.Enabled then
		-- Rare attachments only; everything else is skipped.
		if cat ~= 'Attachment' then return false end
		if not isRare(itemId) then return false end
	elseif SkipJunk.Enabled and cat == 'Attachment' and not isRare(itemId) then
		return false
	end

	return true
end

local function updateLoot()
	if not (loaded and LootFilter.Enabled and AutoTake.Enabled) then return end
	local nearby = lootService.getNearby()
	if type(nearby) ~= 'table' then return end

	for _, entry in ipairs(nearby) do
		stats.seen += 1
		if shouldTake(entry) then
			-- Use the game's own pickup entry point; it validates range and item state itself.
			local ok, result = pcall(lootService.pickUp, entry.uid)
			if ok and result then
				stats.taken += 1
			end
		else
			stats.skipped += 1
		end
	end
end

LootFilter = vape.Categories.Utility:CreateModule({
	Name = 'Loot Filter',
	Function = function(callback)
		if not callback then
			status = ''
			return
		end
		if not loaded then
			status = 'NOLOOT'
			return
		end
		repeat
			updateLoot()
			if ShowNearby.Enabled then
				status = ('%d/%d'):format(stats.taken, stats.seen)
			end
			task.wait(0.35)
		until not LootFilter.Enabled or not alive()
		status = ''
	end,
	ExtraText = function()
		return status ~= '' and status or nil
	end,
	Tooltip = 'Filters which nearby loot to pick up. Sends nothing but legitimate pickup requests.'
})
OnlyRare = LootFilter:CreateToggle({Name = 'Rare Attachments Only', Default = false})
SkipJunk = LootFilter:CreateToggle({Name = 'Skip Common Attachments', Default = true})
AutoTake = LootFilter:CreateToggle({Name = 'Auto Pick Up', Default = false, Tooltip = 'Uses the game\'s own interact path'})
ShowNearby = LootFilter:CreateToggle({Name = 'Show Count', Default = true})

-- Exposed so the console can sanity-check the rarity table against the real config.
shared.__kobaltLootRarity = function(itemId)
	return {id = itemId, weight = weightOf(itemId), rare = isRare(itemId), category = categoryOf(itemId)}
end
end)()
-- ===== Utility/AutoHeal.lua =====
;(function()

--[[
	Auto Heal.

	There is no instant heal to build. The client only ever sends `{action = "Use", itemId = ...}`
	(InventoryClientService:355) and the server answers with a UseState carrying `startedAt` and
	`endsAt` (HealClientService:510). The duration, the healing and the interrupt are all server
	owned; HealClientService.progress() just reads the server's own timestamps back. Nothing the
	client can write shortens it, and faking the local timer would only desync the bar from the
	heal that is actually happening.

	What is worth automating is the decision: start the right item the moment you are hurt and out
	of contact, and do not start one where it would be thrown away. Everything below goes through
	the game's own useBest/cancel, so the traffic is identical to a player pressing the key.
]]

local relocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems
local healService
pcall(function()
	healService = require(relocated.Gameplay.HealSystem.SystemPackage.HealClientService)
end)

local AutoHeal, HealAt, BoostAt, OnlyWhenSafe, SafeDelay, CancelOnContact
local status = ''

-- Updated by the damage the server reports, so "in contact" means actually being shot, not just
-- having an enemy on screen.
local lastHit = -math.huge

local function health()
	local char = lplr.Character
	local humanoid = char and char:FindFirstChildOfClass('Humanoid')
	if not humanoid or humanoid.MaxHealth <= 0 then return nil end
	return humanoid.Health / humanoid.MaxHealth * 100
end

local function boost()
	local char = lplr.Character
	return char and tonumber(char:GetAttribute('Boost')) or nil
end

local function healing()
	if not healService then return false end
	local ok, state = pcall(healService.getState)
	return ok and state ~= nil
end

-- States the server authored where a heal cannot start, or would be cancelled the moment it did.
local function blocked()
	local char = lplr.Character
	if not char or not char.Parent then return true end
	local humanoid = char:FindFirstChildOfClass('Humanoid')
	if not humanoid or humanoid.Health <= 0 then return true end
	for _, attribute in {'Knocked', 'Eliminated', 'Deploy', 'InVehicle'} do
		local value = char:GetAttribute(attribute)
		if value ~= nil and value ~= false then return true end
	end
	return false
end

local function recentlyHit()
	return os.clock() - lastHit < SafeDelay.Value
end

local function use(kind)
    local ok, item = pcall(healService.useBest, kind)
    return ok and item or nil
end

AutoHeal = vape.Categories.Utility:CreateModule({
	Name = 'Auto Heal',
	Function = function(callback)
		if not callback then
			status = ''
			return
		end
		if not healService then
			status = 'NOSVC'
			vape:CreateNotification('Auto Heal', 'HealClientService unavailable', 8, 'alert')
			return
		end
		repeat
			if blocked() then
				status = ''
			elseif healing() then
				-- Finishing one costs nothing; being shot through it wastes the item, because the
				-- server cancels on damage anyway and the charge is already spent.
				status = 'healing'
				if CancelOnContact.Enabled and recentlyHit() then
					pcall(healService.cancel)
					status = 'cancelled'
				end
			elseif OnlyWhenSafe.Enabled and recentlyHit() then
				status = 'in contact'
			else
				local hp = health()
				local bp = boost()
				local used
				if hp and hp <= HealAt.Value then
					used = use('Health')
				end
				if not used and bp and bp <= BoostAt.Value then
					used = use('Boost')
				end
				status = used or ''
			end
			task.wait(0.25)
		until not AutoHeal.Enabled or not alive()
		status = ''
	end,
	ExtraText = function()
		return status ~= '' and status or nil
	end,
	Tooltip = 'Starts the right heal or boost when you need one. Heal duration is server-owned and cannot be shortened'
})
HealAt = AutoHeal:CreateSlider({
	Name = 'Heal Below',
	Min = 10,
	Max = 99,
	Default = 70,
	Suffix = '% hp'
})
BoostAt = AutoHeal:CreateSlider({
	Name = 'Boost Below',
	Min = 0,
	Max = 99,
	Default = 0,
	Suffix = '% boost',
	Tooltip = '0 never tops up boost'
})
OnlyWhenSafe = AutoHeal:CreateToggle({
	Name = 'Only When Safe',
	Default = true,
	Tooltip = 'Wait until you have not taken damage for a moment'
})
SafeDelay = AutoHeal:CreateSlider({
	Name = 'Safe After',
	Min = 0.5,
	Max = 10,
	Default = 3,
	Decimal = 10,
	Suffix = 's',
	Darker = true
})
CancelOnContact = AutoHeal:CreateToggle({
	Name = 'Cancel When Shot',
	Default = true,
	Tooltip = 'Stop a heal that is about to be interrupted anyway, so the item is not spent'
})

-- DamageTaken is the server telling us we were hit, which is the one honest contact signal
-- available; it is already a broadcast the client receives (WeaponClientService:3929).
pcall(function()
	local net = require(cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Utilities.Net)
	vape:Clean(net.event('DamageTaken').OnClientEvent:Connect(function()
		lastHit = os.clock()
	end))
end)
end)()
]==========]
	gameScript = kobaltBuild
	if writefile then pcall(writefile, 'newvape/games/116409709288055.lua', kobaltBuild) end
end

local gameScriptFailed = false
if gameScript then
	-- A throw anywhere in the game script used to skip vape:Load() below, so the profile never loaded,
	-- nothing ever saved and toggles looked dead. Contain it and say what broke instead.
	local chunk, compileErr = loadstring(patchCompiledChunk(gameScript), tostring(game.PlaceId))
	local ok, runErr = false, compileErr
	if chunk then
		ok, runErr = xpcall(chunk, debug.traceback)
	end
	if not ok then
		gameScriptFailed = true
		warn('[KOBALT] game script failed: '..tostring(runErr))
		vape:CreateNotification('KOBALT', 'Game script error, see console: '..tostring(runErr):match('[^\n]*'), 30, 'alert')
	end
end

-- A session whose game script failed has no KOBALT modules, and vape:Save() writes every module it has, so
-- each autosave (and the save in Uninject) rewrote the profile without the KOBALT settings. Keep the saved
-- profile as it was for that session; the next good load restores the settings.
if gameScriptFailed then
	vape.Save = function() end
	vape:CreateNotification('KOBALT', 'Profile autosave paused: the KOBALT build failed to load. Fix the build and reload.', 30, 'alert')
end

vape.Init = nil
vape:Load()
task.spawn(function()
	repeat
		vape:Save()
		task.wait(10)
	until not vape.Loaded
end)

vape:Clean(lplr.OnTeleport:Connect(function()
	if shared.VapeIndependent then return end
	vape:Save()
	queue_on_teleport("shared.vapereload = true\nloadstring(((getgenv and getgenv()) or shared).vapeLoader or '')()")
end))

if not anchorStart then
	report('NPC patch anchor not found, running without NPC detection.')
elseif not shared.vapereload then
	report('loaded with NPC detection patch ('..commit:sub(1, 7)..')')
end
