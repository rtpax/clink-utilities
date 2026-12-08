settings.add("rtpax.env_patch_command", "", "Setup command whose environment changes are cached",
	"Runs only when there is no valid cache; otherwise its cached changes are reapplied. Empty disables this.")
settings.add("rtpax.env_patch_applied_check", { "anchored", "contains", "disabled" }, "How to detect an already-applied patch",
	"For shells that did not inherit this command's patch. anchored: list entries are found\n"
	.. "at the start or end. contains: found anywhere. disabled: always apply.")

-- Setup commands can be slow.  Record exact changes and reusable
-- prepend/append transformations.  A later shell needs to match only the
-- exact inputs; list transformations preserve its current value.

local cache_header = "RTPAX_ENV_PATCH_CACHE_V5"
local success_marker = "__RTPAX_ENV_PATCH_SUCCEEDED_7F0C4D92__"
local applied_marker = "RTPAX_ENV_PATCH_APPLIED"

local function warn(message)
	io.stderr:write("env_patch.lua: " .. message .. "\n")
end

local local_app_data = clink.get_env("LOCALAPPDATA")
local cache_directory = local_app_data and (local_app_data .. "\\clink\\envcache") or nil

local function hex_encode(value)
	return (value:gsub(".", function(character)
		return string.format("%02X", string.byte(character))
	end))
end

local function hex_decode(value)
	if #value % 2 ~= 0 or value:find("[^0-9A-Fa-f]") then
		return nil
	end
	return (value:gsub("..", function(pair)
		return string.char(tonumber(pair, 16))
	end))
end

local function snapshot_environment(command)
	if not command then
		local environment = {}
		for _, name in ipairs(os.getenvnames()) do
			-- CMD's `set` output cannot represent its internal per-drive names
			-- (such as =C:), so preserve the previous snapshot semantics.
			if name:sub(1, 1) ~= "=" then
				local value = os.getenv(name)
				if value ~= nil then
					environment[name:lower()] = { name = name, value = value }
				end
			end
		end
		return environment
	end

	local pipe = io.popen(command)
	if not pipe then
		return nil
	end

	local environment = {}
	local succeeded = false
	for line in pipe:lines() do
		line = line:gsub("\r$", "")
		if line == success_marker then
			succeeded = true
		elseif succeeded then
			local name, value = line:match("^([^=]+)=(.*)$")
			if name then
				environment[name:lower()] = { name = name, value = value }
			end
		end
	end
	local ok = pipe:close()

	if not succeeded or not ok then
		return nil
	end
	return environment
end

local function checksum_parts(parts)
	local checksum = 0
	local function add(text)
		for index = 1, #text do
			checksum = (checksum * 65599 + text:byte(index)) % 4294967296
		end
		checksum = (checksum * 65599) % 4294967296
	end

	for _, part in ipairs(parts) do
		add(part)
	end
	return string.format("%08x", checksum)
end

local function environment_checksum(environment, input_names)
	local parts = {}
	for _, name in ipairs(input_names) do
		local entry = environment[name]
		parts[#parts + 1] = name
		parts[#parts + 1] = entry and "1" or "0"
		parts[#parts + 1] = entry and entry.value or ""
	end
	return checksum_parts(parts)
end

local function cache_path_for(environment, input_names, command)
	local source_checksum = checksum_parts({ command })
	return cache_directory .. "\\" .. source_checksum .. "." ..
		environment_checksum(environment, input_names) .. ".env.cache"
end

local function read_cache(cache_path, command)
	local file = io.open(cache_path, "rb")
	if not file then
		return nil
	end

	local header = file:read("*l")
	if not header or header:gsub("\r$", "") ~= cache_header then
		file:close()
		return nil
	end

	local encoded_command = file:read("*l")
	if encoded_command then encoded_command = encoded_command:gsub("\r$", "") end
	if not encoded_command or hex_decode(encoded_command) ~= command then
		file:close()
		return nil
	end

	local changes = {}
	local names = {}
	for line in file:lines() do
		line = line:gsub("\r$", "")
		local encoded_name, encoded_prefix, encoded_suffix =
			line:match("^L\t([^\t]*)\t([^\t]*)\t(.*)$")
		if encoded_name then
			local name = hex_decode(encoded_name)
			local prefix = hex_decode(encoded_prefix)
			local suffix = hex_decode(encoded_suffix)
			local key = name and name:lower()
			if not name or not prefix or not suffix or names[key] or
				(prefix == "" and suffix == "") then
				file:close()
				return nil
			end
			names[key] = true
			changes[#changes + 1] = {
				kind = "list",
				name = name,
				prefix = prefix,
				suffix = suffix,
			}
		else
			local before_present, encoded_before, after_present, encoded_after
			encoded_name, before_present, encoded_before, after_present, encoded_after =
				line:match("^V\t([^\t]*)\t([01])\t([^\t]*)\t([01])\t(.*)$")
			local name = encoded_name and hex_decode(encoded_name)
			local before = encoded_before and hex_decode(encoded_before)
			local after = encoded_after and hex_decode(encoded_after)
			local key = name and name:lower()
			if not name or not before or not after or names[key] then
				file:close()
				return nil
			end
			names[key] = true
			changes[#changes + 1] = {
				kind = "exact",
				name = name,
				before = before_present == "1" and before or nil,
				after = after_present == "1" and after or nil,
			}
		end
	end
	file:close()
	if names[applied_marker:lower()] then
		return nil
	end
	return changes
end

local function find_cache_paths()
	local paths = {}
	local finder = os.findfiles(cache_directory .. "\\*.env.cache", false, {
		files = true,
		dirs = false,
		hidden = true,
		system = false,
		dirsuffix = false,
	})
	if not finder then
		return paths
	end
	while true do
		local filename = finder:next()
		if not filename then
			break
		end
		paths[#paths + 1] = cache_directory .. "\\" .. filename
	end
	finder:close()
	table.sort(paths)
	return paths
end

local function read_caches(command, cache_paths)
	local caches = {}
	for _, cache_path in ipairs(cache_paths) do
		local changes = read_cache(cache_path, command)
		if changes then
			caches[#caches + 1] = changes
		end
	end
	return caches
end

local function snapshot_cache_environment(caches)
	local environment = {}
	local seen = {}
	for _, changes in ipairs(caches) do
		for _, change in ipairs(changes) do
			local key = change.name:lower()
			if not seen[key] then
				seen[key] = true
				local value = os.getenv(change.name)
				if value ~= nil then
					environment[key] = { name = change.name, value = value }
				end
			end
		end
	end
	return environment
end

local function list_transform_is_applied(change, value, check_mode)
	if not value or value == "" or #value < #change.prefix + #change.suffix then
		return false
	end
	local folded_value = value:lower()
	local folded_prefix = change.prefix:lower()
	local folded_suffix = change.suffix:lower()
	if check_mode == "contains" then
		if change.prefix ~= "" and not folded_value:find(folded_prefix, 1, true) then
			return false
		end
		if change.suffix ~= "" and not folded_value:find(folded_suffix, 1, true) then
			return false
		end
	else
		if change.prefix ~= "" and
			folded_value:sub(1, #change.prefix) ~= folded_prefix then
			return false
		end
		if change.suffix ~= "" and
			folded_value:sub(-#change.suffix) ~= folded_suffix then
			return false
		end
	end
	return #value > #change.prefix + #change.suffix
end

local function cache_is_applicable(changes, environment)
	for _, change in ipairs(changes) do
		local entry = environment[change.name:lower()]
		local value = entry and entry.value or nil
		if change.kind == "list" then
			if not value or value == "" then
				return false
			end
		elseif value ~= change.before then
			return false
		end
	end
	return true
end

local function patch_is_already_applied(changes, environment, check_mode)
	if check_mode == "disabled" then
		return false
	end
	for _, change in ipairs(changes) do
		local entry = environment[change.name:lower()]
		local value = entry and entry.value or nil
		if change.kind == "list" then
			if not list_transform_is_applied(change, value, check_mode) then
				return false
			end
		elseif value ~= change.after then
			return false
		end
	end
	return true
end

-- The marker records which command's patch an environment carries, so shells
-- that inherit it skip setup for that command.  Older versions set it to "1".
local legacy_marker = "1"

local function marker_for(command)
	return checksum_parts({ command })
end

local function mark_environment_patched(command)
	local value = marker_for(command)
	if clink.get_env(applied_marker) == value then
		return true
	end
	if not os.setenv(applied_marker, value) then
		warn("could not set " .. applied_marker .. "; cannot safely track the patched environment")
		return false
	end
	return true
end

-- CMD's bare `set` lists a snapshot of the environment that CMD refreshes only
-- between commands, and this script patches after the first prompt's refresh.
-- When the patch changed anything, run one blank command line (invisible, and
-- ignored by onendedit handlers that skip blank lines) to refresh it.
local refresh_pending = false

local function apply_changes(changes, check_mode, command)
	if not mark_environment_patched(command) then
		return false
	end
	if #changes > 0 then refresh_pending = true end
	for _, change in ipairs(changes) do
		if change.kind == "list" then
			local value = clink.get_env(change.name)
			if check_mode == "disabled" or
				not list_transform_is_applied(change, value, check_mode) then
				os.setenv(change.name, change.prefix .. value .. change.suffix)
			end
		else
			os.setenv(change.name, change.after)
		end
	end
	return true
end

local function unique_suffix()
	return tostring({}):gsub("[^%w]", "")
end

local function capture_command_environment(command)
	local runner = cache_directory .. "\\env_patch.run." .. unique_suffix() .. ".cmd"
	local errors = runner .. ".stderr"
	local file = io.open(runner, "wb")
	if not file then
		return nil, "could not create temporary environment patch runner"
	end

	file:write("@echo off\r\n")
	-- Redirect the whole subroutine, not just the last part of a compound command.
	file:write('call :env_patch_command >nul 2>"' .. errors .. '"\r\n')
	file:write("if errorlevel 1 exit /b 1\r\n")
	file:write("if not errorlevel 0 exit /b 1\r\n")
	file:write("echo " .. success_marker .. "\r\n")
	file:write("set\r\n")
	file:write("exit /b 0\r\n")
	file:write(":env_patch_command\r\n")
	file:write("call " .. command .. "\r\n")
	file:write("exit /b\r\n")
	file:close()

	local environment = snapshot_environment('cmd.exe /d /q /c call "' .. runner .. '" 2>nul')
	local diagnostics = io.open(errors, "rb")
	local details = diagnostics and diagnostics:read("*a") or ""
	if diagnostics then diagnostics:close() end
	os.remove(runner)
	os.remove(errors)
	if not environment then
		return nil, "environment patch command failed: " .. command ..
			(details ~= "" and ("\n" .. details:gsub("%s+$", "")) or "")
	end
	return environment
end

local function calculate_changes(before, after)
	local names = {}
	for name in pairs(before) do names[name] = true end
	for name in pairs(after) do names[name] = true end
	names[applied_marker:lower()] = nil

	local changes = {}
	-- Open issue: semicolons and case-insensitive matching do not imply that
	-- an arbitrary variable is a path list.  Repeat detection does not fix this.
	local function find_list_transform(old_value, new_value)
		if not old_value or old_value == "" or not new_value then
			return nil
		end

		local folded_old = old_value:lower()
		local folded_new = new_value:lower()
		local found_prefix, found_suffix
		local start = 1
		while true do
			local first, last = folded_new:find(folded_old, start, true)
			if not first then break end
			local prefix = new_value:sub(1, first - 1)
			local suffix = new_value:sub(last + 1)
			local prefix_boundary = prefix == "" or prefix:sub(-1) == ";"
			local suffix_boundary = suffix == "" or suffix:sub(1, 1) == ";"
			if prefix_boundary and suffix_boundary and (prefix ~= "" or suffix ~= "") then
				-- More than one valid occurrence would bake the original value into
				-- the prefix or suffix, so retain exact-value behavior in that case.
				if found_prefix then return nil end
				found_prefix, found_suffix = prefix, suffix
			end
			start = first + 1
		end
		return found_prefix, found_suffix
	end

	for key in pairs(names) do
		local old = before[key]
		local new = after[key]
		local old_value = old and old.value or nil
		local new_value = new and new.value or nil
		if old_value ~= new_value then
			local name = (new and new.name) or old.name
			local prefix, suffix = find_list_transform(old_value, new_value)
			if prefix then
				changes[#changes + 1] = {
					kind = "list",
					name = name,
					prefix = prefix,
					suffix = suffix,
				}
			else
				changes[#changes + 1] = {
					kind = "exact",
					name = name,
					before = old_value,
					after = new_value,
				}
			end
		end
	end
	table.sort(changes, function(left, right)
		return left.name:lower() < right.name:lower()
	end)
	return changes
end

local function write_cache(cache_path, command, changes)
	local temporary = cache_path .. ".tmp." .. unique_suffix()
	local file = io.open(temporary, "wb")
	if not file then
		return false
	end

	file:write(cache_header, "\r\n")
	file:write(hex_encode(command), "\r\n")
	for _, change in ipairs(changes) do
		if change.kind == "list" then
			file:write(
				"L\t", hex_encode(change.name),
				"\t", hex_encode(change.prefix),
				"\t", hex_encode(change.suffix), "\r\n"
			)
		else
			file:write(
				"V\t", hex_encode(change.name),
				"\t", change.before == nil and "0" or "1",
				"\t", hex_encode(change.before or ""),
				"\t", change.after == nil and "0" or "1",
				"\t", hex_encode(change.after or ""), "\r\n"
			)
		end
	end
	file:close()

	os.remove(cache_path)
	if not os.rename(temporary, cache_path) then
		os.remove(temporary)
		return false
	end
	return true
end

local function initialize()
	local command = settings.get("rtpax.env_patch_command") or ""
	if not command:find("%S") or _G.rtpax_env_patch_applied then
		return
	end
	_G.rtpax_env_patch_applied = true
	if command:find("[\r\n%z]") then
		warn("rtpax.env_patch_command must be a single CMD command line")
		return
	end
	local applied_check = (settings.get("rtpax.env_patch_applied_check") or "anchored"):lower()
	if applied_check ~= "anchored" and applied_check ~= "contains" and applied_check ~= "disabled" then
		warn("rtpax.env_patch_applied_check must be 'anchored', 'contains', or 'disabled'; using 'anchored'")
		applied_check = "anchored"
	end
	-- An inherited patch for this command (or from an older version, which did
	-- not record the command) is already in place, even if other tools have
	-- since edited the variables it set.
	local marker = clink.get_env(applied_marker)
	if marker == marker_for(command) or marker == legacy_marker then
		return
	end
	if not cache_directory then
		warn("LOCALAPPDATA is not set")
		return
	end
	os.mkdir(cache_directory)

	local cache_paths = find_cache_paths()
	local caches = read_caches(command, cache_paths)
	local cached_environment = snapshot_cache_environment(caches)
	for _, changes in ipairs(caches) do
		if patch_is_already_applied(changes, cached_environment, applied_check) then
			mark_environment_patched(command)
			return
		end
	end
	for _, changes in ipairs(caches) do
		if cache_is_applicable(changes, cached_environment) then
			apply_changes(changes, applied_check, command)
			return
		end
	end

	-- This shell inherited a patch for a different command.  A capture here
	-- could omit changes that are already present in the parent.
	if marker and marker ~= "" then
		warn("this shell inherited an environment patch for a different command, so the patch for " ..
			"rtpax.env_patch_command cannot be captured here; start a fresh shell that has not inherited a patch")
		return
	end

	-- A full snapshot is needed only to calculate a new cache entry.  Cache-hit
	-- startup reads just the variables referenced by the existing entries.
	local before = snapshot_environment()
	if not before then
		warn("could not read the environment")
		return
	end

	local after, capture_error = capture_command_environment(command)
	if not after then
		warn(capture_error or "could not read the environment")
		return
	end

	local changes = calculate_changes(before, after)
	local input_names = {}
	for _, change in ipairs(changes) do
		if change.kind == "exact" then
			input_names[#input_names + 1] = change.name:lower()
		end
	end
	local cache_path = cache_path_for(before, input_names, command)
	if not apply_changes(changes, applied_check, command) then
		return
	end
	if not write_cache(cache_path, command, changes) then
		warn("could not write " .. cache_path)
	end
end

local function clear_cache(all)
	if not cache_directory then
		warn("LOCALAPPDATA is not set")
		return
	end
	local command = settings.get("rtpax.env_patch_command") or ""
	if not all and not command:find("%S") then
		warn("rtpax.env_patch_command is empty; use env_patch clear-cache --all")
		return
	end

	local removed, failed = 0, 0
	for _, cache_path in ipairs(find_cache_paths()) do
		local matches = all
		if not all then
			local file, message = io.open(cache_path, "rb")
			if file then
				local header = file:read("*l")
				local encoded_command = file:read("*l")
				file:close()
				matches = header and header:gsub("\r$", "") == cache_header and
					encoded_command and hex_decode(encoded_command:gsub("\r$", "")) == command
			else
				warn("could not read " .. cache_path .. ": " .. tostring(message))
				failed = failed + 1
			end
		end
		if matches then
			local ok, message = os.remove(cache_path)
			if ok then
				removed = removed + 1
			else
				warn("could not remove " .. cache_path .. ": " .. tostring(message))
				failed = failed + 1
			end
		end
	end
	local summary = "cleared " .. removed .. " cache file(s)"
	if failed > 0 then
		warn(summary .. "; " .. failed .. " file(s) could not be processed")
	else
		clink.print("env_patch: " .. summary)
	end
end

clink.onfilterinput(function(line)
	local name, arguments = line:match("^%s*(%S+)%s*(.-)%s*$")
	if not name or name:lower() ~= "env_patch" then
		return
	end
	if arguments == "clear-cache" then
		clear_cache(false)
	elseif arguments:match("^clear%-cache%s+%-%-all$") then
		clear_cache(true)
	else
		warn("usage: env_patch clear-cache [--all] (standalone interactive command)")
	end
	return "", false
end)

clink.argmatcher("env_patch"):addarg({ "clear-cache" }):addflags("--all"):nofiles()

-- Clink loads every Lua script in a temporary process whenever `clink set` is
-- run so custom settings can be discovered.  Only perform startup work in an
-- actual interactive Clink session.
clink.onbeginedit(initialize)

if clink.onprovideline then
	clink.onprovideline(function()
		if refresh_pending then
			refresh_pending = false
			return " "
		end
	end)
	-- Any command line refreshes the snapshot too, for example when another
	-- script's onprovideline line runs first.
	clink.onendedit(function() refresh_pending = false end)
end