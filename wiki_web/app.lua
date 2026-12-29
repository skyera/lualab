--------------------------------------------------------------------------------
-- app.lua
-- Leaf Wiki launcher, persistent folder configuration and same-origin HTTP API.
--------------------------------------------------------------------------------

local direct_script = arg[0]:gsub('\\', '/'):match('([^/]+)$') == 'app.lua'
local direct_root
if direct_script then
    local script_path = arg[0]:gsub('\\', '/')
    local script_dir = script_path:match('^(.*)/[^/]+$') or '.'
    direct_root = script_dir .. '/..'
    package.path = script_dir .. '/?.lua;' .. direct_root
        .. '/dictionary_web/?.lua;'
        .. direct_root .. '/?.lua;' .. package.path
end
local startup = require('startup')
if direct_script and not startup.running then
    local ok = startup.launch(function()
        require('app').run(direct_root)
    end)
    if not ok then
        os.exit(1)
    end
    return
end
local windows_args = require('windows_args')
windows_args.normalize()
local getenv = windows_args.getenv
local json = require('json')
local Fs = require('fs')
local Notebook = require('notebook')
local http = require('http')
local dictionary = require('dictionary')
local sqlite_loader = require('sqlite')
local backup = require('backup')
local host_check = require('host_check')
local is_windows = package.config:sub(1, 1) == '\\'
local function quote(value)
    return "'" .. value:gsub("'", is_windows and "''" or "'\\''") .. "'"
end

local M = {}

--------------------------------------------------------------------------------
-- Static Assets & Filesystem Helpers
--------------------------------------------------------------------------------
local STATIC = {
    ['/'] = { 'index.html', 'text/html; charset=utf-8' },
    ['/theme.js'] = { 'theme.js', 'text/javascript; charset=utf-8' },
    ['/app.js'] = { 'app.js', 'text/javascript; charset=utf-8' },
    ['/markdown.js'] = { 'markdown.js', 'text/javascript; charset=utf-8' },
    ['/diff.js'] = { 'diff.js', 'text/javascript; charset=utf-8' },
    ['/export.js'] = { 'export.js', 'text/javascript; charset=utf-8' },
    ['/style.css'] = { 'style.css', 'text/css; charset=utf-8' },
}

local function read(path)
    if is_windows then return Fs.read_file(path) end
    local file = io.open(path, 'rb')
    if not file then return nil end
    local value = file:read('*a')
    file:close()
    return value
end

local function save_config(config_path, expected)
    startup.report('Saving configuration: ' .. config_path)
    local fs = Fs.open(config_path:match('^(.*)/[^/]+$') or '.')
    local name = config_path:match('[^/]+$')
    local saved_path = fs.root .. '/' .. name
    local saved, err = pcall(function()
        local encoded = json.encode(expected)
        fs:write(name, encoded)
        startup.report('Verifying saved configuration: ' .. saved_path)
        local contents = assert(
            fs:read(name), 'Saved configuration file is missing'
        )
        assert(contents == encoded and type(json.decode(contents)) == 'table',
            'Saved configuration verification failed')
    end)
    fs:close()
    assert(saved, err)
    startup.report('Configuration saved and verified: ' .. saved_path)
end

--------------------------------------------------------------------------------
-- Main Server Lifecycle & CLI Dispatcher
--------------------------------------------------------------------------------
function M.run(root)
    root = Fs.resolve(root)
    local home = (is_windows and getenv('USERPROFILE')) or getenv('HOME') or '.'
    local config_base = (is_windows and getenv('APPDATA'))
        or getenv('XDG_CONFIG_HOME')
        or home .. '/.config'
    local cache_base = (is_windows and getenv('LOCALAPPDATA'))
        or getenv('XDG_CACHE_HOME')
        or home .. '/.cache'
    local config_path = config_base .. '/leaf-wiki/config.json'
    local cache = cache_base .. '/leaf-wiki'
    local options = { port = 8115, host = '127.0.0.1', allowed = {} }
    local index = 1
    while index <= #arg do
        local flag = arg[index]
        if flag == '-h' or flag == '--help' then
            print('Usage: luajit wiki_web.lua [--data-dir PATH] [--cache-dir PATH] '
                .. '[--config FILE] [--save-config] [--dict-db PATH|none] '
                .. '[--import-zim PATH] '
                .. '[--sqlite-dll PATH] [--sqlite-list] [--sqlite-select] '
                .. '[--host 127.0.0.1|0.0.0.0] '
                .. '[--allow-host NAME]... [--port 8115]')
            return
        elseif flag == '--save-config' then
            options.save_config = true
        elseif flag == '--sqlite-list' then
            options.sqlite_list = true
        elseif flag == '--sqlite-select' then
            options.sqlite_select = true
            options.save_config = true
        elseif flag == '--import-zim' then
            index = index + 1
            assert(
                arg[index] and arg[index]:sub(1, 2) ~= '--',
                'Missing value for --import-zim'
            )
            options.import_zim = arg[index]
        elseif flag == '--allow-host' then
            index = index + 1
            local name = arg[index]
            assert(
                name and name:match('^%w[%w%.%-]*$'),
                '--allow-host needs a host name without a port'
            )
            options.allowed[name:lower()] = true
        elseif flag == '--data-dir'
            or flag == '--cache-dir'
            or flag == '--config'
            or flag == '--dict-db'
                or flag == '--sqlite-dll'
                or flag == '--host'
                or flag == '--port' then
            index = index + 1
            assert(
                arg[index] and arg[index]:sub(1, 2) ~= '--',
                'Missing value for ' .. flag
            )
            options[flag:sub(3):gsub('-', '_')] = arg[index]
        else error('Unknown option: ' .. flag) end
        index = index + 1
    end
    config_path = Fs.resolve(options.config or config_path)
    local launcher = 'luajit ' .. quote(Fs.resolve(arg[0]))
    local config_help = 'Configuration path: ' .. config_path
        .. '\nTo create the config and its directory automatically:\n  '
            .. launcher
        .. ' --config ' .. quote(config_path) .. ' --dict-db none --save-config'
        .. '\nFor an existing unreadable or malformed file, check permissions and back it up before repairing it.'
        .. '\nMinimal JSON example:\n'
            .. json.encode(
                {
                    data_dir = home:gsub('\\', '/') .. '/LeafWiki',
                    dict_db = 'none'
                }
            )
    startup.set_recovery(config_help)
    startup.report('Reading configuration: ' .. config_path)
    local raw = read(config_path)
    if not raw then
        local message = 'Configuration not found; using defaults: '
            .. config_path
        if options.config and not options.save_config then startup.warn(message)
        else startup.report(message) end
        if not options.save_config then startup.show_help(config_help) end
    end
    local config = raw and json.decode(raw) or {}
    assert(type(config) == 'table', 'Configuration must be a JSON object')
    if options.sqlite_list then
        local candidates = sqlite_loader.discover(root)
        print('SQLite library candidates (not loaded):')
        for index, candidate in ipairs(candidates) do
            print(
                index .. '. ' .. candidate.path .. ' [' .. candidate.source
                    .. ']'
                .. (candidate.reason and ' — ' .. candidate.reason or ''))
        end
        if #candidates == 0 then
            print('No SQLite DLL found. Use --sqlite-dll PATH or LEAF_WIKI_SQLITE3.')
        end
        io.stdout:flush()
        return
    end
    local data_dir = Fs.resolve(
        options.data_dir
            or getenv('LEAF_WIKI_DATA_DIR')
            or config.data_dir
            or home .. '/LeafWiki'
    )
    if options.import_zim then
        local zim = require('zim')
        local source_zim = Fs.resolve(options.import_zim)
        print('=== Leaf Wiki: Zim Notebook Importer ===')
        print('Source Zim:      ' .. source_zim)
        print('Target Notebook: ' .. data_dir)
        print('')
        local result = zim.import_notebook(source_zim, data_dir, {
            progress = function(msg)
                print('  -> ' .. msg)
            end,
        })
        print('')
        if #result.errors > 0 then
            print('Encountered warnings or errors:')
            for _, err in ipairs(result.errors) do
                print('  [!] ' .. err)
            end
            print('')
        end
        print(
            string.format(
                'Migration complete: %d pages converted, %d image attachments copied.',
            result.pages_converted, result.images_copied))
        io.stdout:flush()
        return
    end
    cache = Fs.resolve(cache)
    local cache_dir = Fs.resolve(options.cache_dir or cache)
    local dictionary_path = options.dict_db
        or config.dict_db
        or root .. '/.dict.db'
    assert(
        type(dictionary_path) == 'string'
            and dictionary_path ~= ''
            and not dictionary_path:find('%z'),
        'Invalid dictionary path')
    if dictionary_path ~= 'none' then
        dictionary_path = Fs.resolve(dictionary_path)
        assert(
            dictionary_path:match('[^/]+$'), 'Dictionary path must name a file'
        )
    end
    local port = tonumber(options.port)
    startup.set_recovery(
        'Use --help to check command options:\n  ' .. launcher .. ' --help'
    )
    startup.report('Validating startup options')
    assert(
        port and port >= 0 and port <= 65535 and port % 1 == 0, 'Invalid port'
    )
    assert(
        options.host == '127.0.0.1' or options.host == '0.0.0.0',
        'Host must be 127.0.0.1 or 0.0.0.0'
    )
    startup.set_recovery(
        'Inspect available libraries:\n  ' .. launcher .. ' --sqlite-list'
        .. '\nChoose a matching-architecture SQLite library:\n  ' .. launcher
            .. ' --sqlite-dll PATH --save-config'
        .. '\nOr set LEAF_WIKI_SQLITE3. An invalid explicit or saved selection is never silently ignored.')
    startup.report('Selecting SQLite library')
    local sqlite_info = sqlite_loader.load(
        root, options, config, startup.report, startup.warn
    )
    startup.report(
        'SQLite ' .. sqlite_info.version .. ' selected: ' .. sqlite_info.path
    )
    if options.sqlite_select then
        config.sqlite_dll = sqlite_info.pin
        if options.data_dir then config.data_dir = data_dir end
        if options.dict_db then config.dict_db = dictionary_path end
        startup.set_recovery(config_help)
        save_config(config_path, config)
        return
    end
    local dictionary_help = 'Dictionary path: ' .. dictionary_path
        .. '\nA dictionary needs imported definitions; an empty SQLite file is not sufficient.'
        .. '\nFrom the repository root on Linux or WSL, create/import it with:\n  luajit download_dict.lua --db .dict.db'
        .. '\nRequires Git and internet access. Then use the imported file on Windows or Linux:\n  '
        .. launcher .. ' --dict-db '
            .. quote(root:gsub('\\', '/') .. '/.dict.db')
        .. '\nTo use another imported file, pass its path to --dict-db. Back up invalid databases before replacing them.'
        .. '\nTo disable lookup:\n  ' .. launcher .. ' --dict-db none'
    if dictionary_path == 'none' then
        startup.report('Dictionary lookup disabled')
    else
        startup.set_recovery(dictionary_help)
        startup.report('Checking dictionary: ' .. dictionary_path)
        local available, err = dictionary.check(dictionary_path)
        if available then
            startup.report('Dictionary available: ' .. dictionary_path)
        else
            startup.warn(
                'Dictionary unavailable: ' .. dictionary_path .. ' (' .. err
                .. '). Notebook editing remains available; configure --dict-db with an imported dictionary or use none.')
            startup.show_help(dictionary_help)
        end
    end
    local index_help =
        'The SQLite search index is created automatically; no dictionary import is needed.'
        .. '\nChoose a fresh writable cache folder outside the notebook to rebuild it:\n  '
            .. launcher
        .. ' --config ' .. quote(config_path) .. ' --data-dir '
            .. quote(data_dir)
        .. ' --cache-dir ' .. quote(cache:gsub('\\', '/') .. '-recovery')
            .. ' --dict-db none'
        .. '\nCheck folder permissions and available disk space. Preserve the old cache when diagnosing corruption.'
        .. '\nYour Markdown pages, images, and .leaf history stay in the notebook; do not delete them.'
    local function progress(message)
        if message:find('SQLite', 1, true)
            or message:find('Preparing search cache', 1, true) then
            startup.set_recovery(index_help)
        elseif message == 'Acquiring notebook lock' then
            startup.set_recovery('Close the other Leaf Wiki server using this notebook (Ctrl-C), then retry. Do not delete its lock file.')
        elseif message:find('Opening notebook:', 1, true) then
            startup.set_recovery('Check the notebook folder path and permissions. --data-dir selects a folder and creates it when missing.')
        elseif message:find('Recovering', 1, true)
            or message:find('Indexing', 1, true)
            or message:find('Scanning', 1, true) then
            startup.set_recovery('Inspect the named Markdown file or recovery journal. Preserve your notebook files and correct the reported error before retrying.')
        end
        startup.report(message)
    end
    local notebook = Notebook.open(data_dir, cache_dir, progress)
    startup.track(notebook)
    if options.save_config then
        startup.set_recovery(config_help)
        save_config(
            config_path,
            { data_dir = notebook.fs.root, dict_db = dictionary_path,
            sqlite_dll = sqlite_info.pin })
    end

    ----------------------------------------------------------------------------
    -- HTTP API Routing & Request Handlers
    ----------------------------------------------------------------------------
    local function reply(value, status)
        return json.encode(value), status
            or 200, 'application/json; charset=utf-8'
    end

    local function route(request, actual_port)
        local host = request.headers.host
        if not host_check.is_allowed(host, actual_port, {
            lan = options.host == '0.0.0.0',
            allowed = options.allowed,
        }) then
            return reply({
                error = 'Host not allowed. To use this name, '
                    .. 'restart with --allow-host NAME.',
            }, 403)
        end
        if request.headers.origin
            and request.headers.origin ~= 'http://' .. host then
            return reply(
                { error = 'Cross-origin requests are not allowed.' }, 403
            )
        end
        local path, params = http.target(request.target)
        local method = request.method == 'HEAD' and 'GET' or request.method
        if method ~= 'GET' and method ~= 'POST' then
            return reply({ error = 'Method not allowed.' }, 405)
        end
        if method == 'GET' then
            if STATIC[path] then
                local file, content_type = STATIC[path][1], STATIC[path][2]
                local data = assert(read(root .. '/wiki_web/static/' .. file))
                if file:match('%.html$') then
                    data = require('runtime_label').fill(data)
                end
                return data, 200, content_type
            end
            if path == '/api/state' then
                return reply(notebook:state(params.q, params.fresh == '1'))
            end
            if path == '/api/tasks' then
                return reply(notebook:tasks(params.fresh == '1'))
            end
            if path == '/api/broken-links' then
                return reply(notebook:broken_links(params.fresh == '1'))
            end
            if path == '/api/graph' then
                return reply(notebook:graph(params.fresh == '1'))
            end
            if path == '/api/attachments' then
                return reply(notebook:attachments(params.fresh == '1'))
            end
            if path == '/api/backup' then
                return backup.export(notebook, startup.report), 200,
                    'application/json; charset=utf-8'
            end
            if path == '/api/dictionary' then
                local value, status = dictionary.lookup(
                    dictionary_path, params.word
                )
                return reply(value, status)
            end
            if path == '/api/revision' then
                local value, err, status = notebook:revision(params.id)
                return reply(value or { error = err }, status or 200)
            end
            if path == '/api/page' then
                local page = notebook:page(params.id)
                if not page then
                    return reply({ error = 'Page not found.' }, 404)
                end
                page.backlinks = notebook:backlinks(page.id)
                return reply(page)
            end
            if path == '/api/history' or path == '/api/version' then
                local value, err, status
                if path == '/api/history' then
                    value, err, status = notebook:versions(params.id)
                else
                    value, err, status = notebook:version(
                        params.id, params.revision
                    )
                end
                return reply(value or { error = err }, status or 200)
            end
            if path == '/api/attachment' then
                local bytes, mime = notebook:attachment(
                    params.page, params.file
                )
                if not bytes then
                    return reply({ error = 'Attachment not found.' }, 404)
                end
                return bytes, 200, mime
            end
        elseif path == '/api/image' then
            return reply(notebook:image(params.page, request.body))
        elseif path:sub(1, 5) == '/api/' then
            local media_type = (request.headers['content-type'] or ''):lower()
                :match('^%s*([^;]+)')
                or ''
            if media_type:gsub('%s+$', '') ~= 'application/json' then
                return reply({ error = 'Send application/json.' }, 415)
            end
            local payload = json.decode(request.body)
            assert(type(payload) == 'table', 'Expected a JSON object')
            local value, err, status
            if path == '/api/backup/validate' then
                local files, bytes = backup.validate(payload.backup)
                value = { files = #files, bytes = bytes }
            elseif path == '/api/backup/restore' then
                value = backup.restore(
                    notebook, payload.backup, payload.name, startup.report
                )
            elseif path == '/api/folder/preview' then
                startup.report(
                    'Planning folder move: ' .. tostring(payload.source)
                        .. ' -> ' .. tostring(payload.destination)
                )
                local plan = notebook:folder_plan(
                    payload.source, payload.destination
                )
                value = {
                    revision = plan.revision,
                    pages = plan.pages,
                    images = plan.images,
                    linked_pages = plan.linked_pages }
            elseif path == '/api/folder/move' then
                value, err, status = notebook:move_folder(
                    payload.source, payload.destination, payload.revision,
                    startup.report
                )
            elseif path == '/api/page' then
                value, err, status = notebook:save(
                    payload.id, payload.content, payload.revision
                )
            elseif path == '/api/capture' then
                value, err, status = notebook:capture(
                    payload.date, payload.text, payload.kind, payload.revision
                )
            elseif path == '/api/task' then
                value, err, status = notebook:update_task(
                    payload.id, payload.line, payload.done, payload.revision
                )
            elseif path == '/api/history/restore' then
                value, err, status = notebook:restore_version(
                    payload.id, payload.selected, payload.revision
                )
            elseif path == '/api/history/cleanup/preview' then
                value = notebook:plan_history_cleanup(payload.keep_days)
            elseif path == '/api/history/cleanup' then
                startup.report('Cleaning up page history')
                value, err, status = notebook:clean_history(
                    payload.keep_days, payload.revision
                )
            elseif path == '/api/rename' then
                value, err, status = notebook:rename(
                    payload.id, payload.destination, payload.revision
                )
            elseif path == '/api/trash' then
                value, err, status = notebook:trash(
                    payload.id, payload.revision
                )
            elseif path == '/api/trash/delete' then
                value, err, status = notebook:delete_forever(payload.tokens)
            elseif path == '/api/restore' then
                value, err, status = notebook:restore(payload.token)
            else return reply({ error = 'Not found.' }, 404) end
            return reply(value or { error = err }, status or 200)
        end
        return reply({ error = 'Not found.' }, 404)
    end
    local function handler(request, actual_port)
        local result = { pcall(route, request, actual_port) }
        if not result[1] then
            return reply(
                { error = tostring(result[2]):gsub('^.-:%d+: ', '') }, 400
            )
        end
        return result[2], result[3], result[4], result[5]
    end

    ----------------------------------------------------------------------------
    -- HTTP Server Listener Startup
    ----------------------------------------------------------------------------
    startup.set_recovery(
        'Close the process using this port, or choose a free port:\n  '
            .. launcher .. ' --port 0'
    )
    startup.report('Starting HTTP server on ' .. options.host .. ':' .. port)
    local ok, err = pcall(http.serve, port, handler, function(actual_port)
        startup.report('Server running')
        print('Leaf Wiki: http://127.0.0.1:' .. actual_port
            .. ' (listening on ' .. options.host
            .. (options.host == '0.0.0.0' and '; IPv4 + IPv6' or '')
            .. ') | Notebook: ' .. notebook.fs.root)
        io.stdout:flush()
    end, options.host, nil, { dual_stack = true,
        body_limits = {
            ['/api/page'] = 7 * 1024 * 1024,
            ['/api/image'] = 5 * 1024 * 1024,
            ['/api/capture'] = 128 * 1024,
            ['/api/backup/validate'] = 64 * 1024 * 1024,
            ['/api/backup/restore'] = 64 * 1024 * 1024 } })
    notebook:close()
    if not ok then error(err) end
end
return M
