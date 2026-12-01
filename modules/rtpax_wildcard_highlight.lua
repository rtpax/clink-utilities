-- Shared by preserve_wildcard.lua and globstar.lua.
--
-- Clink's colored-completion-prefix colors the longest common prefix of the
-- listed matches, which for a wildcard pattern usually stops at the first
-- wildcard. This module instead aligns each match against the pattern and
-- colors every character matched by literal pattern text, leaving characters
-- matched by wildcards in the match's normal color.

local M = {}

settings.add("rtpax.wildcard_highlight", true, "Color literal wildcard text in completion lists",
	"When listing completions for a pattern with a leading or internal wildcard, color every character matched by\n"
	.. "literal pattern text using the common match prefix color, instead of only the common prefix.\n"
	.. "Characters matched by * and ? keep the match's normal color.\n"
	.. "Applies only where Clink would color the common prefix (colored-completion-prefix,\n"
	.. "color.common_match_prefix, or an so= color rule), and not when completion-prefix-display-length is set.")

local function characters(text)
	local result = {}
	for character in text:gmatch("[^\128-\191][\128-\191]*") do
		result[#result + 1] = character
	end
	return result
end

local function same(left, right)
	return string.matchlen(clink.lower(left), clink.lower(right)) == -1
end

-- Token kinds: "literal", "?" (one or no character, never a separator), "*"
-- (any run within one path component), "any" (any run, crossing separators),
-- and "dirs" (whole-component globstar: zero or more complete directories).
local function tokenize(pattern, options)
	local chars, tokens, index = characters(pattern:gsub("/", "\\")), {}, 1
	while index <= #chars do
		local character = chars[index]
		if options.recursive and character == "*" and chars[index + 1] == "*"
			and (index == 1 or chars[index - 1] == "\\")
			and (index + 1 == #chars or chars[index + 2] == "\\") then
			local directory = chars[index + 2] == "\\"
			tokens[#tokens + 1] = { kind = directory and "dirs" or "any" }
			index = index + (directory and 3 or 2)
		elseif character == "*" then
			tokens[#tokens + 1] = { kind = options.cross and "any" or "*" }
			index = index + 1
		elseif character == "?" then
			tokens[#tokens + 1] = { kind = "?" }
			index = index + 1
		else
			tokens[#tokens + 1] = { kind = "literal", text = character }
			index = index + 1
		end
	end
	-- Clink appends an implicit *, and a final run of wildcards matches the
	-- rest of the text, including separators.
	while #tokens > 0 and tokens[#tokens].kind ~= "literal" and tokens[#tokens].kind ~= "dirs" do
		table.remove(tokens)
	end
	tokens[#tokens + 1] = { kind = "any" }
	return tokens
end

-- Returns a table whose [k] is true when character k of chars was matched by
-- literal pattern text, or nil when the pattern does not match. Wildcards
-- match as little as possible, so literal text is placed leftmost.
local function align(tokens, chars)
	local count, size = #tokens, #chars
	local function boundary(position) return position == 1 or chars[position - 1] == "\\" end
	local can = {}
	for index = 1, count + 1 do can[index] = {} end
	for position = size + 1, 1, -1 do
		local character = chars[position]
		can[count + 1][position] = position == size + 1
		for index = count, 1, -1 do
			local kind, ok = tokens[index].kind, false
			if kind == "literal" then
				ok = character ~= nil and can[index + 1][position + 1] and same(tokens[index].text, character)
			elseif kind == "?" then
				ok = (character ~= nil and character ~= "\\" and can[index + 1][position + 1])
					or can[index + 1][position]
			elseif kind == "*" then
				ok = can[index + 1][position] or (character ~= nil and character ~= "\\" and can[index][position + 1])
			elseif kind == "any" then
				ok = can[index + 1][position] or (character ~= nil and can[index][position + 1])
			elseif kind == "dirs" then
				ok = (boundary(position) and can[index + 1][position]) or (character ~= nil and can[index][position + 1])
			end
			can[index][position] = ok and true or false
		end
	end
	if not can[1][1] then return nil end

	local marks, index, position = {}, 1, 1
	while index <= count do
		local kind = tokens[index].kind
		if kind == "literal" then
			marks[position] = true
			index, position = index + 1, position + 1
		elseif kind == "?" then
			local character = chars[position]
			if character ~= nil and character ~= "\\" and can[index + 1][position + 1] then
				position = position + 1
			end
			index = index + 1
		elseif can[index + 1][position] and (kind ~= "dirs" or boundary(position)) then
			index = index + 1
		else
			position = position + 1
		end
	end
	return marks
end

-- Mirrors Readline's printable_part(): the text after the last separator,
-- keeping the final component of a directory with a trailing separator.
local function printable_start(chars)
	local drive = #chars >= 2 and chars[1]:match("^%a$") and chars[2] == ":"
	local last
	for index = #chars, 1, -1 do
		if chars[index] == "\\" then last = index break end
	end
	if not last then return drive and 3 or 1 end
	if last < #chars or last == 1 then return last < #chars and last + 1 or 1 end
	for index = last - 1, 2, -1 do
		if chars[index] == "\\" then return index + 1 end
	end
	if chars[1] == "\\" then return 2 end
	return drive and 3 or 1
end

-- Returns the literal-match marks for text, trying each pattern in turn.
function M.marks(patterns, text, options)
	local chars = characters(text:gsub("/", "\\"))
	local stop = #chars
	-- Clink ignores trailing separators when matching.
	while stop > 0 and chars[stop] == "\\" do stop = stop - 1 end
	local trimmed = {}
	for index = 1, stop do trimmed[index] = chars[index] end
	for _, pattern in ipairs(patterns) do
		local marks = align(tokenize(pattern, options), trimmed)
		if marks then return marks end
	end
	return nil
end

-- Builds a display string for text. prefix and color are complete escape
-- sequences (color may be empty). marks may be nil, leaving no highlight.
function M.render(text, marks, prefix, color, printable)
	local chars = characters(text)
	local normalized = characters(text:gsub("/", "\\"))
	local start = printable and printable_start(normalized) or 1
	local runs, current = {}, nil
	for index = start, #chars do
		local literal = marks ~= nil and marks[index] == true
		if literal ~= current then
			runs[#runs + 1] = { literal = literal }
			current = literal
		end
		local run = runs[#runs]
		run[#run + 1] = chars[index]
	end
	-- Clink re-applies its own common-prefix coloring to a display containing
	-- the whole match in one uninterrupted run, so always split the text.
	if #runs == 1 and #runs[1] > 1 then
		local first = runs[1]
		local second = { literal = first.literal }
		for index = 2, #first do second[#second + 1] = first[index] end
		for index = #first, 2, -1 do first[index] = nil end
		runs[2] = second
	end
	local out = {}
	for _, run in ipairs(runs) do
		out[#out + 1] = "\x1b[m" .. (run.literal and prefix or color)
		out[#out + 1] = table.concat(run)
	end
	out[#out + 1] = "\x1b[m"
	return table.concat(out)
end

local function color_rule(rules, key)
	local found
	for entry in rules:gmatch("[^:]+") do
		local name, value = entry:match("^%s*(.-)%s*=(.*)$")
		if name and clink.lower(name) == key then found = value end
	end
	return found
end

-- Returns the escape sequence Clink uses for the common match prefix, or nil
-- when prefix coloring is inactive. Mirrors parse_match_colors() and
-- get_completion_prefix_color() in Clink 1.9: color.common_match_prefix, which
-- LS_COLORS so= and *.readline-colored-completion-prefix= override unless
-- Clink's own color rules are in use, else the default bright magenta.
function M.prefix_color()
	local colored_prefix = rl.isvariabletrue("colored-completion-prefix")
	local sequence = settings.get("color.common_match_prefix") or ""
	local rules = os.getenv("CLINK_MATCH_COLORS")
	if not rules or rules == "" then rules = settings.get("match.coloring_rules") or "" end
	-- Clink's own rules (CLINK_MATCH_COLORS / match.coloring_rules) replace
	-- LS_COLORS entirely and ignore so=, leaving only the setting or default.
	if rules == "" and (colored_prefix or rl.isvariabletrue("colored-stats")) then
		local ls = os.getenv("LS_COLORS") or ""
		if colored_prefix then
			local socket = color_rule(ls, "so")
			if socket and socket ~= "01;35" then sequence = socket end
			sequence = color_rule(ls, "*.readline-colored-completion-prefix") or sequence
		end
	end
	if sequence == "" and colored_prefix then sequence = "01;35" end
	if sequence == "" then return nil end
	return "\x1b[" .. sequence .. "m"
end

-- True when highlighting should replace Clink's own prefix coloring.
function M.enabled()
	if not settings.get("rtpax.wildcard_highlight") then return false end
	-- An ellipsized common prefix has no room for per-character coloring.
	if (tonumber(rl.getvariable("completion-prefix-display-length")) or 0) > 0 then return false end
	return M.prefix_color() ~= nil
end

-- True when word contains a wildcard other than a trailing run of stars,
-- which Clink's own common-prefix coloring already handles.
function M.has_pattern(word)
	local magic = word:find("[*?]")
	return magic ~= nil and not word:sub(magic):match("^%*+$")
end

local function pathish(kind)
	return kind ~= nil and (kind:match("^file") ~= nil or kind:match("^dir") ~= nil)
end

-- Gives each match lacking a custom display of its own a highlighted display
-- for the pattern word. Matches that do not align with the pattern are shown
-- in their normal color.
function M.decorate(word, matches)
	local prefix = M.prefix_color()
	if not prefix then return matches end
	local patterns = { word }
	local expanded = rl.expandtilde(word)
	if expanded ~= word then patterns[2] = expanded end
	-- Readline shows only the final path component when every match is a
	-- file or directory.
	local printable = #matches > 0
	for _, match in ipairs(matches) do
		if not pathish(match.type) then printable = false break end
	end
	for _, match in ipairs(matches) do
		if not match.appenddisplay and (match.display == nil or match.display == ""
			or match.display == match.match) then
			local marks = M.marks(patterns, match.match, { cross = not pathish(match.type) })
			match.display = M.render(match.match, marks, prefix, rl.getmatchcolor(match), printable)
		end
	end
	return matches
end

return M
