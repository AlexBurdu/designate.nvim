-- Headless spec: nvim --headless -u NONE -l tests/harvest_spec.lua

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
designate.setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local harvest = require('designate.harvest')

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

local function fixture(lines, path)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  session.register_target(buf, { source = 'buffers', path = path or 'src/main.lua' })
  return buf
end

--- Register a sink that records what it was handed and returns `result`.
local function recording_sink(name, result)
  local record = { calls = 0, entries = nil }
  designate.register_sink(name, function(entries)
    record.calls = record.calls + 1
    record.entries = entries
    return result
  end)
  return record
end

-- Entry schema ---------------------------------------------------------------

check('entry carries critic.nvim-compatible fields, 1-indexed', function()
  local buf = fixture({ 'local x = 1', 'return x' })
  session.add(buf, { 1, 7, 1, 8 }, 'comment', { body = 'why return this?' })

  local e = harvest.entries()[1]
  eq(e.file, 'src/main.lua', 'file')
  eq(e.lnum, 2, 'lnum')
  eq(e.col, 8, 'col')
  eq(e.end_lnum, 2, 'end_lnum')
  eq(e.end_col, 9, 'end_col')
  eq(e.kind, 'comment', 'kind')
  eq(e.text, 'why return this?', 'text')
  eq(e.context, 'return x', 'context')
  eq(e.source, 'buffers', 'source')
end)

check('text is built per kind, matching critic.nvim semantics', function()
  local buf = fixture({ 'return a + b' })
  session.add(buf, { 0, 7, 0, 12 }, 'substitute', { replacement = 'a - b', body = 'wrong sign' })
  session.add(buf, { 0, 0, 0, 6 }, 'delete', { body = 'unreachable' })
  session.add(buf, { 0, 0, 0, 0 }, 'insert', { replacement = 'guard()' })
  session.add(buf, { 0, 7, 0, 8 }, 'highlight', {})

  local by_kind = {}
  for _, e in ipairs(harvest.entries()) do
    by_kind[e.kind] = e
  end
  eq(by_kind.substitute.text, 'a + b ~> a - b', 'substitute text')
  eq(by_kind.delete.text, 'return', 'delete text is the doomed selection')
  eq(by_kind.insert.text, 'guard()', 'insert text is the proposal')
  eq(by_kind.highlight.text, 'a', 'highlight falls back to the selection')
end)

check('entries expose body and replacement as structured fields', function()
  local buf = fixture({ 'return a + b' })
  session.add(buf, { 0, 7, 0, 12 }, 'substitute', { replacement = 'a - b', body = 'wrong sign' })
  local e = harvest.entries()[1]
  eq(e.body, 'wrong sign', 'body')
  eq(e.replacement, 'a - b', 'replacement')
  eq(e.selection, 'a + b', 'selection')
end)

check('entries carry the target source and meta', function()
  local buf = fixture({ 'x' })
  session.register_target(buf, {
    source = 'git',
    path = 'lib/a.lua',
    meta = { rev = 'HEAD~2' },
  })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'note' })
  local e = harvest.entries()[1]
  eq(e.source, 'git', 'source')
  eq(e.meta, { rev = 'HEAD~2' }, 'meta')
  eq(e.file, 'lib/a.lua', 'file from target')
end)

check('positions are read live, so entries reflect edits since annotating', function()
  local buf = fixture({ 'one', 'two', 'three' })
  session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'on three' })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'new' })
  eq(harvest.entries()[1].lnum, 4, 'lnum after inserting a line above')
end)

-- Transaction ----------------------------------------------------------------

check('a truthy sink consumes the annotations', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local rec = recording_sink('accepting', true)
  eq(designate.harvest({ sink = 'accepting' }), true, 'harvest reports success')
  eq(rec.calls, 1, 'sink called exactly once')
  eq(session.count(), 0, 'session cleared')
end)

check('a falsy sink leaves the session untouched', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local rec = recording_sink('declining', false)
  eq(designate.harvest({ sink = 'declining' }), false, 'harvest reports failure')
  eq(rec.calls, 1, 'sink called once')
  eq(session.count(), 1, 'annotation survives')
end)

check('an erroring sink leaves the session untouched', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  designate.register_sink('exploding', function()
    error('boom')
  end)
  eq(designate.harvest({ sink = 'exploding' }), false, 'harvest reports failure')
  eq(session.count(), 1, 'annotation survives')
end)

check('an unknown sink consumes nothing', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  eq(designate.harvest({ sink = 'nope' }), false, 'harvest reports failure')
  eq(session.count(), 1, 'annotation survives')
end)

check('harvesting with nothing to harvest is a no-op', function()
  session.clear()
  local rec = recording_sink('unused', true)
  eq(designate.harvest({ sink = 'unused' }), false, 'harvest reports failure')
  eq(rec.calls, 0, 'sink not called')
end)

check('the sink is handed entries aggregated across buffers, in order', function()
  local b1 = fixture({ 'alpha' }, 'a.lua')
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'beta' })
  session.register_target(b2, { source = 'buffers', path = 'b.lua' })
  session.add(b2, { 0, 0, 0, 4 }, 'comment', { body = 'in b' })
  session.add(b1, { 0, 0, 0, 5 }, 'comment', { body = 'in a' })

  local rec = recording_sink('aggregating', true)
  designate.harvest({ sink = 'aggregating' })
  eq(#rec.entries, 2, 'entry count')
  eq({ rec.entries[1].file, rec.entries[2].file }, { 'a.lua', 'b.lua' }, 'grouped by buffer')
end)

-- Scoping --------------------------------------------------------------------

check('current-buffer harvest ignores other buffers', function()
  local b1 = fixture({ 'alpha' }, 'a.lua')
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'beta' })
  session.register_target(b2, { source = 'buffers', path = 'b.lua' })
  session.add(b1, { 0, 0, 0, 5 }, 'comment', { body = 'in a' })
  session.add(b2, { 0, 0, 0, 4 }, 'comment', { body = 'in b' })

  vim.api.nvim_win_set_buf(0, b1)
  local rec = recording_sink('scoped', true)
  designate.harvest({ sink = 'scoped', current = true })
  eq(#rec.entries, 1, 'only the current buffer')
  eq(rec.entries[1].file, 'a.lua', 'file')
  eq(session.count(), 1, 'the other buffer keeps its annotation')
end)

check('a line range selects only annotations starting inside it', function()
  local buf = fixture({ 'one', 'two', 'three', 'four' })
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'first' })
  session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'third' })

  local rec = recording_sink('ranged', true)
  designate.harvest({ sink = 'ranged', range = { 2, 4 } })
  eq(#rec.entries, 1, 'only annotations inside the range')
  eq(rec.entries[1].text, 'third', 'the right one')
  eq(session.count(), 1, 'the out-of-range annotation survives')
end)

-- Clipboard sink -------------------------------------------------------------

check('clipboard sink groups annotations under one header per location', function()
  local buf = fixture({ 'return a + b' }, 'src/math.lua')
  session.add(buf, { 0, 0, 0, 6 }, 'comment', { body = 'first note' })
  session.add(buf, { 0, 0, 0, 6 }, 'comment', { body = 'second note' })
  session.add(buf, { 0, 7, 0, 12 }, 'substitute', { replacement = 'a - b', body = 'wrong sign' })

  designate.harvest({ sink = 'clipboard' })
  eq(vim.fn.getreg('+'), table.concat({
    'src/math.lua:1',
    '  [comment] first note',
    '  [comment] second note',
    '  [substitute] a + b ~> a - b — wrong sign',
    '',
  }, '\n'), 'clipboard contents')
end)

check('clipboard sink flattens multi-line bodies onto one line', function()
  local buf = fixture({ 'x' }, 'a.lua')
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'first\n  second' })
  designate.harvest({ sink = 'clipboard' })
  eq(vim.fn.getreg('+'), 'a.lua:1\n  [comment] first second\n', 'clipboard contents')
end)

-- Registry -------------------------------------------------------------------

check('sink_names lists registered sinks, sorted, including clipboard', function()
  designate.register_sink('zzz', function() return true end)
  local names = designate.sink_names()
  eq(vim.tbl_contains(names, 'clipboard'), true, 'clipboard present')
  eq(vim.tbl_contains(names, 'zzz'), true, 'custom sink present')
  local sorted = vim.deepcopy(names)
  table.sort(sorted)
  eq(names, sorted, 'sorted')
end)

check('register_sink rejects a bad name or a non-function', function()
  eq(pcall(designate.register_sink, '', function() end), false, 'empty name rejected')
  eq(pcall(designate.register_sink, 'x', 'not a function'), false, 'non-function rejected')
end)

-- The core promise -----------------------------------------------------------

check('harvest never modifies the annotated buffer', function()
  local original = { 'local function add(a, b)', '  return a + b', 'end' }
  local buf = fixture(vim.deepcopy(original), 'src/add.lua')
  session.add(buf, { 1, 9, 1, 14 }, 'substitute', { replacement = 'a - b', body = 'sign' })
  session.add(buf, { 0, 15, 0, 18 }, 'delete', { body = 'dead code' })
  designate.harvest({ sink = 'clipboard' })
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), original, 'buffer text')
end)

-- Buffers that are gone by harvest time ---------------------------------------
--
-- A plugin-owned buffer is not a file you keep open. oil.nvim hands you one
-- listing per directory and cleans up the hidden ones as you navigate away
-- (`cleanup_delay_ms`), so by the time you harvest, every buffer you annotated
-- may already be dead. It answers neither its name nor its position, and a
-- sink handed `[No Name]:0` has been told nothing about where to look — worse,
-- comments on unrelated directories collapse into a single block under it.

--- A buffer shaped like one oil.nvim owns: `acwrite`, `oil://` name, no target.
local function oil_fixture(dir, lines)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, 'oil://' .. dir)
  vim.bo[buf].buftype = 'acwrite'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

check('an annotation in a wiped plugin buffer keeps its file and its line', function()
  session.clear()
  local buf = oil_fixture('/tmp/listing/', { 'first/', 'second/' })
  session.add(buf, { 1, 0, 1, 7 }, 'comment', { body = 'a note on the second entry' })

  local before = harvest.entries()[1]
  eq(before.file, 'oil:///tmp/listing/', 'file while open')
  eq(before.lnum, 2, 'lnum while open')

  vim.api.nvim_buf_delete(buf, { force = true })
  local after = harvest.entries()[1]
  eq(after.file, before.file, 'file survives the wipe')
  eq(after.lnum, before.lnum, 'lnum survives the wipe')
  eq(after.end_lnum, before.end_lnum, 'end_lnum survives the wipe')
  eq(after.col, before.col, 'col survives the wipe')
  -- A closed buffer is not a lost anchor: the code is exactly where it was.
  eq(after.orphaned, nil, 'not reported as orphaned')
  -- Nothing is left to read the range out of, so the text captured at creation
  -- stands in for it.
  eq(after.selection, 'second/', 'selection falls back to the anchor text')
end)

check('wiped buffers stay separate files rather than collapsing into one', function()
  session.clear()
  local root = oil_fixture('/tmp/listing/', { 'first/', 'second/' })
  local nested = oil_fixture('/tmp/listing/first/', { 'inner/' })
  session.add(root, { 0, 0, 0, 6 }, 'comment', { body = 'note on the outer listing' })
  session.add(nested, { 0, 0, 0, 6 }, 'comment', { body = 'note on the inner listing' })
  vim.api.nvim_buf_delete(root, { force = true })
  vim.api.nvim_buf_delete(nested, { force = true })

  designate.harvest({ sink = 'clipboard' })
  eq(vim.fn.getreg('+'), table.concat({
    'oil:///tmp/listing/:1',
    '  [comment] note on the outer listing',
    'oil:///tmp/listing/first/:1',
    '  [comment] note on the inner listing',
    '',
  }, '\n'), 'one header per directory')
end)

check('an annotation orphaned on purpose still harvests as orphaned', function()
  session.clear()
  local buf = fixture({ 'local x = 1' }, 'src/main.lua')
  session.restore(buf, nil, 'comment', { body = 'lost', anchor_text = 'gone' })
  session.update(session.all()[1].id, { status = 'orphaned' })

  local e = harvest.entries()[1]
  eq(e.orphaned, true, 'orphaned')
  eq({ e.lnum, e.col, e.end_lnum, e.end_col }, { 0, 0, 0, 0 }, 'no position to give')
end)

-- Path style ------------------------------------------------------------------
--
-- Whoever reads a harvest usually cannot resolve a cwd-relative path, so the
-- same annotations must be able to come out either way.

--- A buffer over a real file, the only kind that has both forms of path.
local function file_fixture()
  session.clear()
  local dir = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(dir .. '/src', 'p')
  local path = dir .. '/src/main.lua'
  vim.fn.writefile({ 'local x = 1' }, path)
  vim.cmd('edit ' .. vim.fn.fnameescape(path))
  vim.cmd('lcd ' .. vim.fn.fnameescape(dir))
  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 0, 0, 5 }, 'comment', { body = 'note' })
  return buf, path
end

check('paths harvest relative to the cwd by default', function()
  session.path_style('relative')
  local _, path = file_fixture()
  local sink = recording_sink('paths_rel', true)
  designate.harvest({ sink = 'paths_rel' })
  eq(sink.entries[1].file, 'src/main.lua', 'relative path')
  eq(sink.entries[1].file ~= path, true, 'not the full path')
end)

check('the absolute style harvests a path a reader outside nvim can open', function()
  session.path_style('absolute')
  local _, path = file_fixture()
  local sink = recording_sink('paths_abs', true)
  designate.harvest({ sink = 'paths_abs' })
  eq(sink.entries[1].file, path, 'full path')
  session.path_style('relative')
end)

check(':DesignatePaths toggles, and takes an explicit style', function()
  session.path_style('relative')
  vim.cmd('DesignatePaths')
  eq(session.path_style(), 'absolute', 'toggled up')
  vim.cmd('DesignatePaths')
  eq(session.path_style(), 'relative', 'toggled back')
  vim.cmd('DesignatePaths absolute')
  eq(session.path_style(), 'absolute', 'set explicitly')
  eq(pcall(vim.cmd, 'DesignatePaths nonsense'), false, 'a bad style is rejected')
  eq(session.path_style(), 'absolute', 'and changes nothing')
  session.path_style('relative')
end)

check('content fetched by a source keeps the path the source gave it', function()
  -- A review copy has no local path at all, so there is nothing to expand and
  -- the style must not invent one.
  session.path_style('absolute')
  local buf = fixture({ 'local x = 1' }, 'src/remote.lua')
  session.register_target(buf, { source = 'github', path = 'src/remote.lua' })
  session.add(buf, { 0, 0, 0, 5 }, 'comment', { body = 'note' })
  local sink = recording_sink('paths_src', true)
  designate.harvest({ sink = 'paths_src' })
  eq(sink.entries[1].file, 'src/remote.lua', 'source path, unexpanded')
  session.path_style('relative')
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
