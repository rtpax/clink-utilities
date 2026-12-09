-- quoted_history autosuggest strategy: like the built-in "history" strategy,
-- but quotes don't have to match, so `msbuild App` finds
-- `msbuild "AppSuite\AppSuite Desktop.sln" /p:Configuration=Debug`.
-- See modules/rtpax_quoted_history.lua for how the suggestion is formed.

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

-- Newest first: { line, stripped } with stripped filled in on demand.
local entries, entries_count, entries_last, entries_caseless

local function history_entries(ignore_case)
	local count = rl.gethistorycount()
	local last = count > 0 and rl.gethistoryitems(count, count)[1].line or nil
	if entries and count == entries_count and last == entries_last and ignore_case == entries_caseless then
		return entries
	end
	entries, entries_count, entries_last, entries_caseless = {}, count, last, ignore_case
	local items = count > 0 and rl.gethistoryitems(1, count) or {}
	local seen = {}
	for index = #items, 1, -1 do
		local line = items[index].line
		if not seen[line] then
			seen[line] = true
			entries[#entries + 1] = { line = line }
		end
	end
	return entries
end

local function suggest(_, line_state, _, limit)
	-- Autosuggest only: suggestion-list entries can't move the typed quotes.
	if limit then return end
	local text = line_state:getline()
	if text == "" then return end

	local ignore_case = quoted.caseless()
	local key = quoted.strip(text, ignore_case)
	for _, entry in ipairs(history_entries(ignore_case)) do
		entry.stripped = entry.stripped or quoted.strip(entry.line, ignore_case)
		if entry.stripped:sub(1, #key) == key then
			local suggestion = quoted.match(text, entry.line, ignore_case)
			if suggestion then return suggestion, 1 end
		end
	end
end

clink.suggester("quoted_history").suggest = suggest
