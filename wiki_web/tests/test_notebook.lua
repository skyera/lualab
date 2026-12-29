#!/usr/bin/env luajit
--------------------------------------------------------------------------------
-- test_notebook.lua
-- Temporary-notebook verification of files, links, conflicts and maintenance
-- recovery.
--------------------------------------------------------------------------------

local root = (arg[0]:gsub('\\', '/'):match('^(.*)/') or '.') .. '/../..'
package.path = root .. '/wiki_web/?.lua;' .. root .. '/dictionary_web/?.lua;'
    .. root .. '/?.lua;' .. package.path

local Notebook = require('notebook')
local links = require('links')
local json = require('json')
local backup = require('backup')
local Fs = require('fs')
local ffi = require('ffi')
local lines = require('lines')

if ffi.os ~= 'Windows' then
    ffi.cdef[[int symlink(const char *, const char *);]]
end

local managed = arg[1] and arg[1]:gsub('\\', '/')
assert(
    ffi.os ~= 'Windows' or managed,
    'On Windows run node --test wiki_web/tests/test_http.js'
)

-- Backups are restored beside the notebook, so give each run its own folder;
-- fixed restore names would otherwise collide with an earlier run.
local own_directory
if not managed then
    own_directory = os.tmpname()
    os.remove(own_directory)
    assert(os.execute("mkdir -m 700 -- '" .. own_directory .. "'") == 0)
    managed = own_directory
end

local serial = 0
local count = 0

local function fixture(run)
    serial = serial + 1
    local directory = managed .. '/notebook-' .. serial
    local cache = managed .. '/cache-' .. serial
    local notebook = Notebook.open(directory, cache)
    local ok, err = pcall(run, notebook, directory, cache)
    notebook:close()
    assert(ok, err)
end

local function test(name, run)
    local ok, err = pcall(run)
    assert(ok, name .. ': ' .. tostring(err))
    count = count + 1
    print('ok ' .. count .. ' - ' .. name)
end

local START_TIME = 1800000000

-- Run with a clock that only moves through `advance(seconds)`.
local function with_clock(run)
    local real_time, now = os.time, START_TIME
    -- luacheck: push ignore 122
    -- The history window reads os.time, so the test must replace it.
    os.time = function(value)
        return value and real_time(value) or now
    end
    local ok, err = pcall(fixture, function(n, directory, cache)
        run(n, function(seconds)
            now = now + seconds
        end, directory, cache)
    end)
    os.time = real_time
    -- luacheck: pop
    assert(ok, err)
end

test(
    'notebook backup round trips binary images, history, trash and Unicode without changing the source',
    function()
    fixture(function(n, _, cache)
        local first = assert(n:save('Notes/学习', '# Before', ''))
        local image = n:image(first.id, '\137PNG\r\n\26\n\0\255bytes')
        local second = assert(
            n:save(first.id, '# After\n' .. image.markdown, first.revision)
        )
        local deleted = assert(n:save('Trash me', '# Gone', ''))
        n:image(deleted.id, 'GIF89a\0data')
        assert(n:trash(deleted.id, deleted.revision))
        local encoded = backup.export(n)
        local bundle = json.decode(encoded)
        local files, bytes = backup.validate(bundle)
        assert(#files > 4 and bytes > 0)
        local name = 'restored 学习-' .. serial
        local result = backup.restore(n, bundle, name)
        assert(
            result.files == #files
                and n:page(first.id).revision == second.revision
        )
        local restored = Notebook.open(result.path, cache .. '-restored')
        local ok, err = pcall(function()
            assert(restored:page(first.id).content == second.content)
            assert(
                restored:attachment(first.id, image.file)
                    == '\137PNG\r\n\26\n\0\255bytes'
            )
            assert(
                #restored:versions(first.id).versions
                    == #n:versions(first.id).versions
            )
            assert(#restored:trash_list() == 1)
            assert(backup.export(restored) == encoded)
            assert(
                not pcall(backup.restore, n, bundle, name),
                'Existing folders must never be overwritten'
            )
        end)
        restored:close()
        assert(ok, err)
    end)
end)

test(
    'backup rejects corruption, traversal, aliases and file-directory collisions before creating a destination',
    function()
    fixture(function(n)
        n:save('Home', 'Keep me', '')
        local encoded = backup.export(n)
        for _, path in ipairs(
            {
                '../outside',
                '/absolute',
                'C:/outside',
                'Home/../bad',
                'NUL.md',
                '.leaf/lock'
            }
        ) do
            local bundle = json.decode(encoded)
            bundle.files[1].path = path
            assert(not pcall(backup.restore, n, bundle, 'invalid-' .. serial))
        end
        local bundle = json.decode(encoded)
        bundle.files[1].data = 'corrupt'
        assert(not pcall(backup.validate, bundle))
        bundle = json.decode(encoded)
        bundle.files[2] = bundle.files[1]
        assert(not pcall(backup.validate, bundle))
        bundle = json.decode(encoded)
        local copy = json.decode(json.encode(bundle.files[1]))
        copy.path = bundle.files[1].path .. '/nested'
        bundle.files[2] = copy
        assert(not pcall(backup.validate, bundle))
        assert(n:page('Home').content == 'Keep me')
    end)
end)

test(
    'failed restore retains an incomplete marker, closes handles and cannot open as a notebook',
    function()
    fixture(function(n, _, cache)
        n:save('Home', 'Keep me', '')
        local bundle = json.decode(backup.export(n))
        local original_open = Fs.open
        local destination
        Fs.open = function(path)
            local fs = original_open(path)
            if path:match('/failed%-restore%-') then
                destination = path
                local original_write = fs.write
                fs.write = function(self, name, data)
                    if name == 'Home.md' then
                        error('Injected write permission failure: Home.md')
                    end
                    return original_write(self, name, data)
                end
            end
            return fs
        end
        local ok, err = pcall(
            backup.restore, n, bundle, 'failed-restore-' .. serial
        )
        Fs.open = original_open
        assert(not ok and tostring(err):find('Home.md', 1, true))
        local partial = Fs.open(destination)
        assert(partial:read('.leaf/restore-incomplete.json'))
        local unlock = partial:lock()
        unlock()
        partial:close()
        local opened, failure = pcall(
            Notebook.open, destination, cache .. '-failed'
        )
        assert(
            not opened
                and tostring(failure):find(
                    'Incomplete notebook restore', 1, true
                )
        )
        assert(n:page('Home').content == 'Keep me')
    end)
end)

test(
    'empty backups restore and visible source changes abort backup with the file path',
    function()
    fixture(function(n)
        local empty = json.decode(backup.export(n))
        assert(#empty.files == 0)
        assert(backup.restore(n, empty, 'empty-restore-' .. serial).files == 0)
        n:save('Home', 'Original', '')
        local original_read, reads = n.fs.read, 0
        n.fs.read = function(self, path, maximum)
            if path == 'Home.md' then
                reads = reads + 1
                if reads > 1 then return 'Changed externally' end
            end
            return original_read(self, path, maximum)
        end
        local ok, err = pcall(backup.export, n)
        n.fs.read = original_read
        assert(
            not ok
                and tostring(err):find(
                    'File changed during backup: Home.md', 1, true
                )
        )
        assert(n:page('Home').content == 'Original')
    end)
end)

test(
    'restore read-back mismatch is fatal and preserves the incomplete marker',
    function()
    fixture(function(n)
        n:save('Home', 'Original', '')
        local bundle = json.decode(backup.export(n))
        local original_open, destination = Fs.open
        Fs.open = function(path)
            local fs = original_open(path)
            if path:match('/mismatch%-restore%-') then
                destination = path
                local original_read = fs.read
                fs.read = function(self, name, maximum)
                    if name == 'Home.md' then return 'Wrong contents' end
                    return original_read(self, name, maximum)
                end
            end
            return fs
        end
        local ok, err = pcall(
            backup.restore, n, bundle, 'mismatch-restore-' .. serial
        )
        Fs.open = original_open
        assert(
            not ok
                and tostring(err):find('verification failed: Home.md', 1, true)
        )
        local partial = Fs.open(destination)
        assert(partial:read('.leaf/restore-incomplete.json'))
        partial:close()
    end)
end)

test(
    'image caption metadata survives rename and history restore with owning-page references',
    function()
    with_clock(function(n, advance)
        local page = n:save('Notes/学习', '# Image', '')
        local image = n:image(page.id, '\137PNG\r\n\26\nbytes')
        local small =
            '{width=small caption="学习 \\u005b\\u005bOther\\u005d\\u005d"}'
        local first = n:save(page.id, image.markdown .. small, page.revision)
        advance(300)
        page = n:save(
            page.id,
            image.markdown .. '{width=medium caption="New caption"}',
            first.revision
        )
        page = n:rename(page.id, 'Archive/Plan', page.revision)
        assert(page.content:find('Plan.attachments/' .. image.file, 1, true))
        assert(
            page.content:find('{width=medium caption="New caption"}', 1, true)
        )
        page = n:restore_version(page.id, first.revision, page.revision)
        assert(
            page.content:find(
                'Plan.attachments/' .. image.file .. ')' .. small, 1, true
            )
        )
        assert(#n:backlinks('Other') == 0)
        assert(n:attachment(page.id, image.file) == '\137PNG\r\n\26\nbytes')
    end)
end)

test(
    'folder moves preserve nested links, images and restorable historical peer links',
    function()
    fixture(function(n)
        local first = n:save(
            'Projects/Wiki/Design',
            '# Before\n[[./Tasks#next|Tasks]] [[../Other]] [[./Missing]]',
            ''
        )
        local image = n:image(first.id, '\137PNG\r\n\26\nbytes')
        local page = n:save(
            first.id, first.content .. '\n' .. image.markdown, first.revision
        )
        n:save('Projects/Wiki/Tasks', '# Next [[./Design]]', '')
        n:save('Projects/Wiki/Nested/学习', '[[../Tasks]]', '')
        local root = n:save('Projects/Wiki', '[[./Wiki/Design]]', '')
        local root_image = n:image(root.id, 'GIF89abytes')
        n:save(
            root.id, root.content .. '\n' .. root_image.markdown, root.revision
        )
        n:save('Projects/Other', 'Outside', '')
        local outside = n:save(
            'Home',
            '[[Projects/Wiki/Design#before|Design]] `[[Projects/Wiki/Tasks]]`',
            ''
        )
        local untouched = n:save('Projects/Wikipedia', 'Untouched', '')
        local plan = n:folder_plan('Projects/Wiki', 'Archive/知识')
        assert(plan.pages == 4 and plan.images == 2 and plan.linked_pages == 1)
        local result = assert(
            n:move_folder('Projects/Wiki', 'Archive/知识', plan.revision)
        )
        assert(result.moved == 4 and not n:page(page.id))
        local moved = n:page('Archive/知识/Design')
        assert(moved.content:find('[[Archive:知识:Tasks#next|Tasks]]', 1, true))
        assert(moved.content:find('[[Projects:Other]]', 1, true))
        assert(moved.content:find('[[Archive:知识:Missing]]', 1, true))
        assert(
            n:page('Archive/知识').content
                :find('知识.attachments/' .. root_image.file, 1, true)
        )
        assert(
            n:page('Home').content
                :find('[[Archive:知识:Design#before|Design]]', 1, true)
        )
        assert(
            n:page('Home').content:find('`[[Projects/Wiki/Tasks]]`', 1, true)
        )
        assert(
            n:page(untouched.id).revision == untouched.revision
                and n:page('Home').revision ~= outside.revision
        )
        local home = n:page('Home')
        assert(
            n:restore_version(home.id, outside.revision, home.revision).content
            :find('[[Archive:知识:Design#before|Design]]', 1, true))
        assert(n:attachment(moved.id, image.file) == '\137PNG\r\n\26\nbytes')
        local restored = assert(
            n:restore_version(moved.id, first.revision, moved.revision)
        )
        assert(
            restored.content:find('[[Archive:知识:Tasks#next|Tasks]]', 1, true)
        )
        local again = n:folder_plan('Archive/知识', 'Final/知识')
        assert(n:move_folder('Archive/知识', 'Final/知识', again.revision))
        local current = n:page('Final/知识/Design')
        -- Restore the image-bearing snapshot, whose peer map must follow both
        -- moves.
        local old = assert(
            n:restore_version(current.id, page.revision, current.revision)
        )
        assert(old.content:find('[[Final:知识:Tasks#next|Tasks]]', 1, true))
        assert(old.content:find('Design.attachments/' .. image.file, 1, true))
    end)
end)

test(
    'folder move previews reject stale state, overlaps and page or attachment collisions',
    function()
    fixture(function(n)
        n:save('Old/One', 'Original', '')
        local plan = n:folder_plan('Old', 'New')
        n:save('Other', 'External addition', '')
        local result, _, status = n:move_folder('Old', 'New', plan.revision)
        assert(
            not result
                and status == 409
                and n:page('Old/One').content == 'Original'
        )
        assert(not pcall(n.folder_plan, n, 'Old', 'Old/Child'))
        assert(not pcall(n.folder_plan, n, 'Old/Child', 'Old'))
        assert(not pcall(n.folder_plan, n, 'Missing', 'New'))
        n.fs:write('New/One.attachments/keep.png', '\137PNG\r\n\26\nbytes')
        assert(not pcall(n.folder_plan, n, 'Old', 'New'))
        n:save('Occupied/Two', 'Keep', '')
        assert(not pcall(n.folder_plan, n, 'Old', 'Occupied'))
        assert(
            n:page('Occupied/Two').content == 'Keep'
                and n:page('Old/One').content == 'Original'
        )
    end)
end)

test(
    'failed folder attachment moves roll back every page, attachment and destination manifest',
    function()
    fixture(function(n)
        local a = n:save('Old/A', '[[./B]]', '')
        local b = n:save('Old/B', '[[./A]]', '')
        local image = n:image(a.id, '\137PNG\r\n\26\nbytes')
        n:image(b.id, 'GIF89abytes')
        local outside = n:save('Home', '[[Old/A]]', '')
        local plan = n:folder_plan('Old', 'New')
        local original_move = n.fs.move
        n.fs.move = function(self, source, destination)
            if source == 'Old/B.attachments' then
                error('Injected attachment move failure')
            end
            return original_move(self, source, destination)
        end
        local ok, err = pcall(n.move_folder, n, 'Old', 'New', plan.revision)
        n.fs.move = original_move
        assert(
            not ok
                and tostring(err):find(
                    'Injected attachment move failure', 1, true
                )
        )
        assert(
            n:page(a.id).content == a.content
                and n:page(b.id).content == b.content
        )
        assert(
            n:page(outside.id).content == outside.content
                and not n:page('New/A')
                and not n:page('New/B')
        )
        assert(n:attachment(a.id, image.file) == '\137PNG\r\n\26\nbytes')
        assert(not n.fs:read(n.history:manifest_path('New/A')))
        assert(not n.fs:read('.leaf/transaction.json'))
    end)
end)

test(
    'interrupted folder moves recover on restart and refuse external modifications',
    function()
    fixture(function(n, directory, cache)
        local a = n:save('Old/A', '[[./B]]', '')
        n:save('Old/B', 'Original B', '')
        local image = n:image(a.id, '\137PNG\r\n\26\nbytes')
        local plan = n:folder_plan('Old', 'New')
        local transaction = { files = plan.files, moves = plan.moves }
        n.fs:write('.leaf/transaction.json', json.encode(transaction))
        for _, operation in ipairs(plan.files) do
            if operation.after == false then n.fs:remove(operation.id .. '.md')
            else n.fs:write(operation.id .. '.md', operation.after) end
        end
        n.fs:move('Old/A.attachments', 'New/A.attachments')
        n:close()
        local reopened = Notebook.open(directory, cache)
        assert(
            reopened:page('Old/A').content == a.content
                and not reopened:page('New/A')
        )
        assert(reopened:attachment(a.id, image.file) == '\137PNG\r\n\26\nbytes')
        assert(not reopened.fs:read('.leaf/transaction.json'))
        reopened.fs:write('.leaf/transaction.json', json.encode(transaction))
        reopened.fs:write('New/A.md', 'Externally changed')
        local ok, err = pcall(reopened.recover, reopened)
        assert(not ok and tostring(err):find('edited externally', 1, true))
        assert(reopened:page('New/A').content == 'Externally changed')
        reopened:close()
    end)
end)

test(
    'attachment listing excludes unsafe files and code-only references',
    function()
    fixture(function(n, directory)
        local page = assert(n:save('Notes/学习', '# Images', ''))
        local image = n:image(page.id, '\137PNG\r\n\26\nbytes')
        n.fs:write(page.id .. '.attachments/manual.jpg', '\255\216\255')
        n.fs:write(page.id .. '.attachments/ignored.svg', '<svg/>')
        local content = image.markdown
            .. '\n![missing](学习.attachments/missing.webp)\n'
            .. '`![code](学习.attachments/code.gif)`'
        assert(n:save(page.id, content, page.revision))
        local rows = n:attachments().attachments
        assert(#rows == 3)
        local found = {}
        for _, row in ipairs(rows) do found[row.file] = row end
        assert(found[image.file].referenced and found[image.file].bytes == 13)
        assert(
            not found['manual.jpg'].referenced
                and found['manual.jpg'].bytes == 3
        )
        assert(found['missing.webp'].missing)
        if ffi.os ~= 'Windows' then
            local target = directory .. '/' .. page.id
                .. '.attachments/unsafe.png'
            assert(ffi.C.symlink('/etc/passwd', target) == 0)
            rows = n:attachments().attachments
            assert(#rows == 3, 'Symlink attachments must not be listed')
            local backed_up, failure = pcall(backup.export, n)
            assert(
                not backed_up and tostring(failure):find('unsafe.png', 1, true)
            )
        end
    end)
end)

test(
    'nested Unicode pages, revision conflicts, external edits and rebuildable search',
    function()
    fixture(function(n)
        local page = assert(
            n:save('Projects/学习', '# Study\nSee [[Home]]. 100%_done', '')
        )
        assert(n:page(page.id).content == page.content)
        assert(n:backlinks('Home')[1].id == page.id)
        assert(#n:state('100%_').pages == 1 and #n:state('missing').pages == 0)
        n.fs:write(page.id .. '.md', '# External edit')
        local result, _, status = n:save(page.id, 'Stale text', page.revision)
        assert(
            not result
                and status == 409
                and n:page(page.id).content == '# External edit'
        )
        assert(
            #n:state('External', true).pages == 1 and #n:backlinks('Home') == 0
        )
        n.db:query('DELETE FROM pages')
        n.db:query('DELETE FROM links')
        assert(#n:state().pages == 1)
        for _, id in ipairs(
            {
                '../escape', '/absolute', 'A//B', '.hidden', 'A/.leaf', 'A\\B',
                'A#x', ' bad', 'bad ', '\255'
            }
        ) do
            assert(not pcall(n.save, n, id, 'text', ''))
        end
        assert(not pcall(n.save, n, 'Bad', '\255', ''))
        assert(
            not pcall(n.save, n, 'Large', string.rep('x', 1024 * 1024 + 1), '')
        )
    end)
end)

test(
    'wiki addresses and code boundaries agree with rename rewriting', function()
    local text = '[[./Tasks|Tasks]] [[../Other]] [[Home#section]]\n'
        .. '`[[Hidden]]` ``[[Hidden2]]``\n````lua\n[[Hidden3]]\n```\n[[Hidden4]]\n````\n'
        .. '    [[Hidden5]]\n[[Visible]]'
    local found = links.targets('Projects/Wiki/Design', text)
    assert(
        found['Projects/Wiki/Tasks']
            and found['Projects/Other']
            and found.Home
            and found.Visible
    )
    for index = 1, 5 do
        assert(not found[index == 1 and 'Hidden' or 'Hidden' .. index])
    end
    assert(not links.resolve('Root', '../Outside'))
    local renamed = links.rename(
        text, 'Projects/Wiki/Design', 'Projects/Wiki/Tasks', 'New/Tasks'
    )
    assert(renamed:find('[[New:Tasks|Tasks]]', 1, true))
    assert(renamed:find('`[[Hidden]]`', 1, true))
end)

test('notebook lock and symlink confinement protect external files', function()
    fixture(function(n, directory, cache)
        assert(not pcall(Notebook.open, directory, cache))
        assert(
            not pcall(
                Notebook.open, directory .. '/Other',
                directory .. '/Other/cache'
            )
        )
        -- junction confinement is exercised by the Node integration test
        if ffi.os == 'Windows' then return end
        local outside = os.tmpname()
        local file = assert(io.open(outside, 'w'))
        file:write('outside')
        file:close()
        assert(ffi.C.symlink(outside, directory .. '/Escape.md') == 0)
        assert(not pcall(n.page, n, 'Escape'))
        assert(not pcall(n.save, n, 'Escape', 'overwrite', ''))
        file = assert(io.open(outside))
        assert(file:read('*a') == 'outside')
        file:close()
        os.remove(outside)
        assert(ffi.C.symlink('/tmp', directory .. '/Linked') == 0)
        assert(not pcall(n.save, n, 'Linked/escape', 'overwrite', ''))
    end)
end)

test(
    'image attachments survive renames, trash and restore with linked pages',
    function()
    fixture(function(n)
        local page = assert(n:save('Projects/Design', '[[./Tasks]]\n', ''))
        n:save('Refer', '[[Projects:Design|Design]] `[[Projects:Design]]`', '')
        local png = '\137PNG\r\n\26\nfixture'
        local image = n:image(page.id, png)
        page = assert(
            n:save(page.id, page.content .. image.markdown, page.revision)
        )
        local again = n:image(page.id, png)
        assert(again.file == image.file)
        assert(n:attachment(page.id, image.file) == png)
        local renamed = assert(n:rename(page.id, 'New/Plan', page.revision))
        assert(renamed.content:find('[[Projects:Tasks]]', 1, true))
        assert(renamed.content:find('Plan.attachments/' .. image.file, 1, true))
        assert(
            n:attachment(renamed.id, image.file) == png and not n:page(page.id)
        )
        assert(
            n:page('Refer').content
                == '[[New:Plan|Design]] `[[Projects:Design]]`'
        )
        assert(n:trash(renamed.id, renamed.revision).deleted)
        assert(
            not n:page(renamed.id) and not n:attachment(renamed.id, image.file)
        )
        local entries = n:trash_list()
        assert(#entries == 1 and entries[1].attachments)
        local restored = assert(n:restore(entries[1].token))
        assert(
            restored.content == renamed.content
                and n:attachment(restored.id, image.file) == png
        )
        assert(#n:trash_list() == 0)
        assert(not pcall(n.image, n, restored.id, '<svg>unsafe</svg>'))
        assert(not pcall(n.attachment, n, restored.id, '../escape.png'))
        assert(
            not pcall(
                n.image, n, restored.id, string.rep('x', 5 * 1024 * 1024 + 1)
            )
        )
    end)
end)

test(
    'failed multi-file rename rolls back and interrupted transactions recover on startup',
    function()
    fixture(function(n, directory, cache)
        local page = assert(n:save('Old', 'Original', ''))
        n:save('Ref', '[[Old]]', '')
        local original, failed = n.fs.write, false
        n.fs.write = function(fs, path, text)
            if path == 'Ref.md' and not failed then
                failed = true
                error('Injected disk failure')
            end
            return original(fs, path, text)
        end
        assert(not pcall(n.rename, n, 'Old', 'New', page.revision))
        n.fs.write = original
        assert(
            n:page('Old').content == 'Original'
                and not n:page('New')
                and n:page('Ref').content == '[[Old]]'
        )
        n.fs:write('.leaf/transaction.json', json.encode({ files = {
            { id = 'Old', before = 'Original', after = 'Interrupted' },
        } }))
        n.fs:write('Old.md', 'Interrupted')
        n:close()
        local reopened = Notebook.open(directory, cache)
        assert(reopened:page('Old').content == 'Original')
        reopened:close()
    end)
end)

test(
    'trash collision never overwrites a newly created page and restore failures roll back',
    function()
    fixture(function(n)
        local old = assert(n:save('Page', 'Original', ''))
        n:trash('Page', old.revision)
        n:save('Page', 'New page', '')
        local token = n:trash_list()[1].token
        local result, _, status = n:restore(token)
        assert(
            not result
                and status == 409
                and n:page('Page').content == 'New page'
        )
        n.fs:remove('Page.md')
        local original, failed = n.fs.write, false
        n.fs.write = function(fs, path, text)
            if path == 'Page.md' and not failed then
                failed = true
                error('Injected write failure')
            end
            return original(fs, path, text)
        end
        assert(not pcall(n.restore, n, token))
        n.fs.write = original
        assert(not n:page('Page') and #n:trash_list() == 1)
        assert(n:restore(token).content == 'Original')
    end)
end)

test('known SHA-256 vectors and Windows aliases are rejected', function()
    local hash = require('hash')
    assert(
        hash.sha256('')
            == 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
    )
    assert(
        hash.sha256('abc')
            == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    )
    if ffi.os ~= 'Windows' then return end
    fixture(function(n, directory, cache)
        for _, id in ipairs(
            {
                'CON', 'nul', 'Aux.txt', 'COM1', 'LPT9', 'bad.', 'bad*', 'bad?',
                'bad<', 'A:stream'
            }
        ) do
            assert(not pcall(n.save, n, id, 'text', ''))
        end
        n:save('Page', 'original', '')
        assert(not pcall(n.save, n, 'page', 'overwrite', ''))
        assert(n:page('Page').content == 'original')
        n:close()
        assert(
            not pcall(
                Notebook.open, directory:upper(),
                (directory .. '/CACHE'):upper()
            )
        )
        local reopened = Notebook.open(directory, cache)
        assert(reopened:page('Page').content == 'original')
        reopened:close()
    end)
end)
test(
    'history snapshots survive restore, restart, cache loss, rename and trash',
    function()
    fixture(function(n, directory, cache)
        local first = n:save('Projects/学习', 'First [[./Tasks]]', '')
        assert(#n:versions(first.id).versions == 0)
        local second = n:save(first.id, 'Second', first.revision)
        assert(#n:versions(first.id).versions == 1)
        assert(n:version(first.id, first.revision).content == first.content)
        n:save(first.id, second.content, second.revision)
        assert(#n:versions(first.id).versions == 1, 'No-op save added history')
        local result, _, status = n:restore_version(
            first.id, first.revision, 'stale'
        )
        assert(
            not result
                and status == 409
                and n:page(first.id).content == 'Second'
        )
        local restored = n:restore_version(
            first.id, first.revision, second.revision
        )
        assert(
            restored.content == first.content
                and n:version(first.id, second.revision).content == 'Second'
        )
        n.db:query('DELETE FROM pages')
        assert(#n:versions(first.id).versions == 2)
        local renamed = n:rename(first.id, 'New/Plan', restored.revision)
        assert(n:version(renamed.id, second.revision).content == 'Second')
        n:trash(renamed.id, renamed.revision)
        renamed = n:restore(n:trash_list()[1].token)
        n:close()
        local reopened = Notebook.open(directory, cache)
        assert(#reopened:versions(renamed.id).versions >= 2)
        local old = reopened:restore_version(
            renamed.id, first.revision, renamed.revision
        )
        assert(old.content == 'First [[Projects:Tasks]]')
        reopened:close()
    end)
end)

test(
    'history failures never overwrite live text and damaged snapshots are rejected',
    function()
    with_clock(function(n, advance)
        local page = n:save('Page', 'Protected text', '')
        local original = n.fs.write
        n.fs.write = function(fs, path, text)
            if path:find('.leaf/history/', 1, true) then
                error('Injected history disk failure')
            end
            return original(fs, path, text)
        end
        assert(not pcall(n.save, n, page.id, 'New text', page.revision))
        assert(n:page(page.id).content == page.content)
        n.fs.write = original
        page = n:save(page.id, 'New text', page.revision)
        local old = n:versions(page.id).versions[1].revision
        for _, token in ipairs({ '../escape', string.rep('0', 64), 'wrong' }) do
            local ok, result = pcall(n.version, n, page.id, token)
            assert(not ok or not result)
        end
        n.fs:write('.leaf/history/blobs/' .. old .. '.md', 'damaged')
        assert(not pcall(n.restore_version, n, page.id, old, page.revision))
        assert(n:page(page.id).content == 'New text')
        n.fs.write = function(fs, path, text)
            if path == 'Page.md' then
                error('Injected live page disk failure')
            end
            return original(fs, path, text)
        end
        advance(300)
        assert(not pcall(n.save, n, page.id, 'Failed text', page.revision))
        n.fs.write = original
        assert(n:page(page.id).content == 'New text')
        assert(n:version(page.id, page.revision).content == 'New text')
    end)
end)

test(
    'restoring pre-rename history keeps page image references usable',
    function()
    with_clock(function(n, advance)
        local page = n:save('Old/Design', 'Original', '')
        local image = n:image(page.id, '\137PNG\r\n\26\nfixture')
        page = n:save(page.id, image.markdown, page.revision)
        local archived = page.revision
        advance(300)
        page = n:save(page.id, 'Changed', page.revision)
        page = n:rename(page.id, 'New/Plan', page.revision)
        page = n:restore_version(page.id, archived, page.revision)
        assert(page.content:find('Plan.attachments/', 1, true))
        assert(n:attachment(page.id, image.file) == '\137PNG\r\n\26\nfixture')
    end)
end)
test(
    'hashtags ignore code and follow saves, search, rename and external edits',
    function()
    local parsed =
        require('tags').parse('# Heading\n#Work #学习 #work #team-one\n`#hidden`\n```\n#code\n```\nhttps://site/#fragment')
    assert(
        #parsed == 3
            and parsed[1] == 'team-one'
            and parsed[2] == 'work'
            and parsed[3] == '学习'
    )
    fixture(function(n)
        local page = n:save('Projects/Note', '#Work #学习', '')
        assert(#n:state().pages[1].tags == 2)
        assert(#n:state('Note').pages[1].tags == 2)
        page = n:rename(page.id, 'Other/Note', page.revision)
        assert(#page.tags == 2)
        n.fs:write(page.id .. '.md', '#Changed')
        assert(n:state(nil, true).pages[1].tags[1] == 'changed')
    end)
end)
test(
    'path normalization is absolute and does not create missing folders',
    function()
    local fs = require('fs')
    local base = fs.resolve(managed)
    local path = base .. '/unused-parent/../normalization-only/file.db'
    assert(fs.resolve(path) == base .. '/normalization-only/file.db')
    assert(io.open(base .. '/normalization-only/file.db', 'rb') == nil)
    if ffi.os == 'Windows' then
        assert(
            fs.resolve(path:gsub('/', '\\')) == base
                .. '/normalization-only/file.db'
        )
        assert(fs.resolve('c:\\') == 'C:/')
        assert(
            fs.resolve('\\\\server\\share\\folder\\..\\file.db')
                == '//server/share/file.db'
        )
        assert(fs.resolve('\\\\server\\share\\') == '//server/share')
        assert(
            fs.resolve('~\\LeafWiki')
                == fs.resolve(
                    require('windows_args').getenv('USERPROFILE') .. '/LeafWiki'
                )
        )
        assert(
            fs.resolve('%TEMP%\\LeafWiki')
                == fs.resolve(
                    require('windows_args').getenv('TEMP') .. '/LeafWiki'
                )
        )
        assert(
            not pcall(fs.resolve, '%LEAF_WIKI_UNDEFINED_PATH_VARIABLE%/file')
        )
    end
end)
test(
    'tasks exclude code, validate dates and preserve Unicode, CRLF, history and duplicate lines',
    function()
    local tasks = require('tasks')
    local content =
        '# 学习 #work\r\n- [ ] Same due:2028-02-29\r\n- [X] Same due:2027-02-29\r\n'
        .. '```md\r\n- [ ] Hidden\r\n```\r\n    - [ ] Code\r\n\t- [ ] Code\r\n'
        .. '`- [ ] Inline`\r\n~~~\r\n- [ ] Hidden too\r\n~~~\r\n  * [ ] 中文\r\n1. [ ] Ordered'
    local parsed = tasks.parse(content)
    assert(
        #parsed == 4 and parsed[1].due == '2028-02-29' and parsed[2].due == ''
    )
    assert(parsed[2].done and parsed[3].text == '中文' and parsed[4].line == 14)
    assert(#tasks.parse('```\n- [ ] Unclosed fence') == 0)
    assert(#tasks.parse('') == 0)
    fixture(function(n)
        local page = assert(n:save('Projects/学习', content, ''))
        local all = n:tasks().tasks
        assert(
            #all == 4
                and all[1].tags[1] == 'work'
                and all[1].revision == page.revision
        )
        local changed = assert(n:update_task(page.id, 2, true, page.revision))
        assert(changed.content == content:gsub('%[ %]', '[x]', 1))
        assert(#n:versions(page.id).versions >= 1)
        local value, _, status = n:update_task(page.id, 3, false, page.revision)
        assert(
            not value
                and status == 409
                and n:page(page.id).content == changed.content
        )
        value, _, status = n:update_task(page.id, 5, true, changed.revision)
        assert(not value and status == 404)
        assert(
            not pcall(n.update_task, n, page.id, 2.5, true, changed.revision)
        )
        assert(not pcall(n.update_task, n, page.id, 2, 'yes', changed.revision))
        n.fs:write(page.id .. '.md', '- [ ] External')
        assert(n:tasks(true).tasks[1].text == 'External')
        value, _, status = n:update_task('Missing', 1, true, '')
        assert(not value and status == 404 and not n:page('Missing'))
    end)
end)
test(
    'quick capture creates journals and appends notes and tasks with revision checks and history',
    function()
    fixture(function(n)
        local page = assert(
            n:capture('2026-10-13', '想法\nSecond line', 'note', '')
        )
        assert(page.id == 'Journal/2026/10/2026-10-13')
        assert(page.content == '# 2026-10-13 Tuesday\n\n想法\nSecond line\n')
        local task = assert(
            n:capture(
                '2026-10-13',
                'Review backups\nCompare options',
                'task', page.revision
            )
        )
        assert(
            task.content == page.content
                .. '\n- [ ] Review backups\n  Compare options\n'
        )
        assert(
            #n:tasks().tasks == 1
                and n:tasks().tasks[1].text == 'Review backups'
        )
        assert(#n:versions(page.id).versions == 1)
        local value, _, status = n:capture(
            '2026-10-13', 'Stale', 'note', page.revision
        )
        assert(
            not value
                and status == 409
                and n:page(page.id).content == task.content
        )
        value, _, status = n:capture(
            '2026-10-13', 'Duplicate creation', 'note', ''
        )
        assert(not value and status == 409)
        local crlf = assert(
            n:save('Journal/2024/02/2024-02-29', '# Existing\r\n', '')
        )
        local appended = assert(
            n:capture('2024-02-29', 'One\nTwo', 'note', crlf.revision)
        )
        assert(appended.content == '# Existing\r\n\r\nOne\r\nTwo\r\n')
        local empty = assert(n:save('Journal/2026/10/2026-10-16', '', ''))
        local appended_empty = assert(
            n:capture('2026-10-16', 'First entry', 'note', empty.revision)
        )
        assert(appended_empty.content == 'First entry\n')
        for _, date in ipairs(
            {
                '2025-02-29',
                '2026-04-31',
                '../Escape',
                '2026-00-01',
                '2026-10-00'
            }
        ) do
            assert(not pcall(n.capture, n, date, 'Bad date', 'note', ''))
        end
        for _, text in ipairs(
            { '', ' \n\t', '\255', 'NUL\0byte', string.rep('x', 16001) }
        ) do
            assert(not pcall(n.capture, n, '2026-10-14', text, 'note', ''))
        end
        assert(not pcall(n.capture, n, '2026-10-14', 'Text', 'invalid', ''))
        assert(not n:page('Journal/2026/10/2026-10-14'))
    end)
end)
test(
    'capture write and history failures preserve source pages and report the failed operation',
    function()
    fixture(function(n)
        local page = assert(n:capture('2026-10-13', 'Original', 'note', ''))
        local write = n.fs.write
        n.fs.write = function(_, path)
            error('Permission denied writing ' .. path)
        end
        local ok, err = pcall(
            n.capture, n, '2026-10-13', 'New', 'note', page.revision
        )
        assert(not ok and tostring(err):find('Permission denied', 1, true))
        assert(n:page(page.id).content == page.content)
        ok, err = pcall(n.capture, n, '2026-10-14', 'First', 'note', '')
        assert(
            not ok
                and tostring(err):find('Journal/2026/10/2026-10-14.md', 1, true)
        )
        assert(not n:page('Journal/2026/10/2026-10-14'))
        n.fs.write = write
        local large = assert(
            n:save(
                'Journal/2026/10/2026-10-15', string.rep('x', 1024 * 1024), ''
            )
        )
        assert(
            not pcall(
                n.capture, n, '2026-10-15', 'Too large', 'note', large.revision
            )
        )
        assert(n:page(large.id).content == large.content)
    end)
end)
test(
    'rich search filters by tag and path and extracts contextual snippets with term preservation',
    function()
    fixture(function(n)
        assert(
            n:save(
                'Projects/Roadmap',
                '# 2026 Roadmap #work #planning\n\nOverview of goals.\nMany sections later we detail the quarterly budget and capital allocations.\nEnd.',
                ''
            )
        )
        assert(
            n:save(
                'Projects/Ideas',
                '# Ideas #work\n\nSome early notes without cost details.',
                ''
            )
        )
        assert(
            n:save(
                'Personal/Journal',
                '# Diary #personal\n\nDaily thoughts and family budget.',
                ''
            )
        )
        assert(n:save('Personal/Empty', '', ''))

        local res = n:state('tag:work')
        assert(
            #res.pages == 2
                and res.pages[1].id == 'Projects/Ideas'
                and res.pages[2].id == 'Projects/Roadmap'
        )
        local hash_res = n:state('#planning')
        assert(
            #hash_res.pages == 1 and hash_res.pages[1].id == 'Projects/Roadmap'
        )

        local path_res = n:state('path:Personal')
        assert(#path_res.pages == 2)
        local empty_res = n:state('path:Personal/Empty')
        assert(#empty_res.pages == 1 and empty_res.pages[1].snippet == '')

        local combined = n:state('tag:work path:Projects budget')
        assert(
            #combined.pages == 1 and combined.pages[1].id == 'Projects/Roadmap'
        )
        assert(
            combined.pages[1].snippet:find(
                'quarterly budget and capital', 1, true
            )
        )
        assert(#combined.terms == 1 and combined.terms[1] == 'budget')

        local case_res = n:state('TAG:WORK path:projects')
        assert(#case_res.pages == 2)

        local quote_res = n:state('path:Projects "quarterly budget"')
        assert(
            #quote_res.pages == 1
                and quote_res.pages[1].id == 'Projects/Roadmap'
        )

        local title_match = n:state('Roadmap')
        assert(
            #title_match.pages == 1
                and title_match.pages[1].snippet:find('Roadmap', 1, true)
        )
    end)
end)
test(
    'graph returns nodes, edges, tags and degree excluding dangling links',
    function()
    fixture(function(n)
        assert(
            n:save(
                'PageA',
                '# Page A #science\n\nLink to [[PageB]] and [[PageC]] and [[MissingPage]].',
                ''
            )
        )
        assert(n:save('PageB', '# Page B #math\n\nLink back to [[PageA]].', ''))
        assert(n:save('PageC', '# Page C\n\nStandalone note.', ''))

        local graph = n:graph()
        assert(#graph.nodes == 3)
        assert(#graph.edges == 3)

        local nodes_by_id = {}
        for _, node in ipairs(graph.nodes) do
            nodes_by_id[node.id] = node
        end

        assert(nodes_by_id['PageA'].title == 'PageA')
        assert(nodes_by_id['PageA'].degree == 3)
        assert(nodes_by_id['PageA'].tags[1] == 'science')

        assert(nodes_by_id['PageB'].title == 'PageB')
        assert(nodes_by_id['PageB'].degree == 2)
        assert(nodes_by_id['PageB'].tags[1] == 'math')

        assert(nodes_by_id['PageC'].title == 'PageC')
        assert(nodes_by_id['PageC'].degree == 1)
    end)
end)
test(
    'incremental page sync updates tags, links and backlinks without a full rescan',
    function()
    fixture(function(n)
        assert(n:save('Home', '# Home\n', ''))
        local page = assert(n:save('Notes/One', '[[Home]] #alpha', ''))
        assert(#n:backlinks('Home') == 1)
        assert(#n:state('tag:alpha').pages == 1)
        local updated = assert(
            n:save(page.id, '[[Home]] [[Missing]] #beta', page.revision)
        )
        assert(#n:backlinks('Home') == 1)
        assert(#n:state('tag:beta').pages == 1)
        assert(#n:state('tag:alpha').pages == 0)
        assert(n:revision(updated.id).revision == updated.revision)
        local missing, _, status = n:revision('Missing')
        assert(missing == nil and status == 404)
        n.fs:write(updated.id .. '.md', '# Edited externally')
        assert(n:revision(updated.id).revision ~= updated.revision)
        n.fs:remove(updated.id .. '.md')
        n:sync_page(updated.id)
        assert(#n:backlinks('Home') == 0)
        assert(#n:state('tag:beta').pages == 0)
        assert(n:revision(updated.id) == nil)
    end)
end)

--------------------------------------------------------------------------------
-- Markdown Lines
--------------------------------------------------------------------------------
test('the line scanner matches the shared fixture', function()
    local path = root .. '/wiki_web/tests/line_cases.json'
    local file = assert(io.open(path, 'rb'))
    local cases = json.decode(file:read('*a'))
    file:close()
    assert(#cases > 10)
    for _, case in ipairs(cases) do
        local kinds = {}
        for _, kind in lines.each(case.text) do
            kinds[#kinds + 1] = kind
        end
        local actual = table.concat(kinds, ' ')
        assert(actual == case.kinds, case.name .. ': ' .. actual)
    end
end)

test('links and tasks in deeply indented list items are tracked', function()
    fixture(function(n)
        local target = n:save('Old', 'text', '')
        local source = n:save(
            'Source',
            '- a\r\n    - [[Old]] #deep\r\n        - [ ] sub [[Old]]\r\n\r\n'
                .. 'text\r\n\r\n    [[Old]] #code\r\n    - [ ] code',
            ''
        )
        assert(#n:backlinks('Old') == 1)
        assert(source.tags[1] == 'deep' and #source.tags == 1)
        local found = n:tasks(true).tasks
        assert(#found == 1 and found[1].line == 3)
        assert(n:update_task('Source', 3, true, source.revision))
        n:rename('Old', 'New', target.revision)
        assert(n:page('Source').content
            == '- a\r\n    - [[New]] #deep\r\n        - [x] sub [[New]]'
                .. '\r\n\r\ntext\r\n\r\n    [[Old]] #code\r\n    - [ ] code')
    end)
end)

test('Markdown links to page files are tracked and follow moves', function()
    fixture(function(n)
        local text = '[a](Plan.md) [b](../Home.md#Top) [c](/Home.md) '
            .. '[d](My%20Page.md) [e](https://x.org/Plan.md) `[f](Plan.md)` '
            .. '[g](notes.txt) \\[[Home]]'
        local home = n:save('Home', '[p](Work/Plan.md)', '')
        local plan = n:save('Work/Plan', '[h](../Home.md)', '')
        n:save('Work/Index', text, '')
        n:save('Work/My Page', '', '')
        assert(#n:backlinks('Home') == 2 and #n:backlinks('Work/Plan') == 2)
        assert(#n:backlinks('Work/My Page') == 1)
        n:rename('Work/Plan', 'Archive/Old Plan', plan.revision)
        assert(n:page('Home').content == '[p](Archive/Old%20Plan.md)')
        assert(n:page('Archive/Old Plan').content == '[h](../Home.md)')
        assert(n:page('Work/Index').content == (text:gsub(
            '%(Plan%.md%) %[b%]', '(../Archive/Old%%20Plan.md) [b]'
        )))
        assert(n:page('Home').revision ~= home.revision)
        local source = n:page('Work/Index')
        source = n:rename('Work/Index', 'Index', source.revision)
        assert(source.content:find('[a](Archive/Old%20Plan.md)', 1, true))
        assert(source.content:find('[b](Home.md#Top)', 1, true))
        assert(source.content:find('[d](Work/My%20Page.md)', 1, true))
        assert(source.content:find('`[f](Plan.md)`', 1, true))
        assert(source.content:find('\\[[Home]]', 1, true))
    end)
end)

test('an index built by an older version is rebuilt on open', function()
    fixture(function(n, directory, cache)
        n:save('A', '- x\n    - [[B]]', '')
        n.db:query('DELETE FROM links')
        n.db:query('PRAGMA user_version = 0')
        n:close()
        local reopened = Notebook.open(directory, cache)
        local found = #reopened:backlinks('B')
        reopened:close()
        assert(found == 1)
    end)
end)

--------------------------------------------------------------------------------
-- Search
--------------------------------------------------------------------------------
local function search_ids(n, query)
    local ids = {}
    for _, page in ipairs(n:state(query, true).pages) do
        ids[#ids + 1] = page.id
    end
    return table.concat(ids, ' ')
end

test('search ignores case beyond ASCII and shows the match', function()
    fixture(function(n)
        n:save('A', ('x '):rep(100) .. 'École Ünter #Été', '')
        n:save('B', 'МОСКВА и ΑΘΗΝΑ 学习', '')
        n:save('Été/C', 'plain', '')
        assert(search_ids(n, 'école') == 'A')
        assert(search_ids(n, 'ÉCOLE ünter') == 'A')
        assert(search_ids(n, 'москва αθηνα 学习') == 'B')
        assert(search_ids(n, 'path:été') == 'Été/C')
        assert(search_ids(n, 'path:ét') == '')
        assert(search_ids(n, 'tag:été') == 'A')
        assert(search_ids(n, 'école missing') == '')
        local row = n:state('école', true).pages[1]
        assert(row.snippet:find('École', 1, true))
    end)
end)

test('unknown quoted prefixes are searched as text', function()
    fixture(function(n)
        n:save('Log', 'saw error:"disk full" today', '')
        n:save('Other', 'nothing', '')
        assert(search_ids(n, 'error:"disk full"') == 'Log')
        assert(search_ids(n, 'error:"disk') == 'Log')
        assert(search_ids(n, 'error:"missing"') == '')
        assert(search_ids(n, 'tag:""') == '')
    end)
end)

test('snippets start and end at word boundaries', function()
    fixture(function(n)
        n:save('P', ('abcdefg '):rep(20) .. 'needle %s '
            .. ('hijklmn '):rep(20), '')
        local snippet = n:state('needle', true).pages[1].snippet
        assert(snippet:match('^… abcdefg '), snippet)
        assert(snippet:match(' hijklmn …$'), snippet)
    end)
end)

--------------------------------------------------------------------------------
-- Unreadable Pages
--------------------------------------------------------------------------------
local LATIN1 = 'caf\233 [[Good]]'

local function write_raw(directory, name, bytes)
    local file = assert(io.open(directory .. '/' .. name, 'wb'))
    file:write(bytes)
    file:close()
end

local function read_raw(directory, name)
    local file = assert(io.open(directory .. '/' .. name, 'rb'))
    local bytes = file:read('*a')
    file:close()
    return bytes
end

local function expect_error(pattern, run, ...)
    local ok, err = pcall(run, ...)
    assert(not ok, 'expected an error matching ' .. pattern)
    assert(tostring(err):find(pattern, 1, true), tostring(err))
end

test('UTF-8 validation rejects malformed sequences', function()
    for _, text in ipairs({
        '', 'a\0b', '\194\128', '\223\191', '\224\160\128', '\237\159\191',
        '\239\191\191', '\240\144\128\128', '\244\143\191\191', '学习 é 🙂',
    }) do
        assert(links.valid_utf8(text), 'rejected valid text')
    end
    for _, text in ipairs({
        '\128', '\192\128', '\193\191', '\194', 'a\194b', '\224\159\191',
        '\237\160\128', '\226\130', '\240\143\191\191', '\240\159\153',
        '\244\144\128\128', '\245\128\128\128', '\255',
    }) do
        assert(not links.valid_utf8(text), 'accepted malformed text')
    end
    assert(not links.valid_utf8(nil))
end)

test('unreadable pages are skipped and named while others work', function()
    fixture(function(n, directory)
        n:save('Good', '- [ ] task [[Other]]', '')
        write_raw(directory, 'Big.md', ('x'):rep(1024 * 1024 + 1))
        write_raw(directory, 'Latin.md', LATIN1)
        write_raw(directory, 'Nul.md', 'a\0b')
        local state = n:state('', true)
        assert(#state.pages == 1 and state.pages[1].id == 'Good')
        assert(#state.problems == 3)
        assert(state.problems[1].file == 'Big.md')
        assert(state.problems[1].error:find('size limit', 1, true))
        assert(state.problems[2].file == 'Latin.md')
        assert(state.problems[2].error
            == 'Page must be UTF-8 text without NUL bytes')
        assert(state.problems[3].file == 'Nul.md')
        assert(#n:tasks(true).tasks == 1)
        assert(#n:graph(true).nodes == 1)
        assert(#n:backlinks('Good') == 0)
    end)
end)

test('a notebook opens with an unreadable page and reports it', function()
    fixture(function(n, directory, cache)
        n:save('Good', 'text', '')
        write_raw(directory, 'Bad.md', LATIN1)
        n:close()
        local messages = {}
        local reopened = Notebook.open(directory, cache, function(message)
            messages[#messages + 1] = message
        end)
        local pages = #reopened:state('').pages
        reopened:close()
        assert(pages == 1)
        assert(table.concat(messages, '\n'):find(
            'Skipped unreadable page: Bad.md', 1, true
        ))
    end)
end)

-- Remove access to a folder while `run` executes, then restore it.
local function without_access(folder, run)
    assert(os.execute("chmod 000 '" .. folder .. "'") == 0)
    local ok, err = pcall(run)
    assert(os.execute("chmod 700 '" .. folder .. "'") == 0)
    assert(ok, err)
end

-- Windows has no chmod, and root can read every folder.
local can_block_access = ffi.os ~= 'Windows'
    and os.execute('test "$(id -u)" -ne 0') == 0

if can_block_access then
    test('unreadable folders are named instead of vanishing', function()
        fixture(function(n, directory)
            local good = n:save('Good', '[[Sub/A]]', '')
            n:save('Sub/A', 'text', '')
            without_access(directory .. '/Sub', function()
                local state = n:state('', true)
                assert(#state.pages == 1 and #state.problems == 1)
                assert(state.problems[1].file == 'Sub/')
                assert(state.problems[1].error:find('denied', 1, true))
                expect_error('denied', n.page, n, 'Sub/A')
                expect_error('Sub/', n.rename, n, 'Good', 'New', good.revision)
            end)
            local state = n:state('', true)
            assert(#state.pages == 2 and #state.problems == 0)
        end)
    end)
end

test('unsupported file names are reported without blocking renames', function()
    fixture(function(n, directory)
        local page = n:save('Good', 'text', '')
        n:save('Linking', '[[Good]]', '')
        write_raw(directory, 'C# notes.md', '[[Good]]')
        local state = n:state('', true)
        assert(#state.pages == 2 and #state.problems == 1)
        assert(state.problems[1].file == 'C# notes.md')
        assert(state.problems[1].unsupported == true)
        assert(n:rename('Good', 'Better', page.revision))
        assert(n:page('Linking').content == '[[Better]]')
        n:folder_plan('Better', 'Archive')
        assert(read_raw(directory, 'C# notes.md') == '[[Good]]')
    end)
end)

if ffi.os ~= 'Windows' then
    test('saving keeps the file mode and new pages stay private', function()
        fixture(function(n, directory)
            local function mode_of(name)
                local pipe = assert(io.popen(
                    "stat -c %a '" .. directory .. '/' .. name .. "'"
                ))
                local mode = pipe:read('*l')
                pipe:close()
                return mode
            end
            local page = n:save('P', 'one', '')
            assert(mode_of('P.md') == '600')
            assert(os.execute("chmod 664 '" .. directory .. "/P.md'") == 0)
            page = n:save('P', 'two', page.revision)
            assert(mode_of('P.md') == '664')
            n:save('P', 'three', page.revision)
            assert(mode_of('P.md') == '664')
        end)
    end)
end

test('opening removes only leftover temporary files', function()
    fixture(function(n, directory, cache)
        n:save('Sub/A', 'text', '')
        n:close()
        local leftovers = {
            '.leaf-write-12-3', 'Sub/.leaf-write-4-5',
            '.leaf/.leaf-write-6-7',
        }
        for _, name in ipairs(leftovers) do
            write_raw(directory, name, 'partial')
        end
        write_raw(directory, '.leaf-write-notes', 'mine')
        local messages = {}
        local reopened = Notebook.open(directory, cache, function(message)
            messages[#messages + 1] = message
        end)
        reopened:close()
        for _, name in ipairs(leftovers) do
            assert(not io.open(directory .. '/' .. name), name)
        end
        assert(read_raw(directory, '.leaf-write-notes') == 'mine')
        assert(read_raw(directory, 'Sub/A.md') == 'text')
        assert(table.concat(messages, '\n'):find(
            'Removed 3 leftover temporary files', 1, true
        ))
    end)
end)

if ffi.os ~= 'Windows' then
    test('a leftover file that cannot be removed is only reported', function()
        fixture(function(n, directory, cache)
            n:save('Sub/A', 'text', '')
            n:close()
            write_raw(directory, 'Sub/.leaf-write-4-5', 'partial')
            os.execute("chmod 555 '" .. directory .. "/Sub'")
            local messages = {}
            local ok, reopened = pcall(
                Notebook.open, directory, cache, function(message)
                    messages[#messages + 1] = message
                end
            )
            os.execute("chmod 755 '" .. directory .. "/Sub'")
            assert(ok, reopened)
            local page = reopened:page('Sub/A')
            reopened:close()
            assert(page.content == 'text')
            assert(table.concat(messages, '\n'):find(
                'Cannot remove leftover file Sub/.leaf-write-4-5', 1, true
            ))
        end)
    end)
end

test('broken links are grouped by missing page', function()
    fixture(function(n, directory)
        n:save('A', '[[Gone]] [[B]] [[A]] [x](https://x.org/Y.md) `[[No]]`', '')
        n:save('B', '[[Gone#part]] [[Later]] [[Bad]]\n```\n[[No]]\n```', '')
        write_raw(directory, 'Bad.md', 'broken \255')
        n:sync()
        local rows = n:broken_links(true).broken_links
        assert(#rows == 2)
        assert(rows[1].target == 'Gone')
        assert(table.concat(rows[1].sources, ',') == 'A,B')
        assert(rows[2].target == 'Later')
        assert(table.concat(rows[2].sources, ',') == 'B')
        n:save('Later', '', '')
        n:save('Gone', '', '')
        assert(#n:broken_links(true).broken_links == 0)
    end)
end)

test('trashed pages can be deleted forever', function()
    fixture(function(n, directory)
        local image = '\137PNG\r\n\26\n' .. ('x'):rep(40)
        for _, id in ipairs({ 'Sub/A', 'B' }) do
            n:save(id, 'text ' .. id, '')
            n:image(id, image)
            n:trash(id, n:page(id).revision)
        end
        local first, second = n:trash_list()[1], n:trash_list()[2]
        local folder = '.leaf/trash/' .. first.token .. '.attachments'
        write_raw(directory, folder .. '/.hidden', 'x')
        n.fs:create_directory(folder .. '/nested')
        write_raw(directory, folder .. '/nested/notes.txt', 'x')
        local _, _, status = n:delete_forever({ first.token, 'abc' })
        assert(status == 404 and #n:trash_list() == 2)
        expect_error('Invalid trash token', function()
            n:delete_forever({ '../../B' })
        end)
        assert(n:delete_forever({ first.token }).deleted == 1)
        assert(#n:trash_list() == 1)
        assert(not n.fs:directory_exists(folder))
        assert(not n.fs:file_exists('.leaf/trash/' .. first.token .. '.md'))
        assert(n:restore(second.token).content == 'text B')
        assert(#n:attachments(true).attachments == 1)
        assert(#n.history:list('Sub/A') == 1)
    end)
end)

test('entries whose trash folder is gone can be deleted', function()
    fixture(function(n)
        n:save('A', 'text', '')
        n:trash('A', n:page('A').revision)
        n:remove_folder('.leaf/trash')
        assert(n:delete_forever({ n:trash_list()[1].token }).deleted == 1)
        assert(#n:trash_list() == 0)
    end)
end)

test('an interrupted permanent deletion can be repeated', function()
    fixture(function(n)
        n:save('A', 'text', '')
        n:trash('A', n:page('A').revision)
        local token = n:trash_list()[1].token
        local write = n.fs.write
        n.fs.write = function()
            error('Disk full')
        end
        expect_error('Disk full', function()
            n:delete_forever({ token })
        end)
        n.fs.write = write
        assert(#n:trash_list() == 1)
        assert(n:delete_forever({ token }).deleted == 1)
        assert(#n:trash_list() == 0)
    end)
end)

test('new page names must work on Windows and in backups', function()
    fixture(function(n)
        for _, id in ipairs({
            'Plan?', 'Notes.', 'CON', 'Sub/aux.old', 'a<b', 'A./B', 'x"y',
        }) do
            local ok, err = pcall(n.save, n, id, 'text', '')
            assert(not ok, id)
            if ffi.os ~= 'Windows' then
                assert(err:find('Choose another name', 1, true), err)
            end
        end
        local page = n:save('Console.v2/Plan', 'text', '')
        expect_error('name', n.rename, n, 'Console.v2/Plan', 'Plan?',
            page.revision)
        expect_error('name', n.folder_plan, n, 'Console.v2', 'NUL')
        assert(#n:state('', true).pages == 1)
    end)
end)

if ffi.os ~= 'Windows' then
    test('existing non-portable pages work and are reported', function()
        fixture(function(n, directory, cache)
            write_raw(directory, 'Plan?.md', 'old')
            n:close()
            local messages = {}
            local reopened = Notebook.open(directory, cache, function(text)
                messages[#messages + 1] = text
            end)
            assert(table.concat(messages, '\n'):find(
                'Page name does not work on Windows or in backups: Plan?', 1,
                true
            ))
            assert(reopened:state().non_portable[1] == 'Plan?')
            local page = reopened:page('Plan?')
            page = reopened:save('Plan?', 'new', page.revision)
            reopened:rename('Plan?', 'Plan', page.revision)
            assert(#reopened:state().non_portable == 0)
            assert(reopened:page('Plan').content == 'new')
            reopened:close()
        end)
    end)
end

local function save_versions(n, advance, id, total, seconds)
    for _ = 1, total do
        advance(seconds)
        local page = n:page(id)
        n:save(id, id .. ' text ' .. os.time(), page and page.revision or '')
    end
end

local function count_blobs(n)
    return #n.fs:list('.leaf/history/blobs', 0, 'all')
end

test('history cleanup keeps recent versions and one per older day', function()
    with_clock(function(n, advance)
        save_versions(n, advance, 'A', 6, 400)
        advance(10 * 86400)
        save_versions(n, advance, 'A', 4, 400)
        local oldest = n.history:list('A')[9]
        n:save('Same', n:version('A', oldest.revision).content, '')
        n:trash('Same', n:page('Same').revision)
        local before = n.history:list('A')
        assert(#before == 9 and count_blobs(n) == 9)
        local plan = n:plan_history_cleanup(7)
        assert(plan.versions == #before - #n.history:thin(before, 7))
        assert(plan.versions >= 3 and plan.pages == 1 and plan.bytes > 0)
        assert(#n.history:list('A') == 9 and count_blobs(n) == 9)
        n:clean_history(7, plan.revision)
        local after = n.history:list('A')
        assert(#after == 9 - plan.versions)
        for index = 1, 4 do
            assert(after[index].revision == before[index].revision)
        end
        for _, entry in ipairs(after) do
            assert(n:version('A', entry.revision).content)
        end
        assert(n:version('Same', n.history:list('Same')[1].revision))
        assert(n:plan_history_cleanup(7).versions == 0)
    end)
end)

test('history cleanup refuses a changed plan or damaged history', function()
    with_clock(function(n, advance, directory)
        assert(n:plan_history_cleanup(1).versions == 0)
        save_versions(n, advance, 'A', 5, 400)
        advance(3 * 86400)
        local plan = n:plan_history_cleanup(1)
        assert(plan.versions >= 2)
        save_versions(n, advance, 'A', 1, 400)
        save_versions(n, advance, 'B', 3, 400)
        advance(2 * 86400)
        local result, _, status = n:clean_history(1, plan.revision)
        assert(not result and status == 409 and #n.history:list('A') == 5)
        expect_error('Days to keep', n.plan_history_cleanup, n, 0)
        local blobs = count_blobs(n)
        local manifest = n.history:manifest_path('B')
        write_raw(directory, manifest, '{"broken"')
        expect_error(manifest, n.plan_history_cleanup, n, 1)
        assert(count_blobs(n) == blobs)
    end)
end)

test('an interrupted history cleanup never loses a listed version', function()
    with_clock(function(n, advance)
        save_versions(n, advance, 'A', 6, 400)
        advance(3 * 86400)
        local remove = n.fs.remove
        n.fs.remove = function()
            error('Disk error')
        end
        expect_error('Disk error', n.clean_history, n, 1,
            n:plan_history_cleanup(1).revision)
        n.fs.remove = remove
        for _, entry in ipairs(n.history:list('A')) do
            assert(n:version('A', entry.revision).content)
        end
        local plan = n:plan_history_cleanup(1)
        assert(plan.versions == 0 and plan.files >= 3)
        n:clean_history(1, plan.revision)
        assert(count_blobs(n) == #n.history:list('A'))
    end)
end)

test('fixing an unreadable page clears the problem', function()
    fixture(function(n, directory)
        local page = n:save('Page', 'first', '')
        write_raw(directory, 'Page.md', LATIN1)
        assert(#n:state('', true).pages == 0)
        write_raw(directory, 'Page.md', 'first')
        local state = n:state('', true)
        assert(#state.problems == 0)
        assert(state.pages[1].revision == page.revision)
    end)
end)

test('rename and folder move refuse while a page is unreadable', function()
    fixture(function(n, directory)
        local page = n:save('Notes/Good', 'text', '')
        write_raw(directory, 'Bad.md', LATIN1)
        expect_error(
            'cannot read Bad.md', n.rename, n, page.id, 'New', page.revision
        )
        expect_error(
            'cannot read Bad.md', n.folder_plan, n, 'Notes', 'Archive'
        )
        assert(n:page('Notes/Good') and not n:page('New'))
        assert(read_raw(directory, 'Bad.md') == LATIN1)
    end)
end)

test('saving never overwrites an unreadable page', function()
    fixture(function(n, directory)
        write_raw(directory, 'Bad.md', LATIN1)
        expect_error('Bad.md', n.save, n, 'Bad', 'new', '')
        assert(read_raw(directory, 'Bad.md') == LATIN1)
    end)
end)

test('a page deleted during a scan is skipped without a problem', function()
    fixture(function(n)
        n:save('Good', 'text', '')
        n.fs.list = function()
            return { 'Gone.md', 'Good.md' }
        end
        local state = n:state('', true)
        n.fs.list = nil
        assert(#state.pages == 1 and #state.problems == 0)
    end)
end)

test('an index failure still stops the scan and rolls back', function()
    fixture(function(n, directory)
        n:save('A', 'old', '')
        write_raw(directory, 'A.md', 'new')
        write_raw(directory, 'B.md', 'text')
        local index_page = n.index_page
        n.index_page = function(self, page)
            if page.id == 'B' then
                error('disk full')
            end
            index_page(self, page)
        end
        expect_error('disk full', n.sync, n)
        n.index_page = nil
        local rows = n.db:query('SELECT id,content FROM pages')
        assert(#rows == 1 and rows[1].content == 'old')
    end)
end)

--------------------------------------------------------------------------------
-- Autosave History Merging
--------------------------------------------------------------------------------
local function count_versions(n, id)
    return #n:versions(id).versions
end

test('rapid small saves share one version holding the first text', function()
    with_clock(function(n, advance)
        local first = n:save('P', 'text', '')
        local page = first
        for _ = 1, 100 do
            advance(1)
            page = n:save('P', page.content .. 'a', page.revision)
        end
        assert(count_versions(n, 'P') == 1)
        assert(n:version('P', first.revision).content == 'text')
        assert(n:page('P').content == 'text' .. ('a'):rep(100))
    end)
end)

test('a save after five minutes adds a version', function()
    with_clock(function(n, advance)
        local page = n:save('P', 'one', '')
        page = n:save('P', 'one two', page.revision)
        advance(299)
        page = n:save('P', 'one two three', page.revision)
        assert(count_versions(n, 'P') == 1)
        advance(1)
        local kept = page
        n:save('P', 'one two three four', page.revision)
        assert(count_versions(n, 'P') == 2)
        assert(n:version('P', kept.revision).content == 'one two three')
    end)
end)

test('removing 200 bytes is always kept and 199 is merged', function()
    with_clock(function(n)
        local text = 'start ' .. ('x'):rep(600) .. ' end'
        local page = n:save('P', text, '')
        page = n:save('P', text .. '!', page.revision)
        page = n:save('P', page.content:gsub('x', '', 199), page.revision)
        assert(count_versions(n, 'P') == 1)
        local before = page
        page = n:save('P', page.content:gsub('x', '', 200), page.revision)
        assert(count_versions(n, 'P') == 2)
        assert(n:version('P', before.revision).content == before.content)
        local replacement = ('y'):rep(#page.content)
        n:save('P', replacement, page.revision)
        assert(count_versions(n, 'P') == 3)
    end)
end)

test('restore, rename and trash always keep a version', function()
    with_clock(function(n)
        local first = n:save('P', 'one', '')
        local second = n:save('P', 'two', first.revision)
        local restored = n:restore_version(
            'P', first.revision, second.revision
        )
        assert(n:version('P', second.revision).content == 'two')
        local third = n:save('P', 'three', restored.revision)
        local renamed = n:rename('P', 'Q', third.revision)
        assert(n:version('Q', third.revision).content == 'three')
        local fourth = n:save('Q', 'four', renamed.revision)
        n:trash('Q', fourth.revision)
        local back = n:restore(n:trash_list()[1].token)
        assert(n:version('Q', back.revision).content == 'four')
    end)
end)

test('a clock that moves backwards keeps the version', function()
    with_clock(function(n, advance)
        local page = n:save('P', 'one', '')
        page = n:save('P', 'one two', page.revision)
        advance(-60)
        n:save('P', 'one two three', page.revision)
        assert(count_versions(n, 'P') == 2)
    end)
end)

test('an hour of autosaves keeps few versions and can be backed up', function()
    with_clock(function(n, advance)
        local page = n:save('P', ('lorem ipsum '):rep(1000), '')
        for _ = 1, 120 do
            advance(30)
            page = n:save('P', page.content .. 'more ', page.revision)
        end
        assert(count_versions(n, 'P') <= 13)
        backup.validate(json.decode(backup.export(n)))
    end)
end)
print('Passed ' .. count .. ' notebook tests.')
if own_directory then
    os.execute("rm -rf -- '" .. own_directory .. "'")
end
