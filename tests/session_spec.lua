-- Headless spec: nvim --headless -u NONE -l tests/session_spec.lua
--
-- Exercises the core promise: annotations are anchored to extmarks, so they
-- follow the code as the buffer is edited and never touch the buffer text.

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local session = require('designate.session')
local render = require('designate.render')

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

--- A scratch buffer holding `lines`, with a clean session.
local function fixture(lines)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local function pos(a)
  local srow, scol, erow, ecol = session.position(a)
  return { srow, scol, erow, ecol }
end

-- Anchoring ------------------------------------------------------------------

check('add returns an annotation at the requested range', function()
  local buf = fixture({ 'local x = 1', 'local y = 2' })
  local a = session.add(buf, { 1, 6, 1, 7 }, 'comment', { body = 'rename this' })
  eq(pos(a), { 1, 6, 1, 7 }, 'position')
  eq(a.kind, 'comment', 'kind')
  eq(a.body, 'rename this', 'body')
  eq(a.anchor_text, 'y', 'anchor text')
end)

check('annotation never modifies the buffer text', function()
  local buf = fixture({ 'fn main() {}' })
  session.add(buf, { 0, 3, 0, 7 }, 'delete', {})
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'fn main() {}' }, 'buffer text')
end)

check('annotation follows the code when lines are inserted above', function()
  local buf = fixture({ 'one', 'two', 'three' })
  local a = session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'here' })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'new', 'lines' })
  eq(pos(a), { 4, 0, 4, 5 }, 'position after insert above')
end)

check('annotation is unmoved when lines are inserted below', function()
  local buf = fixture({ 'one', 'two', 'three' })
  local a = session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'here' })
  vim.api.nvim_buf_set_lines(buf, 3, 3, false, { 'tail' })
  eq(pos(a), { 0, 0, 0, 3 }, 'position after insert below')
end)

check('range grows when text is typed inside it', function()
  local buf = fixture({ 'alpha beta' })
  local a = session.add(buf, { 0, 0, 0, 10 }, 'highlight', {})
  vim.api.nvim_buf_set_text(buf, 0, 5, 0, 5, { ' MID' })
  eq(pos(a), { 0, 0, 0, 14 }, 'position after inner insert')
end)

check('deleting the anchored range collapses it to an empty span', function()
  local buf = fixture({ 'keep DROP keep' })
  local a = session.add(buf, { 0, 5, 0, 9 }, 'delete', {})
  vim.api.nvim_buf_set_text(buf, 0, 5, 0, 10, { '' })
  local srow, scol, erow, ecol = session.position(a)
  eq({ srow, erow }, { 0, 0 }, 'row after deletion')
  if scol ~= ecol then
    error(('expected collapsed span, got %d..%d'):format(scol, ecol))
  end
end)

check('position is nil once the buffer is gone', function()
  local buf = fixture({ 'x' })
  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'b' })
  vim.api.nvim_buf_delete(buf, { force = true })
  if session.position(a) ~= nil then
    error('expected nil position for a deleted buffer')
  end
end)

-- Outliving the buffer ---------------------------------------------------------
--
-- An annotation outlives the buffer it was made in: `:bd`, a picker,
-- `bufhidden=wipe`, an oil listing cleaned up as you navigate away. What it
-- recorded at birth is then the only account of where it belongs, and losing
-- that is how comments on three directories arrive at a sink as three lines
-- under one `[No Name]:0`.

check('an annotation knows where it sat before anything reads it', function()
  local buf = fixture({ 'local x = 1' })
  local a = session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'b' })
  eq({ session.last_position(a) }, { 0, 6, 0, 7 }, 'seeded at creation')
end)

check('known_position falls back to where a wiped buffer last had it', function()
  local buf = fixture({ 'a', 'b', 'c' })
  local a = session.add(buf, { 2, 0, 2, 1 }, 'comment', { body = 'b' })
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(session.position(a), nil, 'no live extmark')
  eq({ session.known_position(a) }, { 2, 0, 2, 1 }, 'last known position')
end)

check('known_position gives nothing for a deliberate orphan', function()
  local buf = fixture({ 'a' })
  local a = session.restore(buf, nil, 'comment', { body = 'lost', status = 'orphaned' })
  eq(session.known_position(a), nil, 'an orphan is anchored to nothing')
end)

check('display_path names a wiped buffer from what the annotation recorded', function()
  session.clear()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, 'oil:///tmp/listing/')
  vim.bo[buf].buftype = 'acwrite' -- as oil.nvim marks its listings
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'first/' })
  local a = session.add(buf, { 0, 0, 0, 6 }, 'comment', { body = 'a note' })

  local alive = session.display_path(buf, a.file)
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(session.display_path(buf, a.file), alive, 'unchanged by the wipe')
  eq(session.display_path(buf, a.file), 'oil:///tmp/listing/', 'the name it was made under')
  -- Without the recorded name there is genuinely nothing left to say.
  eq(session.display_path(buf), '[No Name]', 'no fallback, no path')
end)

check('a wiped file buffer still follows the path style', function()
  session.clear()
  local abs = vim.fs.joinpath(vim.fn.getcwd(), 'lua', 'designate', 'session.lua')
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, abs)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local M = {}' })
  local a = session.add(buf, { 0, 0, 0, 5 }, 'comment', { body = 'b' })
  vim.api.nvim_buf_delete(buf, { force = true })

  eq(session.display_path(buf, a.file), 'lua/designate/session.lua', 'relative')
  session.path_style('absolute')
  eq(session.display_path(buf, a.file), abs, 'absolute')
  session.path_style('relative')
end)

check('target synthesises a path from the recorded name once the buffer is gone', function()
  session.clear()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, 'oil:///tmp/listing/second/')
  vim.bo[buf].buftype = 'acwrite'
  local a = session.add(buf, { 0, 0, 0, 0 }, 'comment', { body = 'b' })
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(session.target(buf, a.file).path, 'oil:///tmp/listing/second/', 'recorded name')
  eq(session.target(buf).path, '[No Name]', 'nothing to synthesise from')
end)

check('a wiped buffer keeps its annotations in page order, not id order', function()
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'a', 'b', 'c' })
  -- Written bottom-up, so insertion order and position order disagree.
  local low = session.add(buf, { 2, 0, 2, 1 }, 'comment', { body = 'third line' })
  local high = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'first line' })
  vim.api.nvim_buf_delete(buf, { force = true })

  local bodies = {}
  for _, a in ipairs(session.list(buf)) do
    table.insert(bodies, a.body)
  end
  eq(bodies, { 'first line', 'third line' }, 'ordered by where the code was')
  eq(high.id > low.id, true, 'and not by insertion order')
end)

-- CRUD -----------------------------------------------------------------------

check('update mutates fields and get returns the same annotation', function()
  local buf = fixture({ 'a' })
  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'before' })
  session.update(a.id, { body = 'after' })
  eq(session.get(a.id).body, 'after', 'body after update')
end)

check('remove drops the annotation and its extmark', function()
  local buf = fixture({ 'a' })
  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'b' })
  eq(session.remove(a.id), true, 'remove returns true')
  eq(session.count(), 0, 'count')
  eq(session.get(a.id), nil, 'get after remove')
  eq(#vim.api.nvim_buf_get_extmarks(buf, session.ns, 0, -1, {}), 0, 'anchor extmarks')
end)

check('remove of an unknown id is a no-op returning false', function()
  session.clear()
  eq(session.remove(99999), false, 'remove returns false')
end)

check('clear removes every annotation across buffers', function()
  local b1 = fixture({ 'a' })
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'b' })
  session.add(b1, { 0, 0, 0, 1 }, 'comment', { body = '1' })
  session.add(b2, { 0, 0, 0, 1 }, 'comment', { body = '2' })
  eq(session.count(), 2, 'count before clear')
  session.clear()
  eq(session.count(), 0, 'count after clear')
  eq(session.buffers(), {}, 'buffers after clear')
end)

-- Ordering and lookup --------------------------------------------------------

check('list orders by position, not by insertion order', function()
  local buf = fixture({ 'one', 'two', 'three' })
  local last = session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'third' })
  local first = session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'first' })
  local mid = session.add(buf, { 1, 0, 1, 3 }, 'comment', { body = 'second' })
  local ids = vim.tbl_map(function(a) return a.id end, session.list(buf))
  eq(ids, { first.id, mid.id, last.id }, 'ordered ids')
end)

check('all groups by buffer in buffer-number order', function()
  local b1 = fixture({ 'a' })
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'b' })
  local second = session.add(b2, { 0, 0, 0, 1 }, 'comment', { body = 'b' })
  local first = session.add(b1, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local ids = vim.tbl_map(function(a) return a.id end, session.all())
  eq(ids, { first.id, second.id }, 'grouped ids')
end)

check('at finds annotations covering a position, innermost first', function()
  local buf = fixture({ 'aaaa bbbb cccc' })
  local outer = session.add(buf, { 0, 0, 0, 14 }, 'highlight', {})
  local inner = session.add(buf, { 0, 5, 0, 9 }, 'comment', { body = 'b' })
  local ids = vim.tbl_map(function(a) return a.id end, session.at(buf, 0, 6))
  eq(ids, { inner.id, outer.id }, 'ids at inner position')
  eq(#session.at(buf, 0, 12), 1, 'hits outside the inner range')
end)

check('at includes the last character of a range but not the one past it', function()
  local buf = fixture({ 'abcdef' })
  session.add(buf, { 0, 1, 0, 3 }, 'comment', { body = 'bc' })
  eq(#session.at(buf, 0, 2), 1, 'last character is inside')
  eq(#session.at(buf, 0, 3), 0, 'one past the end is outside')
  eq(#session.at(buf, 0, 0), 0, 'before the start is outside')
end)

-- Subscribers and targets ----------------------------------------------------

check('subscribers fire on add, update, remove and clear', function()
  session.clear()
  local seen = {}
  -- A global change reports nil, which table.insert cannot record; map it to a
  -- sentinel so the sequence stays observable.
  session.on_change(function(buf) table.insert(seen, buf or 'global') end)
  local buf = fixture({ 'a' })
  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'x' })
  session.update(a.id, { body = 'y' })
  session.remove(a.id)
  session.clear()
  -- fixture() itself clears, so the first event is a global one.
  eq(seen, { 'global', buf, buf, buf, 'global' }, 'notified buffers')
end)

check('target defaults to the buffers source for plain buffers', function()
  local buf = fixture({ 'a' })
  eq(session.target(buf).source, 'buffers', 'default source')
  session.register_target(buf, { source = 'git', path = 'src/x.lua', meta = { rev = 'HEAD' } })
  eq(session.target(buf).path, 'src/x.lua', 'registered path')
  eq(session.target(buf).meta.rev, 'HEAD', 'registered meta')
end)

-- Summary formatting ---------------------------------------------------------

check('summary uses the body for comment kinds', function()
  eq(render.summary({ kind = 'comment', body = 'a remark' }), 'a remark', 'comment summary')
end)

check('summary uses the replacement for proposing kinds', function()
  eq(render.summary({ kind = 'insert', body = '', replacement = 'new()' }),
    'new()', 'insert summary')
  eq(render.summary({ kind = 'substitute', body = 'why', replacement = 'new()' }),
    'new() — why', 'substitute summary')
end)

check('summary flattens embedded newlines', function()
  eq(render.summary({ kind = 'comment', body = 'first\n  second' }),
    'first second', 'flattened summary')
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('quit')
