-- Rebinds keys from one command to another, in every keymap.
--
-- `map` is { [from] = to }, where both are Readline command names or quoted
-- macros such as [["luafunc:name"]]. Clink can only list the keys of the
-- current keymap, so those keys (plus Tab and Alt-=, the usual defaults) are
-- checked in each keymap and rebound wherever they are bound to a `from`.
-- `extra_keys` optionally lists more keys to check (same quoted form).
local keymaps = { "emacs", "vi-insert", "vi-command" }
local defaults = { [["\C-i"]], [["\M-="]] }

return function(map, extra_keys)
	local keys, seen = {}, {}
	local function add(key)
		if not seen[key] then
			seen[key] = true
			keys[#keys + 1] = key
		end
	end
	for _, key in ipairs(defaults) do add(key) end
	for _, key in ipairs(extra_keys or {}) do add(key) end
	if rl.getcommandbindings then
		for from in pairs(map) do
			local info = rl.getcommandbindings(from, true)
			for _, key in ipairs(info and info.keys or {}) do add(key) end
		end
	end
	for _, keymap in ipairs(keymaps) do
		for _, key in ipairs(keys) do
			local to = map[rl.getbinding(key, keymap)]
			if to then rl.setbinding(key, to, keymap) end
		end
	end
end
