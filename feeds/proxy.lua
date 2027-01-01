-- =============================================================================
-- feeds - Proxy from Windows Settings
--
-- Browsers use the proxy in the Windows settings, but curl does not know it.
-- This asks the dictionary's windows_proxy.lua for it, and remembers the
-- answers, because finding a proxy can take seconds.
-- =============================================================================

-- A laptop can move to another network, so answers are not kept forever.
local KEEP_SECONDS = 10 * 60
local FROM_SCRIPT = "Windows PAC" -- what windows_proxy.lua calls it

local Finder = {}
Finder.__index = Finder

local M = {}

--- Return the scheme and host of `url` in lower case, and its address
--- without the path, which a proxy script need not know.
local function split_url(url)
    local scheme, authority = url:match("^(%a+)://([^/?#]+)")
    if not scheme then
        return nil
    end
    authority = authority:gsub("^.*@", "")
    local host = authority:match("^%[.-%]") or authority:match("^[^:]*")
    scheme = scheme:lower()
    return scheme, host:lower(), scheme .. "://" .. authority .. "/"
end

local function is_this_computer(host)
    return host == "localhost" or host:match("^127%.") ~= nil
        or host == "[::1]"
end

--- Return whether curl finds a proxy for `scheme` in its own variables.
function Finder:has_variable(scheme)
    for _, name in ipairs({ scheme .. "_proxy", "all_proxy" }) do
        for _, spelling in ipairs({ name, name:upper() }) do
            local value = self.getenv(spelling)
            if value and value ~= "" then
                return true
            end
        end
    end
    return false
end

--- Pass `message` to `show` unless that was done before.
function Finder:show_once(show, message)
    if not self.shown[message] then
        self.shown[message] = true
        show(message)
    end
end

--- Ask Windows for the proxy of `origin`. Returns "" for none. Raises an
--- error when the settings or the proxy script do not work.
function Finder:ask_windows(origin)
    local settings = self.resolver.settings()
    if self.now() < self.next_detection then
        settings.auto_detect = false
    end
    local proxy, source, warning = self.resolver.resolve(origin, settings)
    if settings.auto_detect and source ~= FROM_SCRIPT then
        -- The network announces no proxy script; do not look again soon.
        self.next_detection = self.now() + KEEP_SECONDS
    end
    if warning then
        self:show_once(self.warn, warning)
    end
    return proxy
end

function Finder:look_up(origin)
    local ok, proxy = pcall(self.ask_windows, self, origin)
    if not ok then
        self:show_once(self.warn, "find the proxy: " .. tostring(proxy)
            .. "; continuing without one. Set HTTPS_PROXY if this network "
            .. "needs it")
        return nil
    end
    if proxy == "" then
        return nil
    end
    self:show_once(self.report, "proxy from Windows settings: " .. proxy)
    return proxy
end

--- Return the proxy for `url`, or nil to let curl decide.
function Finder:find(url)
    local scheme, host, origin = split_url(url)
    if not scheme or is_this_computer(host) or self:has_variable(scheme) then
        return nil
    end
    local known = self.known[origin]
    if not known or self.now() >= known.expires then
        known = {
            proxy = self:look_up(origin),
            expires = self.now() + KEEP_SECONDS,
        }
        self.known[origin] = known
    end
    return known.proxy
end

--- Return a function that finds the proxy for an address. `resolver` is
--- dictionary_web/windows_proxy.lua. `tools` has getenv(name), now() in
--- seconds, report(message) and warn(message).
function M.new(resolver, tools)
    local finder = setmetatable({
        resolver = resolver,
        getenv = tools.getenv,
        now = tools.now,
        report = tools.report,
        warn = tools.warn,
        known = {}, -- by address without path
        shown = {}, -- messages
        next_detection = 0,
    }, Finder)
    return function(url)
        return finder:find(url)
    end
end

return M
