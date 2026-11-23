settings.add("rtpax.globstar", true, "Complete ** across directory levels",
	"A whole ** path component matches zero or more directories, subject to rtpax.globstar_depth.")
settings.add("rtpax.globstar_depth", 32, "Maximum globstar directory depth",
	"Maximum directory levels below the literal search root. Junctions count toward this limit. Zero searches only the root.")

local previous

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

local function pattern_matches(pattern, name)
	local parts, names, memo = {}, {}, {}
	for part in rl.expandtilde(pattern):gmatch("[^\\]+") do parts[#parts + 1] = part end
	for part in name:gmatch("[^\\]+") do names[#names + 1] = part end
	if pattern:sub(-1) == "\\" then parts[#parts + 1] = "" end
	if parts[#parts] ~= "**" then parts[#parts] = parts[#parts] .. "*" end
	local function matches(index, position)
		local key = index .. ":" .. position
		if memo[key] ~= nil then return memo[key] end
		local result
		if index > #parts then
			result = position > #names
		elseif parts[index] == "**" then
			result = matches(index + 1, position)
				or (position <= #names and matches(index, position + 1))
		else
			result = position <= #names and component_matches(parts[index], names[position])
				and matches(index + 1, position + 1)
		end
		memo[key] = result
		return result
	end
	return matches(1, 1)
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

local function preserved_pattern(word, matches, original)
	local directory = word:match("^(.*[/\\])") or ""
	-- Only advance the search root. Retaining the entire remaining expression
	-- avoids turning a whole-component ** into an embedded double star.
	local magic = original:find("[*?]")
	local suffix_start = (original:sub(1, magic - 1):match("^.*\\()")) or 1
	if suffix_start == 1 and original:sub(2, 2) == ":" then suffix_start = 3 end
	local suffix = original:sub(suffix_start)
	-- Wildcard directory components before ** cannot safely be rebased.
	if not suffix:match("^%*%*\\") and suffix ~= "**" then return original end
	for _, match in ipairs(matches) do
		if clink.lower(match.match:sub(1, #directory)) ~= clink.lower(directory) then
			return original
		end
	end
	local proposed = directory .. suffix
	for _, match in ipairs(matches) do
		if not pattern_matches(proposed, match.match) then return original end
	end
	return proposed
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

local function show_matches(buffer, start, matches)
	local query = buffer:getbuffer():sub(start, buffer:getcursor() - 1):gsub('"', "")
	local carrier = { { match = query .. "1", type = "word" } }
	local count = rl.setmatches(carrier)
	if count ~= 1 then error("globstar.lua: could not initialize the match list") end
	local displayed = {}
	for index, match in ipairs(matches) do
		local copy = {}
		for key, value in pairs(match) do copy[key] = value end
		copy.type = "word"
		-- Display results undergo native selection too. Unique query-prefixed
		-- keys survive that selection; only the real path is shown to the user.
		copy.match = query .. index
		copy.display = match.match
		displayed[#displayed + 1] = copy
	end
	-- The carrier matches the unchanged query. Only the display callback
	-- substitutes recursive results; Readline never inserts the carrier.
	local active, rendering = true, carrier
	clink.onfiltermatches(function()
		if active then
			clink.onfiltermatches(function()
				if active then return rendering end
			end)
		end
	end)
	clink.ondisplaymatches(function()
		if active then
			rendering = displayed
			return displayed
		end
	end)
	local succeeded = invoke("possible-completions")
	active = false
	if not succeeded then buffer:ding() end
end

local function complete_match(buffer, start, raw, match)
	local quoted = raw:sub(1, 1) == '"' or rl.needquotes(match.match)
	local path = match.type:match("^dir") and match.match:gsub("\\$", "") or match.match
	local text = (quoted and '"' or "") .. path
	buffer:beginundogroup()
	replace(buffer, start, text)
	-- Synchronize selection only after inserting the real, final path. Clink
	-- then supplies its normal closing quote, directory suffix, and space.
	local succeeded = invoke("forward-char", 0)
	if succeeded then
		local count = rl.setmatches({ match })
		if count ~= 1 then
			replace(buffer, start, raw)
			buffer:endundogroup()
			error("globstar.lua: could not install the completed path")
		end
		succeeded = invoke("complete")
	end
	if not succeeded then replace(buffer, start, raw) end
	buffer:endundogroup()
	if not succeeded then buffer:ding() end
end

-- Returns false without editing when this is not a globstar completion.
function rtpax_globstar.try_complete(buffer, line_state)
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
	local listing = previous and previous.line == line and previous.cursor == cursor
		and (last_lua == "rtpax_globstar.complete" or last_lua == "rtpax_preserve_suffix.complete")
	previous = nil
	matches = filter_matches(matches, listing and "?" or "\t")
	if #matches == 0 then
		buffer:ding()
		return true
	end
	table.sort(matches, function(a, b) return string.comparematches(a.match, a.type, b.match, b.type) end)
	if #matches == 1 then
		complete_match(buffer, start, raw, matches[1])
		return true
	end
	local prefix = matches[1].match
	for index = 2, #matches do
		local length = string.matchlen(prefix, matches[index].match)
		if length >= 0 then prefix = prefix:sub(1, length) end
	end
	local replacement = raw
	if not listing and prefix ~= "" then
		local full = false
		for _, match in ipairs(matches) do
			if clink.lower(prefix) == clink.lower(match.match) then full = true end
		end
		if not full and rtpax_preserve_suffix and settings.get("rtpax.preserve_suffix") then
			prefix = preserved_pattern(prefix, matches, word)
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
		if not changed or invoke("forward-char", 0) then
			show_matches(buffer, start, matches)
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

clink.onbeginedit(function() previous = nil end)
local binding = [["luafunc:rtpax_globstar.complete"]]
rl.describemacro(binding, "Complete paths, expanding whole-component ** recursively")
for _, keymap in ipairs({ "emacs", "vi-insert", "vi-command" }) do
	if rl.getbinding([["\C-i"]], keymap) == "complete" then
		rl.setbinding([["\C-i"]], binding, keymap)
	end
end
