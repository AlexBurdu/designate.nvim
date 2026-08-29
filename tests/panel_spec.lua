-- Headless spec: nvim --headless -u NONE -l tests/panel_spec.lua

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

require('designate').setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local panel = require('designate.panel')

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

local function contains(lines, needle, what)
  for _, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      return
    end
  end
  error(('%s: no line containing %q in %s'):format(
    what or 'lines', needle, vim.inspect(lines)), 2)
end

local function panel_lines()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):match('designate://panel$') then
      return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
  error('panel buffer not found', 2)
end

--- Re-render synchronously: the panel coalesces session changes via
--- vim.schedule, which does not run on its own in a headless -l script.
local function settle()
  vim.wait(50, function() return false end)
  panel.refresh()
end

local function fixture(lines)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

check('panel opens, reports empty, and closes', function()
  session.clear()
  panel.open()
  eq(panel.is_open(), true, 'is_open after open')
  settle()
  contains(panel_lines(), 'No annotations', 'empty panel')
  panel.close()
  eq(panel.is_open(), false, 'is_open after close')
end)

check('toggle opens then closes', function()
  panel.toggle()
  eq(panel.is_open(), true, 'open after first toggle')
  panel.toggle()
  eq(panel.is_open(), false, 'closed after second toggle')
end)

check('panel lists annotations under a file heading, ordered by position', function()
  local buf = fixture({ 'local function add(a, b)', '  return a + b', 'end' })
  session.add(buf, { 1, 9, 1, 14 }, 'substitute', { replacement = 'a - b', body = 'wrong sign' })
  session.add(buf, { 0, 15, 0, 18 }, 'comment', { body = 'name it sum' })

  panel.open()
  settle()
  local lines = panel_lines()

  -- Heading, then the line-1 comment, then the line-2 substitution.
  local body = vim.tbl_filter(function(l) return l ~= '' end, lines)
  eq(body[1]:match('^%S') ~= nil, true, 'first line is a heading, not indented')
  contains({ body[2] }, 'name it sum', 'first annotation row')
  contains({ body[2] }, '1', 'first annotation line number')
  contains({ body[3] }, 'a - b — wrong sign', 'second annotation row')
  panel.close()
end)

check('panel refreshes when the session changes', function()
  local buf = fixture({ 'x = 1' })
  panel.open()
  settle()
  contains(panel_lines(), 'No annotations', 'panel starts empty')

  local a = session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'added later' })
  settle()
  contains(panel_lines(), 'added later', 'panel after add')

  session.update(a.id, { body = 'edited' })
  settle()
  contains(panel_lines(), 'edited', 'panel after update')

  session.remove(a.id)
  settle()
  contains(panel_lines(), 'No annotations', 'panel after remove')
  panel.close()
end)

check('panel line numbers track the code as the buffer is edited', function()
  local buf = fixture({ 'one', 'two', 'three' })
  session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'on three' })
  panel.open()
  settle()
  contains(panel_lines(), '   3', 'line number before edit')

  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'new', 'lines' })
  settle()
  contains(panel_lines(), '   5', 'line number after inserting above')
  panel.close()
end)

check('an annotation with no text falls back to its kind', function()
  local buf = fixture({ 'abc' })
  session.add(buf, { 0, 0, 0, 3 }, 'highlight', {})
  panel.open()
  settle()
  contains(panel_lines(), '(highlight)', 'kind fallback')
  panel.close()
end)

check('<CR> jumps to the annotated position', function()
  local buf = fixture({ 'one', 'two', 'three' })
  session.add(buf, { 2, 2, 2, 5 }, 'comment', { body = 'jump here' })
  panel.open()
  settle()

  -- Put the panel cursor on the annotation row (line 2: heading is line 1).
  local win
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match('designate://panel$') then
      win = w
    end
  end
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
  panel.jump(false)

  eq(vim.api.nvim_get_current_buf(), buf, 'jumped to the annotated buffer')
  eq(vim.api.nvim_win_get_cursor(0), { 3, 2 }, 'cursor at the annotation')
  panel.close()
end)

check('removing from the panel drops the annotation from the session', function()
  local buf = fixture({ 'one', 'two' })
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'doomed' })
  panel.open()
  settle()

  local win
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match('designate://panel$') then
      win = w
    end
  end
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
  panel.remove_current()

  eq(session.count(), 0, 'annotation removed')
  settle()
  contains(panel_lines(), 'No annotations', 'panel after removal')
  panel.close()
end)

check('panel groups annotations from multiple buffers', function()
  local b1 = fixture({ 'first buffer' })
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'second buffer' })
  session.register_target(b1, { source = 'buffers', path = 'alpha.lua' })
  session.register_target(b2, { source = 'buffers', path = 'beta.lua' })
  session.add(b1, { 0, 0, 0, 5 }, 'comment', { body = 'in alpha' })
  session.add(b2, { 0, 0, 0, 6 }, 'comment', { body = 'in beta' })

  panel.open()
  settle()
  local lines = panel_lines()
  contains(lines, 'alpha.lua', 'alpha heading')
  contains(lines, 'beta.lua', 'beta heading')
  contains(lines, 'in alpha', 'alpha annotation')
  contains(lines, 'in beta', 'beta annotation')
  panel.close()
end)

check('a wiped buffer keeps its heading and its line numbers', function()
  -- Shaped like a listing oil.nvim owns and cleans up as you navigate away.
  session.clear()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, 'oil:///tmp/listing/')
  vim.bo[buf].buftype = 'acwrite'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'first/', 'second/' })
  vim.api.nvim_win_set_buf(0, buf)
  session.add(buf, { 1, 0, 1, 7 }, 'comment', { body = 'a note on the second entry' })

  vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
  vim.api.nvim_buf_delete(buf, { force = true })

  panel.open()
  settle()
  local lines = panel_lines()
  contains(lines, 'oil:///tmp/listing/', 'heading names the listing, not [No Name]')
  contains(lines, 'a note on the second entry', 'annotation row')
  -- `~` is reserved for an annotation anchored to nothing. A closed buffer
  -- still knows which line its code sat on.
  contains(lines, '   2 ', 'line number, not the orphan marker')
  panel.close()
end)

check('an annotation anchored to nothing still shows the orphan marker', function()
  local buf = fixture({ 'x = 1' })
  session.register_target(buf, { source = 'buffers', path = 'orphan.lua' })
  session.restore(buf, nil, 'comment', { body = 'code is gone', status = 'orphaned' })

  panel.open()
  settle()
  contains(panel_lines(), '~', 'orphan marker')
  panel.close()
end)

-- Path style ------------------------------------------------------------------
--
-- `p` toggles it, and the statusline is the only place that says so, so it has
-- to hold both the style in force and the key that changes it.

local function panel_win()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match('designate://panel$') then
      return w
    end
  end
  error('panel window not found', 2)
end

check('the statusline names the path style and the key that toggles it', function()
  session.clear()
  session.path_style('relative')
  panel.open()
  settle()

  local status = vim.wo[panel_win()].statusline
  contains({ status }, 'relative paths', 'style in the statusline')
  contains({ status }, '(p)', 'toggle hint in the statusline')

  eq(panel.toggle_paths(), 'absolute', 'toggle returns the new style')
  contains({ vim.wo[panel_win()].statusline }, 'absolute paths', 'statusline after the toggle')

  panel.toggle_paths()
  contains({ vim.wo[panel_win()].statusline }, 'relative paths', 'statusline toggles back')
  panel.close()
end)

check('the changelist keeps its annotation counts in either path style', function()
  session.clear()
  session.path_style('relative')

  -- Under the cwd, or `:.` would give back the absolute path and the two
  -- styles would be the same string — exactly the case that proves nothing.
  local rel = 'designate-panel-spec.tmp.lua'
  local path = vim.fn.getcwd() .. '/' .. rel
  vim.fn.writefile({ 'local x = 1' }, path)
  vim.cmd('edit ' .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 0, 0, 5 }, 'comment', { body = 'counted' })

  local done = false
  require('designate').review('buffers', nil, function() done = true end)
  vim.wait(200, function() return done end)
  eq(done, true, 'the buffers source resolved')

  panel.open()
  panel.set_mode('changelist')
  settle()
  contains(panel_lines(), rel .. ' (1)', 'count under the relative style')

  -- The row is named by one rule and counted by another only if we let them
  -- drift; absolute paths are where that would show up first.
  panel.toggle_paths()
  settle()
  contains(panel_lines(), path .. ' (1)', 'the row is absolute and still counted')

  panel.set_mode('annotations')
  session.path_style('relative')
  panel.close()
  vim.fn.delete(path)
end)

check('the panel resizes like any other split, and pins only when asked', function()
  session.clear()
  vim.o.equalalways = true

  -- The default: an ordinary vertical split.
  panel.open()
  local win = panel_win()
  local opened = vim.api.nvim_win_get_width(win)
  vim.cmd('wincmd =')
  eq(vim.api.nvim_win_get_width(win) ~= opened, true, '<C-w>= equalizes the panel')
  vim.api.nvim_set_current_win(win)
  vim.cmd('vertical resize 61')
  eq(vim.api.nvim_win_get_width(win), 61, 'and explicit resizing works too')
  panel.close()

  require('designate').setup({
    float = false,
    recovery = { enabled = false },
    panel = { fixed_width = true },
  })
  panel.open()
  win = panel_win()
  local pinned = vim.api.nvim_win_get_width(win)
  vim.cmd('wincmd =')
  eq(vim.api.nvim_win_get_width(win), pinned, 'pinned, it ignores <C-w>=')
  panel.close()

  require('designate').setup({ float = false, recovery = { enabled = false } })
end)


print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
