--------------------------------------------------------------------------------
-- login.lua
-- The login of the hub for visitors from other computers: one password,
-- checked by gitglance/auth.lua.
--------------------------------------------------------------------------------

local openssl = require("openssl")
local querystring = require("querystring")
local uv = require("uv")
local auth_mod = require("../gitglance/auth")

local COOKIE_NAME = "apphub_session"
local PASSWORD_VARIABLE = "APPHUB_PASSWORD"
local MIN_PASSWORD_LENGTH = 8
local MAX_BODY_BYTES = 4096

local M = {}

--- Creates the login state. Its password comes from APPHUB_PASSWORD, or is a
--- new one. Returns the state, the password and whether it is new; or nil and
--- an error.
function M.create_auth()
    local chosen = os.getenv(PASSWORD_VARIABLE)
    if chosen and #chosen < MIN_PASSWORD_LENGTH then
        return nil, string.format("%s needs at least %d characters",
            PASSWORD_VARIABLE, MIN_PASSWORD_LENGTH)
    end
    -- The apps must not get to know it.
    uv.os_unsetenv(PASSWORD_VARIABLE)
    local password = chosen or auth_mod.generate_password(openssl.random)
    local auth = auth_mod.new({
        cookie_name = COOKIE_NAME,
        password = password,
        now = os.time,
        random = openssl.random,
        hmac = function(key, message)
            return openssl.hmac.digest("sha256", message, key, true)
        end,
    })
    return auth, password, chosen == nil
end

--- Calls `callback` with the request body, or nil if it is too large.
local function read_body(req, callback)
    local chunks, size = {}, 0
    req:on("data", function(chunk)
        size = size + #chunk
        if size <= MAX_BODY_BYTES then
            table.insert(chunks, chunk)
        end
    end)
    req:on("end", function()
        callback(size <= MAX_BODY_BYTES and table.concat(chunks) or nil)
    end)
end

--- Checks the password in a login form. Calls `callback` with the cookie of
--- the new session, or with nil, a status and a message.
function M.check_form(auth, req, callback)
    read_body(req, function(body)
        if not body then
            callback(nil, 413, "The login is too large.")
            return
        end
        local peer = req.socket:address()
        local token, wait_seconds = auth:log_in(
            peer and peer.ip or "unknown", querystring.parse(body).password
        )
        if token then
            callback(auth:build_cookie(token))
        elseif wait_seconds == 0 then
            callback(nil, 401, "Wrong password. Try again.")
        else
            callback(nil, 429, string.format(
                "Too many wrong tries. Wait %d seconds.", wait_seconds
            ))
        end
    end)
end

return M
