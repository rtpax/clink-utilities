-- This file is also loaded by 00_startupmonitor.lua so profiling begins before
-- the other profile scripts.  Clink loads it again in the normal script scan.
if _G.rtpax_startupmonitor_loaded then
	return
end
_G.rtpax_startupmonitor_loaded = true

settings.add(
	"rtpax.startupmonitor",
	false,
	"Measure startup time of Clink",
	"Measures time spent in each Lua source file from the beginning of profile script loading through the first prompt."
)

if not settings.get("rtpax.startupmonitor") then
	return
end

local previous_hook = debug.gethook()
if previous_hook then
	local warned = false
	clink.onbeginedit(function()
		if not warned then
			warned = true
			clink.print("Clink startup monitor: another Lua debug hook is active; profiling was skipped.")
		end
	end)
	return
end

local clock = os.clock
local getinfo = debug.getinfo
local started_at = clock()
local last_at = started_at
local totals = {}
local finished = false
local native_source = "<Clink native / outside Lua>"
local own_source = getinfo(1, "S").source
local active_source = own_source

local function normalize_source(source)
	if not source or source == "" then
		return native_source
	end
	if source:sub(1, 1) == "@" then
		return source:sub(2)
	end
	return source
end

local function charge(now)
	local elapsed = now - last_at
	if elapsed > 0 then
		local source = normalize_source(active_source)
		totals[source] = (totals[source] or 0) + elapsed
	end
	last_at = now
end

-- Find the Lua source which owns the current work.  C calls (including
-- io.popen(), file access, and settings APIs) are charged to their nearest Lua
-- caller, which is generally the script responsible for startup latency.
local function find_lua_source(level)
	-- Account for this helper's own stack frame.  The levels passed by the
	-- hook are relative to profiler_hook(), not find_lua_source().
	level = level + 1
	while true do
		local info = getinfo(level, "S")
		if not info then
			return nil
		end
		if info.what ~= "C" then
			return info.source
		end
		level = level + 1
	end
end

local function profiler_hook(event)
	charge(clock())

	-- Return hooks run immediately before leaving the function, so level 3 is
	-- its caller.  For all other hooks level 2 is the function being entered or
	-- executed.  Looking past C frames keeps blocking native calls attributed to
	-- the Lua script which invoked them.
	if event == "return" or event == "tail return" then
		active_source = find_lua_source(3)
	else
		active_source = find_lua_source(2)
	end

	-- Do not include time spent inside the profiler itself in script totals.
	last_at = clock()
end

debug.sethook(profiler_hook, "cr")

local function report()
	if finished then
		return
	end
	finished = true

	local ended_at = clock()
	charge(ended_at)
	debug.sethook()

	local rows = {}
	local accounted = 0
	for source, elapsed in pairs(totals) do
		accounted = accounted + elapsed
		if elapsed >= 0.0001 then
			rows[#rows + 1] = { source = source, elapsed = elapsed }
		end
	end
	table.sort(rows, function(left, right)
		if left.elapsed == right.elapsed then
			return left.source:lower() < right.source:lower()
		end
		return left.elapsed > right.elapsed
	end)

	local total = ended_at - started_at
	local unaccounted = math.max(0, total - accounted)
	clink.print("")
	clink.print(string.format(
		"Clink startup profile: %.1f ms measured work + %.1f ms profiler overhead",
		accounted * 1000,
		unaccounted * 1000
	))
	for _, row in ipairs(rows) do
		local percentage = accounted > 0 and row.elapsed * 100 / accounted or 0
		clink.print(string.format("  %8.1f ms  %5.1f%%  %s", row.elapsed * 1000, percentage, row.source))
	end

	if unaccounted >= 0.0001 then
		clink.print(string.format(
			"  %8.1f ms           <profiler overhead / unattributed>",
			unaccounted * 1000
		))
	end
	clink.print("")
end

-- Prompt filters run after oninject, onbeginedit, onprovideline, history
-- initialization, and the other startup work.  A very late priority captures
-- the cost of earlier prompt filters before printing the report once.
local reporter = clink.promptfilter(1000000000)
function reporter:filter()
	report()
end

-- Normally the prompt filter above reports.  This fallback handles sessions
-- where prompt filtering has been disabled.
clink.onprovideline(function()
	if not settings.get("clink.promptfilter") then
		report()
	end
end)