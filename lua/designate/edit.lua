-- Floating editor for annotation text.
--
-- `vim.ui.input` is fine for a one-liner but cannot hold a paragraph or a
-- multi-line code proposal, so bodies are edited in a real scratch buffer.
--
-- Kinds that propose text carry two fields — the proposed code and an optional
-- note about it. Rather than inventing a delimiter that could collide with the
-- content, the float edits one field at a time and `<Tab>` switches between
-- them, which also lets each field carry the right filetype: the proposal is
-- highlighted as source, the note as markdown.

local session = require('designate.session')

local M = {}

-- Kinds that propose replacement text rather than only commenting on a range.
local proposes_text = { insert = true, substitute = true }

local labels = {
  body = 'note',
  replacement = 'replacement',
}

local state = {
  win = nil,
  buf = nil,
  draft = nil,       -- { body = string, replacement = string }
  field = nil,       -- which field the buffer currently holds
  kind = nil,
  source_ft = nil,   -- filetype of the annotated buffer, for the proposal
  on_save = nil,
}

--- The field a kind opens on, and the one `<Tab>` switches to (nil if single).
local function fields_for(kind)
  if proposes_text[kind] then
    return 'replacement', 'body'
  end
  return 'body', nil
end

function M.is_open()
  return state.win ~= nil and vim.api.nvim_win_is_valid(state.win)
end

local function filetype_for(field)
  if field == 'replacement' and state.source_ft and state.source_ft ~= '' then
    return state.source_ft
  end
  return 'markdown'
end

local function title()
  local primary, secondary = fields_for(state.kind)
  local t = (' %s — %s '):format(state.kind, labels[state.field])
  if secondary then
    local other = state.field == primary and secondary or primary
    t = t .. ('(<Tab> %s) '):format(labels[other])
  end
  return t
end

--- Copy the buffer's current contents into the draft.
local function capture()
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(state.buf, 0, -1, false)
  state.draft[state.field] = vim.trim(table.concat(lines, '\n'))
end

--- Load `field` from the draft into the buffer.
local function load_field(field)
  state.field = field
  local text = state.draft[field] or ''
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
  vim.bo[state.buf].filetype = filetype_for(field)
  if M.is_open() then
    vim.api.nvim_win_set_config(state.win, { title = title(), title_pos = 'center' })
  end
end

function M.toggle_field()
  local primary, secondary = fields_for(state.kind)
  if not secondary then
    return
  end
  capture()
  load_field(state.field == primary and secondary or primary)
end

function M.cancel()
  local win, buf = state.win, state.buf
  state.win, state.buf, state.draft, state.field, state.on_save = nil, nil, nil, nil, nil
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  -- The buffer does not wipe itself on close (see `open`), so retire it here,
  -- outside the `WinClosed` callback where deleting it would be refused.
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

--- @param opts table|nil `{ defer_close = boolean }` — see the `BufWriteCmd` below.
function M.save(opts)
  capture()
  local draft, on_save = state.draft, state.on_save
  if opts and opts.defer_close then
    vim.bo[state.buf].modified = false
    vim.schedule(M.cancel)
  else
    M.cancel()
  end
  if on_save then
    on_save(draft)
  end
end

local function setup_keymaps(buf)
  local map = function(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map({ 'n', 'i' }, '<C-s>', function()
    vim.cmd('stopinsert')
    M.save()
  end, 'Designate: save annotation')
  map('n', 'q', M.cancel, 'Designate: discard changes')
  map({ 'n', 'i' }, '<C-c>', M.cancel, 'Designate: discard changes')
  map({ 'n', 'i' }, '<Tab>', M.toggle_field, 'Designate: switch field')

  -- `:w` saves, so muscle memory works and no swap/write is ever attempted.
  -- The float is closed a tick later rather than here: `:wq` runs its quit the
  -- moment this returns, and with the float already gone that quit would take
  -- one of the user's own windows with it.
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = buf,
    callback = function()
      M.save({ defer_close = true })
    end,
  })
end

--- Open the editor.
--- @param opts table `{ kind, draft, source_ft, on_save }`
local function open(opts)
  if M.is_open() then
    M.cancel()
  end

  state.kind = opts.kind
  state.draft = { body = opts.draft.body or '', replacement = opts.draft.replacement or '' }
  state.source_ft = opts.source_ft
  state.on_save = opts.on_save

  state.buf = vim.api.nvim_create_buf(false, true)
  -- Not 'wipe': wiping a modified buffer is exactly what raises E37, so with
  -- an unsaved draft every ordinary way out of the float — `:q`, `:close`,
  -- `<C-w>c`, a quit mapping — fails, and nothing points at `q` as the escape.
  -- Since `q` already discards the draft without ceremony, the flag guards
  -- nothing here. Hide instead, and delete the buffer ourselves on close.
  vim.bo[state.buf].bufhidden = 'hide'
  vim.bo[state.buf].swapfile = false
  vim.bo[state.buf].buftype = 'acwrite'
  vim.api.nvim_buf_set_name(state.buf, 'designate://edit')

  local width = math.min(math.max(math.floor(vim.o.columns * 0.5), 40), 90)
  local height = math.min(math.max(math.floor(vim.o.lines * 0.25), 5), 20)

  state.win = vim.api.nvim_open_win(state.buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
    col = math.floor((vim.o.columns - width) / 2),
    style = 'minimal',
    border = 'rounded',
    title = ' ',
    title_pos = 'center',
  })

  vim.wo[state.win].wrap = true
  vim.wo[state.win].linebreak = true
  vim.wo[state.win].number = false
  vim.wo[state.win].signcolumn = 'no'

  local primary = fields_for(state.kind)
  load_field(primary)

  setup_keymaps(state.buf)

  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(state.win),
    once = true,
    callback = function()
      -- The window can also be closed out from under us by `:q`, `:close` or a
      -- layout change, which must leave no half-open editor and no orphaned
      -- buffer behind.
      local dead = state.buf
      state.win, state.buf, state.draft, state.field, state.on_save = nil, nil, nil, nil, nil
      -- Immediately, not on the next tick: the buffer holds a fixed name, and
      -- reopening the editor in the same tick would collide with a corpse.
      -- Deleting from inside `WinClosed` can be refused, so fall back.
      if dead and not pcall(vim.api.nvim_buf_delete, dead, { force = true }) then
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(dead) then
            vim.api.nvim_buf_delete(dead, { force = true })
          end
        end)
      end
    end,
  })

  -- Start at the end of existing text, in insert mode when there is none yet.
  local last = vim.api.nvim_buf_line_count(state.buf)
  vim.api.nvim_win_set_cursor(state.win, { last, #(vim.api.nvim_buf_get_lines(
    state.buf, last - 1, last, false)[1] or '') })
  if state.draft[primary] == '' then
    vim.cmd('startinsert!')
  end
end

M.open = open

--- Compose a new annotation over `range` in `buf`, creating it on save.
function M.compose(buf, range, kind)
  local optional = kind == 'highlight' or kind == 'delete'
  open({
    kind = kind,
    draft = {},
    source_ft = vim.bo[buf].filetype,
    on_save = function(draft)
      local has_text = (draft.body ~= '' or draft.replacement ~= '')
      if not has_text and not optional then
        return -- nothing written and this kind needs text: create nothing
      end
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      session.add(buf, range, kind, { body = draft.body, replacement = draft.replacement })
    end,
  })
end

--- Edit an existing annotation.
function M.edit(annotation)
  open({
    kind = annotation.kind,
    draft = { body = annotation.body, replacement = annotation.replacement },
    source_ft = vim.api.nvim_buf_is_valid(annotation.buf) and vim.bo[annotation.buf].filetype or nil,
    on_save = function(draft)
      session.update(annotation.id, {
        body = draft.body,
        replacement = draft.replacement,
      })
      -- Editing it in place is the user accepting where recovery re-anchored it.
      session.acknowledge(annotation.id)
    end,
  })
end

return M
