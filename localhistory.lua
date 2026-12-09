settings.add(
	"rtpax.localhistory",
	true,
	"Recall all session commands with Up/Down",
	"Includes commands that were not saved to history."
)
settings.add(
	"rtpax.cwd_autosuggest",
	true,
	"Suggest commands used in the current directory",
	"Provides the cwd_history and cwd_quoted_history autosuggest strategies. To use them:\n"
	.. "clink set autosuggest.strategy cwd_quoted_history history quoted_history completion"
)

local function load_module(name)
	-- Shared code lives in the modules directory beside this script.
	if clink.addpackagepath then clink.addpackagepath() end
	local ok, result = pcall(require, name)
	if ok then return result end
	if not tostring(result):find("module '" .. name .. "' not found", 1, true) then error(result, 0) end
end

local quoted = load_module("rtpax_quoted_history")

local baseline_stream_name = "rtpax.localhistory.baseline.v2"
local commands_stream_name = "rtpax.localhistory.commands.v2"
local baseline = {}
local commands = {}
local initialized = false
-- position is the history index being shown, or nil for the line being typed.
-- edits holds the modified text of each visited entry (keyed by index, with
-- history_count() + 1 for the line being typed) until the next command starts,
-- matching how readline keeps edits to history lines while navigating.
local position
local edits = {}

local function read_records(stream)
	local records = {}
	while true do
		local header = stream:read(8)
		if not header or #header ~= 8 then
			break
		end

		local length = tonumber(header, 16)
		if not length then
			break
		end

		local value = stream:read(length)
		if not value or #value ~= length then
			break
		end
		table.insert(records, value)
	end
	return records
end

local function write_record(stream, value)
	stream:write(string.format("%08x", #value), value)
end

local function write_stream(name, records)
	local stream = clink.opensessionstream(name, "w")
	if not stream then
		return
	end

	for _, value in ipairs(records) do
		write_record(stream, value)
	end
	stream:close()
end

local function remove_command(records, line)
	local removed = false
	for index = #records, 1, -1 do
		if records[index] == line then
			table.remove(records, index)
			removed = true
		end
	end
	return removed
end

local function read_stream(name)
	local stream = clink.opensessionstream(name, "r")
	if not stream then
		return {}
	end

	local records = read_records(stream)
	stream:close()
	return records
end

local function initialize()
	if initialized then
		return
	end
	initialized = true

	-- A session stream survives Ctrl-X,Ctrl-R, so excluded commands remain
	-- available even when Clink reloads the Lua VM.
	local stream = clink.opensessionstream(baseline_stream_name, "wx")
	if stream then
		local count = rl.gethistorycount()
		local items = count > 0 and rl.gethistoryitems(1, count) or {}
		for _, item in ipairs(items) do
			table.insert(baseline, item.line)
			write_record(stream, item.line)
		end
		stream:close()
	else
		baseline = read_stream(baseline_stream_name)
	end

	commands = read_stream(commands_stream_name)
end

local function reset_navigation()
	position = nil
	edits = {}
end

local function remember_command(line)
	initialize()
	if line == "" or not line:find("%S") then
		return
	end
	if os.issignaled and os.issignaled() then
		return
	end

	if remove_command(baseline, line) then
		write_stream(baseline_stream_name, baseline)
	end
	local replaced = remove_command(commands, line)
	table.insert(commands, line)
	if replaced then
		write_stream(commands_stream_name, commands)
	else
		local stream = clink.opensessionstream(commands_stream_name, "a")
		if stream then
			write_record(stream, line)
			stream:close()
		end
	end
end

local function history_count()
	return #baseline + #commands
end

local function history_item(index)
	if index <= #baseline then
		return baseline[index]
	end
	return commands[index - #baseline]
end

local function replace_input(buffer, value)
	buffer:beginundogroup()
	buffer:remove(1, buffer:getlength() + 1)
	buffer:insert(value)
	buffer:endundogroup()
end

local function move_to(buffer, new_position)
	local count = history_count()
	local current = position or count + 1
	local line = buffer:getbuffer()
	if current > count or line ~= history_item(current) then
		edits[current] = line
	else
		edits[current] = nil
	end

	position = new_position <= count and new_position or nil
	replace_input(buffer, edits[new_position] or history_item(new_position) or "")
end

local function invoke_original(buffer, binding)
	if not binding or not rl.invokecommand(binding) then
		buffer:ding()
	end
end

local function navigate_up(buffer, original_binding)
	if not settings.get("rtpax.localhistory") then
		invoke_original(buffer, original_binding)
		return
	end

	initialize()
	local count = history_count()
	if count == 0 then
		invoke_original(buffer, original_binding)
		return
	end

	local current = position or count + 1
	if current <= 1 then
		buffer:ding()
		return
	end

	move_to(buffer, current - 1)
end

local function navigate_down(buffer, original_binding)
	if not settings.get("rtpax.localhistory") then
		invoke_original(buffer, original_binding)
		return
	end

	initialize()
	if not position then
		invoke_original(buffer, original_binding)
		return
	end

	move_to(buffer, position + 1)
end

-- Directory history for autosuggest ------------------------------------------
-- Clink's history file has no room for metadata, so the directory each saved
-- command ran in goes in a sidecar file of (time, directory, line) records.
-- Clink offers no hook for "clink history compact" or deletions, so records for
-- lines no longer in history are pruned when the sidecar is loaded, and
-- suggestions are limited to lines still in history.

local cwd_file_name = "rtpax_cwd_history.dat"
-- Lines missing from history are kept this long, since with history.shared off
-- another session's commands only reach the history file when it exits.
local cwd_prune_age = 30 * 24 * 60 * 60
local cwd_lists         -- directory key -> array of { line, time }, oldest first
local cwd_record_count  -- records in the sidecar file, including duplicates
local history_lines     -- set of lines currently in Clink's history
local history_lines_count
local cwd_recorder_registered = false

local function cwd_enabled()
	return settings.get("rtpax.cwd_autosuggest")
end

local function lower(text)
	return (clink.lower or string.lower)(text)
end

local function cwd_key(dir)
	dir = lower(dir:gsub("/", "\\"))
	if #dir > 3 then
		dir = dir:gsub("\\+$", "")
	end
	return dir
end

local function cwd_file_path()
	local profile = os.getenv("=clink.profile")
	if profile and profile ~= "" then
		return profile.."\\"..cwd_file_name
	end
end

local function refresh_history_lines()
	local count = rl.gethistorycount()
	if history_lines and count == history_lines_count then
		return
	end
	history_lines, history_lines_count = {}, count
	local items = count > 0 and rl.gethistoryitems(1, count) or {}
	for _, item in ipairs(items) do
		history_lines[item.line] = true
	end
end

local function add_cwd_entry(key, line, time)
	local list = cwd_lists[key]
	if not list then
		list = {}
		cwd_lists[key] = list
	end
	for index = #list, 1, -1 do
		if list[index].line == line then
			table.remove(list, index)
			break
		end
	end
	-- Sessions append concurrently, so records may be slightly out of order.
	local index = #list
	while index > 0 and list[index].time > time do
		index = index - 1
	end
	table.insert(list, index + 1, { line = line, time = time })
end

local function write_cwd_record(file, key, line, time)
	write_record(file, tostring(time))
	write_record(file, key)
	write_record(file, line)
end

local function rewrite_cwd_file(path)
	local entries = {}
	for key, list in pairs(cwd_lists) do
		for _, entry in ipairs(list) do
			table.insert(entries, { key = key, line = entry.line, time = entry.time })
		end
	end
	table.sort(entries, function(a, b) return a.time < b.time end)

	local temp = path..".tmp"
	local file = io.open(temp, "wb")
	if not file then
		return
	end
	for _, entry in ipairs(entries) do
		write_cwd_record(file, entry.key, entry.line, entry.time)
	end
	file:close()
	os.remove(path)
	if os.rename(temp, path) then
		cwd_record_count = #entries
	end
end

local function load_cwd_history()
	if cwd_lists then
		return
	end
	cwd_lists, cwd_record_count = {}, 0

	local path = cwd_file_path()
	local file = path and io.open(path, "rb")
	if not file then
		return
	end
	local fields = read_records(file)
	file:close()

	refresh_history_lines()
	local now = os.time()
	local pruned = false
	local unique = 0
	for index = 1, #fields - 2, 3 do
		local time, key, line = tonumber(fields[index]), fields[index + 1], fields[index + 2]
		cwd_record_count = cwd_record_count + 1
		if time and (history_lines[line] or now - time < cwd_prune_age) then
			add_cwd_entry(key, line, time)
		else
			pruned = true
		end
	end
	for _, list in pairs(cwd_lists) do
		unique = unique + #list
	end

	local duplicates = cwd_record_count - unique
	if settings.get("history.save") ~= false and (pruned or duplicates >= math.max(100, unique)) then
		rewrite_cwd_file(path)
	end
end

-- Registered from the first onbeginedit, after every script has loaded, so it
-- runs after all other onhistory handlers: being called at all means no handler
-- excluded the line, and the line is what will be saved.  Clink checks
-- history.dont_add_to_history_cmds before onhistory and history.ignore_space
-- after it.
local function record_cwd(line)
	if not cwd_enabled() or line == "" then
		return
	end
	if settings.get("history.ignore_space") and line:find("^[ \t]") then
		return
	end
	local dir = os.getcwd()
	if not dir then
		return
	end

	load_cwd_history()
	local key, time = cwd_key(dir), os.time()
	add_cwd_entry(key, line, time)
	if history_lines then
		history_lines[line] = true
	end

	if settings.get("history.save") == false then
		return
	end
	local path = cwd_file_path()
	local file = path and io.open(path, "ab")
	if file then
		write_cwd_record(file, key, line, time)
		file:close()
		cwd_record_count = cwd_record_count + 1
	end
end

local function suggest_cwd(_, line_state, _, limit)
	-- Autosuggest only; the suggestion list passes a limit.
	if limit or not cwd_enabled() then
		return
	end
	local text = line_state:getline()
	local dir = os.getcwd()
	if text == "" or not dir then
		return
	end

	load_cwd_history()
	local list = cwd_lists[cwd_key(dir)]
	if not list then
		return
	end
	refresh_history_lines()
	local prefix = lower(text)
	for index = #list, 1, -1 do
		local candidate = list[index].line
		if #candidate > #text and lower(candidate:sub(1, #text)) == prefix and history_lines[candidate] then
			return candidate, 1
		end
	end
end

-- Like cwd_history, but quotes don't have to match what was typed.
local function suggest_cwd_quoted(_, line_state, _, limit)
	if limit or not quoted or not cwd_enabled() then
		return
	end
	local text = line_state:getline()
	local dir = os.getcwd()
	if text == "" or not dir then
		return
	end

	load_cwd_history()
	local list = cwd_lists[cwd_key(dir)]
	if not list then
		return
	end
	refresh_history_lines()
	local ignore_case = quoted.caseless()
	local key = quoted.strip(text, ignore_case)
	for index = #list, 1, -1 do
		local candidate = list[index].line
		if history_lines[candidate] and quoted.strip(candidate, ignore_case):sub(1, #key) == key then
			local suggestion = quoted.match(text, candidate, ignore_case)
			if suggestion then
				return suggestion, 1
			end
		end
	end
end

if clink.suggester then
	clink.suggester("cwd_history").suggest = suggest_cwd
	clink.suggester("cwd_quoted_history").suggest = suggest_cwd_quoted
end

clink.onbeginedit(function()
	reset_navigation()
	if not cwd_recorder_registered then
		cwd_recorder_registered = true
		clink.onhistory(record_cwd)
	end
end)
clink.onendedit(remember_command)

local up_key = [["\e[A"]]
local down_key = [["\e[B"]]
local keymaps = {
	{ name = "emacs", suffix = "emacs" },
	{ name = "vi-command", suffix = "vi_command" },
	{ name = "vi-insert", suffix = "vi_insert" },
}

rtpax_localhistory = rtpax_localhistory or {}

for _, keymap in ipairs(keymaps) do
	local original_up = rl.getbinding(up_key, keymap.name)
	local original_down = rl.getbinding(down_key, keymap.name)
	local up_name = "up_"..keymap.suffix
	local down_name = "down_"..keymap.suffix

	rtpax_localhistory[up_name] = function(buffer)
		navigate_up(buffer, original_up)
	end
	rtpax_localhistory[down_name] = function(buffer)
		navigate_down(buffer, original_down)
	end

	rl.setbinding(up_key, [["luafunc:rtpax_localhistory.]]..up_name..[["]], keymap.name)
	rl.setbinding(down_key, [["luafunc:rtpax_localhistory.]]..down_name..[["]], keymap.name)
end

