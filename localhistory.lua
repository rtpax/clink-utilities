settings.add(
	"rtpax.localhistory",
	true,
	"Keep local history",
	"History for the current session is kept in memory and can be cycled through with the up/down arrows, even if the command is not saved to the history file."
)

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

clink.onbeginedit(reset_navigation)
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

