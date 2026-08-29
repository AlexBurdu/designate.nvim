-- Session state: reviewable targets and extmark-anchored annotations.
--
-- The session lives only in memory and dies with the nvim process. Annotations
-- are anchored to extmarks rather than line numbers so they follow the code as
-- the buffer is edited; positions are read back out lazily, never cached.

local M = {}

-- Anchor namespace: position tracking only, never decorations. Rendering owns a
-- separate namespace (render.lua) so it can be cleared and rebuilt wholesale
-- without disturbing anchors.
local ns = vim.api.nvim_create_namespace('designate.anchor')

M.ns = ns

M.KINDS = { 'comment', 'highlight', 'insert', 'delete', 'substitute' }

local state = {
  next_id = 1,
  annotations = {}, -- id -> annotation
  targets = {},     -- buf -> target
}

local subscribers = {}

--- Subscribe to session mutations. `fn(buf)` runs after every change; `buf` is
--- the affected buffer, or nil when the change is global (e.g. clear).
function M.on_change(fn)
  table.insert(subscribers, fn)
end

local function notify(buf)
  for _, fn in ipairs(subscribers) do
    pcall(fn, buf)
  end
end

-- First line of the anchored range, capped. Recovery re-anchors by searching
-- for this text near the saved line, so it is captured at creation time while
-- the range is known to be correct.
local function capture_anchor_text(buf, srow, scol, erow, ecol)
  local ok, lines = pcall(vim.api.nvim_buf_get_text, buf, srow, scol, erow, ecol, {})
  if not ok or not lines or #lines == 0 then
    return ''
  end
  return lines[1]:sub(1, 200)
end

-- The file an annotation is made in, remembered now rather than looked up
-- later. A buffer can be wiped — `:bd`, a picker, `bufhidden=wipe` — while the
-- annotation on it lives on in the session, and a dead buffer cannot be asked
-- for its name. The journal needs that name at exit, which is precisely when
-- the buffer is least likely to still be around to give it.
local function file_of(buf)
  local ok, name = pcall(vim.api.nvim_buf_get_name, buf)
  if not ok or name == '' or name:match('^designate://') then
    return nil
  end
  return name
end

--- Register a buffer as a reviewable target.
--- @param buf integer
--- @param target table `{ source = string, path = string, meta = table|nil }`
function M.register_target(buf, target)
  state.targets[buf] = target
end

--- Target metadata for a buffer, synthesising one for plain files that were
--- never opened through a source.
---
--- `file` is the name an annotation recorded when it was made, and stands in
--- when the buffer can no longer be asked for its own — which is the whole
--- reason the annotation records it.
function M.target(buf, file)
  local existing = state.targets[buf]
  if existing then
    return existing
  end
  -- Synthesised on demand, so it may be asked for after the buffer is gone.
  local name = file_of(buf) or file
  return {
    source = 'buffers',
    path = name and vim.fn.fnamemodify(name, ':.') or '[No Name]',
    meta = nil,
  }
end

-- How paths are shown and harvested: 'relative' to the cwd, or 'absolute'.
-- Display only — anchoring, the journal and every source key off the buffer's
-- real name, so switching this can never move an annotation.
local path_style = 'relative'

--- Get the path style, or set it when `style` is given.
function M.path_style(style)
  if style == 'relative' or style == 'absolute' then
    path_style = style
  end
  return path_style
end

--- The path to show for `buf`. `file` is the name an annotation recorded when
--- it was made, used when the buffer is gone — see below.
function M.display_path(buf, file)
  local styled
  if vim.api.nvim_buf_is_valid(buf) then
    local name = vim.api.nvim_buf_get_name(buf)
    -- Only a buffer over a real file can be shown either way. Content fetched
    -- by a source lives in a scratch buffer and has no local path at all, so it
    -- keeps the name the source gave it whatever the style.
    if name ~= '' and vim.bo[buf].buftype == '' then
      styled = name
    end
  elseif file and file ~= '' then
    -- A dead buffer answers neither its name nor its buftype, so the recorded
    -- name is all there is — and it is enough. Styling it is safe whatever it
    -- turned out to be: both `:.` and an absolute path leave a plugin's
    -- `scheme://` name exactly as it stands.
    styled = file
  end
  if styled then
    return path_style == 'absolute' and styled or vim.fn.fnamemodify(styled, ':.')
  end
  local target = M.target(buf, file)
  if target and target.path and target.path ~= '' then
    return target.path
  end
  return ('[buffer %d]'):format(buf)
end

--- Create an annotation over a 0-indexed, end-exclusive range.
--- @param buf integer
--- @param range table `{ srow, scol, erow, ecol }`
--- @param kind string one of M.KINDS
--- @param opts table|nil `{ body = string, replacement = string }`
function M.add(buf, range, kind, opts)
  opts = opts or {}
  local srow, scol, erow, ecol = range[1], range[2], range[3], range[4]

  -- Default gravities are what we want: the range grows when text is typed
  -- inside it, but not when text is typed at either boundary.
  local mark = vim.api.nvim_buf_set_extmark(buf, ns, srow, scol, {
    end_row = erow,
    end_col = ecol,
  })

  local id = state.next_id
  state.next_id = id + 1

  local annotation = {
    id = id,
    buf = buf,
    extmark = mark,
    kind = kind,
    body = opts.body or '',
    replacement = opts.replacement,
    anchor_text = capture_anchor_text(buf, srow, scol, erow, ecol),
    file = file_of(buf),
  }
  state.annotations[id] = annotation
  -- Seed `last` from the mark itself, so an annotation knows where it sat from
  -- the moment it exists. Leaving that to whichever reader happened to come
  -- first made "where was this?" depend on rendering having run.
  M.position(annotation)
  notify(buf)
  return annotation
end

--- Re-create an annotation from a journal, bypassing anchor capture.
---
--- `range` may be nil, which produces an annotation attached to no extmark —
--- an orphan, whose text survived but whose code could not be found again.
--- @param status string|nil 'moved' or 'orphaned'; nil when re-anchored exactly
function M.restore(buf, range, kind, opts)
  opts = opts or {}
  local mark = nil
  if range then
    mark = vim.api.nvim_buf_set_extmark(buf, ns, range[1], range[2], {
      end_row = range[3],
      end_col = range[4],
    })
  end

  local id = state.next_id
  state.next_id = id + 1

  state.annotations[id] = {
    id = id,
    buf = buf,
    extmark = mark,
    kind = kind,
    body = opts.body or '',
    replacement = opts.replacement,
    anchor_text = opts.anchor_text or '',
    file = file_of(buf),
    status = opts.status,
  }
  M.position(state.annotations[id])
  notify(buf)
  return state.annotations[id]
end

function M.get(id)
  return state.annotations[id]
end

function M.update(id, fields)
  local a = state.annotations[id]
  if not a then
    return nil
  end
  for k, v in pairs(fields) do
    a[k] = v
  end
  notify(a.buf)
  return a
end

--- Clear a 'moved' flag: the user has seen the annotation in place and accepted
--- where recovery put it. Orphans keep their flag — they have no anchor, so
--- there is nothing to accept.
function M.acknowledge(id)
  local a = state.annotations[id]
  if a and a.status == 'moved' then
    a.status = nil
    notify(a.buf)
  end
end

function M.remove(id)
  local a = state.annotations[id]
  if not a then
    return false
  end
  if a.extmark and vim.api.nvim_buf_is_valid(a.buf) then
    pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.extmark)
  end
  state.annotations[id] = nil
  notify(a.buf)
  return true
end

function M.clear()
  for _, a in pairs(state.annotations) do
    if a.extmark and vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.extmark)
    end
  end
  state.annotations = {}
  state.targets = {}
  notify(nil)
end

function M.count()
  return vim.tbl_count(state.annotations)
end

--- Current 0-indexed range of an annotation, read from its extmark.
--- Returns nil when the buffer is gone or the mark was deleted (orphaned).
function M.position(a)
  if not a.extmark or not vim.api.nvim_buf_is_valid(a.buf) then
    return nil
  end
  local ok, mark = pcall(vim.api.nvim_buf_get_extmark_by_id, a.buf, ns, a.extmark, { details = true })
  if not ok or not mark or #mark == 0 then
    return nil
  end
  local srow, scol, details = mark[1], mark[2], mark[3] or {}
  a.last = { srow, scol, details.end_row or srow, details.end_col or scol }
  return srow, scol, details.end_row or srow, details.end_col or scol
end

--- Where the annotation was last seen, for when its extmark can no longer be
--- read. A wiped buffer takes its extmarks with it, but the annotation is
--- still about the same code; remembering where it sat lets recovery put it
--- back there rather than write it off as an orphan whose code was lost.
function M.last_position(a)
  local last = a.last
  if not last then
    return nil
  end
  return last[1], last[2], last[3], last[4]
end

--- Where an annotation is, falling back to where it was last seen.
---
--- An annotation outlives the buffer it was anchored in — `:bd`, a picker,
--- `bufhidden=wipe`, an oil listing cleaned up as you navigate away — and a
--- wiped buffer takes its extmarks with it. That is not the same event as the
--- annotated code being deleted, which is what orphaning means, so the position
--- read out of the buffer while it was alive stands in for the anchor that is
--- gone. Nothing can have edited the buffer since: it no longer exists.
---
--- Returns nil only when there is genuinely no position to give — an annotation
--- recovery could not reattach, which is orphaned on purpose and stays that way.
function M.known_position(a)
  local srow, scol, erow, ecol = M.position(a)
  if srow or a.status == 'orphaned' then
    return srow, scol, erow, ecol
  end
  return M.last_position(a)
end

local function sort_by_position(list)
  table.sort(list, function(x, y)
    -- By where each annotation is about, not by whether its buffer is still
    -- open: a closed file's annotations keep their order down the page.
    local xr, xc = M.known_position(x)
    local yr, yc = M.known_position(y)
    -- Orphaned annotations (no position) sort last, then by id for stability.
    if not xr and not yr then return x.id < y.id end
    if not xr then return false end
    if not yr then return true end
    if xr ~= yr then return xr < yr end
    if xc ~= yc then return xc < yc end
    return x.id < y.id
  end)
  return list
end

--- Annotations in one buffer, ordered by position.
function M.list(buf)
  local out = {}
  for _, a in pairs(state.annotations) do
    if a.buf == buf then
      table.insert(out, a)
    end
  end
  return sort_by_position(out)
end

--- Every annotation, grouped by buffer in buffer-number order and ordered by
--- position within each buffer — the order harvest and the panel present.
function M.all()
  local bufs = {}
  for _, a in pairs(state.annotations) do
    bufs[a.buf] = true
  end
  local ordered = vim.tbl_keys(bufs)
  table.sort(ordered)

  local out = {}
  for _, buf in ipairs(ordered) do
    vim.list_extend(out, M.list(buf))
  end
  return out
end

--- Buffers that currently hold at least one annotation.
function M.buffers()
  local seen = {}
  for _, a in pairs(state.annotations) do
    seen[a.buf] = true
  end
  local out = vim.tbl_keys(seen)
  table.sort(out)
  return out
end

--- Annotations whose range covers a 0-indexed (row, col), innermost first.
function M.at(buf, row, col)
  local hits = {}
  for _, a in ipairs(M.list(buf)) do
    local srow, scol, erow, ecol = M.position(a)
    if srow then
      local after_start = row > srow or (row == srow and col >= scol)
      -- End is exclusive, but a cursor sitting on the last character of the
      -- range should still count as inside it.
      local before_end = row < erow or (row == erow and col <= math.max(ecol - 1, scol))
      if after_start and before_end then
        table.insert(hits, a)
      end
    end
  end
  table.sort(hits, function(x, y)
    local xr, xc, xer, xec = M.position(x)
    local yr, yc, yer, yec = M.position(y)
    -- Innermost (smallest span) first.
    local xspan = (xer - xr) * 100000 + (xec - xc)
    local yspan = (yer - yr) * 100000 + (yec - yc)
    return xspan < yspan
  end)
  return hits
end

return M
