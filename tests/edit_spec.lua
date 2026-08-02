-- Headless spec: nvim --headless -u NONE -l tests/edit_spec.lua

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

require('designate').setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local edit = require('designate.edit')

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

local function editor_buf()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):match('designate://edit$') then
      return buf
    end
  end
  error('editor buffer not found', 2)
end

local function type_lines(lines)
  local buf = editor_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
end

local function fixture(lines, ft)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft or 'lua'
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

-- Composing ------------------------------------------------------------------

check('compose creates an annotation from the float on save', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 6, 0, 7 }, 'comment')
  eq(edit.is_open(), true, 'editor open')
  type_lines({ 'first line', 'second line' })
  edit.save()

  eq(edit.is_open(), false, 'editor closed after save')
  eq(session.count(), 1, 'annotation created')
  local a = session.list(buf)[1]
  eq(a.body, 'first line\nsecond line', 'multi-line body preserved')
  eq(a.kind, 'comment', 'kind')
end)

check('cancel creates nothing', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'discarded' })
  edit.cancel()
  eq(edit.is_open(), false, 'editor closed')
  eq(session.count(), 0, 'no annotation created')
end)

check('saving an empty body creates nothing for kinds that require text', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  edit.save()
  eq(session.count(), 0, 'no annotation created')
end)

check('saving an empty body still creates a highlight', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 0, 0, 5 }, 'highlight')
  edit.save()
  eq(session.count(), 1, 'highlight created without text')
end)

-- Two-field kinds ------------------------------------------------------------

check('proposing kinds open on the replacement and Tab switches to the note', function()
  local buf = fixture({ 'return a + b' })
  edit.compose(buf, { 0, 7, 0, 12 }, 'substitute')

  eq(vim.bo[editor_buf()].filetype, 'lua', 'replacement uses the source filetype')
  type_lines({ 'a - b' })

  edit.toggle_field()
  eq(vim.bo[editor_buf()].filetype, 'markdown', 'note is markdown')
  eq(vim.api.nvim_buf_get_lines(editor_buf(), 0, -1, false), { '' }, 'note starts empty')
  type_lines({ 'sign is wrong' })

  edit.save()
  local a = session.list(buf)[1]
  eq(a.replacement, 'a - b', 'replacement saved')
  eq(a.body, 'sign is wrong', 'note saved')
end)

check('Tab round-trips without losing either field', function()
  local buf = fixture({ 'x' })
  edit.compose(buf, { 0, 0, 0, 1 }, 'insert')
  type_lines({ 'new_code()' })
  edit.toggle_field()
  type_lines({ 'a note' })
  edit.toggle_field()
  eq(vim.api.nvim_buf_get_lines(editor_buf(), 0, -1, false), { 'new_code()' },
    'replacement restored after round-trip')
  edit.save()
  local a = session.list(buf)[1]
  eq({ a.replacement, a.body }, { 'new_code()', 'a note' }, 'both fields saved')
end)

check('Tab is a no-op for single-field kinds', function()
  local buf = fixture({ 'x' })
  edit.compose(buf, { 0, 0, 0, 1 }, 'comment')
  type_lines({ 'just a comment' })
  edit.toggle_field()
  eq(vim.api.nvim_buf_get_lines(editor_buf(), 0, -1, false), { 'just a comment' },
    'buffer unchanged by Tab')
  edit.save()
  eq(session.list(buf)[1].body, 'just a comment', 'body saved')
end)

-- Editing an existing annotation ---------------------------------------------

check('edit prefills the float and writes back on save', function()
  local buf = fixture({ 'local x = 1' })
  local a = session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'before' })

  edit.edit(a)
  eq(vim.api.nvim_buf_get_lines(editor_buf(), 0, -1, false), { 'before' }, 'prefilled body')
  type_lines({ 'after', 'with more' })
  edit.save()

  eq(session.get(a.id).body, 'after\nwith more', 'body updated')
  eq(session.count(), 1, 'no duplicate created')
end)

check('edit leaves the annotation untouched on cancel', function()
  local buf = fixture({ 'local x = 1' })
  local a = session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'original' })
  edit.edit(a)
  type_lines({ 'discarded' })
  edit.cancel()
  eq(session.get(a.id).body, 'original', 'body unchanged')
end)

check('editing keeps the annotation anchored to the same range', function()
  local buf = fixture({ 'one', 'two', 'three' })
  local a = session.add(buf, { 1, 0, 1, 3 }, 'comment', { body = 'x' })
  edit.edit(a)
  type_lines({ 'y' })
  edit.save()
  local srow, scol, erow, ecol = session.position(a)
  eq({ srow, scol, erow, ecol }, { 1, 0, 1, 3 }, 'position unchanged')
end)

check('opening the editor twice does not leave the first float behind', function()
  local buf = fixture({ 'x' })
  edit.compose(buf, { 0, 0, 0, 1 }, 'comment')
  local first = editor_buf()
  edit.compose(buf, { 0, 0, 0, 1 }, 'comment')
  eq(vim.api.nvim_buf_is_valid(first), false, 'first editor buffer wiped')
  edit.cancel()
end)

-- Getting out of the float ----------------------------------------------------
--
-- The buffer is 'acwrite' so that `:w` reaches our BufWriteCmd, which means an
-- unsaved draft can make ordinary window commands fail with E37. `q` discards
-- the draft without ceremony, so every other way out must be allowed to as well
-- rather than trapping the user in the float.

--- Assert the draft is genuinely unsaved, so these checks cannot pass vacuously.
local function assert_dirty()
  eq(vim.bo[editor_buf()].modified, true, 'draft is unsaved')
end

for _, cmd in ipairs({ 'quit', 'close' }) do
  check((':%s closes a float holding an unsaved draft'):format(cmd), function()
    local buf = fixture({ 'local x = 1' })
    edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
    type_lines({ 'unsaved' })
    assert_dirty()

    local ok, err = pcall(vim.cmd, cmd)
    eq(ok, true, ('%s failed: %s'):format(cmd, err))
    eq(edit.is_open(), false, 'float closed')
    eq(session.count(), 0, 'nothing created, as with q')
  end)
end

check('a closed float leaves no buffer behind to collide with the next one', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'unsaved' })
  vim.cmd('quit')

  -- Same tick: the buffer carries a fixed name, so a lingering corpse would
  -- make this raise E95 rather than merely leak.
  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  eq(edit.is_open(), true, 'editor reopened')
  edit.cancel()

  local found = 0
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):match('designate://edit$') then
      found = found + 1
    end
  end
  eq(found, 0, 'no editor buffers remain')
end)

check(':wq saves and takes only the float with it', function()
  local buf = fixture({ 'local x = 1' })
  vim.cmd('split')
  local before = #vim.api.nvim_list_wins()

  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'saved by wq' })
  local ok, err = pcall(vim.cmd, 'wq')
  eq(ok, true, ('wq failed: %s'):format(err))
  vim.wait(20)

  eq(edit.is_open(), false, 'float closed')
  eq(session.list(buf)[1].body, 'saved by wq', 'draft saved')
  -- The float must outlive its own write: if it closed inside the BufWriteCmd,
  -- the quit half of `:wq` would land on one of the user's windows instead.
  eq(#vim.api.nvim_list_wins(), before, 'no window of the user\'s was closed')
  vim.cmd('only')
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
