#!/usr/bin/env luajit
--------------------------------------------------------------------------------
-- test_host_check.lua
-- Host header rules for localhost mode, LAN mode and explicitly allowed names.
--------------------------------------------------------------------------------

local root = (arg[0]:gsub("\\", "/"):match("^(.*)/") or ".") .. "/../.."
package.path = root .. "/wiki_web/?.lua;" .. package.path

local host_check = require("host_check")

local PORT = 8115
local LOCALHOST = { lan = false, allowed = {} }
local LAN = { lan = true, allowed = {} }

local function expect(host, options, expected)
    local actual = host_check.is_allowed(host, PORT, options)
    if actual ~= expected then
        error(string.format(
            "%s: expected %s, got %s",
            tostring(host),
            tostring(expected),
            tostring(actual)
        ), 2)
    end
end

local function test_loopback_names_always_work()
    for _, options in ipairs({ LOCALHOST, LAN }) do
        expect("127.0.0.1:8115", options, true)
        expect("localhost:8115", options, true)
        expect("LOCALHOST:8115", options, true)
    end
end

local function test_localhost_mode_rejects_other_names()
    expect("192.168.1.50:8115", LOCALHOST, false)
    expect("nano.local:8115", LOCALHOST, false)
    expect("nano:8115", LOCALHOST, false)
    expect("evil.example:8115", LOCALHOST, false)
end

local function test_lan_mode_accepts_local_names()
    expect("192.168.1.50:8115", LAN, true)
    expect("nano.local:8115", LAN, true)
    expect("Wiki-PC.local:8115", LAN, true)
    expect("nano:8115", LAN, true)
end

local function test_lan_mode_rejects_public_names()
    expect("evil.example:8115", LAN, false)
    expect("nano.local.evil.com:8115", LAN, false)
    expect("192.168.1.50.evil.com:8115", LAN, false)
    expect("evil.com.local:8115", LAN, false)
end

local function test_malformed_hosts_are_rejected()
    expect(nil, LAN, false)
    expect("", LAN, false)
    expect("localhost", LAN, false)
    expect(":8115", LAN, false)
    expect(".local:8115", LAN, false)
    expect("999.1.1.1:8115", LAN, false)
    expect("1.2.3:8115", LAN, false)
    expect("user@localhost:8115", LAN, false)
end

local function test_wrong_port_is_rejected()
    expect("localhost:9000", LAN, false)
    expect("nano.local:9000", LAN, false)
end

local function test_explicit_names_work_in_both_modes()
    local allowed = { ["wiki.example.com"] = true }
    for _, lan in ipairs({ true, false }) do
        local options = { lan = lan, allowed = allowed }
        expect("wiki.example.com:8115", options, true)
        expect("Wiki.Example.com:8115", options, true)
        expect("other.example.com:8115", options, false)
    end
end

test_loopback_names_always_work()
test_localhost_mode_rejects_other_names()
test_lan_mode_accepts_local_names()
test_lan_mode_rejects_public_names()
test_malformed_hosts_are_rejected()
test_wrong_port_is_rejected()
test_explicit_names_work_in_both_modes()
print("All host check tests passed.")
