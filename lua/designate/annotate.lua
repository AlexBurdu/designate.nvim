-- Creating, editing and removing annotations, plus the keymaps that drive them.

local session = require('designate.session')
local edit = require('designate.edit')

local M = {}

local config = { editor = 'float' }

-- Kinds that propose replacement text rather than only commenting on a range.
local proposes_text = { insert = true, substitute = true }

local prompts = {
  comment    = 'Comment',
  highlight  = 'Note (optional)',
  insert     = 'Insert',
  delete     = 'Reason (optional)',
  substitute = 'Replace with',
}

--- Visual selection bounds as a 0-indexed, end-exclusive range.
---
--- Read `getpos('v')`/`getpos('.')` while still in visual mode: the `'<`/`'>`
--- marks are only updated when visual mode exits, and forcing them with a yank
--- clobbers a register and silently no-ops when already in normal mode.
local function visual_range()
  local mode = vim.fn.mode()
  local vpos = vim.fn.getpos('v')
  local cpos = vim.fn.getpos('.')
  local linewise = mode == 'V'

  if mode:match('^[vVsS]') or mode == '\22' or mode == '\19' then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)
  end

  local start_pos, end_pos = vpos, cpos
  if vpos[2] > cpos[2] or (vpos[2] == cpos[2] and vpos[3] > cpos[3]) then
    start_pos, end_pos = cpos, vpos
  end

  local srow, scol = start_pos[2] - 1, start_pos[3] - 1
  local erow, ecol = end_pos[2] - 1, end_pos[3]

  local end_line = vim.api.nvim_buf_get_lines(0, erow, erow + 1, false)[1] or ''
  if linewise then
    scol = 0
    ecol = #end_line
  else
    ecol = math.min(ecol, #end_line)
  end
  return { srow, scol, erow, ecol }
end

--- The current line as a 0-indexed, end-exclusive range.
local function line_range()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local line = vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1] or ''
  -- Skip leading indentation so the highlight tracks the code, not the margin.
  local indent = line:match('^%s*') or ''
  return { row, #indent, row, #line }
end

--- Prompt for text, then create an annotation of `kind` over `range`.
function M.create(kind, range)
  local buf = vim.api.nvim_get_current_buf()
  local optional = kind == 'highlight' or kind == 'delete'

  if config.editor == 'float' then
    edit.compose(buf, range, kind)
    return
  end

  vim.ui.input({ prompt = prompts[kind] .. ': ' }, function(input)
    if input == nil then
      return -- cancelled
    end
    input = vim.trim(input)
    if input == '' and not optional then
      return
    end

    local opts = {}
    if proposes_text[kind] then
      opts.replacement = input
    else
      opts.body = input
    end

    session.add(buf, range, kind, opts)
  end)
end

function M.create_at_line(kind)
  M.create(kind, line_range())
end

function M.create_from_selection(kind)
  M.create(kind, visual_range())
end

--- Annotation under the cursor, innermost first.
local function under_cursor()
  local buf = vim.api.nvim_get_current_buf()
  local pos = vim.api.nvim_win_get_cursor(0)
  return session.at(buf, pos[1] - 1, pos[2])[1]
end

function M.edit_under_cursor()
  local a = under_cursor()
  if not a then
    vim.notify('[designate] no annotation under cursor', vim.log.levels.WARN)
    return
  end
  if config.editor == 'float' then
    edit.edit(a)
    return
  end

  local field = proposes_text[a.kind] and 'replacement' or 'body'
  vim.ui.input({ prompt = prompts[a.kind] .. ': ', default = a[field] or '' }, function(input)
    if input == nil then
      return
    end
    session.update(a.id, { [field] = vim.trim(input) })
    -- Editing it in place is the user accepting where recovery re-anchored it.
    session.acknowledge(a.id)
  end)
end

function M.remove_under_cursor()
  local a = under_cursor()
  if not a then
    vim.notify('[designate] no annotation under cursor', vim.log.levels.WARN)
    return
  end
  session.remove(a.id)
end

function M.setup(cfg)
  config = cfg
end

function M.register_keymaps(cfg)
  local p = cfg.prefix
  local k = cfg.keys

  local kinds = {
    [k.comment] = 'comment',
    [k.highlight] = 'highlight',
    [k.insert] = 'insert',
    [k.delete] = 'delete',
    [k.substitute] = 'substitute',
  }

  for suffix, kind in pairs(kinds) do
    vim.keymap.set('n', p .. suffix, function()
      M.create_at_line(kind)
    end, { desc = 'Designate: ' .. kind })

    vim.keymap.set('v', p .. suffix, function()
      M.create_from_selection(kind)
    end, { desc = 'Designate: ' .. kind })
  end

  vim.keymap.set('n', p .. k.edit, M.edit_under_cursor, { desc = 'Designate: edit annotation' })
  vim.keymap.set('n', p .. k.remove, M.remove_under_cursor, { desc = 'Designate: remove annotation' })
end

return M
