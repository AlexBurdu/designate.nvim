-- Rendering: derived entirely from the session. Nothing here is state.
--
-- Decorations live in their own namespace so they can be cleared and rebuilt
-- wholesale on every change without touching the anchor extmarks that define
-- where annotations actually are.

local session = require('designate.session')

local M = {}

local ns = vim.api.nvim_create_namespace('designate.render')

-- Colors derive from standard groups so they travel across colorschemes, and
-- every group is `default = true` so users can override them freely.
local groups = {
  { name = 'DesignateComment',    fg = 'DiagnosticInfo',  bg = 'DiffChange', italic = true },
  { name = 'DesignateHighlight',  fg = 'DiagnosticWarn',  bg = 'DiffChange' },
  { name = 'DesignateInsert',     fg = 'DiagnosticOk',    bg = 'DiffAdd',    bold = true },
  { name = 'DesignateDelete',     fg = 'DiagnosticError', bg = 'DiffDelete', strikethrough = true },
  { name = 'DesignateSubstitute', fg = 'DiagnosticOk',    bg = 'DiffAdd',    bold = true },
  { name = 'DesignateVirtText',   fg = 'Comment',                            italic = true },
  { name = 'DesignateOrphan',     fg = 'DiagnosticWarn',                     italic = true },
}

local hl_for = {
  comment    = 'DesignateComment',
  highlight  = 'DesignateHighlight',
  insert     = 'DesignateInsert',
  delete     = 'DesignateDelete',
  substitute = 'DesignateSubstitute',
}

local function resolve(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

function M.define_highlights()
  for _, g in ipairs(groups) do
    local opts = { default = true }
    if g.fg then
      opts.fg = resolve(g.fg).fg
    end
    if g.bg then
      local src = resolve(g.bg)
      opts.bg = src.bg or src.fg
    end
    opts.bold = g.bold
    opts.italic = g.italic
    opts.strikethrough = g.strikethrough
    vim.api.nvim_set_hl(0, g.name, opts)
  end
end

-- Word-wrap `text` to `width`, indenting continuation lines under the prefix.
local function wrap(prefix, text, width)
  local first = prefix .. text
  if vim.api.nvim_strwidth(first) <= width then
    return { first }
  end
  local cont = string.rep(' ', vim.api.nvim_strwidth(prefix))
  local out, line = {}, prefix
  local start = prefix
  for word in text:gmatch('%S+') do
    local sep = (line == start) and '' or ' '
    local candidate = line .. sep .. word
    if vim.api.nvim_strwidth(candidate) > width and line ~= start then
      table.insert(out, line)
      start = cont
      line = cont .. word
    else
      line = candidate
    end
  end
  if #line > 0 then
    table.insert(out, line)
  end
  return out
end

-- Kinds that propose replacement text rather than only commenting on a range.
local proposes_text = { insert = true, substitute = true }

--- One-line summary used for virtual text and the panel.
function M.summary(annotation)
  local body = annotation.body or ''
  local text = body
  if proposes_text[annotation.kind] then
    text = annotation.replacement or ''
    if body ~= '' then
      text = text ~= '' and (text .. ' — ' .. body) or body
    end
  end
  return (text:gsub('%s*\n%s*', ' '))
end

-- `sign_text` must be one or two display cells; icons are multibyte, so cut by
-- character rather than by byte.
local function sign_cell(icon)
  if vim.api.nvim_strwidth(icon) <= 2 then
    return icon
  end
  return vim.fn.strcharpart(icon, 0, 1)
end

local config

function M.setup(cfg)
  config = cfg
  M.define_highlights()

  local augroup = vim.api.nvim_create_augroup('DesignateRender', { clear = true })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = augroup,
    callback = function()
      M.define_highlights()
      M.refresh_all()
    end,
  })

  -- Decorations are placed by byte position, so they must be rebuilt whenever
  -- the text moves underneath them.
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'InsertLeave' }, {
    group = augroup,
    callback = function(ev)
      if session.count() > 0 then
        M.refresh(ev.buf)
      end
    end,
  })

  if config.float then
    vim.api.nvim_create_autocmd('CursorHold', {
      group = augroup,
      callback = function(ev)
        M.show_float(ev.buf)
      end,
    })
  end

  -- setup() may be called again when a config is reloaded; subscribe only once
  -- so a single change does not trigger N redraws.
  if not M.subscribed then
    M.subscribed = true
    session.on_change(function(buf)
      if buf then
        M.refresh(buf)
      else
        M.refresh_all()
      end
    end)
  end
end

-- Buffers currently carrying decorations. Tracked because a buffer whose last
-- annotation has just gone still needs its decorations cleared, and by then the
-- session no longer lists it.
local decorated = {}

function M.refresh(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    decorated[buf] = nil
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local annotations = session.list(buf)
  decorated[buf] = #annotations > 0 or nil

  local line_count = vim.api.nvim_buf_line_count(buf)

  for _, a in ipairs(annotations) do
    local srow, scol, erow, ecol = session.position(a)
    if srow and srow < line_count then
      local group = hl_for[a.kind] or 'DesignateComment'
      local icon = config.icons[a.kind] or config.icons.comment

      -- Range highlight + gutter sign on the opening line.
      vim.api.nvim_buf_set_extmark(buf, ns, srow, scol, {
        end_row = math.min(erow, line_count - 1),
        end_col = ecol,
        hl_group = group,
        sign_text = config.signs and sign_cell(icon) or nil,
        sign_hl_group = config.signs and group or nil,
      })

      -- End-of-line virtual text on the closing line.
      if config.virt_text then
        local text = M.summary(a)
        if text ~= '' then
          if vim.api.nvim_strwidth(text) > config.max_virt_width then
            text = vim.fn.strcharpart(text, 0, config.max_virt_width) .. '…'
          end
          local row = math.min(erow, line_count - 1)
          vim.api.nvim_buf_set_extmark(buf, ns, row, 0, {
            virt_text = { { '  ' .. icon .. ' ' .. text, 'DesignateVirtText' } },
            virt_text_pos = 'eol',
            hl_mode = 'combine',
          })
        end
      end
    end
  end
end

function M.refresh_all()
  local seen = {}
  for _, buf in ipairs(session.buffers()) do
    seen[buf] = true
  end
  -- Include buffers that were decorated but no longer hold annotations, so a
  -- global change such as :DesignateClear actually erases what is on screen.
  for buf in pairs(decorated) do
    seen[buf] = true
  end
  for buf in pairs(seen) do
    M.refresh(buf)
  end
end

-- Floating preview -----------------------------------------------------------

local float_win, float_buf

function M.close_float()
  if float_win and vim.api.nvim_win_is_valid(float_win) then
    vim.api.nvim_win_close(float_win, true)
  end
  float_win, float_buf = nil, nil
end

--- Show the full body of any annotation under the cursor. Hand-rolled rather
--- than using the LSP float helpers so the behaviour does not shift with
--- unrelated LSP configuration.
function M.show_float(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if vim.api.nvim_win_get_buf(0) ~= buf then
    return
  end
  M.close_float()

  local pos = vim.api.nvim_win_get_cursor(0)
  local hits = session.at(buf, pos[1] - 1, pos[2])
  if #hits == 0 then
    return
  end

  local width = math.min(math.floor(vim.o.columns * 0.6), 72)
  local lines, highlights = {}, {}
  for i, a in ipairs(hits) do
    if i > 1 then
      table.insert(lines, '')
    end
    local icon = config.icons[a.kind] or config.icons.comment
    local header = ('%s %s'):format(icon, a.kind)
    if a.status == 'moved' then
      header = header .. '  (moved — re-anchored after recovery)'
    end
    table.insert(lines, header)
    highlights[#lines] = hl_for[a.kind] or 'DesignateComment'

    if a.replacement and a.replacement ~= '' then
      for _, l in ipairs(wrap('  → ', a.replacement, width - 2)) do
        table.insert(lines, l)
      end
    end
    if a.body and a.body ~= '' then
      for _, chunk in ipairs(vim.split(a.body, '\n', { plain = true })) do
        for _, l in ipairs(wrap('  ', chunk, width - 2)) do
          table.insert(lines, l)
        end
      end
    end
  end

  float_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(float_buf, 0, -1, false, lines)
  vim.bo[float_buf].modifiable = false
  vim.bo[float_buf].bufhidden = 'wipe'

  for lnum, group in pairs(highlights) do
    vim.api.nvim_buf_set_extmark(float_buf, ns, lnum - 1, 0, {
      end_row = lnum - 1,
      end_col = #lines[lnum],
      hl_group = group,
    })
  end

  local height = math.min(#lines, math.floor(vim.o.lines * 0.4))
  float_win = vim.api.nvim_open_win(float_buf, false, {
    relative = 'cursor',
    row = 1,
    col = 0,
    width = width,
    height = math.max(height, 1),
    style = 'minimal',
    border = 'rounded',
    focusable = false,
  })

  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'BufLeave', 'InsertEnter' }, {
    once = true,
    callback = function()
      M.close_float()
    end,
  })
end

return M
