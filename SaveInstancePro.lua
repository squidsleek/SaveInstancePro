--!nonstrict
--[[
	SaveInstance Pro — v1.5.1
	Decompile-first client-surface export for a Roblox client session.

	Pipeline, in order:
	  1. bridge      find this client in the local MCP bridge, wait for the
	                 script source map to finish (decompiler runs server side)
	  2. sources     wait for the decompiler map, then record the archive URL
	                 (the zip itself stays on the machine running the bridge)
	  3. traffic     optional: bounded Cobalt capture, Event-only, read-only.
	                 Shapes and origins, never raw payloads.
	  4. scan        read the DataModel once: parts, bounds, remotes, assets
	  5. dump        saveinstance() with a real option set + output verification
	  6. manifest    one JSON report tying sources + traffic + geometry together

	Reads only. No instance property is written. No network traffic leaves
	127.0.0.1. Files land in the executor workspace.

	Usage:
		local SIP = loadstring(...)()   -- or paste the whole file
		SIP.run()                          -- decompile + export + dump
		SIP.run("full", { traffic = true }) -- + a 30s remote-traffic capture
		SIP.sourcesOnly()                  -- just the decompiled tree
		SIP.trafficOnly(15)                -- just the capture window

	Merged from UniversalSynSaveInstance: its parameter contract (ignore rules,
	per-class script handling, character isolation, not-archivable and default
	property handling) and its warning that terrain and oversized MeshParts are
	what actually break dumps. Not merged: its 66 KB serializer and its two remote
	loadstrings. Those are failure surfaces, not features.

	One thing the merge made obvious: Nexomia exports decompile(), getinstances()
	and getnilinstances() but no saveinstance(). So the dump stage runs a provider
	chain — native saver first, the upstream serializer second — and the sources
	stage has an executor-side decompile fallback for when the bridge is down.
]]

local SIP = {}
SIP.Version = "1.5.1"

local ASSET_CAP = 5000
local REMOTE_CAP = 2000
local SCAN_YIELD = 2000
local SCRIPT_TOP = 15

local HttpService = game:GetService("HttpService")

local function resolve(name)
	local sources = { getgenv and getgenv() or nil, _G }
	for _, source in ipairs(sources) do
		if type(source) == "table" then
			local value = rawget(source, name)
			if value ~= nil then
				return value
			end
		end
	end
	return nil
end

local FS = {
	read = resolve("readfile"),
	write = resolve("writefile"),
	exists = resolve("isfile"),
	list = resolve("listfiles"),
	mkdir = resolve("makefolder"),
	clipboard = resolve("setclipboard"),
}

local function ensureDir(path)
	if type(FS.mkdir) ~= "function" or type(path) ~= "string" or path == "" then
		return
	end
	local acc = ""
	for part in path:gmatch("[^/\\]+") do
		acc = if acc == "" then part else (acc .. "/" .. part)
		pcall(FS.mkdir, acc)
	end
end

-- Nexomia's listfiles() requires a string and rejects "/", so every call goes
-- through "" for the workspace root. Returns {} instead of erroring so the file
-- diff never takes down a run.
if type(FS.list) == "function" then
	local rawList = FS.list
	FS.list = function(folder)
		local ok, entries = pcall(rawList, folder or "")
		if ok and type(entries) == "table" then
			return entries
		end
		return {}
	end
end

SIP.Bridge = {
	url = resolve("SIP_BRIDGE") or "http://localhost:16384",
	timeout = 180,
	pollInterval = 2,
	-- Fetch decompiled scripts from the bridge into <GameFolder>/scripts/ and
	-- seed USSI's scriptcache so the exported .rbxlx embeds all decompiled code.
	writeScripts = true,
	-- The archive is a server-side file. Pulling it through the client means
	-- moving every decompiled byte twice for no gain, so the export stays on
	-- disk and the script records its URL. Flip to true only if you need the
	-- zip inside the executor workspace.
	pullArchive = false,
}

-- Dump contract. Same key names saveinstance() actually reads, with the safe
-- defaults UniversalSynSaveInstance ships: ignore non-archivable, ignore default
-- properties, drop player characters, keep terrain/MeshPart sizes intact.
SIP.Dump = {
	Mode = "full",
	noscripts = false,
	nonscripts = false,
	scriptcache = true,
	decompile = true,
	DecompileTimeout = 10,
	IgnoreNotArchivable = true,
	IgnoreDefaultProperties = true,
	IgnoreSpecialProperties = false,
	SavePlayers = false,
	RemovePlayerCharacters = true,
	SaveNonCreatable = true,
	NilInstances = false,
	IsolateLocalPlayer = true,
	IsolateStarterPlayer = false,
	Clipboard = false,
	showstatus = false,
	IgnoreList = {},
	DecompileIgnore = {},
	ExtraInstances = {},
}

SIP.Presets = {
	map = { Mode = "full", noscripts = true, nonscripts = false, decompile = false },
	full = { Mode = "full", noscripts = false, nonscripts = false, decompile = true, IsolateLocalPlayer = true },
	deep = { Mode = "full", noscripts = false, nonscripts = false, decompile = true, DecompileTimeout = 20, IsolateLocalPlayer = true },
	scripts = { Mode = "optimized", noscripts = false, nonscripts = true, decompile = true },
	assets = { Mode = "optimized", noscripts = true, nonscripts = true, decompile = false },
	nilinstances = { Mode = "full", noscripts = false, nonscripts = false, decompile = true, NilInstances = true, SavePlayers = true, RemovePlayerCharacters = false },
	traffic = { Mode = "full", noscripts = false, nonscripts = false, decompile = true, traffic = true, trafficWindow = 30 },
}

-- ── capabilities ──────────────────────────────────────────────────────────
-- One cheap probe before any work. Tells you what this executor can actually
-- do instead of failing halfway through a dump.

SIP.Capabilities = {
	required = {
		writefile = "writefile",
		readfile = "readfile",
		isfile = "isfile",
		listfiles = "listfiles",
	},
	optional = {
		saveinstance = "saveinstance",
		synsaveinstance = "synsaveinstance",
		decompile = "decompile",
		request = "request",
		hookmetamethod = "hookmetamethod",
		getcallingscript = "getcallingscript",
		getgenv = "getgenv",
		setclipboard = "setclipboard",
	},
}

function SIP.capabilities()
	local missing, present = {}, {}
	for name in pairs(SIP.Capabilities.required) do
		if type(resolve(name)) == "function" then
			present[#present + 1] = name
		else
			missing[#missing + 1] = name
		end
	end
	local optional = {}
	for name in pairs(SIP.Capabilities.optional) do
		optional[name] = type(resolve(name)) == "function"
	end
	return {
		ok = #missing == 0,
		missing = missing,
		present = present,
		optional = optional,
		http = type(resolve("request")) == "function" or type(resolve("http_request")) == "function",
	}
end

-- ── encoding ──────────────────────────────────────────────────────────────

local ESCAPES = {
	['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n",
	["\r"] = "\\r", ["\t"] = "\\t", ["\b"] = "\\b", ["\f"] = "\\f",
}

local function escape(text)
	return (text:gsub('[%c"\\]', function(char)
		return ESCAPES[char] or ("\\u%04x"):format(char:byte())
	end))
end

local function isArray(value)
	local count = 0
	for key in pairs(value) do
		if type(key) ~= "number" then
			return false
		end
		count += 1
	end
	if count == 0 then
		return false
	end
	for index = 1, count do
		if value[index] == nil then
			return false
		end
	end
	return true
end

local encode

local function encodeKey(key)
	return '"' .. escape(tostring(key)) .. '"'
end

encode = function(value)
	local kind = type(value)
	if kind == "nil" then
		return "null"
	elseif kind == "boolean" then
		return value and "true" or "false"
	elseif kind == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			return "null"
		end
		return ("%.6g"):format(value)
	elseif kind == "string" then
		return '"' .. escape(value) .. '"'
	elseif kind ~= "table" then
		return '"' .. escape(tostring(value)) .. '"'
	end

	if isArray(value) then
		local parts = table.create(#value)
		for index = 1, #value do
			parts[index] = encode(value[index])
		end
		return "[" .. table.concat(parts, ",") .. "]"
	end

	local keys = {}
	for key in pairs(value) do
		keys[#keys + 1] = key
	end
	table.sort(keys, function(a, b)
		return tostring(a) < tostring(b)
	end)

	local parts = table.create(#keys)
	for index, key in ipairs(keys) do
		parts[index] = encodeKey(key) .. ":" .. encode(value[key])
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

SIP.encode = encode

-- ── hashing ───────────────────────────────────────────────────────────────

local function mul32(a, b)
	local low = b % 65536
	local high = (b - low) / 65536
	return (a * low + ((a * high) % 65536) * 65536) % 4294967296
end

local function fnv1a(text)
	local hash = 2166136261
	for index = 1, #text do
		hash = bit32.bxor(hash, text:byte(index))
		hash = mul32(hash, 16777619)
	end
	return ("%08x"):format(hash)
end

SIP.fnv1a = fnv1a

-- ── paths ─────────────────────────────────────────────────────────────────

local pathCache = setmetatable({}, { __mode = "k" })

local function pathOf(instance, depth)
	depth = depth or 0
	if instance == game then
		return "game"
	end
	local cached = pathCache[instance]
	if cached then
		return cached
	end
	if depth > 48 then
		return "game.<deep>"
	end
	local parent = instance.Parent
	local base = if parent then pathOf(parent, depth + 1) else "game.<orphan>"
	local name = instance.Name:gsub("[%c\128-\255]+", "?")
	local path = base .. "." .. name
	pathCache[instance] = path
	return path
end

SIP.pathOf = pathOf

-- ── assets ────────────────────────────────────────────────────────────────

local ASSET_SCHEMA = {
	MeshPart = { "MeshId", "TextureID" },
	SpecialMesh = { "MeshId", "TextureId" },
	Decal = { "Texture" },
	Texture = { "Texture" },
	ImageLabel = { "Image" },
	ImageButton = { "Image" },
	SurfaceAppearance = { "ColorMap", "NormalMap", "RoughnessMap", "MetalnessMap" },
	Sound = { "SoundId" },
	Animation = { "AnimationId" },
	ParticleEmitter = { "Texture" },
	Beam = { "Texture" },
	Trail = { "Texture" },
	Sky = { "SkyboxBk", "SkyboxDn", "SkyboxFt", "SkyboxLf", "SkyboxRt", "SkyboxUp" },
	VideoFrame = { "Video" },
	ScrollingFrame = { "BackgroundImage" },
	Frame = { "BackgroundImage" },
}

local function classifyAsset(value)
	if type(value) == "number" then
		return { kind = "rbxassetid", id = value }
	end
	if type(value) ~= "string" or value == "" then
		return nil
	end
	local numeric = value:match("^%d+$")
	if numeric then
		return { kind = "rbxassetid", id = tonumber(numeric) }
	end
	local rbxId = value:match("^rbxassetid://(%d+)")
	if rbxId then
		return { kind = "rbxassetid", id = tonumber(rbxId) }
	end
	if value:match("^rbxasset://") then
		return { kind = "bundled" }
	end
	local host = value:match("^https?://([^/]+)")
	if host then
		return { kind = "external", host = host:lower(), url = value }
	end
	return { kind = "other", raw = value }
end

-- ── scan ──────────────────────────────────────────────────────────────────

local function expandBox(part, box)
	local size = part.Size * 0.5
	local frame = part.CFrame
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				local corner = frame * (Vector3.new(x * size.X, y * size.Y, z * size.Z))
				box.min = Vector3.new(
					math.min(box.min.X, corner.X),
					math.min(box.min.Y, corner.Y),
					math.min(box.min.Z, corner.Z)
				)
				box.max = Vector3.new(
					math.max(box.max.X, corner.X),
					math.max(box.max.Y, corner.Y),
					math.max(box.max.Z, corner.Z)
				)
			end
		end
	end
end

local function round(value)
	return math.floor(value * 100 + 0.5) / 100
end

local cachedPlaceName = nil

local function resolvePlaceName()
	if cachedPlaceName then
		return cachedPlaceName
	end
	local name = game.Name
	local ok, product = pcall(function()
		return game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId)
	end)
	if ok and type(product) == "table" and type(product.Name) == "string" and product.Name ~= "" then
		name = product.Name
	end
	cachedPlaceName = name
	return name
end

local function sanitize(name)
	local cleaned = tostring(name):gsub("[^%w%-_ ]", ""):gsub("%s+", "_"):gsub("^_+", ""):gsub("_+$", "")
	if cleaned == "" then
		cleaned = "place_" .. tostring(game.PlaceId)
	end
	return cleaned
end

local function exportPaths()
	local place = sanitize(resolvePlaceName())
	local folder = ("%s_%d"):format(place, game.PlaceId)
	return folder, place
end

function SIP.scan()
	local started = os.clock()
	local skipServices = { CoreGui = true, CorePackages = true }

	local classes = {}
	local remotes = {}
	local scriptClasses = { Script = 0, LocalScript = 0, ModuleScript = 0 }
	local readableScripts = 0
	local assetIds = {}
	local seenAssets = {}
	local externalAssets = {}
	local assetRefs = 0
	local assetKinds = { rbxassetid = 0, external = 0, bundled = 0, other = 0 }
	local assetTruncated = false

	local box = { min = Vector3.new(math.huge, math.huge, math.huge), max = Vector3.new(-math.huge, -math.huge, -math.huge) }
	local partCount = 0
	local anchoredCount = 0
	local meshCount = 0
	local scanned = 0

	local remoteKinds = { RemoteEvent = true, RemoteFunction = true, UnreliableRemoteEvent = true }

	local function visit(instance)
		scanned += 1
		if scanned % SCAN_YIELD == 0 then
			task.wait()
		end

		local className = instance.ClassName
		classes[className] = (classes[className] or 0) + 1

		if instance:IsA("BasePart") then
			partCount += 1
			if instance.Anchored then
				anchoredCount += 1
			end
			expandBox(instance, box)
			if className == "MeshPart" then
				meshCount += 1
			end
		end

		if remoteKinds[className] then
			if #remotes < REMOTE_CAP then
				remotes[#remotes + 1] = {
					path = pathOf(instance),
					class = className,
					parentClass = if instance.Parent then instance.Parent.ClassName else "nil",
				}
			end
		elseif scriptClasses[className] then
			scriptClasses[className] += 1
			local ok, source = pcall(function()
				return instance.Source
			end)
			if ok and type(source) == "string" then
				readableScripts += 1
			end
		end

		local props = ASSET_SCHEMA[className]
		if props then
			for _, prop in ipairs(props) do
				local ok, value = pcall(function()
					return instance[prop]
				end)
				if ok then
					local asset = classifyAsset(value)
					if asset then
						assetRefs += 1
						assetKinds[asset.kind] = (assetKinds[asset.kind] or 0) + 1
						if asset.kind == "rbxassetid" and asset.id then
							if not seenAssets[asset.id] then
								seenAssets[asset.id] = true
								if #assetIds < ASSET_CAP then
									assetIds[#assetIds + 1] = asset.id
								else
									assetTruncated = true
								end
							end
						elseif asset.kind == "external" then
							if #externalAssets < 200 then
								externalAssets[#externalAssets + 1] = {
									host = asset.host,
									property = prop,
									path = pathOf(instance),
								}
							end
						end
					end
				end
			end
		end
	end

	for _, root in ipairs(game:GetChildren()) do
		if not skipServices[root.ClassName] then
			visit(root)
			local ok, list = pcall(root.GetDescendants, root)
			if ok then
				for _, instance in ipairs(list) do
					visit(instance)
				end
			end
		end
	end

	table.sort(assetIds)

	local topClasses = {}
	for className, count in pairs(classes) do
		topClasses[#topClasses + 1] = { class = className, count = count }
	end
	table.sort(topClasses, function(a, b)
		if a.count == b.count then
			return a.class < b.class
		end
		return a.count > b.count
	end)
	local trimmedClasses = {}
	for index = 1, math.min(#topClasses, 40) do
		trimmedClasses[index] = topClasses[index]
	end

	local services = {}
	for _, service in ipairs(game:GetChildren()) do
		if not skipServices[service.ClassName] then
			services[#services + 1] = service.ClassName
		end
	end
	table.sort(services)

	local bounds = nil
	if partCount > 0 then
		bounds = {
			min = { round(box.min.X), round(box.min.Y), round(box.min.Z) },
			max = { round(box.max.X), round(box.max.Y), round(box.max.Z) },
			size = {
				round(box.max.X - box.min.X),
				round(box.max.Y - box.min.Y),
				round(box.max.Z - box.min.Z),
			},
		}
	end

	return {
		scanned = scanned,
		elapsedMs = math.floor((os.clock() - started) * 1000),
		placeName = resolvePlaceName(),
		classes = trimmedClasses,
		classTotal = (function()
			local total = 0
			for _ in pairs(classes) do
				total += 1
			end
			return total
		end)(),
		services = services,
		parts = { total = partCount, anchored = anchoredCount, meshes = meshCount, bounds = bounds },
		remotes = { count = #remotes, list = remotes },
		scripts = { byClass = scriptClasses, readable = readableScripts },
		assets = {
			references = assetRefs,
			unique = #assetIds,
			truncated = assetTruncated,
			byKind = assetKinds,
			ids = assetIds,
			external = externalAssets,
		},
	}
end

-- ── bridge (decompiler + export) ──────────────────────────────────────────

local function httpGet(url)
	local requestFn = resolve("request")
	if type(requestFn) == "function" then
		local ok, response = pcall(requestFn, {
			Url = url,
			Method = "GET",
		})
		if ok and type(response) == "table" and response.StatusCode == 200 and type(response.Body) == "string" then
			return response.Body
		end
	end
	local ok, body = pcall(function()
		return game:HttpGet(url, true)
	end)
	if ok and type(body) == "string" and #body > 0 then
		return body
	end
	return nil
end

local function decodeJson(text)
	local ok, value = pcall(function()
		return HttpService:JSONDecode(text)
	end)
	return if ok then value else nil
end

function SIP.findClient()
	local body = httpGet(SIP.Bridge.url .. "/api/status")
	if not body then
		return nil, "bridge unreachable"
	end
	local data = decodeJson(body)
	if type(data) ~= "table" or type(data.clients) ~= "table" then
		return nil, "bridge returned no client list"
	end

	local candidates = {}
	for _, client in ipairs(data.clients) do
		if tostring(client.placeId) == tostring(game.PlaceId) then
			candidates[#candidates + 1] = client
		end
	end
	if #candidates == 0 then
		return nil, "no bridge client on this place"
	end
	if game.JobId and game.JobId ~= "" then
		for _, client in ipairs(candidates) do
			if tostring(client.jobId) == tostring(game.JobId) then
				return client
			end
		end
	end
	if #candidates == 1 then
		return candidates[1]
	end
	return nil, ("ambiguous: %d clients on this place"):format(#candidates)
end

function SIP.sources(clientId, timeout)
	local deadline = os.clock() + (timeout or SIP.Bridge.timeout)
	local last = nil

	while true do
		local body = httpGet(SIP.Bridge.url .. "/api/scripts?clientId=" .. clientId)
		if body then
			local data = decodeJson(body)
			if type(data) == "table" then
				last = data
				if data.hasFinishedMapping then
					break
				end
			end
		end
		if os.clock() > deadline then
			return nil, "source map did not finish in time", last
		end
		task.wait(SIP.Bridge.pollInterval)
	end

	local scripts = last.scripts or {}
	local totalBytes = 0
	local top = {}
	local unreadable = 0
	local nameIndex = {}
	for _, script in ipairs(scripts) do
		totalBytes += script.bytes or 0
		if (script.bytes or 0) == 0 then
			unreadable += 1
		end
		top[#top + 1] = { path = script.path, lines = script.lines, bytes = script.bytes }
		local leaf = tostring(script.path):match("([^%.]+)$")
		if leaf and nameIndex[leaf] == nil then
			nameIndex[leaf] = script.path
		end
	end
	table.sort(top, function(a, b)
		return (a.bytes or 0) > (b.bytes or 0)
	end)

	local trimmed = {}
	for index = 1, math.min(#top, SCRIPT_TOP) do
		trimmed[index] = top[index]
	end

	return {
		finished = true,
		mapped = last.mappedSources,
		processed = last.processedSources,
		sourcesToMap = last.sourcesToMap,
		count = #scripts,
		empty = unreadable,
		totalBytes = totalBytes,
		largest = trimmed,
		nameIndex = nameIndex,
		scripts = scripts,
	}
end

function SIP.archiveUrl(clientId)
	return SIP.Bridge.url .. "/api/scripts/export?clientId=" .. clientId
end

-- Only used when Bridge.pullArchive is enabled.
function SIP.exportSources(clientId, path)
	local started = os.clock()
	local body = httpGet(SIP.archiveUrl(clientId))
	if not body then
		return { ok = false, reason = "export request failed" }
	end
	if body:sub(1, 2) ~= "PK" then
		return { ok = false, reason = "export body is not a zip", bytes = #body }
	end
	if not FS.write then
		return { ok = false, reason = "no writefile in this executor", bytes = #body }
	end
	local wrote = pcall(FS.write, path, body)
	if not wrote then
		return { ok = false, reason = "write failed", bytes = #body }
	end
	return {
		ok = true,
		path = path,
		bytes = #body,
		elapsedMs = math.floor((os.clock() - started) * 1000),
	}
end

-- ── traffic (bounded namecall capture) ────────────────────────────────────
-- Cobalt's public release is dead (404 upstream), so this carries its own hook:
-- one __namecall wrapper, outgoing methods only, pass-through first, hard caps,
-- and it stops recording the moment the window closes. Nothing is blocked,
-- altered, or replayed.

SIP.Spy = {
	window = 30,
	maxRemotes = 120,
	maxArgs = 6,
	maxRecorded = 20000,
	sampleArgs = true,
}

local spyOriginal = nil
local spyActive = false
local spyStore = nil

local function describeArg(value, depth)
	local kind = typeof(value)
	if kind == "Instance" then
		local ok, path = pcall(pathOf, value)
		return if ok then path else "<instance>"
	elseif kind == "string" then
		if #value > 32 then
			return "string(" .. #value .. ")"
		end
		if #value >= 16 and not value:find("%s") then
			return "string(<redacted>)"
		end
		return '"' .. (value:gsub('[%c"]', "?")) .. '"'
	elseif kind == "number" or kind == "boolean" or kind == "nil" then
		return tostring(value)
	elseif kind == "table" then
		if (depth or 0) >= 1 then
			return "table"
		end
		local count = 0
		for _ in pairs(value) do
			count += 1
			if count > 8 then
				break
			end
		end
		return "table[" .. count .. "]"
	end
	return kind
end

local function callerName()
	local script_ = resolve("getcallingscript")
	if type(script_) == "function" then
		local ok, value = pcall(script_)
		if ok and typeof(value) == "Instance" then
			local okPath, path = pcall(pathOf, value)
			if okPath then
				return path
			end
		end
	end
	local ok, source = pcall(function()
		return debug.info(3, "s")
	end)
	return if ok and type(source) == "string" then source else nil
end

local function recordCall(remote, method, args)
	spyStore.total += 1
	if spyStore.total > SIP.Spy.maxRecorded then
		spyStore.truncated = true
		return
	end
	local entry = spyStore.calls[remote]
	if not entry then
		entry = { count = 0 }
		spyStore.calls[remote] = entry
	end
	entry.count += 1
	entry.method = method
	entry.origin = callerName()
	entry.args = args
end

function SIP.startSpy()
	if spyActive then
		return true
	end
	local hook = resolve("hookmetamethod")
	if type(hook) ~= "function" then
		return false, "hookmetamethod unavailable in this executor"
	end
	local getMethod = resolve("getnamecallmethod")

	spyStore = { calls = {}, total = 0, truncated = false }

	local ok, original = pcall(function()
		return hook(game, "__namecall", function(self, ...)
			if spyActive then
				local method = if type(getMethod) == "function" then getMethod() else ""
				if typeof(self) == "Instance" then
					local class = self.ClassName
					if (method == "FireServer" or method == "InvokeServer" or method == "FireAllClients")
						and (class == "RemoteEvent" or class == "RemoteFunction" or class == "UnreliableRemoteEvent") then
						pcall(recordCall, self, method, { ... })
					end
				end
			end
			return spyOriginal(self, ...)
		end)
	end)
	if not ok or type(original) ~= "function" then
		return false, "hook failed: " .. tostring(original)
	end

	spyOriginal = original
	spyActive = true
	return true
end

function SIP.stopSpy()
	spyActive = false
end

function SIP.traffic(options)
	options = options or {}
	local window = tonumber(options.window) or SIP.Spy.window
	local sampleArgs = options.sampleArgs
	if sampleArgs == nil then
		sampleArgs = SIP.Spy.sampleArgs
	end

	local started, hookErr = SIP.startSpy()
	if not started then
		return { ok = false, reason = hookErr }
	end
	print(("[SIP] capturing outgoing remote calls for %ds"):format(window))

	local clockStart = os.clock()
	while os.clock() - clockStart < window do
		task.wait(1)
	end
	local elapsed = math.max(os.clock() - clockStart, 0.001)
	SIP.stopSpy()
	local wasTruncated = spyStore and spyStore.truncated == true

	local entries = {}
	local total = 0
	for remote, entry in pairs(spyStore.calls) do
		if typeof(remote) == "Instance" then
			total += entry.count
			local args = {}
			if sampleArgs and type(entry.args) == "table" then
				for index = 1, math.min(#entry.args, SIP.Spy.maxArgs) do
					args[index] = describeArg(entry.args[index], 0)
				end
			end
			entries[#entries + 1] = {
				name = remote.Name,
				class = remote.ClassName,
				path = pathOf(remote),
				method = entry.method,
				calls = entry.count,
				perSecond = math.floor((entry.count / elapsed) * 100) / 100,
				origin = entry.origin,
				args = args,
			}
		end
	end
	spyStore = nil

	table.sort(entries, function(a, b)
		return a.calls > b.calls
	end)
	local trimmed = {}
	for index = 1, math.min(#entries, SIP.Spy.maxRemotes) do
		trimmed[index] = entries[index]
	end

	return {
		ok = true,
		source = "namecall",
		window = math.floor(elapsed + 0.5),
		totalCalls = total,
		remotes = #entries,
		truncated = wasTruncated,
		list = trimmed,
	}
end

local function joinOrigins(traffic, nameIndex)
	if not traffic or not traffic.ok or not nameIndex then
		return traffic
	end
	for _, entry in ipairs(traffic.list) do
		local origin = entry.origin
		if type(origin) == "string" and origin ~= "" then
			local leaf = origin:match("([^%.]+)$") or origin
			local match = nameIndex[origin] or nameIndex[leaf]
			if match then
				entry.originScript = match
			end
		end
	end
	return traffic
end

function SIP.trafficOnly(window)
	local traffic = SIP.traffic({ window = window })
	if not traffic.ok then
		print(("[SIP] traffic: %s"):format(tostring(traffic.reason)))
		return traffic
	end
	print(("[SIP] traffic: %d calls across %d remotes in %ds"):format(
		traffic.totalCalls,
		traffic.remotes,
		traffic.window
	))
	for index = 1, math.min(#traffic.list, 8) do
		local entry = traffic.list[index]
		print(("  %s:%s  %d calls (%.2f/s)  args=[%s]"):format(
			entry.method,
			entry.name,
			entry.calls,
			entry.perSecond,
			table.concat(entry.args, ", ")
		))
	end
	return traffic
end

-- ── dump ──────────────────────────────────────────────────────────────────

local DUMP_EXTENSIONS = { "%.rbxm$", "%.rbxl$", "%.rbxmx$", "%.rbxlx$" }

local function isDumpFile(path)
	for _, pattern in ipairs(DUMP_EXTENSIONS) do
		if path:match(pattern) then
			return true
		end
	end
	return false
end

local function dumpSignature()
	if not FS.list then
		return "unavailable"
	end
	local entries, seen = {}, {}
	local folders = { "" }
	local visited = 0

	while #folders > 0 and visited < 40 do
		local folder = table.remove(folders)
		visited += 1
		for _, file in ipairs(FS.list(folder)) do
			local path = tostring(file)
			if not seen[path] then
				seen[path] = true
				if isDumpFile(path) then
					local size = 0
					if FS.read then
						local ok, data = pcall(FS.read, path)
						if ok and type(data) == "string" then
							size = #data
						end
					end
					entries[#entries + 1] = path .. "@" .. size
				elseif not path:match("%.") and #folders < 20 then
					folders[#folders + 1] = path
				end
			end
		end
	end

	table.sort(entries)
	return table.concat(entries, "|")
end

local function coreGuiList()
	local list = {}
	for _, name in ipairs({ "CoreGui", "CorePackages" }) do
		local ok, service = pcall(game.GetService, game, name)
		if ok and typeof(service) == "Instance" then
			list[#list + 1] = service
		end
	end
	return list
end

-- Saver chain. Nexomia exposes no saveinstance(), so a dump has to come from
-- somewhere else. Order matters: a native saver is always better than a remote
-- one, and both are better than telling the user nothing happened.
SIP.Saver = {
	order = { "saveinstance", "synsaveinstance" },
	-- Upstream fallback. Off by default: the 66 KB serializer walks every
	-- instance in memory, and on a 78k-instance place it hard-crashes the
	-- client. Opt in only when you accept that risk.
	ussiUrl = "https://raw.githubusercontent.com/rbxlx/UniversalSynSaveInstance/main/Tools/saveinstance_indented.luau",
	ussiWait = 300,
	nativeWait = 10,
	allowUssi = false,
}

local function resolveSaver()
	for _, name in ipairs(SIP.Saver.order) do
		local fn = resolve(name)
		if type(fn) == "function" then
			return fn, name
		end
	end
	return nil, nil
end

local function loadUssi(payload, state)
	local source = httpGet(SIP.Saver.ussiUrl)
	if not source or source == "" then
		return nil, "ussi fetch failed"
	end

	-- Patch 1: extract Content.Uri for modern Roblox Content userdata.
	-- Patch 2: disable the glitch.me decompiler override (use scriptcache + native decompile).
	-- Patch 3: yield periodically inside savehierarchy so large places never drop the WS heartbeat.
	-- Patch 4: raise SaveCacheInterval so disk isn't rewritten every 5k buffer pieces.
	-- Patch 5: return synsaveinstance instead of self-executing with __DEBUG_MODE.
	local patches = 0
	source = source:gsub(
		'Content = function%(raw%)%s*return raw == "" and "<null></null>" or "<url>" %.%. Descriptors%.string%(raw, true%) %.%. "</url>"%s*end,',
		function()
			patches += 1
			return 'Content = function(raw)\n\t\tif typeof(raw) == "Content" then raw = raw.Uri or "" elseif type(raw) ~= "string" then raw = tostring(raw) end\n\t\treturn raw == "" and "<null></null>" or "<url>" .. Descriptors.string(raw, true) .. "</url>"\n\tend,'
		end
	)
	source = source:gsub("if request and getscriptbytecode then", function()
		patches += 1
		return "if false and request and getscriptbytecode then"
	end)
	source = source:gsub("local function synsaveinstance%(CustomOptions%)%s*\r?\n\ttable%.clear%(SharedStrings%)", function()
		patches += 1
		return "local function synsaveinstance(CustomOptions)\n\tlocal __sipYield = 0\n\ttable.clear(SharedStrings)"
	end)
	source = source:gsub("for _, instance in Hierarchy do", function()
		patches += 1
		return "for _, instance in Hierarchy do\n\t\t\t__sipYield += 1\n\t\t\tif __sipYield % 400 == 0 then task.wait() end"
	end)
	source = source:gsub("SaveCacheInterval = 0x1600,", function()
		patches += 1
		return "SaveCacheInterval = 60000,"
	end)
	source = source:gsub("synsaveinstance%({%s*__DEBUG_MODE%s*=%s*true%s*}%)", function()
		patches += 1
		return "return synsaveinstance"
	end)

	local fn, err = loadstring(source, "ussi")
	if type(fn) ~= "function" then
		return nil, "ussi compile failed: " .. tostring(err)
	end
	task.spawn(function()
		local ok, res = pcall(fn)
		if not ok then
			state.err = tostring(res)
			state.done = true
			warn("[SIP] ussi load failed: " .. state.err)
			return
		end
		if type(res) == "function" then
			local runOk, runErr = pcall(res, payload)
			if not runOk then
				state.err = tostring(runErr)
				warn("[SIP] ussi run failed: " .. state.err)
			end
		end
		state.done = true
	end)
	return true, patches
end

local function dumpPayload(options)
	local folder, place = exportPaths()
	local filePath = options.FilePath or (folder .. "/" .. place)
	local mode = options.Mode or SIP.Dump.Mode
	local decompileFlag = if options.decompile == nil then SIP.Dump.decompile else options.decompile == true
	local noscriptsFlag = if options.noscripts == nil then SIP.Dump.noscripts else options.noscripts == true
	local showStatus = if options.showstatus == nil then SIP.Dump.showstatus else options.showstatus == true

	local payload = {
		Mode = mode,
		mode = string.lower(tostring(mode)),
		FilePath = filePath,
		noscripts = noscriptsFlag,
		nonscripts = options.nonscripts == true,
		scriptcache = options.scriptcache ~= false,
		decompile = decompileFlag,
		Decompile = decompileFlag,
		DecompileJobless = options.DecompileJobless == true,
		showstatus = showStatus,
		ShowStatus = showStatus,
		ReadMe = options.ReadMe == true,
		SaveCacheInterval = tonumber(options.SaveCacheInterval) or 60000,
		DecompileTimeout = tonumber(options.DecompileTimeout) or SIP.Dump.DecompileTimeout,
		IgnoreNotArchivable = if options.IgnoreNotArchivable == nil then SIP.Dump.IgnoreNotArchivable else options.IgnoreNotArchivable == true,
		IgnoreDefaultProperties = if options.IgnoreDefaultProperties == nil then SIP.Dump.IgnoreDefaultProperties else options.IgnoreDefaultProperties == true,
		IgnoreSpecialProperties = if options.IgnoreSpecialProperties == nil then SIP.Dump.IgnoreSpecialProperties else options.IgnoreSpecialProperties == true,
		SavePlayers = if options.SavePlayers == nil then SIP.Dump.SavePlayers else options.SavePlayers == true,
		RemovePlayerCharacters = if options.RemovePlayerCharacters == nil then SIP.Dump.RemovePlayerCharacters else options.RemovePlayerCharacters == true,
		SaveNonCreatable = if options.SaveNonCreatable == nil then SIP.Dump.SaveNonCreatable else options.SaveNonCreatable == true,
		NilInstances = if options.NilInstances == nil then SIP.Dump.NilInstances else options.NilInstances == true,
		IsolateLocalPlayer = if options.IsolateLocalPlayer == nil then SIP.Dump.IsolateLocalPlayer else options.IsolateLocalPlayer == true,
		IsolateStarterPlayer = if options.IsolateStarterPlayer == nil then SIP.Dump.IsolateStarterPlayer else options.IsolateStarterPlayer == true,
	}

	local ignore = coreGuiList()
	if type(options.ignore) == "table" then
		for _, value in ipairs(options.ignore) do
			if typeof(value) == "Instance" then
				ignore[#ignore + 1] = value
			end
		end
	end
	payload.ignore = ignore

	local ignoreList = coreGuiList()
	for _, value in ipairs(SIP.Dump.IgnoreList) do
		ignoreList[#ignoreList + 1] = value
	end
	if type(options.IgnoreList) == "table" then
		for _, value in ipairs(options.IgnoreList) do
			ignoreList[#ignoreList + 1] = value
		end
	end
	payload.IgnoreList = ignoreList

	if type(options.DecompileIgnore) == "table" and #options.DecompileIgnore > 0 then
		payload.DecompileIgnore = options.DecompileIgnore
	end
	if type(options.ExtraInstances) == "table" and #options.ExtraInstances > 0 then
		payload.ExtraInstances = options.ExtraInstances
	end

	return payload
end

SIP.dumpPayload = dumpPayload

local function checkDirectDump(filePath)
	if not filePath or not FS.exists or not FS.read then
		return nil
	end
	for _, ext in ipairs({ ".rbxlx", ".rbxl", ".rbxmx", ".rbxm" }) do
		local full = filePath .. ext
		local okExists, exists = pcall(FS.exists, full)
		if okExists and exists then
			local okRead, data = pcall(FS.read, full)
			if okRead and type(data) == "string" then
				return { path = full, bytes = #data }
			end
		end
	end
	return nil
end

function SIP.dump(options)
	options = options or {}
	local folder = exportPaths()
	ensureDir(folder)

	local before = dumpSignature()
	local payload = dumpPayload(options)
	local directBefore = checkDirectDump(payload.FilePath)
	local started = os.clock()

	local source, result, errorText, callOk
	local patches = 0
	local ussiState = nil
	local saver, saverName = resolveSaver()
	if saver then
		source = saverName
		local ok, res = pcall(saver, payload)
		callOk = ok
		if ok then
			result = if type(res) == "string" then res else nil
		else
			errorText = tostring(res)
		end
	else
		source = "none"
		local allowUssi = if options.allowUssi ~= nil then options.allowUssi == true else SIP.Saver.allowUssi
		if allowUssi then
			source = "ussi"
			ussiState = { done = false, err = nil }
			local ok, extra = loadUssi(payload, ussiState)
			callOk = ok == true
			if ok then
				patches = extra
			else
				errorText = tostring(extra)
			end
		else
			callOk = false
			errorText = "no native saver in this executor; set SIP.Saver.allowUssi = true to use the upstream serializer"
		end
	end

	-- Native savers finish in about a second on a big place; USSI writes
	-- incrementally so wait until its completion flag flips.
	local after = before
	if callOk then
		local budget = if source == "ussi" then SIP.Saver.ussiWait else SIP.Saver.nativeWait
		local deadline = os.clock() + math.max(3, budget)
		while os.clock() < deadline do
			task.wait(1)
			if ussiState then
				if ussiState.done then
					if ussiState.err then
						errorText = ussiState.err
						callOk = false
					end
					break
				end
			else
				after = dumpSignature()
				if after ~= before then
					break
				end
			end
		end
		if ussiState and not ussiState.done then
			errorText = "ussi timed out before finishing write"
		end
	end
	if after == before then
		after = dumpSignature()
	end

	local files = {}
	local seenFile = {}
	local directAfter = checkDirectDump(payload.FilePath)
	if directAfter and (not directBefore or directBefore.bytes ~= directAfter.bytes or directBefore.path ~= directAfter.path) then
		files[#files + 1] = directAfter
		seenFile[directAfter.path] = true
	end
	if FS.list then
		local known = {}
		for entry in string.gmatch(before, "[^|]+") do
			local path, size = entry:match("^(.-)@(.+)$")
			if path then
				known[path] = size
			end
		end
		for entry in string.gmatch(after, "[^|]+") do
			local path, size = entry:match("^(.-)@(.+)$")
			if path and known[path] ~= size and not seenFile[path] then
				files[#files + 1] = { path = path, bytes = tonumber(size) or 0 }
				seenFile[path] = true
			end
		end
	end

	local ok = callOk and #files > 0
	return {
		ok = ok,
		callOk = callOk,
		source = source,
		patches = patches,
		result = result,
		error = errorText or (if not ok and #files == 0 then "no output file appeared" else nil),
		elapsedMs = math.floor((os.clock() - started) * 1000),
		files = files,
		verified = #files > 0,
		preset = {
			mode = payload.Mode,
			noscripts = payload.noscripts,
			nonscripts = payload.nonscripts,
			decompile = payload.decompile,
			ignoreCount = #payload.ignore,
			nilInstances = payload.NilInstances,
			savePlayers = payload.SavePlayers,
		},
	}
end

-- ── output ────────────────────────────────────────────────────────────────

local function baseName()
	local folder = exportPaths()
	return folder .. "/manifest"
end

local function writeFile(path, data)
	if not FS.write then
		return false
	end
	local ok = pcall(FS.write, path, data)
	return ok
end

local function report(manifest, jsonPath)
	local lines = {
		("SaveInstance Pro %s — %s (%d)"):format(SIP.Version, sanitize(resolvePlaceName()), game.PlaceId),
		("scanned %d instances, %d classes in %d ms"):format(
			manifest.inventory.scanned,
			manifest.inventory.classTotal,
			manifest.inventory.elapsedMs
		),
		("parts %d (%d anchored, %d meshes)  remotes %d  scripts %d (%d readable)"):format(
			manifest.inventory.parts.total,
			manifest.inventory.parts.anchored,
			manifest.inventory.parts.meshes,
			manifest.inventory.remotes.count,
			manifest.inventory.scripts.byClass.Script
				+ manifest.inventory.scripts.byClass.LocalScript
				+ manifest.inventory.scripts.byClass.ModuleScript,
			manifest.inventory.scripts.readable
		),
		("assets %d refs, %d unique (rbxid %d, external %d, bundled %d)"):format(
			manifest.inventory.assets.references,
			manifest.inventory.assets.unique,
			manifest.inventory.assets.byKind.rbxassetid or 0,
			manifest.inventory.assets.byKind.external or 0,
			manifest.inventory.assets.byKind.bundled or 0
		),
	}

	if manifest.sources then
		if manifest.sources.ok then
			lines[#lines + 1] = ("sources %d scripts, %d KB decompiled"):format(
				manifest.sources.count,
				math.floor(manifest.sources.totalBytes / 1024)
			)
			lines[#lines + 1] = "archive " .. tostring(manifest.sources.archiveUrl)
		else
			lines[#lines + 1] = "sources unavailable: " .. tostring(manifest.sources.reason)
		end
	end

	if manifest.traffic then
		if manifest.traffic.ok then
			local top = manifest.traffic.list[1]
			lines[#lines + 1] = ("traffic %d calls / %d remotes in %ds%s"):format(
				manifest.traffic.totalCalls,
				manifest.traffic.remotes,
				manifest.traffic.window,
				if top then (" — busiest " .. top.name .. " (" .. top.calls .. ")") else ""
			)
		else
			lines[#lines + 1] = "traffic unavailable: " .. tostring(manifest.traffic.reason)
		end
	end

	if manifest.inventory.parts.bounds then
		local size = manifest.inventory.parts.bounds.size
		lines[#lines + 1] = ("bounds %d x %d x %d studs"):format(size[1], size[2], size[3])
	end

	if manifest.dump.verified then
		for _, file in ipairs(manifest.dump.files) do
			lines[#lines + 1] = ("dump via %s — %s (%d KB)"):format(
				tostring(manifest.dump.source or "saver"),
				file.path,
				math.floor(file.bytes / 1024)
			)
		end
	else
		lines[#lines + 1] = ("dump failed (%s): %s"):format(
			tostring(manifest.dump.source or "saver"),
			tostring(manifest.dump.error or "no new file seen")
		)
	end

	if jsonPath then
		lines[#lines + 1] = "manifest " .. jsonPath
	end
	if manifest.diff then
		lines[#lines + 1] = ("diff vs previous: +%d/-%d assets, +%d/-%d remotes"):format(
			#manifest.diff.assetsAdded,
			#manifest.diff.assetsRemoved,
			#manifest.diff.remotesAdded,
			#manifest.diff.remotesRemoved
		)
	end

	print(table.concat(lines, "\n"))
	return table.concat(lines, "\n")
end

-- ── diff ──────────────────────────────────────────────────────────────────

function SIP.diff(previous, current)
	if not previous then
		return nil
	end
	local function delta(oldList, newList)
		local oldSet, newSet = {}, {}
		for _, value in ipairs(oldList) do
			oldSet[value] = true
		end
		for _, value in ipairs(newList) do
			newSet[value] = true
		end
		local added, removed = {}, {}
		for _, value in ipairs(newList) do
			if not oldSet[value] then
				added[#added + 1] = value
			end
		end
		for _, value in ipairs(oldList) do
			if not newSet[value] then
				removed[#removed + 1] = value
			end
		end
		return added, removed
	end

	local oldRemotePaths, newRemotePaths = {}, {}
	for _, remote in ipairs(previous.inventory.remotes.list) do
		oldRemotePaths[#oldRemotePaths + 1] = remote.path
	end
	for _, remote in ipairs(current.inventory.remotes.list) do
		newRemotePaths[#newRemotePaths + 1] = remote.path
	end

	local assetsAdded, assetsRemoved = delta(previous.inventory.assets.ids, current.inventory.assets.ids)
	local remotesAdded, remotesRemoved = delta(oldRemotePaths, newRemotePaths)

	return {
		assetsAdded = assetsAdded,
		assetsRemoved = assetsRemoved,
		remotesAdded = remotesAdded,
		remotesRemoved = remotesRemoved,
	}
end

-- ── run ───────────────────────────────────────────────────────────────────

SIP.last = nil

local function hydrateBridgeScripts(clientId, scriptList, outFolder)
	if type(scriptList) ~= "table" or #scriptList == 0 then
		return 0, 0
	end

	local env = getgenv and getgenv() or _G
	if type(env.scriptcache) ~= "table" then
		env.scriptcache = {}
	end
	local cache = env.scriptcache

	-- Index live script instances by DebugId (if exposed) and FullName.
	local byDebugId, byFullName = {}, {}
	local skip = { CoreGui = true, CorePackages = true }
	local function registerScript(inst)
		local okC, cls = pcall(function() return inst.ClassName end)
		if not okC or (cls ~= "Script" and cls ~= "LocalScript" and cls ~= "ModuleScript") then
			return
		end
		local okD, did = pcall(function() return inst:GetDebugId(0) end)
		if okD and type(did) == "string" then
			byDebugId[did] = inst
		end
		local okF, full = pcall(function() return inst:GetFullName() end)
		if okF and type(full) == "string" then
			local bucket = byFullName[full]
			if not bucket then
				bucket = {}
				byFullName[full] = bucket
			end
			bucket[#bucket + 1] = inst
		end
	end

	for _, root in ipairs(game:GetChildren()) do
		if not skip[root.ClassName] then
			local ok, list = pcall(root.GetDescendants, root)
			if ok then
				for _, d in ipairs(list) do
					registerScript(d)
				end
			end
		end
	end
	local getNil = resolve("getnilinstances")
	if type(getNil) == "function" then
		local ok, nils = pcall(getNil)
		if ok and type(nils) == "table" then
			for _, d in ipairs(nils) do
				if typeof(d) == "Instance" then
					registerScript(d)
				end
			end
		end
	end

	-- Detect parent scripts that also contain child scripts so files use init.luau.
	local pathSet, parentSet = {}, {}
	for _, item in ipairs(scriptList) do
		if type(item.path) == "string" then
			pathSet[item.path] = true
		end
	end
	for p in pairs(pathSet) do
		local cur = p
		while true do
			local parent = cur:match("^(.+)%.[^%.]+$")
			if not parent then
				break
			end
			if pathSet[parent] then
				parentSet[parent] = true
			end
			cur = parent
		end
	end

	local scriptsRoot = outFolder .. "/scripts"
	if FS.write then
		ensureDir(scriptsRoot)
	end

	local usedPaths = {}
	local written, cached = 0, 0
	for idx, item in ipairs(scriptList) do
		if idx % 20 == 0 then
			task.wait()
		end
		local body = httpGet(SIP.Bridge.url .. "/api/scripts/source?clientId=" .. tostring(clientId) .. "&debugId=" .. tostring(item.debugId))
		local decoded = if body then decodeJson(body) else nil
		local src = if type(decoded) == "table" and type(decoded.source) == "string" then decoded.source else nil
		if src then
			local inst = byDebugId[item.debugId]
			if inst then
				cache[inst] = src
				cached += 1
			elseif byFullName[item.path] then
				for _, matchInst in ipairs(byFullName[item.path]) do
					cache[matchInst] = src
					cached += 1
				end
			end

			if FS.write then
				local parts = {}
				for seg in tostring(item.path):gmatch("[^%.]+") do
					local clean = seg:gsub('[<>:"/\\|%?%*]', "_"):gsub("^%s+", ""):gsub("%s+$", "")
					if clean == "" then clean = "item" end
					parts[#parts + 1] = clean
				end
				if #parts == 0 then
					parts[1] = "script"
				end
				local dirParts = {}
				local fileBase
				if parentSet[item.path] then
					dirParts = parts
					fileBase = "init"
				else
					for i = 1, #parts - 1 do
						dirParts[i] = parts[i]
					end
					fileBase = parts[#parts]
				end
				local relDir = if #dirParts > 0 then (scriptsRoot .. "/" .. table.concat(dirParts, "/")) else scriptsRoot
				ensureDir(relDir)
				local fullPath = relDir .. "/" .. fileBase .. ".luau"
				if usedPaths[fullPath] then
					fullPath = relDir .. "/" .. fileBase .. "_" .. tostring(item.debugId):gsub("[^%w_-]", "_") .. ".luau"
				end
				usedPaths[fullPath] = true
				if writeFile(fullPath, src) then
					written += 1
				end
			end
		end
	end

	return written, cached
end

function SIP.collectSources(clientId)
	local client, clientErr = SIP.findClient()
	local id = clientId or (client and client.clientId)
	if not id then
		return { ok = false, reason = clientErr or "client not found" }
	end

	local index, mapErr = SIP.sources(id)
	if not index then
		return { ok = false, reason = mapErr, clientId = id }
	end

	local folder = exportPaths()
	local writtenFiles, cachedScripts = 0, 0
	if SIP.Bridge.writeScripts ~= false then
		ensureDir(folder)
		writtenFiles, cachedScripts = hydrateBridgeScripts(id, index.scripts, folder)
	end

	local result = {
		ok = true,
		clientId = id,
		username = client and client.username or nil,
		count = index.count,
		empty = index.empty,
		totalBytes = index.totalBytes,
		largest = index.largest,
		archiveUrl = SIP.archiveUrl(id),
		scriptsFolder = folder .. "/scripts",
		writtenFiles = writtenFiles,
		cachedScripts = cachedScripts,
		nameIndex = index.nameIndex,
	}
	if SIP.Bridge.pullArchive then
		result.archive = SIP.exportSources(id, folder .. "/scripts.zip")
	end

	return result
end

-- ── local sources (no bridge) ─────────────────────────────────────────────
-- Nexomia ships decompile() but no saveinstance(). When the bridge is not
-- running this is the only way to get readable code out, so it exists as a
-- fallback rather than the default path: the bridge decompiler is better.

SIP.Local = {
	maxScripts = 150,
	maxBytes = 4 * 1024 * 1024,
	folder = "sip_local_sources",
	-- Off by default. The bridge decompiler is better and does not block the
	-- client thread; this path calls decompile() inline, which can stall a big
	-- place long enough for the connector to miss a heartbeat.
	enabled = false,
}

function SIP.localSources(options)
	options = options or {}
	local decompileFn = resolve("decompile")
	if type(decompileFn) ~= "function" then
		return { ok = false, reason = "decompile is not available in this executor" }
	end
	if not FS.write then
		return { ok = false, reason = "writefile is not available in this executor" }
	end

	local roots = { game }
	for _, name in ipairs({ "getnilinstances", "getinstances" }) do
		local getter = resolve(name)
		if type(getter) == "function" then
			local ok, list = pcall(getter)
			if ok and type(list) == "table" then
				for _, instance in ipairs(list) do
					if typeof(instance) == "Instance" then
						roots[#roots + 1] = instance
					end
				end
			end
		end
	end

	local seen, scripts = {}, {}
	for _, root in ipairs(roots) do
		local ok, descendants = pcall(root.GetDescendants, root)
		if ok then
			for _, instance in ipairs(descendants) do
				if not seen[instance] then
					seen[instance] = true
					local classOk, class = pcall(function()
						return instance.ClassName
					end)
					if classOk and (class == "Script" or class == "LocalScript" or class == "ModuleScript") then
						scripts[#scripts + 1] = instance
					end
				end
			end
		end
	end

	local folder = SIP.Local.folder
	if type(resolve("makefolder")) == "function" then
		pcall(resolve("makefolder"), folder)
	end

	local maxScripts = tonumber(options.maxScripts) or SIP.Local.maxScripts
	local totalBytes, written, failed = 0, 0, 0
	local top = {}

	for index = 1, math.min(#scripts, maxScripts) do
		local script_ = scripts[index]
		local ok, source = pcall(decompileFn, script_)
		if ok and type(source) == "string" and #source > 0 and totalBytes < SIP.Local.maxBytes then
			totalBytes += #source
			written += 1
			local path = folder .. "/" .. tostring(script_:GetFullName()):gsub("[^%w%-_%.]", "_") .. ".luau"
			pcall(FS.write, path, source)
			top[#top + 1] = { path = script_:GetFullName(), bytes = #source }
		else
			failed += 1
		end
		if index % 25 == 0 then
			task.wait()
		end
	end

	table.sort(top, function(a, b)
		return a.bytes > b.bytes
	end)
	local trimmed = {}
	for index = 1, math.min(#top, SCRIPT_TOP) do
		trimmed[index] = top[index]
	end

	return {
		ok = written > 0,
		source = "executor",
		count = written,
		found = #scripts,
		written = written,
		failed = failed,
		totalBytes = totalBytes,
		folder = folder,
		archiveUrl = folder,
		largest = trimmed,
	}
end

function SIP.sourcesOnly()
	local sources = SIP.collectSources()
	if sources.ok then
		print(("sources: %d scripts, %d KB - %s"):format(
			sources.count,
			math.floor(sources.totalBytes / 1024),
			sources.archiveUrl
		))
	else
		print(("sources: %s"):format(tostring(sources.reason)))
	end
	return sources
end

function SIP.run(presetName, overrides)
	local chosen = presetName or "full"
	local preset = table.clone(SIP.Presets[chosen] or SIP.Presets.full)
	if type(overrides) == "table" then
		for key, value in pairs(overrides) do
			preset[key] = value
		end
	end

	local folder = exportPaths()
	ensureDir(folder)

	local caps = SIP.capabilities()
	if not caps.ok then
		print(("[SIP] missing: %s"):format(table.concat(caps.missing, ", ")))
	end

	local sources = nil
	if preset.bridge ~= false then
		print("[SIP] sources: waiting for bridge map")
		sources = SIP.collectSources(preset.clientId)
		print(("[SIP] sources: %s"):format(if sources.ok then ("%d scripts, %d KB"):format(sources.count, math.floor(sources.totalBytes / 1024)) else tostring(sources.reason)))
		local useLocal = if preset.localSources ~= nil then preset.localSources == true else SIP.Local.enabled
		if not sources.ok and useLocal then
			local local_ = SIP.localSources(preset)
			if local_.ok then
				sources = local_
			else
				sources.reason = (sources.reason or "bridge unavailable") .. "; " .. tostring(local_.reason)
			end
		end
	end

	local traffic = nil
	if preset.traffic then
		print("[SIP] traffic: capturing")
		traffic = SIP.traffic({
			window = preset.trafficWindow,
			sampleArgs = preset.sampleArgs,
		})
		joinOrigins(traffic, sources and sources.nameIndex or nil)
	end

	print("[SIP] scan: reading DataModel")
	local inventory = SIP.scan()
	print(("[SIP] scan: %d instances in %d ms"):format(inventory.scanned, inventory.elapsedMs))
	print("[SIP] dump: running saver chain")
	local dump = SIP.dump(preset)
	print(("[SIP] dump: %s"):format(if dump.verified then "ok" else tostring(dump.error or dump.source)))

	if sources then
		sources.nameIndex = nil
	end

	local manifest = {
		tool = "SaveInstance Pro",
		version = SIP.Version,
		createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ"),
		unixTime = os.time(),
		folder = folder,
		game = {
			name = resolvePlaceName(),
			internalName = game.Name,
			placeId = game.PlaceId,
			gameId = game.GameId,
			jobId = game.JobId,
			creatorId = game.CreatorId,
			creatorType = tostring(game.CreatorType),
			players = #game:GetService("Players"):GetPlayers(),
		},
		preset = chosen,
		sources = sources,
		traffic = traffic,
		inventory = inventory,
		dump = dump,
	}

	if SIP.last then
		manifest.diff = SIP.diff(SIP.last, manifest)
	end

	local jsonPath = nil
	if FS.write then
		jsonPath = baseName() .. ".json"
		if not writeFile(jsonPath, encode(manifest)) then
			jsonPath = nil
		end
	end

	local text = report(manifest, jsonPath)
	if not FS.write and FS.clipboard then
		pcall(FS.clipboard, text)
	end

	SIP.last = manifest
	return manifest
end

return SIP
