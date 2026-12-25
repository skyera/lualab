-- =============================================================================
-- gitglance - Login
--
-- Checks one shared password, keeps login sessions in memory and slows down
-- guessing. The clock and crypto functions are passed in, so plain LuaJIT
-- can test it.
-- =============================================================================

local COOKIE_NAME = "gitglance_session"
local SESSION_SECONDS = 12 * 60 * 60
local TOKEN_BYTES = 32
local HMAC_KEY_BYTES = 32

local MAX_WRONG_TRIES = 5
local BLOCK_SECONDS = 30
local FORGET_TRIES_SECONDS = 10 * 60

-- 32 characters (5 bits each) without the look-alikes i, l, o and u.
local PASSWORD_ALPHABET = "0123456789abcdefghjkmnpqrstvwxyz"
local PASSWORD_LENGTH = 12
local PASSWORD_GROUP_LENGTH = 4

local M = {}

local Auth = {}
Auth.__index = Auth

-- =============================================================================
-- Helpers
-- =============================================================================

local function to_hex(bytes)
    return (bytes:gsub(".", function(character)
        return string.format("%02x", character:byte())
    end))
end

--- Compare two strings without revealing where they differ. Hashing with a
--- random key makes the comparison time useless to an attacker.
local function is_same_secret(auth, left, right)
    return auth.hmac(auth.hmac_key, left) == auth.hmac(auth.hmac_key, right)
end

local function read_session_token(cookie_header)
    for cookie in (cookie_header or ""):gmatch("[^;%s]+") do
        local name, value = cookie:match("^([^=]+)=(%x+)$")
        if name == COOKIE_NAME then
            return value
        end
    end
end

local function remove_expired_sessions(auth)
    local now = auth.now()
    for token, expires_at in pairs(auth.sessions) do
        if now >= expires_at then
            auth.sessions[token] = nil
        end
    end
end

local function forget_old_tries(auth)
    local now = auth.now()
    for address, tries in pairs(auth.wrong_tries) do
        if now - tries.last_at >= FORGET_TRIES_SECONDS then
            auth.wrong_tries[address] = nil
        end
    end
end

local function record_wrong_try(auth, address)
    local tries = auth.wrong_tries[address] or { count = 0 }
    tries.count = tries.count + 1
    tries.last_at = auth.now()
    auth.wrong_tries[address] = tries
end

--- Return how many seconds `address` still has to wait, 0 if it may try.
local function get_wait_seconds(auth, address)
    local tries = auth.wrong_tries[address]
    if not tries or tries.count < MAX_WRONG_TRIES then
        return 0
    end
    return math.max(0, tries.last_at + BLOCK_SECONDS - auth.now())
end

-- =============================================================================
-- Public API
-- =============================================================================

--- Make a readable random password such as "7kfm-q2xd-9wbt" (60 bits).
--- `random(count)` must return that many secure random bytes.
function M.generate_password(random)
    local characters = {}
    for _, byte in ipairs({ random(PASSWORD_LENGTH):byte(1, -1) }) do
        local position = byte % #PASSWORD_ALPHABET + 1
        characters[#characters + 1] =
            PASSWORD_ALPHABET:sub(position, position)
    end
    local groups = {}
    local text = table.concat(characters)
    for start = 1, #text, PASSWORD_GROUP_LENGTH do
        groups[#groups + 1] =
            text:sub(start, start + PASSWORD_GROUP_LENGTH - 1)
    end
    return table.concat(groups, "-")
end

--- Create the login state. `options` has `password`, `now()` in seconds,
--- `random(count)` and `hmac(key, message)`.
function M.new(options)
    return setmetatable({
        password = options.password,
        now = options.now,
        random = options.random,
        hmac = options.hmac,
        hmac_key = options.random(HMAC_KEY_BYTES),
        sessions = {},
        wrong_tries = {},
    }, Auth)
end

--- Check a password sent from `address`. Returns a session token, or nil
--- and the seconds to wait: 0 for a wrong password, more when blocked.
function Auth:log_in(address, password)
    forget_old_tries(self)
    local wait_seconds = get_wait_seconds(self, address)
    if wait_seconds > 0 then
        return nil, wait_seconds
    end
    if type(password) ~= "string"
        or not is_same_secret(self, password, self.password) then
        record_wrong_try(self, address)
        return nil, 0
    end
    self.wrong_tries[address] = nil
    remove_expired_sessions(self)
    local token = to_hex(self.random(TOKEN_BYTES))
    self.sessions[token] = self.now() + SESSION_SECONDS
    return token
end

--- Report whether a Cookie header (or nil) holds a live session.
function Auth:is_logged_in(cookie_header)
    local token = read_session_token(cookie_header)
    local expires_at = token and self.sessions[token]
    return expires_at ~= nil and self.now() < expires_at
end

--- End the session in a Cookie header, if there is one.
function Auth:log_out(cookie_header)
    local token = read_session_token(cookie_header)
    if token then
        self.sessions[token] = nil
    end
end

--- Build a Set-Cookie value; a nil `token` removes the cookie. There is no
--- Secure flag because the server only speaks plain HTTP.
function M.build_cookie(token)
    return string.format(
        "%s=%s; Path=/; HttpOnly; SameSite=Lax; Max-Age=%d",
        COOKIE_NAME,
        token or "",
        token and SESSION_SECONDS or 0
    )
end

return M
