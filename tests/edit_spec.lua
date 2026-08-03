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
-- `:q` refuses to abandon an unsaved draft, which only works if the buffer's
-- 'modified' flag tells the truth: loading a field into the buffer sets it, so
-- an untouched float would otherwise refuse to close before anything was typed.

local function dirty()
  return vim.bo[editor_buf()].modified
end

for _, cmd in ipairs({ 'quit', 'close' }) do
  check((':%s closes an untouched float'):format(cmd), function()
    local buf = fixture({ 'local x = 1' })
    edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
    eq(dirty(), false, 'nothing typed, so nothing to save')

    local ok, err = pcall(vim.cmd, cmd)
    eq(ok, true, ('%s failed: %s'):format(cmd, err))
    eq(edit.is_open(), false, 'float closed')
    eq(session.count(), 0, 'nothing created')
  end)
end

check(':q refuses to throw away a draft', function()
  local buf = fixture({ 'local x = 1' })
  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'worth keeping' })
  eq(dirty(), true, 'draft is unsaved')

  local ok = pcall(vim.cmd, 'quit')
  eq(ok, false, ':q was refused')
  eq(edit.is_open(), true, 'float still open with the draft in it')
  eq(vim.api.nvim_buf_get_lines(editor_buf(), 0, -1, false), { 'worth keeping' }, 'text intact')

  edit.cancel()
end)

check('q and :q! discard a draft on purpose', function()
  local buf = fixture({ 'local x = 1' })

  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'discarded' })
  edit.cancel() -- what `q` and `<C-c>` are bound to
  eq(edit.is_open(), false, 'q closed it despite the draft')

  edit.compose(buf, { 0, 0, 0, 5 }, 'comment')
  type_lines({ 'discarded' })
  local ok, err = pcall(vim.cmd, 'quit!')
  eq(ok, true, (':q! failed: %s'):format(err))
  eq(edit.is_open(), false, ':q! closed it')
  eq(session.count(), 0, 'nothing created either way')
end)

check('reopening an annotation and changing nothing closes on the first try', function()
  local buf = fixture({ 'local x = 1' })
  local a = session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'already written' })
  edit.edit(a)
  eq(dirty(), false, 'prefilled text is not a change')

  local ok, err = pcall(vim.cmd, 'quit')
  eq(ok, true, (':q failed: %s'):format(err))
  eq(session.get(a.id).body, 'already written', 'annotation untouched')
end)

check('an edit to the field that is swapped out still blocks the quit', function()
  local buf = fixture({ 'return a + b' })
  edit.compose(buf, { 0, 7, 0, 12 }, 'substitute')
  type_lines({ 'a - b' })
  edit.toggle_field()

  -- The note on screen is empty and unchanged, but the replacement behind it is
  -- real work; the buffer's own flag cannot see that.
  eq(dirty(), true, 'still holding unsaved work')
  eq(pcall(vim.cmd, 'quit'), false, ':q was refused')
  edit.cancel()
end)

check('Tab alone does not make a float look unsaved', function()
  local buf = fixture({ 'return a + b' })
  edit.compose(buf, { 0, 7, 0, 12 }, 'substitute')
  edit.toggle_field()
  edit.toggle_field()
  eq(dirty(), false, 'switching fields is not editing')
  local ok, err = pcall(vim.cmd, 'quit')
  eq(ok, true, (':q failed: %s'):format(err))
end)

check('taking an edit back makes the float closable again', function()
  local buf = fixture({ 'local x = 1' })
  local a = session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'original' })
  edit.edit(a)
  type_lines({ 'changed' })
  eq(dirty(), true, 'edited')

  type_lines({ 'original' })
  -- Undoing fires this for real; the API write above does not.
  vim.api.nvim_exec_autocmds('TextChanged', { buffer = editor_buf() })
  eq(dirty(), false, 'back to what it was')

  local ok, err = pcall(vim.cmd, 'quit')
  eq(ok, true, (':q failed: %s'):format(err))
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
