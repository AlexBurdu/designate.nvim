-- Source registry and the materialize pipeline.
--
-- A source supplies metadata and bytes; nothing more. Everything downstream —
-- scratch buffers, filetype detection, the diff split, extmark anchoring, the
-- panel, annotating and harvest — is core and source-agnostic, so adding a new
-- review system means writing three callbacks and no core changes.
--
-- Source callbacks are callback-style because the interesting sources are
-- network-bound. A synchronous source just calls `cb` immediately.

local session = require('designate.session')

local M = {}

local sources = {}

local state = {
  name = nil,       -- registered name of the active source
  changelist = nil, -- { id, title, meta }
  items = nil,      -- list of { path, status, additions, deletions, meta, buf }
}

local config

local function notify(msg, level)
  vim.notify('[designate] ' .. msg, level or vim.log.levels.INFO)
end

--- Register a content source.
--- @param name string usable as `:DesignateReview {name} [arg]`
--- @param spec table `{ resolve = fn(arg, cb), list = fn(cl, cb), load = fn(cl, item, cb) }`
function M.register_source(name, spec)
  assert(type(name) == 'string' and name ~= '', 'source name must be a non-empty string')
  assert(type(spec) == 'table', 'source must be a table of callbacks')
  for _, key in ipairs({ 'resolve', 'list', 'load' }) do
    assert(type(spec[key]) == 'function', ('source must define %s(...)'):format(key))
  end
  sources[name] = spec
end

--- Names of all registered sources (sorted, for command completion).
function M.source_names()
  local names = {}
  for name in pairs(sources) do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

function M.get(name)
  return sources[name]
end

--- The changelist currently under review, or nil.
function M.current()
  if not state.changelist then
    return nil
  end
  return { source = state.name, changelist = state.changelist, items = state.items or {} }
end

-- Materialize ----------------------------------------------------------------

local function buffer_name(side, item)
  return ('designate://%s/%s/%s/%s'):format(
    state.name, tostring(state.changelist.id), side, item.path)
end

--- Find an existing scratch buffer by name, so reopening a file reuses it and
--- keeps whatever annotations are already anchored in it.
local function find_buffer(name)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == name then
      return buf
    end
  end
  return nil
end

--- A read-only scratch buffer holding `lines`, named and filetyped for `item`.
local function scratch(side, item, lines)
  local name = buffer_name(side, item)
  local existing = find_buffer(name)
  if existing then
    return existing
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  -- Filetype from the path, not the content, so treesitter highlights review
  -- buffers exactly as it would the real file.
  local ft = vim.filetype.match({ filename = item.path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end

  return buf
end

local function target_for(item, side)
  local meta = {}
  if state.changelist.meta then
    meta = vim.tbl_extend('force', meta, state.changelist.meta)
  end
  if item.meta then
    meta = vim.tbl_extend('force', meta, item.meta)
  end
  if side then
    meta.side = side
  end
  return {
    source = state.name,
    path = item.path,
    meta = next(meta) ~= nil and meta or nil,
  }
end

--- Show `buf` in the current window, or in the window already displaying it.
local function display(buf)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_set_current_win(win)
      return win
    end
  end
  vim.api.nvim_win_set_buf(0, buf)
  return vim.api.nvim_get_current_win()
end

--- Turn loaded content into buffers and register them as session targets.
local function materialize(item, content, cb)
  local head_lines = content.head
  local base_lines = content.base

  if not head_lines and not base_lines then
    notify(('%s: source returned no content'):format(item.path), vim.log.levels.ERROR)
    return
  end

  local two_sided = head_lines ~= nil and base_lines ~= nil and config.review.diff

  if not two_sided then
    -- Deleted files have no head; show whichever side exists.
    local side = head_lines and 'head' or 'base'
    local buf = scratch(side, item, head_lines or base_lines)
    session.register_target(buf, target_for(item, nil))
    display(buf)
    if cb then cb(buf) end
    return
  end

  local base_buf = scratch('base', item, base_lines)
  local head_buf = scratch('head', item, head_lines)
  session.register_target(base_buf, target_for(item, 'base'))
  session.register_target(head_buf, target_for(item, 'head'))

  -- Native diff: hunk navigation and folding with no external dependency.
  display(base_buf)
  vim.cmd('diffthis')
  vim.cmd(('%s vsplit'):format(config.review.diff_position == 'left' and 'leftabove' or 'rightbelow'))
  vim.api.nvim_win_set_buf(0, head_buf)
  vim.cmd('diffthis')

  if cb then cb(head_buf, base_buf) end
end

--- Open one item of the current changelist.
function M.open_item(item, cb)
  if not state.changelist then
    notify('no changelist under review', vim.log.levels.WARN)
    return
  end

  -- A source may hand back a live buffer instead of content, in which case we
  -- annotate that buffer directly rather than materializing a copy of it.
  if item.buf and vim.api.nvim_buf_is_valid(item.buf) then
    session.register_target(item.buf, target_for(item, nil))
    display(item.buf)
    if cb then cb(item.buf) end
    return
  end

  local spec = sources[state.name]
  spec.load(state.changelist, item, function(content, err)
    vim.schedule(function()
      if not content then
        notify(('%s: %s'):format(item.path, err or 'load failed'), vim.log.levels.ERROR)
        return
      end
      materialize(item, content, cb)
    end)
  end)
end

--- Open an item by path, as listed in the current changelist.
function M.open_path(path, cb)
  for _, item in ipairs(state.items or {}) do
    if item.path == path then
      M.open_item(item, cb)
      return
    end
  end
  notify('not in this changelist: ' .. tostring(path), vim.log.levels.WARN)
end

-- Review ---------------------------------------------------------------------

--- Resolve a changelist and list its items. `cb(current)` runs on success.
function M.review(name, arg, cb)
  name = (name and name ~= '') and name or config.review.default_source
  local spec = sources[name]
  if not spec then
    notify('unknown source: ' .. tostring(name), vim.log.levels.ERROR)
    return
  end

  spec.resolve(arg, function(changelist, err)
    vim.schedule(function()
      if not changelist then
        notify(('source "%s": %s'):format(name, err or 'could not resolve a changelist'),
          vim.log.levels.ERROR)
        return
      end

      spec.list(changelist, function(items, list_err)
        vim.schedule(function()
          if not items then
            notify(('source "%s": %s'):format(name, list_err or 'could not list files'),
              vim.log.levels.ERROR)
            return
          end

          state.name = name
          state.changelist = changelist
          state.items = items

          notify(('reviewing %s — %d file(s)'):format(
            changelist.title or tostring(changelist.id), #items))

          if cb then cb(M.current()) end
        end)
      end)
    end)
  end)
end

function M.setup(cfg)
  config = cfg
  require('designate.sources.buffers').register(M)
  require('designate.sources.git').register(M)
  require('designate.sources.github').register(M)
end

return M
