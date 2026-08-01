-- Panel: a side split listing every annotation in the session, grouped by file.
--
-- The panel is a pure view. It holds no annotation state of its own — only a
-- line-number-to-id map rebuilt on every render — and re-renders whenever the
-- session changes.

local session = require('designate.session')
local render = require('designate.render')

local M = {}

local ns = vim.api.nvim_create_namespace('designate.panel')

local state = {
  win = nil,
  buf = nil,
  line_map = {}, -- panel line (1-indexed) -> annotation id
}

local config

local hl_for = {
  comment    = 'DesignateComment',
  highlight  = 'DesignateHighlight',
  insert     = 'DesignateInsert',
  delete     = 'DesignateDelete',
  substitute = 'DesignateSubstitute',
}

function M.is_open()
  return state.win ~= nil and vim.api.nvim_win_is_valid(state.win)
end

local function display_path(buf)
  local target = session.target(buf)
  if target and target.path and target.path ~= '' then
    return target.path
  end
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= '' and vim.fn.fnamemodify(name, ':.') or ('[buffer %d]'):format(buf)
end

--- Build the panel's lines plus the highlights and line map that go with them.
local function build()
  local lines, marks, map = {}, {}, {}
  local total = 0

  for _, buf in ipairs(session.buffers()) do
    local annotations = session.list(buf)
    if #annotations > 0 then
      if #lines > 0 then
        table.insert(lines, '')
      end
      table.insert(lines, display_path(buf))
      marks[#lines] = { group = 'Directory', col = 0, end_col = #lines[#lines] }

      for _, a in ipairs(annotations) do
        local srow = session.position(a)
        local icon = config.icons[a.kind] or config.icons.comment
        local lnum = srow and (srow + 1) or nil
        local text = render.summary(a)
        if text == '' then
          text = '(' .. a.kind .. ')'
        end

        local prefix = ('  %s %s  '):format(lnum and ('%4d'):format(lnum) or '   ~', icon)
        table.insert(lines, prefix .. text)
        map[#lines] = a.id
        marks[#lines] = {
          group = srow and (hl_for[a.kind] or 'DesignateComment') or 'DesignateOrphan',
          col = 0,
          end_col = #prefix,
        }
        total = total + 1
      end
    end
  end

  if #lines == 0 then
    lines = { 'No annotations in this session.' }
    marks[1] = { group = 'Comment', col = 0, end_col = #lines[1] }
  end

  return lines, marks, map, total
end

function M.refresh()
  if not M.is_open() then
    return
  end

  local lines, marks, map, total = build()
  state.line_map = map

  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  for lnum, m in pairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, state.buf, ns, lnum - 1, m.col, {
      end_col = m.end_col,
      hl_group = m.group,
    })
  end

  if vim.api.nvim_win_is_valid(state.win) then
    vim.wo[state.win].statusline = ('  designate — %d annotation(s)'):format(total)
  end
end

--- The annotation on the panel's current line, if any.
local function current()
  if not M.is_open() then
    return nil
  end
  local lnum = vim.api.nvim_win_get_cursor(state.win)[1]
  local id = state.line_map[lnum]
  return id and session.get(id) or nil
end

--- Jump to an annotation's buffer and position. `stay` keeps focus in the panel.
function M.jump(stay)
  local a = current()
  if not a then
    return
  end
  local srow, scol = session.position(a)
  if not srow then
    vim.notify('[designate] annotation is orphaned; nothing to jump to', vim.log.levels.WARN)
    return
  end
  if not vim.api.nvim_buf_is_valid(a.buf) then
    return
  end

  -- Reuse any window already showing the buffer; otherwise take the window the
  -- panel was opened from, falling back to any non-panel window.
  local target_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if win ~= state.win and vim.api.nvim_win_get_buf(win) == a.buf then
      target_win = win
      break
    end
  end
  if not target_win then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if win ~= state.win then
        target_win = win
        break
      end
    end
  end
  if not target_win then
    return
  end

  vim.api.nvim_win_set_buf(target_win, a.buf)
  vim.api.nvim_win_set_cursor(target_win, { srow + 1, scol })
  vim.api.nvim_set_current_win(target_win)
  vim.cmd('normal! zz')

  if stay and M.is_open() then
    vim.api.nvim_set_current_win(state.win)
  end
end

function M.remove_current()
  local a = current()
  if a then
    session.remove(a.id)
  end
end

function M.edit_current()
  local a = current()
  if not a then
    return
  end
  -- Editing happens where the annotation lives, so the user sees its context.
  M.jump(false)
  require('designate.annotate').edit_under_cursor()
end

local function setup_keymaps(buf)
  local map = function(lhs, fn, desc)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map('<CR>', function() M.jump(false) end, 'Designate: jump to annotation')
  map('o', function() M.jump(true) end, 'Designate: preview annotation')
  map('e', M.edit_current, 'Designate: edit annotation')
  map('d', M.remove_current, 'Designate: remove annotation')
  map('x', M.remove_current, 'Designate: remove annotation')
  map('R', M.refresh, 'Designate: refresh panel')
  map('q', M.close, 'Designate: close panel')
end

function M.open()
  if M.is_open() then
    vim.api.nvim_set_current_win(state.win)
    return
  end

  local prev = vim.api.nvim_get_current_win()

  vim.cmd(('%s vsplit'):format(config.panel.position == 'left' and 'topleft' or 'botright'))
  state.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(state.win, config.panel.width)

  state.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(state.win, state.buf)

  vim.bo[state.buf].buftype = 'nofile'
  vim.bo[state.buf].bufhidden = 'wipe'
  vim.bo[state.buf].swapfile = false
  vim.bo[state.buf].filetype = 'designate'
  vim.bo[state.buf].modifiable = false
  vim.api.nvim_buf_set_name(state.buf, 'designate://panel')

  vim.wo[state.win].number = false
  vim.wo[state.win].relativenumber = false
  vim.wo[state.win].signcolumn = 'no'
  vim.wo[state.win].wrap = false
  vim.wo[state.win].cursorline = true
  vim.wo[state.win].winfixwidth = true

  setup_keymaps(state.buf)

  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(state.win),
    once = true,
    callback = function()
      state.win, state.buf, state.line_map = nil, nil, {}
    end,
  })

  M.refresh()

  if not config.panel.focus then
    vim.api.nvim_set_current_win(prev)
  end
end

function M.close()
  if M.is_open() then
    vim.api.nvim_win_close(state.win, true)
  end
  state.win, state.buf, state.line_map = nil, nil, {}
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

function M.setup(cfg)
  config = cfg
  session.on_change(function()
    -- Coalesce bursts of mutations into one repaint.
    vim.schedule(M.refresh)
  end)
end

return M
