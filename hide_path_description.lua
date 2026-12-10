-- Clink 1.9.34+ describes every command match found through %PATH% as "PATH".
-- Match filters can't change descriptions, but the match builder keeps the
-- first of two identical matches, so this generator adds the same PATH matches
-- without a description just before Clink's executable generator (priority 50).
settings.add("rtpax.path_description", false, "Show 'PATH' next to commands found in PATH")

local function has_extension(name, extensions)
	local extension = name:match("%.[^.\\/]*$")
	return extension and extensions[extension:lower()]
end

local function add_path_matches(word, match_builder)
	local extensions = {}
	for _, extension in ipairs((os.getenv("pathext") or ""):explode(";")) do
		if extension ~= "" then extensions[extension:lower()] = true end
	end
	for _, dir in ipairs((os.getenv("path") or ""):explode(";")) do
		if dir ~= "" then
			for _, m in ipairs(clink.filematchesexact(dir.."\\"..word.."*")) do
				if m.type:find("file") and has_extension(m.match, extensions) then
					m.match = m.match:match("[^/\\]*$")
					match_builder:addmatch(m)
				end
			end
		end
	end
end

local generator = clink.generator(49)
function generator:generate(line_state, match_builder) -- luacheck: no self
	if settings.get("rtpax.path_description")
		or not settings.get("exec.enable") or not settings.get("exec.path")
		or line_state:getwordcount() ~= 1 then
		return false
	end
	-- Clink searches PATH only for bare names; also skip a line prefixed with
	-- whitespace when that turns executable completion off.
	local word = line_state:getendword()
	if word:find("[\\/:~]") then return false end
	if settings.get("exec.space_prefix") then
		local offset = line_state:getcommandoffset()
		if line_state:getline():sub(offset, offset):find("[ \t]") then return false end
	end
	add_path_matches(word, match_builder)
	return false
end
