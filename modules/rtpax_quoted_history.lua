-- Quote-insensitive history matching for autosuggest.
--
-- Clink only shows a suggestion that extends the typed text, so a history line
-- whose quotes differ from what was typed (`msbuild App` versus
-- `msbuild "AppSuite\AppSuite Desktop.sln"`) is offered in an equivalent
-- form that keeps the typed quotes and moves the rest:
-- `msbuild App"Suite\AppSuite Desktop.sln"`.  Keys that accept
-- suggestions are wrapped so that, as soon as such a suggestion is inserted,
-- the line is edited back to the history line's own quoting.
--
-- Two lines are treated as equivalent when they have the same characters apart
-- from quotes, and every whitespace or CMD operator character is quoted in
-- both or in neither, so CMD and programs split them into the same arguments.

local M = {}

local quote = 34 -- '"'
local delimiters = { [" "] = true, ["\t"] = true, ["&"] = true, ["|"] = true, ["<"] = true, [">"] = true, ["^"] = true }

-- prefix (as offered) -> the history line's form of it, for the current line.
local rewrites = {}

local function caseless()
	local mode = settings.get("match.ignore_case")
	return mode ~= false and mode ~= "off"
end

local function same(a, b, ignore_case)
	if a == b then return true end
	-- Only ASCII letters fold; other bytes (UTF-8 sequences) must match exactly.
	return ignore_case and a:byte() < 128 and b:byte() < 128 and a:lower() == b:lower()
end

-- Removes quotes and, when ignoring case, folds ASCII case.  If the stripped
-- typed text isn't a prefix of a stripped history line, match() fails too.
function M.strip(text, ignore_case)
	text = text:gsub('"', "")
	if ignore_case then text = text:gsub("%u", string.lower) end
	return text
end

M.caseless = caseless

-- Returns the suggestion for `typed` from history line `candidate`, or nil when
-- the candidate doesn't extend it.  The suggestion starts with the typed text
-- (in the candidate's capitalization) and is followed by the rest of the
-- candidate, with a quote inserted where needed to keep the two equivalent.
function M.match(typed, candidate, ignore_case)
	if ignore_case == nil then ignore_case = caseless() end
	local out = {}
	local ti, ci = 1, 1
	local in_typed, in_candidate = false, false
	local typed_len, candidate_len = #typed, #candidate
	while ti <= typed_len do
		local t = typed:sub(ti, ti)
		if t == '"' then
			in_typed = not in_typed
			out[#out + 1] = t
		else
			while candidate:byte(ci) == quote do
				in_candidate = not in_candidate
				ci = ci + 1
			end
			if ci > candidate_len then return end
			local c = candidate:sub(ci, ci)
			if not same(t, c, ignore_case) then return end
			if in_typed ~= in_candidate and delimiters[t] then return end
			out[#out + 1] = c
			ci = ci + 1
		end
		ti = ti + 1
	end

	-- Make the quote state agree before appending the rest of the candidate:
	-- use the candidate's own quote if one comes next, else insert one.
	if in_typed ~= in_candidate then
		if candidate:byte(ci) == quote then
			ci = ci + 1
		else
			out[#out + 1] = '"'
		end
	end
	if ci > candidate_len then return end

	local prefix = table.concat(out)
	local original = candidate:sub(1, ci - 1)
	if prefix ~= original then
		rewrites[prefix] = original
	end
	return prefix .. candidate:sub(ci)
end

-- For a line starting with a suggestion offered for the current input line,
-- returns the offered prefix and the history line's form of it, else nil.
local function find_rewrite(line)
	local best
	for prefix in pairs(rewrites) do
		if #prefix <= #line and line:sub(1, #prefix) == prefix and (not best or #prefix > #best) then
			best = prefix
		end
	end
	if best then
		return best, rewrites[best]
	end
end

-- Returns `line` with the history line's quoting restored, or nil.
function M.rewrite(line)
	local prefix, original = find_rewrite(line)
	if prefix then
		return original .. line:sub(#prefix + 1)
	end
end

-- Restores the history line's quoting in the input line, keeping the cursor
-- on the same character.
function M.fix(buffer)
	local prefix, original = find_rewrite(buffer:getbuffer())
	if not prefix then return end
	local cursor = buffer:getcursor()
	buffer:beginundogroup()
	buffer:remove(1, #prefix + 1)
	buffer:setcursor(1)
	buffer:insert(original)
	buffer:endundogroup()
	if cursor > #prefix then
		buffer:setcursor(cursor + #original - #prefix)
	end
end

-- Runs a command that may insert a suggestion, then fixes the quoting.  The
-- undo group makes one undo step return to the typed text.
local function accept(buffer, command)
	local before = buffer:getbuffer()
	local group = not buffer.hassuggestion or buffer:hassuggestion()
	if group then buffer:beginundogroup() end
	rl.invokecommand(command, buffer:getargument())
	local changed = buffer:getbuffer() ~= before
	if changed then M.fix(buffer) end
	if group then buffer:endundogroup() end
	return changed
end

-- Readline commands that can insert a suggestion.
local commands = {
	"forward-char", "forward-byte", "end-of-line", "forward-word",
	"clink-forward-bigword", "cua-forward-char", "win-cursor-forward",
	"clink-insert-suggested-line", "clink-insert-suggested-full-word",
	"clink-insert-suggested-word", "clink-magic-suggest-space",
}

rtpax_quoted_history = rtpax_quoted_history or {}
local map = {}
for _, command in ipairs(commands) do
	local name = command:gsub("-", "_")
	rtpax_quoted_history[name] = function(buffer) accept(buffer, command) end
	map[command] = [["luafunc:rtpax_quoted_history.]] .. name .. [["]]
end
-- Accepts the line after fixing it, so the history form is what runs.
function rtpax_quoted_history.clink_accept_suggested_line(buffer)
	if accept(buffer, "clink-insert-suggested-line") then
		rl.invokecommand("accept-line")
	end
end
map["clink-accept-suggested-line"] = [["luafunc:rtpax_quoted_history.clink_accept_suggested_line"]]
M.commands = map

clink.onbeginedit(function() rewrites = {} end)

local ok, rebind = pcall(require, "rtpax_rebind")
if not ok and not tostring(rebind):find("module 'rtpax_rebind' not found", 1, true) then error(rebind, 0) end
if ok and rl and rl.setbinding then
	-- Default vi-command keys aren't listable while emacs is the current keymap.
	rebind(map, { [["l"]], [["$"]], [[" "]] })
end

return M
