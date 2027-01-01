-- =============================================================================
-- feeds - Downloads with curl
--
-- Runs curl instead of using Luvit's HTTP client: it checks certificates,
-- follows redirects, unpacks content and honors the usual proxy variables.
--
-- Many offices inspect HTTPS and replace the certificates of websites, which
-- curl then refuses. Such a download is repeated without the check, as yt.lua
-- does, and says so in its response.
-- =============================================================================

local uv = require("uv")

local MAX_BYTES = 8 * 1024 * 1024
local MAX_ERROR_BYTES = 4096
local USER_AGENT = "lualab-feeds/1.0"
local HTTP_NOT_MODIFIED = 304
local HTTP_PROXY_LOGIN = 407
local ACCEPT_FEED = "application/atom+xml, application/rss+xml, "
    .. "application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5"
-- What curl returns when it cannot find or reach a proxy, or gets no answer.
local PROXY_EXIT_CODES = { [5] = true, [7] = true, [28] = true }
-- How a proxy that cannot reach a website answers.
local GATEWAY_STATUSES = { [502] = true, [503] = true, [504] = true }
-- What curl returns when it cannot check a certificate.
local CERTIFICATE_EXIT_CODES = {
    [35] = true, -- failed handshake; on Windows also a revocation check
    [51] = true, -- wrong certificate, before curl 7.62
    [60] = true, -- untrusted certificate
    [77] = true, -- unreadable list of trusted certificates
}

local M = {}

-- Windows' own curl may lack zlib and then rejects --compressed.
local can_decompress = false

--- Use `proxy`, with the Windows login of the user if the proxy asks for one.
local function add_proxy(arguments, proxy)
    for _, argument in ipairs({
        "--proxy", proxy, "--proxy-anyauth", "--proxy-user", ":",
    }) do
        arguments[#arguments + 1] = argument
    end
end

local function build_arguments(url, options)
    local arguments = {
        "-q", -- ignore the user's curlrc; must come first
        "--silent", "--show-error", "--include", "--location",
        "--suppress-connect-headers", "--globoff",
        "--proto", "=http,https", "--proto-redir", "=http,https",
        "--max-redirs", "5",
        "--connect-timeout", "10",
        "--max-time", "30",
        "--max-filesize", tostring(MAX_BYTES),
        "--user-agent", USER_AGENT,
        "--header", "Accept: " .. (options.accept or ACCEPT_FEED),
        "--write-out", "%{stderr}%{url_effective}",
    }
    if options.etag then
        arguments[#arguments + 1] = "--header"
        arguments[#arguments + 1] = "If-None-Match: " .. options.etag
    end
    if options.last_modified then
        arguments[#arguments + 1] = "--header"
        arguments[#arguments + 1] =
            "If-Modified-Since: " .. options.last_modified
    end
    if can_decompress then
        arguments[#arguments + 1] = "--compressed"
    end
    if options.is_direct then
        arguments[#arguments + 1] = "--noproxy"
        arguments[#arguments + 1] = "*"
    elseif options.proxy then
        add_proxy(arguments, options.proxy)
    end
    if options.skip_certificate_check then
        arguments[#arguments + 1] = "--insecure"
        -- --insecure does not cover the certificate of an HTTPS proxy.
        arguments[#arguments + 1] = "--proxy-insecure"
        arguments[#arguments + 1] = "--ssl-no-revoke"
    end
    arguments[#arguments + 1] = "--url"
    arguments[#arguments + 1] = url
    return arguments
end

local function find_header(head, name)
    for line in head:gmatch("[^\r\n]+") do
        local key, value = line:match("^([^:]+):%s*(.-)%s*$")
        if key and key:lower() == name and value ~= "" then
            return value
        end
    end
end

--- Split curl's output into the last response's headers and body. Redirects
--- leave the headers of earlier responses in front.
local function split_response(output)
    local head
    local position = 1
    while output:find("^HTTP/", position) do
        local _, last = output:find("\r\n\r\n", position, true)
        if not last then
            return nil
        end
        head = output:sub(position, last)
        position = last + 1
    end
    return head, output:sub(position)
end

local function describe_proxy_refusal(status)
    if status == HTTP_PROXY_LOGIN then
        return "the proxy did not accept the login (407)"
    end
    return "the proxy refused this site (" .. status
        .. "); if your browser cannot open it either, ask your IT department"
end

local function describe_refusal(status, head)
    local sender = find_header(head, "server") or find_header(head, "via")
    return "the server answered with HTTP status " .. status
        .. (sender and " (sent by " .. sender .. ")" or "")
end

--- Return the response, or nil, err and whether another proxy may do better.
local function read_response(output, url)
    local head, body = split_response(output)
    local status = head and tonumber(head:match("^HTTP/%S+ (%d+)"))
    if not status then
        return nil, "the server sent no valid HTTP response"
    end
    if status == HTTP_PROXY_LOGIN then
        return nil, describe_proxy_refusal(status), true
    end
    local is_not_modified = status == HTTP_NOT_MODIFIED
    if not is_not_modified and (status < 200 or status > 299) then
        return nil, describe_refusal(status, head),
            GATEWAY_STATUSES[status] == true
    end
    return {
        is_not_modified = is_not_modified,
        body = body,
        url = url,
        content_type = find_header(head, "content-type"),
        etag = find_header(head, "etag"),
        last_modified = find_header(head, "last-modified"),
    }
end

--- Return the status with which a proxy refused to connect, or nil. The
--- second wording is that of older versions of curl.
local function find_proxy_refusal(download)
    return tonumber(download.errors:match("CONNECT .- response (%d+)")
        or download.errors:match("HTTP code (%d+) from proxy"))
end

local function describe_failure(download)
    if download.is_too_large then
        return "the download is larger than 8 MB"
    end
    local proxy_status = find_proxy_refusal(download)
    if proxy_status then
        return describe_proxy_refusal(proxy_status)
    end
    local message = download.errors:match("curl: %(%d+%) ([^\r\n]+)")
        or download.errors:match("curl: ([^\r\n]+)")
    return message or "curl failed with exit code " .. download.exit_code
end

--- Collect what a pipe delivers and call `on_end` when it closes.
local function read_pipe(pipe, on_data, on_end)
    pipe:read_start(function(err, data)
        if data then
            on_data(data)
            return
        end
        if not pipe:is_closing() then
            pipe:close()
            on_end(err)
        end
    end)
end

--- Call `callback(response)`, or `callback(nil, err, may_retry)`, where
--- may_retry tells if another proxy may do better.
local function finish_download(download, callback)
    if download.exit_code ~= 0 or download.is_too_large then
        local may_retry = PROXY_EXIT_CODES[download.exit_code]
            or find_proxy_refusal(download) ~= nil
        callback(nil, describe_failure(download), may_retry)
        return
    end
    callback(read_response(table.concat(download.chunks), download.errors))
end

--- Send `input` to a process and close its pipe. A process that ends early
--- reports the reason itself, so a failed write is not an error here.
local function write_pipe(pipe, input)
    pipe:write(input, function()
        pipe:close()
    end)
end

local function close_pipes(pipes)
    for _, pipe in ipairs(pipes) do
        pipe:close()
    end
end

--- Start curl. `on_done(download)` runs once it has exited and both of its
--- outputs have ended. `input`, if any, goes to its standard input. Returns
--- true, or nil, err.
local function start_curl(arguments, on_done, input)
    local stdout, stderr = uv.new_pipe(false), uv.new_pipe(false)
    local stdin = input and uv.new_pipe(false)
    local download = { chunks = {}, size = 0, error_chunks = {} }
    local error_size, pending = 0, 3
    local function complete_one()
        pending = pending - 1
        if pending == 0 then
            download.errors = table.concat(download.error_chunks)
            on_done(download)
        end
    end

    local process, spawn_err
    process, spawn_err = uv.spawn("curl", {
        args = arguments,
        stdio = { stdin or nil, stdout, stderr },
        hide = true,
    }, function(code)
        process:close()
        download.exit_code = code
        complete_one()
    end)
    if not process then
        close_pipes({ stdout, stderr, stdin })
        return nil, "start curl: " .. tostring(spawn_err)
            .. "; is curl installed and on PATH?"
    end

    if stdin then
        write_pipe(stdin, input)
    end
    read_pipe(stdout, function(data)
        download.size = download.size + #data
        if download.size <= MAX_BYTES then
            download.chunks[#download.chunks + 1] = data
        elseif not download.is_too_large then
            download.is_too_large = true
            process:kill("sigkill")
        end
    end, complete_one)
    read_pipe(stderr, function(data)
        error_size = error_size + #data
        if error_size <= MAX_ERROR_BYTES then
            download.error_chunks[#download.error_chunks + 1] = data
        end
    end, complete_one)
    return true
end

--- Return a copy of `options` with one of them changed.
local function change_option(options, name, value)
    local copy = {}
    for k, v in pairs(options) do
        copy[k] = v
    end
    copy[name] = value
    return copy
end

--- Repeat a download without checking the certificate. `reason` says why the
--- check failed.
local function fetch_unchecked(url, options, reason, callback)
    local unchecked_options = change_option(
        options, "skip_certificate_check", true
    )
    local function finish(response, err, may_retry)
        if response then
            response.certificate_error = reason
        end
        callback(response, err, may_retry)
    end
    local started, err = start_curl(
        build_arguments(url, unchecked_options),
        function(download)
            finish_download(download, finish)
        end
    )
    if not started then
        callback(nil, err)
    end
end

--- Download `url` through options.proxy, if there is one.
local function fetch_once(url, options, callback)
    local started, err = start_curl(
        build_arguments(url, options),
        function(download)
            if CERTIFICATE_EXIT_CODES[download.exit_code] then
                local reason = describe_failure(download)
                fetch_unchecked(url, options, reason, callback)
                return
            end
            finish_download(download, callback)
        end
    )
    if not started then
        callback(nil, err)
    end
end

--- Download `url` and call `callback(response)` or `callback(nil, err)` once.
--- `options` may have proxies, a list to try in order, is_direct to use none,
--- not even one from a variable, accept, the media types to ask for, and the
--- etag and last_modified of an earlier response; when nothing changed since,
--- response.is_not_modified is true. The response also has body, url (after
--- redirects), content_type, etag and last_modified, and certificate_error
--- if the certificate could not be checked.
function M.fetch(url, options, callback)
    local proxies = options.proxies or {}
    local function try(index)
        local attempt = change_option(options, "proxy", proxies[index])
        fetch_once(url, attempt, function(response, err, may_retry)
            if may_retry and proxies[index + 1] then
                try(index + 1)
                return
            end
            callback(response, err)
        end)
    end
    try(1)
end

--- Send JSON text to a server in the local network, without a proxy. Calls
--- `callback(response)`, which has status and body whatever the status is, or
--- `callback(nil, err)` once.
function M.post_json(url, body, callback)
    local started, err = start_curl({
        "-q", "--silent", "--show-error", "--globoff",
        "--noproxy", "*", "--proto", "=http",
        "--connect-timeout", "5", "--max-time", "15",
        "--header", "Content-Type: application/json",
        "--header", "Expect:", -- send the body without asking first
        "--data-binary", "@-",
        "--write-out", "%{stderr}%{http_code}",
        "--url", url,
    }, function(download)
        if download.exit_code ~= 0 or download.is_too_large then
            callback(nil, describe_failure(download))
            return
        end
        callback({
            status = tonumber(download.errors),
            body = table.concat(download.chunks),
        })
    end, body)
    if not started then
        callback(nil, err)
    end
end

--- Call `callback(true)` if curl can be run, or `callback(nil, err)`. Also
--- finds out if curl can unpack compressed downloads.
function M.check_curl(callback)
    local started, err = start_curl({ "--version" }, function(download)
        if download.exit_code == 0 then
            local description = table.concat(download.chunks)
            can_decompress = description:find("libz", 1, true) ~= nil
            callback(true)
        else
            callback(nil, "curl --version failed with exit code "
                .. download.exit_code)
        end
    end)
    if not started then
        callback(nil, err)
    end
end

return M
