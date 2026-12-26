-- =============================================================================
-- Tests for gitglance/auth.lua (run from the repository root)
-- =============================================================================

local auth_mod = dofile("gitglance/auth.lua")

local PASSWORD = "correct horse"
local PHONE = "192.168.1.7"
local LAPTOP = "192.168.1.8"
local TWELVE_HOURS = 12 * 60 * 60

--- Create an auth object with a settable clock and predictable crypto.
local function create_auth()
    local clock = { time = 1000 }
    local counter = 0
    local auth = auth_mod.new({
        cookie_name = "gitglance_session",
        password = PASSWORD,
        now = function()
            return clock.time
        end,
        random = function(count)
            counter = counter + 1
            return string.char(counter):rep(count)
        end,
        hmac = function(key, message)
            return key .. "|" .. message
        end,
    })
    return auth, clock
end

local function cookie_for(token)
    return "theme=dark; gitglance_session=" .. token .. "; other=1"
end

local function fail_logins(auth, address, count)
    for _ = 1, count do
        assert(auth:log_in(address, "wrong") == nil)
    end
end

local function test_right_password_logs_in()
    local auth = create_auth()
    local token = assert(auth:log_in(PHONE, PASSWORD))
    assert(token:match("^%x+$") and #token == 64)
    assert(auth:is_logged_in(cookie_for(token)))
    assert(auth:is_logged_in("gitglance_session=" .. token))
end

local function test_wrong_passwords_are_refused()
    for _, password in ipairs({ "", "correct", PASSWORD .. " " }) do
        local auth = create_auth()
        local token, wait_seconds = auth:log_in(PHONE, password)
        assert(token == nil and wait_seconds == 0)
    end
    local auth = create_auth()
    assert(auth:log_in(PHONE, nil) == nil)
end

local function test_only_the_login_cookie_is_removed()
    local auth = create_auth()
    assert(auth:remove_cookie(cookie_for("12ab")) == "theme=dark; other=1")
    assert(auth:remove_cookie("gitglance_session=x") == "")
    assert(auth:remove_cookie("my_gitglance_session=1; a=b=c")
        == "my_gitglance_session=1; a=b=c")
end

local function test_forged_cookies_are_refused()
    local auth = create_auth()
    local token = auth:log_in(PHONE, PASSWORD)
    assert(not auth:is_logged_in(nil))
    assert(not auth:is_logged_in(""))
    assert(not auth:is_logged_in("gitglance_session="))
    assert(not auth:is_logged_in(cookie_for(("0"):rep(64))))
    assert(not auth:is_logged_in("xgitglance_session=" .. token))
end

local function test_session_expires()
    local auth, clock = create_auth()
    local token = auth:log_in(PHONE, PASSWORD)
    clock.time = clock.time + TWELVE_HOURS - 1
    assert(auth:is_logged_in(cookie_for(token)))
    clock.time = clock.time + 1
    assert(not auth:is_logged_in(cookie_for(token)))
end

local function test_log_out_ends_only_that_session()
    local auth = create_auth()
    local first = auth:log_in(PHONE, PASSWORD)
    local second = auth:log_in(LAPTOP, PASSWORD)
    auth:log_out(cookie_for(first))
    auth:log_out(nil)
    assert(not auth:is_logged_in(cookie_for(first)))
    assert(auth:is_logged_in(cookie_for(second)))
end

local function test_five_wrong_tries_block_one_device()
    local auth, clock = create_auth()
    fail_logins(auth, PHONE, 5)
    local token, wait_seconds = auth:log_in(PHONE, PASSWORD)
    assert(token == nil and wait_seconds == 30)
    assert(auth:log_in(LAPTOP, PASSWORD))
    clock.time = clock.time + 30
    assert(auth:log_in(PHONE, PASSWORD))
end

local function test_next_wrong_try_blocks_again()
    local auth, clock = create_auth()
    fail_logins(auth, PHONE, 5)
    clock.time = clock.time + 30
    fail_logins(auth, PHONE, 1)
    local _, wait_seconds = auth:log_in(PHONE, PASSWORD)
    assert(wait_seconds == 30)
end

local function test_success_clears_wrong_tries()
    local auth = create_auth()
    fail_logins(auth, PHONE, 4)
    assert(auth:log_in(PHONE, PASSWORD))
    fail_logins(auth, PHONE, 4)
    assert(auth:log_in(PHONE, PASSWORD))
end

local function test_generated_password()
    local password = auth_mod.generate_password(function(count)
        return string.char(0, 31, 32, 255):rep(count / 4)
    end)
    assert(password == "0z0z-0z0z-0z0z", password)
end

local TESTS = {
    test_right_password_logs_in,
    test_wrong_passwords_are_refused,
    test_only_the_login_cookie_is_removed,
    test_forged_cookies_are_refused,
    test_session_expires,
    test_log_out_ends_only_that_session,
    test_five_wrong_tries_block_one_device,
    test_next_wrong_try_blocks_again,
    test_success_clears_wrong_tries,
    test_generated_password,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All gitglance auth tests passed (%d)", #TESTS))
