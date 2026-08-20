-- Load the startup monitor before the other scripts in this profile.  The
-- monitor guards against being initialized again when Clink later reaches
-- startupmonitor.lua during its normal script scan.
local source = debug.getinfo(1, "S").source
local filename = source:sub(1, 1) == "@" and source:sub(2) or source
local directory = filename:match("^(.*[\\/])") or ""
dofile(directory .. "startupmonitor.lua")