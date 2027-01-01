-- =============================================================================
-- Tests for feeds/proxy.lua (run from the repository root)
-- =============================================================================

local proxy_mod = dofile("feeds/proxy.lua")

local SITE = "https://news.example.com/rss"

local function assert_equal(actual, expected)
    if actual ~= expected then
        error(string.format(
            "expected %s, got %s", tostring(expected), tostring(actual)
        ), 2)
    end
end

--- Create a finder with a stand-in for windows_proxy.lua. `parts` can have
--- auto_detect, answer (what resolve returns), failure and variables.
local function create_finder(parts)
    local test = { messages = {}, lookups = {}, time = 1000 }
    local function note(message)
        test.messages[#test.messages + 1] = message
    end
    local resolver = {
        settings = function()
            return { auto_detect = parts.auto_detect }
        end,
        resolve = function(origin, settings, select_proxies)
            test.lookups[#test.lookups + 1] = {
                origin = origin,
                auto_detect = settings.auto_detect,
            }
            if parts.failure then
                error(parts.failure, 0)
            end
            local list, source, warning = unpack(parts.answer)
            return select_proxies(list, "https"), source, warning
        end,
    }
    test.find_all = proxy_mod.new(resolver, {
        getenv = function(name)
            return (parts.variables or {})[name]
        end,
        now = function()
            return test.time
        end,
        report = note,
        warn = note,
    })
    test.find = function(url)
        return (test.find_all(url) or {})[1]
    end
    return test
end

local function test_proxy_is_found_and_reported_once()
    local test = create_finder({ answer = { "proxy:80", "Windows PAC" } })
    assert_equal(test.find(SITE), "proxy:80")
    assert_equal(test.find("https://other.test/"), "proxy:80")
    assert_equal(test.lookups[1].origin, "https://news.example.com/")
    assert_equal(#test.messages, 1)
    assert_equal(test.messages[1], "proxy from Windows settings: proxy:80")
end

local function test_every_proxy_for_the_scheme_is_returned()
    local test = create_finder({
        answer = { "http=a:1;https=first:80; https=second:80", "Windows PAC" },
    })
    assert_equal(table.concat(test.find_all(SITE), " "),
        "first:80 second:80")
    assert_equal(test.messages[1],
        "proxy from Windows settings: first:80, then second:80")
end

local function test_no_proxy_is_not_reported()
    local test = create_finder({ answer = { "", "Windows direct" } })
    assert_equal(test.find(SITE), nil)
    assert_equal(#test.messages, 0)
end

local function test_this_computer_needs_no_proxy()
    local test = create_finder({ answer = { "proxy:80" } })
    for _, host in ipairs({ "localhost", "127.0.0.1:8120", "[::1]:80" }) do
        assert_equal(test.find("http://" .. host .. "/feed"), nil)
    end
    assert_equal(#test.lookups, 0)
end

local function test_answers_are_kept_for_a_while()
    local parts = { answer = { "first:80" } }
    local test = create_finder(parts)
    test.find(SITE)
    parts.answer = { "second:80" }
    assert_equal(test.find(SITE), "first:80")
    test.time = test.time + 3600
    assert_equal(test.find(SITE), "second:80")
end

local function test_failed_detection_is_not_repeated_soon()
    local test = create_finder({
        auto_detect = true,
        answer = { "", "Windows direct" },
    })
    test.find(SITE)
    test.find("https://other.test/")
    assert_equal(test.lookups[1].auto_detect, true)
    assert_equal(test.lookups[2].auto_detect, false)
    test.time = test.time + 3600
    test.find(SITE)
    assert_equal(test.lookups[3].auto_detect, true)
end

local function test_working_detection_is_used_for_every_site()
    local test = create_finder({
        auto_detect = true,
        answer = { "", "Windows PAC" },
    })
    test.find(SITE)
    test.find("https://other.test/")
    assert_equal(test.lookups[2].auto_detect, true)
end

local function test_variables_come_first()
    for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "ALL_PROXY" }) do
        local test = create_finder({
            answer = { "proxy:80" },
            variables = { [name] = "http://mine:1" },
        })
        assert_equal(test.find(SITE), nil) -- curl reads the variable
        assert_equal(test.messages[1], "proxy from the variable " .. name
            .. "; the Windows settings are not used")
    end
end

local function test_problems_are_reported_once()
    local test = create_finder({ failure = "Windows error 12166" })
    assert_equal(test.find(SITE), nil)
    assert_equal(test.find("https://other.test/"), nil)
    assert_equal(#test.messages, 1)
    assert(test.messages[1]:find("Windows error 12166", 1, true))

    test = create_finder({ answer = { "fixed:80", "", "PAC failed" } })
    assert_equal(test.find(SITE), "fixed:80")
    assert_equal(test.messages[1], "PAC failed")
end

local TESTS = {
    test_proxy_is_found_and_reported_once,
    test_every_proxy_for_the_scheme_is_returned,
    test_no_proxy_is_not_reported,
    test_this_computer_needs_no_proxy,
    test_answers_are_kept_for_a_while,
    test_failed_detection_is_not_repeated_soon,
    test_working_detection_is_used_for_every_site,
    test_variables_come_first,
    test_problems_are_reported_once,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All feeds proxy tests passed (%d)", #TESTS))
