settings.add("rtpax.preserve_suffix", true, "Preserve wildcard suffixes in partial completions")

local active
local previous

local function capture_matches(matches)
	if active then
		active.matches = matches
	end
end

local observer = clink.generator(0)
function observer:generate()
	-- Register at the end of the filter chain, after generators hide matches.
	clink.onfiltermatches(function()
		clink.onfiltermatches(capture_matches)
	end)
	return false
end

local function literal_pattern(text)
	return (text:gsub("(%W)", "%%%1"))
end

local function suffix_pattern(suffix)
	local parts = {}
	for character in suffix:gmatch(".") do
		parts[#parts + 1] = character == "*" and ".*"
			or character == "?" and "."
			or literal_pattern(character)
	end
	-- Like match.wild, Clink's normal completion implicitly adds a final '*'.
	return table.concat(parts) .. ".*"
end

local function get_context(buffer, line_state)
	if not settings.get("rtpax.preserve_suffix") or not settings.get("match.wild")
		or buffer:getanchor() then
		return nil
	end

	local info = line_state:getwordinfo(line_state:getwordcount())
	if not info then
		return nil
	end
	local line = buffer:getbuffer()
	local cursor = buffer:getcursor()
	local start = info.offset
	if info.quoted and line:sub(start - 1, start - 1) == '"' then
		start = start - 1
	end
	local raw = line:sub(start, cursor - 1)
	local word = raw:gsub('"', "")
	local star = word:find("*", 1, true)
	if not star or not word:sub(star + 1):find("[^*?]") then
		return nil
	end
	-- A wildcard in a directory component is not a filename suffix.
	if word:sub(star):find("[/\\]") then
		return nil
	end
	-- Completion from inside a word deliberately ignores text after the cursor.
	local following = line:sub(cursor, cursor)
	if following ~= "" and not following:find('[%s"&|<>;()]') then
		return nil
	end
	return {
		line = line,
		cursor = cursor,
		start = start,
		before = line:sub(1, start - 1),
		after = line:sub(cursor),
		suffix = word:sub(star),
	}
end

local function restore_suffix(buffer, context)
	local matches = context.matches
	if not matches or #matches < 2 then
		return false
	end
	local line = buffer:getbuffer()
	local cursor = buffer:getcursor()
	if line:sub(1, context.start - 1) ~= context.before
		or line:sub(cursor) ~= context.after then
		return false
	end
	local raw = line:sub(context.start, cursor - 1)
	local word = raw:gsub('"', "")
	local _, quote_count = raw:gsub('"', "")
	if word:find("[*?]") or word == ""
		or (raw:find("%s$") and quote_count % 2 == 0) then
		return false
	end
	local folded = clink.lower(word)
	for _, match in ipairs(matches) do
		if clink.lower(match.match) == folded then
			return false
		end
	end

	-- The common prefix can extend into the suffix; do not duplicate that part
	-- if it would exclude any of the candidates (e.g. file1.j + *.json).
	local length = #word
	local tail_pattern = suffix_pattern(clink.lower(context.suffix))
	while length > 0 do
		local pattern = "^" .. literal_pattern(clink.lower(word:sub(1, length))) .. tail_pattern
		local fits = true
		for _, match in ipairs(matches) do
			if not clink.lower(match.match):find(pattern) then
				fits = false
				break
			end
		end
		if fits then
			break
		end
		length = length - 1
		-- Never cut through a UTF-8 character.
		while length > 0 and word:byte(length + 1) >= 128 and word:byte(length + 1) < 192 do
			length = length - 1
		end
	end
	if length == 0 then
		return false
	end
	local replacement = word:sub(1, length) .. context.suffix
	local opening_quote = raw:sub(1, 1) == '"'
	local closing_quote = opening_quote and raw:sub(-1) == '"' and #raw > 1
	if opening_quote then replacement = '"' .. replacement end
	if closing_quote then replacement = replacement .. '"' end
	buffer:remove(context.start, cursor)
	buffer:setcursor(context.start)
	buffer:insert(replacement)
	previous = { line = buffer:getbuffer(), cursor = buffer:getcursor() }
	return true
end

rtpax_preserve_suffix = rtpax_preserve_suffix or {}

function rtpax_preserve_suffix.complete(buffer, line_state)
	if rtpax_globstar and rtpax_globstar.try_complete(buffer, line_state) then
		previous = nil
		return
	end
	local context = get_context(buffer, line_state)
	local _, last_lua = rl.getlastcommand()
	if context and previous and previous.line == context.line
		and previous.cursor == context.cursor
		and last_lua == "rtpax_preserve_suffix.complete" then
		if not rl.invokecommand("possible-completions") then buffer:ding() end
		return
	end
	previous = nil
	buffer:beginundogroup()
	active = context
	local succeeded = rl.invokecommand("complete")
	active = nil
	if context then restore_suffix(buffer, context) end
	buffer:endundogroup()
	if not succeeded then buffer:ding() end
end

clink.onbeginedit(function() previous = nil end)

local binding = [["luafunc:rtpax_preserve_suffix.complete"]]
rl.describemacro(binding, "Complete, preserving the wildcard suffix when only a common prefix is inserted")
for _, keymap in ipairs({ "emacs", "vi-insert", "vi-command" }) do
	local current = rl.getbinding([["\C-i"]], keymap)
	if current == "complete" or current == [["luafunc:rtpax_globstar.complete"]] then
		rl.setbinding([["\C-i"]], binding, keymap)
	end
end
