-- quoted_completion autosuggest strategy: like the built-in "completion"
-- strategy, but also suggests completions that need quotes when the word was
-- typed without one, so `clink config theme show 4` finds
-- `"4-bit Enhanced Defaults"`.
--
-- The built-in strategy skips those matches: an inline suggestion has to
-- extend the typed text, and the opening quote would go before it.  Here the
-- quote is moved after the typed text instead (`4"-bit Enhanced Defaults" `),
-- and the keys that accept suggestions put it back in front of the word (see
-- modules/rtpax_quoted_history.lua).

if not clink.suggester then return end

local function load_module(name)
	-- Shared code lives in the modules directory beside this script.
	if clink.addpackagepath then clink.addpackagepath() end
	local ok, result = pcall(require, name)
	if ok then return result end
	if not tostring(result):find("module '" .. name .. "' not found", 1, true) then error(result, 0) end
end

local quoted = load_module("rtpax_quoted_history")
if not quoted then return end

local function suggest(_, line_state, matches, limit)
	-- Autosuggest only: the built-in strategy already adds the opening quote to
	-- suggestion-list entries.
	if limit then return end
	local text = line_state:getline()
	local cursor = line_state:getcursor()
	if cursor <= #text then return end
	local count = line_state:getwordcount()
	if count < 1 then return end
	local info = line_state:getwordinfo(count)
	if info.offset >= cursor or info.quoted or matches:getsuppressquoting() then return end
	local typed = text:sub(info.offset)
	if typed:find('"', 1, true) then return end

	-- Take the first match the built-in strategy would consider, in match
	-- order; when it doesn't need quotes, leave it to the built-in strategy.
	for i = 1, 99 do
		local match = matches:getmatch(i)
		if not match then return end
		if match ~= typed and string.matchlen(match, typed) == #typed then
			if not rl.needquotes(match) then return end
			-- The line as completion would leave it, as in the built-in strategy's
			-- suggestion-list form: closing quote only with an append character.
			local candidate = '"' .. match
			local append = matches:getappendchar(i)
			if append and append ~= "" then candidate = candidate .. '"' .. append end
			local suggestion = quoted.match(text, text:sub(1, info.offset - 1) .. candidate)
			if suggestion then return suggestion, 1 end
			return
		end
	end
end

clink.suggester("quoted_completion").suggest = suggest
