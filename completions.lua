local active
local pending
local usage = 'Usage: completions "command line" [| command] [> file]\n'
	.. 'Print matches and available descriptions, one per line.\n'
	.. 'Double embedded quotes: completions "git add ""my folder\\"""\n'

local function with_suffix(request, suffix)
	local tail = suffix:match("^%s*(.*)$")
	if tail ~= "" and not tail:match("^[|&<>]") and not tail:match("^%d[<>]") then
		return { error = "Unexpected text after the command line.\n" .. usage }
	end
	request.suffix = suffix
	return request
end

local function parse(line)
	local _, last, name = line:find("^%s*([^%s]+)")
	if not name or name:lower() ~= "completions" then return end
	local rest = line:sub(last + 1):match("^%s*(.*)$")
	local help_suffix = rest:match("^%-%-help(.*)$") or rest:match("^/%?(.*)$")
	if help_suffix then return with_suffix({ help = true }, help_suffix) end
	if rest:sub(1, 1) ~= '"' then return { error = usage } end
	local query, index = {}, 2
	while index <= #rest do
		local character = rest:sub(index, index)
		if character == '"' then
			if rest:sub(index + 1, index + 1) == '"' then
				query[#query + 1] = '"'
				index = index + 2
			else
				return with_suffix({ query = table.concat(query) }, rest:sub(index + 1))
			end
		else
			if character:find("[%z\r\n]") then return { error = "The command line must be a single line." } end
			query[#query + 1] = character
			index = index + 1
		end
	end
	return { error = "Missing closing quote.\n" .. usage }
end

local function capture(matches)
	if active then
		active.matches = matches
		return {}
	end
end

local observer = clink.generator(0)
function observer:generate()
	if active then
		-- Append after filters installed by the other generators.
		clink.onfiltermatches(function() clink.onfiltermatches(capture) end)
	end
	return false
end

local command_generator = clink.generator(23)
function command_generator:generate(state, builder)
	if not settings.get("exec.enable") or not settings.get("exec.commands")
		or state:getcommandoffset() ~= 1 or state:getwordcount() ~= 1 then return false end
	local info = state:getwordinfo(1)
	local word = state:getendword()
	if not info.quoted and not word:find("[/\\]")
		and not (settings.get("exec.space_prefix") and state:getline():find("^[ \t]")) then
		builder:addmatch("completions", "cmd")
	end
	return false
end

local classifier = clink.classifier(999)
function classifier:classify(commands)
	local command = commands[1]
	if not command then return end
	local state = command.line_state
	if state:getcommandoffset() == 1 and state:getcommandwordindex() == 1
		and not state:getwordinfo(1).quoted and state:getword(1):lower() == "completions" then
		command.classifications:classifyword(1, "c")
	end
end

local function replace(buffer, text, cursor)
	buffer:remove(1, buffer:getlength() + 1)
	buffer:setcursor(1)
	buffer:insert(text)
	buffer:setcursor(cursor or #text + 1)
end

local function wait_for(ready, operation)
	local deadline = os.clock() + 10
	while not ready() do
		if os.issignaled() then error(operation .. " canceled.", 0) end
		if os.clock() >= deadline then error(operation .. " timed out.", 0) end
		os.sleep(0.01)
	end
end

local function generate(query)
	-- The temporary buffer has not gone through normal asynchronous command
	-- recognition yet. Wait for it so first-use argmatchers load, too.
	-- parseline omits an empty final word; include a placeholder so a matcher
	-- for a bare command plus a space is eligible for initialization.
	local initialization = clink.parseline(query .. " _")
	for command_index, command in ipairs(clink.parseline(query)) do
		local state = command.line_state
		local index = state:getcommandwordindex()
		local word = state:getword(index)
		if word ~= "" then
			wait_for(function()
				local _, ready = clink.recognizecommand(word, state:getwordinfo(index).quoted)
				return ready
			end, "Recognizing " .. word)
			local matcher = clink.getargmatcher(initialization[command_index].line_state)
			local initializer = matcher and matcher._onuse_coroutine
			if initializer then
				-- Word-break lookup initializes matchers outside generation.
				-- Use Clink's own scheduler to finish any yielded initialization.
				local resume = clink._internal and clink._internal._resume_coroutines
				if type(resume) ~= "function" then
					error("This Clink version cannot finish asynchronous argmatcher initialization.", 0)
				end
				wait_for(function()
					if coroutine.status(initializer) ~= "dead" then resume() end
					return coroutine.status(initializer) == "dead"
				end, "Initializing completions for " .. word)
				if matcher._onuse_coroutine == initializer then
					error("Argmatcher initialization failed for " .. word .. ".", 0)
				end
			end
		end
	end
	return rl.invokecommand("possible-completions")
end

rtpax_completions = {}
function rtpax_completions.accept_line(buffer)
	local line = buffer:getbuffer()
	local request = parse(line)
	pending = nil
	if request and request.query then
		local cursor = buffer:getcursor()
		local state = {}
		buffer:beginundogroup()
		replace(buffer, request.query)
		active = state
		local ok, message = pcall(generate, request.query)
		active = nil
		replace(buffer, line, cursor)
		buffer:endundogroup()
		if not ok then
			request.error = "Completion generation failed: " .. tostring(message)
		elseif message == nil then
			request.error = "This Clink version does not support possible-completions."
		else
			local rows, column_width = {}, 0
			for _, match in ipairs(state.matches or {}) do
				local text = type(match) == "table" and match.match or match
				if type(text) ~= "string" or text:find("[%z\r\n]") then
					request.error = "A generator returned a match that cannot be printed as one line."
					break
				end
				local description
				if type(match) == "table" and match.description ~= nil then
					description = match.description
					if type(description) ~= "string" or description:find("%z") then
						request.error = "A generator returned a description that cannot be printed as text."
						break
					end
					description = console.plaintext(description):gsub("[\r\n\t]+", " ")
				end
				local width = console.cellcount(text)
				column_width = math.max(column_width, width)
				rows[#rows + 1] = { text = text, description = description, width = width }
			end
			local output = {}
			for _, row in ipairs(rows) do
				local text = row.text
				if row.description and row.description ~= "" then
					text = text .. string.rep(" ", column_width - row.width + 4) .. row.description
				end
				output[#output + 1] = text .. "\n"
			end
			request.output = table.concat(output)
		end
		request.line = line
		pending = request
	end
	rl.invokecommand("accept-line")
end

local function fail(message)
	io.stderr:write("completions: " .. message .. "\n")
	return "cmd /d /c exit 2", false
end

local function remove(name)
	local ok, message = os.remove(name)
	if not ok then io.stderr:write("completions: Cannot remove temporary file: " .. tostring(message) .. "\n") end
end

clink.onfilterinput(function(line)
	local request = parse(line)
	local prepared = pending
	pending = nil
	if not request then return end
	if request.error then return fail(request.error) end
	local output
	if request.help then
		output = usage
	elseif not prepared or prepared.line ~= line then
		return fail('Use standard Enter, or bind Enter to "luafunc:rtpax_completions.accept_line" in .inputrc.')
	elseif prepared.error then
		return fail(prepared.error)
	else
		output = prepared.output
	end
	local file, name = os.createtmpfile("clink-completions", ".txt")
	if not file then return fail("Cannot create output file: " .. tostring(name)) end
	-- CMD expands these even inside quotes; never turn a TEMP path into code.
	if name:find('[%%!"\r\n]') then
		file:close()
		remove(name)
		return fail('The temporary directory must not contain %, !, or quote characters.')
	end
	local written, write_error = file:write(output)
	local closed, close_error = file:close()
	if not written or not closed then
		remove(name)
		return fail("Cannot write output file: " .. tostring(write_error or close_error))
	end
	-- A group keeps cleanup on the producer side of a pipe, including on exit.
	return '(type "' .. name .. '" & del /q "' .. name .. '")' .. (request.suffix or ""), false
end)

clink.onbeginedit(function()
	pending = nil
	for _, keymap in ipairs({ "emacs", "vi-insert", "vi-command" }) do
		for _, key in ipairs({ [["\C-m"]], [["\C-j"]] }) do
			if rl.getbinding(key, keymap) == "accept-line" then
				rl.setbinding(key, [["luafunc:rtpax_completions.accept_line"]], keymap)
			end
		end
	end
end)
