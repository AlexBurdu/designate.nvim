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
  -- 'annotations' lists what you have written; 'changelist' lists the files of
  -- the changelist under review. <Tab> switches between them.
  mode = 'annotations',
  line_map = {}, -- panel line (1-indexed) -> annotation id or item path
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

-- One rule for every path the user sees or harvests, so the panel and the sink
-- never disagree about what a file is called.
local display_path = session.display_path

--- The path to show for a changelist item. An item over a live buffer follows
--- the path style like everything else; content a source fetched has no local
--- path at all and keeps the name the source gave it.
local function item_path(item)
  if item.buf and vim.api.nvim_buf_is_valid(item.buf) then
    return display_path(item.buf)
  end
  return item.path
end

local status_hl = {
  added = 'DesignateInsert',
  deleted = 'DesignateDelete',
  renamed = 'DesignateSubstitute',
  copied = 'DesignateSubstitute',
}

--- Build the file list of the changelist under review.
local function build_changelist()
  local current = require('designate.source').current()
  if not current then
    return { 'No changelist under review.', '', 'Start one with :DesignateReview' },
      { [1] = { group = 'Comment', col = 0, end_col = 26 } }, {}, 0
  end

  local lines, marks, map = {}, {}, {}

  table.insert(lines, current.changelist.title or tostring(current.changelist.id))
  marks[1] = { group = 'Directory', col = 0, end_col = #lines[1] }

  -- How many annotations each path already carries, so reviewed files are
  -- visible at a glance.
  local counts = {}
  for _, a in ipairs(session.all()) do
    local path = display_path(a.buf, a.file)
    counts[path] = (counts[path] or 0) + 1
  end

  for _, item in ipairs(current.items) do
    -- Counted by the same rule the row is named by, or the two would stop
    -- agreeing the moment the path style changed.
    local path = item_path(item)
    local n = counts[path]
    local row = ('  %s%s'):format(path, n and (' (%d)'):format(n) or '')
    table.insert(lines, row)
    -- The map keeps the source's own path: that is the key `open_path` needs,
    -- whatever the row happens to be labelled.
    map[#lines] = { path = item.path }
    marks[#lines] = {
      group = status_hl[item.status] or 'Normal',
      col = 0,
      end_col = 2 + #path,
    }
  end

  if #current.items == 0 then
    table.insert(lines, '  (no files)')
    marks[#lines] = { group = 'Comment', col = 0, end_col = #lines[#lines] }
  end

  return lines, marks, map, #current.items
end

--- Build the panel's lines plus the highlights and line map that go with them.
local function build_annotations()
  local lines, marks, map = {}, {}, {}
  local total = 0

  for _, buf in ipairs(session.buffers()) do
    local annotations = session.list(buf)
    if #annotations > 0 then
      if #lines > 0 then
        table.insert(lines, '')
      end
      -- Named from what the annotations recorded, not from the buffer: a
      -- wiped buffer has no name to give, and heading a group `[No Name]` puts
      -- comments on unrelated files under one meaningless label.
      table.insert(lines, display_path(buf, annotations[1].file))
      marks[#lines] = { group = 'Directory', col = 0, end_col = #lines[#lines] }

      for _, a in ipairs(annotations) do
        -- `~` and the orphan colour are reserved for an annotation with no
        -- position at all; a closed buffer still knows where its code sat.
        local srow = session.known_position(a)
        local icon = config.icons[a.kind] or config.icons.comment
        local lnum = srow and (srow + 1) or nil
        local text = render.summary(a)
        if text == '' then
          text = '(' .. a.kind .. ')'
        end
        -- Recovery re-anchored this by searching for its text, so say so: the
        -- line it landed on is a good guess, not a fact.
        if a.status == 'moved' then
          text = text .. '  (moved)'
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

local function build()
  if state.mode == 'changelist' then
    return build_changelist()
  end
  return build_annotations()
end

function M.refresh()
  if not M.is_open() then
    return
  end
  -- The panel window can survive its buffer being wiped from under it; treat
  -- that as closed rather than writing to an invalid buffer.
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    state.win, state.buf, state.line_map = nil, nil, {}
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
    local count = state.mode == 'changelist'
      and ('%d file(s)'):format(total)
      or ('%d annotation(s)'):format(total)
    -- Which way paths are being shown is a mode the panel is in, and `p` is the
    -- only thing that says it can be changed, so both go in the statusline where
    -- no amount of scrolling can take them away. `%<` truncates the count first:
    -- of the two, the mode is the part you cannot work out by looking.
    vim.wo[state.win].statusline =
      ('%%<  designate — %s%%=%s paths (p) '):format(count, session.path_style())
  end
end

--- Whatever the panel's cursor line refers to: an annotation in annotations
--- mode, a `{ path = ... }` entry in changelist mode, or nil.
local function current_row()
  if not M.is_open() then
    return nil
  end
  local lnum = vim.api.nvim_win_get_cursor(state.win)[1]
  return state.line_map[lnum]
end

--- The annotation on the panel's current line, if any.
local function current()
  local row = current_row()
  if type(row) ~= 'number' then
    return nil
  end
  return session.get(row)
end

function M.set_mode(mode)
  state.mode = mode
  M.refresh()
end

function M.toggle_mode()
  M.set_mode(state.mode == 'changelist' and 'annotations' or 'changelist')
end

--- Open the panel showing the changelist under review.
function M.show_changelist()
  state.mode = 'changelist'
  M.open()
  M.refresh()
end

--- Focus a window that is not the panel, opening one if the panel is the only
--- window left. Without this, content would load into the panel window itself
--- and destroy the panel. Returns false if no window could be obtained.
function M.focus_other_window()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if win ~= state.win then
      vim.api.nvim_set_current_win(win)
      return true
    end
  end

  if not M.is_open() then
    return true -- no panel to protect; the current window is fine
  end

  -- The panel is the only window: split off a new one for the content.
  local side = config.panel.position == 'left' and 'rightbelow' or 'leftabove'
  vim.cmd(('%s vsplit'):format(side))
  vim.cmd('enew')
  return vim.api.nvim_get_current_win() ~= state.win
end

--- Act on the panel's cursor line: open a file in changelist mode, jump to an
--- annotation in annotations mode.
function M.select(stay)
  local row = current_row()
  if type(row) == 'table' and row.path then
    local panel_win = state.win
    if not M.focus_other_window() then
      return
    end
    require('designate.source').open_path(row.path)
    if stay and M.is_open() then
      vim.api.nvim_set_current_win(panel_win)
    end
    return
  end
  M.jump(stay)
end

--- Jump to an annotation's buffer and position. `stay` keeps focus in the panel.
function M.jump(stay)
  local a = current()
  if not a then
    return
  end
  local srow, scol = session.position(a)
  if not srow or not vim.api.nvim_buf_is_valid(a.buf) then
    -- Two different dead ends, and telling the user the wrong one sends them
    -- looking for code that is still exactly where they left it.
    vim.notify(session.known_position(a)
      and '[designate] annotation\'s buffer is closed; nothing to jump to'
      or '[designate] annotation is orphaned; nothing to jump to', vim.log.levels.WARN)
    return
  end

  -- Reuse any window already showing the buffer, otherwise take any window
  -- that is not the panel — splitting one off if the panel is all that is left.
  local target_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if win ~= state.win and vim.api.nvim_win_get_buf(win) == a.buf then
      target_win = win
      break
    end
  end
  if not target_win then
    if not M.focus_other_window() then
      return
    end
    target_win = vim.api.nvim_get_current_win()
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

--- Swap every displayed path between cwd-relative and absolute.
function M.toggle_paths()
  local style = session.path_style() == 'relative' and 'absolute' or 'relative'
  session.path_style(style)
  M.refresh()
  return style
end

local function setup_keymaps(buf)
  local map = function(lhs, fn, desc)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map('<CR>', function() M.select(false) end, 'Designate: open panel entry')
  map('o', function() M.select(true) end, 'Designate: preview panel entry')
  map('<Tab>', M.toggle_mode, 'Designate: switch panel mode')
  map('e', M.edit_current, 'Designate: edit annotation')
  map('d', M.remove_current, 'Designate: remove annotation')
  map('x', M.remove_current, 'Designate: remove annotation')
  map('p', M.toggle_paths, 'Designate: toggle relative/absolute paths')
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
  -- A split you cannot resize is a split that is broken as far as anyone using
  -- it is concerned, so the panel is left resizable and only pins its width
  -- when asked. `width` still decides what it opens at.
  vim.wo[state.win].winfixwidth = config.panel.fixed_width == true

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

local subscribed = false

function M.setup(cfg)
  config = cfg
  -- setup() may be called again when a config is reloaded; subscribe only once
  -- so the panel does not repaint N times per change.
  if not subscribed then
    subscribed = true
    session.on_change(function()
      -- Coalesce bursts of mutations into one repaint.
      vim.schedule(M.refresh)
    end)
  end
end

return M
