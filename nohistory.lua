settings.add(
	"rtpax.nohistory",
	true,
	"Don't save history while NOHISTORY is set",
	"Values 0, false, and no count as unset."
)

local history_allowed_values = {
	[""] = true,
	["0"] = true,
	["false"] = true,
	["no"] = true,
}

local function filter_history()
	if not settings.get("rtpax.nohistory") then
		return
	end

	local value = os.getenv("NOHISTORY")
	if value and not history_allowed_values[value:lower()] then
		return false
	end
end

clink.onhistory(filter_history)

