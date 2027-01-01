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

--- Return the proxies for `scheme` in a list such as "a:80;b:80" or
--- "http=a:80;https=b:80", joined with ";". Like windows_proxy.lua's
--- select_proxy, but a browser also tries the others when the first fails.
local function select_proxies(list, scheme)
    local special, general = {}, {}
    for entry in (list or ""):gmatch("[^;%s]+") do
        local name, address = entry:match("^(%a+)=(.+)$")
        if not name then
            general[#general + 1] = entry
        elseif name:lower() == scheme then
            special[#special + 1] = address
        end
    end
    return table.concat(#special > 0 and special or general, ";")
end

local function split_list(list)
    local entries = {}
    for entry in list:gmatch("[^;]+") do
        entries[#entries + 1] = entry
    end
    return entries
end

--- Return the variable in which curl finds a proxy for `scheme`, or nil.
function Finder:find_variable(scheme)
    for _, name in ipairs({ scheme .. "_proxy", "all_proxy" }) do
        for _, spelling in ipairs({ name, name:upper() }) do
            local value = self.getenv(spelling)
            if value and value ~= "" then
                return spelling
            end
        end
    end
end

--- Pass `message` to `show` unless that was done before.
function Finder:show_once(show, message)
    if not self.shown[message] then
        self.shown[message] = true
        show(message)
    end
end

--- Ask Windows for the proxies of `origin`. Returns a list, which is empty
--- for none. Raises an error when the settings or the script fail.
function Finder:ask_windows(origin)
    local settings = self.resolver.settings()
    if self.now() < self.next_detection then
        settings.auto_detect = false
    end
    local proxies, source, warning = self.resolver.resolve(
        origin, settings, select_proxies
    )
    if settings.auto_detect and source ~= FROM_SCRIPT then
        -- The network announces no proxy script; do not look again soon.
        self.next_detection = self.now() + KEEP_SECONDS
    end
    if warning then
        self:show_once(self.warn, warning)
    end
    return split_list(proxies)
end

function Finder:look_up(origin)
    local ok, proxies = pcall(self.ask_windows, self, origin)
    if not ok then
        self:show_once(self.warn, "find the proxy: " .. tostring(proxies)
            .. "; continuing without one. Set HTTPS_PROXY if this network "
            .. "needs it")
        return nil
    end
    if #proxies == 0 then
        return nil
    end
    self:show_once(self.report, "proxy from Windows settings: "
        .. table.concat(proxies, ", then "))
    return proxies
end

--- Return the proxies to try for `url`, or nil to let curl decide.
function Finder:find(url)
    local scheme, host, origin = split_url(url)
    if not scheme or is_this_computer(host) then
        return nil
    end
    local variable = self:find_variable(scheme)
    if variable then
        -- Its value can contain a password.
        self:show_once(self.report, "proxy from the variable " .. variable
            .. "; the Windows settings are not used")
        return nil
    end
    local known = self.known[origin]
    if not known or self.now() >= known.expires then
        known = {
            proxies = self:look_up(origin),
            expires = self.now() + KEEP_SECONDS,
        }
        self.known[origin] = known
    end
    return known.proxies
end

--- Return a function that finds the proxies for an address. `resolver` is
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
