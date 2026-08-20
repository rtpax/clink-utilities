settings.add(
	"rtpax.nohistory",
	true,
	"Honor NOHISTORY when saving history",
	"Suppresses command history when NOHISTORY is set to a value other than 0, false, no, or an empty string."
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

