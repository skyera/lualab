--------------------------------------------------------------------------------
-- db.lua
-- SQLite persistence through LuaJIT FFI; all values use prepared statements.
--------------------------------------------------------------------------------

local ffi = require('ffi')
local fold = require('fold')
local SM2 = require('ffi_dict').SM2
local json = require('json')

--------------------------------------------------------------------------------
-- FFI Declarations & Constants
--------------------------------------------------------------------------------

ffi.cdef[[
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
int sqlite3_open(const char *, sqlite3 **);
const char *sqlite3_libversion(void);
int sqlite3_reset(sqlite3_stmt *);
int sqlite3_bind_int(sqlite3_stmt *, int, int);
int sqlite3_bind_int64(sqlite3_stmt *, int, int64_t);
int sqlite3_column_int(sqlite3_stmt *, int);
int64_t sqlite3_column_int64(sqlite3_stmt *, int);
int64_t sqlite3_last_insert_rowid(sqlite3 *);
int sqlite3_open_v2(const char *, sqlite3 **, int, const char *);
int sqlite3_close(sqlite3 *);
const char *sqlite3_errmsg(sqlite3 *);
int sqlite3_busy_timeout(sqlite3 *, int);
int sqlite3_prepare_v2(
    sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
int sqlite3_step(sqlite3_stmt *);
int sqlite3_finalize(sqlite3_stmt *);
int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int, void (*)(void *));
int sqlite3_bind_double(sqlite3_stmt *, int, double);
int sqlite3_bind_null(sqlite3_stmt *, int);
int sqlite3_column_count(sqlite3_stmt *);
int sqlite3_column_type(sqlite3_stmt *, int);
const char *sqlite3_column_name(sqlite3_stmt *, int);
const unsigned char *sqlite3_column_text(sqlite3_stmt *, int);
double sqlite3_column_double(sqlite3_stmt *, int);
int sqlite3_column_bytes(sqlite3_stmt *, int);
int sqlite3_exec(sqlite3 *, const char *, void *, void *, char **);
void sqlite3_free(void *);
]]

local sqlite
local transient = ffi.cast('void (*)(void *)', -1)

local SQLITE_INTEGER = 1
local SQLITE_FLOAT   = 2
local SQLITE_TEXT    = 3
local SQLITE_ROW     = 100
local SQLITE_DONE    = 101

local DB = {}
DB.__index = DB

-- Tables with the user's own data, keyed by lowercase word.
DB.STUDY_TABLES = { 'study_meanings', 'study_examples', 'word_organization' }

--------------------------------------------------------------------------------
-- Library Initialization & Connection Management
--------------------------------------------------------------------------------

function DB.set_library(library)
    assert(not sqlite or sqlite == library, 'SQLite library is already in use')
    sqlite = library
end

local function load_library()
    if sqlite then
        return
    end
    local loaded, library = pcall(ffi.load, 'sqlite3')
    if not loaded then
        library = ffi.load(ffi.os == 'Linux' and 'libsqlite3.so.0' or 'sqlite3')
    end
    sqlite = library
end

function DB.open(path, schema, readonly)
    load_library()
    local ptr = ffi.new('sqlite3 *[1]')
    local status = readonly and sqlite.sqlite3_open_v2(path, ptr, 1, nil)
        or sqlite.sqlite3_open(path, ptr)
    if status ~= 0 then
        local message = ptr[0] ~= nil
            and ffi.string(sqlite.sqlite3_errmsg(ptr[0]))
            or 'SQLite open failed'
        if ptr[0] ~= nil then
            sqlite.sqlite3_close(ptr[0])
        end
        error(message)
    end
    local self = setmetatable(
        { handle = ffi.gc(ptr[0], sqlite.sqlite3_close) }, DB
    )
    sqlite.sqlite3_busy_timeout(self.handle, 5000)
    if schema then
        local err_msg = ffi.new('char *[1]')
        local rc = sqlite.sqlite3_exec(self.handle, schema, nil, nil, err_msg)
        if rc ~= 0 then
            local err = err_msg[0] ~= nil and ffi.string(err_msg[0])
                or 'Schema execution failed'
            if err_msg[0] ~= nil then
                sqlite.sqlite3_free(err_msg[0])
            end
            self:close()
            error(err)
        end
    end
    return self
end

function DB:close()
    if self.handle then
        sqlite.sqlite3_close(ffi.gc(self.handle, nil))
        self.handle = nil
    end
end

--------------------------------------------------------------------------------
-- Prepared Statement Query Execution
--------------------------------------------------------------------------------

function DB:query(sql, params)
    assert(self.handle, 'Database is closed')
    local ptr = ffi.new('sqlite3_stmt *[1]')
    if sqlite.sqlite3_prepare_v2(self.handle, sql, #sql, ptr, nil) ~= 0 then
        error(ffi.string(sqlite.sqlite3_errmsg(self.handle)))
    end
    local stmt = ptr[0]
    local ok, result = pcall(function()
        for index, value in ipairs(params or {}) do
            local rc
            if type(value) == 'number' then
                rc = sqlite.sqlite3_bind_double(stmt, index, value)
            elseif value == false then
                rc = sqlite.sqlite3_bind_null(stmt, index)
            else
                local text = tostring(value)
                rc = sqlite.sqlite3_bind_text(
                    stmt, index, text, #text, transient
                )
            end
            assert(rc == 0, 'SQLite parameter binding failed')
        end
        local rows = {}
        while true do
            local rc = sqlite.sqlite3_step(stmt)
            if rc == SQLITE_DONE then
                break
            end
            if rc ~= SQLITE_ROW then
                error(ffi.string(sqlite.sqlite3_errmsg(self.handle)))
            end
            local row = {}
            for index = 0, sqlite.sqlite3_column_count(stmt) - 1 do
                local kind = sqlite.sqlite3_column_type(stmt, index)
                local name = ffi.string(sqlite.sqlite3_column_name(stmt, index))
                if kind == SQLITE_INTEGER or kind == SQLITE_FLOAT then
                    row[name] = sqlite.sqlite3_column_double(stmt, index)
                elseif kind == SQLITE_TEXT then
                    local text = sqlite.sqlite3_column_text(stmt, index)
                    row[name] = ffi.string(
                        text, sqlite.sqlite3_column_bytes(stmt, index)
                    )
                end
            end
            rows[#rows + 1] = row
        end
        return rows
    end)
    sqlite.sqlite3_finalize(stmt)
    if not ok then
        error(result)
    end
    return result
end

--------------------------------------------------------------------------------
-- Word & Proverb CRUD Operations
--------------------------------------------------------------------------------

function DB:get(word, source)
    return self:query(
        'SELECT * FROM words WHERE word=? AND source=?', { word, source }
    )[1]
end

function DB:get_proverb(date)
    local row = self:query('SELECT * FROM proverbs WHERE date=?', { date })[1]
    if not row then
        return nil
    end
    return {
        id = row.id,
        date = row.date,
        text = row.text,
        chinese = row.chinese,
        explanation = row.explanation,
        audio_url = row.audio_url,
        created_at = row.created_at,
    }
end

function DB:random_proverb()
    local row = self:query(
        'SELECT * FROM proverbs ORDER BY RANDOM() LIMIT 1'
    )[1]
    if not row then
        return nil
    end
    return {
        id = row.id,
        date = row.date,
        text = row.text,
        chinese = row.chinese,
        explanation = row.explanation,
        audio_url = row.audio_url,
        created_at = row.created_at,
    }
end

local function proverb_key(proverb)
    local function normalize(text)
        return (text or ''):gsub('%s+', ' '):gsub('^ ', ''):gsub(' $', '')
    end
    local text, chinese = normalize(proverb.text), normalize(proverb.chinese)
    return #text .. ':' .. text .. chinese
end

function DB:proverbs(query)
    local sql = 'SELECT * FROM proverbs'
    local params = {}
    if query and query ~= '' then
        local escaped = query:gsub('\\', '\\\\'):gsub('%%', '\\%%')
            :gsub('_', '\\_')
        sql = sql
            .. " WHERE (text LIKE ? ESCAPE '\\' OR chinese LIKE ? ESCAPE '\\')"
        params[1] = '%' .. escaped .. '%'
        params[2] = '%' .. escaped .. '%'
    end
    sql = sql .. ' ORDER BY date DESC, id DESC'
    local rows = self:query(sql, params)
    local list, seen = {}, {}
    for _, row in ipairs(rows) do
        local key = proverb_key(row)
        if not seen[key] then
            seen[key] = true
            list[#list + 1] = {
                id = row.id,
                date = row.date,
                text = row.text,
                chinese = row.chinese,
                explanation = row.explanation,
                audio_url = row.audio_url,
                created_at = row.created_at,
            }
        end
    end
    return list
end

function DB:find_proverb(proverb)
    local key = proverb_key(proverb)
    for _, saved in ipairs(self:proverbs()) do
        if proverb_key(saved) == key then
            return saved
        end
    end
end

--- Delete proverb `id` and the older duplicates its card stands for.
function DB:delete_proverb(id)
    local proverb = self:query(
        'SELECT text,chinese FROM proverbs WHERE id=?', { id }
    )[1]
    if not proverb then
        return nil, 'Proverb not found.'
    end
    local key = proverb_key(proverb)
    self:query('BEGIN IMMEDIATE;')
    local ok, err = pcall(function()
        for _, row in ipairs(self:query('SELECT * FROM proverbs')) do
            if proverb_key(row) == key then
                self:query('DELETE FROM proverbs WHERE id=?', { row.id })
            end
        end
        self:query('COMMIT;')
    end)
    if not ok then
        self:query('ROLLBACK;')
        error(err)
    end
    return { deleted = true }
end

function DB:save_proverb(p, stamp)
    stamp = stamp or os.time()
    self:query([[INSERT INTO proverbs(date, text, chinese, explanation, audio_url, created_at)
        VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(date) DO UPDATE SET
        text=excluded.text, chinese=excluded.chinese,
        explanation=excluded.explanation, audio_url=excluded.audio_url]],
        {
            p.date,
            p.text,
            p.chinese,
            p.explanation or '',
            p.audio_url or false,
            stamp
        })
    return self:get_proverb(p.date)
end

function DB:save(word, source, entry, stamp)
    stamp = stamp or os.time()
    -- Youdao dictionary terms forbid caching provider responses.
    if source == 'youdao' then
        entry = nil
    end
    self:query([[INSERT INTO words(word,source,entry,first_seen,last_seen,fetched_at,due_at)
        VALUES(?,?,?,?,?,?,?) ON CONFLICT(word,source) DO UPDATE SET
        lookup_count=lookup_count+1,last_seen=excluded.last_seen,
        entry=COALESCE(excluded.entry,words.entry),
        fetched_at=COALESCE(excluded.fetched_at,words.fetched_at)]],
        {
            word,
            source,
            entry and json.encode(entry) or false,
            stamp,
            stamp,
            entry and stamp or false,
            stamp
        })
    return self:get(word, source)
end

--- Return the saved spelling that differs from `word` only in letter case,
--- or `word` itself. SQLite folds ASCII letters only, so "École" and "école"
--- would otherwise be saved as two words.
function DB:saved_spelling(word)
    if not word:find('[\128-\255]') or self:query(
        'SELECT id FROM words WHERE word=?', { word }
    )[1] then
        return word
    end
    local folded = fold.lower(word)
    for _, row in ipairs(self:query('SELECT DISTINCT word FROM words')) do
        if fold.lower(row.word) == folded then
            return row.word
        end
    end
    return word
end

local LIST_COLUMNS = 'w.id,w.word,w.source,w.lookup_count,w.first_seen,'
    .. 'w.last_seen,w.note,w.review_count,w.streak,w.due_at'
local WORDS_WITH_INTERVAL = ',s.interval_days FROM words w '
    .. "LEFT JOIN word_schedules s ON s.word_id=w.id WHERE w.word LIKE ? "
    .. "ESCAPE '\\'"

-- The interval in days that `streak` earned before words used SM-2.
local function legacy_interval(streak)
    return streak > 0 and math.min(30, 2 ^ math.min(streak - 1, 5)) or 0
end

local function fill_intervals(rows)
    for _, row in ipairs(rows) do
        row.interval_days = row.interval_days or legacy_interval(row.streak)
    end
    return rows
end

--- Return the rows whose spelling contains `query`, without their entries.
function DB:word_list(query)
    local escaped = (query or ''):gsub('\\', '\\\\'):gsub('%%', '\\%%')
        :gsub('_', '\\_')
    return fill_intervals(self:query(
        'SELECT ' .. LIST_COLUMNS .. WORDS_WITH_INTERVAL,
        { '%' .. escaped .. '%' }
    ))
end

function DB:words(query, due, stamp)
    local escaped = (query or ''):gsub('\\', '\\\\'):gsub('%%', '\\%%')
        :gsub('_', '\\_')
    local sql = 'SELECT w.*' .. WORDS_WITH_INTERVAL
    local params = { '%' .. escaped .. '%' }
    if due then
        sql = sql .. ' AND w.due_at<=?'
        params[2] = stamp or os.time()
    end
    local rows = fill_intervals(
        self:query(sql .. ' ORDER BY w.last_seen DESC,w.id DESC', params)
    )
    for _, row in ipairs(rows) do
        if row.entry then
            row.entry = json.decode(row.entry)
        end
    end
    return rows
end

function DB:suggest(prefix, limit)
    limit = limit or 6
    if not prefix or #prefix == 0 then
        return {}
    end
    local escaped = (prefix or ''):gsub('\\', '\\\\'):gsub('%%', '\\%%')
        :gsub('_', '\\_')
    local sql =
        "SELECT DISTINCT word, note FROM words WHERE lower(word) LIKE ? ESCAPE '\\' "
        .. "ORDER BY lookup_count DESC, last_seen DESC LIMIT ?"
    local rows = self:query(sql, { escaped:lower() .. '%', limit })
    local suggestions = {}
    for _, row in ipairs(rows) do
        suggestions[#suggestions + 1] = { word = row.word, snippet = row.note }
    end
    return suggestions
end

--------------------------------------------------------------------------------
-- Spaced Repetition Review & Lifecycle Operations
--------------------------------------------------------------------------------

local function review_state(row)
    return {
        ease = row.ease or SM2.new_state().ease,
        interval_days = row.interval_days or legacy_interval(row.streak),
        due_at = row.due_at,
        reps = row.streak,
        lapses = row.lapses or 0,
    }
end

function DB:save_review(id, state, stamp, grade)
    self:query([[UPDATE words SET streak=?,review_count=review_count+1,
        due_at=? WHERE id=?]], { state.reps, state.due_at, id })
    self:query([[INSERT OR REPLACE INTO word_schedules
        (word_id,ease,interval_days,lapses) VALUES(?,?,?,?)]],
        { id, state.ease, state.interval_days, state.lapses })
    self:query(
        'INSERT INTO review_log(word_id,rated_at,grade) VALUES(?,?,?)',
        { id, stamp, grade }
    )
end

--- Grade word `id` and schedule its next review with SM-2. `grade` is 0
--- (Again) to 3 (Easy); without it, `remembered` means Good or Again.
function DB:review(id, remembered, stamp, grade)
    stamp = stamp or os.time()
    grade = grade or (remembered and SM2.GRADE_GOOD or SM2.GRADE_AGAIN)
    self:query('BEGIN IMMEDIATE;')
    local ok, result, err = pcall(function()
        local row = self:query([[SELECT w.streak,w.due_at,s.ease,
            s.interval_days,s.lapses FROM words w
            LEFT JOIN word_schedules s ON s.word_id=w.id WHERE w.id=?]],
            { id })[1]
        if not row then
            return nil, 'Word not found.'
        end
        local state, failure = SM2.schedule(review_state(row), grade, stamp)
        if not state then
            return nil, failure
        end
        self:save_review(id, state, stamp, grade)
        self:query('COMMIT;')
        return { due_at = state.due_at }
    end)
    if not ok or not result then
        self:query('ROLLBACK;')
    end
    if not ok then
        error(result)
    end
    return result, err
end

function DB:note(id, note)
    if not self:query('SELECT id FROM words WHERE id=?', { id })[1] then
        return nil, 'Word not found.'
    end
    self:query('UPDATE words SET note=? WHERE id=?', { note, id })
    return { saved = true }
end

--- Delete the word of row `id`, with its rows from every dictionary.
function DB:delete(id, preserve_meaning)
    self:query('BEGIN IMMEDIATE;')
    local ok, result = pcall(function()
        local row = self:query('SELECT word FROM words WHERE id=?', { id })[1]
        if not row then
            return nil
        end
        for _, name in ipairs({ 'review_log', 'word_schedules' }) do
            self:query('DELETE FROM ' .. name .. ' WHERE word_id IN '
                .. '(SELECT id FROM words WHERE lower(word)=lower(?))',
                { row.word })
        end
        self:query('DELETE FROM words WHERE lower(word)=lower(?)', { row.word })
        if not preserve_meaning then
            for _, name in ipairs(DB.STUDY_TABLES) do
                self:query(
                    'DELETE FROM ' .. name .. ' WHERE word=lower(?)',
                    { row.word }
                )
            end
        end
        self:query('COMMIT;')
        return { deleted = true, word = row.word }
    end)
    if not ok or not result then
        self:query('ROLLBACK;')
    end
    if not ok then
        error(result)
    end
    return result, not result and 'Word not found.' or nil
end

return DB
