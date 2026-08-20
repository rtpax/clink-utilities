settings.add("rtpax.vcvars", true, "Apply vcvars environment changes on startup")
settings.add("rtpax.vcvars_path", "", "Path to vcvars64.bat (empty means auto-detect)")
settings.add("rtpax.vcvars_args", "", "Arguments to pass to vcvars64.bat")
settings.add("rtpax.vcvars_applied_check", "anchored", "List repeat detection: anchored or contains", "Anchored means the list must start and end with the prefix/suffix; contains means the list may contain the prefix/suffix anywhere.")

-- vcvars64.bat is relatively slow.  Record exact changes and reusable
-- prepend/append transformations.  A later shell needs to match only the
-- exact inputs; list transformations preserve its current value.

local cache_header = "RTPAX_VCVARS_CACHE_V4"
local success_marker = "__RTPAX_VCVARS_SUCCEEDED_7F0C4D92__"

local function warn(message)
	io.stderr:write("env_patch.lua: " .. message .. "\n")
end

local local_app_data = clink.get_env("LOCALAPPDATA")
local cache_directory = local_app_data and (local_app_data .. "\\clink\\envcache") or nil

local function file_exists(filename)
	return os.isfile(filename)
end

local function read_first_line(command)
	local pipe = io.popen(command)
	if not pipe then
		return nil
	end

	local result
	for line in pipe:lines() do
		line = line:gsub("\r$", "")
		if line ~= "" then
			result = line
			break
		end
	end
	pipe:close()
	return result
end

local hex_decode

local function find_vcvars64(vcvars_args, cache_paths)
	local configured = settings.get("rtpax.vcvars_path")
	if configured and configured ~= "" then
		if file_exists(configured) then
			return configured
		end
		return nil, "rtpax.vcvars_path does not exist: " .. configured
	end

	-- A cache records the auto-detected path which produced it.  Reuse that
	-- path while it still exists, rather than launching where.exe or vswhere.exe
	-- on every cache hit.
	for _, cache_path in ipairs(cache_paths) do
		local file = io.open(cache_path, "rb")
		if file then
			local header = file:read("*l")
			local encoded_path = file:read("*l")
			local encoded_args = file:read("*l")
			file:close()
			if header then header = header:gsub("\r$", "") end
			if encoded_path then encoded_path = encoded_path:gsub("\r$", "") end
			if encoded_args then encoded_args = encoded_args:gsub("\r$", "") end
			local cached_path = encoded_path and hex_decode(encoded_path)
			local cached_args = encoded_args and hex_decode(encoded_args)
			if header == cache_header and cached_args == vcvars_args and
				cached_path and file_exists(cached_path) then
				return cached_path
			end
		end
	end

	local from_path = read_first_line("where.exe vcvars64.bat 2>nul")
	if from_path and file_exists(from_path) then
		return from_path
	end

	local program_files_x86 = clink.get_env("ProgramFiles(x86)")
	if program_files_x86 then
		local vswhere = program_files_x86 .. "\\Microsoft Visual Studio\\Installer\\vswhere.exe"
		if file_exists(vswhere) then
			local command = '"' .. vswhere .. '" -latest -products * ' ..
				'-requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 ' ..
				'-property installationPath 2>nul'
			local install_path = read_first_line(command)
			if install_path then
				local candidate = install_path .. "\\VC\\Auxiliary\\Build\\vcvars64.bat"
				if file_exists(candidate) then
					return candidate
				end
			end
		end
	end

	return nil, "could not find vcvars64.bat; set rtpax.vcvars_path explicitly"
end

local function hex_encode(value)
	return (value:gsub(".", function(character)
		return string.format("%02X", string.byte(character))
	end))
end

hex_decode = function(value)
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

	local pipe = io.popen(command or "set")
	if not pipe then
		return nil
	end

	local environment = {}
	local succeeded = command == nil
	for line in pipe:lines() do
		line = line:gsub("\r$", "")
		if line == success_marker then
			succeeded = true
		else
			local name, value = line:match("^([^=]+)=(.*)$")
			if name then
				environment[name:lower()] = { name = name, value = value }
			end
		end
	end
	pipe:close()

	if not succeeded then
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

local function cache_path_for(environment, input_names, vcvars_path, vcvars_args)
	local source_checksum = checksum_parts({ vcvars_path:lower(), vcvars_args })
	return cache_directory .. "\\" .. source_checksum .. "." ..
		environment_checksum(environment, input_names) .. ".env.cache"
end

local function read_cache(cache_path, vcvars_path, vcvars_args)
	local file = io.open(cache_path, "rb")
	if not file then
		return nil
	end

	local header = file:read("*l")
	if not header or header:gsub("\r$", "") ~= cache_header then
		file:close()
		return nil
	end

	local encoded_path = file:read("*l")
	local encoded_args = file:read("*l")
	if encoded_path then encoded_path = encoded_path:gsub("\r$", "") end
	if encoded_args then encoded_args = encoded_args:gsub("\r$", "") end
	if not encoded_path or not encoded_args or
		hex_decode(encoded_path) ~= vcvars_path or hex_decode(encoded_args) ~= vcvars_args then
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

local function read_caches(vcvars_path, vcvars_args, cache_paths)
	local caches = {}
	for _, cache_path in ipairs(cache_paths) do
		local changes = read_cache(cache_path, vcvars_path, vcvars_args)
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

local function vcvars_is_already_applied(changes, environment, check_mode)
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

local function apply_changes(changes, check_mode)
	for _, change in ipairs(changes) do
		if change.kind == "list" then
			local value = clink.get_env(change.name)
			if not list_transform_is_applied(change, value, check_mode) then
				os.setenv(change.name, change.prefix .. value .. change.suffix)
			end
		else
			os.setenv(change.name, change.after)
		end
	end
end

local function unique_suffix()
	return tostring({}):gsub("[^%w]", "")
end

local function capture_vcvars_environment(vcvars_path, vcvars_args)
	local runner = cache_directory .. "\\vcvars64.run." .. unique_suffix() .. ".cmd"
	local file = io.open(runner, "wb")
	if not file then
		return nil, "could not create temporary vcvars runner"
	end

	file:write("@echo off\r\n")
	file:write('call "' .. vcvars_path:gsub('"', '""') .. '"')
	if vcvars_args ~= "" then
		file:write(" " .. vcvars_args)
	end
	file:write(" >nul 2>&1\r\n")
	file:write("if errorlevel 1 exit /b 1\r\n")
	file:write("echo " .. success_marker .. "\r\n")
	file:write("set\r\n")
	file:close()

	local environment = snapshot_environment('cmd.exe /d /q /c call "' .. runner .. '" 2>nul')
	os.remove(runner)
	if not environment then
		return nil, "vcvars64.bat failed"
	end
	return environment
end

local function calculate_changes(before, after)
	local names = {}
	for name in pairs(before) do names[name] = true end
	for name in pairs(after) do names[name] = true end

	local changes = {}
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

local function write_cache(cache_path, vcvars_path, vcvars_args, changes)
	local temporary = cache_path .. ".tmp." .. unique_suffix()
	local file = io.open(temporary, "wb")
	if not file then
		return false
	end

	file:write(cache_header, "\r\n")
	file:write(hex_encode(vcvars_path), "\r\n")
	file:write(hex_encode(vcvars_args), "\r\n")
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
	if not settings.get("rtpax.vcvars") or _G.rtpax_vcvars_applied then
		return
	end
	_G.rtpax_vcvars_applied = true
	if not cache_directory then
		warn("LOCALAPPDATA is not set")
		return
	end
	os.mkdir(cache_directory)

	local vcvars_args = settings.get("rtpax.vcvars_args") or ""
	local cache_paths = find_cache_paths()
	local vcvars_path, find_error = find_vcvars64(vcvars_args, cache_paths)
	if not vcvars_path then
		warn(find_error)
		return
	end
	local applied_check = (settings.get("rtpax.vcvars_applied_check") or "anchored"):lower()
	if applied_check ~= "anchored" and applied_check ~= "contains" then
		warn("rtpax.vcvars_applied_check must be 'anchored' or 'contains'; using 'anchored'")
		applied_check = "anchored"
	end

	local caches = read_caches(vcvars_path, vcvars_args, cache_paths)
	local cached_environment = snapshot_cache_environment(caches)
	for _, changes in ipairs(caches) do
		if vcvars_is_already_applied(changes, cached_environment, applied_check) then
			return
		end
	end
	for _, changes in ipairs(caches) do
		if cache_is_applicable(changes, cached_environment) then
			apply_changes(changes, applied_check)
			return
		end
	end

	-- A full snapshot is needed only to calculate a new cache entry.  Cache-hit
	-- startup reads just the variables referenced by the existing entries.
	local before = snapshot_environment()
	if not before then
		warn("could not read the environment")
		return
	end

	local after, capture_error = capture_vcvars_environment(vcvars_path, vcvars_args)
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
	local cache_path = cache_path_for(before, input_names, vcvars_path, vcvars_args)
	apply_changes(changes, applied_check)
	if not write_cache(cache_path, vcvars_path, vcvars_args, changes) then
		warn("could not write " .. cache_path)
	end
end

-- Clink loads every Lua script in a temporary process whenever `clink set` is
-- run so custom settings can be discovered.  Only perform startup work in an
-- actual interactive Clink session.
clink.onbeginedit(initialize)

-- initialize()