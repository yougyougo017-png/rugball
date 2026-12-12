--[[
	SLIMHUB VAULT - private loader

	The hub is never public: this loader asks the vault for a short-lived
	token, uses it to fetch the hub over HTTPS, verifies the response with
	SHA-256, and only then compiles it. The vault stores the hub encrypted at
	rest; the client receives plaintext only after authentication. Reading
	this file does not reveal the hub source.

	The first run asks for an access key. Only the SHA-256 of the key is
	cached, in getgenv().SLIMHUB_KEY and in slimhub.key, so queue_on_teleport
	runs do not prompt again and the plaintext key is not left on disk. The
	loader contains no signing secret; a leaked loader still needs a valid
	key, and every token is bound to one place, user, and job.

	Pre-seed a key with getgenv().SLIMHUB_KEY. Set getgenv().SLIMHUB_DRY_RUN
	to fetch and verify without compiling. The vault URL is pinned in this
	production loader; use loader/slimhub-vault-loader.dev.luau for a mock.
]]

-- pinned on purpose: script that runs before this loader must not be able to
-- redirect it to a mock vault. the dev loader keeps the override.
local VAULT = "https://slimhub-vault.vercel.app"
local TAG = "[SLIMHUB]"
local KEY_FILE = "slimhub.key"

local genv = (getgenv and getgenv()) or _G
VAULT = tostring(VAULT):gsub("/+$", "")

local function banner(text)
	print(TAG .. " " .. text)
end

local function warnLine(text)
	warn(TAG .. " " .. text)
end

if VAULT == "" or VAULT:find("YOUR-PROJECT", 1, true) then
	warnLine("set VAULT at the top of this loader to your deployed Vercel URL")
	return
end

-- the panel arms one loader per server, and a double-loaded hub can queue two.
-- the queued copy carries SLIMHUB_AUTOEXEC, so this stamp only suppresses a
-- second auto-exec for the same server. a manual execute always reloads.
local autoexec = genv.SLIMHUB_AUTOEXEC
if autoexec then
	genv.SLIMHUB_AUTOEXEC = nil
	if genv.SLIMHUB_SERVED == game.JobId then
		banner("already served this server - skipped")
		return
	end
end

banner("bro thought he was getting my script source code")

-- auto-exec starts the instant the join begins, before half the game has
-- replicated. wait for the load, then a beat, before asking the vault.
if not game:IsLoaded() then
	local waitedForLoad = 0
	while not game:IsLoaded() and waitedForLoad < 15 do
		task.wait(0.2)
		waitedForLoad += 0.2
	end
	task.wait(1.0)
end

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local LocalPlayer = Players.LocalPlayer
local waited = 0
while not LocalPlayer and waited < 10 do
	task.wait(0.2)
	waited += 0.2
	LocalPlayer = Players.LocalPlayer
end

local place = tostring(game.PlaceId)
local user = LocalPlayer and tostring(LocalPlayer.UserId) or "0"
local job = tostring(game.JobId or "")
banner("vault loader | place " .. place)

local function httpCall(path, fields)
	local sep = path:find("?", 1, true) and "&" or "?"
	local url = VAULT .. path .. sep .. "v=" .. tostring(os.time()) .. tostring(math.random(100000, 999999))
	local requestFn = genv.request
		or genv.http_request
		or genv.httpRequest
		or genv.httprequest
		or (type(genv.syn) == "table" and genv.syn.request)
	if type(requestFn) == "function" then
		local ok, response = pcall(requestFn, {
			Url = url,
			Method = "POST",
			Headers = {
				["Content-Type"] = "application/json",
				["Accept"] = "application/json",
			},
			Body = HttpService:JSONEncode(fields),
		})
		if ok and type(response) == "table" then
			local status = tonumber(response.StatusCode) or tonumber(response.status) or 0
			local body = response.Body or response.body
			if status > 0 and type(body) == "string" then
				return status, body
			end
		end
	end

	-- fallback for executors without a request function. the key/token is in
	-- the query string on this path, so it is only used as a last resort.
	local query = {}
	for field, value in pairs(fields) do
		query[#query + 1] = HttpService:UrlEncode(tostring(field))
			.. "="
			.. HttpService:UrlEncode(tostring(value))
	end
	local ok, body = pcall(function()
		return game:HttpGet(url .. "&" .. table.concat(query, "&"))
	end)
	if ok and type(body) == "string" then
		if body:match("^%s*%d%d%d%s*:") or body:find("Failed to send HTTP request", 1, true) then
			return 0, body
		end
		return 200, body
	end
	return 0, tostring(body)
end

local function decodeJson(body)
	if type(body) ~= "string" or body == "" then
		return nil
	end
	local ok, data = pcall(function()
		return HttpService:JSONDecode(body)
	end)
	return ok and type(data) == "table" and data or nil
end

local function digestHex(value)
	if type(value) ~= "string" then
		return nil
	end
	if #value == 64 then
		return value:match("^[0-9a-fA-F]+$") and value:upper() or nil
	end
	if #value == 32 then
		local parts = {}
		for index = 1, 32 do
			parts[index] = string.format("%02x", value:byte(index))
		end
		return table.concat(parts):upper()
	end
	return nil
end

local function tryHash(lib, data)
	if type(lib) ~= "table" or type(lib.hash) ~= "function" then
		return nil
	end
	local ok, digest = pcall(lib.hash, data, "sha256")
	if ok then
		local hex = digestHex(digest)
		if hex then
			return hex
		end
	end
	ok, digest = pcall(lib.hash, "sha256", data)
	if ok then
		return digestHex(digest)
	end
	return nil
end

local function nativeSha256(data)
	local lib = genv.crypt
	if type(lib) ~= "table" and type(crypt) == "table" then
		lib = crypt
	end
	local hex = tryHash(lib, data)
	if hex then
		return hex
	end
	local syn = genv.syn
	if type(syn) == "table" then
		hex = tryHash(syn.crypt, data)
		if hex then
			return hex
		end
	end
	return nil
end

-- pure-lua fallback so a missing executor hash library cannot silently
-- downgrade integrity to adler32. roughly 5 MB/s in luau.
local SHA_MOD = 4294967296
local SHA_K = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
	0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
	0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
	0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
	0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
	0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
	0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
	0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
	0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
local band, bor, bxor, bnot = bit32.band, bit32.bor, bit32.bxor, bit32.bnot
local rshift, lshift, rrotate = bit32.rshift, bit32.lshift, bit32.rrotate

local function shaCompress(w, state)
	local a, b, c, d = state[1], state[2], state[3], state[4]
	local e, f, g, h = state[5], state[6], state[7], state[8]
	for index = 1, 64 do
		local s1 = bxor(bxor(rrotate(e, 6), rrotate(e, 11)), rrotate(e, 25))
		local ch = bxor(band(e, f), band(bnot(e), g))
		local temp1 = (h + s1 + ch + SHA_K[index] + w[index]) % SHA_MOD
		local s0 = bxor(bxor(rrotate(a, 2), rrotate(a, 13)), rrotate(a, 22))
		local maj = bxor(bxor(band(a, b), band(a, c)), band(b, c))
		local temp2 = (s0 + maj) % SHA_MOD
		h = g
		g = f
		f = e
		e = (d + temp1) % SHA_MOD
		d = c
		c = b
		b = a
		a = (temp1 + temp2) % SHA_MOD
	end
	state[1] = (state[1] + a) % SHA_MOD
	state[2] = (state[2] + b) % SHA_MOD
	state[3] = (state[3] + c) % SHA_MOD
	state[4] = (state[4] + d) % SHA_MOD
	state[5] = (state[5] + e) % SHA_MOD
	state[6] = (state[6] + f) % SHA_MOD
	state[7] = (state[7] + g) % SHA_MOD
	state[8] = (state[8] + h) % SHA_MOD
end

local function shaBlock(data, offset, w, state)
	for index = 0, 15 do
		local b1, b2, b3, b4 = string.byte(data, offset + index * 4, offset + index * 4 + 3)
		w[index + 1] = bor(bor(bor(lshift(b1, 24), lshift(b2, 16)), lshift(b3, 8)), b4)
	end
	for index = 17, 64 do
		local x = w[index - 15]
		local y = w[index - 2]
		local s0 = bxor(bxor(rrotate(x, 7), rrotate(x, 18)), rshift(x, 3))
		local s1 = bxor(bxor(rrotate(y, 17), rrotate(y, 19)), rshift(y, 10))
		w[index] = (w[index - 16] + s0 + w[index - 7] + s1) % SHA_MOD
	end
	shaCompress(w, state)
end

local function shaHex(value)
	return string.format("%08x", value):upper()
end

local function pureSha256(data)
	local state = {
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
	}
	local length = #data
	local offset = 1
	local w = {}
	while offset + 63 <= length do
		shaBlock(data, offset, w, state)
		offset = offset + 64
	end

	local tail = string.sub(data, offset)
	local bitLength = length * 8
	local high = math.floor(bitLength / SHA_MOD)
	local low = bitLength % SHA_MOD
	local pad = (64 - ((#tail + 9) % 64)) % 64
	tail = tail .. "\128" .. string.rep("\0", pad) .. string.char(
		math.floor(high / 16777216) % 256,
		math.floor(high / 65536) % 256,
		math.floor(high / 256) % 256,
		high % 256,
		math.floor(low / 16777216) % 256,
		math.floor(low / 65536) % 256,
		math.floor(low / 256) % 256,
		low % 256
	)
	local tailOffset = 1
	while tailOffset <= #tail do
		shaBlock(tail, tailOffset, w, state)
		tailOffset = tailOffset + 64
	end

	return shaHex(state[1]) .. shaHex(state[2]) .. shaHex(state[3]) .. shaHex(state[4])
		.. shaHex(state[5]) .. shaHex(state[6]) .. shaHex(state[7]) .. shaHex(state[8])
end

local function sha256(data)
	return nativeSha256(data) or pureSha256(data)
end

-- keys are one line. pasted text sometimes carries a hash line or notes, so
-- keep only the first non-empty line instead of sending the whole blob.
local function firstLine(value)
	if type(value) ~= "string" then
		return nil
	end
	local line = value:match("^%s*([^\r\n]+)")
	return line and line:match("^%s*(.-)%s*$") or nil
end

local function isSha256(value)
	return type(value) == "string"
		and #value == 64
		and value:match("^[0-9a-fA-F]+$") ~= nil
end

-- accepts either a plaintext key or an already-cached hash and returns the
-- SHA-256 the server expects. this keeps the plaintext key off disk and out
-- of the request body.
local function credentialHash(value)
	if type(value) ~= "string" or value == "" then
		return nil
	end
	if isSha256(value) then
		return value:upper()
	end
	-- keys are short; use the pure implementation so the digest always matches
	-- the server even if the executor's crypt API has a different argument order.
	return pureSha256(value)
end

local function loadCachedKey()
	local cached = firstLine(genv.SLIMHUB_KEY)
	if cached and #cached >= 4 then
		genv.SLIMHUB_KEY = cached
		return cached
	end
	local ok, data = pcall(readfile, KEY_FILE)
	if ok then
		data = firstLine(data)
		if data and #data >= 4 then
			genv.SLIMHUB_KEY = data
			return data
		end
	end
	return nil
end

local function saveCachedKey(key)
	key = firstLine(key or "") or ""
	if key ~= "" and not isSha256(key) then
		key = sha256(key) or key
	end
	if isSha256(key) then
		key = key:upper()
	end
	genv.SLIMHUB_KEY = key
	pcall(writefile, KEY_FILE, key)
end

local function clearCachedKey()
	genv.SLIMHUB_KEY = nil
	pcall(delfile, KEY_FILE)
	if type(removefile) == "function" then
		pcall(removefile, KEY_FILE)
	end
end

local function promptForKey(message)
	local parent = (gethui and gethui())
		or (LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui"))
		or game:GetService("CoreGui")
	if not parent then
		return nil
	end
	local previous = parent:FindFirstChild("SLIMHUB_VAULT_PROMPT")
	if previous then
		previous:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "SLIMHUB_VAULT_PROMPT"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 999999
	gui.Parent = parent

	local card = Instance.new("Frame")
	card.Size = UDim2.fromOffset(380, 218)
	card.Position = UDim2.fromScale(0.5, 0.5)
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.BackgroundColor3 = Color3.fromRGB(9, 12, 9)
	card.BorderSizePixel = 0
	card.Parent = gui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 14)
	corner.Parent = card

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(42, 58, 41)
	stroke.Thickness = 1
	stroke.Parent = card

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, -28, 0, 28)
	title.Position = UDim2.fromOffset(18, 16)
	title.BackgroundTransparency = 1
	title.Text = "SLIMHUB VAULT"
	title.TextColor3 = Color3.fromRGB(182, 255, 60)
	title.TextSize = 18
	title.Font = Enum.Font.GothamBold
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Parent = card

	local close = Instance.new("TextButton")
	close.Size = UDim2.fromOffset(24, 24)
	close.Position = UDim2.new(1, -38, 0, 18)
	close.BackgroundTransparency = 1
	close.Text = "X"
	close.TextColor3 = Color3.fromRGB(138, 155, 136)
	close.TextSize = 14
	close.Font = Enum.Font.GothamBold
	close.Parent = card

	local note = Instance.new("TextLabel")
	note.Size = UDim2.new(1, -36, 0, 20)
	note.Position = UDim2.fromOffset(18, 48)
	note.BackgroundTransparency = 1
	note.Text = message or "enter your access key"
	note.TextColor3 = Color3.fromRGB(138, 155, 136)
	note.TextSize = 12
	note.Font = Enum.Font.Gotham
	note.TextXAlignment = Enum.TextXAlignment.Left
	note.TextWrapped = true
	note.Parent = card

	local box = Instance.new("TextBox")
	box.Size = UDim2.new(1, -36, 0, 38)
	box.Position = UDim2.fromOffset(18, 78)
	box.BackgroundColor3 = Color3.fromRGB(15, 20, 15)
	box.BorderSizePixel = 0
	box.Text = ""
	box.PlaceholderText = "SLIM-XXXX-XXXX-XXXX-XXXX"
	box.PlaceholderColor3 = Color3.fromRGB(70, 84, 70)
	box.TextColor3 = Color3.fromRGB(232, 245, 233)
	box.TextSize = 14
	box.Font = Enum.Font.Code
	box.ClearTextOnFocus = false
	box.Parent = card

	local boxCorner = Instance.new("UICorner")
	boxCorner.CornerRadius = UDim.new(0, 8)
	boxCorner.Parent = box
	local boxStroke = Instance.new("UIStroke")
	boxStroke.Color = Color3.fromRGB(42, 58, 41)
	boxStroke.Thickness = 1
	boxStroke.Parent = box

	local button = Instance.new("TextButton")
	button.Size = UDim2.new(1, -36, 0, 36)
	button.Position = UDim2.fromOffset(18, 128)
	button.BackgroundColor3 = Color3.fromRGB(182, 255, 60)
	button.BorderSizePixel = 0
	button.Text = "UNLOCK"
	button.TextColor3 = Color3.fromRGB(9, 12, 9)
	button.TextSize = 14
	button.Font = Enum.Font.GothamBold
	button.AutoButtonColor = true
	button.Parent = card

	local buttonCorner = Instance.new("UICorner")
	buttonCorner.CornerRadius = UDim.new(0, 8)
	buttonCorner.Parent = button

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -36, 0, 18)
	statusLabel.Position = UDim2.fromOffset(18, 176)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Text = "only the key hash is cached locally"
	statusLabel.TextColor3 = Color3.fromRGB(90, 105, 89)
	statusLabel.TextSize = 11
	statusLabel.Font = Enum.Font.Gotham
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.Parent = card

	local result
	local closed = false
	local function submit()
		local text = firstLine(box.Text)
		if not text or #text < 4 then
			statusLabel.Text = "enter a valid key"
			statusLabel.TextColor3 = Color3.fromRGB(255, 120, 120)
			return
		end
		result = text
		gui:Destroy()
	end

	button.MouseButton1Click:Connect(submit)
	box.FocusLost:Connect(function(enterPressed)
		if enterPressed then
			submit()
		end
	end)
	close.MouseButton1Click:Connect(function()
		closed = true
		gui:Destroy()
	end)

	task.defer(function()
		pcall(function()
			box:CaptureFocus()
		end)
	end)
	while result == nil and not closed and gui.Parent do
		task.wait(0.1)
	end
	if gui.Parent then
		gui:Destroy()
	end
	return result
end

local function authenticate(key)
	local keyHash = credentialHash(key)
	local fields = {
		place = place,
		user = user,
		job = job,
	}
	if keyHash then
		fields.keyHash = keyHash
	else
		fields.key = key or ""
	end
	local status, body = httpCall("/api/auth", fields)
	local data = decodeJson(body)
	if data and data.error and (status == 0 or status == 200) then
		if data.error == "key_required" or data.error == "invalid_key" then
			status = 401
		elseif data.error == "place_not_allowed" then
			status = 403
		elseif data.error == "rate_limited" then
			status = 429
		elseif data.error == "not_configured" then
			status = 503
		end
	end
	return status, data, body
end

local key = loadCachedKey()
local status, auth, raw
if key then
	status, auth, raw = authenticate(key)
	if status == 200 and auth and auth.token then
		saveCachedKey(key)
		banner(string.format("key accepted | expires in %ss", tostring(auth.ttl or 600)))
	elseif status == 0 then
		warnLine("vault unreachable - " .. tostring(raw))
		return
	elseif status == 403 or status == 503 or status == 429 then
		warnLine(auth and (auth.message or auth.error) or ("auth failed (" .. tostring(status) .. ")"))
		return
	end
end

if not (auth and auth.token) then
	if key then
		clearCachedKey()
		key = nil
	end
	if autoexec then
		warnLine("no valid cached key - run the loader manually once")
		return
	end
	local message = auth and (auth.message or auth.error) or nil
	local attempts = 0
	while attempts < 5 do
		attempts += 1
		local entered = promptForKey(message)
		if not entered then
			banner("cancelled")
			return
		end
		local nextStatus, nextAuth, nextRaw = authenticate(entered)
		if nextStatus == 200 and nextAuth and nextAuth.token then
			key = entered
			auth = nextAuth
			saveCachedKey(entered)
			banner(string.format("key accepted | expires in %ss", tostring(nextAuth.ttl or 600)))
			break
		end
		if nextStatus == 0 then
			warnLine("vault unreachable - " .. tostring(nextRaw))
			return
		end
		if nextStatus == 403 or nextStatus == 503 or nextStatus == 429 then
			warnLine(nextAuth and (nextAuth.message or nextAuth.error) or ("auth failed (" .. tostring(nextStatus) .. ")"))
			return
		end
		message = nextAuth and (nextAuth.message or nextAuth.error)
			or ("that key is not valid (" .. tostring(nextStatus) .. ")")
	end
	if not (auth and auth.token) then
		warnLine("too many attempts")
		return
	end
end

local function parseVaultResponse(body)
	if type(body) ~= "string" then
		return nil, "empty response"
	end
	local first, rest = body:match("^([^\n]*)\n(.*)$")
	if not first then
		return nil, "missing header"
	end
	first = first:gsub("\r$", "")
	local sha, bytes, _adler, build = first:match("^%-%-SLIMHUB%-VAULT (%x+) (%d+) (%x+) (%x+)$")
	if not sha then
		return nil, "bad header"
	end
	bytes = tonumber(bytes)
	if not bytes or #rest ~= bytes then
		return nil, string.format("size %d, expected %s", #rest, tostring(bytes))
	end
	local digest = sha256(rest)
	if digest ~= sha:upper() then
		-- a misbehaving executor hash must not break delivery; re-check with
		-- the pure implementation before rejecting the payload.
		digest = pureSha256(rest)
		if digest ~= sha:upper() then
			return nil, "sha256 mismatch"
		end
	end
	return rest, nil, build, sha
end

local function fetchScript(token)
	local callStatus, body = httpCall("/api/script", {
		token = token,
		place = place,
		user = user,
		job = job,
	})
	if callStatus == 0 then
		return nil, "network", nil, nil, callStatus
	end
	if callStatus ~= 200 then
		return nil, "http " .. tostring(callStatus), nil, nil, callStatus
	end
	if type(body) ~= "string" or (not body:find("\n", 1, true) and #body < 200) then
		return nil, tostring(body), nil, nil, callStatus
	end
	local script, err, build, sha = parseVaultResponse(body)
	if not script then
		return nil, err, nil, nil, callStatus
	end
	return script, nil, build, sha, callStatus
end

banner("fetching script")
local script, fetchErr, build, sha
for attempt = 1, 2 do
	local nextScript, nextErr, nextBuild, nextSha, nextStatus = fetchScript(auth.token)
	if nextScript then
		script, build, sha = nextScript, nextBuild, nextSha
		break
	end
	fetchErr = nextErr
	if attempt == 1 and (nextStatus == 401 or nextErr == "unauthorized" or nextErr == "token_binding_mismatch") then
		local nextStatus2, nextAuth = authenticate(key)
		if nextStatus2 == 200 and nextAuth and nextAuth.token then
			auth = nextAuth
		else
			break
		end
	elseif attempt == 1 and nextStatus == 0 then
		task.wait(0.6)
	else
		break
	end
end

if not script then
	warnLine("script fetch failed - " .. tostring(fetchErr))
	return
end

if genv.SLIMHUB_DRY_RUN then
	banner(string.format(
		"dry run ok | %d bytes | build %s | sha256 %s",
		#script,
		tostring(build),
		tostring(sha):sub(1, 12) .. "..."
	))
	return
end

-- the hub installs metatable hooks. running a second copy without unloading
-- the first can nest those hooks and break every Instance lookup in the
-- server, so ask the old panel to clean up first.
pcall(function()
	local oldPanel = genv.FF3Panel or _G.FF3Panel
	if type(oldPanel) == "table" and type(oldPanel.unload) == "function" then
		oldPanel.unload()
	end
	local oldHub = genv.RugballHub or _G.RugballHub
	if type(oldHub) == "table" and type(oldHub.stop) == "function" then
		oldHub.stop()
	end
end)
task.wait(0.3)

local compile = loadstring or genv.loadstring
if type(compile) ~= "function" then
	warnLine("this executor does not expose loadstring")
	return
end

local chunk, compileErr = compile(script, "=SLIMHUB_VAULT")
if not chunk then
	warnLine("compile failed - " .. tostring(compileErr))
	return
end

banner(string.format("running build %s | %d bytes | place %s", tostring(build), #script, place))
local ran, runErr = pcall(chunk)
if not ran then
	warnLine("runtime error - " .. tostring(runErr))
	return
end

if autoexec then
	genv.SLIMHUB_SERVED = game.JobId
end
