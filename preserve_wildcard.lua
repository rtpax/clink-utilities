settings.add("rtpax.preserve_wildcard", true, "Keep wildcards in partial completions",
	"Tab fills in the shared part of the matches but keeps the wildcards, e.g. f*.json becomes file*.json.\n"
	.. "Requires match.wild. Applies to keys bound to complete when the script loads.")
settings.add("rtpax.preserve_wildcard_suffix", true, "Also fill in shared endings",
	"For example, Ford*ser can become Ford*Parser. Requires rtpax.preserve_wildcard.")

local active
local previous

local function load_module(name)
	-- Shared code lives in the modules directory beside this script.
	if clink.addpackagepath then clink.addpackagepath() end
	local ok, result = pcall(require, name)
	if ok then return result end
	if not tostring(result):find("module '" .. name .. "' not found", 1, true) then error(result, 0) end
end

local highlight = load_module("rtpax_wildcard_highlight")
local rebind = load_module("rtpax_rebind")

local function invoke(command)
	local result = rl.invokecommand(command)
	return result ~= nil and result ~= false and result ~= 0
end

local function capture_matches(matches)
	if active then
		active.matches = matches
		-- Collecting matches for a highlighted listing: suppress the plain one.
		if active.collect then return {} end
	end
end

-- Lists matches with the pattern's literal text highlighted. Matches are
-- installed with rl.setmatches() rather than an ondisplaymatches handler:
-- a registered display filter makes Clink regenerate matches before every
-- completion, which changes how complete inserts text for wildcard words.
local function list_highlighted(buffer, context, matches)
	if not highlight or not context or not matches or #matches < 2 or not highlight.enabled() then
		return false
	end
	local word = buffer:getbuffer():sub(context.start, buffer:getcursor() - 1):gsub('"', "")
	if not highlight.has_pattern(word) then return false end
	local entries = {}
	for index, match in ipairs(matches) do
		local copy = {}
		for key, value in pairs(match) do copy[key] = value end
		entries[index] = copy
	end
	highlight.decorate(word, entries)
	if rl.setmatches(entries) ~= #entries then return false end
	if not invoke("possible-completions") then buffer:ding() end
	return true
end

local observer = clink.generator(0)
function observer:generate()
	if not settings.get("match.wild") then return false end
	-- Register at the end of the filter chain, after generators hide matches.
	clink.onfiltermatches(function()
		clink.onfiltermatches(capture_matches)
	end)
	return false
end

local function characters(text)
	local result = {}
	for character in text:gmatch("[^\128-\191][\128-\191]*") do
		result[#result + 1] = character
	end
	return result
end

local function tokenize(pattern, recursive)
	local chars, tokens, index = characters(pattern), {}, 1
	while index <= #chars do
		local character = chars[index]
		if recursive and character == "*" and chars[index + 1] == "*"
			and (index == 1 or chars[index - 1] == "\\")
			and (index + 1 == #chars or chars[index + 2] == "\\") then
			local directory = chars[index + 2] == "\\"
			tokens[#tokens + 1] = { kind = directory and "recursive" or "recursive-tail",
				text = directory and "**\\" or "**" }
			index = index + (directory and 3 or 2)
		else
			tokens[#tokens + 1] = { kind = character, text = character }
			index = index + 1
		end
	end
	-- Clink implicitly adds a trailing star; it need not appear in the output.
	tokens[#tokens + 1] = { kind = "*", text = "" }
	return tokens
end

local function closure(tokens, states, boundary)
	for index, token in ipairs(tokens) do
		if states[index] and (token.kind == "*" or token.kind == "recursive-tail"
			or (token.kind == "recursive" and boundary)) then
			states[index + 1] = true
		end
	end
	return states
end

local function equal(left, right)
	return string.matchlen(clink.lower(left), clink.lower(right)) == -1
end

local function advance(tokens, chars, backward, endings)
	local states = closure(tokens, { true }, not backward or #chars == 0 or chars[1] == "\\")
	if endings and states[#tokens + 1] then endings[#endings + 1] = 0 end
	for position, character in ipairs(chars) do
		local next_states = {}
		for index in pairs(states) do
			local token = tokens[index]
			if token then
				if token.kind == "recursive" or token.kind == "recursive-tail"
					or (token.kind == "*" and character ~= "\\") then
					next_states[index] = true
				elseif (token.kind == "?" and character ~= "\\")
					or equal(token.text, character) then
					next_states[index + 1] = true
				end
			end
		end
		local boundary = character == "\\"
		if backward then boundary = position == #chars or chars[position + 1] == "\\" end
		states = closure(tokens, next_states, boundary)
		if endings and states[#tokens + 1] then endings[#endings + 1] = position end
	end
	return states
end

local function reversed(chars)
	local result = {}
	for index = #chars, 1, -1 do result[#result + 1] = chars[index] end
	return result
end

local function admits(tokens, names)
	for _, name in ipairs(names) do
		if not advance(tokens, name)[#tokens + 1] then return false end
	end
	return true
end

local function refine_suffix(pattern, names, recursive, suffix, before, trailing)
	local original = before .. pattern .. trailing
	if #suffix == 0 then return original end
	local forward, tokens = tokenize(pattern, recursive), {}
	table.remove(forward)
	for index = #forward, 1, -1 do
		local token = forward[index]
		tokens[#tokens + 1] = { kind = token.kind,
			text = table.concat(reversed(characters(token.text))) }
	end
	while #suffix > 0 do
		-- Reverse traversal exits a ** directory run before a separator,
		-- rather than after it. Validate the final forward pattern as usual.
		local states = advance(tokens, suffix, true)
		for index = #tokens + 1, 1, -1 do
			if states[index] then
				local remainder = {}
				for rest = index, #tokens do remainder[#remainder + 1] = tokens[rest].text end
				local proposed = before .. table.concat(reversed(characters(table.concat(suffix) .. table.concat(remainder)))) .. trailing
				if admits(tokenize(proposed, recursive), names) then
					return equal(proposed, original) and original or proposed
				end
			end
		end
		table.remove(suffix)
	end
	return original
end

local function shared_suffix(names, endings, first)
	local suffix = {}
	for index = first, 1, -1 do suffix[#suffix + 1] = names[1][index] end
	for index = 2, #names do
		local name, longest = names[index], 0
		for _, ending in ipairs(endings[index]) do
			local length = 0
			while length < math.min(#suffix, ending) and equal(suffix[length + 1], name[ending - length]) do
				length = length + 1
			end
			longest = math.max(longest, length)
		end
		while #suffix > longest do table.remove(suffix) end
	end
	return suffix
end

local function expand_boundary(before, segment, trailing, names, recursive)
	local prefix = before .. segment
	local tokens, endings, suffixes, seen = tokenize(prefix, recursive), {}, {}, {}
	table.remove(tokens)
	for index, name in ipairs(names) do
		endings[index] = {}
		advance(tokens, name, false, endings[index])
	end
	for _, ending in ipairs(endings[1]) do
		local suffix = shared_suffix(names, endings, ending)
		local key = table.concat(suffix)
		if not seen[key] then
			seen[key] = true
			suffixes[#suffixes + 1] = suffix
		end
	end
	table.sort(suffixes, function(left, right) return #left > #right end)
	for _, suffix in ipairs(suffixes) do
		local proposed = refine_suffix(segment, names, recursive, suffix, before, trailing)
		if proposed ~= prefix .. trailing then
			return proposed:sub(1, #proposed - #trailing)
		end
	end
	return prefix
end

local function is_wildcard(token)
	return token.kind == "*" or token.kind == "?" or token.kind == "recursive" or token.kind == "recursive-tail"
end

local function expand_prefix(prefix, trailing, names, recursive)
	local tokens, endings = tokenize(prefix, recursive), {}
	table.remove(tokens)
	advance(tokens, names[1], false, endings)
	local best, longest = prefix, 0
	for _, ending in ipairs(endings) do
		local extra = ""
		for position = ending + 1, #names[1] do
			local character = names[1][position]
			if character == "\\" then break end
			extra = extra .. character
			if position - ending > longest
				and admits(tokenize(prefix .. extra .. trailing, recursive), names) then
				best, longest = prefix .. extra, position - ending
			end
		end
	end
	return best
end

local function expand_suffix(pattern, names, recursive)
	local tokens, before, index = tokenize(pattern, recursive), "", 1
	table.remove(tokens)
	while index <= #tokens do
		local last = index + 1
		if is_wildcard(tokens[index]) then
			while last <= #tokens and not is_wildcard(tokens[last]) do last = last + 1 end
		end
		local segment = {}
		for position = index, last - 1 do segment[#segment + 1] = tokens[position].text end
		segment = table.concat(segment)
		if is_wildcard(tokens[index]) and last > index + 1 then
			local trailing = {}
			for position = last, #tokens do trailing[#trailing + 1] = tokens[position].text end
			-- Commit one wildcard before aligning the next, so overlapping
			-- literals cannot be consumed independently by both refinements.
			before = expand_boundary(before, segment, table.concat(trailing), names, recursive)
			before = expand_prefix(before, table.concat(trailing), names, recursive)
		else
			before = before .. segment
		end
		index = last
	end
	return before
end

rtpax_preserve_wildcard = rtpax_preserve_wildcard or {}

function rtpax_preserve_wildcard.preserve(original, prefix, matches, recursive)
	original = rl.expandtilde(original):gsub("/", "\\")
	prefix = prefix:gsub("/", "\\")
	local tokens, names = tokenize(original, recursive), {}
	for _, match in ipairs(matches) do
		names[#names + 1] = characters(match.match:gsub("/", "\\"):gsub("\\$", ""))
	end
	local chars = characters(prefix)
	while true do
		local states = advance(tokens, chars)
		-- Consume as much of the original expression as possible, but only
		-- when the remaining constraints still admit every completion.
		for index = #tokens + 1, 1, -1 do
			local token = tokens[index]
			if states[index] and (not token or token.kind ~= "recursive"
				or #chars == 0 or chars[#chars] == "\\") then
				local suffix = {}
				for rest = index, #tokens do suffix[#suffix + 1] = tokens[rest].text end
				local proposed = table.concat(chars) .. table.concat(suffix)
				if admits(tokenize(proposed, recursive), names) then
					proposed = proposed ~= "" and proposed or "*"
					if settings.get("rtpax.preserve_wildcard_suffix") then
						return expand_suffix(proposed, names, recursive)
					end
					return proposed
				end
			end
		end
		if #chars == 0 then return original end
		table.remove(chars)
	end
end

local function get_context(buffer, line_state)
	if not settings.get("rtpax.preserve_wildcard") or not settings.get("match.wild")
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
	local magic = word:find("[*?]")
	if not magic or word:sub(magic):match("^%*+$") then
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
		word = word,
		raw = raw,
	}
end

-- With match.expand_abbrev, a path matching nothing has its directories
-- expanded when unique (te\*x becomes tests\*x), and matches are generated
-- for the expanded path without editing the input. Preserve that path, so
-- te\*x completes like tests\*x instead of being left unchanged.
local function effective_pattern(word, matches)
	if not settings.get("match.expand_abbrev") or not os.expandabbreviatedpath then return word end
	local names = {}
	for _, match in ipairs(matches) do
		names[#names + 1] = characters(match.match:gsub("/", "\\"):gsub("\\$", ""))
	end
	local typed = (rl.expandtilde(word)):gsub("/", "\\")
	if admits(tokenize(typed, false), names) then return word end
	local expanded, rest, unique = os.expandabbreviatedpath(typed)
	if not expanded or not unique then return word end
	local candidate = (expanded .. rest):gsub("/", "\\")
	if admits(tokenize(candidate, false), names) then return candidate end
	return word
end

local function restore_pattern(buffer, context)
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
	if (word:find("[*?]") and word ~= context.word)
		or (raw:find("%s$") and quote_count % 2 == 0) then
		return false
	end
	local folded = clink.lower(word)
	for _, match in ipairs(matches) do
		if clink.lower(match.match) == folded then
			return false
		end
	end

	if word == context.word then
		word = matches[1].match
		for index = 2, #matches do
			local length = string.matchlen(word, matches[index].match)
			if length >= 0 then word = word:sub(1, length) end
		end
	end
	local replacement = rtpax_preserve_wildcard.preserve(effective_pattern(context.word, matches), word, matches, false)
	if replacement == raw:gsub('"', "") then
		previous = { line = buffer:getbuffer(), cursor = buffer:getcursor() }
		return false
	end
	local opening_quote = raw:sub(1, 1) == '"' or context.raw:sub(1, 1) == '"'
	local closing_quote = opening_quote and ((raw:sub(-1) == '"' and #raw > 1)
		or (context.raw:sub(-1) == '"' and #context.raw > 1))
	if opening_quote then replacement = '"' .. replacement end
	if closing_quote then replacement = replacement .. '"' end
	buffer:remove(context.start, cursor)
	buffer:setcursor(context.start)
	buffer:insert(replacement)
	previous = { line = buffer:getbuffer(), cursor = buffer:getcursor() }
	return true
end

function rtpax_preserve_wildcard.complete(buffer, line_state)
	if not settings.get("match.wild") then
		active, previous = nil, nil
		if not invoke("complete") then buffer:ding() end
		return
	end
	if rtpax_globstar and rtpax_globstar.try_complete(buffer, line_state) then
		previous = { line = buffer:getbuffer(), cursor = buffer:getcursor() }
		return
	end
	local context = get_context(buffer, line_state)
	local _, last_lua = rl.getlastcommand()
	if context and previous and previous.line == context.line
		and previous.cursor == context.cursor
		and last_lua == "rtpax_preserve_wildcard.complete" then
		if not list_highlighted(buffer, context, previous.matches)
			and not invoke("possible-completions") then
			buffer:ding()
		end
		return
	end
	previous = nil
	-- With show-all-if-ambiguous, complete would list matches before the
	-- pattern is restored; defer that listing so it can be highlighted.
	local defer_listing = highlight ~= nil and context ~= nil and highlight.enabled()
		and highlight.has_pattern(context.word) and rl.isvariabletrue("show-all-if-ambiguous")
	buffer:beginundogroup()
	active = context
	if defer_listing then rl.setvariable("show-all-if-ambiguous", "off") end
	local ok, succeeded = pcall(invoke, "complete")
	if defer_listing then rl.setvariable("show-all-if-ambiguous", "on") end
	active = nil
	if not ok then
		buffer:endundogroup()
		error(succeeded, 0)
	end
	if context and succeeded then
		restore_pattern(buffer, context)
		if previous then previous.matches = context.matches end
	end
	if succeeded and defer_listing and not list_highlighted(buffer, context, context.matches)
		and context.matches and #context.matches > 1 then
		invoke("possible-completions")
	end
	buffer:endundogroup()
	if not succeeded then buffer:ding() end
end

function rtpax_preserve_wildcard.list(buffer, line_state)
	if rtpax_globstar and rtpax_globstar.try_complete(buffer, line_state, true) then return end
	local context = settings.get("match.wild") and get_context(buffer, line_state)
	if context and highlight and highlight.enabled() and highlight.has_pattern(context.word) then
		context.collect = true
		active = context
		local ok, err = pcall(invoke, "possible-completions")
		active = nil
		if not ok then error(err, 0) end
		if list_highlighted(buffer, context, context.matches) then return end
		-- Too few matches to highlight: fall through to the native listing.
	end
	if not invoke("possible-completions") then buffer:ding() end
end

local bindings = {
	complete = [["luafunc:rtpax_preserve_wildcard.complete"]],
	["possible-completions"] = [["luafunc:rtpax_preserve_wildcard.list"]],
	[ [["luafunc:rtpax_globstar.complete"]] ] = [["luafunc:rtpax_preserve_wildcard.complete"]],
	[ [["luafunc:rtpax_globstar.list"]] ] = [["luafunc:rtpax_preserve_wildcard.list"]],
}
rl.describemacro(bindings.complete, "Complete, applying matched portions and preserving unresolved wildcard constraints")
rl.describemacro(bindings["possible-completions"], "List possible completions, highlighting wildcard patterns")
-- Take over every key bound to the native commands (or to the globstar
-- wrappers, which these call), in every keymap. Only at load, so keys bound
-- to the native commands later stay native.
if rebind then rebind(bindings) end
clink.onbeginedit(function() previous = nil end)
