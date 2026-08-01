-- Headless spec: nvim --headless -u NONE -l tests/render_spec.lua

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
designate.setup({ float = true, recovery = { enabled = false } })

local session = require('designate.session')
local render = require('designate.render')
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

local ns = vim.api.nvim_create_namespace('designate.render')

local function marks(buf)
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

local function fixture(lines)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  render.refresh(buf)
  return buf
end

-- Decorations ----------------------------------------------------------------

check('an annotation places a highlight, a sign and virtual text', function()
  local buf = fixture({ 'local x = 1' })
  session.add(buf, { 0, 6, 0, 7 }, 'comment', { body = 'rename this' })

  local hl, sign, virt
  for _, m in ipairs(marks(buf)) do
    local d = m[4]
    if d.hl_group then hl = d end
    if d.sign_text then sign = d end
    if d.virt_text then virt = d end
  end
  eq(hl.hl_group, 'DesignateComment', 'highlight group')
  eq(hl.end_col, 7, 'highlight end')
  eq(sign ~= nil, true, 'sign placed')
  eq(virt.virt_text[1][1]:find('rename this', 1, true) ~= nil, true, 'virtual text body')
end)

check('each kind gets its own highlight group', function()
  local buf = fixture({ 'aaaa bbbb cccc dddd eeee' })
  local expected = {
    comment = 'DesignateComment',
    highlight = 'DesignateHighlight',
    insert = 'DesignateInsert',
    delete = 'DesignateDelete',
    substitute = 'DesignateSubstitute',
  }
  for i, kind in ipairs({ 'comment', 'highlight', 'insert', 'delete', 'substitute' }) do
    session.clear()
    session.add(buf, { 0, (i - 1) * 5, 0, (i - 1) * 5 + 4 }, kind, { body = 'x', replacement = 'y' })
    local found
    for _, m in ipairs(marks(buf)) do
      if m[4].hl_group then found = m[4].hl_group end
    end
    eq(found, expected[kind], kind .. ' highlight group')
  end
end)

check('sign text stays within two display cells for every default icon', function()
  local icons = designate.config.icons
  for kind, icon in pairs(icons) do
    if vim.api.nvim_strwidth(icon) > 2 then
      error(('icon for %s is %d cells wide'):format(kind, vim.api.nvim_strwidth(icon)))
    end
  end
  local buf = fixture({ 'abc' })
  session.add(buf, { 0, 0, 0, 3 }, 'substitute', { replacement = 'x' })
  for _, m in ipairs(marks(buf)) do
    if m[4].sign_text then
      -- Neovim pads sign_text to two cells; a byte-sliced multibyte icon would
      -- have produced invalid UTF-8 instead.
      eq(vim.fn.strchars(vim.trim(m[4].sign_text)), 1, 'sign is one whole character')
    end
  end
end)

check('virtual text is truncated to max_virt_width', function()
  local buf = fixture({ 'abc' })
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = string.rep('word ', 40) })
  for _, m in ipairs(marks(buf)) do
    if m[4].virt_text then
      local text = m[4].virt_text[1][1]
      eq(vim.api.nvim_strwidth(text) <= designate.config.max_virt_width + 6, true,
        'virtual text length')
      eq(text:sub(-3), '…', 'ellipsis appended')
    end
  end
end)

check('decorations follow the code as the buffer is edited', function()
  local buf = fixture({ 'one', 'two', 'three' })
  session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'on three' })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'new', 'lines' })
  render.refresh(buf)
  for _, m in ipairs(marks(buf)) do
    if m[4].hl_group then
      eq(m[2], 4, 'highlight row after inserting two lines above')
    end
  end
end)

check('removing an annotation removes its decorations', function()
  local buf = fixture({ 'abc' })
  local a = session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'x' })
  eq(#marks(buf) > 0, true, 'decorated')
  session.remove(a.id)
  eq(marks(buf), {}, 'decorations gone')
end)

check('clearing the session erases decorations from every buffer', function()
  local b1 = fixture({ 'abc' })
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'def' })
  session.add(b1, { 0, 0, 0, 3 }, 'comment', { body = 'one' })
  session.add(b2, { 0, 0, 0, 3 }, 'comment', { body = 'two' })
  eq(#marks(b1) > 0 and #marks(b2) > 0, true, 'both decorated')

  session.clear()
  eq(marks(b1), {}, 'first buffer cleared')
  eq(marks(b2), {}, 'second buffer cleared')
end)

-- Float ----------------------------------------------------------------------

local function float_win()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= '' then
      return win
    end
  end
  return nil
end

check('the float shows the body of the annotation under the cursor', function()
  local buf = fixture({ 'local function add(a, b)', '  return a + b' })
  session.add(buf, { 1, 9, 1, 14 }, 'substitute',
    { replacement = 'a - b', body = 'the sign is wrong' })

  vim.api.nvim_win_set_cursor(0, { 2, 10 })
  render.show_float(buf)

  local win = float_win()
  eq(win ~= nil, true, 'float opened')
  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
  eq(lines[1]:find('substitute', 1, true) ~= nil, true, 'kind in the header')
  eq(lines[2]:find('a - b', 1, true) ~= nil, true, 'replacement shown')
  eq(lines[3]:find('the sign is wrong', 1, true) ~= nil, true, 'body shown')
  render.close_float()
end)

check('the float lists every annotation under the cursor, innermost first', function()
  local buf = fixture({ 'aaaa bbbb cccc' })
  session.add(buf, { 0, 0, 0, 14 }, 'highlight', { body = 'outer' })
  session.add(buf, { 0, 5, 0, 9 }, 'comment', { body = 'inner' })

  vim.api.nvim_win_set_cursor(0, { 1, 6 })
  render.show_float(buf)
  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float_win()), 0, -1, false)
  local text = table.concat(lines, '\n')
  eq(text:find('inner', 1, true) < text:find('outer', 1, true), true, 'innermost first')
  render.close_float()
end)

check('no float opens away from an annotation', function()
  local buf = fixture({ 'abc def' })
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'x' })
  vim.api.nvim_win_set_cursor(0, { 1, 5 })
  render.show_float(buf)
  eq(float_win(), nil, 'no float')
end)

check('a long body is wrapped rather than truncated in the float', function()
  local buf = fixture({ 'abc' })
  local body = string.rep('word ', 60)
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = body })
  vim.api.nvim_win_set_cursor(0, { 1, 1 })
  render.show_float(buf)

  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float_win()), 0, -1, false)
  eq(#lines > 2, true, 'body wrapped across lines')
  local joined = table.concat(vim.list_slice(lines, 2), ' '):gsub('%s+', ' ')
  eq(vim.trim(joined), vim.trim(body), 'no words lost to wrapping')
  render.close_float()
end)

-- Panel windows --------------------------------------------------------------

check('opening a file when the panel is the only window keeps the panel', function()
  session.clear()
  vim.cmd('silent! only')
  panel.open()
  -- Close everything except the panel, the state that used to clobber it.
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if not name:match('designate://panel$') then
      vim.api.nvim_win_close(win, true)
    end
  end
  eq(#vim.api.nvim_list_wins(), 1, 'panel is the only window')

  eq(panel.focus_other_window(), true, 'obtained another window')
  eq(#vim.api.nvim_list_wins(), 2, 'a window was split off')
  eq(panel.is_open(), true, 'panel survived')
  panel.close()
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
