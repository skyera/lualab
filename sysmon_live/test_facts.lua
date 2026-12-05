#!/usr/bin/env luajit
-- =============================================================================
-- Tests for sysmon_live/facts.lua: fastfetch-style summary built from
-- hwinfo_tui tabs, name cleanup, package counts, local IPs, and redaction.
--
-- Run: luajit sysmon_live/test_facts.lua   (from any directory)
-- =============================================================================

local SCRIPT_DIR = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
package.path = SCRIPT_DIR .. "/?.lua;" .. package.path

local facts = require("facts")

-- =============================================================================
-- Fixtures
-- =============================================================================

local function item(label, value)
    return { label = label, value = value }
end

local function hwinfo_tabs()
    return {
        { id = "system", title = "System", groups = {
            { title = "Machine", items = {
                item("Vendor", "LENOVO"),
                item("Product", "10HY002AUS"),
                item("Version", "ThinkCentre M700"),
            } },
            { title = "Mainboard & Firmware", items = {
                item("Board", "30D2"),
                item("Board vendor", "LENOVO"),
                item("BIOS version", "FWKTA7A"),
                item("BIOS date", "11/07/2019"),
            } },
            { title = "Operating System", items = {
                item("Kernel", "Linux 7.0.0-43-generic"),
                item("Architecture", "x86_64"),
                item("Distribution", "Ubuntu 24.04.5 LTS"),
            } },
        } },
        { id = "cpu", title = "CPU", groups = {
            { title = "Processor", items = {
                item("Model", "Intel(R) Core(TM) i5-6500T CPU @ 2.50GHz"),
                item("Threads", "4"),
            } },
            { title = "Frequency", items = {
                item("Range", "800 MHz - 3100 MHz"),
            } },
        } },
        { id = "gpu", title = "GPU/PCI", groups = {
            { title = "Graphics", items = {
                item("0000:00:02.0 VGA controller",
                    "Intel Corporation HD Graphics 530 [8086:1912]"
                    .. "  driver: i915"),
                item("  VRAM", "2.0 GiB"),
            } },
        } },
        { id = "network", title = "Network", groups = {
            { title = "Interfaces", items = {
                item("eno1", "up  192.168.1.44  00:23:24:c2:a5:71  mtu 1500"),
            } },
        } },
    }
end

local DPKG_STATUS = table.concat({
    "Package: bash",
    "Status: install ok installed",
    "",
    "Package: old-tool",
    "Status: deinstall ok config-files",
    "",
    "Package: vim",
    "Status: install ok installed",
    "",
}, "\n")

local function fake_io(files, dirs)
    return {
        read_file = function(file_path)
            return files[file_path]
        end,
        list_dir = function(dir_path)
            return dirs[dir_path]
        end,
    }
end

local function summary_map(summary)
    local values = {}
    for _, row in ipairs(summary) do
        values[row.label] = row.value
    end
    return values
end

local function linux_options(overrides)
    local io_funcs = fake_io(
        { ["/var/lib/dpkg/status"] = DPKG_STATUS },
        { ["/snap"] = { "bin", "README", "core", "firefox" } }
    )
    local options = {
        os_name = "Linux",
        hwinfo = { collect_all = hwinfo_tabs },
        getenv = function(name)
            return ({ SHELL = "/bin/bash", LANG = "en_US.UTF-8" })[name]
        end,
        read_file = io_funcs.read_file,
        list_dir = io_funcs.list_dir,
        interfaces = {
            eno1 = { { ip = "192.168.1.44", family = "inet" } },
        },
    }
    for key, value in pairs(overrides or {}) do
        options[key] = value
    end
    return options
end

-- =============================================================================
-- Name Cleanup
-- =============================================================================

local function test_shorten_cpu_model()
    local short = facts.shorten_cpu_model(
        "Intel(R) Core(TM) i5-6500T CPU @ 2.50GHz")
    assert(short == "Intel Core i5-6500T", short)
    local amd = facts.shorten_cpu_model("AMD Ryzen 7 5800X 8-Core Processor")
    assert(amd == "AMD Ryzen 7 5800X 8-Core", amd)
end

local function test_clean_gpu_name()
    local intel = facts.clean_gpu_name(
        "Intel Corporation HD Graphics 530 [8086:1912]  driver: i915")
    assert(intel == "Intel HD Graphics 530 (i915)", intel)
    local amd = facts.clean_gpu_name(
        "Advanced Micro Devices, Inc. [AMD/ATI] Navi 21 [Radeon RX 6800]"
        .. " [1002:73bf]")
    assert(amd == "AMD Navi 21 [Radeon RX 6800]", amd)
end

local function test_format_max_frequency()
    assert(facts.format_max_frequency("800 MHz - 3100 MHz") == "3.10 GHz")
    assert(facts.format_max_frequency("N/A") == nil)
end

-- =============================================================================
-- Packages & Network
-- =============================================================================

local function test_count_packages_dpkg_and_snap()
    local io_funcs = fake_io(
        { ["/var/lib/dpkg/status"] = DPKG_STATUS },
        { ["/snap"] = { "bin", "README", "core", "firefox" } }
    )
    local text = facts.count_packages(io_funcs.read_file, io_funcs.list_dir)
    assert(text == "2 (dpkg), 2 (snap)", tostring(text))
end

local function test_count_packages_none_found()
    local io_funcs = fake_io({}, {})
    assert(facts.count_packages(io_funcs.read_file, io_funcs.list_dir) == nil)
end

local function test_format_local_ips_skips_internal_and_bridges()
    local text = facts.format_local_ips({
        lo = { { ip = "127.0.0.1", family = "inet", internal = true } },
        wlp1s0 = { { ip = "192.168.1.79", family = "inet" } },
        eno1 = {
            { ip = "192.168.1.44", family = "inet" },
            { ip = "fe80::1", family = "inet6" },
        },
        docker0 = { { ip = "172.17.0.1", family = "inet" } },
    })
    assert(text == "192.168.1.44 (eno1), 192.168.1.79 (wlp1s0)", text)
    assert(facts.format_local_ips({}) == nil)
end

-- =============================================================================
-- Redaction
-- =============================================================================

local function test_redact_macs_copies_tabs()
    local tabs = hwinfo_tabs()
    local redacted = facts.redact_macs(tabs)
    local value = redacted[4].groups[1].items[1].value
    assert(value == "up  192.168.1.44  xx:xx:xx:xx:xx:xx  mtu 1500", value)
    local original = tabs[4].groups[1].items[1].value
    assert(original:find("00:23:24"), "input must not be modified")
end

-- =============================================================================
-- Collect
-- =============================================================================

local function test_collect_linux_summary()
    local result = assert(facts.collect(linux_options()))
    local values = summary_map(result.summary)
    assert(values.OS == "Ubuntu 24.04.5 LTS x86_64", values.OS)
    assert(values.Host == "LENOVO ThinkCentre M700 (10HY002AUS)", values.Host)
    assert(values.Kernel == "Linux 7.0.0-43-generic")
    assert(values.Packages == "2 (dpkg), 2 (snap)", values.Packages)
    assert(values.Shell == "bash")
    assert(values.CPU == "Intel Core i5-6500T (4) @ 3.10 GHz", values.CPU)
    assert(values.GPU == "Intel HD Graphics 530 (i915)", values.GPU)
    assert(values["Local IP"] == "192.168.1.44 (eno1)")
    assert(values.Board == "LENOVO 30D2 · BIOS FWKTA7A (11/07/2019)",
        values.Board)
    assert(values.Locale == "en_US.UTF-8")
    assert(#result.tabs == 4)
    assert(result.summary[1].label == "OS", "summary keeps fastfetch order")
end

local function test_collect_omits_missing_fields()
    local result = assert(facts.collect(linux_options({
        hwinfo = { collect_all = function()
            return {}
        end },
        getenv = function()
            return nil
        end,
        interfaces = {},
    })))
    local values = summary_map(result.summary)
    assert(values.OS == nil and values.CPU == nil and values.Shell == nil)
    assert(values.Packages == "2 (dpkg), 2 (snap)")
end

local function test_collect_redacts_when_asked()
    local result = assert(facts.collect(linux_options({ redact = true })))
    local value = result.tabs[4].groups[1].items[1].value
    assert(not value:find("00:23:24"), value)
end

local function test_collect_without_hwinfo_reports_reason()
    local options = linux_options({
        hwinfo_error = "module 'termkit' not found",
    })
    -- A nil override is skipped by pairs(), so clear the field directly.
    options.hwinfo = nil
    local result = assert(facts.collect(options))
    assert(#result.tabs == 0)
    assert(result.details_error:find("termkit"), result.details_error)
    assert(summary_map(result.summary).Shell == "bash")
end

local function test_collect_reports_hwinfo_failure()
    local result, err = facts.collect(linux_options({
        hwinfo = { collect_all = function()
            error("boom in collect_all")
        end },
    }))
    assert(result == nil)
    assert(err:find("collect hardware details"), err)
    assert(err:find("boom in collect_all"), err)
end

local function test_collect_windows_summary_from_env()
    local env = {
        COMPUTERNAME = "DESKTOP-1",
        PROCESSOR_IDENTIFIER = "Intel64 Family 6 Model 94",
        PROCESSOR_ARCHITECTURE = "AMD64",
        NUMBER_OF_PROCESSORS = "4",
    }
    local result = assert(facts.collect({
        os_name = "Windows",
        getenv = function(name)
            return env[name]
        end,
        interfaces = {},
    }))
    local values = summary_map(result.summary)
    assert(values.OS == "Windows AMD64", values.OS)
    assert(values.Host == "DESKTOP-1")
    assert(values.CPU == "Intel64 Family 6 Model 94 (4)", values.CPU)
    assert(#result.tabs == 0)
end

-- =============================================================================
-- Runner
-- =============================================================================

local TESTS = {
    { "shorten_cpu_model", test_shorten_cpu_model },
    { "clean_gpu_name", test_clean_gpu_name },
    { "format_max_frequency", test_format_max_frequency },
    { "count_packages dpkg and snap", test_count_packages_dpkg_and_snap },
    { "count_packages none found", test_count_packages_none_found },
    { "format_local_ips skips internal and bridges",
        test_format_local_ips_skips_internal_and_bridges },
    { "redact_macs copies tabs", test_redact_macs_copies_tabs },
    { "collect linux summary", test_collect_linux_summary },
    { "collect omits missing fields", test_collect_omits_missing_fields },
    { "collect redacts when asked", test_collect_redacts_when_asked },
    { "collect without hwinfo reports reason",
        test_collect_without_hwinfo_reports_reason },
    { "collect reports hwinfo failure", test_collect_reports_hwinfo_failure },
    { "collect windows summary from env",
        test_collect_windows_summary_from_env },
}

local failures = 0
for _, entry in ipairs(TESTS) do
    local ok, err = pcall(entry[2])
    if ok then
        print("PASS " .. entry[1])
    else
        failures = failures + 1
        print("FAIL " .. entry[1] .. ": " .. tostring(err))
    end
end
print(string.format("%d/%d passed", #TESTS - failures, #TESTS))
if failures > 0 then
    os.exit(1)
end
