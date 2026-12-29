#!/usr/bin/env luajit
--------------------------------------------------------------------------------
-- test_app.lua
-- Wordbook provider, persistence, API and failure-path regression tests.
--------------------------------------------------------------------------------

local directory = (arg[0]:match('^(.*)/') or '.') .. '/..'
package.path = directory .. '/?.lua;' .. directory .. '/../?.lua;'
    .. package.path

local json = require('json')
local DB = require('db')
local providers = require('providers')
local net = require('net')
local service = require('service')
local content = require('content')
local http = require('http')

--------------------------------------------------------------------------------
-- Test Harness & Fixtures
--------------------------------------------------------------------------------

local count = 0

local function test(name, run)
    local ok, err = pcall(run)
    assert(ok, name .. ': ' .. tostring(err))
    count = count + 1
    print('ok ' .. count .. ' - ' .. name)
end

local function read(path)
    local file = assert(io.open(path, 'rb'))
    local text = file:read('*a')
    file:close()
    return text
end

local schema = read(directory .. '/schema.sql')

local function entry(word)
    return {
        word = word,
        definitions = { 'A test meaning' },
        phonetic = '',
        examples = {},
        source_url = 'https://dict.cn/' .. net.encode(word),
    }
end

--------------------------------------------------------------------------------
-- Query Normalization & Provider HTML Parsing
--------------------------------------------------------------------------------

test('UTF-8 validation and normalized queries', function()
    assert(service.normalize('  HELLO   World ') == 'hello world')
    assert(service.normalize('学习') == '学习')
    for _, word in ipairs({
        '',
        ' ',
        '\0bad',
        'line\nbreak',
        string.rep('a', 101),
        '\255',
        '\192\128',
        '\237\160\128',
        '\244\144\128\128',
    }) do
        assert(not service.normalize(word), 'Accepted invalid query')
    end
    assert(service.normalize(string.rep('词', 100)))
    assert(not service.normalize(string.rep('词', 101)))
end)

test(
    'HTML parsing isolates definitions, pronunciation and bilingual examples',
    function()
    local html = '<div class="phonetic"><bdo>[test]</bdo><bdo>[test]</bdo>'
        .. '<i class="sound" naudio="testaudio.mp3?t=test"></i></div>\n'
        .. '        <ul class="dict-basic-ul"><li>'
        .. '<strong>n. &lt;meaning&gt; &amp; &#x4e2d;&#25991;</strong></li></ul>\n'
        .. '        <div class="section rel"><ol><li><a href="/syn1">synonym1</a></li>'
        .. '<li><a href="/syn2">synonym2</a></li></ol></div>\n'
        .. '        <div class="section sent"><ol><li>Example.<br/>例句。</li></ol></div>\n'
        .. '        <bdo>not a pronunciation</bdo><strong>not a definition</strong>'
    local result = assert(providers.parse_dict(html))
    assert(result.definitions[1] == 'n. <meaning> & 中文')
    assert(result.phonetic == '[test]')
    assert(result.audio_url == 'https://audio.dict.cn/testaudio.mp3?t=test')
    assert(result.examples[1] == 'Example. / 例句。')
    assert(
        result.synonyms
            and result.synonyms[1] == 'synonym1'
            and result.synonyms[2] == 'synonym2'
    )
    assert(not providers.parse_dict('<html>Not found</html>'))
end)

test(
    'dict.cn phrase definitions use plain lists inside the basic block',
    function()
    local result = assert(providers.parse_dict([[<strong>unrelated heading</strong>
        <div class="basic clearfix"><ul ><li><strong>供 ... 使用； 可以自由处理</strong></li></ul></div>
        <div class="section sent"><ol>
            <li>Her property is at her disposition.<br/>她的财产由她自由处理。</li>
        </ol></div>
        <strong>unrelated footer</strong>]]))
    assert(
        #result.definitions == 1 and result.definitions[1] == '供 ... 使用； 可以自由处理'
    )
    assert(
        result.examples[1]
            == 'Her property is at her disposition. / 她的财产由她自由处理。'
    )
    assert(
        not providers.parse_dict(
            '<ul><li><strong>unrelated bold text</strong></li></ul>'
        )
    )
end)

test(
    'dict.cn Chinese queries use English translations and reference pronunciation',
    function()
    local result = assert(providers.parse_dict([[<div class="phonetic"></div><div class="layout cn"><ul>
        <li><a href="/study">to study</a></li><li><a href="/learn">to learn</a></li></ul></div>
        <div class="layout ref"><dt><b>学习</b><bdo>[xué xí]</bdo></dt></div>
        <div class="section sent"><ol><li>I study.<br/>我学习。</li></ol></div>]]))
    assert(
        result.definitions[1] == 'to study'
            and result.definitions[2] == 'to learn'
    )
    assert(
        result.phonetic == '[xué xí]'
            and result.examples[1] == 'I study. / 我学习。'
    )
end)

test(
    'removed Merriam-Webster source is rejected without credentials or network access',
    function()
    local entry_val, err = providers.lookup('merriam-webster', 'hello', {
        env = function()
            error('Must not read removed source credentials')
        end,
        fetch = function()
            error('Must not query removed source')
        end,
    })
    assert(not entry_val and err == 'Unknown dictionary source.')
    assert(
        not providers.source_url('merriam-webster', 'hello')
            and not providers.parse_merriam
    )
    local db = DB.open(':memory:', schema)
    local result, code = service.route(
        db, 'POST', '/api/search', {},
        { word = 'hello', source = 'merriam-webster' }
    )
    assert(code == 400 and result.error and #db:words() == 0)
    db:close()
end)

test('Youdao documented response shape and service errors', function()
    local result = assert(providers.parse_youdao({
        errorCode = '0',
        result = {
            {
                ec = {
                    basic = {
                        explains = { '释义' },
                        phonetic = 'test',
                        syno = { { ws = { 'peaceful', 'calm' } } },
                    },
                    sentenceSample = {
                        { sentence = 'Example.', translation = '例句。' }
                    },
                },
            },
        },
    }))
    assert(result.definitions[1] == '释义' and result.phonetic == 'test')
    assert(result.examples[1] == 'Example. / 例句。')
    assert(
        result.synonyms
            and result.synonyms[1] == 'peaceful'
            and result.synonyms[2] == 'calm'
    )
    assert(not providers.parse_youdao({ errorCode = '401' }))
    assert(not providers.parse_youdao({ errorCode = '0' }))
end)

--------------------------------------------------------------------------------
-- Provider Signatures & API Integrations
--------------------------------------------------------------------------------

test('SHA256, URL/form encoding and Unicode Youdao truncation', function()
    assert(
        net.sha256('abc')
            == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    )
    assert(net.encode('a b&') == 'a%20b%26')
    assert(
        net.form({ q = 'hello world', key = 'a&b' })
            == 'key=a%26b&q=hello%20world'
    )
    assert(
        providers.youdao_input(string.rep('词', 21)) == string.rep('词', 10)
            .. '21' .. string.rep('词', 10)
    )
    assert(providers.youdao_input('hello') == 'hello')
end)

test(
    'Provider credentials, signed payload and malformed upstream errors',
    function()
    local function no_env()
        return nil
    end
    local public = assert(providers.lookup('youdao', 'hello', {
        env = no_env,
        fetch = function(url, body)
            assert(url == providers.source_url('youdao', 'hello') and not body)
            return '<ul class="basic"><li><span class="trans">你好</span></li></ul>'
        end,
    }))
    assert(public.via == 'public-page' and public.definitions[1] == '你好')
    local function env(key)
        return ({ YOUDAO_APP_KEY = 'key', YOUDAO_APP_SECRET = 'secret' })[key]
    end
    local options = {
        env = env,
        fetch = function(url, body)
            assert(url == 'https://openapi.youdao.com/v2/dict')
            local _, params = http.target('/?' .. body)
            assert(params.q == '学习' and params.dicts == 'ce')
            local expected_sign = net.sha256(
                'key' .. providers.youdao_input(params.q) .. params.salt
                    .. params.curtime .. 'secret'
            )
            assert(params.sign == expected_sign)
            return json.encode(
                {
                    errorCode = '0',
                    result = { { basic = { explains = { 'study' } } } }
                }
            )
        end,
    }
    assert(providers.lookup('youdao', '学习', options).definitions[1] == 'study')
    assert(not providers.lookup('youdao', 'word', {
        env = env,
        fetch = function()
            return 'bad JSON'
        end,
    }))
    assert(not providers.lookup('dict.cn', 'word', {
        fetch = function()
            return nil, 'timeout'
        end,
    }))
    assert(not providers.lookup('youdao', 'word', {
        env = env,
        fetch = function()
            return '{"unexpected":true}'
        end,
    }))
end)

--------------------------------------------------------------------------------
-- SQLite Database Operations & Spaced Repetition Scheduling
--------------------------------------------------------------------------------

test(
    'SQLite duplicate lookup, literal filtering, notes and injection safety',
    function()
    local db = DB.open(':memory:', schema)
    local word = "word'); DROP TABLE words;--"
    local first = db:save(word, 'dict.cn', entry(word), 100)
    local second = db:save(word, 'dict.cn', nil, 200)
    assert(
        first.id == second.id
            and second.lookup_count == 2
            and second.entry
            and second.first_seen == 100
    )
    db:save('100%_literal', 'dict.cn', entry('literal'), 300)
    assert(#db:words('%_', false) == 1)
    assert(#db:words('nomatch', false) == 0)
    assert(db:note(first.id, '<script>not executable</script>').saved)
    assert(db:get(word, 'dict.cn').note == '<script>not executable</script>')
    assert(not db:note(999, 'missing'))
    db:close()
end)

test('Review grades set SM-2 intervals and due boundaries', function()
    local db = DB.open(':memory:', schema)
    local row = db:save('word', 'dict.cn', entry('word'), 100)
    assert(#db:words('', true, 99) == 0 and #db:words('', true, 100) == 1)
    assert(db:review(row.id, true, 100).due_at == 86500)
    assert(db:review(row.id, true, 100).due_at == 100 + 3 * 86400)
    assert(db:review(row.id, true, 100).due_at == 100 + 7.5 * 86400)
    assert(db:words()[1].interval_days == 7.5)
    assert(db:review(row.id, false, 100, 0).due_at == 700)
    assert(db:get('word', 'dict.cn').streak == 0)
    assert(db:review(row.id, true, 100, 1).due_at == 100 + 43200)
    assert(db:review(row.id, true, 100, 3).due_at == 100 + 4 * 86400)
    local grades = {}
    for _, log in ipairs(db:query('SELECT grade FROM review_log')) do
        grades[#grades + 1] = log.grade
    end
    assert(table.concat(grades, ',') == '2,2,2,0,1,3')
    assert(not db:review(999, true, 100))
    assert(db:delete(row.id).deleted)
    assert(#db:query('SELECT * FROM word_schedules') == 0)
    db:close()
end)

test('Requests without a JSON object are refused', function()
    local db = DB.open(':memory:', schema)
    for _, path in ipairs({
        '/api/proverb/random', '/api/word/random', '/api/search',
    }) do
        for _, payload in ipairs({ 5, 'text', true }) do
            local result, status = service.route(db, 'POST', path, {}, payload)
            assert(status == 400)
            assert(result.error == 'Expected a JSON object.')
        end
    end
    db:close()
end)

test('Accented capitals reuse the saved spelling of a word', function()
    local db = DB.open(':memory:', schema)
    local asked = {}
    local function provider(_, word)
        asked[#asked + 1] = word
        return entry(word)
    end
    for _, word in ipairs({ 'école', 'École', 'ÉCOLE', 'Éire' }) do
        assert(service.search(db, { word = word, source = 'iciba' }, provider))
    end
    assert(#db:words() == 2 and db:get('école', 'iciba').lookup_count == 3)
    -- A new word keeps its capitals: a dictionary may list only "Éire".
    assert(asked[#asked] == 'Éire')
    db:close()
end)

test('Words reviewed before SM-2 keep their interval', function()
    local db = DB.open(':memory:', schema)
    local row = db:save('word', 'dict.cn', entry('word'), 100)
    db:query('UPDATE words SET streak=4,review_count=9 WHERE id=?', { row.id })
    assert(db:words()[1].interval_days == 8)
    assert(db:word_list()[1].interval_days == 8)
    assert(db:review(row.id, true, 100).due_at == 100 + 20 * 86400)
    db:close()
end)

test(
    'Cache expiry, failure history, stale fallback and no Youdao caching',
    function()
    local db = DB.open(':memory:', schema)
    local calls = 0
    local function provider(_, word)
        calls = calls + 1
        return entry(word)
    end
    local first = assert(
        service.search(
            db, { word = ' HELLO ', source = 'dict.cn' }, provider, 100
        )
    )
    assert(first.word == 'hello' and not first.cached)
    assert(
        service.search(db, { word = 'hello' }, provider, 200).cached
            and calls == 1
    )
    assert(
        not service.search(db, { word = 'hello' }, provider, 86500).cached
            and calls == 2
    )
    local failed = service.search(db, { word = 'hello' }, function()
        return nil, 'timeout'
    end, 200000)
    assert(
        failed.error == 'timeout'
            and failed.stale
            and not failed.saved
            and not failed.id
    )
    assert(
        db:get('hello', 'dict.cn').lookup_count == 3
            and db:get('hello', 'dict.cn').last_seen == 86500
    )
    local crashing = service.search(db, { word = 'new' }, function()
        error('private internals')
    end, 200001)
    assert(
        not crashing.id and not crashing.saved and not db:get('new', 'dict.cn')
        and not crashing.error:find('private', 1, true))
    for _ = 1, 2 do
        assert(
            service.search(
                db, { word = 'hello', source = 'youdao' }, provider, 200
            ).entry
        )
    end
    assert(calls == 4 and not db:get('hello', 'youdao').entry)
    assert(not service.search(db, { word = 'hello', source = 'bad' }, provider))
    db:close()
end)

test('Database restart preserves words, notes and review state', function()
    local path = os.tmpname()
    local db = DB.open(path, schema)
    local row = db:save('persistent', 'dict.cn', entry('persistent'), 100)
    db:note(row.id, 'My meaning')
    db:review(row.id, true, 100)
    db:close()
    db = DB.open(path, schema)
    local saved = db:get('persistent', 'dict.cn')
    assert(
        saved.note == 'My meaning'
            and saved.review_count == 1
            and saved.due_at == 86500
    )
    db:close()
    os.remove(path)
end)

--------------------------------------------------------------------------------
-- Content, Proverbs & HTTP Routing Tests
--------------------------------------------------------------------------------

test('Daily content is deterministic, rolls over at UTC midnight', function()
    local first, same, next_day = content.daily(86400), content.daily(86401),
        content.daily(172800)
    assert(
        first.word.word == same.word.word
            and first.proverb.text == same.proverb.text
    )
    assert(
        first.word.word ~= next_day.word.word
            and first.proverb.text ~= next_day.proverb.text
    )
    assert(first.date == '1970-01-02')
end)

test('Proverb database persistence and online fetching', function()
    local db = DB.open(':memory:', schema)
    assert(not db:get_proverb('2026-10-10'))
    local saved = db:save_proverb({
        date = '2026-10-10',
        text = 'Never give up.',
        chinese = '永不放弃。',
        explanation = 'Keep going.',
        audio_url = 'https://example.com/audio.mp3',
    }, 1000)
    assert(saved.text == 'Never give up.' and saved.chinese == '永不放弃。')
    assert(saved.audio_url == 'https://example.com/audio.mp3')
    local fetched = db:get_proverb('2026-10-10')
    assert(fetched and fetched.text == 'Never give up.')

    -- Online parser parses valid dsapi JSON response
    local sample_json = json.encode({
        content = 'A journey of a thousand miles begins with a single step.',
        note = '千里之行，始于足下。',
        translation = '老子',
        tts = 'https://example.com/step.mp3',
    })
    local online = content.fetch_online(function(url)
        assert(url:find('2026-10-10', 1, true))
        return sample_json, 200
    end, '2026-10-10')
    assert(
        online
            and online.text
                == 'A journey of a thousand miles begins with a single step.'
    )
    assert(
        online.chinese == '千里之行，始于足下。'
            and online.audio_url == 'https://example.com/step.mp3'
    )
    assert(online.explanation == '老子')

    -- Verify DB:proverbs and search filtering
    local list = db:proverbs()
    assert(#list == 1 and list[1].text == 'Never give up.')
    assert(#db:proverbs('give') == 1)
    assert(#db:proverbs('放弃') == 1)
    assert(#db:proverbs('nomatch') == 0)

    -- Verify service routes for /api/proverbs and /api/proverb/random
    local res, code = service.route(db, 'GET', '/api/proverbs', {})
    assert(code == 200 and #res.proverbs == 1)
    local filtered_res, _ = service.route(
        db, 'GET', '/api/proverbs', { q = 'Never' }
    )
    assert(#filtered_res.proverbs == 1)
    local rand_res, rcode = service.route(
        db, 'POST', '/api/proverb/random', {}, {}
    )
    assert(rcode == 200 and rand_res.proverb and rand_res.proverb.text)

    -- Verify new quote providers: ZenQuotes, DummyJSON, FavQs, and Wikiquote
    local zq = content.fetch_zenquotes(function()
        return '[{"q":"Live and learn.","a":"Anon"}]', 200
    end)
    assert(
        zq and zq.text == 'Live and learn.' and zq.explanation:find('ZenQuotes')
    )

    local dj = content.fetch_dummyjson(function()
        return '{"quote":"Stay hungry, stay foolish.","author":"Jobs"}', 200
    end)
    assert(
        dj
            and dj.text == 'Stay hungry, stay foolish.'
            and dj.explanation:find('Jobs')
    )

    local fq = content.fetch_favqs(function()
        return '{"quote":{"body":"Be yourself.","author":"Wilde"}}', 200
    end)
    assert(fq and fq.text == 'Be yourself.' and fq.explanation:find('Wilde'))

    local wq = content.fetch_wikiquote(function()
        return '{"parse":{"text":{"*":"<li>Practice makes perfect.</li>"}}}',
            200
    end)
    assert(
        wq
            and wq.text == 'Practice makes perfect.'
            and wq.explanation:find('Wikiquote')
    )

    local fort = content.fetch_fortune(function()
        return "Real programmers don't write specs.\n\t-- Anonymous\n"
    end)
    assert(
        fort
            and fort.text == "Real programmers don't write specs."
            and fort.explanation:find('Anonymous')
        and fort.explanation:find('Fortune'))

    -- Verify DB:random_proverb
    local rand_db_p = db:random_proverb()
    assert(rand_db_p and rand_db_p.text == 'Never give up.')

    -- Verify fetch_random_iciba uses a randomized historical date
    local called_date_url = nil
    local rand_iciba = content.fetch_random_iciba(function(url)
        called_date_url = url
        return sample_json, 200
    end)
    assert(
        called_date_url and called_date_url:find('date=%d%d%d%d%-%d%d%-%d%d')
    )
    assert(
        rand_iciba
            and rand_iciba.text
                == 'A journey of a thousand miles begins with a single step.'
    )

    -- Verify service route for /api/word/random
    local rand_word, wcode = service.route(
        db, 'GET', '/api/word/random', {}, {}
    )
    assert(
        wcode == 200
            and rand_word.word
            and rand_word.word.word
            and rand_word.word.meaning
    )

    db:close()
end)

test(
    'HTTP parser rejects ambiguous headers and decodes query parameters',
    function()
    local post_headers =
        'POST /api/search HTTP/1.1\r\nHost: localhost:8765\r\nContent-Length: 2\r\n\r\n'
    assert(http.parse_headers(post_headers).length == 2)
    for _, raw in ipairs({
        'GET / HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n',
        'POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n',
        'POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n',
        'POST / HTTP/1.1\r\nContent-Length: 9000\r\n\r\n',
        'GET https://evil.test/ HTTP/1.1\r\n\r\n',
    }) do
        assert(not http.parse_headers(raw))
    end
    local path, params = http.target(
        '/api/words?q=%E5%AD%A6%E4%B9%A0+word&due=1'
    )
    assert(path == '/api/words' and params.q == '学习 word' and params.due == '1')
end)

test(
    'API validates notes, review grades, query types and missing rows',
    function()
    local db = DB.open(':memory:', schema)
    local function status(method, path, payload)
        local _, code = service.route(db, method, path, {}, payload)
        return code
    end
    assert(
        status('POST', '/api/search', { word = {}, source = 'dict.cn' }) == 400
    )
    assert(status('POST', '/api/search', { word = 'a', source = {} }) == 400)
    assert(status('POST', '/api/review', { id = 1, remembered = 'yes' }) == 400)
    assert(status('POST', '/api/review', { id = -1, remembered = true }) == 400)
    assert(status('POST', '/api/review', { id = 1, remembered = true }) == 404)
    assert(
        status('POST', '/api/note', { id = 1, note = string.rep('a', 4001) })
            == 400
    )
    assert(status('GET', '/api/unknown') == 404)
    db:close()
end)

test(
    'all dictionaries keeps independent successes, errors, caches and lookup counts',
    function()
    local db = DB.open(':memory:', schema)
    local calls = 0
    local failing = false
    local function provider(source, word)
        calls = calls + 1
        if failing and source == 'youdao' then
            error('private provider failure')
        end
        return entry(word)
    end
    local all = assert(
        service.search(db, { word = ' HELLO ', source = 'all' }, provider, 100)
    )
    assert(all.word == 'hello' and all.source == 'all' and #all.results == 4)
    assert(all.results[2].source == 'local' and all.results[2].error)
    assert(all.results[3].source == 'dict.cn' and all.results[3].entry)
    assert(all.results[4].source == 'youdao' and all.results[4].entry)
    assert(all.results[1].source == 'iciba' and all.results[1].entry)
    assert(calls == 3 and #db:words() == 3)
    assert(not db:get('hello', 'youdao').entry)
    assert(db:get('hello', 'iciba').entry)
    local again = assert(
        service.search(db, { word = 'hello', source = 'all' }, provider, 200)
    )
    assert(again.results[3].cached and again.results[1].cached and calls == 4)
    for _, result in ipairs(again.results) do
        if result.entry then
            assert(result.saved and result.lookup_count == 2)
        else
            assert(not result.saved and not result.id)
        end
    end
    failing = true
    local failed = assert(
        service.search(db, { word = 'hello', source = 'all' }, provider, 300)
    )
    assert(
        not failed.results[4].saved
            and not failed.results[4].id
            and failed.results[4].error
    )
    assert(not failed.results[4].error:find('private', 1, true))
    assert(db:get('hello', 'youdao').lookup_count == 2)
    assert(not service.search(db, { word = '', source = 'all' }, function()
        error('must not fetch')
    end))
    db:close()
end)

test(
    'delete removes a word from every source and handles missing IDs',
    function()
    local db = DB.open(':memory:', schema)
    local first = db:save('hello', 'dict.cn', entry('hello'), 100)
    db:save('hello', 'youdao', nil, 100)
    local second = db:save('other', 'youdao', nil, 100)
    db:note(first.id, 'To delete')
    db:review(first.id, true, 100)
    assert(db:delete(first.id).deleted)
    assert(
        not db:get('hello', 'dict.cn')
            and not db:get('hello', 'youdao')
            and db:get('other', 'youdao').id == second.id
    )
    assert(not db:delete(first.id))
    local _, invalid = service.route(db, 'POST', '/api/delete', {}, { id = -1 })
    assert(invalid == 400)
    local _, unknown = service.route(
        db, 'POST', '/api/delete', {},
        { id = second.id, collection = 'unknown' }
    )
    assert(unknown == 400)
    local result, code = service.route(
        db, 'POST', '/api/delete', {}, { id = second.id, collection = 'web' }
    )
    assert(code == 200 and result.deleted and #db:words() == 0)
    db:close()
end)

test(
    'Youdao public parsing handles class tokens, nested formatting and ignores scripts',
    function()
    local html = [[
<script>const fake='<ul class="basic"><span class="trans">fake</span></ul>';</script>
        <!-- <ul class="basic"><span class="trans">comment</span></ul> -->
        <span class="phonetic">/ hello /</span><span class="phonetic">/ hullo /</span>
        <ul data-test="value" class='extra basic'><li><span class='trans extra'>你好 &amp; 问候</span></li>
        <li><span class="trans">你好 &amp; 问候</span></li></ul>
        <span class="translation">Unrelated</span><span class="trans">Outside basic section</span>
        <div class="sen-eng">Say <b>hello</b>.</div><div class="sen-ch">说你好。</div>]]
    local result = assert(providers.parse_youdao_public(html))
    assert(#result.definitions == 1 and result.definitions[1] == '你好 & 问候')
    assert(
        result.phonetic == '/ hello / · / hullo /'
            and result.examples[1] == 'Say hello. / 说你好。'
    )
    assert(result.via == 'public-page')
    assert(
        not providers.parse_youdao_public('<html>Verification required</html>')
    )
    assert(not providers.parse_youdao_public('<ul class="basic"></ul>'))
end)

test('Youdao public parsing supports Chinese queries and phrases', function()
    local chinese_html = [[
<ul class="basic"><li><div class="trans-ce"><a>study</a></div>
        <div class="trans-ce"><a>learn</a></div></li></ul>]]
    local chinese = assert(providers.parse_youdao_public(chinese_html))
    assert(
        chinese.definitions[1] == 'study' and chinese.definitions[2] == 'learn'
    )
    local phrase = assert(providers.parse_youdao_public(
        '<ul class="basic"><li><span class="trans">可供使用</span></li></ul>'
    ))
    assert(phrase.definitions[1] == '可供使用')
end)

test(
    'Youdao falls back after API transport, authentication and parse failures',
    function()
    for _, kind in ipairs({ 'transport', 'authentication', 'json', 'empty' }) do
        local calls = 0
        local result = assert(providers.lookup('youdao', 'hello', {
            env = function()
                return 'configured-key'
            end,
            fetch = function(url, body)
                calls = calls + 1
                if url == 'https://openapi.youdao.com/v2/dict' then
                    assert(body)
                    if kind == 'transport' then
                        return nil, 'timeout'
                    end
                    if kind == 'authentication' then
                        return '{"errorCode":"108"}'
                    end
                    if kind == 'json' then
                        return 'not JSON'
                    end
                    return '{"errorCode":"0","result":[]}'
                end
                assert(
                    url == providers.source_url('youdao', 'hello') and not body
                )
                return '<ul class="basic"><li><span class="trans">你好</span></li></ul>'
            end,
        }))
        assert(
            calls == 2
                and result.via == 'public-page'
                and result.definitions[1] == '你好'
        )
    end
    local missing, message = providers.lookup('youdao', 'hello', {
        env = function()
            return nil
        end,
        fetch = function()
            return nil, 'HTTP 403'
        end,
    })
    assert(not missing and message == 'HTTP 403')
end)

test(
    'missing, empty, whitespace-only and malformed definitions never create history',
    function()
    local db = DB.open(':memory:', schema)
    for _, value in ipairs({
        false,
        {},
        { definitions = {} },
        { definitions = { '', '   ' } },
        { definitions = { false, 42 } },
    }) do
        local result = assert(
            service.search(
                db, { word = 'missing', source = 'dict.cn' }, function()
            if value == false then
                return nil, 'Not found'
            end
            return value
        end))
        assert(
            not result.saved
                and not result.id
                and result.error
                and #db:words() == 0
        )
    end
    local all = assert(
        service.search(db, { word = 'missing', source = 'all' }, function()
        return nil, 'Not found'
    end))
    for _, result in ipairs(all.results) do
        assert(not result.saved and not result.id)
    end
    assert(#db:words() == 0)
    db:close()
end)

test(
    'failed refresh preserves every existing history field and does not change reviews',
    function()
    local db = DB.open(':memory:', schema)
    local row = db:save('saved', 'dict.cn', entry('saved'), 100)
    db:note(row.id, 'Keep this note')
    db:review(row.id, true, 100)
    local before = db:get('saved', 'dict.cn')
    local failed = assert(
        service.search(db, { word = 'saved', source = 'dict.cn' }, function()
        return nil, 'Not found'
    end, 100000))
    assert(not failed.saved and not failed.id and failed.stale)
    local after = db:get('saved', 'dict.cn')
    for key, value in pairs(before) do
        assert(after[key] == value, 'Changed existing field: ' .. key)
    end
    db:close()
end)

test(
    'prefix suggestions return matching words and handle empty queries',
    function()
    local db = DB.open(':memory:', schema)
    db:save('apple', 'dict.cn', entry('apple'), 100)
    db:save('application', 'dict.cn', entry('application'), 200)
    db:save('banana', 'dict.cn', entry('banana'), 150)
    local empty = assert(service.route(db, 'GET', '/api/suggest', { q = '' }))
    assert(#empty.suggestions == 0)
    local app = assert(service.route(db, 'GET', '/api/suggest', { q = 'app' }))
    assert(#app.suggestions == 2)
    local ban = assert(service.route(db, 'GET', '/api/suggest', { q = 'ban' }))
    assert(#ban.suggestions == 1 and ban.suggestions[1].word == 'banana')
    local nomatch = assert(
        service.route(db, 'GET', '/api/suggest', { q = 'xyz' })
    )
    assert(#nomatch.suggestions == 0)
    db:close()
end)

test(
    'Iciba public SSR parsing isolates definitions, phonetics, synonyms and examples',
    function()
    local sample_ssr = [[
<!DOCTYPE html><html><body>
<script id="__NEXT_DATA__">
{
  "props": {
    "pageProps": {
      "initialReduxState": {
        "word": {
          "wordInfo": {
            "baesInfo": {
              "word_name": "resilient",
              "symbols": [
                {
                  "ph_en": "rɪˈzɪliənt",
                  "ph_am": "rɪˈzɪljənt",
                  "ph_am_mp3": "http://res.iciba.com/sample_am.mp3",
                  "parts": [
                    {
                      "part": "adj.",
                      "means": ["能复原的", "有弹性的"]
                    }
                  ]
                }
              ]
            },
            "synonym": [
              {
                "part_name": "",
                "means": [
                  {
                    "cis": ["elastic", "flexible"]
                  }
                ]
              }
            ],
            "new_sentence": [
              {
                "sentences": [
                  {
                    "en": "The material is very resilient.",
                    "cn": "这种材料非常有弹性。",
                    "ttsUrl": "http://tts.iciba.com/sample.mp3"
                  }
                ]
              }
            ]
          }
        }
      }
    }
  }
}
</script></body></html>]]
    local parsed = assert(providers.parse_iciba(sample_ssr))
    assert(
        #parsed.definitions == 1 and parsed.definitions[1] == 'adj. 能复原的; 有弹性的'
    )
    assert(
        parsed.phonetic:find('rɪˈzɪliənt', 1, true)
            and parsed.phonetic:find('UK', 1, true)
    )
    assert(parsed.synonyms and #parsed.synonyms == 2)
    assert(parsed.synonyms[1] == 'elastic' and parsed.synonyms[2] == 'flexible')
    assert(
        #parsed.examples == 1
            and parsed.examples[1].text:find(
                'The material is very resilient.', 1, true
            )
    )
    assert(parsed.examples[1].audio_url == 'https://tts.iciba.com/sample.mp3')

    -- Missing or invalid words
    local empty_ssr = '<script id="__NEXT_DATA__">'
        .. '{"props":{"pageProps":{"initialReduxState":{"word":{"wordInfo":{"baesInfo":{"symbols":[]}}}}}}}'
        .. '</script>'
    local no_def, err = providers.parse_iciba(empty_ssr)
    assert(not no_def and err:find('No definition', 1, true))
    assert(not providers.parse_iciba('<html>No next data</html>'))

    -- Lookup with mock fetch
    local res = assert(providers.lookup('iciba', 'resilient', {
        fetch = function(url)
            assert(url:find('https://www.iciba.com/word?w=resilient', 1, true))
            return sample_ssr, 200
        end,
    }))
    assert(res.word == 'resilient' and res.source == 'iciba')
    assert(res.source_url == 'https://www.iciba.com/word?w=resilient')
    assert(res.audio_url == 'https://res.iciba.com/sample_am.mp3')
end)

test(
    'SQLite notes preserve embedded NULs, empty text and Unicode after reopening',
    function()
    local path = os.tmpname()
    local db = DB.open(path, schema)
    local row = db:save('note-test', 'dict.cn', entry('note-test'), 100)
    local note = 'before\0after · 学习'
    local saved, status = service.route(
        db, 'POST', '/api/note', {}, { id = row.id, note = note }
    )
    assert(status == 200 and saved.saved)
    assert(db:get('note-test', 'dict.cn').note == note)
    assert(db:words()[1].note == note)
    assert(db:suggest('note')[1].snippet == note)
    db:close()
    db = DB.open(path, schema)
    assert(db:get('note-test', 'dict.cn').note == note)
    assert(
        db:note(row.id, '').saved and db:get('note-test', 'dict.cn').note == ''
    )
    db:close()
    os.remove(path)
end)

test(
    'All quote sources use the Fortune command runner independently of HTTPS',
    function()
    local requests, commands = 0, 0
    local function offline(url)
        assert(
            url:find('https://', 1, true) == 1,
            'Command passed to HTTPS fetcher'
        )
        requests = requests + 1
        return nil, 'offline'
    end
    local function fortune(command)
        assert(
            command
                == 'fortune -s wisdom literature fortunes computers 2>/dev/null'
        )
        commands = commands + 1
        return 'Practice every day.\n    -- A teacher\n'
    end
    local quote = assert(content.fetch_quote(offline, 'all', fortune))
    assert(
        quote.text == 'Practice every day.'
            and quote.explanation:find('A teacher', 1, true)
    )
    assert(commands == 1)
    local explicit = assert(content.fetch_quote(offline, 'fortune', fortune))
    assert(explicit.text == quote.text and commands == 2)
    assert(not content.fetch_quote(offline, 'all', function()
        return nil
    end))
    assert(requests >= 5)
end)

print('Passed ' .. count .. ' tests.')
