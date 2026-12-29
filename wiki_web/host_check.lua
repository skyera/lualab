--------------------------------------------------------------------------------
-- host_check.lua
-- Host header validation: blocks DNS rebinding from public websites.
--------------------------------------------------------------------------------

local M = {}

local LOOPBACK = { ["127.0.0.1"] = true, ["localhost"] = true }

local function is_ipv4(name)
    local octets = { name:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
    if #octets ~= 4 then
        return false
    end
    for _, octet in ipairs(octets) do
        if tonumber(octet) > 255 then
            return false
        end
    end
    return true
end

-- Single-label and .local names: an attacker cannot normally register these
-- in public DNS, unlike a full domain name.
local function is_local_name(name)
    local label = name:match("^(.+)%.local$") or name
    return label:match("^[%w%-]+$") ~= nil and label:match("%a") ~= nil
end

--- Return whether a request's Host header may access the server on `port`.
--- `options.lan` accepts LAN addresses and names; `options.allowed` is a set
--- of extra lowercase names accepted in every mode.
function M.is_allowed(host, port, options)
    local name, supplied_port = (host or ""):lower():match("^(.-):(%d+)$")
    if not name or tonumber(supplied_port) ~= port then
        return false
    end
    if LOOPBACK[name] or options.allowed[name] then
        return true
    end
    return options.lan and (is_ipv4(name) or is_local_name(name))
end

return M
