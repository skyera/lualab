-- =============================================================================
-- Sysmon Live - Static System Facts (fastfetch-style summary)
--
-- Builds a short "System" summary (OS, host, kernel, packages, CPU, GPU,
-- local IPs, board, locale) from hwinfo_tui tabs plus a few extra sources,
-- and passes the full tabs through for the "Hardware details" view.
--
-- Plain LuaJIT module: every file, directory, environment, and network
-- source is injected through `collect(options)`, so tests use fixtures.
-- =============================================================================

local M = {}

-- =============================================================================
-- Constants
-- =============================================================================

local MHZ_PER_GHZ = 1000
local MAC_PATTERN = "%x%x:%x%x:%x%x:%x%x:%x%x:%x%x"
local MAC_REDACTED = "xx:xx:xx:xx:xx:xx"
local DPKG_STATUS_FILE = "/var/lib/dpkg/status"
local DPKG_INSTALLED = "Status: install ok installed"

-- Package managers whose installed packages are one directory entry each.
local PACKAGE_DIRS = {
    {
        name = "pacman",
        dir = "/var/lib/pacman/local",
        ignore = { ALPM_DB_VERSION = true },
    },
    { name = "snap", dir = "/snap", ignore = { bin = true, README = true } },
    { name = "flatpak", dir = "/var/lib/flatpak/app", ignore = {} },
}

-- Container and VM bridges add noise to "Local IP"; fastfetch hides them.
local IGNORED_INTERFACE_PREFIXES = { "docker", "veth", "br-", "virbr" }

-- Long PCI vendor names, shortened the way fastfetch prints them.
local GPU_VENDOR_NAMES = {
    { "Advanced Micro Devices, Inc. [AMD/ATI]", "AMD" },
    { "NVIDIA Corporation", "NVIDIA" },
    { "Intel Corporation", "Intel" },
}

-- =============================================================================
-- Helpers
-- =============================================================================

local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_present(value)
    return value ~= nil and value ~= "" and not tostring(value):find("^N/A")
end

local function join_present(separator, ...)
    local parts = {}
    for i = 1, select("#", ...) do
        local part = select(i, ...)
        if is_present(part) then
            parts[#parts + 1] = part
        end
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, separator)
end

local function replace_plain(text, old, new)
    local start, finish = text:find(old, 1, true)
    if not start then
        return text
    end
    return text:sub(1, start - 1) .. new .. text:sub(finish + 1)
end

local function find_group(tabs, tab_id, group_title)
    for _, tab in ipairs(tabs) do
        if tab.id == tab_id then
            for _, group in ipairs(tab.groups or {}) do
                if group.title == group_title then
                    return group
                end
            end
        end
    end
    return nil
end

--- Return the value of `label` in hwinfo tab `tab_id`, group `group_title`,
--- or nil when it is missing or an "N/A ..." placeholder.
local function find_item(tabs, tab_id, group_title, label)
    local group = find_group(tabs, tab_id, group_title)
    for _, entry in ipairs(group and group.items or {}) do
        if entry.label == label and is_present(entry.value) then
            return entry.value
        end
    end
    return nil
end

-- =============================================================================
-- Name Cleanup
-- =============================================================================

--- Drop trademark marks, "CPU @ <clock>", and a trailing "Processor".
function M.shorten_cpu_model(model)
    local short = model:gsub("%(R%)", ""):gsub("%(TM%)", "")
    short = short:gsub("%s*CPU%s*@.*$", ""):gsub("%s*@.*$", "")
    short = short:gsub("%s+Processor%s*$", ""):gsub("%s+", " ")
    return trim(short)
end

--- Shorten an hwinfo PCI description to "Vendor Model (driver)".
function M.clean_gpu_name(description)
    local driver = description:match("%s+driver:%s*(%S+)")
    local name = description:gsub("%s+driver:.*$", "")
    name = name:gsub("%s*%[%x%x%x%x:%x%x%x%x%]", "")
    for _, pair in ipairs(GPU_VENDOR_NAMES) do
        name = replace_plain(name, pair[1], pair[2])
    end
    name = trim(name)
    if driver then
        return name .. " (" .. driver .. ")"
    end
    return name
end

--- Turn an hwinfo frequency range ("800 MHz - 3100 MHz") into the maximum
--- clock in GHz ("3.10 GHz"), or nil when the range has no MHz value.
function M.format_max_frequency(range)
    local max_mhz = tonumber(range:match("(%d+)%s*MHz%s*$"))
    if not max_mhz then
        return nil
    end
    return string.format("%.2f GHz", max_mhz / MHZ_PER_GHZ)
end

-- =============================================================================
-- Packages & Network
-- =============================================================================

local function count_dpkg(read_file)
    local status = read_file(DPKG_STATUS_FILE)
    if not status then
        return 0
    end
    local count = 0
    for _ in status:gmatch(DPKG_INSTALLED) do
        count = count + 1
    end
    return count
end

local function count_dir_entries(list_dir, source)
    local count = 0
    for _, entry in ipairs(list_dir(source.dir) or {}) do
        if not source.ignore[entry] then
            count = count + 1
        end
    end
    return count
end

--- Count installed packages per manager, e.g. "3585 (dpkg), 13 (snap)".
--- `read_file(path)` and `list_dir(path)` return nil when unavailable.
--- Returns nil when no package manager was found.
function M.count_packages(read_file, list_dir)
    local parts = {}
    local dpkg = count_dpkg(read_file)
    if dpkg > 0 then
        parts[#parts + 1] = dpkg .. " (dpkg)"
    end
    for _, source in ipairs(PACKAGE_DIRS) do
        local count = count_dir_entries(list_dir, source)
        if count > 0 then
            parts[#parts + 1] = count .. " (" .. source.name .. ")"
        end
    end
    return join_present(", ", unpack(parts))
end

local function is_ignored_interface(name)
    for _, prefix in ipairs(IGNORED_INTERFACE_PREFIXES) do
        if name:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

--- Format IPv4 addresses as "ip (iface), ..." sorted by interface name.
--- `interfaces` has the uv.interface_addresses() shape. Loopback and
--- container bridges are skipped; returns nil when nothing is left.
function M.format_local_ips(interfaces)
    local names = {}
    for name in pairs(interfaces) do
        names[#names + 1] = name
    end
    table.sort(names)
    local parts = {}
    for _, name in ipairs(names) do
        for _, address in ipairs(interfaces[name]) do
            local usable = address.family == "inet" and not address.internal
                and not is_ignored_interface(name)
            if usable then
                parts[#parts + 1] = address.ip .. " (" .. name .. ")"
            end
        end
    end
    return join_present(", ", unpack(parts))
end

-- =============================================================================
-- Redaction
-- =============================================================================

local function copy_with_masked_macs(value)
    if type(value) == "string" then
        return (value:gsub(MAC_PATTERN, MAC_REDACTED))
    end
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for k, v in pairs(value) do
        copy[k] = copy_with_masked_macs(v)
    end
    return copy
end

--- Return a copy of `tabs` with every MAC address replaced by
--- xx:xx:xx:xx:xx:xx. The input is not modified.
function M.redact_macs(tabs)
    return copy_with_masked_macs(tabs)
end

-- =============================================================================
-- Linux Summary Fields
-- =============================================================================

local function build_os(context)
    local tabs = context.tabs
    return join_present(" ",
        find_item(tabs, "system", "Operating System", "Distribution"),
        find_item(tabs, "system", "Operating System", "Architecture"))
end

local function build_host(context)
    local tabs = context.tabs
    local vendor = find_item(tabs, "system", "Machine", "Vendor")
    local product = find_item(tabs, "system", "Machine", "Product")
    local version = find_item(tabs, "system", "Machine", "Version")
    -- Like fastfetch: the marketing name (DMI version) first when present.
    if version and version ~= product then
        return join_present(" ", vendor, version,
            product and ("(" .. product .. ")"))
    end
    return join_present(" ", vendor, product)
end

local function build_kernel(context)
    return find_item(context.tabs, "system", "Operating System", "Kernel")
end

local function build_packages(context)
    return M.count_packages(context.read_file, context.list_dir)
end

local function build_shell(context)
    local shell = context.getenv("SHELL")
    return shell and shell:match("([^/\\]+)$")
end

local function build_cpu(context)
    local tabs = context.tabs
    local model = find_item(tabs, "cpu", "Processor", "Model")
    if not model then
        return nil
    end
    local threads = find_item(tabs, "cpu", "Processor", "Threads")
    local range = find_item(tabs, "cpu", "Frequency", "Range")
    local max_clock = range and M.format_max_frequency(range)
    return join_present(" ", M.shorten_cpu_model(model),
        threads and ("(" .. threads .. ")"),
        max_clock and ("@ " .. max_clock))
end

local function build_gpu(context)
    local group = find_group(context.tabs, "gpu", "Graphics")
    local names = {}
    for _, entry in ipairs(group and group.items or {}) do
        if entry.label:find("controller$") and is_present(entry.value) then
            names[#names + 1] = M.clean_gpu_name(entry.value)
        end
    end
    return join_present(", ", unpack(names))
end

local function build_local_ip(context)
    return M.format_local_ips(context.interfaces)
end

local function build_board(context)
    local tabs = context.tabs
    local function firmware(label)
        return find_item(tabs, "system", "Mainboard & Firmware", label)
    end
    local board = join_present(" ", firmware("Board vendor"), firmware("Board"))
    local bios_date = firmware("BIOS date")
    local bios = join_present(" ", firmware("BIOS version"),
        bios_date and ("(" .. bios_date .. ")"))
    return join_present(" · ", board, bios and ("BIOS " .. bios))
end

local function build_locale(context)
    return context.getenv("LANG")
end

-- Summary rows in fastfetch order. The UI inserts live rows (Uptime,
-- Memory, Swap, Disk) between these from the SSE snapshot.
local LINUX_FIELDS = {
    { "OS", build_os },
    { "Host", build_host },
    { "Kernel", build_kernel },
    { "Packages", build_packages },
    { "Shell", build_shell },
    { "CPU", build_cpu },
    { "GPU", build_gpu },
    { "Local IP", build_local_ip },
    { "Board", build_board },
    { "Locale", build_locale },
}

-- =============================================================================
-- Windows Summary Fields
-- =============================================================================

local function build_windows_os(context)
    return join_present(" ", "Windows",
        context.getenv("PROCESSOR_ARCHITECTURE"))
end

local function build_windows_host(context)
    return context.getenv("COMPUTERNAME")
end

local function build_windows_cpu(context)
    local threads = context.getenv("NUMBER_OF_PROCESSORS")
    return join_present(" ", context.getenv("PROCESSOR_IDENTIFIER"),
        threads and ("(" .. threads .. ")"))
end

local WINDOWS_FIELDS = {
    { "OS", build_windows_os },
    { "Host", build_windows_host },
    { "CPU", build_windows_cpu },
    { "Local IP", build_local_ip },
}

-- =============================================================================
-- Collect
-- =============================================================================

local function build_summary(fields, context)
    local summary = {}
    for _, field in ipairs(fields) do
        local value = field[2](context)
        if is_present(value) then
            summary[#summary + 1] = { label = field[1], value = value }
        end
    end
    return summary
end

local function collect_tabs(options)
    if not options.hwinfo then
        local reason = options.hwinfo_error or "hwinfo_tui not loaded"
        return {}, "hardware details unavailable: " .. reason
    end
    local ok, tabs = pcall(options.hwinfo.collect_all)
    if not ok then
        return nil, nil, "collect hardware details: " .. tostring(tabs)
    end
    return tabs
end

local function missing_source()
    return nil
end

--- Collect the summary and hardware detail tabs.
--- `options`: os_name (ffi.os), getenv, interfaces
--- (uv.interface_addresses shape), and on Linux hwinfo (module with
--- collect_all) or hwinfo_error, read_file, list_dir, redact (mask MACs).
--- Returns { summary, tabs, details_error, collected_at }, or nil, err when
--- hwinfo raised while collecting.
function M.collect(options)
    local context = {
        getenv = options.getenv or os.getenv,
        interfaces = options.interfaces or {},
        read_file = options.read_file or missing_source,
        list_dir = options.list_dir or missing_source,
        tabs = {},
    }
    if options.os_name == "Windows" then
        return {
            summary = build_summary(WINDOWS_FIELDS, context),
            tabs = {},
            details_error = "hardware details are only collected on Linux",
            collected_at = os.time(),
        }
    end
    local tabs, details_error, err = collect_tabs(options)
    if not tabs then
        return nil, err
    end
    context.tabs = tabs
    if options.redact then
        tabs = M.redact_macs(tabs)
    end
    return {
        summary = build_summary(LINUX_FIELDS, context),
        tabs = tabs,
        details_error = details_error,
        collected_at = os.time(),
    }
end

return M
