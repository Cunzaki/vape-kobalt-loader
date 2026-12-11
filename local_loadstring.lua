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
shared.vapeLoader = "loadstring(game:HttpGet('https://raw.githubusercontent.com/Cunzaki/vape-kobalt-loader/69eb7209014f7bdd7585f76a9745a9a747a05693/local_loadstring.lua', true))()"

local vape = loadstring(patchCompiledChunk(fetchAsset('guis/new.lua')), 'gui')()
shared.vape = vape

loadstring(universal, 'universal')()

-- Legit menu: Skybox (named skies in a dropdown) and Lighting (presets + full control). They replace the
-- stock Atmosphere and TimeChanger, which made you type six texture ids and had no presets.
--
-- Both hold their values every frame instead of setting them once: games (KOBALT included) rewrite
-- lighting when they apply their own presets. While a property is held, a value the game writes is
-- remembered, so switching off hands back the game's latest value rather than the one from before.
do
	local ok, err = pcall(function()
		if not (vape.Legit and vape.Legit.CreateModule) then return end
		local cloneref = cloneref or function(obj) return obj end
		local lighting = cloneref(game:GetService('Lighting'))
		local runService = cloneref(game:GetService('RunService'))
		for _, name in {'Atmosphere', 'TimeChanger'} do
			vape:Remove(name)
		end

		local function newHolder()
			local rec = setmetatable({}, {__mode = 'k'})
			local holder = {}
			function holder.set(obj, prop, value)
				local r = rec[obj]
				if not r then
					r = {saved = {}, written = {}, want = {}}
					rec[obj] = r
				end
				local cur = obj[prop]
				if r.written[prop] == nil or cur ~= r.written[prop] then
					-- First touch, or the game wrote it since our last write: that is the value to hand back.
					r.saved[prop] = cur
				elseif r.want[prop] == value then
					return
				end
				r.want[prop] = value
				obj[prop] = value
				r.written[prop] = obj[prop]
			end
			function holder.releaseAll()
				for obj, r in rec do
					for prop, value in r.saved do
						-- Only undo what is still ours; a later write by the game stands.
						if obj[prop] == r.written[prop] then
							pcall(function() obj[prop] = value end)
						end
					end
				end
				table.clear(rec)
			end
			return holder
		end

		local function hsv(opt)
			return Color3.fromHSV(opt.Hue, opt.Sat, opt.Value)
		end

		-- ── Skybox ────────────────────────────────────────────────────────────────────────────────
		-- Faces in order Bk, Dn, Ft, Lf, Rt, Up.
		local FACES = {'SkyboxBk', 'SkyboxDn', 'SkyboxFt', 'SkyboxLf', 'SkyboxRt', 'SkyboxUp'}
		local SKIES = {
			{'Purple Nebula', {159454299, 159454296, 159454293, 159454286, 159454300, 159454288}},
			{'Galaxy', {92464172, 92464250, 92464217, 92464234, 92464189, 92464157}},
			{'Night Sky', {12064107, 12064152, 12064121, 12063984, 12064115, 12064131}},
			{'Aesthetic Night', {1045964490, 1045964368, 1045964655, 1045964655, 1045964655, 1045962969}},
			{'Neptune', {218955819, 218953419, 218954524, 218958493, 218957134, 218950090}},
			{'Redshift', {401664839, 401664862, 401664960, 401664881, 401664901, 401664936}},
			{'Pink Daylight', {271042516, 271077243, 271042556, 271042310, 271042467, 271077958}},
			{'Morning Glow', {1417494030, 1417494146, 1417494253, 1417494402, 1417494499, 1417494643}},
			{'Elegant Morning', {153767241, 153767216, 153767266, 153767200, 153767231, 153767288}},
			{'Fade Blue', {153695414, 153695352, 153695452, 153695320, 153695383, 153695471}},
			{'Setting Sun', {626460377, 626460216, 626460513, 626473032, 626458639, 626460625}},
			{'Sunset', {323494035, 323494368, 323494130, 323494252, 323494067, 323493360}},
			{'Tropic', {169210090, 169210108, 169210121, 169210133, 169210143, 169210149}},
			{'Shaders Sky', {196263721, 196263643, 196263721, 196263721, 196263721, 196263782}}
		}
		local skyIds, skyNames = {}, {}
		for _, entry in SKIES do
			skyIds[entry[1]] = entry[2]
			table.insert(skyNames, entry[1])
		end
		table.insert(skyNames, 'Custom')

		local Skybox, SkyChoice, CustomId, HideBodies, StarCount, SunSize, MoonSize, SkyRotation
		local skyHold = newHolder()
		local ownSky

		local function skyFaces()
			if SkyChoice.Value == 'Custom' then
				local id = tostring(CustomId.Value):match('%d+')
				return id and {id, id, id, id, id, id} or nil
			end
			return skyIds[SkyChoice.Value]
		end

		local function applySky()
			local faces = skyFaces()
			local found = false
			for _, sky in lighting:GetChildren() do
				if sky:IsA('Sky') then
					found = true
					if faces then
						for i, face in FACES do
							skyHold.set(sky, face, 'rbxassetid://' .. faces[i])
						end
					end
					skyHold.set(sky, 'CelestialBodiesShown', not HideBodies.Enabled)
					skyHold.set(sky, 'StarCount', StarCount.Value)
					skyHold.set(sky, 'SunAngularSize', SunSize.Value)
					skyHold.set(sky, 'MoonAngularSize', MoonSize.Value)
					skyHold.set(sky, 'SkyboxOrientation', Vector3.new(0, SkyRotation.Value, 0))
				end
			end
			if not found then
				ownSky = Instance.new('Sky')
				ownSky.Parent = lighting
			end
		end

		Skybox = vape.Legit:CreateModule({
			Name = 'Skybox',
			Function = function(callback)
				if callback then
					Skybox:Clean(runService.RenderStepped:Connect(applySky))
				else
					skyHold.releaseAll()
					if ownSky then
						ownSky:Destroy()
						ownSky = nil
					end
				end
			end,
			Tooltip = 'Swap the sky for one from the list (client side only)'
		})
		SkyChoice = Skybox:CreateDropdown({
			Name = 'Sky',
			List = skyNames,
			Function = function(val)
				CustomId.Object.Visible = val == 'Custom'
			end
		})
		CustomId = Skybox:CreateTextBox({
			Name = 'Custom ID',
			Placeholder = 'image id (num only)',
			Darker = true,
			Visible = false,
			Tooltip = 'One image id used on all six faces'
		})
		HideBodies = Skybox:CreateToggle({
			Name = 'Hide Sun & Moon',
			Tooltip = 'Turns off the sun, moon and stars drawn over the sky'
		})
		StarCount = Skybox:CreateSlider({Name = 'Star Count', Min = 0, Max = 5000, Default = 3000})
		SunSize = Skybox:CreateSlider({Name = 'Sun Size', Min = 0, Max = 60, Default = 21})
		MoonSize = Skybox:CreateSlider({Name = 'Moon Size', Min = 0, Max = 60, Default = 11})
		SkyRotation = Skybox:CreateSlider({Name = 'Rotation', Min = 0, Max = 360, Default = 0, Suffix = 'deg'})

		-- ── Lighting ──────────────────────────────────────────────────────────────────────────────
		local function rgb(r, g, b) return Color3.fromRGB(r, g, b) end
		-- Every preset sets every field, so picking one never leaves values from the previous one behind.
		local PRESETS = {
			Day = {time = 14, bright = 3, exposure = 0, ambient = rgb(70, 70, 75), outdoor = rgb(128, 128, 132), shadows = true, fogEnd = 10000, fogColor = rgb(192, 200, 210),
				density = 0.3, haze = 0, glare = 0, atmoColor = rgb(199, 205, 215), decay = rgb(106, 112, 125),
				ccBright = 0, contrast = 0.05, saturation = 0.05, tint = rgb(255, 255, 255), bloom = 0.4, bloomSize = 24, bloomThreshold = 2, rays = 0.05, raysSpread = 0.5},
			['Golden Hour'] = {time = 17.6, bright = 2.5, exposure = 0.2, ambient = rgb(90, 70, 50), outdoor = rgb(180, 130, 90), shadows = true, fogEnd = 10000, fogColor = rgb(255, 190, 130),
				density = 0.35, haze = 1.5, glare = 0.6, atmoColor = rgb(255, 200, 150), decay = rgb(200, 120, 80),
				ccBright = 0.02, contrast = 0.1, saturation = 0.15, tint = rgb(255, 235, 210), bloom = 0.8, bloomSize = 30, bloomThreshold = 1.6, rays = 0.15, raysSpread = 0.6},
			Sunset = {time = 18.3, bright = 1.8, exposure = 0, ambient = rgb(80, 50, 60), outdoor = rgb(170, 100, 90), shadows = true, fogEnd = 10000, fogColor = rgb(255, 140, 100),
				density = 0.4, haze = 2, glare = 1, atmoColor = rgb(255, 160, 120), decay = rgb(150, 70, 90),
				ccBright = 0, contrast = 0.15, saturation = 0.2, tint = rgb(255, 220, 200), bloom = 1, bloomSize = 32, bloomThreshold = 1.4, rays = 0.2, raysSpread = 0.7},
			Night = {time = 0, bright = 1, exposure = 0.3, ambient = rgb(40, 45, 70), outdoor = rgb(60, 70, 110), shadows = true, fogEnd = 10000, fogColor = rgb(20, 25, 45),
				density = 0.3, haze = 0.5, glare = 0, atmoColor = rgb(60, 70, 110), decay = rgb(30, 30, 60),
				ccBright = 0, contrast = 0.1, saturation = -0.1, tint = rgb(200, 210, 255), bloom = 0.6, bloomSize = 24, bloomThreshold = 1.8, rays = 0, raysSpread = 0},
			Midnight = {time = 0, bright = 0.5, exposure = -0.3, ambient = rgb(20, 20, 35), outdoor = rgb(35, 35, 60), shadows = true, fogEnd = 10000, fogColor = rgb(10, 10, 20),
				density = 0.4, haze = 1, glare = 0, atmoColor = rgb(40, 45, 80), decay = rgb(15, 15, 35),
				ccBright = -0.05, contrast = 0.2, saturation = -0.2, tint = rgb(180, 190, 255), bloom = 0.5, bloomSize = 24, bloomThreshold = 1.8, rays = 0, raysSpread = 0},
			Overcast = {time = 13, bright = 1.5, exposure = 0, ambient = rgb(100, 100, 105), outdoor = rgb(140, 140, 145), shadows = true, fogEnd = 10000, fogColor = rgb(170, 175, 180),
				density = 0.45, haze = 2.5, glare = 0, atmoColor = rgb(190, 195, 200), decay = rgb(150, 155, 160),
				ccBright = 0, contrast = 0, saturation = -0.25, tint = rgb(235, 240, 245), bloom = 0.2, bloomSize = 24, bloomThreshold = 2, rays = 0, raysSpread = 0},
			Foggy = {time = 10, bright = 1.5, exposure = 0, ambient = rgb(110, 110, 115), outdoor = rgb(150, 150, 155), shadows = false, fogEnd = 400, fogColor = rgb(200, 200, 205),
				density = 0.6, haze = 3, glare = 0, atmoColor = rgb(205, 205, 210), decay = rgb(170, 170, 175),
				ccBright = 0, contrast = -0.05, saturation = -0.3, tint = rgb(240, 240, 245), bloom = 0.2, bloomSize = 24, bloomThreshold = 2, rays = 0, raysSpread = 0},
			Neon = {time = 0, bright = 2, exposure = 0.5, ambient = rgb(120, 0, 160), outdoor = rgb(0, 140, 255), shadows = true, fogEnd = 10000, fogColor = rgb(60, 0, 120),
				density = 0.3, haze = 1, glare = 2, atmoColor = rgb(180, 80, 255), decay = rgb(0, 120, 255),
				ccBright = 0.05, contrast = 0.3, saturation = 0.5, tint = rgb(255, 220, 255), bloom = 1.5, bloomSize = 40, bloomThreshold = 0.9, rays = 0.1, raysSpread = 0.5},
			Vibrant = {time = 13, bright = 3, exposure = 0.1, ambient = rgb(100, 100, 100), outdoor = rgb(150, 150, 150), shadows = true, fogEnd = 10000, fogColor = rgb(190, 210, 255),
				density = 0.25, haze = 0, glare = 0, atmoColor = rgb(200, 215, 255), decay = rgb(110, 120, 140),
				ccBright = 0.05, contrast = 0.2, saturation = 0.5, tint = rgb(255, 255, 255), bloom = 0.6, bloomSize = 24, bloomThreshold = 1.8, rays = 0.08, raysSpread = 0.5},
			Cinematic = {time = 16, bright = 2, exposure = -0.1, ambient = rgb(60, 60, 70), outdoor = rgb(110, 110, 125), shadows = true, fogEnd = 10000, fogColor = rgb(150, 140, 130),
				density = 0.35, haze = 1, glare = 0.3, atmoColor = rgb(210, 195, 180), decay = rgb(90, 95, 115),
				ccBright = -0.03, contrast = 0.25, saturation = -0.15, tint = rgb(255, 240, 225), bloom = 0.7, bloomSize = 28, bloomThreshold = 1.5, rays = 0.1, raysSpread = 0.5},
			['Clear Vision'] = {time = 12, bright = 2, exposure = 0, ambient = rgb(150, 150, 150), outdoor = rgb(150, 150, 150), shadows = false, fogEnd = 10000, fogColor = rgb(200, 200, 200),
				density = 0, haze = 0, glare = 0, atmoColor = rgb(200, 200, 200), decay = rgb(200, 200, 200),
				ccBright = 0, contrast = 0.05, saturation = 0, tint = rgb(255, 255, 255), bloom = 0, bloomSize = 24, bloomThreshold = 2, rays = 0, raysSpread = 0}
		}
		local PRESET_ORDER = {'Custom', 'Day', 'Golden Hour', 'Sunset', 'Night', 'Midnight', 'Overcast', 'Foggy', 'Neon', 'Vibrant', 'Cinematic', 'Clear Vision'}

		local Lighting, Preset, DisableGame
		local groups, fields = {}, {}
		local lightHold = newHolder()
		local own = {}
		local applyingPreset = false

		local function markCustom()
			-- A hand-moved slider no longer matches the preset name. Skipped while a profile loads.
			if applyingPreset or not vape.Loaded or not Preset or Preset.Value == 'Custom' then return end
			applyingPreset = true
			Preset:SetValue('Custom')
			applyingPreset = false
		end

		local function ownEffect(class)
			local obj = own[class]
			if not (obj and obj.Parent) then
				obj = Instance.new(class)
				obj.Name = 'VapeLighting' .. class
				obj.Parent = lighting
				own[class] = obj
			end
			return obj
		end

		local function dropOwn(class)
			if own[class] then
				own[class]:Destroy()
				own[class] = nil
			end
		end

		local function put(obj, prop, value)
			if obj[prop] ~= value then obj[prop] = value end
		end

		local function applyLighting()
			local f = fields
			if groups.light.Enabled then
				lightHold.set(lighting, 'ClockTime', f.time.Value)
				lightHold.set(lighting, 'Brightness', f.bright.Value)
				lightHold.set(lighting, 'ExposureCompensation', f.exposure.Value)
				lightHold.set(lighting, 'Ambient', hsv(f.ambient))
				lightHold.set(lighting, 'OutdoorAmbient', hsv(f.outdoor))
				lightHold.set(lighting, 'GlobalShadows', f.shadows.Enabled)
				lightHold.set(lighting, 'FogEnd', f.fogEnd.Value)
				lightHold.set(lighting, 'FogColor', hsv(f.fogColor))
			end
			if groups.atmo.Enabled then
				local found = false
				for _, atmo in lighting:GetChildren() do
					if atmo:IsA('Atmosphere') then
						found = true
						lightHold.set(atmo, 'Density', f.density.Value)
						lightHold.set(atmo, 'Haze', f.haze.Value)
						lightHold.set(atmo, 'Glare', f.glare.Value)
						lightHold.set(atmo, 'Color', hsv(f.atmoColor))
						lightHold.set(atmo, 'Decay', hsv(f.decay))
					end
				end
				if not found then ownEffect('Atmosphere') end
			end
			if groups.cc.Enabled then
				local cc = ownEffect('ColorCorrectionEffect')
				put(cc, 'Brightness', f.ccBright.Value)
				put(cc, 'Contrast', f.contrast.Value)
				put(cc, 'Saturation', f.saturation.Value)
				put(cc, 'TintColor', hsv(f.tint))
			end
			if groups.bloom.Enabled then
				local bloom = ownEffect('BloomEffect')
				put(bloom, 'Intensity', f.bloom.Value)
				put(bloom, 'Size', f.bloomSize.Value)
				put(bloom, 'Threshold', f.bloomThreshold.Value)
			end
			if groups.rays.Enabled then
				local rays = ownEffect('SunRaysEffect')
				put(rays, 'Intensity', f.rays.Value)
				put(rays, 'Spread', f.raysSpread.Value)
			end
			if DisableGame.Enabled then
				local camera = workspace.CurrentCamera
				for _, parent in {lighting, camera} do
					if parent then
						for _, effect in parent:GetChildren() do
							if effect:IsA('PostEffect') and own[effect.ClassName] ~= effect then
								lightHold.set(effect, 'Enabled', false)
							end
						end
					end
				end
			end
		end

		local function releaseLighting()
			lightHold.releaseAll()
			for class in own do
				dropOwn(class)
			end
		end

		Lighting = vape.Legit:CreateModule({
			Name = 'Lighting',
			Function = function(callback)
				if callback then
					Lighting:Clean(runService.RenderStepped:Connect(applyLighting))
				else
					releaseLighting()
				end
			end,
			Tooltip = 'Lighting presets plus time, ambient, atmosphere, color correction, bloom and sun rays (client side only)'
		})

		local function applyPreset(name)
			local preset = PRESETS[name]
			if not preset then return end
			applyingPreset = true
			for key, value in preset do
				local opt = fields[key]
				if opt then
					if typeof(value) == 'Color3' then
						local h, s, v = value:ToHSV()
						opt:SetValue(h, s, v, 1)
					elseif type(value) == 'boolean' then
						if opt.Enabled ~= value then opt:Toggle() end
					else
						opt:SetValue(value, nil, true)
					end
				end
			end
			applyingPreset = false
		end

		Preset = Lighting:CreateDropdown({
			Name = 'Preset',
			List = PRESET_ORDER,
			Function = function(val, isClick)
				-- Only a click applies a preset: on profile load the sliders already hold the saved values.
				if isClick and not applyingPreset then applyPreset(val) end
			end,
			Tooltip = 'Fills every setting below; tweak anything afterwards'
		})

		local groupMembers = {}
		local function group(key, name, tooltip)
			groupMembers[key] = {}
			groups[key] = Lighting:CreateToggle({
				Name = name,
				Default = true,
				Function = function(on)
					for _, opt in groupMembers[key] do
						opt.Object.Visible = on
					end
					-- Hand back whatever this group was holding; the rest is re-held next frame.
					lightHold.releaseAll()
					if not on then
						if key == 'cc' then dropOwn('ColorCorrectionEffect') end
						if key == 'bloom' then dropOwn('BloomEffect') end
						if key == 'rays' then dropOwn('SunRaysEffect') end
						if key == 'atmo' then dropOwn('Atmosphere') end
					end
				end,
				Tooltip = tooltip
			})
		end
		local function slider(groupKey, key, name, min, max, default, decimal, tooltip)
			local opt = Lighting:CreateSlider({
				Name = name,
				Min = min,
				Max = max,
				Default = default,
				Decimal = decimal,
				Darker = true,
				Function = markCustom,
				Tooltip = tooltip
			})
			fields[key] = opt
			table.insert(groupMembers[groupKey], opt)
		end
		local function colour(groupKey, key, name, default)
			local h, s, v = default:ToHSV()
			local opt = Lighting:CreateColorSlider({
				Name = name,
				DefaultHue = h,
				DefaultSat = s,
				DefaultValue = v,
				Darker = true,
				Function = markCustom
			})
			fields[key] = opt
			table.insert(groupMembers[groupKey], opt)
		end
		local day = PRESETS.Day

		group('light', 'Time & Light', 'Time of day, brightness, ambient light, shadows and fog')
		slider('light', 'time', 'Time of Day', 0, 24, day.time, 10)
		slider('light', 'bright', 'Brightness', 0, 10, day.bright, 10)
		slider('light', 'exposure', 'Exposure', -3, 3, day.exposure, 10)
		colour('light', 'ambient', 'Ambient', day.ambient)
		colour('light', 'outdoor', 'Outdoor Ambient', day.outdoor)
		fields.shadows = Lighting:CreateToggle({Name = 'Shadows', Default = true, Darker = true, Function = markCustom})
		table.insert(groupMembers.light, fields.shadows)
		slider('light', 'fogEnd', 'Fog End', 50, 10000, day.fogEnd, 1, 'Only shows when no Atmosphere is present: Atmosphere replaces fog')
		colour('light', 'fogColor', 'Fog Color', day.fogColor)

		group('atmo', 'Atmosphere', 'Air density, haze and glare')
		slider('atmo', 'density', 'Density', 0, 1, day.density, 100)
		slider('atmo', 'haze', 'Haze', 0, 3, day.haze, 100)
		slider('atmo', 'glare', 'Glare', 0, 3, day.glare, 100)
		colour('atmo', 'atmoColor', 'Air Color', day.atmoColor)
		colour('atmo', 'decay', 'Decay', day.decay)

		group('cc', 'Color Correction', 'Saturation, contrast and tint over the whole screen')
		slider('cc', 'saturation', 'Saturation', -1, 2, day.saturation, 100)
		slider('cc', 'contrast', 'Contrast', -1, 1, day.contrast, 100)
		slider('cc', 'ccBright', 'Color Brightness', -0.5, 0.5, day.ccBright, 100)
		colour('cc', 'tint', 'Tint', day.tint)

		group('bloom', 'Bloom', 'Glow around bright surfaces')
		slider('bloom', 'bloom', 'Bloom Intensity', 0, 3, day.bloom, 100)
		slider('bloom', 'bloomSize', 'Bloom Size', 0, 56, day.bloomSize, 1)
		slider('bloom', 'bloomThreshold', 'Bloom Threshold', 0, 4, day.bloomThreshold, 100)

		group('rays', 'Sun Rays', 'Light shafts from the sun')
		slider('rays', 'rays', 'Rays Intensity', 0, 1, day.rays, 100)
		slider('rays', 'raysSpread', 'Rays Spread', 0, 1, day.raysSpread, 100)

		DisableGame = Lighting:CreateToggle({
			Name = 'Disable Game Effects',
			Function = function()
				lightHold.releaseAll()
			end,
			Tooltip = "Switches off the game's own bloom, blur, color correction and sun rays so only yours show"
		})

		vape:Clean(function()
			skyHold.releaseAll()
			if ownSky then ownSky:Destroy() end
			releaseLighting()
		end)
	end)
	if not ok then
		warn('[Vape] Skybox/Lighting failed to load: ' .. tostring(err))
	end
end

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

-- ── Streamed geometry ───────────────────────────────────────────────────────
-- KOBALT's map is 7164 studs across (`MapData.KOBALT.Size`) and the place has `StreamingEnabled`.
-- A part this client was never sent does not exist here: it is not drawn, and a raycast toward it
-- reports nothing in the way. That single fact is the whole far-range problem, in both directions --
-- walls that are not there to be seen, and "clear" lines that pass straight through cover the
-- server can see.
--
-- `StreamingTargetRadius` is server-owned; a client cannot raise it, and writing it locally would be
-- overwritten by the next replication. What a client *can* do is ask:
-- `Player:RequestStreamAroundAsync(position, timeout)` makes the server send the region around a
-- point. That is the same call `BootCoverScript` preloads the lobby with (:927, :1008), so it is the
-- game's own mechanism, not a workaround. One throttle lives here because SilentAim and Map Stream
-- both ask, and two throttles would just halve each other's budget.
do
	local askedAt, askedPos, inFlight = 0, nil, false
	-- Last time a target's region was wanted. Horizon preloads stand aside for a moment after it so
	-- Map Stream cannot keep the single request slot while SilentAim is waiting on a far target.
	local urgentAt = -math.huge
	-- `StreamingTargetRadius` is a newer property and is not readable on every client build.
	local radius = nil
	-- Regions the server has finished sending, as {pos = Vector3, at = os.clock()}. This is the
	-- evidence that matters for an empty area: a successful RequestStreamAroundAsync means the
	-- server sent everything it has around that point, so if nothing is there then nothing is there.
	-- Without it, an enemy standing in an open field past the streamed radius reads as "unknown"
	-- forever, because the query legitimately finds no parts.
	local regions = {}

	local function streamRadius()
		if radius == nil then
			local ok, value = pcall(function() return workspace.StreamingTargetRadius end)
			radius = (ok and tonumber(value)) or 1024
		end
		return radius
	end

	-- True when a finished request covers `world`. Half a radius is the boundary: the region the
	-- server sends is centred on the point asked for, so its inner half is unambiguously covered.
	-- ponytail: 60 s expiry, because the engine may stream the region back out once the player
	-- leaves. Ceiling: a stale entry can claim coverage that has since gone; the part query in
	-- SilentAim still runs first and overrides a positive answer. Upgrade path is to tie expiry to
	-- the engine's own stream-out, which is not exposed.
	function kobalt.streamedAt(world)
		if not workspace.StreamingEnabled then return true end
		local now = os.clock()
		local reach = streamRadius() * 0.5
		for index = #regions, 1, -1 do
			local region = regions[index]
			if now - region.at > 60 then
				table.remove(regions, index)
			elseif (region.pos - world).Magnitude <= reach then
				return true
			end
		end
		return false
	end

	-- Returns true only when a request actually went out. Inside the engine's own streaming radius
	-- there is nothing to ask for, so this returns false rather than reporting work. `urgent` is a
	-- target's line of sight; without it the request is a preload and yields to urgent ones.
	--
	-- ponytail: one request at a time, one per second, deduped within 256 studs. Ceiling: a long
	-- sweep (sprinting while turning) can outrun it, so the far edge of the view may still pop in.
	-- Upgrade path is a small distance-ordered queue fed from the aim ray, not a wider throttle.
	function kobalt.streamAt(world, urgent)
		if typeof(world) ~= 'Vector3' then return false end
		if not workspace.StreamingEnabled then return false end
		-- Streaming follows the character, so distance is measured from it, not the camera.
		local char = lplr.Character
		local root = char and char:FindFirstChild('HumanoidRootPart')
		local anchor = root and root.Position
		if anchor and (world - anchor).Magnitude <= streamRadius() then
			return false
		end
		-- Already sent and still fresh in the ledger: asking again only spends the slot.
		if kobalt.streamedAt(world) then return false end
		local now = os.clock()
		if urgent then
			urgentAt = now
		elseif now - urgentAt < 2 then
			return false
		end
		if inFlight and now - askedAt < 8 then return false end
		if askedPos and now - askedAt < 1 and (world - askedPos).Magnitude < 256 then return false end
		local request = lplr.RequestStreamAroundAsync
		if not request then return false end
		askedAt, askedPos, inFlight = now, world, true
		-- RequestStreamAroundAsync yields until the region lands (up to the timeout), so it must not
		-- run on the caller's thread.
		task.spawn(function()
			-- A clean return means the region arrived: the call yields until it has. That, not the
			-- absence of parts, is what makes an empty area readable.
			local ok = pcall(request, lplr, world, 4)
			inFlight = false
			if not ok then return end
			if #regions > 32 then table.remove(regions, 1) end
			regions[#regions + 1] = {pos = world, at = os.clock()}
		end)
		return true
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

for _, v in {'Killaura', 'Reach', 'Velocity', 'AutoClicker', 'NoClickDelay', 'TriggerBot', 'Spider', 'NoSlowdown', 'KeepSprint', 'SafeWalk', 'Parkour', 'MouseTP', 'Disabler', 'HumSpoofer', 'AntiRagdoll', 'TargetStrafe', 'Desync', 'Invisible', 'Jesus', 'Swim', 'MurderMystery', 'AnimationPlayer', 'SpinBot'} do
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
	shot claimed nothing.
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
local SilentAim, Target, Range, FovRadius, HitChance, AimPart, VisibleOnly, LeadOffset
local Wallbang, WallbangDepth
local AutoFire
local Priority, Sticky
local FovCircle, FovColor, FollowMouse, StatusText, Marker, MarkerColor, Snapline, Debug

local currentTarget, currentPoint, currentDist
local lockedTarget, lockedUntil = nil, 0
local rollUntil, rollPass = 0, false
-- A Default = true toggle runs its Function during creation, before the local it is being
-- assigned to exists, and before any option declared after it exists at all. Nothing that reads
-- an option may run until the module is fully built; the last line of the file flips this.
local optionsReady = false

-- ── Aim reference ────────────────────────────────────────────────────────────
--
-- The FOV test is measured from wherever the cursor is rather than from the middle of the
-- screen, so the circle drawn around the cursor is genuinely the set of targets that can be
-- taken. While the mouse is locked -- which is every first-person moment -- GetMouseLocation
-- already sits at the centre, so this changes nothing there and only shows up with a free cursor.

local function aimScreenPoint(camera)
	local viewport = camera.ViewportSize
	local centre = Vector2.new(viewport.X / 2, viewport.Y / 2)
	if not (optionsReady and FollowMouse.Enabled) then return centre end
	local point = inputService:GetMouseLocation()
	-- (0, 0) is what comes back before the cursor has ever moved.
	if point.X <= 0 and point.Y <= 0 then return centre end
	return point
end

-- The FOV is the circle on screen, in pixels: a target is in it when its body projects inside the
-- circle drawn around the aim point. At the slider's maximum there is no circle and any direction
-- counts. Drawing, WorldToViewportPoint and GetMouseLocation all use viewport pixels, so the test
-- and the circle are the same shape.
local FOV_MAX = 1000

local function fovUnlimited()
	return FovRadius.Value >= FOV_MAX
end

-- Smallest pixel distance from `aim` to any of the points, or nil when all are behind the camera.
local function screenDistance(camera, aim, points)
	local best
	for _, world in points do
		local screen = camera:WorldToViewportPoint(world)
		if screen.Z > 0 then
			local d = (Vector2.new(screen.X, screen.Y) - aim).Magnitude
			if not best or d < best then best = d end
		end
	end
	return best
end

-- Head, root and aim point: the target counts as soon as any of its body is inside the circle.
local function bodyPoints(ent, point)
	local list = {ent.RootPart.Position, ent.Head.Position}
	if point then list[3] = point end
	return list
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

-- How far this weapon can really reach. fireOne despawns the bullet at
-- min(timeFor(v0, drag, range), 4) s (:1535) and drag caps distance at v0/drag. WeaponStats falls back
-- to Range = 1000 m for any gun whose config omits it, so stats.range alone let some guns lock onto
-- players across the map. The Range slider is a hard cap on top of the weapon's reach.
local function weaponReach(stats)
	if not (stats and stats.isGun and type(stats.v0) == 'number' and stats.v0 > 1) then return nil end
	local range = (type(stats.range) == 'number' and stats.range > 0) and stats.range or math.huge
	local drag = type(stats.drag) == 'number' and stats.drag or 0
	local limit = 4
	if ballistics and ballistics.timeFor and range < math.huge then
		local ok, t = pcall(ballistics.timeFor, stats.v0, drag, range)
		if ok and type(t) == 'number' then limit = math.min(t, 4) end
	end
	local reach = drag < 1e-4 and stats.v0 * limit or stats.v0 / drag * (1 - math.exp(-drag * limit))
	return math.min(range, reach)
end

local function aimRange()
	local reach = weaponReach(weaponStats())
	return reach and math.min(reach, Range.Value) or Range.Value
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

-- ── Streamed geometry ───────────────────────────────────────────────────────
-- KOBALT's map is 7 km across and the place streams it. A part the client has not been handed is
-- not in workspace: it is not drawn, and a raycast towards it finds nothing. So a clear line past
-- the streamed radius proves only that nothing *local* was in the way, which is why the status used
-- to say VISIBLE on a shot that then hit a wall the server could see. Nothing client-side changes
-- the place's streaming radius, but the engine will hand over a region you ask for, and
-- RequestStreamAroundAsync is that ask (the same call BootCoverScript preloads the lobby with).
--
-- Trust therefore has two sources: inside the engine's own streaming target radius, or real parts
-- present at the point being judged. The second half is deliberately evidence and not memory -- if
-- the engine streams the region back out, the evidence goes away with it.
local geoParams = OverlapParams.new()
geoParams.FilterType = Enum.RaycastFilterType.Exclude
local geoIgnore, geoIgnoreFor = nil, nil

-- A body part, ghost part included, belongs to whatever humanoid model owns it. Same walk the game's
-- own Hitbox.characterOf does, kept local because that one is not exported.
local function characterOfPart(part)
	local parent = part.Parent
	for _ = 1, 6 do
		if not parent or parent == workspace then return nil end
		if parent:IsA('Model') and parent:FindFirstChildOfClass('Humanoid') then return parent end
		parent = parent.Parent
	end
	return nil
end

-- Terrain is excluded on purpose: it is one huge part covering the whole map, so its presence says
-- nothing about whether the buildings standing on it were streamed in.
local function geoFilter()
	local char = lplr.Character
	if geoIgnore and geoIgnoreFor == char then return geoIgnore end
	local list = {}
	for _, inst in {workspace.CurrentCamera, workspace:FindFirstChild('Loot'), workspace:FindFirstChild('Projectiles'), workspace:FindFirstChildOfClass('Terrain')} do
		if inst then list[#list + 1] = inst end
	end
	if char then list[#list + 1] = char end
	geoIgnore, geoIgnoreFor = list, char
	return list
end

-- Memoised per 64-stud cell for a moment. A line is now sampled along its length and several
-- targets are judged per frame, so a single-entry memo just thrashed between them.
local geoCache = {}
local geoWrites = 0
local GEO_TTL = 0.25

-- True parts of the world at `world`, with anything that belongs to a body filtered out -- an
-- enemy's own head sitting at the query point is not evidence that the building behind them was
-- streamed in.
local function worldGeometryAt(world)
	geoParams.FilterDescendantsInstances = geoFilter()
	local ok, parts = pcall(workspace.GetPartBoundsInRadius, workspace, world, 40, geoParams)
	if not ok then return false end
	for _, part in parts do
		if not characterOfPart(part) then return true end
	end
	return false
end

-- `StreamingTargetRadius` is a newer property and is not readable on every client build, so it is
-- probed once and cached rather than indexed per query.
local streamRadius = nil
local function targetRadius()
	if streamRadius == nil then
		local ok, value = pcall(function() return workspace.StreamingTargetRadius end)
		streamRadius = (ok and tonumber(value)) or 1024
	end
	return streamRadius
end

-- Streaming follows the character, not the camera, so that is the anchor: a Scriptable camera
-- looking further than the character can see is exactly the case that used to read as clear.
local function streamAnchor()
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	if root then return root.Position end
	local camera = workspace.CurrentCamera
	return camera and camera.CFrame.Position
end

local function geometryLoadedAt(world)
	if not workspace.StreamingEnabled then return true end
	local anchor = streamAnchor()
	if not anchor then return true end
	-- The engine streams this radius around the character by itself, so anything inside it got sent.
	if (world - anchor).Magnitude <= targetRadius() then return true end
	local key = math.floor(world.X / 64) .. ':' .. math.floor(world.Y / 64) .. ':' .. math.floor(world.Z / 64)
	local now = os.clock()
	local hit = geoCache[key]
	if hit and now - hit.at < GEO_TTL then return hit.loaded end
	-- Real parts win over everything: if something is here, the geometry is unquestionably loaded.
	-- A failed query is not evidence of geometry; treat it as unloaded so nothing is claimed on it.
	local found = worldGeometryAt(world)
	if found then
		geoCache[key] = {loaded = true, at = now}
		return true
	end
	-- Nothing here. That is either real emptiness or a region the client never received, and only
	-- the request ledger can tell them apart: a region the server finished sending is evidence that
	-- nothing is here. Without this, an enemy standing in an open field past the streamed radius
	-- would read as "unknown" forever and every long shot over open ground would be refused.
	-- Checked after the query on purpose -- a stale entry must not be able to skip the parts test.
	local covered = (kobalt.streamedAt and kobalt.streamedAt(world)) == true
	-- A periodic sweep keeps the table from growing with every cell a long line ever crossed.
	geoWrites += 1
	if geoWrites % 64 == 0 then
		for k, entry in geoCache do
			if now - entry.at >= GEO_TTL then geoCache[k] = nil end
		end
	end
	geoCache[key] = {loaded = covered, at = now}
	return covered
end

-- Asking for the region is base.lua's job: it owns the one throttle, and Map Stream asks through the
-- same door. Marked urgent so a target's region is asked for ahead of Map Stream's horizon.
local function requestRegion(world)
	if kobalt.streamAt then kobalt.streamAt(world, true) end
end

-- The cover that decides a long shot is usually between the shooter and the target, not beside
-- the target, so every stretch of the line past the streamed radius must be loaded, not only its
-- end. Walked near to far; returns the first unloaded point so that is the region asked for.
local PATH_STEP = 128
local function pathLoaded(from, to)
	if not workspace.StreamingEnabled then return true end
	local offset = to - from
	local steps = math.max(1, math.ceil(offset.Magnitude / PATH_STEP))
	for index = 1, steps do
		local point = from + offset * (index / steps)
		if not geometryLoadedAt(point) then return false, point end
	end
	return true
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

-- 'clear' | 'blocked' | 'unverified'. Unverified is not a soft clear: a shot through geometry this
-- client was never sent is a shot into a wall the server can see. Blocked and unverified are
-- therefore refused by the same callers, and differ only in what the status line can say.
local function lineState(origin, part, point)
	local target = point or part.Position
	if not segmentClear(origin, target, ignoreList(part)) then return 'blocked' end
	local loaded, gap = pathLoaded(origin, target)
	if loaded then return 'clear' end
	requestRegion(gap)
	return 'unverified'
end

-- ── Hitbox Expander ──────────────────────────────────────────────────────────
-- The KOBALT HitBoxes module (Blatant/HitBoxes.lua) grows enemy Heads and records each one's real
-- size in kobalt.hitboxOriginal. The server judges claims against the real part, so everything here
-- that picks or sends a point on a body works from that recorded size, not from a subtraction.

local function isExpanded(part)
	local saved = kobalt.hitboxOriginal and kobalt.hitboxOriginal[part]
	return saved ~= nil and part.Size ~= saved.Size
end

local function trueSize(ent, part)
	local saved = kobalt.hitboxOriginal and kobalt.hitboxOriginal[part]
	return saved and saved.Size or part.Size
end

local function clampLocal(point, half)
	return Vector3.new(
		math.clamp(point.X, -half.X, half.X),
		math.clamp(point.Y, -half.Y, half.Y),
		math.clamp(point.Z, -half.Z, half.Z)
	)
end

local function clampToTrueBox(ent, part, world)
	return part.CFrame * clampLocal(part.CFrame:PointToObjectSpace(world), trueSize(ent, part) * 0.5)
end

-- Where a bullet that touched the grown box at `world`, travelling along `dir`, meets the real box.
-- Slab test in the part's space; the claim then lies on the bullet's own path, which is what the
-- server's replay of the shot can agree with. A bullet that only clipped the grown corner never
-- meets the real box, so the claim is the real-box point closest to its path instead of the point
-- closest to where it touched.
local AXES = {'X', 'Y', 'Z'}
local function claimOnTrueBox(ent, part, world, dir)
	if typeof(dir) ~= 'Vector3' or dir.Magnitude < 1e-4 then return clampToTrueBox(ent, part, world) end
	local cf = part.CFrame
	local half = trueSize(ent, part) * 0.5
	local o = cf:PointToObjectSpace(world)
	local d = cf:VectorToObjectSpace(dir.Unit)
	local span = part.Size.Magnitude + 1
	local tMin, tMax = 0, span
	for _, axis in AXES do
		local oa, da, ha = o[axis], d[axis], half[axis]
		if math.abs(da) < 1e-6 then
			if math.abs(oa) > ha then tMin = math.huge break end
		else
			local t1, t2 = (-ha - oa) / da, (ha - oa) / da
			if t1 > t2 then t1, t2 = t2, t1 end
			tMin, tMax = math.max(tMin, t1), math.min(tMax, t2)
			if tMin > tMax then break end
		end
	end
	if tMin <= tMax then return cf * (o + d * tMin) end
	local best, bestGap = nil, math.huge
	for index = 0, 24 do
		local p = o + d * (span * index / 24)
		local c = clampLocal(p, half)
		local gap = (p - c).Magnitude
		if gap < bestGap then best, bestGap = c, gap end
	end
	return cf * best
end

-- Closest approach of the segment a->b to a part's real box. The distance from a point on a line to a
-- convex box is convex along the line, so a ternary search finds the minimum. Returns the gap, the
-- fraction along a->b where it happens, and the point on the real box nearest the segment.
local function segmentToTrueBox(ent, part, a, b)
	local cf = part.CFrame
	local half = trueSize(ent, part) * 0.5
	local la, lb = cf:PointToObjectSpace(a), cf:PointToObjectSpace(b)
	local delta = lb - la
	local function gapAt(frac)
		local p = la + delta * frac
		return (p - clampLocal(p, half)).Magnitude
	end
	local lo, hi = 0, 1
	for _ = 1, 32 do
		local m1, m2 = lo + (hi - lo) / 3, hi - (hi - lo) / 3
		if gapAt(m1) <= gapAt(m2) then hi = m2 else lo = m1 end
	end
	local frac = (lo + hi) / 2
	local p = la + delta * frac
	local c = clampLocal(p, half)
	return (p - c).Magnitude, frac, cf * c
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

-- Keyed by entity AND origin. The origin is the whole basis of the verdict: a third-person muzzle
-- swings studs per frame, and a 'clear' measured from where the bullet left a tenth of a second ago
-- can be a wall from where it leaves now. Re-testing per zone is what the 0.1 s window is for.
local aimCache = setmetatable({}, {__mode = 'k'})

-- Returns part, frac, state. `state` is lineState's verdict for the chosen point, or nil when
-- nothing was tested (fixed modes). A zone is only preferred when its line is verified clear; the
-- best remaining one is still returned, reporting what it is, so Visible Only can refuse it.
local function aimPart(ent, origin, stats)
	if AimPart.Value ~= 'Auto' then return fixedPart(ent), 0, nil end

	local now = os.clock()
	local cached = aimCache[ent]
	if cached and now - cached.at < 0.1 and cached.part.Parent and cached.part:IsDescendantOf(ent.Character)
		and (cached.origin - origin).Magnitude < 8 then
		return cached.part, cached.frac, cached.state
	end

	local options = zoneOptions(ent, stats)
	local choice, state
	local rank = {blocked = 0, unverified = 1, clear = 2}
	for _, option in options do
		local verdict = lineState(origin, option.part, pointOn(ent, option.part, option.frac))
		if not choice or rank[verdict] > (rank[state] or -1) then
			choice, state = option, verdict
		end
		if verdict == 'clear' then break end
	end
	choice = choice or options[1]
	if not choice then return fixedPart(ent), 0, nil end

	aimCache[ent] = {at = now, origin = origin, part = choice.part, frac = choice.frac, state = state}
	return choice.part, choice.frac, state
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
-- Velocity used for the lead. Vertical speed only counts while the target is really in the air:
-- a grounded target's vertical component is animation noise and would aim over or under it.
local function motionOf(ent)
	local velocity = ent.RootPart.AssemblyLinearVelocity
	if math.abs(velocity.Y) < 4 then
		velocity = Vector3.new(velocity.X, 0, velocity.Z)
	end
	return velocity
end

-- Collects every eligible enemy inside range and the FOV circle. The cheap tests (distance, screen
-- position) run first so the zone rays are only paid for targets that can actually be taken.
-- `score` is the pixel distance from the aim point, which is what Crosshair priority sorts on.
local function candidates(origin, camera, aim)
	local radius = FovRadius.Value
	local unlimited = fovUnlimited()
	local range = aimRange()
	-- Wallbang fires from under the floor, so a line that is blocked from the muzzle is not a reason to skip.
	local needVision = VisibleOnly.Enabled and not Wallbang.Enabled
	local found = {}
	local stats = weaponStats()
	if AimPart.Value ~= 'Auto' then stats = nil end

	for _, ent in entitylib.List do
		if not eligible(ent) then continue end
		local rootDist = (ent.RootPart.Position - origin).Magnitude
		if rootDist > range + 4 then continue end
		local score = screenDistance(camera, aim, bodyPoints(ent))
		if not unlimited and not (score and score <= radius) then continue end

		local part, frac, state = aimPart(ent, origin, stats)
		if not part then continue end
		local point = pointOn(ent, part, frac)
		local dist = (point - origin).Magnitude
		if dist < 0.5 or dist > range then continue end
		if not state then state = lineState(origin, part, point) end
		if needVision and state ~= 'clear' then continue end

		found[#found + 1] = {
			entity = ent,
			part = part,
			frac = frac,
			dist = dist,
			-- 'clear' means the line can be proven. 'unverified' means the geometry it has to pass
			-- through was never streamed here, so the shot is refused while the marker still names
			-- the target -- which is the whole point of reporting NO DATA instead of VISIBLE.
			state = state,
			-- Behind the camera only happens with no circle; those rank after everything on screen.
			score = score or (1e6 + dist),
			health = (ent.Humanoid and ent.Humanoid.Health) or math.huge
		}
	end

	return found
end

-- A target that can be shot outranks one that cannot, whatever the priority mode. Unverified lines
-- are always refused at fire time, so ranking one first left the shot unredirected while a clear
-- enemy stood right next to it.
local TIER = {clear = 0, blocked = 1, unverified = 2}
local function shotTier(option)
	return TIER[option.state] or 0
end

local function better(a, b, mode)
	if shotTier(a) ~= shotTier(b) then return shotTier(a) < shotTier(b) end
	if mode == 'Distance' then return a.dist < b.dist end
	if mode == 'Health' then
		if a.health ~= b.health then return a.health < b.health end
		return a.score < b.score
	end
	return a.score < b.score
end

-- Same fields as candidates() returns, for one entity (the sticky hold) without the circle test.
local function entityPick(ent, origin, camera, aim)
	if not eligible(ent) then return nil end
	local stats = AimPart.Value == 'Auto' and weaponStats() or nil
	local part, frac, state = aimPart(ent, origin, stats)
	if not (part and part.Parent) then return nil end
	local point = pointOn(ent, part, frac)
	local dist = (point - origin).Magnitude
	if dist < 0.5 then return nil end
	return {
		entity = ent,
		part = part,
		frac = frac,
		state = state,
		dist = dist,
		score = screenDistance(camera, aim, bodyPoints(ent, point)) or (1e6 + dist),
		health = (ent.Humanoid and ent.Humanoid.Health) or math.huge
	}
end

-- Keeps the chosen enemy for a moment after they stop being the best pick. Without this the
-- target flickers between two people standing near each other, every shot goes somewhere
-- different, and the indicator is unreadable.
local function pickTarget(origin, camera, aim)
	local list = candidates(origin, camera, aim)
	local now = os.clock()
	if #list == 0 then
		-- Keep the lock for the marker; do not return a pick here or a shot would leave the circle.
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

	-- The hold window only refreshes while the locked target is still the natural pick.
	if best.entity == lockedTarget then
		lockedUntil = now + Sticky.Value
	elseif held and now < lockedUntil and shotTier(held) <= shotTier(best) then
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

-- Solved exactly against the game's own arc. Ballistics.position puts the bullet at
--   origin + dir * dist(v0, drag, t) - (0, G t^2 / 2, 0)
-- so it reaches P at time t when dir points at P raised by G t^2 / 2 and t = timeFor(|raised - origin|).
-- P is the target's position at that same t, so lead and drop are iterated together until t settles.
-- The game's intercept + aimDir run 4 and 3 fixed passes, each from a different distance, which leaves
-- a small error that grows with range. G is Ballistics.G, the constant the server replays with.
-- Lead Offset adds time on top of the flight for replication delay.
local groundParams = RaycastParams.new()
groundParams.FilterType = Enum.RaycastFilterType.Exclude

local function solveDirection(origin, part, frac, ent, stats)
	local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
	local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
	local point = pointOn(ent, part, frac)
	local G = ballistics and type(ballistics.G) == 'number' and ballistics.G or nil

	if G and ballistics.timeFor and ent.RootPart then
		local velocity = motionOf(ent)
		local extra = (LeadOffset and LeadOffset.Value or 0) / 1000
		-- A falling target stops at the floor; it does not keep dropping through it.
		local floorY
		if velocity.Y < 0 then
			local root = ent.RootPart
			groundParams.FilterDescendantsInstances = ignoreList(part)
			local hit = workspace:Raycast(root.Position, Vector3.new(0, -300, 0), groundParams)
			if hit then
				floorY = hit.Position.Y + (point.Y - (root.Position.Y - (ent.HipHeight or 3)))
			end
		end
		local flight, predicted, raised = 0, point, point
		local solved = false
		for _ = 1, 16 do
			predicted = point + velocity * (flight + extra)
			if floorY and predicted.Y < floorY then
				predicted = Vector3.new(predicted.X, floorY, predicted.Z)
			end
			raised = predicted + Vector3.new(0, 0.5 * G * flight * flight, 0)
			local ok, time = pcall(ballistics.timeFor, v0, drag, (raised - origin).Magnitude)
			if not (ok and type(time) == 'number') then break end
			local settled = math.abs(time - flight) < 1e-5
			flight = time
			if settled then
				solved = true
				break
			end
		end
		local offset = raised - origin
		if solved and offset.Magnitude > 0.0001 then
			return offset.Unit, predicted, flight
		end
	end

	if ballistics and ballistics.intercept then
		local velocity = ent.RootPart and motionOf(ent) or Vector3.zero
		local ok, lead = pcall(ballistics.intercept, origin, point, velocity, v0, drag)
		if ok and typeof(lead) == 'Vector3' then point = lead end
	end
	if ballistics and ballistics.aimDir then
		local ok, dir = pcall(ballistics.aimDir, origin, point, v0, drag)
		if ok and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 then
			return dir.Unit, point, nil
		end
	end
	local offset = point - origin
	if offset.Magnitude < 0.0001 then return nil end
	return offset.Unit, point, nil
end

-- The verdict for the shot as it will actually fly. A straight line to where the target stands now
-- is not what the server replays: the bullet arcs above that line (metres of rise mid-flight at
-- long range) and ends where the target will be, not where it is. Either can put a wall in or out
-- of the way, which is the far-range "said VISIBLE, hit cover" case even once geometry is loaded.
-- Walked in the same Ballistics.position slices stepSegment uses, so it judges the same chords.
-- Returns 'clear' | 'blocked' | 'unverified', or nil when the arc cannot be walked (fall back to
-- lineState). Hitting the target's own body counts as clear.
local function arcState(origin, dir, flight, ent, stats)
	if not (ballistics and ballistics.position and dir and type(flight) == 'number' and flight > 0) then return nil end
	local character = ent.Character
	if not character then return nil end
	local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
	local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
	local step = (type(ballistics.MAX_SEG) == 'number' and ballistics.MAX_SEG > 0) and ballistics.MAX_SEG or 0.05
	local ignore = table.clone(bulletExclude())
	local tracers = workspace:FindFirstChild('__vapeTracers')
	if tracers then ignore[#ignore + 1] = tracers end

	local previous, t, gap = origin, 0, nil
	while t < flight - 1e-4 do
		local nextT = math.min(t + step, flight)
		local ok, point = pcall(ballistics.position, origin, dir, v0, drag, nextT)
		if not (ok and typeof(point) == 'Vector3') then return nil end
		local hit = segmentBlocker(previous, point, ignore)
		if hit then
			if hit.Instance and hit.Instance:IsDescendantOf(character) then break end
			-- Known cover is a fact even past a stretch that was never streamed.
			return 'blocked'
		end
		if not gap then
			local loaded, where = pathLoaded(previous, point)
			if not loaded then gap = where end
		end
		previous, t = point, nextT
	end
	if gap then
		requestRegion(gap)
		return 'unverified'
	end
	return 'clear'
end

-- Wallbang origin: straight under the root, below the surface the root stands over. The bullet then
-- leaves from under the terrain and rises to the target, passing under cover that sits on the floor.
-- The caller still has to prove the arc from here is clear (arcState walks it the way the game does).
local function undergroundOrigin()
	local ent = entitylib.isAlive and entitylib.character
	local root = ent and ent.RootPart
	if not root then return nil end
	groundParams.FilterDescendantsInstances = {ent.Character}
	local hit = workspace:Raycast(root.Position, Vector3.new(0, -80, 0), groundParams)
	local surface = hit and hit.Position.Y or (root.Position.Y - 3)
	return Vector3.new(root.Position.X, surface - WallbangDepth.Value, root.Position.Z)
end

-- One decision for a pick, shared by the shot and the status line so the label is what the shot does.
-- Wallbang on: the shot leaves from under the floor whenever that path is clear (cover or not), and
-- also when the muzzle path is no better. Off, or no under-floor origin: the muzzle as the game built it.
-- Returns dir, point, flight, state, shifted-origin (nil when the muzzle is used).
local function planShot(origin, pick, stats)
	local dir, point, flight = solveDirection(origin, pick.part, pick.frac, pick.entity, stats)
	if not dir then return nil end
	local state = arcState(origin, dir, flight, pick.entity, stats)
		or lineState(origin, pick.part, pointOn(pick.entity, pick.part, pick.frac))
	if Wallbang.Enabled then
		local under = undergroundOrigin()
		if under then
			local d2, p2, f2 = solveDirection(under, pick.part, pick.frac, pick.entity, stats)
			if d2 then
				local s2 = arcState(under, d2, f2, pick.entity, stats)
					or lineState(under, pick.part, pointOn(pick.entity, pick.part, pick.frac))
				if s2 == 'clear' or state ~= 'clear' then
					return d2, p2, f2, s2, under
				end
			end
		end
	end
	return dir, point, flight, state, nil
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
		pick = pickTarget(origin, camera, aimScreenPoint(camera))
	end
	if not pick then return nil end

	-- Re-tested from the origin the bullet will actually leave, not the one the marker was solved
	-- from. Two different refusals:
	--   * unverified -- the geometry this line crosses was never streamed here, so nothing on this
	--     client can say whether the shot is clear. Always refused: redirecting onto a target behind
	--     cover the client cannot see is the exact "said VISIBLE, hit a wall" report. The region has
	--     been requested by then, so a moment later the same target becomes judgeable.
	--   * blocked -- known cover in the way. That is a fact rather than a blind spot, so it stays the
	--     user's choice through Visible Only, as before.
	local stats = weaponStats()
	local dir, point, _, state, shifted = planShot(origin, pick, stats)
	if not dir then return nil end
	if state == 'unverified' then return nil end
	-- Wallbang exists to shoot targets cover hides, so it is not held to Visible Only.
	if state == 'blocked' and VisibleOnly.Enabled and not Wallbang.Enabled then return nil end

	currentTarget, currentPoint, currentDist = pick.entity, point, pick.dist
	targetinfo.Targets[pick.entity] = os.clock() + 1

	-- Handed to the remote hooks below, which run later in the same shot.
	pendingShot = {
		entity = pick.entity,
		part = pick.part,
		frac = pick.frac,
		point = point,
		origin = origin,
		shift = shifted,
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

-- ── Shot helpers ─────────────────────────────────────────────────────────────

pcall(function()
	net = require(game:GetService('ReplicatedStorage').RELOCATED_MODULES.Utilities.Net)
end)

-- The game despawns a bullet at maxT = min(timeFor(v0, drag, stats.range), 4) (fireOne:1535).
local function maxFlight(stats, v0, drag)
	local range = stats and type(stats.range) == 'number' and stats.range or nil
	local limit = 3
	if range and ballistics and ballistics.timeFor then
		local ok, value = pcall(ballistics.timeFor, v0, drag, range)
		if ok and type(value) == 'number' then limit = value end
	end
	return math.min(limit, 4)
end

local function installWeaponHooks()
	if not net or not kobalt.remoteFilters then return end

	local okFire, fireRemote = pcall(net.event, 'WeaponFire')
	local okHit, hitRemote = pcall(net.event, 'WeaponHit')
	if not (okFire and fireRemote and okHit and hitRemote) then return end

	-- Shots the game has already claimed a hit for, so Thick Bullet never sends a second claim.
	local claimedShots, claimedCount = {}, 0
	-- Origin and direction each shot left with, by shotId, so a claim on a grown head can be put where
	-- that bullet's own path meets the real head.
	local firedShots, firedCount = {}, 0
	local headshotClaim

	local function travelDir(payload)
		local shot = firedShots[payload.shotId]
		if not shot then return nil end
		local fly = type(payload.fly) == 'number' and payload.fly or nil
		if fly and ballistics and ballistics.velocity then
			local stats = weaponStats()
			local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
			local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
			local ok, vel = pcall(ballistics.velocity, shot.dir, v0, drag, fly)
			if ok and typeof(vel) == 'Vector3' and vel.Magnitude > 1e-4 then return vel end
		end
		return payload.hitPos - shot.origin
	end

	-- Headshot Override. The bullet stopped on the body at hitPos; look back along the stretch of path
	-- it just flew for the head's closest approach. Within Head Reach the claim moves to the point on
	-- the real head nearest that path, at the flight time the bullet passed it, so the claim still
	-- describes a bullet the server's replay could have flown. Further than that the body hit stands:
	-- a sure body hit beats a head claim the server throws out.
	local LOOKBACK = 40
	function headshotClaim(ent, head, payload)
		local reach = kobalt.headshotReach or 4
		local dir = travelDir(payload)
		local point, gap, fly
		if typeof(dir) == 'Vector3' and dir.Magnitude > 1e-4 then
			local unit = dir.Unit
			local frac
			gap, frac, point = segmentToTrueBox(ent, head, payload.hitPos - unit * LOOKBACK, payload.hitPos)
			if type(payload.fly) == 'number' then
				local stats = weaponStats()
				local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
				local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
				local speed = math.max(v0 * math.exp(-drag * payload.fly), 1)
				fly = math.max(payload.fly - (1 - frac) * LOOKBACK / speed, 0)
			end
		else
			point = clampToTrueBox(ent, head, payload.hitPos)
			gap = (point - payload.hitPos).Magnitude
		end
		if gap > reach then return false end
		payload.part = head
		payload.hitPos = point
		if fly then payload.fly = fly end
		return true
	end

	-- The game's own claim for a shot on an expanded hitbox lands on the inflated surface, which is
	-- outside the part the server checks. Move it onto the real box, on the bullet's path. Headshot
	-- Override moves a body claim onto the head of the same character first.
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
				local onHead = false
				if kobalt.headshotOverride and head and head.Parent and part ~= head and isEnemy(ent) then
					onHead = headshotClaim(ent, head, payload)
					if onHead then part = head end
				end
				if not onHead and isExpanded(part) then
					payload.hitPos = claimOnTrueBox(ent, part, payload.hitPos, travelDir(payload))
				end
			end
		end
	end

	-- Thick Bullet. The game's walk is a hairline ray, so a shot that passes beside a body claims
	-- nothing. This flies the same arc next to the real bullet and in step with it, so a body is tested
	-- where it stands when the bullet actually gets there, not where it stood at the trigger pull.
	-- Cover is found with the same hairline the game uses: a sphere would stop on a doorframe or the
	-- ground the bullet clears. Only bodies get the thickness. When the path passes within Thickness of
	-- an enemy and the game made no claim of its own, this claims the highest-damage part in reach, at
	-- the point on its real box nearest the path and the flight time the bullet passed it.

	-- Best part on the first enemy the segment a->b passes within `radius` of, or nil.
	local function thickCandidate(a, b, radius, class, pass)
		local length = (b - a).Magnitude
		local axis = length > 1e-4 and (b - a) / length or Vector3.zero
		local headReach = kobalt.headshotOverride and math.max(kobalt.headshotReach or 0, radius) or radius
		local chosen
		for _, ent in entitylib.List do
			if not eligible(ent) then continue end
			local centre = ent.RootPart.Position
			local along = math.clamp((centre - a):Dot(axis), 0, length)
			if (centre - (a + axis * along)).Magnitude > headReach + 8 then continue end
			local best, first, head
			for _, part in ent.Character:GetChildren() do
				if not part:IsA('BasePart') then continue end
				if pass then
					local okPass, through = pcall(pass, part)
					if okPass and through then continue end
				end
				local gap, frac, point = segmentToTrueBox(ent, part, a, b)
				if part == ent.Head then head = {part = part, point = point, frac = frac, gap = gap, mult = math.huge} end
				if gap > radius then continue end
				local mult = 1
				if hitbox then
					local okZone, zone = pcall(hitbox.zoneFor, ent.Character, part, point)
					if okZone then
						local okMult, value = pcall(hitbox.mult, class, zone)
						if okMult and type(value) == 'number' then mult = value end
					end
				end
				first = math.min(first or frac, frac)
				if not best or mult > best.mult + 1e-6 then
					best = {part = part, point = point, frac = frac, gap = gap, mult = mult}
				end
			end
			-- Headshot Override reaches a little further for the head of a body the bullet does brush.
			if best and head and best.part ~= head.part and kobalt.headshotOverride and head.gap <= headReach then
				best = head
			end
			if best and (not chosen or first < chosen.first) then
				chosen = best
				chosen.first = first
			end
		end
		return chosen
	end

	local function thickAssist(payload)
		local radius = kobalt.thickBullet
		if not (radius and radius > 0 and type(payload) == 'table' and ballistics) then return end
		local origin, dir, id = payload.origin, payload.dir, payload.shotId
		if not (typeof(origin) == 'Vector3' and typeof(dir) == 'Vector3' and dir.Magnitude > 0.0001 and id ~= nil) then return end
		local stats = weaponStats()
		local v0 = (stats and type(stats.v0) == 'number' and stats.v0 > 1) and stats.v0 or FALLBACK_SPEED
		local drag = (stats and type(stats.drag) == 'number') and stats.drag or 0
		local class = (stats and (stats.damageClass or stats.class)) or 'AR'
		dir = dir.Unit
		local born = os.clock()
		task.spawn(function()
			local params = RaycastParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			local ignore = table.clone(bulletExclude())
			local tracers = workspace:FindFirstChild('__vapeTracers')
			if tracers then ignore[#ignore + 1] = tracers end
			local store = shared.__kobaltPassThrough
			local pass = store and store.original
			local step = (type(ballistics.MAX_SEG) == 'number' and ballistics.MAX_SEG > 0) and ballistics.MAX_SEG or 0.05
			local limit = maxFlight(stats, v0, drag)
			local previous, t = origin, 0
			while t < limit - 1e-4 do
				-- Keep pace with the real bullet.
				while os.clock() - born < t do
					runService.Heartbeat:Wait()
					if not alive() or claimedShots[id] then return end
				end
				if claimedShots[id] then return end
				local nextT = math.min(t + step, limit)
				local ok, point = pcall(ballistics.position, origin, dir, v0, drag, nextT)
				if not (ok and typeof(point) == 'Vector3') then return end

				-- Where the hairline stops in this chord, if it does.
				local stopAt, from = nil, previous
				for _ = 1, 8 do
					local offset = point - from
					if offset.Magnitude < 0.001 then break end
					params.FilterDescendantsInstances = ignore
					local hit = workspace:Raycast(from, offset, params)
					if not hit then break end
					local inst = hit.Instance
					local passes = collectionService:HasTag(inst, 'Glass')
					if not passes and pass then
						local okPass, value = pcall(pass, inst)
						passes = okPass and value
					end
					if not passes then
						stopAt = hit.Position
						break
					end
					ignore[#ignore + 1] = inst
					from = hit.Position + offset.Unit * 0.05
				end

				local chordEnd = stopAt or point
				local cand = thickCandidate(previous, chordEnd, radius, class, pass)
				if cand then
					local span = (point - previous).Magnitude
					local share = span > 1e-4 and (chordEnd - previous).Magnitude / span * cand.frac or 0
					local fly = t + (nextT - t) * share
					-- The game steps this same chord now too; if its hairline hit a body it claims first.
					task.wait(0.1)
					if claimedShots[id] or not alive() then return end
					claimedShots[id] = true
					kobalt.fireServer(hitRemote, {
						shotId = id,
						part = cand.part,
						hitPos = cand.point,
						hitNormal = -dir,
						fly = fly,
						pellet = 1
					})
					return
				end
				if stopAt then return end
				previous, t = point, nextT
			end
		end)
	end

	local function shape(_, payload)
		local shot = pendingShot
		pendingShot = nil
		-- Where the bullet really starts (the camera in first person, not the viewmodel muzzle the
		-- tracer is handed). Bullet Tracers draws from here for every shot, aimed or not.
		kobalt.tracerHint = type(payload) == 'table' and typeof(payload.origin) == 'Vector3'
			and {origin = payload.origin, at = os.clock()} or nil

		if not (SilentAim.Enabled and shot and type(payload) == 'table') then return end
		-- A solve whose shot never reached the remote; do not attach it to someone else's.
		if os.clock() - shot.at > 0.5 then return end
		-- The target can die or despawn between the solve and the send; do not claim on a corpse.
		if not (shot.part.Parent and eligible(shot.entity)) then return end

		-- Wallbang: the shot leaves from under the floor. The payload, the walk and the tracer all start
		-- from the shifted point; base.lua's position hook walks the game's bullet from there too.
		if shot.shift and typeof(payload.origin) == 'Vector3' then
			local dir, point = solveDirection(shot.shift, shot.part, shot.frac, shot.entity, shot.stats)
			if dir then
				local holder = shared.__kobaltShot
				if holder then holder.pendingOrigin = {from = payload.origin, to = shot.shift} end
				payload.origin = shot.shift
				payload.dir = dir
				kobalt.tracerHint = {origin = shot.shift, at = os.clock()}
				kobalt.lastShotTarget = {entity = shot.entity, point = point or shot.point, at = os.clock()}
				return
			end
		end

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
		-- For hit effects, when the tracer's own endpoint is not the target (blocked, pierced).
		kobalt.lastShotTarget = {entity = shot.entity, point = target, at = os.clock()}
	end

	kobalt.remoteFilters[fireRemote] = function(self, payload)
		shape(self, payload)
		if type(payload) == 'table' and payload.shotId ~= nil and typeof(payload.origin) == 'Vector3' and typeof(payload.dir) == 'Vector3' then
			firedCount += 1
			if firedCount > 200 then
				table.clear(firedShots)
				firedCount = 1
			end
			firedShots[payload.shotId] = {origin = payload.origin, dir = payload.dir}
		end
		pcall(thickAssist, payload)
	end
end

-- ── Drawings ─────────────────────────────────────────────────────────────────
--
-- The indicator tracks the locked target every frame rather than only redrawing on a shot, so it
-- reads as a lock you can trust before you pull the trigger. Corner brackets rather than a full
-- box, because a box around a player at distance is the same few pixels as the player.

local drawConn, fovCircle
local marker = {}
status = {}

local CLEAR_COLOUR = Color3.fromRGB(120, 230, 140)
local WARN_COLOUR = Color3.fromRGB(240, 190, 90)
local BLOCKED_COLOUR = Color3.fromRGB(235, 110, 110)
local IDLE_COLOUR = Color3.fromRGB(150, 160, 175)

-- Whether the locked target can actually be shot from where the bullet will leave. Three answers,
-- because a far target's cover is often beyond the streamed radius: at that point "VISIBLE" was a
-- claim this client could not support, and the shot went into a wall the server could see.
local function visibilityState()
	if not SilentAim.Enabled then return nil end
	-- This frame's pick, already solved from this frame's camera and shot origin.
	local pick = livePick
	if not (pick and pick.origin and pick.part and pick.part.Parent) then return nil end
	local ent = pick.entity
	if not (ent.Character and ent.Character.Parent) then return nil end
	local state = pick.shot or lineState(pick.origin, pick.part, pointOn(ent, pick.part, pick.frac))
	if state == 'clear' then return pick.wall and 'WALLBANG' or 'VISIBLE', CLEAR_COLOUR end
	if state == 'unverified' then return 'NO DATA', WARN_COLOUR end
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
	local aim = aimScreenPoint(camera)
	local pick = pickTarget(origin, camera, aim)
	if not pick and lockedTarget and os.clock() < lockedUntil then
		local hold = entityPick(lockedTarget, origin, camera, aim)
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
	pick.origin = origin
	pick.stickyOnly = pick.stickyOnly == true
	livePick = pick
	local stats = weaponStats()
	local dir, point, _, state, shifted = planShot(origin, pick, stats)
	pick.shot, pick.wall = state, shifted ~= nil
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
		-- At the slider maximum there is no circle: every direction is in.
		local show = SilentAim.Enabled and not fovUnlimited()
		fovCircle.Visible = show
		if show then
			radius = FovRadius.Value
			fovCircle.Position = aim
			fovCircle.Radius = radius
			fovCircle.Color = Color3.fromHSV(FovColor.Hue, FovColor.Sat, FovColor.Value)
		end
	end

	-- Stacked under the circle, so both lines sit with the cone they describe rather than in a
	-- corner you have to look away to read.
	local stackY = aim.Y + math.max(radius, 14) + 6
	if status.vis then
		local visText, visColour = visibilityState()
		local show = visText ~= nil
		status.vis.Visible, status.bg.Visible, status.edge.Visible = show, show, show
		if show then
			local text = status.vis
			text.Text = visText
			text.Color = visColour
			local bounds = text.TextBounds
			local w, h = bounds.X + 24, bounds.Y + 10
			local x = aim.X - w / 2
			status.bg.Position, status.bg.Size = Vector2.new(x, stackY), Vector2.new(w, h)
			status.edge.Position, status.edge.Size = Vector2.new(x, stackY), Vector2.new(w, h)
			status.edge.Color = visColour
			text.Position = Vector2.new(aim.X - bounds.X / 2, stackY + 5)
		end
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
end

-- ── Auto Fire ────────────────────────────────────────────────────────────────
-- Pulls the trigger through real mouse input, so the game's own Fire binding, fire rate, ammo and
-- reload logic all apply as if you clicked. Taps at the weapon's time-between-shots: a tap fires
-- one shot on semi, bolt and burst guns and keeps an automatic going at full rate. Only fires while
-- a gun is out and the locked target has a clear line from where the bullet leaves.
local vim
pcall(function() vim = game:GetService('VirtualInputManager') end)
local triggerDown, tapAt = false, 0
local TAP_HOLD = 0.035

local function setTrigger(down)
	if down == triggerDown then return end
	triggerDown = down
	if down and mouse1press then return pcall(mouse1press) end
	if not down and mouse1release then return pcall(mouse1release) end
	if vim then
		pcall(function()
			local p = inputService:GetMouseLocation()
			vim:SendMouseButtonEvent(p.X, p.Y, 0, down, game, 0)
		end)
	end
end

local function menuOpen()
	local ok, open = pcall(function()
		local gui = vape.gui and vape.gui:FindFirstChild('ClickGui', true)
		return gui and gui.Visible
	end)
	return ok and open == true
end

local function autoFireTarget()
	if not (optionsReady and SilentAim.Enabled and AutoFire.Enabled) then return nil end
	if inputService:GetFocusedTextBox() or menuOpen() then return nil end
	local stats = weaponStats()
	if not (stats and stats.isGun) then return nil end
	if weaponService then
		local okR, reloading = pcall(weaponService.isReloading)
		if okR and reloading then return nil end
		local okA, ammo = pcall(weaponService.getAmmo)
		if okA and type(ammo) == 'number' and ammo <= 0 then return nil end
	end
	local pick = livePick
	if not (pick and not pick.stickyOnly and pick.origin and pick.part.Parent and eligible(pick.entity)) then return nil end
	-- Auto Fire is unattended, so it only pulls the trigger on a line this client can actually
	-- prove is clear. An unverified line is a shot into possible cover.
	if (pick.shot or lineState(pick.origin, pick.part, pointOn(pick.entity, pick.part, pick.frac))) ~= 'clear' then return nil end
	return stats
end

local function autoFire()
	local stats = autoFireTarget()
	local now = os.clock()
	if triggerDown then
		if not stats or now - tapAt >= TAP_HOLD then setTrigger(false) end
		return
	end
	if not stats then return end
	local tbs = type(stats.tbs) == 'number' and stats.tbs or 0.1
	if now - tapAt >= math.max(tbs, TAP_HOLD * 2) then
		tapAt = now
		setTrigger(true)
	end
end

local warnedAt = 0
local function redraw()
	pcall(autoFire)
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
	local want = alive() and (FovCircle.Enabled or Marker.Enabled or StatusText.Enabled or (AutoFire and AutoFire.Enabled))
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
		local bg = Drawing.new('Square')
		bg.Filled = true
		bg.Color = Color3.fromRGB(10, 12, 18)
		bg.Transparency = 0.75
		bg.Visible = false
		pcall(function() bg.ZIndex = 1 end)
		status.bg = bg
		local edge = Drawing.new('Square')
		edge.Filled = false
		edge.Thickness = 2
		edge.Transparency = 1
		edge.Visible = false
		pcall(function() edge.ZIndex = 2 end)
		status.edge = edge
		local text = Drawing.new('Text')
		text.Size = 22
		text.Center = false
		text.Outline = true
		text.Transparency = 1
		text.Visible = false
		pcall(function() text.Font = 2 end)
		pcall(function() text.ZIndex = 3 end)
		status.vis = text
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

	if not drawConn then
		-- Bound after every other render step, the game's camera included, so the circle, the marker
		-- and the lock are computed from this frame's camera instead of the previous one's.
		local key = 'kobaltSilentAim' .. tostring(GEN)
		runService:BindToRenderStep(key, Enum.RenderPriority.Last.Value + 10, redraw)
		drawConn = {Disconnect = function() runService:UnbindFromRenderStep(key) end}
	end
end

-- ── Module ───────────────────────────────────────────────────────────────────

SilentAim = vape.Categories.Combat:CreateModule({
	Name = 'SilentAim',
	Function = function(callback)
		kobalt.aimActive = callback and true or false
		if not callback then
			currentTarget, currentPoint = nil, nil
			pcall(setTrigger, false)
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
	Max = 3000,
	Default = 800,
	Suffix = ' studs',
	Tooltip = 'Hard distance cap. With a gun out the cap is also the distance that gun\'s bullet can really reach'
})
FovRadius = SilentAim:CreateSlider({
	Name = 'FOV Radius',
	Min = 10,
	Max = FOV_MAX,
	Default = 200,
	Suffix = ' px',
	Tooltip = 'Radius of the FOV circle. A target is taken when any of its body is inside the circle. At the maximum there is no circle and any direction counts'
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
	Tooltip = 'Auto picks the highest-damage zone for your weapon class that has a clear line. Works against expanded hitboxes: points are kept inside the real part'
})
VisibleOnly = SilentAim:CreateToggle({
	Name = 'Visible Only',
	Tooltip = 'Skip targets behind cover'
})
Wallbang = SilentAim:CreateToggle({
	Name = 'Wallbang',
	Tooltip = 'Fires every shot from a bullet origin under the terrain below you, rising to the target, so cover on the floor is not in the way. Not held to Visible Only. The server sees an origin below your position, so keep Depth small'
})
WallbangDepth = SilentAim:CreateSlider({
	Name = 'Wallbang Depth',
	Min = 0.5,
	Max = 12,
	Default = 3,
	Decimal = 10,
	Suffix = 'studs',
	Darker = true,
	Tooltip = 'How far under the surface you stand on the bullet starts'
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
LeadOffset = SilentAim:CreateSlider({
	Name = 'Lead Offset',
	Min = 0,
	Max = 200,
	Default = 0,
	Suffix = ' ms',
	Tooltip = 'Extra lead on moving targets for network delay. Raise it a little if shots trail just behind runners'
})
AutoFire = SilentAim:CreateToggle({
	Name = 'Auto Fire',
	Function = function(callback)
		if not callback then pcall(setTrigger, false) end
		syncDrawings()
	end,
	Tooltip = 'Fires automatically while a gun is out and the locked target has a clear line'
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
	Tooltip = 'Centres the FOV circle on the cursor instead of the screen centre. No effect while the mouse is locked'
})
StatusText = SilentAim:CreateToggle({
	Name = 'Status Text',
	Default = true,
	Function = syncDrawings,
	Tooltip = 'Shows VISIBLE, WALLBANG (clear from under the floor), NO LINE, or NO DATA (far geometry not streamed yet) under the circle for the locked target'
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
	pendingShot = nil
	pcall(setTrigger, false)
	removeDrawings()
end)

installWeaponHooks()

optionsReady = true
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

local STAT_KEYS = {'recoil', 'aimPunch', 'v0', 'drag', 'sway', 'equipTime', 'adsTime', 'tbs', 'tbsByMode', 'range'}
local savedStats = {}
local flags = {spread = false, recoil = false, drop = false, flinch = false, instant = false, sway = false, equip = false, ads = false, rate = 1, bloom = false, moveSpread = false, speed = 1, headshot = false, headReach = 4, thick = 0, range = false}
local ready = false
local NoMoveSpread
local GunMods, NoSpread, NoRecoil, NoDrop, NoFlinch, NoSway, InstantEquip, InstantADS, InstantBullet, FireRate, NoBloom, Zeroing
local FastBullet, BulletSpeed, HeadshotOverride, HeadReach, ThickBullet, BulletThickness, MaxRange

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
	if flags.range and saved.range and type(stats.v0) == 'number' and stats.v0 > 0 then
		-- fireOne despawns a bullet at min(timeFor(v0, drag, range), 4) s. Drag caps distance at v0/drag
		-- and timeFor returns nil at that cap, so the range is set just under it (or to 4 s of flight
		-- without drag): the bullet then lives the full 4 s the game allows.
		local drag = type(stats.drag) == 'number' and stats.drag or 0
		stats.range = drag < 0.0001 and stats.v0 * 4 or math.min(stats.v0 / drag * 0.999, stats.v0 * 4)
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
	kobalt.headshotReach = flags.headReach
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
		headReach = HeadReach.Value,
		thick = (on and ThickBullet.Enabled) and BulletThickness.Value or 0,
		range = on and MaxRange.Enabled or false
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
	Tooltip = 'A body hit is moved onto the head when the bullet passed within Head Reach of it, at the head point nearest the bullet path. Further than that the body hit is kept rather than risk a rejected claim'
})
HeadReach = GunMods:CreateSlider({
	Name = 'Head Reach',
	Min = 0.5,
	Max = 10,
	Decimal = 10,
	Default = 4,
	Function = applyAll,
	Suffix = ' studs',
	Darker = true,
	Tooltip = 'How far from the bullet path the head may be for Headshot Override to take it. Lower is safer against server checks'
})
ThickBullet = GunMods:CreateToggle({
	Name = 'Thick Bullet',
	Function = applyAll,
	Tooltip = 'Bullets that pass within Thickness of an enemy count as hits. Walls still stop them exactly where the real bullet stops; the claim lands on the best-damage part in reach'
})
BulletThickness = GunMods:CreateSlider({
	Name = 'Thickness',
	Min = 0.2,
	Max = 4,
	Decimal = 10,
	Default = 0.6,
	Function = applyAll,
	Suffix = ' studs',
	Darker = true
})
MaxRange = GunMods:CreateToggle({
	Name = 'Infinite range',
	Function = applyAll,
	Tooltip = 'Bullets fly the full 4 s the game allows instead of despawning at the weapon range. The server applies its own range and damage falloff, so hits past the real range may not count'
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

-- Bullet tracers that follow the real bullet, frame by frame.
--
-- fireOne (WeaponClientService) sends WeaponFire, then calls BallisticsFx.tracer once per pellet (the
-- first two) with the muzzle position, the pellet's direction and the weapon's real v0 and drag. The
-- bullet itself does NOT start at that muzzle: in first person and ADS it starts at the camera, in
-- third person at the character's muzzle (fireOne:1355). The old tracer flew from the viewmodel
-- muzzle, so its arc ran parallel to the real one and ended somewhere the bullet never went.
--
-- Now:
--   * The path is the real bullet's: origin from the WeaponFire payload (SilentAim's remote filter
--     records it as kobalt.tracerHint), direction and v0/drag from this call, positions from
--     Ballistics.position, the same function stepSegment walks. Drop and drag are therefore exact.
--   * It still leaves the gun: the drawn line starts at the muzzle and eases onto the real path over
--     the first few studs (From Muzzle).
--   * It ends where the bullet ended. stepSegment calls BallisticsFx.stopTracer(handle, flyTime) at
--     the exact moment the real bullet stops; that is hooked, so the tracer stops on the same point
--     even when a target walks into or out of the path after the shot. Until the game reports, a walk
--     of the same arc predicts the end.
--   * One RenderStepped loop draws every bullet, so the streak moves at the bullet's real speed (or a
--     chosen fraction of it) without a thread per shot.

ballistics = kobalt.ballistics
local runService = cloneref(game:GetService('RunService'))
local collectionService = game:GetService('CollectionService')

local BulletTracers, TracerColor, Style, TrailLength, RealTime, TravelSpeed, CoreWidth, GlowWidth
local FadeTime, FadeStyle, Gradient, EndColor, HitTint, HitColor, Projectile, ProjectileSize
local ImpactFlash, FromMuzzle, MissTracers, HideGame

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

-- ── Parts ────────────────────────────────────────────────────────────────────
-- Pooled: a burst of fire would otherwise create and destroy hundreds of parts a second.

local pool = {}
local function takePart(shape)
	local p = table.remove(pool)
	if not p then
		p = Instance.new('Part')
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.CastShadow = false
		p.Material = Enum.Material.Neon
	end
	p.Shape = shape or Enum.PartType.Block
	p.Parent = ensureFolder()
	return p
end

local function freePart(p)
	if not p then return end
	if #pool < 300 then
		p.Parent = nil
		pool[#pool + 1] = p
	else
		p:Destroy()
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
	if stats and type(stats.range) == 'number' and ballistics.timeFor then
		local ok, value = pcall(ballistics.timeFor, v0, drag, stats.range)
		if ok and type(value) == 'number' then limit = value end
	end
	return math.min(limit, 4)
end

-- Walks the arc the way stepSegment does (glass and pass-through parts continue the bullet).
-- Returns endT, endPos, hitPart; hitPart is nil when the bullet runs out of range.
local function walkArc(origin, dir, v0, drag, limit)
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

-- What the hit effects read to find where a hit landed.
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

local flights = {}
local byHandle = setmetatable({}, {__mode = 'k'})
local flashes = {}
local segCount = 0
local MAX_FLIGHTS = 64
local MAX_SEGMENTS = 800
-- Flight time per drawn chord. A bullet's sag over 0.02 s is a hundredth of a stud, so the chords are
-- the curve; the frame rate decides how many a frame adds.
local SAMPLE = 0.02
-- From Muzzle: the drawn line joins the real path this many studs out.
local MERGE_STUDS = 25
-- How long after the predicted impact the real bullet gets to report it before the prediction is
-- treated as wrong (the target moved out of the way) and the tracer flies on.
local GRACE = 0.15

local function realAt(f, t)
	return ballistics.position(f.origin, f.dir, f.v0, f.drag, t)
end

local function pointAt(f, t)
	local p = realAt(f, t)
	if f.mergeT > 0 and t < f.mergeT then
		local k = 1 - t / f.mergeT
		p += f.offset * (k * k * (3 - 2 * k))
	end
	return p
end

local function noteImpact(f, pos, part)
	local ent, model = entityOf(part)
	f.hitPart = part
	f.hitEnemy = ent ~= nil and ent.Targetable == true
	kobalt.lastImpact = {position = pos, part = part, entity = ent, model = model, at = os.clock()}
end

local function freeSeg(seg)
	freePart(seg.core)
	freePart(seg.glow)
	segCount -= 1
end

local function placeSeg(seg, from, to)
	local offset = to - from
	seg.len = offset.Magnitude
	local cf = CFrame.lookAt(from + offset / 2, to)
	seg.core.CFrame = cf
	seg.glow.CFrame = cf
end

local function dropOldest()
	for _, f in flights do
		local seg = table.remove(f.segs, 1)
		if seg then
			freeSeg(seg)
			return
		end
	end
end

local function addSeg(f, from, to, t0, t1)
	if (to - from).Magnitude < 0.01 then return end
	if segCount >= MAX_SEGMENTS then dropOldest() end
	local seg = {core = takePart(), glow = takePart(), t0 = t0, t1 = t1, born = os.clock(), len = 0}
	placeSeg(seg, from, to)
	segCount += 1
	f.segs[#f.segs + 1] = seg
	f.lastPos = to
end

local function extend(f, toT)
	local guard = 0
	while f.lastT < toT - 1e-6 and guard < 256 do
		guard += 1
		local step = SAMPLE
		if f.mergeT > 0 and f.lastT < f.mergeT then step = math.min(step, f.mergeT / 4) end
		local t1 = math.min(f.lastT + step, toT)
		addSeg(f, f.lastPos, pointAt(f, t1), f.lastT, t1)
		f.lastT = t1
	end
end

-- Cuts everything drawn past flight time t (the game reported an earlier stop than was drawn).
local function trim(f, t)
	for index = #f.segs, 1, -1 do
		local seg = f.segs[index]
		if seg.t0 >= t then
			freeSeg(seg)
			table.remove(f.segs, index)
		elseif seg.t1 > t then
			placeSeg(seg, pointAt(f, seg.t0), pointAt(f, t))
			seg.t1 = t
		end
	end
	f.lastT = t
	f.lastPos = pointAt(f, t)
end

local function finish(f, now)
	f.doneAt = now
	freePart(f.head)
	f.head = nil
	if ImpactFlash.Enabled and (f.hitPart or f.stopT) then
		local part = takePart(Enum.PartType.Ball)
		part.CFrame = CFrame.new(f.lastPos)
		flashes[#flashes + 1] = {part = part, born = now, hit = f.hitEnemy}
	end
end

local function colourOf(slider, satScale)
	return Color3.fromHSV(slider.Hue or 0.6, (slider.Sat or 1) * (satScale or 1), slider.Value or 1)
end

local manager

local function clearAll()
	for _, f in flights do
		for _, seg in f.segs do freeSeg(seg) end
		freePart(f.head)
	end
	table.clear(flights)
	for _, flash in flashes do freePart(flash.part) end
	table.clear(flashes)
	segCount = 0
end

local function update()
	if not alive() then
		if manager then manager:Disconnect() manager = nil end
		clearAll()
		return
	end
	local now = os.clock()
	local speed = RealTime.Enabled and math.max(TravelSpeed.Value / 100, 0.02) or nil
	local streak = speed ~= nil and Style.Value == 'Streak'
	local trail = TrailLength.Value / 1000
	local fade = FadeTime.Value / 10
	local shrink = FadeStyle.Value ~= 'Fade'
	local fadeOut = FadeStyle.Value ~= 'Shrink'
	local opacity = TracerColor.Opacity or 1
	local coreW, glowW = CoreWidth.Value / 100, GlowWidth.Value / 100

	for fi = #flights, 1, -1 do
		local f = flights[fi]
		if not f.walked then
			f.walked = true
			local ok, t, pos, part = pcall(walkArc, f.origin, f.dir, f.v0, f.drag, f.limit)
			if ok and part then
				f.walkT = t
				if not f.stopT then noteImpact(f, pos, part) end
			end
		end

		local elapsed = now - f.born
		local vt = speed and elapsed * speed or math.huge
		local endT, final
		if f.stopT then
			endT, final = f.stopT, true
		elseif f.walkT and (not speed or elapsed < f.walkT + GRACE) then
			endT, final = f.walkT, not speed
		else
			if f.walkT then
				-- The real bullet flew past the predicted impact without stopping: it was a miss there.
				f.walkT, f.hitPart, f.hitEnemy = nil, nil, false
			end
			endT, final = f.limit, true
		end
		local headT = math.min(vt, endT)
		if headT > f.lastT then extend(f, headT) end
		if not f.doneAt and final and headT >= endT - 1e-6 then finish(f, now) end

		local hit = f.hitPart ~= nil or f.stopT ~= nil
		local full = hit or MissTracers.Enabled
		local strength = full and 1 or 0.5
		local tinted = HitTint.Enabled and f.hitEnemy
		local base = tinted and colourOf(HitColor) or colourOf(TracerColor, full and 1 or 0.4)
		local tail = Gradient.Enabled and not tinted and colourOf(EndColor) or nil
		local life = fade * (full and 1 or 0.6)

		if Projectile.Enabled and not f.doneAt then
			f.head = f.head or takePart(Enum.PartType.Ball)
			local size = math.max(ProjectileSize.Value, 0.05)
			f.head.Size = Vector3.new(size, size, size)
			f.head.CFrame = CFrame.new(f.lastPos)
			f.head.Color = tail and base:Lerp(tail, math.clamp(headT / math.max(endT, 1e-3), 0, 1)) or base
			f.head.Transparency = 1 - opacity
		elseif f.head then
			freePart(f.head)
			f.head = nil
		end

		for si = #f.segs, 1, -1 do
			local seg = f.segs[si]
			local u
			if streak then
				u = (elapsed * speed - seg.t1) / trail
			else
				u = (now - seg.born) / life
			end
			if u >= 1 then
				freeSeg(seg)
				table.remove(f.segs, si)
			else
				u = math.max(u, 0)
				local width = (shrink and (1 - u) or 1) * strength
				local fadeBy = fadeOut and u or 0
				local colour = tail and base:Lerp(tail, math.clamp(seg.t1 / math.max(endT, 1e-3), 0, 1)) or base
				seg.core.Size = Vector3.new(coreW * width, coreW * width, seg.len)
				seg.glow.Size = Vector3.new(glowW * width, glowW * width, seg.len)
				seg.core.Color = colour
				seg.glow.Color = colour
				seg.core.Transparency = 1 - opacity * (1 - fadeBy)
				seg.glow.Transparency = 1 - opacity * 0.45 * (1 - fadeBy)
			end
		end

		if f.doneAt and #f.segs == 0 then
			table.remove(flights, fi)
		end
	end

	for index = #flashes, 1, -1 do
		local flash = flashes[index]
		local u = (now - flash.born) / 0.3
		if u >= 1 then
			freePart(flash.part)
			table.remove(flashes, index)
		else
			local size = 0.2 + (flash.hit and 2 or 1.2) * (1 - (1 - u) ^ 3)
			flash.part.Size = Vector3.new(size, size, size)
			flash.part.Color = flash.hit and HitTint.Enabled and colourOf(HitColor) or colourOf(TracerColor)
			flash.part.Transparency = 1 - opacity * (1 - u)
		end
	end

	if #flights == 0 and #flashes == 0 and manager then
		manager:Disconnect()
		manager = nil
	end
end

local function launch(muzzle, direction, v0, drag, handle)
	if not (ballistics and ballistics.position) then return end
	if typeof(muzzle) ~= 'Vector3' or typeof(direction) ~= 'Vector3' or direction.Magnitude < 0.0001 then return end
	v0 = type(v0) == 'number' and v0 > 1 and v0 or 2222
	drag = type(drag) == 'number' and drag or 0

	-- WeaponFire went out a moment ago in the same fireOne call; its origin is where the bullet starts.
	local hint = kobalt.tracerHint
	local origin = hint and os.clock() - hint.at < 0.1 and hint.origin or muzzle
	local f = {
		origin = origin,
		dir = direction.Unit,
		v0 = v0,
		drag = drag,
		born = os.clock(),
		limit = flightLimit(v0, drag),
		lastT = 0,
		segs = {},
		offset = Vector3.zero,
		mergeT = 0
	}
	local offset = muzzle - origin
	if FromMuzzle.Enabled and offset.Magnitude > 0.05 and offset.Magnitude < 15 then
		f.offset = offset
		f.mergeT = MERGE_STUDS / v0
	end
	f.lastPos = pointAt(f, 0)

	if #flights >= MAX_FLIGHTS then
		local old = table.remove(flights, 1)
		for _, seg in old.segs do freeSeg(seg) end
		freePart(old.head)
	end
	flights[#flights + 1] = f
	if type(handle) == 'table' then
		byHandle[handle] = f
		if HideGame.Enabled then handle.tEnd = 0 end
	end
	if not manager then
		manager = runService.RenderStepped:Connect(function()
			local ok, err = pcall(update)
			if not ok then warn('[KOBALT] tracer error: ' .. tostring(err)) end
		end)
	end
end

-- The game says where its bullet stopped (stepSegment, on any solid hit). Authoritative over the walk.
local function flightStopped(f, t)
	if type(t) ~= 'number' or (f.stopT and f.stopT <= t) then return end
	f.stopT = t
	if f.lastT > t then
		trim(f, t)
	elseif f.doneAt and t > f.lastT then
		extend(f, t)
	end
	if not (f.walkT and math.abs(f.walkT - t) < 0.003) then
		-- Something other than what the walk predicted stopped it: find what.
		local from = realAt(f, math.max(t - 0.05, 0))
		local to = realAt(f, t)
		local offset = to - from
		if offset.Magnitude > 0.001 then
			local params = RaycastParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			params.FilterDescendantsInstances = excludeList()
			local hit = workspace:Raycast(from, offset + offset.Unit * 0.5, params)
			if hit then noteImpact(f, hit.Position, hit.Instance) end
		end
	end
end

-- ── Module ───────────────────────────────────────────────────────────────────

BulletTracers = vape.Categories.Render:CreateModule({
	Name = 'Bullet Tracers',
	Function = function(callback)
		if not callback then clearAll() end
	end,
	ExtraText = function() return Style and Style.Value or nil end,
	Tooltip = 'Draws each bullet along its real arc at its real speed, from your gun to exactly where the game stopped it'
})
TracerColor = BulletTracers:CreateColorSlider({
	Name = 'Tracer Color',
	Function = function() end
})
Style = BulletTracers:CreateDropdown({
	Name = 'Style',
	List = {'Full Path', 'Streak'},
	Function = function() end,
	Tooltip = 'Full Path leaves the whole arc behind the bullet. Streak is a moving tracer round: only the last stretch of flight is lit'
})
TrailLength = BulletTracers:CreateSlider({
	Name = 'Trail Length',
	Min = 10,
	Max = 400,
	Default = 60,
	Suffix = 'ms',
	Darker = true,
	Tooltip = 'Streak: how much flight time stays lit behind the bullet'
})
RealTime = BulletTracers:CreateToggle({
	Name = 'Real Time',
	Default = true,
	Function = function() end,
	Tooltip = 'The tracer travels with the bullet. Off draws the whole arc at once'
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
Projectile = BulletTracers:CreateToggle({
	Name = 'Projectile',
	Default = true,
	Function = function() end,
	Tooltip = 'A glowing round at the bullet position while it flies'
})
ProjectileSize = BulletTracers:CreateSlider({
	Name = 'Projectile Size',
	Min = 0.1,
	Max = 2,
	Default = 0.3,
	Decimal = 10,
	Suffix = ' studs',
	Darker = true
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
	Tooltip = 'Full Path: how long each part of the arc lingers'
})
FadeStyle = BulletTracers:CreateDropdown({
	Name = 'Fade Style',
	List = {'Fade', 'Shrink', 'Fade + Shrink'},
	Function = function() end,
	Tooltip = 'How a segment goes away: turns transparent, thins out, or both'
})
Gradient = BulletTracers:CreateToggle({
	Name = 'Gradient',
	Function = function() end,
	Tooltip = 'Blends from Tracer Color at the muzzle to End Color at the impact'
})
EndColor = BulletTracers:CreateColorSlider({
	Name = 'End Color',
	DefaultHue = 0,
	Darker = true,
	Function = function() end
})
HitTint = BulletTracers:CreateToggle({
	Name = 'Hit Tint',
	Default = true,
	Function = function() end,
	Tooltip = 'Bullets that hit a player use Hit Color'
})
HitColor = BulletTracers:CreateColorSlider({
	Name = 'Hit Color',
	DefaultHue = 0,
	DefaultSat = 0.85,
	Darker = true,
	Function = function() end
})
ImpactFlash = BulletTracers:CreateToggle({
	Name = 'Impact Flash',
	Default = true,
	Function = function() end,
	Tooltip = 'A burst where the bullet stopped; larger on a player hit'
})
FromMuzzle = BulletTracers:CreateToggle({
	Name = 'From Muzzle',
	Default = true,
	Function = function() end,
	Tooltip = 'Start the line at your gun and ease onto the true bullet path. Off starts at the true origin (the camera in first person)'
})
MissTracers = BulletTracers:CreateToggle({
	Name = 'Miss Tracers',
	Function = function() end,
	Tooltip = 'Draw misses at full strength instead of faint'
})
HideGame = BulletTracers:CreateToggle({
	Name = 'Hide Game Tracer',
	Function = function() end,
	Tooltip = 'Ends the game\'s own thin tracer at once so only this one shows'
})

if fx and ballistics then
	-- Stock copies are kept across reinjection, since re-requiring hands back the hooked table.
	local store = shared.__kobaltTracerFx
	if not store then
		store = {original = fx.tracer}
		shared.__kobaltTracerFx = store
	end
	-- Builds before this one did not hook stopTracer, so the live one is still stock the first time.
	store.stop = store.stop or fx.stopTracer

	fx.tracer = function(origin, direction, v0, drag, ...)
		local handle = store.original(origin, direction, v0, drag, ...)
		if alive() and BulletTracers.Enabled then
			local ok, err = pcall(launch, origin, direction, v0, drag, handle)
			if not ok then warn('[KOBALT] tracer error: ' .. tostring(err)) end
		end
		return handle
	end
	if store.stop then
		fx.stopTracer = function(handle, t, ...)
			if alive() and handle ~= nil then
				local f = byHandle[handle]
				if f then pcall(flightStopped, f, t) end
			end
			return store.stop(handle, t, ...)
		end
	end
else
	vape:CreateNotification('Bullet Tracers', 'BallisticsFx unavailable, tracers inactive', 10, 'alert')
end

vape:Clean(function()
	if manager then manager:Disconnect() manager = nil end
	clearAll()
	for _, p in pool do p:Destroy() end
	table.clear(pool)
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
-- ===== Render/MapStream.lua =====
;(function()

--[[
	Map Stream.

	Four different reasons a far wall is not on screen, with four different fixes.

	1. STREAMING. The place has `StreamingEnabled` and the map is 7164 studs across
	   (`MapData.KOBALT.Size`), so the client is only ever sent the chunk it is standing in. A wall
	   that was never sent is not culled -- it does not exist here, which is why it cannot be seen
	   from far away AND why a line of sight measured from here came back clear. `StreamingTargetRadius`
	   is server-owned and a client cannot raise it, so the only lever is to ask:
	   `Player:RequestStreamAroundAsync` makes the server send a region. That is the call
	   `BootCoverScript` preloads the lobby with, and the throttle it shares with SilentAim lives in
	   `base.lua` (`kobalt.streamAt`).

	2. DRAW DISTANCE. The engine draws parts out to a distance set by the graphics quality level, and
	   mesh detail follows the same setting. Low quality is what actually culls a streamed-in wall
	   at range. Max Draw Distance raises both to the top level. That also switches off KOBALT's own
	   FarView ground plane, which GraphicsClientService only draws at quality 7 and below.

	3. HAZE. The Atmosphere the game sets (Density 0.19 to 0.3, Haze up to 0.9) fades a building at
	   a few thousand studs into the sky colour. No Haze zeroes both and re-asserts them, because
	   the game re-applies its lighting presets.

	4. MESH LOD. `MeshPart.RenderFidelity = Precise` keeps a mesh at full detail at any distance.
	   `Model.LevelOfDetail` is deliberately NOT touched: `StreamingMesh` is what draws a stand-in
	   for a far model that is not streamed in, so setting it to Disabled (as an earlier version
	   did) removed far buildings instead of adding them.

	All of these are local render settings: nothing here is replicated or validated.

	Honest ceilings:
	  * Requesting a region is asynchronous and yields for up to the timeout, and the engine streams a
	    region back out once you leave it. There is no client-side way to hold the whole 7 km map, so
	    Preload Distance buys a deeper horizon, not an infinite one.
	  * `Precise` costs frame time in proportion to how much of the map is in view. On a map this size
	    that is the expensive half of this module; it is off by default for that reason.
]]

-- Resolved late: `workspace.Map` does not exist until the map streams in, which is after this file
-- runs. Cached for a second so a per-part pin loop does not re-walk workspace each time.
local folderCache, folderAt = nil, 0
local function map()
	local now = os.clock()
	if folderCache and folderCache.Parent and now - folderAt < 1 then return folderCache end
	folderAt = now
	folderCache = workspace:FindFirstChild('Map')
	return folderCache
end

local MapStream, Preload, PreloadDistance, FullDetail, DrawDistance, NoHaze
local status = ''
local loaded = 0
-- A Default = true toggle runs its Function before the option table exists; nothing may read one
-- until the module is fully built and the last line of this file flips this.
local optionsReady = false

-- ── Region preload ───────────────────────────────────────────────────────────
-- The point to ask for is on the ground at the far end of the view, not in the sky: streaming is
-- centred on the requested position, so asking at the horizon covers the walls the player is about
-- to see rather than the air above them.
local function horizonPoint()
	local camera = workspace.CurrentCamera
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	local origin = (root and root.Position) or (camera and camera.CFrame.Position)
	if not origin then return nil end
	local look = camera and camera.CFrame.LookVector or Vector3.new(0, 0, -1)
	local flat = Vector3.new(look.X, 0, look.Z)
	if flat.Magnitude < 1e-4 then return origin end
	return origin + flat.Unit * PreloadDistance.Value
end

-- Walks out along the view and asks for the nearest region not yet sent, so the near horizon fills
-- before the far one. base.lua skips regions already in its ledger and owns the throttle, so a
-- pass still sends at most one region per second and stands aside while SilentAim is waiting.
local function requestPass()
	local far = horizonPoint()
	if not far then return end
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	local origin = root and root.Position
	if not origin then
		if kobalt.streamAt(far) then loaded += 1 end
		return
	end
	local offset = far - origin
	local steps = math.max(1, math.ceil(offset.Magnitude / 400))
	for index = 1, steps do
		if kobalt.streamAt(origin + offset * (index / steps)) then
			loaded += 1
			return
		end
	end
end

-- ── Draw distance ────────────────────────────────────────────────────────────
-- Both graphics settings are probed, not assumed: which one an executor may write, and which one
-- the engine honours in-game, differs between builds. The user's own values are put back on off.
local renderSaved
local function applyRender(on)
	if on then
		local okR, rendering = pcall(function() return settings().Rendering end)
		local okU, user = pcall(function() return UserSettings():GetService('UserGameSettings') end)
		if not renderSaved then
			renderSaved = {}
			if okR and rendering then
				pcall(function() renderSaved.QualityLevel = rendering.QualityLevel end)
				pcall(function() renderSaved.MeshPartDetailLevel = rendering.MeshPartDetailLevel end)
			end
			if okU and user then
				pcall(function() renderSaved.SavedQualityLevel = user.SavedQualityLevel end)
			end
		end
		if okR and rendering then
			pcall(function()
				if rendering.QualityLevel ~= Enum.QualityLevel.Level21 then rendering.QualityLevel = Enum.QualityLevel.Level21 end
			end)
			pcall(function()
				if rendering.MeshPartDetailLevel ~= Enum.MeshPartDetailLevel.Level04 then rendering.MeshPartDetailLevel = Enum.MeshPartDetailLevel.Level04 end
			end)
		end
		if okU and user then
			pcall(function()
				if user.SavedQualityLevel ~= Enum.SavedQualitySetting.QualityLevel10 then user.SavedQualityLevel = Enum.SavedQualitySetting.QualityLevel10 end
			end)
		end
	elseif renderSaved then
		local saved = renderSaved
		renderSaved = nil
		pcall(function()
			local rendering = settings().Rendering
			if saved.QualityLevel then rendering.QualityLevel = saved.QualityLevel end
			if saved.MeshPartDetailLevel then rendering.MeshPartDetailLevel = saved.MeshPartDetailLevel end
		end)
		pcall(function()
			if saved.SavedQualityLevel then UserSettings():GetService('UserGameSettings').SavedQualityLevel = saved.SavedQualityLevel end
		end)
	end
end

-- ── Haze ─────────────────────────────────────────────────────────────────────
-- Re-asserted every pass because the game rewrites the Atmosphere whenever it applies a lighting
-- preset. A non-zero value seen while on is the game's latest preset, so it becomes what is restored.
local lighting = game:GetService('Lighting')
local hazeSaved = setmetatable({}, {__mode = 'k'})
local function applyHaze(on)
	if on then
		local atmosphere = lighting:FindFirstChildOfClass('Atmosphere')
		if not atmosphere then return end
		local saved = hazeSaved[atmosphere] or {}
		hazeSaved[atmosphere] = saved
		if atmosphere.Density ~= 0 then saved.Density = atmosphere.Density end
		if atmosphere.Haze ~= 0 then saved.Haze = atmosphere.Haze end
		atmosphere.Density, atmosphere.Haze = 0, 0
	else
		for atmosphere, saved in hazeSaved do
			if atmosphere.Parent then
				if saved.Density and atmosphere.Density == 0 then atmosphere.Density = saved.Density end
				if saved.Haze and atmosphere.Haze == 0 then atmosphere.Haze = saved.Haze end
			end
		end
		table.clear(hazeSaved)
	end
end

-- ── Render fidelity ──────────────────────────────────────────────────────────
-- Pinned on the map only. Characters are excluded deliberately: an inflated hitbox part is a
-- client-side edit that SilentAim measures around, and changing how a body renders has no upside.
local originals = setmetatable({}, {__mode = 'k'})

local function pin(inst)
	if originals[inst] then return end
	local saved = {}
	if inst:IsA('MeshPart') then
		local ok, value = pcall(function() return inst.RenderFidelity end)
		if ok and value ~= Enum.RenderFidelity.Precise then
			saved.RenderFidelity = value
			pcall(function() inst.RenderFidelity = Enum.RenderFidelity.Precise end)
		end
	end
	if next(saved) then originals[inst] = saved end
end

local function unpinAll()
	for inst, saved in originals do
		if inst.Parent then
			pcall(function() inst.RenderFidelity = saved.RenderFidelity end)
		end
	end
	table.clear(originals)
end

-- The map streams in while this is on, so anything added after the first pass needs pinning too.
local function pinAll(folder)
	for _, inst in folder:GetDescendants() do
		if inst:IsA('MeshPart') then
			pin(inst)
		end
	end
end

local applyConn
local function sync()
	if applyConn then
		applyConn:Disconnect()
		applyConn = nil
	end
	if not (optionsReady and MapStream.Enabled and FullDetail.Enabled) then
		unpinAll()
		return
	end
	local folder = map()
	if not folder then
		-- Toggled on before the map streamed in. Wait for it rather than silently doing nothing.
		task.spawn(function()
			for _ = 1, 30 do
				task.wait(1)
				if not (optionsReady and MapStream.Enabled and FullDetail.Enabled) then return end
				if map() then sync() return end
			end
		end)
		return
	end
	pinAll(folder)
	applyConn = folder.DescendantAdded:Connect(function(inst)
		if inst:IsA('MeshPart') then pin(inst) end
	end)
end

-- ── Module ───────────────────────────────────────────────────────────────────

MapStream = vape.Categories.Render:CreateModule({
	Name = 'Map Stream',
	Function = function(callback)
		-- Full Detail follows the module: it used to stay pinned with the module off.
		sync()
		if not callback then
			applyRender(false)
			applyHaze(false)
			status = ''
			return
		end
		loaded = 0
		status = workspace.StreamingEnabled and '' or 'NOSTREAM'
		repeat
			if optionsReady then
				applyRender(DrawDistance.Enabled)
				applyHaze(NoHaze.Enabled)
				if Preload.Enabled and workspace.StreamingEnabled then requestPass() end
			end
			task.wait(0.25)
		until not MapStream.Enabled or not alive()
		applyRender(false)
		applyHaze(false)
		status = ''
	end,
	ExtraText = function()
		if status ~= '' then return status end
		if loaded > 0 then return ('%d regions'):format(loaded) end
		return nil
	end,
	Tooltip = 'Draws the far map: asks the server for regions past the streaming radius, maxes draw distance, clears haze. Cannot raise StreamingTargetRadius - that is server-owned'
})
DrawDistance = MapStream:CreateToggle({
	Name = 'Max Draw Distance',
	Default = true,
	Function = function() end,
	Tooltip = 'Top graphics quality and mesh detail while on, so streamed-in walls are drawn at full range. Your own settings come back when off'
})
NoHaze = MapStream:CreateToggle({
	Name = 'No Haze',
	Default = true,
	Function = function() end,
	Tooltip = 'Zeroes atmosphere density and haze so far buildings are not faded into the sky'
})
Preload = MapStream:CreateToggle({
	Name = 'Preload Horizon',
	Default = true,
	Function = function() end,
	Tooltip = 'Requests the region at the end of your view so far walls are actually there to render'
})
PreloadDistance = MapStream:CreateSlider({
	Name = 'Preload Distance',
	Min = 500,
	Max = 4000,
	Default = 1500,
	Suffix = ' studs',
	Tooltip = 'How far ahead to ask for. Each region the server sends covers its own radius around the point asked for'
})
FullDetail = MapStream:CreateToggle({
	Name = 'Full Detail',
	Function = function() sync() end,
	Tooltip = 'Pins Precise render fidelity on map meshes so they keep their full model at any distance. Costs frame time on a map this size'
})
vape:Clean(function()
	if applyConn then
		applyConn:Disconnect()
		applyConn = nil
	end
	unpinAll()
	applyRender(false)
	applyHaze(false)
end)

optionsReady = true
status = ''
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
-- ===== Blatant/HitBoxes.lua =====
;(function()

--[[
	HitBoxes (KOBALT). Replaces the universal module of the same name, so profiles keep their settings.

	Why the universal one misbehaved here:
	  * It grew the part and left it solid and heavy. A Head grown by a few studs gained the mass of a
	    crate and a collision box that snagged doorframes, ceilings and other characters, which is what
	    left players unable to move. Here the grown Head is Massless, CanCollide and CanTouch off,
	    re-asserted every Stepped (before physics) because the Humanoid puts CanCollide back on its Head.
	    CanQuery stays on: the game's bullet walk is a plain raycast (no RespectCanCollide), so the
	    grown box still catches bullets.
	  * It offered RootPart, which catches nothing in KOBALT: Hitbox.passThrough lets every bullet
	    through a HumanoidRootPart. Only the Head is expanded.
	  * It remembered sizes forever and never put back a part whose owner stopped being a target
	    (teammate, dead, filtered out), and SilentAim had to guess the real size by subtraction.

	`kobalt.hitboxOriginal[part]` holds the real size of every part this has grown. SilentAim reads it
	to keep aim points and hit claims inside the box the server actually checks.
]]

local runService = cloneref(game:GetService('RunService'))

local HitBoxes, Targets, Expand
local originals = setmetatable({}, {__mode = 'k'})
kobalt.hitboxOriginal = originals

local function restore(part, saved)
	originals[part] = nil
	if not part.Parent then return end
	pcall(function()
		part.Size = saved.Size
		part.CanCollide = saved.CanCollide
		part.CanTouch = saved.CanTouch
		part.Massless = saved.Massless
	end)
end

local function restoreAll()
	for part, saved in originals do
		restore(part, saved)
	end
	table.clear(originals)
end

local function wanted(entity)
	if not entity.Targetable then return nil end
	if entity.Player and not Targets.Players.Enabled then return nil end
	if entity.NPC and not Targets.NPCs.Enabled then return nil end
	local head = entity.Head
	if not (head and head.Parent and head:IsA('BasePart')) then return nil end
	return head
end

local grownThisFrame = {}
local function step()
	local amount = Expand.Value
	table.clear(grownThisFrame)
	if amount > 0 then
		for _, entity in entitylib.List do
			local head = wanted(entity)
			if not head then continue end
			grownThisFrame[head] = true
			local saved = originals[head]
			if not saved then
				saved = {Size = head.Size, CanCollide = head.CanCollide, CanTouch = head.CanTouch, Massless = head.Massless}
				originals[head] = saved
			elseif saved.written and head.Size ~= saved.written then
				-- The game resized the head itself (a rig swap, a scale change): that is the new real size.
				saved.Size = head.Size
			end
			local size = saved.Size + Vector3.new(amount, amount, amount)
			if head.Size ~= size then head.Size = size end
			saved.written = head.Size
			if head.CanCollide then head.CanCollide = false end
			if head.CanTouch then head.CanTouch = false end
			if not head.Massless then head.Massless = true end
		end
	end
	-- Anything grown last frame that is no longer a target goes back to exactly what it was.
	for part, saved in originals do
		if not grownThisFrame[part] then restore(part, saved) end
	end
end

local conn
HitBoxes = vape.Categories.Blatant:CreateModule({
	Name = 'HitBoxes',
	Function = function(callback)
		if conn then
			conn:Disconnect()
			conn = nil
		end
		if callback then
			conn = runService.Stepped:Connect(function()
				if not alive() then return end
				local ok, err = pcall(step)
				if not ok then warn('[KOBALT] HitBoxes: ' .. tostring(err)) end
			end)
		else
			restoreAll()
		end
	end,
	Tooltip = 'Grows enemy heads so bullets catch them. Collision and mass are switched off on the grown head so nobody gets stuck; hit claims are moved back onto the real head'
})
Targets = HitBoxes:CreateTargets({
	Players = true
})
Expand = HitBoxes:CreateSlider({
	Name = 'Expand amount',
	Min = 0,
	Max = 5,
	Default = 1,
	Decimal = 10,
	Suffix = function(val)
		return val == 1 and 'stud' or 'studs'
	end,
	Tooltip = 'Studs added to each side length of the head'
})

vape:Clean(function()
	if conn then
		conn:Disconnect()
		conn = nil
	end
	restoreAll()
end)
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

-- Instant Loot's 'Loot Filter' mode asks the same question this module's own pickup does.
shared.__kobaltLootShouldTake = function(entry)
	local ok, take = pcall(shouldTake, entry)
	return ok and take or false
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
-- ===== Utility/AnimationHide.lua =====
;(function()

--[[
	Animation Hide (KOBALT). Replaces AnimationPlayer in this game.

	Plays the lay-down animation and sinks the body under the floor, while your own movement runs
	exactly as if you were standing. The root is only ever lowered outside the physics step and
	outside the camera pass:

	  Heartbeat (after physics)   root lowered by `depth`: this is the CFrame that replicates
	  RenderStep First            root put back, so CoreCamera (Camera+1) frames you from the real spot
	  RenderStep Camera+2         root lowered again, so your own third-person view matches what others see
	  Stepped (before physics)    root put back, so the Humanoid walks, jumps and lands normally

	Depth is measured on the real pose every grounded frame: the top of every visible part of the lying
	body down to the floor under you, plus Below Ground. It eases in and out at Sink Speed so the
	replicated position never jumps several studs in one sample of the server's movement guard.

	Phase switches collision off on every character part except the HumanoidRootPart, so the lying limbs
	do not scrape or snag on the floor. The root keeps colliding, so walls still stop you (the Humanoid
	stands on its own floor ray, not on part collision).
]]

local hideRun = cloneref(game:GetService('RunService'))

local ANIM_ID = 'rbxassetid://181526230'
local Priority = Enum.AnimationPriority.Action4
local UP = Vector3.new(0, 1, 0)

local AnimationHide, BelowGround, MaxDepth, SinkSpeed, SinkLocally, PhaseBody
local wanted = false
local hideConns = {}
local hideAnim, hideTrack
local depth, targetDepth = 0, 0
local sunkRoot, sunkPos, sunkBy
local collideSaved = setmetatable({}, {__mode = 'k'})
local floorParams = RaycastParams.new()
floorParams.FilterType = Enum.RaycastFilterType.Exclude
floorParams.RespectCanCollide = true

local function lift()
	local root = sunkRoot
	if not root then return end
	sunkRoot = nil
	-- Only undo our own offset: if something else moved the root since, that position is the real one.
	if root.Parent and (root.Position - sunkPos).Magnitude < 0.05 then
		root.CFrame = root.CFrame + UP * sunkBy
	end
end

local function sink()
	if sunkRoot or depth <= 0.001 then return end
	local root = entitylib.isAlive and entitylib.character.RootPart
	if not (root and root.Parent) then return end
	root.CFrame = root.CFrame - UP * depth
	sunkRoot, sunkPos, sunkBy = root, root.Position, depth
end

local function bodyTop(char, root)
	local top = -math.huge
	for _, part in char:GetDescendants() do
		if part:IsA('BasePart') and part ~= root and part.Transparency < 1 then
			local cf, size = part.CFrame, part.Size
			local half = 0.5 * (math.abs(cf.RightVector.Y) * size.X + math.abs(cf.UpVector.Y) * size.Y + math.abs(cf.LookVector.Y) * size.Z)
			top = math.max(top, cf.Y + half)
		end
	end
	return top
end

local function measure(dt)
	local ent = entitylib.isAlive and entitylib.character
	if not ent then
		depth, targetDepth = 0, 0
		return
	end
	if not wanted then
		targetDepth = 0
	elseif ent.Humanoid.FloorMaterial ~= Enum.Material.Air then
		-- Measured only on the ground: mid-jump the body rises but the floor does not, and the depth
		-- would chase the jump.
		floorParams.FilterDescendantsInstances = {ent.Character}
		local hit = workspace:Raycast(ent.RootPart.Position, Vector3.new(0, -15, 0), floorParams)
		if hit then
			local top = bodyTop(ent.Character, ent.RootPart)
			if top > -math.huge then
				targetDepth = math.clamp(top - hit.Position.Y + BelowGround.Value, 0, MaxDepth.Value)
			end
		end
	end
	local step = SinkSpeed.Value * dt
	depth = depth + math.clamp(targetDepth - depth, -step, step)
end

local function phase(on)
	local ent = entitylib.isAlive and entitylib.character
	if on and ent then
		for _, part in ent.Character:GetDescendants() do
			if part:IsA('BasePart') then
				local want = part == ent.RootPart
				if part.CanCollide ~= want then
					if collideSaved[part] == nil then collideSaved[part] = part.CanCollide end
					part.CanCollide = want
				end
			end
		end
	else
		for part, was in collideSaved do
			if part.Parent then part.CanCollide = was end
		end
		table.clear(collideSaved)
	end
end

local function stopTrack()
	local old = hideTrack
	hideTrack = nil
	if old then old:Stop(0.25) end
end

local function playOn(ent)
	stopTrack()
	if not (wanted and ent and ent.Humanoid) then return end
	local animator = ent.Humanoid:FindFirstChildOfClass('Animator') or ent.Humanoid:WaitForChild('Animator', 5)
	if not (animator and wanted) then return end
	local ok, res = pcall(function()
		return animator:LoadAnimation(hideAnim)
	end)
	if not ok or not res then
		vape:CreateNotification('Animation Hide', 'failed to load animation: ' .. tostring(res), 5, 'warning')
		return
	end
	local track = res
	hideTrack = track
	track.Priority = Priority
	track.Looped = true
	track:Play(0.25)
	-- The game stops tracks on state changes; keep ours playing.
	table.insert(hideConns, track.Stopped:Connect(function()
		if hideTrack == track and wanted then track:Play(0.25) end
	end))
end

local function teardown()
	for _, c in hideConns do c:Disconnect() end
	table.clear(hideConns)
	pcall(hideRun.UnbindFromRenderStep, hideRun, 'KobaltHideLift')
	pcall(hideRun.UnbindFromRenderStep, hideRun, 'KobaltHideSink')
	lift()
	phase(false)
	stopTrack()
	if hideAnim then
		hideAnim:Destroy()
		hideAnim = nil
	end
	depth, targetDepth = 0, 0
end

local function start()
	if #hideConns > 0 then return end
	hideAnim = Instance.new('Animation')
	hideAnim.AnimationId = ANIM_ID
	table.insert(hideConns, hideRun.Stepped:Connect(function()
		lift()
		if alive() and wanted and PhaseBody.Enabled then phase(true) elseif next(collideSaved) then phase(false) end
	end))
	table.insert(hideConns, hideRun.Heartbeat:Connect(function(dt)
		if not alive() then return end
		lift()
		measure(dt)
		if not wanted and depth <= 0.001 then
			-- Eased all the way back up after being switched off.
			teardown()
			return
		end
		sink()
	end))
	hideRun:BindToRenderStep('KobaltHideLift', Enum.RenderPriority.First.Value, lift)
	hideRun:BindToRenderStep('KobaltHideSink', Enum.RenderPriority.Camera.Value + 2, function()
		if wanted and SinkLocally.Enabled then sink() end
	end)
	table.insert(hideConns, entitylib.Events.LocalAdded:Connect(function(ent)
		depth, targetDepth, sunkRoot = 0, 0, nil
		table.clear(collideSaved)
		task.spawn(playOn, ent)
	end))
end

AnimationHide = vape.Categories.Utility:CreateModule({
	Name = 'Animation Hide',
	Function = function(callback)
		wanted = callback
		if callback then
			start()
			if entitylib.isAlive then playOn(entitylib.character) end
		else
			-- Leave the loop running: it eases the body back up, then tears itself down.
			stopTrack()
			phase(false)
		end
	end,
	Tooltip = 'Lays you down and sinks your body under the floor for other players, while you keep walking normally'
})
BelowGround = AnimationHide:CreateSlider({
	Name = 'Below Ground',
	Min = 0,
	Max = 2,
	Default = 0.2,
	Decimal = 100,
	Suffix = 'studs',
	Tooltip = 'How far under the floor the highest point of your body sits'
})
MaxDepth = AnimationHide:CreateSlider({
	Name = 'Max Depth',
	Min = 1,
	Max = 10,
	Default = 5,
	Decimal = 10,
	Suffix = 'studs',
	Tooltip = 'Never lowers your root further than this'
})
SinkSpeed = AnimationHide:CreateSlider({
	Name = 'Sink Speed',
	Min = 1,
	Max = 30,
	Default = 8,
	Suffix = 'studs/s',
	Tooltip = 'How fast you go under and come back up. Slow keeps the replicated position from jumping'
})
SinkLocally = AnimationHide:CreateToggle({
	Name = 'Sink Locally',
	Default = true,
	Tooltip = 'Also show yourself sunk in third person. Your camera and movement follow the real position either way'
})
PhaseBody = AnimationHide:CreateToggle({
	Name = 'Phase',
	Default = true,
	Tooltip = 'Turns collision off on your limbs so the lying body does not catch on the floor. Walls still stop you'
})

vape:Clean(function()
	wanted = false
	teardown()
end)
end)()
-- ===== Utility/InstantLoot.lua =====
;(function()

--[[
	Instant Loot (KOBALT).

	The game picks loot in two ways: you press interact on the item you are looking at, or the server
	auto-picks items near you on a slow tick. Both are what made looting feel like standing still. This
	sends the game's own PickUp for every item in reach (that your chosen filter accepts, by default the game's
	own Pickup settings) as soon as the game lists it (LootClientService
	refreshes that list every 0.1 s, already limited to 8.5 studs and a clear line), so running over loot
	takes it. Nothing new is asserted: each pick is the same InventoryAction PickUp the interact key sends,
	per item at most every 0.4 s, and the server still decides range, space and ownership.

	Take All does the same for an opened box: every item is requested the moment the contents arrive,
	through the game's own takeFromContainer.
]]

local instRun = cloneref(game:GetService('RunService'))
local instLoot, instItems
local instReady = pcall(function()
	local pkg = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay
	instLoot = require(pkg.LootSystem.SystemPackage.LootClientService)
end)
pcall(function()
	instItems = require(cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay.InventorySystem.SystemPackage.ItemConfig)
end)

local InstantLoot, PerTick, TakeAll, NeedSpace, WhichLoot, Announce
local announceBag, announceAt = {}, 0

local function categoryOf(itemId)
	if not instItems then return nil end
	local ok, cat = pcall(instItems.categoryOf, itemId)
	return ok and cat or nil
end

local function instCategory(entry)
	return entry.category or categoryOf(entry.itemId or entry.id)
end

-- Which listed items are worth asking for. 'Game Filter' is the game's own answer: the entry's `auto`
-- flag is LootNeed.evaluate run against your Pickup menu and auto-pickup settings, the same test the
-- server's auto-pickup uses, so this takes exactly what the game would have taken, just sooner.
local function instWants(entry)
	local mode = WhichLoot.Value
	if mode == 'Game Filter' then
		return entry.auto == true
	elseif mode == 'Everything' then
		return true
	elseif mode == 'Ammo' then
		return instCategory(entry) == 'Ammo'
	elseif mode == 'Healing' then
		local cat = instCategory(entry)
		return cat == 'Heal' or cat == 'Boost'
	elseif mode == 'Loot Filter' then
		local rule = shared.__kobaltLootShouldTake
		return rule == nil or rule(entry)
	end
	return true
end
local askedAt, takenAt = {}, {}
local RETRY = 0.4

local function instTick()
	if not (instReady and alive() and entitylib.isAlive) then return end
	local now = os.clock()
	local budget = PerTick.Value

	local nearby = instLoot.getNearby()
	if type(nearby) == 'table' then
		for _, entry in nearby do
			if budget <= 0 then break end
			local uid = entry.uid
			-- canTake is how many the bag can hold; 0 would only be refused, so do not ask.
			if uid and now - (askedAt[uid] or 0) >= RETRY and (not NeedSpace.Enabled or (entry.canTake or 1) > 0) and instWants(entry) then
				askedAt[uid] = now
				budget -= 1
				pcall(instLoot.pickUp, uid)
			end
		end
	end

	if TakeAll.Enabled then
		local box = instLoot.getOpenContainer()
		if type(box) == 'table' and type(box.items) == 'table' then
			for _, item in box.items do
				if budget <= 0 then break end
				if type(item) == 'table' and item.index then
					local key = tostring(box.uid) .. ':' .. tostring(item.index)
					if now - (takenAt[key] or 0) >= RETRY then
						takenAt[key] = now
						budget -= 1
						pcall(instLoot.takeFromContainer, item.index, item.count)
					end
				end
			end
		end
	end

	-- Entries the game dropped from its list are forgotten, so a respawned uid is asked again.
	if next(askedAt) and now - (askedAt.__swept or 0) > 5 then
		askedAt.__swept = now
		for uid, at in askedAt do
			if uid ~= '__swept' and now - at > 5 then askedAt[uid] = nil end
		end
		for key, at in takenAt do
			if now - at > 5 then takenAt[key] = nil end
		end
	end
end

InstantLoot = vape.Categories.Utility:CreateModule({
	Name = 'Instant Loot',
	Function = function(callback)
		if callback then
			if not instReady then
				vape:CreateNotification('Instant Loot', 'Loot system not found', 5, 'warning')
				return
			end
			-- Picked fires when the game sees a requested item's count drop, which is also what plays its
			-- own pickup sound and feed line; this only adds the Vape notification.
			if instLoot.Picked and instLoot.Picked.Connect then
				InstantLoot:Clean(instLoot.Picked:Connect(function(view)
					if not (Announce.Enabled and type(view) == 'table') then return end
					local id = tostring(view.itemId or view.id or '?')
					announceBag[id] = (announceBag[id] or 0) + (tonumber(view.count) or 1)
					if os.clock() - announceAt < 0.6 then return end
					announceAt = os.clock()
					task.delay(0.6, function()
						local parts = {}
						for item, n in announceBag do parts[#parts + 1] = item .. ' x' .. n end
						table.clear(announceBag)
						if #parts > 0 then vape:CreateNotification('Instant Loot', table.concat(parts, ', '), 2) end
					end)
				end))
			end
			InstantLoot:Clean(instRun.Heartbeat:Connect(function()
				local ok, err = pcall(instTick)
				if not ok then warn('[KOBALT] Instant Loot: ' .. tostring(err)) end
			end))
		else
			table.clear(askedAt)
			table.clear(takenAt)
		end
	end,
	Tooltip = 'Picks up loot in reach the moment it is listed, while moving. Same pickup request the interact key sends'
})
WhichLoot = InstantLoot:CreateDropdown({
	Name = 'Items',
	List = {'Game Filter', 'Everything', 'Ammo', 'Healing', 'Loot Filter'},
	Tooltip = "Game Filter takes what your Pickup / Auto-Pickup settings would auto-take. Loot Filter uses that module's rules"
})
Announce = InstantLoot:CreateToggle({
	Name = 'Notify',
	Tooltip = 'A Vape notification listing what was picked up (the game already plays its own sound and feed line)'
})
PerTick = InstantLoot:CreateSlider({
	Name = 'Items Per Tick',
	Min = 1,
	Max = 8,
	Default = 3,
	Tooltip = 'Most requests sent per frame. The server auto-pick takes 3 per tick'
})
NeedSpace = InstantLoot:CreateToggle({
	Name = 'Only If It Fits',
	Default = true,
	Tooltip = 'Skips items your bag has no room for'
})
TakeAll = InstantLoot:CreateToggle({
	Name = 'Take All From Boxes',
	Default = true,
	Tooltip = 'Takes everything from a box the moment it opens'
})
end)()
-- ===== Utility/OpenAura.lua =====
;(function()

--[[
	Open Aura (KOBALT). Opens every door within reach as you approach.

	The game opens a door when you press interact on it: DoorClientService.toggle(door) sends the
	DoorAction remote with the door model. Doors are models tagged "Door" with an `Open` attribute, a
	`Hinge` and a `Leaf`. This calls that same toggle for each closed door within reach, so the server
	sees the request the interact key would send, only without aiming at the door first. A door is
	asked at most every 0.8 s, and never while you are in a state the game itself refuses to operate
	doors in (dead, in a vehicle, carried, deploying, knocked).
]]

local auraTags = cloneref(game:GetService('CollectionService'))
local auraRun = cloneref(game:GetService('RunService'))
local auraDoors
local auraReady = pcall(function()
	auraDoors = require(cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay.DoorSystem.SystemPackage.DoorClientService)
end)

local OpenAura, AuraRange, CloseBehind, SkipLocked
local askedDoor = setmetatable({}, {__mode = 'k'})
local openedByUs = setmetatable({}, {__mode = 'k'})
local AURA_RETRY = 0.8

local function canOperate(char)
	return char:GetAttribute('Knocked') ~= true
		and char:GetAttribute('Deploy') == nil
		and char:GetAttribute('InVehicle') ~= true
		and char:GetAttribute('Carried') ~= true
end

-- Nearest of the leaf and the hinge: a door is reached from either side of its swing.
local function doorDistance(door, from)
	local hinge = door:FindFirstChild('Hinge') or door.PrimaryPart
	local leaf = door:FindFirstChild('Leaf')
	if not (hinge and leaf and hinge:IsA('BasePart') and leaf:IsA('BasePart')) then return nil end
	return math.min((hinge.Position - from).Magnitude, (leaf.Position - from).Magnitude)
end

local function auraTick()
	if not (auraReady and alive() and entitylib.isAlive) then return end
	local ent = entitylib.character
	local char = ent.Character
	if not (char and canOperate(char)) then return end
	local from = ent.RootPart.Position
	local now = os.clock()
	local range = AuraRange.Value

	for _, door in auraTags:GetTagged('Door') do
		if not door:IsA('Model') or not door:IsDescendantOf(workspace) then continue end
		local distance = doorDistance(door, from)
		if not distance then continue end
		local isOpen = door:GetAttribute('Open') == true
		if now - (askedDoor[door] or 0) < AURA_RETRY then continue end

		if not isOpen then
			if distance <= range and not (SkipLocked.Enabled and door:GetAttribute('Locked') == true) then
				askedDoor[door] = now
				openedByUs[door] = true
				pcall(auraDoors.toggle, door)
			end
		elseif CloseBehind.Enabled and openedByUs[door] and distance > range + 3 then
			-- Only doors this opened are closed again, never one somebody else left open.
			askedDoor[door] = now
			openedByUs[door] = nil
			pcall(auraDoors.toggle, door)
		end
	end
end

OpenAura = vape.Categories.Utility:CreateModule({
	Name = 'Open Aura',
	Function = function(callback)
		if callback then
			if not auraReady then
				vape:CreateNotification('Open Aura', 'Door system not found', 5, 'warning')
				return
			end
			OpenAura:Clean(auraRun.Heartbeat:Connect(function()
				local ok, err = pcall(auraTick)
				if not ok then warn('[KOBALT] Open Aura: ' .. tostring(err)) end
			end))
		else
			table.clear(askedDoor)
			table.clear(openedByUs)
		end
	end,
	Tooltip = 'Opens doors near you without aiming at them. Sends the same door request the interact key sends'
})
AuraRange = OpenAura:CreateSlider({
	Name = 'Door Reach',
	Min = 2,
	Max = 12,
	Default = 6,
	Decimal = 10,
	Suffix = 'studs',
	Tooltip = 'The server checks distance itself; far doors may be refused'
})
CloseBehind = OpenAura:CreateToggle({
	Name = 'Close Behind',
	Tooltip = 'Closes the doors this opened once you walk away'
})
SkipLocked = OpenAura:CreateToggle({
	Name = 'Skip Locked',
	Default = true
})
end)()
-- ===== Combat/AutoReload.lua =====
;(function()

--[[
	Auto Reload (KOBALT). Reloads when the magazine runs low, before it is empty.

	The game only auto-reloads at zero (WeaponClientService.autoReload). This calls the game's own
	reload() once the mag is at or under Reload At, so a reload is never the thing that costs you the
	next fight. It sends the same Reload request the R key sends, and only when the game would accept
	one: a gun in hand, reserve ammo left, mag not full, not already reloading, not mid equip.

	Ammo and reload time are the server's: WeaponState carries the real ammo count back and ends the
	reload on the server's clock (WeaponClientService:3746-3758). That is why there is no infinite
	ammo or faster reload here: the client count is a mirror and the reload ends when the server says.
]]

local reloadRun = cloneref(game:GetService('RunService'))
local reloadSvc
local reloadReady = pcall(function()
	reloadSvc = require(cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay.WeaponSystem.SystemPackage.WeaponClientService)
end)

local AutoReload, ReloadAt, IdleFirst
local reloadTried, idleSince = 0, os.clock()

local function reloadTick()
	if not (reloadReady and alive() and entitylib.isAlive) then return end
	local now = os.clock()
	local okState, state = pcall(reloadSvc.getState)
	if not (okState and type(state) == 'table' and state.isGun) then return end
	local mag = state.magSize
	if type(mag) ~= 'number' or mag <= 0 then return end
	if state.reloading or state.equipping then return end
	if (state.reserve or 0) <= 0 or state.ammo >= mag then return end
	if now - reloadTried < 1 then return end

	-- Holding fire keeps the clock at zero: wait for a gap rather than reload mid-burst.
	local okFire, firing = pcall(reloadSvc.isFiring)
	local okWant, wants = pcall(reloadSvc.wantsFire)
	if (okFire and firing) or (okWant and wants) then
		idleSince = now
	end
	if IdleFirst.Enabled and now - idleSince < 0.35 then return end

	if state.ammo <= math.ceil(mag * ReloadAt.Value / 100) then
		reloadTried = now
		pcall(reloadSvc.reload)
	end
end

AutoReload = vape.Categories.Combat:CreateModule({
	Name = 'Auto Reload',
	Function = function(callback)
		if callback then
			if not reloadReady then
				vape:CreateNotification('Auto Reload', 'Weapon system not found', 5, 'warning')
				return
			end
			AutoReload:Clean(reloadRun.Heartbeat:Connect(function()
				local ok, err = pcall(reloadTick)
				if not ok then warn('[KOBALT] Auto Reload: ' .. tostring(err)) end
			end))
		end
	end,
	Tooltip = 'Reloads when the magazine is low instead of waiting until it is empty'
})
ReloadAt = AutoReload:CreateSlider({
	Name = 'Reload At',
	Min = 0,
	Max = 90,
	Default = 25,
	Suffix = '% of mag',
	Tooltip = 'Reloads once the magazine is at or under this share of its size'
})
IdleFirst = AutoReload:CreateToggle({
	Name = 'Wait For A Pause',
	Default = true,
	Tooltip = 'Does not reload while you are still holding fire'
})
end)()
-- ===== Blatant/VehicleSpeed.lua =====
;(function()

--[[
	Vehicle Speed (KOBALT). Raises the top speed and acceleration of the vehicle you are driving.

	Driving is simulated on your client (the physics pass reads `phys.cfg.TopSpeed`, `BoostSpeed` and
	`Accel` every pass), so changing the physics object's config is what moves the car. It runs only
	while you are in the driver seat and puts the stock numbers back the moment you leave, switch it
	off, or switch vehicles.

	The server watches vehicles too (VehicleConfig.AntiCheat: SpeedTolerance 1.45 times the vehicle's
	top speed plus 15 slack, 3 strikes, Teleport 60). The Speed slider therefore stops at 1.35.
]]

local carRun = cloneref(game:GetService('RunService'))
local carService
local carReady = pcall(function()
	carService = require(cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES.Systems.Gameplay.VehicleSystem.SystemPackage.VehicleClientService)
end)

local VehicleSpeed, CarTop, CarAccel
local CAR_KEYS = {'TopSpeed', 'BoostSpeed', 'Accel'}
-- Held in shared: a reinject would otherwise snapshot a config that is still boosted.
local carStock = shared.__kobaltVehicleStock
if not carStock then
	carStock = setmetatable({}, {__mode = 'k'})
	shared.__kobaltVehicleStock = carStock
end
local carTouched = {}

local function carRestore()
	for cfg in carTouched do
		local stock = carStock[cfg]
		if stock then
			for _, key in CAR_KEYS do
				if stock[key] ~= nil then cfg[key] = stock[key] end
			end
		end
	end
	table.clear(carTouched)
end

local function carTick()
	if not (carReady and alive()) then return end
	local driving = false
	local okSeat, vehicle = pcall(carService.getVehicle)
	if okSeat and vehicle and carService.isDriver() then
		local okPhys, phys = pcall(carService.getPhysics, vehicle)
		local cfg = okPhys and phys and phys.cfg
		if type(cfg) == 'table' then
			driving = true
			-- A different vehicle than last frame: the previous one goes back to stock first.
			if next(carTouched) and not carTouched[cfg] then carRestore() end
			local stock = carStock[cfg]
			if not stock then
				stock = {}
				for _, key in CAR_KEYS do stock[key] = cfg[key] end
				carStock[cfg] = stock
			end
			for _, key in CAR_KEYS do
				if type(stock[key]) == 'number' then
					cfg[key] = stock[key] * (key == 'Accel' and CarAccel.Value or CarTop.Value)
				end
			end
			carTouched[cfg] = true
		end
	end
	if not driving and next(carTouched) then carRestore() end
end

VehicleSpeed = vape.Categories.Blatant:CreateModule({
	Name = 'Vehicle Speed',
	Function = function(callback)
		if callback then
			if not carReady then
				vape:CreateNotification('Vehicle Speed', 'Vehicle system not found', 5, 'warning')
				return
			end
			VehicleSpeed:Clean(carRun.Heartbeat:Connect(function()
				local ok, err = pcall(carTick)
				if not ok then warn('[KOBALT] Vehicle Speed: ' .. tostring(err)) end
			end))
		else
			carRestore()
		end
	end,
	Tooltip = 'Faster vehicle while you are driving. Does nothing on foot'
})
CarTop = VehicleSpeed:CreateSlider({
	Name = 'Speed',
	Min = 1,
	Max = 1.35,
	Default = 1.15,
	Decimal = 100,
	Suffix = 'x',
	Tooltip = 'Top speed and turbo speed. The server allows about 1.45x plus slack before it counts strikes'
})
CarAccel = VehicleSpeed:CreateSlider({
	Name = 'Acceleration',
	Min = 1,
	Max = 2.5,
	Default = 1.3,
	Decimal = 100,
	Suffix = 'x'
})

vape:Clean(carRestore)
end)()
-- ===== Blatant/AntiAim.lua =====
;(function()

--[[
	AntiAim (KOBALT). Replaces the universal SpinBot in this game.

	What the server knows about where you look, on foot:

	  Yaw    the HumanoidRootPart's rotation. Your client owns the character, so the root CFrame
	         replicates as-is; there is no separate yaw value (LookUpdate only carries yaw in vehicles).
	  Pitch  LookUpdate:FireServer(pitch), an UnreliableRemoteEvent sent by
	         CharacterClientService.sendLook at most 15/s. The server stores it as the `AimPitch`
	         attribute, and every other client poses your torso, head and arms from that (clamped to
	         +-80). Nothing validates it (RE/kobalt/ANTICHEAT.md 2.1).

	Yaw is faked the way Animation Hide sinks the body: the root is turned only outside the physics
	pass and outside the camera pass, so your own movement, camera and aim never see it.

	  Heartbeat (after physics)   root turned to the fake yaw: this is the CFrame that replicates
	  RenderStep First            root turned back, so the camera frames the real you
	  Stepped (before physics)    root turned back, in case no frame rendered in between

	The turn keeps the root's position, and Animation Hide's lowering keeps the root's rotation, so the two
	compose in either order. Pitch drops the game's own LookUpdate sends and sends the fake one instead;
	the real pitch is sent again on the way out so the server does not keep the fake.

	Off in vehicles (LookUpdate carries the turret yaw there), while deploying or seated, and pitch only
	is off while holding a weapon with MinAimPitch (the Flare Gun: the server holds its shot to your
	pitch).

	Visualizer: a copy of your character with every texture, script and Humanoid stripped, drawn in the
	chosen material. Each frame it copies your real joint poses and adds the fake yaw and the fake pitch,
	so it stands where the server sees you. Hidden in first person, where it would wrap the camera.
]]

local aaRun = cloneref(game:GetService('RunService'))
local aaRelocated = cloneref(game:GetService('ReplicatedStorage')).RELOCATED_MODULES
local aaCamera, aaLookRemote, WeaponConfig
pcall(function()
	aaCamera = require(aaRelocated.Systems.Presentation.CameraSystem.SystemPackage.CameraClientService)
end)
pcall(function()
	WeaponConfig = require(aaRelocated.Systems.Gameplay.WeaponSystem.SystemPackage.WeaponConfig)
end)
-- Net.unreliable waits for the remote; never on the build thread.
task.spawn(function()
	pcall(function()
		aaLookRemote = require(aaRelocated.Utilities.Net).unreliable('LookUpdate')
	end)
end)

local AntiAim, YawMode, YawOffset, JitterRange, SpinSpeed, PitchMode, PitchValue, SwitchRate
local Visualizer, VizMaterial, VizColor, VizTransparency

local PITCH_LIMIT = 80
local SEND_GAP = 1 / 15
-- LookUpdate is unreliable: a dropped packet would leave the server on an old value, so an unchanged
-- pitch is still sent this often.
local RESEND = 0.25

-- Yaw state. `fakedRoot` is set only while the root is turned.
local fakedRoot, fakedLook, fakedUp, realRot
local lastYaw -- degrees added to the real yaw in the last replicated frame, or nil
-- Pitch state.
local pitchFiltering = false
local ownSend = false
local sentPitch, sentAt = nil, 0
local fakePitch -- the pitch the server holds, or nil when it holds the real one
-- Shared switch clock for Jitter and Random.
local tickIndex, flip, randomYaw, randomPitch = -1, false, 0, 0

local function realPitch()
	local p = aaCamera and tonumber(aaCamera.getPitch()) or 0
	return math.clamp(math.floor(p + 0.5), -PITCH_LIMIT, PITCH_LIMIT)
end

local function inFirstPerson()
	return aaCamera ~= nil and aaCamera.isFPP() == true
end

local function blocked(char, hum)
	return char:GetAttribute('InVehicle') == true
		or char:GetAttribute('Deploy') ~= nil
		or char:GetAttribute('Carried') == true
		or hum.Sit
end

local function pitchGated(char)
	local equipped = char:GetAttribute('Equipped')
	local cfg = WeaponConfig and type(equipped) == 'string' and WeaponConfig.Weapons and WeaponConfig.Weapons[equipped]
	return type(cfg) == 'table' and cfg.MinAimPitch ~= nil
end

local function advanceClock(now)
	local index = math.floor(now * SwitchRate.Value)
	if index ~= tickIndex then
		tickIndex = index
		flip = not flip
		randomYaw = math.random(-180, 180)
		randomPitch = math.random(-PITCH_LIMIT, PITCH_LIMIT)
	end
end

local function yawFor(now)
	local mode = YawMode.Value
	local base = YawOffset.Value
	if mode == 'Static' then
		return base
	elseif mode == 'Jitter' then
		return base + (flip and 0.5 or -0.5) * JitterRange.Value
	elseif mode == 'Spin' then
		return base + (now * SpinSpeed.Value) % 360
	elseif mode == 'Random' then
		return base + randomYaw * JitterRange.Value / 180
	end
	return nil
end

local function pitchFor()
	local mode = PitchMode.Value
	if mode == 'Down' then
		return -PITCH_LIMIT
	elseif mode == 'Up' then
		return PITCH_LIMIT
	elseif mode == 'Zero' then
		return 0
	elseif mode == 'Custom' then
		return math.floor(PitchValue.Value + 0.5)
	elseif mode == 'Jitter' then
		return flip and PITCH_LIMIT or -PITCH_LIMIT
	elseif mode == 'Random' then
		return randomPitch
	end
	return nil
end

-- ── Yaw ──────────────────────────────────────────────────────────────────────

local function unturn()
	local root = fakedRoot
	if not root then return end
	fakedRoot = nil
	-- Only undo our own turn: if something else set the rotation since, that one is the real one.
	if root.Parent then
		local cf = root.CFrame
		if (cf.LookVector - fakedLook).Magnitude < 1e-3 and (cf.UpVector - fakedUp).Magnitude < 1e-3 then
			root.CFrame = CFrame.new(cf.Position) * realRot
		end
	end
end

local function turn(root, degrees)
	local cf = root.CFrame
	realRot = cf.Rotation
	-- About world up through the root's own position: position is untouched, so whatever else moved
	-- the root this frame (Animation Hide's sink) stays as it was.
	local fake = CFrame.new(cf.Position) * CFrame.Angles(0, math.rad(degrees), 0) * realRot
	root.CFrame = fake
	fakedRoot, fakedLook, fakedUp = root, fake.LookVector, fake.UpVector
end

-- ── Pitch ────────────────────────────────────────────────────────────────────

local function lookFilter()
	-- Our own sends pass; the game's are replaced by them.
	if ownSend then return true end
	return false
end

local function sendPitch(value)
	local remote = aaLookRemote
	if not remote then return end
	-- Called as a function, not a namecall: the namecall hook forwards allowed sends through
	-- RemoteEvent.FireServer, which is not this remote's class.
	ownSend = true
	pcall(remote.FireServer, remote, value)
	ownSend = false
	sentPitch, sentAt = value, os.clock()
end

local function setFiltering(on)
	if pitchFiltering == on then return end
	pitchFiltering = on
	if aaLookRemote then
		kobalt.remoteFilters[aaLookRemote] = on and lookFilter or nil
	end
	if not on then
		fakePitch = nil
		-- The game only sends when its own pitch moves, and it believes the last one already went out.
		local char = lplr.Character
		if char and char:GetAttribute('InVehicle') ~= true and char:GetAttribute('Deploy') == nil then
			sendPitch(realPitch())
		end
	end
end

local function pitchStep(char)
	local value = AntiAim.Enabled and aaLookRemote and not pitchGated(char) and pitchFor() or nil
	if value == nil then
		setFiltering(false)
		return
	end
	setFiltering(true)
	fakePitch = value
	local now = os.clock()
	if now - sentAt >= SEND_GAP and (value ~= sentPitch or now - sentAt >= RESEND) then
		sendPitch(value)
	end
end

-- ── Visualizer ───────────────────────────────────────────────────────────────

local STRIP = {'LuaSourceContainer', 'Humanoid', 'AnimationController', 'Animator', 'Sound', 'ParticleEmitter', 'Trail', 'Beam', 'Light', 'Decal', 'Clothing', 'ShirtGraphic', 'BodyColors', 'SurfaceAppearance', 'LayerCollector', 'ProximityPrompt', 'Highlight', 'ForceField', 'Fire', 'Smoke', 'Sparkles', 'Constraint', 'WrapLayer', 'WrapTarget', 'ClickDetector'}

local ghost, ghostRoot, ghostFor, ghostPairs
local ghostDirty, ghostBuiltAt = true, 0
local ghostConns = {}

local function dropGhost()
	for _, c in ghostConns do c:Disconnect() end
	table.clear(ghostConns)
	if ghost then ghost:Destroy() end
	ghost, ghostRoot, ghostFor, ghostPairs = nil, nil, nil, nil
end

local function stripped(inst)
	-- Newer accessories hang on a RigidConstraint; without it they fall off the copy.
	if inst:IsA('RigidConstraint') then return false end
	for _, class in STRIP do
		if inst:IsA(class) then return true end
	end
	return false
end

-- A joint's path from the character, with a counter for repeated names, so a real joint and its copy
-- get the same key.
local function jointMap(model)
	local map, seen = {}, {}
	for _, d in model:GetDescendants() do
		if d:IsA('Motor6D') then
			local names, node = {}, d
			while node and node ~= model do
				table.insert(names, 1, node.Name)
				node = node.Parent
			end
			local key = table.concat(names, '/')
			seen[key] = (seen[key] or 0) + 1
			map[key .. '#' .. seen[key]] = d
		end
	end
	return map
end

local function styleGhost()
	if not ghost then return end
	local color = Color3.fromHSV(VizColor.Hue or 0.55, VizColor.Sat or 1, VizColor.Value or 1)
	local material = Enum.Material[VizMaterial.Value] or Enum.Material.ForceField
	for _, d in ghost:GetDescendants() do
		if d:IsA('BasePart') then
			d.Material = material
			d.Color = color
			d.Transparency = d:GetAttribute('__aaHidden') and 1 or VizTransparency.Value
		end
	end
end

local function buildGhost(char)
	dropGhost()
	local root = char:FindFirstChild('HumanoidRootPart')
	if not root then return end
	local archivable = char.Archivable
	char.Archivable = true
	local ok, copy = pcall(char.Clone, char)
	char.Archivable = archivable
	if not (ok and copy) then return end

	for _, d in copy:GetDescendants() do
		if stripped(d) then
			d:Destroy()
		end
	end
	-- Tags would let game systems and other modules pick the copy up as a real character part.
	for _, tag in copy:GetTags() do copy:RemoveTag(tag) end
	for _, d in copy:GetDescendants() do
		for _, tag in d:GetTags() do d:RemoveTag(tag) end
		if d:IsA('BasePart') then
			if d.Transparency >= 1 then d:SetAttribute('__aaHidden', true) end
			d.CanCollide = false
			d.CanTouch = false
			d.CanQuery = false
			d.CastShadow = false
			d.Massless = true
			d.Anchored = false
			if d:IsA('MeshPart') then pcall(function() d.TextureID = '' end) end
		elseif d:IsA('SpecialMesh') then
			d.TextureId = ''
		end
	end
	local copyRoot = copy:FindFirstChild('HumanoidRootPart')
	if not copyRoot then
		copy:Destroy()
		return
	end
	copyRoot.Anchored = true
	copy.Name = 'KobaltAntiAimGhost'

	local real, mirror = jointMap(char), jointMap(copy)
	local pairsList = {}
	for key, joint in real do
		local twin = mirror[key]
		if twin then table.insert(pairsList, {joint, twin, joint.Name}) end
	end

	ghost, ghostRoot, ghostFor, ghostPairs = copy, copyRoot, char, pairsList
	styleGhost()
	ghostDirty, ghostBuiltAt = false, os.clock()
	-- Equipping or dropping a weapon changes the model; rebuild then, not for every sound or effect.
	local function dirty(child)
		if child:IsA('Model') or child:IsA('BasePart') or child:IsA('Accessory') or child:IsA('Tool') then
			ghostDirty = true
		end
	end
	table.insert(ghostConns, char.ChildAdded:Connect(dirty))
	table.insert(ghostConns, char.ChildRemoved:Connect(dirty))
end

-- Turns a joint about `pivot` (in Part0 space) by `degrees` of pitch, the way CharAnim applies it.
local function tilt(joint, transform, pivot, degrees)
	local c0 = joint.C0
	return c0:Inverse() * (CFrame.new(pivot) * CFrame.Angles(math.rad(degrees), 0, 0) * CFrame.new(-pivot)) * c0 * transform
end

local HIP = Vector3.new(0, -1, 0)

local function drawGhost()
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	local hum = char and char:FindFirstChildOfClass('Humanoid')
	local show = AntiAim.Enabled and Visualizer.Enabled and alive() and root and hum and hum.Health > 0 and not inFirstPerson()
	if not show then
		if ghost then ghost.Parent = nil end
		return
	end
	if ghostFor ~= char or not ghost or (ghostDirty and os.clock() - ghostBuiltAt > 0.3) then
		buildGhost(char)
		if not ghost then return end
	end

	-- Joints first, while the copy is out of the world, so it is never drawn half-posed.
	local delta = fakePitch and (fakePitch - realPitch()) or 0
	for _, pair in ghostPairs do
		local joint, twin, name = pair[1], pair[2], pair[3]
		if joint.Parent and twin.Parent then
			twin.C0, twin.C1 = joint.C0, joint.C1
			local transform = joint.Transform
			if delta ~= 0 then
				-- CharAnim splits pitch about 0.3 to the torso and 0.7 to the head and arms.
				if name == 'RootJoint' then
					transform = tilt(twin, transform, HIP, delta * 0.3)
				elseif name == 'Neck' or name == 'Left Shoulder' or name == 'Right Shoulder' then
					transform = tilt(twin, transform, twin.C0.Position, delta * 0.7)
				end
			end
			twin.Transform = transform
		end
	end
	-- At the root's current position (sunk, if Animation Hide sinks you locally) with the yaw the server
	-- got last frame.
	local cf = root.CFrame
	ghostRoot.CFrame = CFrame.new(cf.Position) * CFrame.Angles(0, math.rad(lastYaw or 0), 0) * cf.Rotation
	if ghost.Parent ~= workspace then ghost.Parent = workspace end
end

-- ── Loop ─────────────────────────────────────────────────────────────────────

local function heartbeat()
	unturn()
	lastYaw = nil
	if not alive() then return end
	local char = lplr.Character
	local root = char and char:FindFirstChild('HumanoidRootPart')
	local hum = char and char:FindFirstChildOfClass('Humanoid')
	if not (root and hum and hum.Health > 0) or blocked(char, hum) then
		setFiltering(false)
		return
	end
	advanceClock(os.clock())
	local yaw = yawFor(os.clock())
	if yaw and not root.Anchored then
		turn(root, yaw)
		lastYaw = yaw
	end
	pitchStep(char)
end

local function stop()
	pcall(aaRun.UnbindFromRenderStep, aaRun, 'KobaltAntiAimRestore')
	pcall(aaRun.UnbindFromRenderStep, aaRun, 'KobaltAntiAimGhost')
	unturn()
	lastYaw = nil
	setFiltering(false)
	dropGhost()
end

AntiAim = vape.Categories.Blatant:CreateModule({
	Name = 'AntiAim',
	Function = function(callback)
		if callback then
			AntiAim:Clean(aaRun.Heartbeat:Connect(heartbeat))
			AntiAim:Clean(aaRun.Stepped:Connect(unturn))
			aaRun:BindToRenderStep('KobaltAntiAimRestore', Enum.RenderPriority.First.Value, unturn)
			-- After the camera (Camera+1) and Animation Hide's local sink (Camera+2).
			aaRun:BindToRenderStep('KobaltAntiAimGhost', Enum.RenderPriority.Camera.Value + 3, drawGhost)
		else
			stop()
		end
	end,
	Tooltip = 'Fakes the angles other players and the server see you at (yaw and pitch), while your own camera and aim stay real'
})
YawMode = AntiAim:CreateDropdown({
	Name = 'Yaw',
	List = {'Static', 'Jitter', 'Spin', 'Random', 'Off'},
	Function = function() end,
	Tooltip = 'Static - turned by Yaw Offset\nJitter - flips between Offset +- half of Width\nSpin - turns continuously at Spin Speed\nRandom - a random angle within Width around Offset\nOff - real yaw'
})
YawOffset = AntiAim:CreateSlider({
	Name = 'Yaw Offset',
	Min = -180,
	Max = 180,
	Default = 180,
	Suffix = 'deg',
	Tooltip = 'Added to your real facing. 180 faces backwards'
})
JitterRange = AntiAim:CreateSlider({
	Name = 'Jitter Width',
	Min = 0,
	Max = 180,
	Default = 60,
	Suffix = 'deg',
	Tooltip = 'How far Jitter and Random swing around the offset'
})
SpinSpeed = AntiAim:CreateSlider({
	Name = 'Spin Speed',
	Min = 30,
	Max = 1440,
	Default = 720,
	Suffix = 'deg/s'
})
PitchMode = AntiAim:CreateDropdown({
	Name = 'Pitch',
	List = {'Down', 'Up', 'Zero', 'Custom', 'Jitter', 'Random', 'Off'},
	Function = function() end,
	Tooltip = 'What the server is told you look up or down at. The game limits it to +-80\nJitter flips between straight up and straight down'
})
PitchValue = AntiAim:CreateSlider({
	Name = 'Custom Pitch',
	Min = -PITCH_LIMIT,
	Max = PITCH_LIMIT,
	Default = -PITCH_LIMIT,
	Suffix = 'deg'
})
SwitchRate = AntiAim:CreateSlider({
	Name = 'Switch Rate',
	Min = 1,
	Max = 15,
	Default = 8,
	Suffix = '/s',
	Tooltip = 'How often Jitter flips and Random picks a new angle. The pitch channel carries at most 15/s'
})
Visualizer = AntiAim:CreateToggle({
	Name = 'Visualizer',
	Default = true,
	Function = function(callback)
		if not callback then dropGhost() end
	end,
	Tooltip = 'Draws a copy of you at the angles the server sees, over your real character. Hidden in first person'
})
VizMaterial = AntiAim:CreateDropdown({
	Name = 'Visualizer Material',
	List = {'ForceField', 'Neon', 'Glass', 'SmoothPlastic'},
	Function = function() styleGhost() end
})
VizColor = AntiAim:CreateColorSlider({
	Name = 'Visualizer Color',
	DefaultHue = 0.55,
	Function = function() styleGhost() end
})
VizTransparency = AntiAim:CreateSlider({
	Name = 'Visualizer Transparency',
	Min = 0,
	Max = 0.95,
	Default = 0.2,
	Decimal = 100,
	Function = function() styleGhost() end
})

vape:Clean(stop)
end)()
-- ===== Utility/NameHide.lua =====
;(function()

--[[
	NameHide (KOBALT). Shows a fake name in place of your username and display name in every text on
	your screen: the kill feed (HudClientService/Feed, which writes names upper-cased into rich text),
	the squad list (HudClientService/Team), lobby screens, the Roblox player list, chat and escape
	menu (CoreGui), and Vape's own GUI.

	Every TextLabel and TextButton under those roots is watched: whenever its Text is written, your
	names are swapped out before the frame is drawn. A name only matches as a whole word and in any
	letter case, and an all-caps match gets an all-caps fake, so the feed keeps its style. Text boxes are
	left alone: those hold what you type.

	Your own screen only. Other players' clients draw your real name from their own copy of Players.
]]

local hidePlayers = cloneref(game:GetService('Players'))
local hideMe = hidePlayers.LocalPlayer

local NameHide, FakeName
local hideRoots = {}
local hideRootConns = {}
-- obj -> Text-changed connection, for every text object being watched.
local hideWatched = setmetatable({}, {__mode = 'k'})
-- obj -> {orig = the game's text, set = what we wrote}, so turning off can put the game's text back.
local hideSwapped = setmetatable({}, {__mode = 'k'})
local hidePatterns = {}

local function fakeName()
	local v = FakeName and FakeName.Value or ''
	return v ~= '' and v or 'Cunzaki'
end

-- A Lua pattern matching `name` in any letter case, as a whole word.
local function caseless(name)
	local out = {}
	for i = 1, #name do
		local c = name:sub(i, i)
		if c:match('%a') then
			out[#out + 1] = '[' .. c:lower() .. c:upper() .. ']'
		elseif c:match('[%w_]') then
			out[#out + 1] = c
		else
			out[#out + 1] = '%' .. c
		end
	end
	return '%f[%w_]' .. table.concat(out) .. '%f[^%w_]'
end

local function buildPatterns()
	table.clear(hidePatterns)
	local names = {}
	for _, n in {hideMe.Name, hideMe.DisplayName} do
		if type(n) == 'string' and n ~= '' and n:lower() ~= fakeName():lower() and not table.find(names, n) then
			table.insert(names, n)
		end
	end
	-- Longer first, so a display name that contains the username is not half-replaced.
	table.sort(names, function(a, b) return #a > #b end)
	for _, n in names do
		table.insert(hidePatterns, caseless(n))
	end
end

local function swapText(text)
	if type(text) ~= 'string' or text == '' then return text end
	local fake = fakeName()
	for _, pat in hidePatterns do
		text = text:gsub(pat, function(m)
			if m:upper() == m and m:lower() ~= m then return fake:upper() end
			return fake
		end)
	end
	return text
end

local function fixText(obj)
	local text = obj.Text
	local new = swapText(text)
	if new ~= text then
		hideSwapped[obj] = {orig = text, set = new}
		pcall(function() obj.Text = new end)
	end
end

local function watchText(obj)
	local class = obj.ClassName
	if class ~= 'TextLabel' and class ~= 'TextButton' then return end
	if hideWatched[obj] then return end
	local ok, conn = pcall(function()
		return obj:GetPropertyChangedSignal('Text'):Connect(function()
			if NameHide.Enabled then fixText(obj) end
		end)
	end)
	if not ok then return end
	hideWatched[obj] = conn
	fixText(obj)
end

local function gatherRoots()
	table.clear(hideRoots)
	local function add(root)
		if root and not table.find(hideRoots, root) then table.insert(hideRoots, root) end
	end
	add(hideMe:FindFirstChildOfClass('PlayerGui'))
	pcall(function() add(cloneref(game:GetService('CoreGui'))) end)
	-- Vape's own GUI lives here on executors that hide it from CoreGui.
	if gethui then pcall(function() add(gethui()) end) end
	-- Billboards and lobby boards built in the world.
	add(workspace)
end

local function hideStop()
	for _, c in hideRootConns do c:Disconnect() end
	table.clear(hideRootConns)
	for obj, conn in hideWatched do
		conn:Disconnect()
		hideWatched[obj] = nil
	end
	for obj, rec in hideSwapped do
		-- Only text still showing our swap: anything newer was written by the game since.
		if obj.Parent and obj.Text == rec.set then
			pcall(function() obj.Text = rec.orig end)
		end
		hideSwapped[obj] = nil
	end
end

local function hideStart()
	buildPatterns()
	gatherRoots()
	for _, root in hideRoots do
		table.insert(hideRootConns, root.DescendantAdded:Connect(function(obj)
			if NameHide.Enabled then watchText(obj) end
		end))
	end
	for _, root in hideRoots do
		local ok, list = pcall(root.GetDescendants, root)
		if ok then
			for _, obj in list do
				if not NameHide.Enabled then return end
				watchText(obj)
			end
		end
	end
end

NameHide = vape.Categories.Utility:CreateModule({
	Name = 'NameHide',
	Function = function(callback)
		if callback then
			hideStart()
		else
			hideStop()
		end
	end,
	Tooltip = 'Replaces your username and display name with a fake name everywhere on your screen: kill feed, squad list, player list, chat. Other players still see your real name'
})
FakeName = NameHide:CreateTextBox({
	Name = 'Fake Name',
	Default = 'Cunzaki',
	Function = function()
		if not NameHide.Enabled then return end
		buildPatterns()
		-- Put the game's text back and swap again with the new name. Snapshot first: the swap writes
		-- new entries, which a table must not get while it is being walked.
		local redo = {}
		for obj, rec in hideSwapped do
			if obj.Parent and obj.Text == rec.set then
				redo[obj] = rec.orig
			end
		end
		for obj, orig in redo do
			hideSwapped[obj] = nil
			pcall(function() obj.Text = orig end)
			fixText(obj)
		end
	end
})

vape:Clean(hideStop)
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
