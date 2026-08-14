settings.add("rtpax.vcvars", true, "Apply vcvars environment changes on startup")
settings.add("rtpax.vcvars_path", "", "Path to vcvars64.bat (empty means auto-detect)")
settings.add("rtpax.vcvars_args", "", "Arguments to pass to vcvars64.bat")

-- vcvars64.bat is relatively slow.  Record both sides of every environment
-- change that it makes.  A later shell can use the cached result only when
-- all of those variables still have exactly the same input values.

local cache_header = "RTPAX_VCVARS_CACHE_V3"
local inputs_header = "RTPAX_VCVARS_INPUTS_V1"
local success_marker = "__RTPAX_VCVARS_SUCCEEDED_7F0C4D92__"

local function warn(message)
	io.stderr:write("env_patch.lua: " .. message .. "\n")
end

local local_app_data = clink.get_env("LOCALAPPDATA")
local cache_directory = local_app_data and (local_app_data .. "\\clink\\envcache") or nil

local function file_exists(filename)
	local file = io.open(filename, "rb")
	if not file then
		return false
	end
	file:close()
	return true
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

local function find_vcvars64()
	local configured = settings.get("rtpax.vcvars_path")
	if configured and configured ~= "" then
		if file_exists(configured) then
			return configured
		end
		return nil, "rtpax.vcvars_path does not exist: " .. configured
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

local function hex_decode(value)
	if #value % 2 ~= 0 or value:find("[^0-9A-Fa-f]") then
		return nil
	end
	return (value:gsub("..", function(pair)
		return string.char(tonumber(pair, 16))
	end))
end

local function snapshot_environment(command)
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

local function inputs_path_for(vcvars_path, vcvars_args)
	local checksum = checksum_parts({ vcvars_path:lower(), vcvars_args })
	return cache_directory .. "\\" .. checksum .. ".inputs"
end

local function cache_path_for(environment, input_names)
	return cache_directory .. "\\" .. environment_checksum(environment, input_names) .. ".env.cache"
end

local function read_inputs(vcvars_path, vcvars_args)
	local file = io.open(inputs_path_for(vcvars_path, vcvars_args), "rb")
	if not file then
		return nil
	end

	local header = file:read("*l")
	local encoded_path = file:read("*l")
	local encoded_args = file:read("*l")
	if header then header = header:gsub("\r$", "") end
	if encoded_path then encoded_path = encoded_path:gsub("\r$", "") end
	if encoded_args then encoded_args = encoded_args:gsub("\r$", "") end
	if header ~= inputs_header or not encoded_path or not encoded_args or
		hex_decode(encoded_path) ~= vcvars_path or hex_decode(encoded_args) ~= vcvars_args then
		file:close()
		return nil
	end

	local names = {}
	for line in file:lines() do
		local name = hex_decode(line:gsub("\r$", ""))
		if not name then
			file:close()
			return nil
		end
		names[#names + 1] = name
	end
	file:close()
	return names
end

local function read_cache(cache_path, vcvars_path, vcvars_args, input_names)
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
	for line in file:lines() do
		line = line:gsub("\r$", "")
		local encoded_name, before_present, encoded_before, after_present, encoded_after =
			line:match("^V\t([^\t]*)\t([01])\t([^\t]*)\t([01])\t(.*)$")
		local name = encoded_name and hex_decode(encoded_name)
		local before = encoded_before and hex_decode(encoded_before)
		local after = encoded_after and hex_decode(encoded_after)
		if not name or not before or not after then
			file:close()
			return nil
		end
		changes[#changes + 1] = {
			name = name,
			before = before_present == "1" and before or nil,
			after = after_present == "1" and after or nil,
		}
	end
	file:close()
	if #changes ~= #input_names then
		return nil
	end
	for index, change in ipairs(changes) do
		if change.name:lower() ~= input_names[index] then return nil end
	end
	return changes
end

local function cache_matches(changes, environment, field)
	for _, change in ipairs(changes) do
		local entry = environment[change.name:lower()]
		local value = entry and entry.value or nil
		if value ~= change[field] then
			return false
		end
	end
	return true
end

local function cache_is_applicable(changes, environment)
	return cache_matches(changes, environment, "before")
end

local function cache_is_already_applied(changes, environment)
	return cache_matches(changes, environment, "after")
end

local function apply_changes(changes)
	for _, change in ipairs(changes) do
		os.setenv(change.name, change.after)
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
	for key in pairs(names) do
		local old = before[key]
		local new = after[key]
		local old_value = old and old.value or nil
		local new_value = new and new.value or nil
		if old_value ~= new_value then
			changes[#changes + 1] = {
				name = (new and new.name) or old.name,
				before = old_value,
				after = new_value,
			}
		end
	end
	table.sort(changes, function(left, right)
		return left.name:lower() < right.name:lower()
	end)
	return changes
end

local function write_inputs(vcvars_path, vcvars_args, input_names)
	local inputs_path = inputs_path_for(vcvars_path, vcvars_args)
	local temporary = inputs_path .. ".tmp." .. unique_suffix()
	local file = io.open(temporary, "wb")
	if not file then
		return false
	end

	file:write(inputs_header, "\r\n")
	file:write(hex_encode(vcvars_path), "\r\n")
	file:write(hex_encode(vcvars_args), "\r\n")
	for _, name in ipairs(input_names) do
		file:write(hex_encode(name), "\r\n")
	end
	file:close()

	os.remove(inputs_path)
	if not os.rename(temporary, inputs_path) then
		os.remove(temporary)
		return false
	end
	return true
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
		file:write(
			"V\t", hex_encode(change.name),
			"\t", change.before == nil and "0" or "1",
			"\t", hex_encode(change.before or ""),
			"\t", change.after == nil and "0" or "1",
			"\t", hex_encode(change.after or ""), "\r\n"
		)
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

	local vcvars_path, find_error = find_vcvars64()
	if not vcvars_path then
		warn(find_error)
		return
	end
	local vcvars_args = settings.get("rtpax.vcvars_args") or ""

	local before = snapshot_environment()
	if not before then
		warn("could not read the environment")
		return
	end
	local input_names = read_inputs(vcvars_path, vcvars_args)
	if input_names then
		local cache_path = cache_path_for(before, input_names)
		local changes = read_cache(cache_path, vcvars_path, vcvars_args, input_names)
		if changes then
			if cache_is_applicable(changes, before) then
				apply_changes(changes)
				return
			elseif cache_is_already_applied(changes, before) then
				return
			end
		end
	end

	local after, capture_error = capture_vcvars_environment(vcvars_path, vcvars_args)
	if not after then
		warn(capture_error or "could not read the environment")
		return
	end

	local changes = calculate_changes(before, after)
	input_names = {}
	for _, change in ipairs(changes) do
		input_names[#input_names + 1] = change.name:lower()
	end
	local cache_path = cache_path_for(before, input_names)
	apply_changes(changes)
	if not write_cache(cache_path, vcvars_path, vcvars_args, changes) then
		warn("could not write " .. cache_path)
	end
	if not write_inputs(vcvars_path, vcvars_args, input_names) then
		warn("could not write vcvars input manifest")
	end
end

-- Clink loads every Lua script in a temporary process whenever `clink set` is
-- run so custom settings can be discovered.  Only perform startup work in an
-- actual interactive Clink session.
clink.onbeginedit(initialize)

-- initialize()