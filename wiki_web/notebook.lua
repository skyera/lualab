--------------------------------------------------------------------------------
-- notebook.lua
-- Markdown source files, recoverable maintenance operations and local SQLite
-- index.
--------------------------------------------------------------------------------

local Fs = require('fs')
local DB = require('db')
local links = require('links')
local hash = require('hash')
local History = require('history')
local tags = require('tags')
local tasks = require('tasks')
local capture = require('capture')
local search = require('search')
local json = require('json')

local Notebook = {}
Notebook.__index = Notebook

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS pages(id TEXT PRIMARY KEY, title TEXT NOT NULL,
    content TEXT NOT NULL, revision TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS links(source TEXT NOT NULL, target TEXT NOT NULL, PRIMARY KEY(source,target));
CREATE INDEX IF NOT EXISTS links_target ON links(target);
]]

-- Increase this whenever the stored rows change meaning, for example when more
-- links are recognized. Unchanged pages are otherwise never indexed again.
local INDEX_VERSION = 2

-- seconds; full rescans are coalesced for read endpoints
local SYNC_INTERVAL = 1
local UNSUPPORTED_NAME = 'This file name cannot be a page name; rename the '
    .. 'file without \\ : # [ ] | or leading and trailing spaces'

--------------------------------------------------------------------------------
-- Notebook Lifecycle & Database Initialization
--------------------------------------------------------------------------------
function Notebook.open(data_dir, cache_dir, progress)
    progress = progress or function() end
    progress('Opening notebook: ' .. tostring(data_dir))
    local fs = Fs.open(data_dir)
    progress('Acquiring notebook lock')
    local locked, lock = pcall(fs.lock, fs)
    if not locked then
        fs:close()
        error(lock)
    end
    local self = setmetatable(
        { fs = fs, lock = lock, problems = {} }, Notebook
    )
    self.history = History.open(fs)
    local ok, err = pcall(function()
        assert(not fs:read('.leaf/restore-incomplete.json'),
            'Incomplete notebook restore: ' .. fs.root
                .. '. Preserve it for inspection and restore to a new folder.')
        self:remove_stale_writes(progress)
        progress('Preparing search cache: ' .. tostring(cache_dir))
        local cache = Fs.absolute(cache_dir)
        local cache_key, root_key = cache, fs.root
        if package.config:sub(1, 1) == '\\' then
            cache_key, root_key = cache:lower(), fs.root:lower()
        end
        assert(
            cache_key ~= root_key
                and cache_key:sub(1, #root_key + 1) ~= root_key .. '/',
            'Cache must be outside the notebook')
        local index_dir = Fs.absolute(
            cache .. '/' .. hash.sha256(fs.root):sub(1, 24)
        )
        self.index_path = index_dir .. '/index.db'
        local cache_fs = Fs.open(index_dir)
        local inspected, existing = pcall(
            cache_fs.file_exists, cache_fs, 'index.db'
        )
        cache_fs:close()
        assert(inspected, existing)
        progress(
            (
                existing and 'Opening SQLite index: '
                    or 'Creating SQLite search index: '
            )
                .. self.index_path
        )
        self.db = DB.open(self.index_path, SCHEMA)
        self:discard_outdated_index()
        progress('Recovering interrupted operations')
        self:recover()
        progress('Scanning notebook files')
        self:sync(progress)
    end)
    if not ok then
        self:close()
        error(err)
    end
    return self
end

--- Remove temporary files left by writes that were interrupted. Only call this
--- while holding the notebook lock, when no write can be in progress.
function Notebook:remove_stale_writes(progress)
    local paths = self.fs:list('', 0, 'stale')
    local removed = 0
    for _, path in ipairs(paths) do
        local ok, err = pcall(self.fs.remove, self.fs, path)
        if ok then
            removed = removed + 1
        else
            progress('Cannot remove leftover file ' .. path .. ': '
                .. tostring(err))
        end
    end
    if removed > 0 then
        progress('Removed ' .. removed .. ' leftover temporary files')
    end
end

-- Reject a new page name that Windows or a notebook backup cannot store.
-- Existing pages with such names stay usable.
local function require_portable(id)
    if not links.is_portable(id) then
        error('Choose another name: Windows and notebook backups do not accept '
            .. '< > " ? *, names such as CON or NUL, or names that end with a '
            .. 'space or dot', 0)
    end
end

--- Empty an index written by a different version so the next scan refills it.
function Notebook:discard_outdated_index()
    local stored = self.db:query('PRAGMA user_version')[1].user_version
    if stored == INDEX_VERSION then
        return
    end
    self.db:query('DELETE FROM pages')
    self.db:query('DELETE FROM links')
    self.db:query('PRAGMA user_version = ' .. INDEX_VERSION)
end

local function require_id(id)
    assert(links.page_id(id), 'Invalid page name')
    return id
end

function Notebook:page(id)
    require_id(id)
    local text = self.fs:read(id .. '.md')
    if not text then return nil end
    assert(
        links.valid_utf8(text) and not text:find('%z'),
        'Page must be UTF-8 text without NUL bytes'
    )
    return {
        id = id,
        title = id:match('[^/]+$'),
        content = text,
        revision = hash.sha256(text),
        tags = tags.parse(text)
    }
end

function Notebook:revision(id)
    require_id(id)
    local page = self:page(id)
    if not page then return nil, 'Page not found.', 404 end
    return { id = id, revision = page.revision }
end

--- Read a page for indexing. Returns the page, nil when the file is gone, or
--- nil and a `{ file, error }` problem when it cannot be read.
function Notebook:read_for_index(id)
    local ok, result = pcall(self.page, self, id)
    if ok then
        return result
    end
    local reason = tostring(result):gsub('^.-:%d+: ', '')
    return nil, { file = id .. '.md', error = reason }
end

--- Raise when unreadable pages would make `action` incomplete. Files with
--- unsupported names were never pages, so they do not block anything.
function Notebook:require_readable(action)
    for _, problem in ipairs(self.problems) do
        if not problem.unsupported then
            error(action .. ' stopped: cannot read ' .. problem.file
                .. ' (' .. problem.error .. ')', 0)
        end
    end
end

--- Update a page's index row and outgoing links when its revision changed.
--- The caller owns the surrounding transaction.
function Notebook:index_page(page)
    local current = self.db:query(
        'SELECT revision FROM pages WHERE id=?', { page.id }
    )[1]
    if current and current.revision == page.revision then
        return
    end
    self.db:query([[
        INSERT INTO pages VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET
            title=excluded.title,
            content=excluded.content,
            revision=excluded.revision
    ]], { page.id, page.title, page.content, page.revision })
    self.db:query('DELETE FROM links WHERE source=?', { page.id })
    for target in pairs(links.targets(page.id, page.content)) do
        self.db:query('INSERT INTO links VALUES(?,?)', { page.id, target })
    end
end

--- Rescan the notebook. Unreadable pages and folders are left out of the index
--- and listed in `self.problems`; index failures roll back and raise.
function Notebook:sync(progress)
    local seen, page_tags, problems = {}, {}, {}
    self.db:query('BEGIN;')
    local ok, err = pcall(function()
        local paths = self.fs:list('', 0, false, problems)
        if progress then
            for _, problem in ipairs(problems) do
                progress('Skipped unreadable folder: ' .. problem.file
                    .. ' (' .. problem.error .. ')')
            end
            progress('Indexing ' .. #paths .. ' pages')
        end
        for index, path in ipairs(paths) do
            if progress and (index == 1 or index % 25 == 0) then
                progress('Indexing ' .. index .. '/' .. #paths .. ': ' .. path)
            end
            local id = path:sub(1, -4)
            if progress and not links.is_portable(id) then
                progress('Page name does not work on Windows or in backups: '
                    .. id)
            end
            if links.page_id(id) then
                local page, problem = self:read_for_index(id)
                if page then
                    page_tags[id] = page.tags
                    seen[id] = true
                    self:index_page(page)
                elseif problem then
                    problems[#problems + 1] = problem
                    if progress then
                        progress('Skipped unreadable page: ' .. problem.file
                            .. ' (' .. problem.error .. ')')
                    end
                end
            else
                problems[#problems + 1] = {
                    file = path,
                    error = UNSUPPORTED_NAME,
                    unsupported = true,
                }
                if progress then
                    progress('Skipped unsupported file name: ' .. path)
                end
            end
        end
        for _, row in ipairs(self.db:query('SELECT id FROM pages')) do
            if not seen[row.id] then
                self.db:query('DELETE FROM pages WHERE id=?', { row.id })
                self.db:query('DELETE FROM links WHERE source=?', { row.id })
            end
        end
        self.db:query('COMMIT;')
    end)
    if not ok then
        self.db:query('ROLLBACK;')
        error(err)
    end
    self.page_tags = page_tags
    self.problems = problems
    self.last_sync = os.time()
end

-- Index one page after a single-file change instead of rescanning the notebook.
function Notebook:sync_page(id)
    require_id(id)
    local page = self:page(id)
    local current = self.db:query(
        'SELECT revision FROM pages WHERE id=?', { id }
    )[1]
    if not page then
        if current then
            self.db:query('BEGIN;')
            local ok, err = pcall(function()
                self.db:query('DELETE FROM pages WHERE id=?', { id })
                self.db:query('DELETE FROM links WHERE source=?', { id })
            end)
            if not ok then
                self.db:query('ROLLBACK;')
                error(err)
            end
            self.db:query('COMMIT;')
            self.page_tags[id] = nil
        end
        return
    end
    self.db:query('BEGIN;')
    local ok, err = pcall(self.index_page, self, page)
    if not ok then
        self.db:query('ROLLBACK;')
        error(err)
    end
    self.db:query('COMMIT;')
    self.page_tags[id] = page.tags
end

-- Read endpoints reuse a recent full scan; external changes appear within one
-- interval.
function Notebook:sync_if_stale(interval)
    interval = interval or SYNC_INTERVAL
    local now = os.time()
    local indexed = self.db:query('SELECT COUNT(*) AS count FROM pages')[1]
    if not indexed or indexed.count == 0 or not self.last_sync
        or now < self.last_sync or now - self.last_sync >= interval then
        self:sync()
    end
end

local function escape_like(text)
    return (text:gsub('[\\%%_]', '\\%0'))
end

-- Return the pages that may match a parsed query. SQLite handles the ASCII
-- terms and paths; the second result is true when others remain to be checked,
-- because LIKE compares them case-sensitively.
function Notebook:search_candidates(parsed)
    local sql = 'SELECT id,title,revision,content FROM pages WHERE 1=1'
    local params, is_partial = {}, false
    for _, term in ipairs(parsed.terms) do
        if term:find('[\128-\255]') then
            is_partial = true
        else
            local escaped = escape_like(term)
            sql = sql
                .. [[ AND (id LIKE ? ESCAPE '\' OR content LIKE ? ESCAPE '\')]]
            params[#params + 1] = '%' .. escaped .. '%'
            params[#params + 1] = '%' .. escaped .. '%'
        end
    end
    for _, path in ipairs(parsed.paths) do
        if path:find('[\128-\255]') then
            is_partial = true
        else
            local escaped = escape_like(path)
            sql = sql .. [[ AND (id LIKE ? ESCAPE '\' OR id LIKE ? ESCAPE '\')]]
            params[#params + 1] = escaped
            params[#params + 1] = escaped .. '/%'
        end
    end
    return self.db:query(sql .. ' ORDER BY id', params), is_partial
end

function Notebook:state(query, fresh)
    self:sync_if_stale(fresh and 0 or nil)
    local parsed = search.parse(query or '')
    local rows
    if #parsed.terms == 0 and #parsed.paths == 0 and #parsed.tags == 0 then
        rows = self.db:query(
            'SELECT id,title,revision,substr(content,1,160) AS snippet,'
            .. 'length(CAST(content AS BLOB)) AS size FROM pages ORDER BY id')
    else
        local candidates, is_partial = self:search_candidates(parsed)
        rows = {}
        for _, row in ipairs(candidates) do
            row.tags = self.page_tags[row.id] or {}
            if search.matches_tags(row.tags, parsed.tags)
                and (not is_partial
                    or search.matches_text(row, parsed)) then
                row.snippet = search.snippet(row.content, parsed.terms)
                row.size = #row.content
                row.content = nil
                rows[#rows + 1] = row
            end
        end
    end
    local non_portable = {}
    for _, row in ipairs(rows) do
        row.tags = row.tags or self.page_tags[row.id] or {}
        if not links.is_portable(row.id) then
            non_portable[#non_portable + 1] = row.id
        end
    end
    return {
        pages = rows,
        data_dir = self.fs.root,
        index_path = self.index_path,
        trash = self:trash_list(),
        terms = parsed.terms,
        problems = self.problems,
        non_portable = non_portable,
    }
end

function Notebook:backlinks(id)
    require_id(id)
    self:sync_if_stale()
    return self.db:query(
        'SELECT source AS id FROM links WHERE target=? ORDER BY source', { id }
    )
end

-- Return whether a page is missing from the index only because its file or
-- folder could not be read.
function Notebook:is_unreadable(id)
    local file = id .. '.md'
    for _, problem in ipairs(self.problems) do
        local folder = problem.file:match('^.*/$')
        if problem.file == file
            or (folder and file:sub(1, #folder) == folder) then
            return true
        end
    end
    return false
end

--- Return links to pages that do not exist, as `{ target, sources }` rows.
function Notebook:broken_links(fresh)
    self:sync_if_stale(fresh and 0 or nil)
    local rows = {}
    for _, link in ipairs(self.db:query([[
        SELECT target, source FROM links
        WHERE target NOT IN (SELECT id FROM pages) ORDER BY target, source
    ]])) do
        local row = rows[#rows]
        if row and row.target == link.target then
            row.sources[#row.sources + 1] = link.source
        elseif not self:is_unreadable(link.target) then
            rows[#rows + 1] = {
                target = link.target,
                sources = { link.source },
            }
        end
    end
    return { broken_links = rows }
end

function Notebook:graph(fresh)
    self:sync_if_stale(fresh and 0 or nil)
    local pages = self.db:query('SELECT id, title FROM pages ORDER BY id')
    local links_rows = self.db:query(
        'SELECT source, target FROM links ORDER BY source, target'
    )
    local nodes = {}
    local valid = {}
    for _, page in ipairs(pages) do
        nodes[#nodes + 1] = {
            id = page.id,
            title = page.title,
            tags = self.page_tags[page.id] or {},
        }
        valid[page.id] = true
    end
    local edges = {}
    local degree = {}
    for _, link in ipairs(links_rows) do
        if valid[link.source] and valid[link.target] then
            edges[#edges + 1] = {
                source = link.source,
                target = link.target,
            }
            degree[link.source] = (degree[link.source] or 0) + 1
            degree[link.target] = (degree[link.target] or 0) + 1
        end
    end
    for _, node in ipairs(nodes) do
        node.degree = degree[node.id] or 0
    end
    return {
        nodes = nodes,
        edges = edges,
    }
end

function Notebook:tasks(fresh)
    self:sync_if_stale(fresh and 0 or nil)
    local result = {}
    for _, page in ipairs(
        self.db:query('SELECT id,content,revision FROM pages ORDER BY id')
    ) do
        for _, task in ipairs(tasks.parse(page.content)) do
            task.position = nil
            task.id, task.revision = page.id, page.revision
            task.tags = self.page_tags[page.id] or {}
            result[#result + 1] = task
        end
    end
    return { tasks = result }
end

function Notebook:capture(date, text, kind, revision)
    local id, heading, entry = capture.entry(date, text, kind)
    assert(type(revision) == 'string', 'Revision is required')
    local page = self:page(id)
    if (page and page.revision or '') ~= revision then
        return nil,
            'Journal changed. Your capture was not added; try again to append to the latest version.',
            409
    end
    local content = page and page.content or heading
    local newline = content:find('\r\n', 1, true) and '\r\n' or '\n'
    entry = entry:gsub('\n', newline)
    local ending = content:gsub('\r\n', '\n')
    local separator = ending == '' and ''
        or ending:sub(-2) == '\n\n' and ''
        or ending:sub(-1) == '\n' and newline
        or newline .. newline
    content = content .. separator .. entry .. newline
    local saved, err, status = self:save(id, content, revision)
    if not saved then return nil, err, status end
    assert(
        saved.content == content,
        'Capture write verification failed for ' .. id
            .. '.md; inspect the journal before retrying'
    )
    return saved
end

function Notebook:update_task(id, line, done, revision)
    require_id(id)
    assert(
        type(line) == 'number' and line >= 1 and line == math.floor(line),
        'Invalid task line'
    )
    assert(type(done) == 'boolean', 'Task completion must be a boolean')
    assert(type(revision) == 'string', 'Revision is required')
    local page = self:page(id)
    if not page then
        return nil, 'Task page not found. Refresh the task list.', 404
    end
    if page.revision ~= revision then
        return nil,
            'Task page changed. Refresh the task list before trying again.', 409
    end
    for _, task in ipairs(tasks.parse(page.content)) do
        if task.line == line then
            local content = page.content:sub(1, task.position - 1)
                .. (done and 'x' or ' ')
                .. page.content:sub(task.position + 1)
            return self:save(id, content, revision)
        end
    end
    return nil, 'Task no longer exists at this line. Refresh the task list.',
        404
end

--- Save a page. `keep_version` always records the replaced text in history;
--- otherwise rapid small edits share one version.
function Notebook:save(id, content, revision, keep_version)
    require_id(id)
    assert(
        type(content) == 'string'
            and #content <= 1024 * 1024
            and not content:find('%z')
        and links.valid_utf8(content), 'Page must be UTF-8 text up to 1 MiB')
    assert(type(revision) == 'string', 'Revision is required')
    local old, problem = self:read_for_index(id)
    if problem then
        error('Cannot save over unreadable page ' .. problem.file
            .. ' (' .. problem.error .. ')', 0)
    end
    if (old and old.revision or '') ~= revision then
        return nil,
            'This page changed outside this editor. Copy your draft before reloading.',
            409
    end
    if not old then
        require_portable(id)
    end
    if old and old.content ~= content then
        if keep_version then
            self.history:remember(old)
        else
            self.history:remember_autosave(old, content)
        end
    end
    self.fs:write(id .. '.md', content)
    self:sync_page(id)
    return self:page(id)
end

function Notebook:versions(id)
    require_id(id)
    local page = self:page(id)
    if not page then return nil, 'Page not found.', 404 end
    return {
        id = id,
        current_revision = page.revision,
        versions = self.history:list(id)
    }
end

function Notebook:version(id, revision)
    require_id(id)
    local version = self.history:version(id, revision)
    if not version then return nil, 'History version not found.', 404 end
    return version
end

function Notebook:restore_version(id, selected, revision)
    require_id(id)
    local current = self:page(id)
    if not current then return nil, 'Page not found.', 404 end
    if current.revision ~= revision then
        return nil, 'Page changed. Reload history before restoring.', 409
    end
    local version, err, status = self:version(id, selected)
    if not version then return nil, err, status end
    local content = version.content
    if version.source ~= id or version.moves then
        local mapping = {}
        for source, target in pairs(version.moves or {}) do
            mapping[source] = target
        end
        mapping[version.source] = id
        content = links.relocate(content, version.source, mapping)
        local old_name, new_name = version.source:match('[^/]+$'),
            id:match('[^/]+$')
        content = links.prose(content, function(piece)
            return (
                piece:gsub(
                    '(!%[[^%]]*%]%()([^%)]+)(%))', function(first, target, last)
                if target:sub(1, #old_name + 13) == old_name
                    .. '.attachments/' then
                    target = new_name .. '.attachments/'
                        .. target:sub(#old_name + 14)
                end
                return first .. target .. last
            end))
        end)
    end
    return self:save(id, content, revision, true)
end

function Notebook:image(id, bytes)
    require_id(id)
    assert(self:page(id), 'Save or create the page before attaching an image')
    assert(
        #bytes > 0 and #bytes <= 5 * 1024 * 1024, 'Images are limited to 5 MiB'
    )
    local extension
    if bytes:sub(1, 8) == '\137PNG\r\n\26\n' then extension = 'png'
    elseif bytes:sub(1, 3) == '\255\216\255' then extension = 'jpg'
    elseif bytes:sub(1, 6) == 'GIF87a' or bytes:sub(1, 6) == 'GIF89a' then
        extension = 'gif'
    elseif bytes:sub(1, 4) == 'RIFF' and bytes:sub(9, 12) == 'WEBP' then
        extension = 'webp'
    end
    assert(extension, 'Use a PNG, JPEG, GIF or WebP image')
    local name = hash.sha256(bytes):sub(1, 24) .. '.' .. extension
    self.fs:write(id .. '.attachments/' .. name, bytes)
    return {
        file = name,
        markdown = '![' .. 'Image' .. '](' .. id:match('[^/]+$')
            .. '.attachments/' .. name .. ')'
    }
end

function Notebook:attachments(fresh)
    self:sync_if_stale(fresh and 0 or nil)
    local rows = {}
    for _, page in ipairs(
        self.db:query('SELECT id, content FROM pages ORDER BY id')
    ) do
        local referenced = {}
        local folder = page.id:match('[^/]+$') .. '.attachments/'
        links.prose(page.content, function(piece)
            for target in piece:gmatch('!%[[^%]]*%]%(([^%s%)]+)%)') do
                if target:sub(1, #folder) == folder then
                    local name = target:sub(#folder + 1)
                    if name:match('^[%w_-]+%.%a+$')
                        and (
                            { png = true, jpg = true, gif = true, webp = true }
                        )[name:match('%.(.*)$')] then
                        referenced[name] = true
                    end
                end
            end
            return piece
        end)
        local found = {}
        for _, image in ipairs(
            self.fs:list(page.id .. '.attachments', 0, true)
        ) do
            found[image.file] = true
            rows[#rows + 1] = {
                page = page.id,
                file = image.file,
                bytes = image.bytes,
                referenced = referenced[image.file] == true, missing = false,
                error = image.bytes > 5 * 1024 * 1024
                    and 'Image exceeds the 5 MiB serving limit.'
                    or nil }
        end
        for name in pairs(referenced) do
            if not found[name] then
                rows[#rows + 1] = {
                    page = page.id,
                    file = name,
                    referenced = true,
                    missing = true
                }
            end
        end
        assert(
            #rows <= 10000,
            'Attachment manager is limited to 10,000 images; inspect notebook folders directly.'
        )
    end
    table.sort(rows, function(a, b)
        if a.page == b.page then return a.file < b.file end
        return a.page < b.page
    end)
    return { attachments = rows }
end

function Notebook:attachment(id, name)
    require_id(id)
    assert(
        type(name) == 'string' and name:match('^[%w_-]+%.[%a]+$'),
        'Invalid attachment name'
    )
    local extension = name:match('%.(%a+)$')
    local mime = (
        {
            png = 'image/png',
            jpg = 'image/jpeg',
            gif = 'image/gif',
            webp = 'image/webp'
        }
    )[extension]
    assert(mime, 'Invalid attachment type')
    return self.fs:read(id .. '.attachments/' .. name, 5 * 1024 * 1024), mime
end

-- Journal before changing multiple files. Startup rolls interrupted operations
-- back.
function Notebook:recover()
    local raw = self.fs:read('.leaf/transaction.json', 32 * 1024 * 1024)
    if not raw then return end
    local transaction = json.decode(raw)
    for _, operation in ipairs(transaction.files) do
        assert(links.page_id(operation.id), 'Invalid recovery journal')
        local current = self.fs:read(operation.id .. '.md') or false
        assert(current == operation.before or current == operation.after,
            'Recovery stopped: a transaction page was edited externally. Preserve the files and recovery journal.')
    end
    for _, entry in ipairs(transaction.histories or {}) do
        require_id(entry.id)
        local current = self.fs:read(
            self.history:manifest_path(entry.id), 32 * 1024 * 1024
        )
            or false
        assert(current == entry.before or current == entry.after,
            'Recovery stopped: history was edited externally. Preserve the files and recovery journal.')
    end
    for _, moved in ipairs(transaction.moves or {}) do
        require_id(moved.from:match('^(.*)%.attachments$'))
        require_id(moved.to:match('^(.*)%.attachments$'))
        assert(
            self.fs:directory_exists(moved.from)
                ~= self.fs:directory_exists(moved.to),
            'Attachment recovery collision or missing directory; preserve the journal.')
    end
    for _, operation in ipairs(transaction.files) do
        assert(links.page_id(operation.id), 'Invalid recovery journal')
        if operation.before ~= false then
            self.fs:write(operation.id .. '.md', operation.before)
        elseif self.fs:read(operation.id .. '.md') then
            self.fs:remove(operation.id .. '.md')
        end
    end
    if transaction.moved then
        local moved = transaction.moved
        if self.fs:directory_exists(moved.to) then
            assert(
                not self.fs:directory_exists(moved.from),
                'Attachment recovery destination is occupied'
            )
            self.fs:move(moved.to, moved.from)
        end
    end
    for index = #(transaction.moves or {}), 1, -1 do
        local moved = transaction.moves[index]
        if self.fs:directory_exists(moved.to) then
            self.fs:move(moved.to, moved.from)
        end
    end
    for _, entry in ipairs(transaction.histories or {}) do
        local path = self.history:manifest_path(entry.id)
        if entry.before ~= false then self.fs:write(path, entry.before)
        elseif self.fs:read(path, 32 * 1024 * 1024) then
            self.fs:remove(path)
        end
    end
    if transaction.trash_before then
        self.fs:write('.leaf/trash.json', transaction.trash_before)
        if transaction.trash_file
            and self.fs:read(
                '.leaf/trash/' .. transaction.trash_file .. '.md'
            ) then
            self.fs:remove('.leaf/trash/' .. transaction.trash_file .. '.md')
        end
    end
    self.fs:remove('.leaf/transaction.json')
end

function Notebook:rename(id, destination, revision)
    require_id(id)
    require_id(destination)
    require_portable(destination)
    local page = self:page(id)
    assert(page, 'Page not found')
    if page.revision ~= revision then
        return nil, 'Page changed. Reload before renaming.', 409
    end
    if self:page(destination) then
        return nil, 'A page already exists at the destination.', 409
    end
    assert(
        not self.fs:directory_exists(destination .. '.attachments'),
        'Destination attachment directory already exists'
    )
    self:sync()
    self:require_readable('Rename')
    local files = {
        { id = destination, before = false, after = page.content },
        { id = id, before = page.content, after = false },
    }
    local pages = self.db:query('SELECT id, content FROM pages ORDER BY id')
    for _, indexed in ipairs(pages) do
        local source, before = indexed.id, indexed.content
        local after = links.rename(before, source, id, destination)
        if source == id then
            local old_name, new_name = id:match('[^/]+$'),
                destination:match('[^/]+$')
            after = links.prose(after, function(piece)
                return (
                    piece:gsub(
                        '(!%[[^%]]*%]%()([^%)]+)(%))',
                        function(first, target, last)
                    if target:sub(1, #old_name + 13) == old_name
                        .. '.attachments/' then
                        target = new_name .. '.attachments/'
                            .. target:sub(#old_name + 14)
                    end
                    return first .. target .. last
                end))
            end)
            files[1].after = after
        elseif after ~= before then
            files[#files + 1] = { id = source, before = before, after = after }
        end
    end
    local transaction = { files = files }
    local encoded = json.encode(transaction)
    assert(
        #encoded <= 32 * 1024 * 1024,
        'Rename affects too much content; rename fewer linked pages first'
    )
    for _, operation in ipairs(files) do
        if operation.before ~= false then
            self.history:remember(
                { id = operation.id, content = operation.before,
                revision = hash.sha256(operation.before) })
        end
    end
    self.history:inherit(id, destination)
    self.fs:write('.leaf/transaction.json', encoded)
    local ok, err = pcall(function()
        for _, operation in ipairs(files) do
            if operation.after == false then
                self.fs:remove(operation.id .. '.md')
            else self.fs:write(operation.id .. '.md', operation.after) end
        end
        -- No attachments is common; move only if the directory exists.
        if self.fs:directory_exists(id .. '.attachments') then
            transaction.moved = {
                from = id .. '.attachments',
                to = destination .. '.attachments'
            }
            self.fs:write('.leaf/transaction.json', json.encode(transaction))
            self.fs:move(transaction.moved.from, transaction.moved.to)
        end
        self.fs:remove('.leaf/transaction.json')
    end)
    if not ok then
        self:recover()
        error(err)
    end
    self:sync()
    return self:page(destination)
end

function Notebook:folder_plan(source, destination)
    require_id(source)
    require_id(destination)
    require_portable(destination)
    assert(
        source ~= destination
            and source:sub(1, #destination + 1) ~= destination .. '/'
        and destination:sub(1, #source + 1) ~= source .. '/',
        'Source and destination folders must not overlap')
    self:sync()
    self:require_readable('Folder move')
    local pages = self.db:query(
        'SELECT id, content, revision FROM pages ORDER BY id'
    )
    local mapping, moved_pages, images, linked_pages = {}, 0, 0, 0
    local snapshots = {}
    for _, page in ipairs(pages) do
        snapshots[#snapshots + 1] = { id = page.id, revision = page.revision }
        if page.id == source
            or page.id:sub(1, #source + 1) == source .. '/' then
            local target = destination .. page.id:sub(#source + 1)
            require_id(target)
            mapping[page.id] = target
            moved_pages = moved_pages + 1
        end
        assert(
            page.id ~= destination
                and page.id:sub(1, #destination + 1) ~= destination .. '/',
            'Destination namespace already contains pages: ' .. page.id)
    end
    assert(moved_pages > 0, 'Source folder has no pages: ' .. source)
    mapping[source] = destination
    for _, page in ipairs(pages) do
        for target in pairs(links.targets(page.id, page.content)) do
            if target:sub(1, #source + 1) == source .. '/' then
                local relocated = destination .. target:sub(#source + 1)
                require_id(relocated)
                mapping[target] = relocated
            end
        end
    end
    local files, moves, histories = {}, {}, {}
    for _, page in ipairs(pages) do
        local after = links.relocate(page.content, page.id, mapping)
        if mapping[page.id] then
            local target = mapping[page.id]
            assert(
                not self.fs:read(target .. '.md'),
                'Destination page is occupied: ' .. target
            )
            assert(
                not self.fs:directory_exists(target .. '.attachments'),
                'Destination images are occupied: ' .. target
            )
            local old_name, new_name = page.id:match('[^/]+$'),
                target:match('[^/]+$')
            after = links.prose(after, function(piece)
                return (
                    piece:gsub(
                        '(!%[[^%]]*%]%()([^%)]+)(%))',
                        function(first, image, last)
                    local folder = old_name .. '.attachments/'
                    if image:sub(1, #folder) == folder then
                        image = new_name .. '.attachments/'
                            .. image:sub(#folder + 1)
                    end
                    return first .. image .. last
                end))
            end)
            files[#files + 1] = { id = target, before = false, after = after }
            files[#files + 1] = {
                id = page.id,
                before = page.content,
                after = false
            }
            local source_manifest = self.fs:read(
                self.history:manifest_path(page.id), 32 * 1024 * 1024
            )
                or false
            local target_manifest = self.fs:read(
                self.history:manifest_path(target), 32 * 1024 * 1024
            )
                or false
            histories[#histories + 1] = { source = page.id, id = target,
                source_before = source_manifest, before = target_manifest }
            if self.fs:directory_exists(page.id .. '.attachments') then
                local entries = self.fs:list(page.id .. '.attachments', 0, true)
                images = images + #entries
                moves[#moves + 1] = {
                    from = page.id .. '.attachments',
                    to = target .. '.attachments',
                    images = entries
                }
            end
        elseif after ~= page.content then
            linked_pages = linked_pages + 1
            files[#files + 1] = {
                id = page.id,
                before = page.content,
                after = after
            }
            local manifest = self.fs:read(
                self.history:manifest_path(page.id), 32 * 1024 * 1024
            )
                or false
            histories[#histories + 1] = {
                source = page.id,
                id = page.id,
                source_before = manifest,
                before = manifest
            }
        end
    end
    local encoded = json.encode(
        { source = source, destination = destination, snapshots = snapshots,
        files = files, moves = moves, histories = histories })
    assert(
        #encoded <= 32 * 1024 * 1024,
        'Folder move exceeds the 32 MiB planning limit; move smaller folders'
    )
    return {
        revision = hash.sha256(encoded),
        pages = moved_pages,
        images = images,
        linked_pages = linked_pages,
        mapping = mapping, files = files, moves = moves, histories = histories }
end

function Notebook:move_folder(source, destination, revision, progress)
    progress = progress or function() end
    progress(
        'Checking folder move: ' .. tostring(source) .. ' -> '
            .. tostring(destination)
    )
    local plan = self:folder_plan(source, destination)
    if plan.revision ~= revision then
        return nil, 'Notebook changed. Preview the folder move again.', 409
    end
    for _, operation in ipairs(plan.files) do
        assert(
            (self.fs:read(operation.id .. '.md') or false) == operation.before,
            'Page changed before folder move: ' .. operation.id)
    end
    for _, operation in ipairs(plan.files) do
        if operation.before ~= false then
            progress('Archiving before folder move: ' .. operation.id)
            self.history:remember(
                { id = operation.id, content = operation.before,
                revision = hash.sha256(operation.before) })
        end
    end
    for _, entry in ipairs(plan.histories) do
        if entry.source == entry.id then
            entry.before = self.fs:read(
                self.history:manifest_path(entry.id), 32 * 1024 * 1024
            )
                or false
        end
        entry.after = json.encode(
            self.history:inheritance(entry.source, entry.id, plan.mapping)
        )
        entry.source_before = nil
    end
    local transaction = {
        files = plan.files,
        moves = plan.moves,
        histories = plan.histories
    }
    for _, move in ipairs(transaction.moves) do move.images = nil end
    local encoded = json.encode(transaction)
    assert(
        #encoded <= 32 * 1024 * 1024,
        'Folder move recovery journal exceeds 32 MiB; move smaller folders'
    )
    self.fs:write('.leaf/transaction.json', encoded)
    assert(self.fs:read('.leaf/transaction.json', 32 * 1024 * 1024) == encoded,
        'Cannot verify folder move recovery journal; preserve the notebook and journal for inspection')
    local ok, err = pcall(function()
        for _, entry in ipairs(transaction.histories) do
            progress('Relocating history: ' .. entry.id)
            self.fs:write(self.history:manifest_path(entry.id), entry.after)
        end
        for _, operation in ipairs(transaction.files) do
            progress('Updating folder move page: ' .. operation.id)
            if operation.after == false then
                self.fs:remove(operation.id .. '.md')
            else self.fs:write(operation.id .. '.md', operation.after) end
        end
        for _, move in ipairs(transaction.moves) do
            progress('Moving attachments: ' .. move.from .. ' -> ' .. move.to)
            self.fs:move(move.from, move.to)
        end
        progress('Verifying folder move files, history, and attachments')
        for _, operation in ipairs(transaction.files) do
            assert(
                (self.fs:read(operation.id .. '.md') or false)
                    == operation.after,
                'Folder move verification failed: ' .. operation.id)
        end
        for _, entry in ipairs(transaction.histories) do
            assert(
                self.fs:read(
                    self.history:manifest_path(entry.id), 32 * 1024 * 1024
                ) == entry.after,
                'Moved history verification failed: ' .. entry.id)
        end
        for _, move in ipairs(transaction.moves) do
            assert(
                self.fs:directory_exists(move.to)
                    and not self.fs:directory_exists(move.from),
                'Moved attachment verification failed: ' .. move.to)
        end
        self.fs:remove('.leaf/transaction.json')
    end)
    if not ok then
        self:recover()
        error(err)
    end
    self:sync()
    return { moved = plan.pages, mapping = plan.mapping }
end

--------------------------------------------------------------------------------
-- Trash & Restore Operations
--------------------------------------------------------------------------------
function Notebook:trash_list()
    local raw = self.fs:read('.leaf/trash.json', 1024 * 1024)
    return raw and json.decode(raw) or {}
end

function Notebook:trash(id, revision)
    require_id(id)
    local page = self:page(id)
    assert(page, 'Page not found')
    if page.revision ~= revision then
        return nil, 'Page changed. Reload before deleting.', 409
    end
    local entries = self:trash_list()
    local token = hash.sha256(
        id .. page.revision .. os.time() .. #entries
    ):sub(1, 24)
    local transaction = {
        files = { { id = id, before = page.content, after = false } },
        trash_before = json.encode(entries), trash_file = token }
    self.history:remember(page)
    if self.fs:directory_exists(id .. '.attachments') then
        transaction.moved = {
            from = id .. '.attachments',
            to = '.leaf/trash/' .. token .. '.attachments'
        }
    end
    self.fs:write('.leaf/transaction.json', json.encode(transaction))
    local ok, err = pcall(function()
        self.fs:write('.leaf/trash/' .. token .. '.md', page.content)
        if transaction.moved then
            self.fs:move(transaction.moved.from, transaction.moved.to)
        end
        entries[#entries + 1] = {
            token = token,
            id = id,
            deleted_at = os.time(),
            attachments = transaction.moved ~= nil
        }
        self.fs:write('.leaf/trash.json', json.encode(entries))
        self.fs:remove(id .. '.md')
        self.fs:remove('.leaf/transaction.json')
    end)
    if not ok then
        self:recover()
        error(err)
    end
    self:sync()
    return { deleted = true }
end

function Notebook:restore(token)
    local entries = self:trash_list()
    for index, entry in ipairs(entries) do
        if entry.token == token then
            require_id(entry.id)
            if self:page(entry.id) then
                return nil,
                    'A page already exists. Rename it before restoring.', 409
            end
            assert(token:match('^%x+$'), 'Invalid trash token')
            local text = assert(
                self.fs:read('.leaf/trash/' .. token .. '.md'),
                'Trashed page is missing'
            )
            local transaction = {
                files = { { id = entry.id, before = false, after = text } },
                trash_before = json.encode(entries) }
            if entry.attachments then
                assert(not self.fs:directory_exists(entry.id .. '.attachments'),
                    'Restore attachment destination is occupied')
                assert(
                    self.fs:directory_exists(
                        '.leaf/trash/' .. token .. '.attachments'
                    ),
                    'Trashed attachments are missing')
                transaction.moved = {
                    from = '.leaf/trash/' .. token .. '.attachments',
                    to = entry.id .. '.attachments'
                }
            end
            self.fs:write('.leaf/transaction.json', json.encode(transaction))
            local ok, err = pcall(function()
                if transaction.moved then
                    self.fs:move(transaction.moved.from, transaction.moved.to)
                end
                self.fs:write(entry.id .. '.md', text)
                table.remove(entries, index)
                self.fs:write('.leaf/trash.json', json.encode(entries))
                self.fs:remove('.leaf/transaction.json')
            end)
            if not ok then
                self:recover()
                error(err)
            end
            self.fs:remove('.leaf/trash/' .. token .. '.md')
            self:sync()
            return self:page(entry.id)
        end
    end
    return nil, 'Trashed page not found.', 404
end

-- Remove a folder in the notebook with everything in it.
function Notebook:remove_folder(folder)
    local children, seen = {}, {}
    for _, path in ipairs(self.fs:list(folder, 0, 'all')) do
        self.fs:remove(path)
        local parent = path:match('^(.*)/')
        while #parent > #folder and not seen[parent] do
            seen[parent] = true
            children[#children + 1] = parent
            parent = parent:match('^(.*)/')
        end
    end
    -- Longer paths first, so each folder is empty when it is removed.
    table.sort(children, function(a, b)
        return #a > #b
    end)
    for _, path in ipairs(children) do
        self.fs:remove_directory(path)
    end
    self.fs:remove_directory(folder)
end

--- Permanently delete trashed pages and their images; history is kept. Files go
--- before their entry, so an interrupted deletion stays listed and can be
--- repeated.
function Notebook:delete_forever(tokens)
    assert(type(tokens) == 'table', 'Trash tokens are required')
    local selected, kept, requested, deleted = {}, {}, 0, 0
    for _, token in ipairs(tokens) do
        assert(type(token) == 'string' and token:match('^%x+$'),
            'Invalid trash token')
        requested = requested + (selected[token] and 0 or 1)
        selected[token] = true
    end
    for _, entry in ipairs(self:trash_list()) do
        if selected[entry.token] then
            deleted = deleted + 1
        else
            kept[#kept + 1] = entry
        end
    end
    if deleted ~= requested then
        return nil, 'Trashed page not found. Reopen the trash.', 404
    end
    for _, token in ipairs(tokens) do
        local base = '.leaf/trash/' .. token
        if self.fs:directory_exists(base .. '.attachments') then
            self:remove_folder(base .. '.attachments')
        end
        if self.fs:read(base .. '.md') then
            self.fs:remove(base .. '.md')
        end
    end
    self.fs:write('.leaf/trash.json', json.encode(kept))
    return { deleted = deleted }
end

--------------------------------------------------------------------------------
-- History Cleanup
--------------------------------------------------------------------------------
local function summarize_cleanup(plan)
    return {
        versions = plan.versions,
        pages = #plan.changed,
        files = #plan.blobs,
        bytes = plan.bytes,
        revision = plan.revision,
    }
end

--- Describe what `clean_history` would delete; see `History:thin`.
function Notebook:plan_history_cleanup(keep_days)
    return summarize_cleanup(self.history:plan_cleanup(keep_days))
end

--- Permanently delete old page versions, if the plan still matches `revision`.
function Notebook:clean_history(keep_days, revision)
    local plan = self.history:plan_cleanup(keep_days)
    if plan.revision ~= revision then
        return nil, 'History changed. Preview the cleanup again.', 409
    end
    self.history:apply_cleanup(plan)
    return summarize_cleanup(plan)
end

--------------------------------------------------------------------------------
-- Notebook Closure
--------------------------------------------------------------------------------
function Notebook:close()
    if self.db then
        self.db:close()
        self.db = nil
    end
    if self.lock then
        self.lock()
        self.lock = nil
    end
    if self.fs then
        self.fs:close()
    end
end
return Notebook
