-- Headless spec: nvim --headless -u NONE -l tests/recovery_spec.lua

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')

local designate = require('designate')
designate.setup({
  prefix = false,
  float = false,
  recovery = { dir = root .. '/journal', debounce_ms = 1, prompt_on_start = false },
})

local session = require('designate.session')
local recovery = require('designate.recovery')
local harvest = require('designate.harvest')
local source = require('designate.source')

-- Silence the plugin's own notifications so the spec output stays readable.
local notices = {}
vim.notify = function(msg)
  table.insert(notices, msg)
end

local passed, failed = 0, 0

local function check(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print('ok   - ' .. name)
  else
    failed = failed + 1
    print('FAIL - ' .. name .. '\n       ' .. tostring(err))
  end
end

local function eq(actual, expected, what)
  if not vim.deep_equal(actual, expected) then
    error(('%s: expected %s, got %s'):format(
      what or 'value', vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

-- Helpers --------------------------------------------------------------------

local counter = 0

local function write_file(lines)
  counter = counter + 1
  local path = ('%s/file%d.lua'):format(root, counter)
  vim.fn.writefile(lines, path)
  return path
end

local function open(path)
  vim.cmd('edit ' .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end

--- Cancel any pending debounce and write the journal now.
local function flush()
  recovery.flush()
end

local function reset()
  session.clear()
  flush()
end

--- Simulate a restart: keep the journal on disk, but throw away everything the
--- running session knows.
local function stash()
  local text = table.concat(vim.fn.readfile(recovery.path()), '\n')
  reset()
  vim.fn.mkdir(vim.fn.fnamemodify(recovery.path(), ':h'), 'p')
  vim.fn.writefile({ text }, recovery.path())
end

local function restore()
  local done = false
  recovery.restore(function()
    done = true
  end)
  vim.wait(2000, function()
    return done
  end)
  eq(done, true, 'restore completed')
end

local function annotations()
  return session.all()
end

-- Journal --------------------------------------------------------------------

check('a journal records the annotation and how to find its file again', function()
  reset()
  local path = write_file({ 'local a = 1', 'local b = 2', 'local c = 3' })
  local buf = open(path)
  session.add(buf, { 1, 0, 1, 11 }, 'comment', { body = 'rename b' })
  flush()

  local data = recovery.read()
  eq(data ~= nil, true, 'journal written')
  eq(#data.entries, 1, 'one entry')

  local e = data.entries[1]
  eq(e.kind, 'comment', 'kind')
  eq(e.body, 'rename b', 'body')
  eq(e.srow, 1, 'saved row')
  eq(e.anchor_text, 'local b = 2', 'anchored text')
  eq(e.target.kind, 'file', 'target kind')
  eq(vim.fn.fnamemodify(e.target.path, ':t'), vim.fn.fnamemodify(path, ':t'), 'target path')
end)

check('an empty session leaves no journal behind', function()
  reset()
  local buf = open(write_file({ 'x' }))
  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'hm' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal exists while work does')

  session.remove(a.id)
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'journal gone with the last annotation')
end)

check('an annotation whose buffer was wiped does not stop the journal', function()
  reset()
  local kept = open(write_file({ 'local keep = 1' }))
  session.add(kept, { 0, 0, 0, 14 }, 'comment', { body = 'still here' })

  local doomed = open(write_file({ 'local gone = 1' }))
  session.add(doomed, { 0, 0, 0, 14 }, 'comment', { body = 'buffer will be wiped' })
  vim.cmd('bwipeout! ' .. doomed)

  flush()
  local data = recovery.read()
  eq(data ~= nil, true, 'journal still written')
  -- Both: a closed buffer says nothing about whether its annotation is wanted.
  eq(#data.entries, 2, 'neither annotation is dropped')
  local bodies = vim.tbl_map(function(e) return e.body end, data.entries)
  table.sort(bodies)
  eq(bodies, { 'buffer will be wiped', 'still here' }, 'both journalled')
end)

check('the journal is readable only by its owner', function()
  reset()
  local buf = open(write_file({ 'local secret = 1' }))
  session.add(buf, { 0, 0, 0, 16 }, 'comment', { body = 'quotes the code under review' })
  flush()
  eq(vim.fn.getfperm(recovery.path()), 'rw-------', 'journal permissions')
end)

check('scratch buffers with no reproducible origin are not journalled', function()
  reset()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'transient' })
  session.add(buf, { 0, 0, 0, 9 }, 'comment', { body = 'lost on exit' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'nothing to restore, nothing written')
end)

-- Buffers a plugin owns -------------------------------------------------------
--
-- `oil://`, `fugitive://` and friends are not readable files, but `:edit`
-- reopens every one of them through the autocmd their owner registered. An
-- annotation made in one is still an annotation.

check('an annotation in a plugin buffer is journalled by its name', function()
  reset()
  local name = 'spec-scheme:///listing/'
  -- A scheme owned by an autocmd, exactly as oil owns `oil://`.
  local group = vim.api.nvim_create_augroup('DesignateSpecScheme', { clear = true })
  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = group,
    pattern = 'spec-scheme://*',
    callback = function(ev)
      vim.bo[ev.buf].buftype = 'acwrite'
      vim.api.nvim_buf_set_lines(ev.buf, 0, -1, false, { '../', 'sample.lua' })
    end,
  })

  vim.cmd('edit ' .. vim.fn.fnameescape(name))
  local buf = vim.api.nvim_get_current_buf()
  eq(vim.fn.filereadable(name), 0, 'not a readable file, which is the point')
  session.add(buf, { 1, 0, 1, 10 }, 'comment', { body = 'review this one' })

  flush()
  local data = recovery.read()
  eq(data ~= nil, true, 'journal written')
  eq(data.entries[1].target.path, name, 'journalled by the name that reopens it')

  stash()
  restore()
  eq(#annotations(), 1, 'restored')
  eq(annotations()[1].body, 'review this one', 'with its body')
  eq(annotations()[1].status, nil, 're-anchored, not orphaned')

  vim.api.nvim_del_augroup_by_id(group)
end)

check('a plugin buffer that no longer opens orphans rather than vanishing', function()
  reset()
  local name = 'spec-gone:///listing/'
  local group = vim.api.nvim_create_augroup('DesignateSpecGone', { clear = true })
  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = group,
    pattern = 'spec-gone://*',
    callback = function(ev)
      vim.api.nvim_buf_set_lines(ev.buf, 0, -1, false, { 'transient listing' })
    end,
  })
  vim.cmd('edit ' .. vim.fn.fnameescape(name))
  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 0, 0, 9 }, 'comment', { body = 'still mine' })
  flush()
  stash()

  -- The next startup: the buffer is not in the list, and the plugin that used
  -- to fill it is gone, so nothing can produce the content.
  vim.cmd('enew')
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.api.nvim_del_augroup_by_id(group)
  restore()
  eq(#annotations(), 1, 'the annotation comes back anyway')
  eq(annotations()[1].body, 'still mine', 'with what was written')
  eq(annotations()[1].status, 'orphaned', 'honestly flagged, not silently placed')
end)

check('terminals are never reopened to restore an annotation', function()
  reset()
  -- Reopening a `term://` buffer runs its command again. Whatever recovery is
  -- worth, it is not worth starting processes behind the user's back.
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, 'term://' .. root .. '//1234:zsh')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '$ make test' })
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'not journalled' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'no journal names a terminal')
end)

-- Re-anchoring ---------------------------------------------------------------

check('an untouched file restores its annotations exactly where they were', function()
  reset()
  local path = write_file({ 'local a = 1', 'local b = 2', 'local c = 3' })
  local buf = open(path)
  session.add(buf, { 1, 0, 1, 11 }, 'substitute',
    { body = 'wrong name', replacement = 'local beta = 2' })
  flush()
  stash()
  eq(session.count(), 0, 'session emptied')

  restore()
  local all = annotations()
  eq(#all, 1, 'one annotation back')
  eq(all[1].kind, 'substitute', 'kind survived')
  eq(all[1].body, 'wrong name', 'body survived')
  eq(all[1].replacement, 'local beta = 2', 'replacement survived')
  eq(all[1].status, nil, 'not flagged')
  eq(all[1].buf, buf, 'reattached to the same buffer')
  eq({ session.position(all[1]) }, { 1, 0, 1, 11 }, 'exact position')
end)

check('code that moved is found again and flagged as moved', function()
  reset()
  local path = write_file({ 'local a = 1', 'local b = 2', 'local c = 3' })
  local buf = open(path)
  session.add(buf, { 1, 0, 1, 11 }, 'comment', { body = 'rename b' })
  flush()
  stash()

  -- The file changed while nvim was not running: two lines added at the top.
  vim.cmd('bwipeout! ' .. buf)
  vim.fn.writefile({ '-- header', '', 'local a = 1', 'local b = 2', 'local c = 3' }, path)

  restore()
  local all = annotations()
  eq(#all, 1, 'annotation restored')
  eq(all[1].status, 'moved', 'flagged as moved')
  local srow, scol = session.position(all[1])
  eq({ srow, scol }, { 3, 0 }, 'reattached to the line the code moved to')
  eq(vim.api.nvim_buf_get_lines(all[1].buf, srow, srow + 1, false)[1], 'local b = 2',
    'anchored to the original code')
end)

check('code that is gone is orphaned, never reattached to something else', function()
  reset()
  local path = write_file({ 'local a = 1', 'local b = 2', 'local c = 3' })
  local buf = open(path)
  session.add(buf, { 1, 0, 1, 11 }, 'delete', { body = 'drop this' })
  flush()
  stash()

  vim.cmd('bwipeout! ' .. buf)
  vim.fn.writefile({ 'local a = 1', 'local c = 3' }, path)

  restore()
  local all = annotations()
  eq(#all, 1, 'annotation kept')
  eq(all[1].status, 'orphaned', 'flagged as orphaned')
  eq(all[1].extmark, nil, 'attached to no extmark')
  eq(session.position(all[1]), nil, 'has no position')
  eq(all[1].body, 'drop this', 'text preserved')
  eq(all[1].anchor_text, 'local b = 2', 'the code it referred to is preserved')
end)

check('code beyond the search window is orphaned rather than hunted down', function()
  reset()
  local lines = { 'local b = 2' }
  local path = write_file(lines)
  local buf = open(path)
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'far away' })
  flush()
  stash()

  -- Push the anchored line well past the default 40-line window.
  vim.cmd('bwipeout! ' .. buf)
  local padded = {}
  for _ = 1, 100 do
    table.insert(padded, '-- pad')
  end
  table.insert(padded, 'local b = 2')
  vim.fn.writefile(padded, path)

  restore()
  eq(annotations()[1].status, 'orphaned', 'not reattached from far away')
end)

check('an orphan stays an orphan across another round-trip', function()
  reset()
  local path = write_file({ 'local a = 1' })
  local buf = open(path)
  session.restore(buf, nil, 'comment', { body = 'already lost', anchor_text = 'local a = 1',
    status = 'orphaned' })
  flush()

  local data = recovery.read()
  eq(data.entries[1].orphaned, true, 'journalled as orphaned')

  stash()
  restore()
  local all = annotations()
  eq(#all, 1, 'kept')
  -- The text it was anchored to is still in the file, but guessing that the
  -- annotation belongs there again is exactly what orphaning refuses to do.
  eq(all[1].status, 'orphaned', 'still orphaned')
  eq(all[1].body, 'already lost', 'text preserved')
end)

check('a moved annotation says so, and stops saying so once accepted', function()
  reset()
  local path = write_file({ 'local b = 2' })
  local buf = open(path)
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'rename b' })
  flush()
  stash()

  vim.cmd('bwipeout! ' .. buf)
  vim.fn.writefile({ '-- header', 'local b = 2' }, path)
  restore()

  local a = annotations()[1]
  eq(a.status, 'moved', 'flagged')

  local panel = require('designate.panel')
  panel.open()
  panel.refresh()
  -- The panel does not take focus by default, so find it by name.
  local shown = ''
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):match('designate://panel$') then
      shown = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), '\n')
    end
  end
  panel.close()
  eq(shown:find('(moved)', 1, true) ~= nil, true, 'the panel says it was moved')

  -- Looking at it in place and editing it is the user accepting the re-anchor.
  session.acknowledge(a.id)
  eq(a.status, nil, 'flag cleared')
end)

check('code that shifted sideways is flagged and its column re-found', function()
  reset()
  local path = write_file({ 'local b = 2' })
  local buf = open(path)
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'rename b' })
  flush()
  stash()

  -- Same line, re-indented: the saved column no longer points at the code.
  vim.cmd('bwipeout! ' .. buf)
  vim.fn.writefile({ '    local b = 2' }, path)
  restore()

  local a = annotations()[1]
  eq(a.status, 'moved', 'flagged rather than silently accepted')
  eq({ session.position(a) }, { 0, 4, 0, 15 }, 'column re-found')
end)

check('a restore into a live session only reports what it restored', function()
  reset()
  local path = write_file({ 'local a = 1' })
  local buf = open(path)
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'journalled' })
  flush()
  stash()

  -- An annotation made after the crash, before the restore is accepted.
  local live = open(write_file({ 'local other = 1' }))
  session.add(live, { 0, 0, 0, 15 }, 'comment', { body = 'made just now' })

  local got
  recovery.restore(function(restored)
    got = restored
  end)
  vim.wait(2000, function()
    return got ~= nil
  end)

  eq(#got, 1, 'only the journalled annotation is reported')
  eq(got[1].body, 'journalled', 'the right one')
  eq(session.count(), 2, 'the live annotation survived alongside it')
end)

check('acknowledging never clears an orphan flag', function()
  reset()
  local buf = open(write_file({ 'x' }))
  local a = session.restore(buf, nil, 'comment', { body = 'lost', status = 'orphaned' })
  session.acknowledge(a.id)
  eq(a.status, 'orphaned', 'an orphan has no anchor to accept')
end)

-- Lifetime -------------------------------------------------------------------

check('a successful harvest deletes the journal', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal exists')

  harvest.register_sink('recovery_accept', function()
    return true
  end)
  eq(harvest.run({ sink = 'recovery_accept' }, designate.config), true, 'harvested')
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'journal gone')
end)

check('a declined harvest leaves the journal in place', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()

  harvest.register_sink('recovery_decline', function()
    return false
  end)
  eq(harvest.run({ sink = 'recovery_decline' }, designate.config), false, 'declined')
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'work is still protected')
  eq(session.count(), 1, 'session untouched')
end)

check('clearing the session deletes the journal', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal exists')

  session.clear()
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'journal gone')
end)

check('declining the restore prompt deletes the journal', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  stash()

  local prompt
  local original = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    prompt = opts.prompt
    on_choice('Discard')
  end
  recovery.prompt()
  vim.ui.select = original

  eq(prompt:find('1 unharvested', 1, true) ~= nil, true, 'prompt names the count')
  eq(session.count(), 0, 'nothing restored')
  eq(vim.fn.filereadable(recovery.path()), 0, 'journal dropped on decline')
end)

check('dismissing the restore prompt leaves the journal alone', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  stash()

  local original = vim.ui.select
  vim.ui.select = function(_, _, on_choice)
    on_choice(nil) -- <Esc>
  end
  recovery.prompt()

  -- Only "Discard" means discard. A dismissal is not an answer, and the work
  -- must not turn on which of the two it is taken for.
  eq(session.count(), 0, 'nothing restored either')
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal kept')

  -- So it is still there to be offered the next time.
  local asked = false
  vim.ui.select = function(_, _, on_choice)
    asked = true
    on_choice('Discard')
  end
  recovery.prompt()
  vim.ui.select = original
  eq(asked, true, 'asked again')
  eq(vim.fn.filereadable(recovery.path()), 0, 'and an explicit discard still deletes it')
end)

check('accepting the restore prompt brings the annotations back', function()
  reset()
  local path = write_file({ 'local a = 1', 'local b = 2' })
  local buf = open(path)
  session.add(buf, { 1, 0, 1, 11 }, 'highlight', { body = 'look here' })
  flush()
  stash()

  local original = vim.ui.select
  vim.ui.select = function(_, _, on_choice)
    on_choice('Restore')
  end
  recovery.prompt()
  vim.ui.select = original
  vim.wait(2000, function()
    return session.count() > 0
  end)

  eq(session.count(), 1, 'restored')
  eq(annotations()[1].body, 'look here', 'body survived')
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal rewritten for the next crash')
end)

check('no journal means the prompt never appears', function()
  reset()
  local asked = false
  local original = vim.ui.select
  vim.ui.select = function()
    asked = true
  end
  recovery.prompt()
  vim.ui.select = original
  eq(asked, false, 'not asked')
end)

check('a write queued before a flush cannot clobber the journal afterwards', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  -- stash() clears the session — queueing a debounced write — and then puts the
  -- journal back by hand. That write fires a turn later, on an empty session,
  -- and must not take the restored journal down with it.
  stash()
  vim.wait(50)

  eq(vim.fn.filereadable(recovery.path()), 1, 'journal survived the stale write')
end)

check('setting up after startup still offers the journal', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  stash()

  -- A lazy-loaded plugin is set up long after VimEnter, so a VimEnter autocmd
  -- registered at that point would never fire.
  eq(vim.v.vim_did_enter, 1, 'startup is already over')
  local asked = false
  local original = vim.ui.select
  vim.ui.select = function(_, _, on_choice)
    asked = true
    on_choice('Discard')
  end
  local cfg = vim.deepcopy(designate.config)
  cfg.recovery.prompt_on_start = true
  recovery.setup(cfg)
  vim.wait(2000, function()
    return asked
  end)
  vim.ui.select = original
  recovery.setup(designate.config) -- restore the spec's own config

  eq(asked, true, 'asked anyway')
end)

-- Whose journal is it -------------------------------------------------------
--
-- Every nvim exit flushes, and a second editor opened in the same project has
-- an empty session through no fault of the journal. Deleting one this session
-- never wrote is how the work disappears between quitting and reopening.

check('a journal this session never wrote survives an empty session exiting', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'precious' })
  flush()
  stash() -- a fresh session: the journal is on disk, nothing is in memory

  -- What VimLeavePre does, in a session that never held an annotation.
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal left alone')

  -- And it is still offered, which is the whole point of keeping it.
  local asked = false
  local original = vim.ui.select
  vim.ui.select = function(_, _, on_choice)
    asked = true
    on_choice('Discard')
  end
  recovery.prompt()
  vim.ui.select = original
  eq(asked, true, 'still offered afterwards')
end)

check('a session that wrote the journal still clears it when the work is gone', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  local a = session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'x' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal written')

  session.remove(a.id)
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'our own journal goes with the work')
end)

check('a journal another editor has since rewritten is not ours to delete', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'ours, once' })
  flush() -- we wrote it, so we own it

  -- The other editor annotates and writes over our journal with its own work.
  local mine = table.concat(vim.fn.readfile(recovery.path()), '\n')
  local theirs = vim.json.decode(mine)
  theirs.writer = 'some other nvim'
  theirs.entries[1].body = 'theirs, now'
  vim.fn.writefile({ vim.json.encode(theirs) }, recovery.path())

  -- Our own work goes; our stale claim on the file must not go with it.
  session.clear()
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'their journal survives our exit')
  eq(recovery.read().entries[1].body, 'theirs, now', 'and still holds their work')

  vim.fn.delete(recovery.path())
end)

check('the journal is keyed on the checkout, not the working directory', function()
  local opts = {
    prefix = false,
    float = false,
    recovery = { dir = root .. '/journal', debounce_ms = 1, prompt_on_start = false },
  }
  local cwd = vim.fn.getcwd()

  designate.setup(opts)
  local from_root = recovery.path()

  -- A file explorer moving the cwd into a subdirectory, or nvim reopened from
  -- one, must find the same journal.
  vim.fn.chdir('lua/designate')
  designate.setup(opts)
  eq(recovery.path(), from_root, 'same checkout, same journal')

  -- A directory outside any checkout still gets its own.
  vim.fn.chdir(root)
  designate.setup(opts)
  eq(recovery.path() ~= from_root, true, 'a different project, a different journal')

  vim.fn.chdir(cwd)
  designate.setup(opts)
  eq(recovery.path(), from_root, 'back where we started')
end)

-- Buffers that go away --------------------------------------------------------
--
-- An annotation outlives its buffer: `:bd`, a picker, `bufhidden=wipe`. The
-- annotation is still in the session and still the user's work, and exit is
-- exactly when buffers are least likely to still be there.

check('an annotation whose buffer was wiped is still journalled', function()
  reset()
  local path = write_file({ 'local a = 1', 'return a' })
  local buf = open(path)
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'do not lose me' })
  flush()

  vim.cmd('enew')
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(session.count(), 1, 'the annotation outlives the buffer')

  -- What VimLeavePre does on the way out.
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal survives the wipe')

  local data = recovery.read()
  eq(#data.entries, 1, 'the annotation is in it')
  -- `:p` on both sides: nvim resolves symlinked temp dirs when it names a
  -- buffer, and the comparison is about which file, not how it is spelled.
  eq(vim.fn.resolve(data.entries[1].target.path), vim.fn.resolve(path),
    'named by the file it was made in')
  eq(data.entries[1].srow, 0, 'and by the line it was written about')
  eq(data.entries[1].orphaned, nil, 'a closed buffer is not a lost anchor')

  stash()
  open(path)
  restore()
  eq(#annotations(), 1, 'and it comes back')
  eq(annotations()[1].body, 'do not lose me', 'with its body')
  eq(annotations()[1].status, nil, 'on its own line, not orphaned')
end)

check('work that could not be journalled never deletes the journal', function()
  reset()
  local buf = open(write_file({ 'local a = 1' }))
  session.add(buf, { 0, 0, 0, 11 }, 'comment', { body = 'journalled' })
  flush()
  eq(vim.fn.filereadable(recovery.path()), 1, 'journal written')

  -- A scratch buffer has no file to restore from, so nothing about this
  -- annotation can be written down. That is a gap in what we can protect, not
  -- a signal that the session is finished with.
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { 'unsaved' })
  session.add(scratch, { 0, 0, 0, 7 }, 'comment', { body = 'undescribable' })

  session.remove(annotations()[1].id)
  eq(#recovery.snapshot().entries, 0, 'nothing left that can be described')

  flush()
  eq(session.count(), 1, 'the session still holds work')
  eq(vim.fn.filereadable(recovery.path()), 1, 'so the journal stays')

  session.clear()
  flush()
  eq(vim.fn.filereadable(recovery.path()), 0, 'an empty session does clear it')
end)

-- Source-backed targets ------------------------------------------------------

check('a source-backed target is restored through the source contract', function()
  reset()

  local loads = 0
  source.register_source('recovery_stub', {
    resolve = function(_, cb)
      cb({ id = '77', title = 'Stub change', meta = { project = 'acme/web' } })
    end,
    list = function(_, cb)
      cb({ { path = 'src/auth.ts', status = 'modified' } })
    end,
    load = function(_, item, cb)
      loads = loads + 1
      eq(item.path, 'src/auth.ts', 'load asked for the right item')
      cb({ head = { 'export function login() {', '  return token', '}' } })
    end,
  })

  local reviewed = false
  designate.review('recovery_stub', nil, function()
    reviewed = true
  end)
  vim.wait(2000, function()
    return reviewed
  end)

  local opened
  source.open_path('src/auth.ts', function(buf)
    opened = buf
  end)
  vim.wait(2000, function()
    return opened ~= nil
  end)

  session.add(opened, { 1, 2, 1, 14 }, 'comment', { body = 'no error handling' })
  flush()

  local data = recovery.read()
  eq(data.entries[1].target.kind, 'source', 'journalled as source-backed')
  eq(data.entries[1].target.source, 'recovery_stub', 'source name')
  eq(data.entries[1].target.path, 'src/auth.ts', 'item path')
  eq(data.entries[1].target.changelist.id, '77', 'changelist persisted')

  stash()
  vim.cmd('bwipeout! ' .. opened)
  local before = loads

  restore()
  eq(loads, before + 1, 'content re-fetched through load(), not resolve()/list()')

  local all = annotations()
  eq(#all, 1, 'annotation restored')
  eq(all[1].status, nil, 'exact reattach')
  eq(all[1].body, 'no error handling', 'body survived')
  eq(vim.api.nvim_buf_get_name(all[1].buf), 'designate://recovery_stub/77/head/src/auth.ts',
    'buffer rebuilt under the same name')

  -- Provenance must survive too, or a harvested entry loses its origin.
  local entry = harvest.entries({})[1]
  eq(entry.source, 'recovery_stub', 'entry source')
  eq(entry.file, 'src/auth.ts', 'entry file')
  eq(entry.meta.project, 'acme/web', 'changelist meta')
end)

check('a source that cannot supply content reports it instead of dropping work', function()
  reset()
  source.register_source('recovery_broken', {
    resolve = function(_, cb)
      cb({ id = '1', title = 'Broken' })
    end,
    list = function(_, cb)
      cb({ { path = 'a.txt', status = 'modified' } })
    end,
    load = function(_, _, cb)
      cb(nil, 'not authenticated')
    end,
  })

  -- Hand-write a journal for a source that will fail on load.
  vim.fn.mkdir(vim.fn.fnamemodify(recovery.path(), ':h'), 'p')
  vim.fn.writefile({ vim.json.encode({
    version = 1,
    entries = { {
      target = { kind = 'source', source = 'recovery_broken', path = 'a.txt',
        changelist = { id = '1' }, side = 'head' },
      kind = 'comment', body = 'x', anchor_text = 'a', srow = 0, scol = 0, erow = 0, ecol = 1,
    } },
  }) }, recovery.path())

  notices = {}
  restore()
  eq(session.count(), 0, 'nothing invented')
  local said = table.concat(notices, '\n')
  eq(said:find('not authenticated', 1, true) ~= nil, true, 'the failure was reported')
end)

check('a corrupt journal is ignored rather than raising on startup', function()
  reset()
  vim.fn.mkdir(vim.fn.fnamemodify(recovery.path(), ':h'), 'p')
  vim.fn.writefile({ '{ this is not json' }, recovery.path())
  eq(recovery.read(), nil, 'unreadable journal reads as absent')
  restore()
  eq(session.count(), 0, 'nothing restored')
end)

reset()
vim.fn.delete(root, 'rf')

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
