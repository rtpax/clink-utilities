settings.add(
    "rtpax.env_update",
    "http_proxy https_proxy no_proxy",
    "Keep local environment up to date with registry",
    "Space-separated variable names. Reads the user environment once per refresh, and the system environment only when needed. User values take precedence."
)

local skipped_update = false

local function get_env_from_reg(reg_path)
    local cmd = 'reg query "' .. reg_path .. '" 2>nul'
    local handle = io.popen(cmd)
    if not handle then
        clink.print("Environment update: unable to query " .. reg_path)
        return nil
    end
    local output = handle:read('*a')
    local ok = handle:close()
    if not output or not ok then
        clink.print("Environment update: unable to read " .. reg_path)
        return nil
    end

    local values = {}
    for line in output:gmatch('[^\r\n]+') do
        local name, value = line:match('^%s+(.-)%s+REG_[%w_]+%s+(.*)$')
        if name then
            values[name:lower()] = value:gsub('%s+$', '')
        end
    end
    return values
end

local function update_env_vars()
    local env_update = settings.get("rtpax.env_update")
    if env_update and type(env_update) == "string" then
        local variables = {}
        for var in string.gmatch(env_update, "%S+") do
            variables[#variables + 1] = var
        end
        if #variables == 0 then return end

        local user_values = get_env_from_reg("HKCU\\Environment")
        if not user_values then return end
        local system_values = {}
        for _, var in ipairs(variables) do
            if user_values[var:lower()] == nil then
                system_values = get_env_from_reg("HKLM\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment")
                if not system_values then return end
                break
            end
        end

        for _, var in ipairs(variables) do
            local envvar = clink.get_env(var)
            local regvar = user_values[var:lower()]
            if regvar == nil then
                regvar = system_values[var:lower()]
            end
            if envvar ~= regvar then
                os.setenv(var, regvar)
            end
        end
    end
end

clink.onendedit(function(line)
    if not line or line:find("^%s*$") then
        skipped_update = true
    else
        skipped_update = false
        update_env_vars()
    end
end)

clink.oncommand(function(command)
    if skipped_update then
        skipped_update = false
        update_env_vars()
    end
end)
