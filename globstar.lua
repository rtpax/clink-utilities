settings.add("rtpax.globstar", true, "Complete ** across directory levels",
	"A ** path component matches zero or more directories. Requires match.wild.\n"
	.. "Applies to keys bound to complete or possible-completions when the script loads.")
settings.add("rtpax.globstar_depth", 32, "Maximum directory depth for **",
	"0 searches only the directory before the **.")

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

local function invoke(command, count)
	local result = rl.invokecommand(command, count)
	return result ~= nil and result ~= false and result ~= 0
end

local function split_pattern(word)
	word = word:gsub("/", "\\")
	local components = {}
	for component in word:gmatch("[^\\]+") do
		components[#components + 1] = component
	end
	local recursive = false
	for _, component in ipairs(components) do
		if component == "**" then recursive = true end
	end
	if not recursive then return nil end

	local magic = word:find("[*?]")
	local base = word:sub(1, magic - 1):match("^(.*\\)") or ""
	if base == "" and word:sub(2, 2) == ":" then base = word:sub(1, 2) end
	components = {}
	for component in word:sub(#base + 1):gmatch("[^\\]+") do
		components[#components + 1] = component
	end
	if word:sub(-1) == "\\" then components[#components + 1] = "" end
	return base, components
end

local function component_matches(pattern, name)
	-- Brackets are literal filename characters in Clink's wildcard syntax.
	pattern = pattern:gsub("[%[%]]", { ["["] = "[[]", ["]"] = "[]]" })
	return path.fnmatch(clink.lower(pattern), clink.lower(name), "e")
end

local function collect_matches(base, components, directories_only, depth_limit)
	local matches, seen, visited = {}, {}, {}
	local stack = { { directory = base, index = 1, depth = 0 } }
	local truncated = false
	local flags = {
		files = true, dirs = true, dirsuffix = false,
		hidden = settings.get("files.hidden") and rl.isvariabletrue("match-hidden-files"),
		system = settings.get("files.system"),
	}
	while #stack > 0 do
		if os.issignaled() then
			return nil, "recursive completion canceled."
		end
		local state = table.remove(stack)
		local key = clink.lower(state.directory) .. "\0" .. state.index
		if not visited[key] then
			visited[key] = true
			local component = components[state.index]
			local recursive = component == "**"
			local last = state.index == #components
			if recursive and not last then
				stack[#stack + 1] = { directory = state.directory, index = state.index + 1, depth = state.depth }
			end
			local finder = os.findfiles(state.directory .. "*", true, flags)
			if not finder then
				error("globstar.lua: cannot enumerate " .. state.directory .. "*")
			end
			while true do
				if os.issignaled() then break end
				local entry = finder:next()
				if not entry then break end
				if entry.name ~= "." and entry.name ~= ".." then
					local directory = entry.type:match("^dir") ~= nil
					local link = entry.type:find(",link", 1, true) ~= nil
					local name = state.directory .. entry.name
					if recursive or component_matches(component .. (last and "*" or ""), entry.name) then
						if last and (component ~= "" or directory) and (not directories_only or directory) then
							local match = name .. (directory and "\\" or "")
							local match_key = clink.lower(match)
							if not seen[match_key] then
								seen[match_key] = true
								matches[#matches + 1] = { match = match, type = entry.type }
							end
						end
						if directory and not link and (recursive or not last) then
							if state.depth < depth_limit then
								stack[#stack + 1] = {
									directory = name .. "\\",
									index = recursive and state.index or state.index + 1,
									depth = state.depth + 1,
								}
							else
								truncated = true
							end
						end
					end
				end
			end
			finder:close()
		end
	end
	if truncated then
		return matches, "directory depth limit (" .. depth_limit
			.. ") reached; results may be incomplete. Increase rtpax.globstar_depth to search deeper."
	end
	return matches
end

local function replace(buffer, start, text)
	buffer:remove(start, buffer:getcursor())
	buffer:setcursor(start)
	buffer:insert(text)
end

rtpax_globstar = rtpax_globstar or {}

local function filter_matches(matches, completion_type)
	-- Reuse Clink's dispatcher because recursive candidates cannot pass through
	-- its native, non-recursive selection stage first.
	local dispatch = clink._internal and clink._internal._send_onfiltermatches_event
	if not dispatch then error("globstar.lua: this Clink version does not expose match filtering") end
	local entries = {}
	for _, match in ipairs(matches) do
		local copy = {}
		for key, value in pairs(match) do copy[key] = value end
		entries[#entries + 1] = copy
	end
	local result = dispatch(entries, completion_type, true)
	if not result then return matches end
	local keep, filtered = {}, {}
	for _, match in ipairs(result) do
		keep[type(match) == "table" and match.match or match] = true
	end
	for _, match in ipairs(matches) do
		if keep[match.match] then filtered[#filtered + 1] = match end
	end
	return filtered
end

local function show_matches(buffer, start, matches, pattern)
	local query = buffer:getbuffer():sub(start, buffer:getcursor() - 1):gsub('"', "")
	local displayed = {}
	local prefix = highlight and highlight.enabled() and highlight.prefix_color()
	for index, match in ipairs(matches) do
		local copy = {}
		for key, value in pairs(match) do copy[key] = value end
		copy.type = "word"
		-- Display results undergo native selection too. Unique query-prefixed
		-- keys survive that selection; only the real path is shown to the user.
		copy.match = query .. index
		local color = rl.getmatchcolor(match)
		local marks = prefix and highlight.marks({ pattern }, match.match, { recursive = true })
		if marks then
			-- Color the text matched by the pattern's literal characters.
			copy.display = highlight.render(match.match, marks, prefix, color, false)
		else
			-- An empty file color must not inherit the synthetic word's bold style.
			copy.display = "\x1b[m" .. color .. match.match .. "\x1b[m"
		end
		displayed[#displayed + 1] = copy
	end
	local count = rl.setmatches(displayed)
	if count ~= #displayed then error("globstar.lua: could not install display entries") end
	if not invoke("possible-completions") then buffer:ding() end
end

local function complete_match(buffer, start, raw, match)
	local quoted = raw:sub(1, 1) == '"' or rl.needquotes(match.match)
	local path = match.type:match("^dir") and match.match:gsub("\\$", "") or match.match
	local text = (quoted and '"' or "") .. path
	local following = buffer:getbuffer():sub(buffer:getcursor())
	local function restore()
		buffer:remove(start, #buffer:getbuffer() - #following + 1)
		buffer:setcursor(start)
		buffer:insert(raw)
	end
	buffer:beginundogroup()
	replace(buffer, start, text)
	-- Keep following arguments outside a newly opened filename quote.
	if quoted and following ~= "" and following:sub(1, 1) ~= '"' then
		local cursor = buffer:getcursor()
		buffer:insert('"')
		buffer:setcursor(cursor)
	end
	-- A zero-distance backward move refreshes selection without accepting
	-- suggestions; Clink's forward-char accepts them even with count zero.
	local succeeded = invoke("backward-char", 0)
	if succeeded then
		local count = rl.setmatches({ match })
		if count ~= 1 then
			restore()
			buffer:endundogroup()
			error("globstar.lua: could not install the completed path")
		end
		succeeded = invoke("complete")
	end
	if not succeeded then restore() end
	buffer:endundogroup()
	if not succeeded then buffer:ding() end
end

-- Returns false without editing when this is not a globstar completion.
-- With list_only, lists the matches without editing the input.
function rtpax_globstar.try_complete(buffer, line_state, list_only)
	if not settings.get("rtpax.globstar") or not settings.get("match.wild")
		or buffer:getanchor() then
		previous = nil
		return false
	end
	local info = line_state:getwordinfo(line_state:getwordcount())
	if not info then return false end
	local start = info.offset
	local line, cursor = buffer:getbuffer(), buffer:getcursor()
	if info.quoted and line:sub(start - 1, start - 1) == '"' then start = start - 1 end
	local raw = line:sub(start, cursor - 1)
	local word = raw:gsub('"', ""):gsub("/", "\\")
	local base, components = split_pattern(word)
	if not base then
		previous = nil
		return false
	end
	-- Do not reinterpret a truncated pattern when the cursor is inside a word.
	local following = line:sub(cursor, cursor)
	if following ~= "" and not following:find('[%s"&|<>;()]') then return false end
	local depth_limit = settings.get("rtpax.globstar_depth")
	if type(depth_limit) ~= "number" or depth_limit < 0 or depth_limit % 1 ~= 0 then
		buffer:beginoutput()
		clink.print("globstar.lua: rtpax.globstar_depth must be a nonnegative integer.")
		buffer:ding()
		return true
	end
	local expanded_base = rl.expandtilde(base)
	local command_word = clink.lower(line_state:getword(line_state:getcommandwordindex()))
	local directories_only = command_word == "cd" or command_word == "chdir" or command_word == "pushd"
	local matches, warning = collect_matches(expanded_base, components, directories_only, depth_limit)
	if warning then
		buffer:beginoutput()
		clink.print("globstar.lua: " .. warning)
	end
	if not matches or #matches == 0 then
		previous = nil
		buffer:ding()
		return true
	end
	local _, last_lua = rl.getlastcommand()
	local listing = list_only or (previous and previous.line == line and previous.cursor == cursor
		and (last_lua == "rtpax_globstar.complete" or last_lua == "rtpax_preserve_wildcard.complete"))
	previous = nil
	matches = filter_matches(matches, listing and "?" or "\t")
	if #matches == 0 then
		buffer:ding()
		return true
	end
	table.sort(matches, function(a, b) return string.comparematches(a.match, a.type, b.match, b.type) end)
	if #matches == 1 and not list_only then
		complete_match(buffer, start, raw, matches[1])
		return true
	end
	local prefix = matches[1].match
	for index = 2, #matches do
		local length = string.matchlen(prefix, matches[index].match)
		if length >= 0 then prefix = prefix:sub(1, length) end
	end
	local replacement = raw
	if not listing then
		local full = false
		for _, match in ipairs(matches) do
			if clink.lower(prefix) == clink.lower(match.match) then
				full = true
				-- Entering a directory that is also a shared prefix would
				-- replace recursive sibling candidates with its direct contents.
				if match.type:match("^dir") then prefix = word end
				break
			end
		end
		if not full and rtpax_preserve_wildcard and settings.get("rtpax.preserve_wildcard") then
			prefix = rtpax_preserve_wildcard.preserve(word, prefix, matches, true)
		elseif prefix == "" then
			prefix = word
		end
		if prefix ~= word then
			replacement = (raw:sub(1, 1) == '"' or rl.needquotes(prefix)) and '"' .. prefix or prefix
			if raw:sub(1, 1) == '"' and raw:sub(-1) == '"' and #raw > 1 then
				replacement = replacement .. '"'
			end
		end
	end
	local changed = replacement ~= raw
	if changed then
		buffer:beginundogroup()
		replace(buffer, start, replacement)
		buffer:endundogroup()
	end
	if listing or not changed or rl.isvariabletrue("show-all-if-ambiguous") then
		if not changed or invoke("backward-char", 0) then
			show_matches(buffer, start, matches, expanded_base .. word:sub(#base + 1))
		else
			buffer:ding()
		end
	end
	previous = { line = buffer:getbuffer(), cursor = buffer:getcursor() }
	return true
end

function rtpax_globstar.complete(buffer, line_state)
	if not rtpax_globstar.try_complete(buffer, line_state) then
		if not invoke("complete") then buffer:ding() end
	end
end

function rtpax_globstar.list(buffer, line_state)
	if not rtpax_globstar.try_complete(buffer, line_state, true) then
		if not invoke("possible-completions") then buffer:ding() end
	end
end

local bindings = {
	complete = [["luafunc:rtpax_globstar.complete"]],
	["possible-completions"] = [["luafunc:rtpax_globstar.list"]],
}
rl.describemacro(bindings.complete, "Complete paths, expanding whole-component ** recursively")
rl.describemacro(bindings["possible-completions"], "List possible completions, expanding whole-component ** recursively")
-- Take over every key bound to the native commands, in every keymap. Only at
-- load, so keys bound to the native commands later stay native.
if rebind then rebind(bindings) end
clink.onbeginedit(function() previous = nil end)
