--[[
	SLIMHUB VAULT - private loader

	The hub is never public: this loader asks the vault for a short-lived
	token, uses it to fetch the sealed hub, verifies the response, and only
	then compiles it. Reading this file does not reveal the hub source.

	The first run asks for an access key. The key is cached in
	getgenv().SLIMHUB_KEY and in slimhub.key so queue_on_teleport runs do not
	prompt again. The loader contains no signing secret; a leaked loader still
	needs a valid key, and every token is bound to one place, user, and job.

	Developer overrides:
		getgenv().SLIMHUB_VAULT   = "http://127.0.0.1:8787"
		getgenv().SLIMHUB_KEY     = "your-access-key"
		getgenv().SLIMHUB_DRY_RUN = true
]]

local VAULT = "https://slimhub-vault.vercel.app"
local TAG = "[SLIMHUB]"
local KEY_FILE = "slimhub.key"

local genv = (getgenv and getgenv()) or _G
if type(genv.SLIMHUB_VAULT) == "string" and genv.SLIMHUB_VAULT ~= "" then
	VAULT = genv.SLIMHUB_VAULT
end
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

local function sha256(data)
	local lib = genv.crypt
	if type(lib) ~= "table" and type(crypt) == "table" then
		lib = crypt
	end
	if type(lib) == "table" and type(lib.hash) == "function" then
		local ok, digest = pcall(lib.hash, data, "sha256")
		if ok and type(digest) == "string" and #digest == 64 then
			return digest:upper()
		end
	end
	local syn = genv.syn
	if type(syn) == "table" then
		local synCrypt = syn.crypt
		if type(synCrypt) == "table" and type(synCrypt.hash) == "function" then
			local ok, digest = pcall(synCrypt.hash, data, "sha256")
			if ok and type(digest) == "string" and #digest == 64 then
				return digest:upper()
			end
		end
	end
	return nil
end

local function adler32(data)
	local a, b = 1, 0
	local index, length = 1, #data
	while index <= length do
		local stop = math.min(index + 4095, length)
		for byteIndex = index, stop do
			a = a + data:byte(byteIndex)
			b = b + a
		end
		a = a % 65521
		b = b % 65521
		index = stop + 1
	end
	return string.format("%08x", (b % 65521) * 65536 + (a % 65521)):upper()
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
	statusLabel.Text = "the key is cached on this executor"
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
	local status, body = httpCall("/api/auth", {
		key = key or "",
		place = place,
		user = user,
		job = job,
	})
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
	local sha, bytes, adler, build = first:match("^%-%-SLIMHUB%-VAULT (%x+) (%d+) (%x+) (%x+)$")
	if not sha then
		return nil, "bad header"
	end
	bytes = tonumber(bytes)
	if not bytes or #rest ~= bytes then
		return nil, string.format("size %d, expected %s", #rest, tostring(bytes))
	end
	local digest = sha256(rest)
	if digest then
		if digest ~= sha:upper() then
			return nil, "sha256 mismatch"
		end
	else
		local sum = adler32(rest)
		if sum ~= adler:upper() then
			return nil, "adler32 mismatch"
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
