settings.add("rtpax.hide_files", false, "Hide file matches beside other matches for an empty word",
	"When completing an empty word, removes file and directory matches if any other\n"
	.. "kind of match is also available. For example, `clink config theme show ` then\n"
	.. "lists only themes. Type at least one character to include files and directories again.")

local function is_path(match)
	local kind = type(match) == "table" and match.type or nil
	kind = type(kind) == "string" and kind:match("^[^,]*") or ""
	return kind == "file" or kind == "dir"
end

-- Returns the matches without files and directories, or nil to leave them alone.
local function hide_paths(matches)
	local kept = {}
	for _, match in ipairs(matches) do
		if not is_path(match) then kept[#kept + 1] = match end
	end
	if #kept == 0 or #kept == #matches then return nil end
	return kept
end

-- Runs before generators that can stop generation, such as argmatchers.
local observer = clink.generator(-1000)
function observer:generate(line_state)
	if not settings.get("rtpax.hide_files") then return false end
	-- Matches are reused while typing within the word, so the end word seen here
	-- can be stale; compare against the live line when completion happens instead.
	local before_word = line_state:getline():sub(1, line_state:getendwordoffset() - 1)
	clink.onfiltermatches(function(matches)
		if rl.islineequal(before_word, true) then return hide_paths(matches) end
	end)
	return false
end

return { hide_paths = hide_paths }
