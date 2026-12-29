--------------------------------------------------------------------------------
-- history.lua
-- Durable Markdown snapshots inside the notebook; content-addressed blobs and
-- atomic per-page manifests. History writes must finish before live pages
-- change.
--------------------------------------------------------------------------------

local hash = require('hash')
local links = require('links')
local json = require('json')

local History = {}
History.__index = History

local MAX_MANIFEST = 32 * 1024 * 1024
-- Autosaves this close together share one history version.
local MERGE_SECONDS = 5 * 60
-- A save that drops at least this many bytes is always kept.
local KEEP_REMOVED_BYTES = 200

--------------------------------------------------------------------------------
-- History Manifest Helpers
--------------------------------------------------------------------------------
local function manifest_path(id)
    assert(links.page_id(id), 'Invalid page name')
    return '.leaf/history/pages/' .. hash.sha256(id) .. '.json'
end

local function valid_revision(value)
    return type(value) == 'string'
        and #value == 64
        and value:match('^[a-f0-9]+$')
end

function History.open(fs)
    return setmetatable({ fs = fs }, History)
end

function History:manifest_path(id)
    return manifest_path(id)
end

--------------------------------------------------------------------------------
-- Manifest Read & Write Operations
--------------------------------------------------------------------------------
function History:list(id)
    return self:read_manifest(manifest_path(id))
end

function History:read_manifest(path)
    local raw = self.fs:read(path, MAX_MANIFEST)
    if not raw then return {} end
    local entries = json.decode(raw)
    assert(type(entries) == 'table', 'Invalid page history')
    for key in pairs(entries) do
        assert(
            type(key) == 'number'
                and key >= 1
                and key <= #entries
                and key % 1 == 0,
            'Invalid page history')
    end
    local seen = {}
    for _, entry in ipairs(entries) do
        assert(
            type(entry) == 'table'
                and valid_revision(entry.revision)
                and links.page_id(entry.source)
            and type(entry.saved_at) == 'number' and entry.saved_at >= 0
            and type(entry.bytes) == 'number'
                and entry.bytes >= 0
                and entry.bytes <= 1024 * 1024,
            'Invalid page history')
        assert(not seen[entry.revision], 'Duplicate history revision')
        if entry.moves then
            assert(
                type(entry.moves) == 'table', 'Invalid history relocation map'
            )
            for source, target in pairs(entry.moves) do
                assert(
                    links.page_id(source) and links.page_id(target),
                    'Invalid history relocation map'
                )
            end
        end
        seen[entry.revision] = true
    end
    return entries
end

function History:write_manifest(id, entries)
    local encoded = json.encode(entries)
    assert(
        #encoded <= MAX_MANIFEST,
        'Page history is too large; back it up before continuing'
    )
    self.fs:write(manifest_path(id), encoded)
end

--------------------------------------------------------------------------------
-- Snapshot Recording & Inheritance
--------------------------------------------------------------------------------
function History:remember(page)
    local entries = self:list(page.id)
    local blob = '.leaf/history/blobs/' .. page.revision .. '.md'
    if self.fs:read(blob) ~= page.content then
        self.fs:write(blob, page.content)
    end
    for index, entry in ipairs(entries) do
        if entry.revision == page.revision then
            table.remove(entries, index)
            break
        end
    end
    table.insert(entries, 1, {
        revision = page.revision,
        source = page.id,
        saved_at = os.time(),
        bytes = #page.content
    })
    self:write_manifest(page.id, entries)
end

-- Count the bytes of `old` that are missing from `new`, ignoring their common
-- start and end.
local function count_removed_bytes(old, new)
    local limit = math.min(#old, #new)
    local first = 0
    while first < limit and old:byte(first + 1) == new:byte(first + 1) do
        first = first + 1
    end
    local last = 0
    while last < limit - first
        and old:byte(#old - last) == new:byte(#new - last) do
        last = last + 1
    end
    return #old - first - last
end

--- Record `page` before an autosave replaces it with `new_content`, unless a
--- recent version already covers this small edit.
function History:remember_autosave(page, new_content)
    local newest = self:list(page.id)[1]
    local age = newest and os.time() - newest.saved_at
    local is_recent = age and age >= 0 and age < MERGE_SECONDS
    if is_recent and count_removed_bytes(page.content, new_content)
        < KEEP_REMOVED_BYTES then
        return
    end
    self:remember(page)
end

function History:inheritance(source, destination, mapping)
    local entries, seen = self:list(source), {}
    for _, entry in ipairs(entries) do
        seen[entry.revision] = true
    end
    for _, entry in ipairs(self:list(destination)) do
        if not seen[entry.revision] then
            entries[#entries + 1] = entry
            seen[entry.revision] = true
        end
    end
    if mapping then
        for _, entry in ipairs(entries) do
            local moves = {}
            for old, target in pairs(entry.moves or {}) do
                moves[old] = mapping[target] or target
            end
            for old, target in pairs(mapping) do
                moves[old] = target
            end
            entry.moves = moves
        end
    end
    return entries
end

function History:inherit(source, destination)
    local entries = self:inheritance(source, destination)
    if #entries > 0 then
        self:write_manifest(destination, entries)
    end
end

--------------------------------------------------------------------------------
-- Version Retrieval
--------------------------------------------------------------------------------
function History:version(id, revision)
    assert(valid_revision(revision), 'Invalid history revision')
    for _, entry in ipairs(self:list(id)) do
        if entry.revision == revision then
            local text = assert(
                self.fs:read('.leaf/history/blobs/' .. revision .. '.md'),
                'History snapshot is missing')
            assert(
                hash.sha256(text) == revision
                    and links.valid_utf8(text)
                    and not text:find('%z'),
                'History snapshot is damaged; preserve it for recovery')
            return {
                content = text,
                revision = revision,
                source = entry.source,
                saved_at = entry.saved_at,
                moves = entry.moves
            }
        end
    end
    return nil
end

--------------------------------------------------------------------------------
-- Cleanup
--------------------------------------------------------------------------------
--- Return the entries to keep: every version from the last `keep_days` days and
--- the newest version of each earlier day.
function History:thin(entries, keep_days)
    local cutoff, newest = os.time() - keep_days * 86400, {}
    for _, entry in ipairs(entries) do
        local day = os.date('%Y-%m-%d', entry.saved_at)
        if not newest[day] or entry.saved_at > newest[day].saved_at then
            newest[day] = entry
        end
    end
    local kept = {}
    for _, entry in ipairs(entries) do
        local day = os.date('%Y-%m-%d', entry.saved_at)
        if entry.saved_at >= cutoff or newest[day] == entry then
            kept[#kept + 1] = entry
        end
    end
    return kept
end

-- Thin every page's version list. Returns the changed lists, the revisions
-- still in use, and the number of versions dropped.
function History:thin_all(keep_days)
    local changed, used, dropped = {}, {}, 0
    if not self.fs:directory_exists('.leaf/history/pages') then
        return changed, used, dropped
    end
    for _, path in ipairs(self.fs:list('.leaf/history/pages', 0, 'all')) do
        if path:match('%.json$') then
            local ok, entries = pcall(self.read_manifest, self, path)
            if not ok then
                error('Cannot read page history ' .. path .. ': ' .. entries
                    .. '. Nothing was deleted.', 0)
            end
            local kept = self:thin(entries, keep_days)
            if #kept < #entries then
                changed[#changed + 1] = { path = path, entries = kept }
                dropped = dropped + #entries - #kept
            end
            for _, entry in ipairs(kept) do
                used[entry.revision] = true
            end
        end
    end
    return changed, used, dropped
end

--- Plan a cleanup without changing anything. A snapshot is listed in `blobs`
--- only when no page, present, renamed, or deleted, still refers to it.
function History:plan_cleanup(keep_days)
    assert(type(keep_days) == 'number' and keep_days >= 1
        and keep_days <= 3650 and keep_days % 1 == 0,
        'Days to keep must be a whole number from 1 to 3650')
    local changed, used, dropped = self:thin_all(keep_days)
    local plan = {
        changed = changed, blobs = {}, versions = dropped, bytes = 0,
    }
    local names = {}
    for _, manifest in ipairs(changed) do
        names[#names + 1] = manifest.path .. json.encode(manifest.entries)
    end
    if self.fs:directory_exists('.leaf/history/blobs') then
        for _, path in ipairs(self.fs:list('.leaf/history/blobs', 0, 'all')) do
            local revision = path:match('/(%x+)%.md$')
            if valid_revision(revision) and not used[revision] then
                plan.blobs[#plan.blobs + 1] = path
                plan.bytes = plan.bytes + #assert(self.fs:read(path))
                names[#names + 1] = path
            end
        end
    end
    plan.revision = hash.sha256(table.concat(names, '\n'))
    return plan
end

--- Carry out a plan. Version lists are written before snapshots are removed, so
--- an interruption leaves only unused files for the next cleanup.
function History:apply_cleanup(plan)
    for _, manifest in ipairs(plan.changed) do
        self.fs:write(manifest.path, json.encode(manifest.entries))
    end
    for _, path in ipairs(plan.blobs) do
        self.fs:remove(path)
    end
end

return History
