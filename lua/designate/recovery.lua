-- Crash recovery. Deliberately not persistence.
--
-- Losing an afternoon of review comments to a stray `:qa!` is unacceptable, but
-- durable reviews would bring staleness, expiry and garbage collection with
-- them. So this is a write-behind journal whose only purpose is undoing an
-- accident: it is offered once on startup, and deleted as soon as the work it
-- protects is finished or declined.
--
-- Extmarks cannot be serialized — they are live buffer state. The journal
-- therefore records each annotation's line number *and* the text it was
-- anchored to, and restore searches for that text near the saved line, the way
-- `patch` applies a hunk with an offset. Code that moved is reattached and
-- flagged; code that vanished is never silently reattached to something else.

local session = require('designate.session')

local M = {}

local uv = vim.uv or vim.loop

local config
local timer = nil
local restoring = false
local generation = 0
-- Whether the journal on disk is this session's to delete. A session that never
-- wrote one has no claim on what an earlier session left behind.
local owns_journal = false
-- Who wrote the journal that is there now. Ownership is a fact about the file,
-- not about our own history: two editors open in one project share a journal,
-- and the one that wrote it last is the only one whose work is in it. Without
-- this, an editor that annotated an hour ago and has since cleared its session
-- deletes on exit whatever the other has been writing since.
local writer = tostring(vim.fn.getpid())
local project = nil

local function dir()
  return (config and config.recovery.dir)
    or vim.fs.joinpath(vim.fn.stdpath('state'), 'designate')
end

--- The project a journal belongs to: the enclosing git checkout, or the working
--- directory when there is not one.
---
--- Keyed off the checkout rather than the working directory so that a review
--- survives `:cd`, a file explorer that moves the cwd around, and reopening
--- nvim from a subdirectory — while still keeping different checkouts from
--- restoring into each other. Resolved once per session: a cwd that wanders out
--- of the project mid-review must not strand the journal it has been writing.
local function project_root()
  if not project then
    local cwd = vim.fn.getcwd()
    project = vim.fs.root(cwd, '.git') or cwd
  end
  return project
end

--- One journal per project.
function M.path()
  local key = vim.fn.sha256(project_root()):sub(1, 16)
  return vim.fs.joinpath(dir(), key .. '.json')
end

-- Writing --------------------------------------------------------------------

--- Whether a buffer name is enough to find the content again.
---
--- Being a readable file is far too narrow a test. Plugins own whole schemes of
--- buffer — `oil://` for a directory listing, `fugitive://` for a git object —
--- and `:edit` reopens every one of them through the autocmd its owner
--- registered, while `filereadable` says no to all of them. Demanding a file on
--- disk meant an annotation made in an oil listing was never journalled at all:
--- accepted, rendered, listed in the panel, and gone at the next startup with
--- nothing even offered back.
---
--- So: any name nvim can be asked to open. A name that turns out to lead
--- nowhere costs an empty buffer and an honest orphan, which is a far better
--- trade than dropping what someone wrote.
local function reopenable(name)
  return name ~= nil
    and name ~= ''
    -- Our own scratch buffers come back through their source, not by name.
    and not name:match('^designate://')
    -- Reopening a terminal runs its command again. Recovery restores comments;
    -- it does not get to start processes on your behalf.
    and not name:match('^term://')
end

--- How to find this buffer's content again after a restart.
---
--- `file` is the name the annotation recorded when it was made. An annotation
--- outlives the buffer it was anchored in — `:bd`, a picker, `bufhidden=wipe`
--- — and a wiped buffer cannot be asked for its name, so the live lookup is
--- the fallback for the recorded name and not the other way round. Backwards,
--- the exit that wipes buffers is the exit that journals nothing: the one exit
--- the journal exists for.
local function descriptor(buf, file)
  local target = session.target(buf)

  local name = file
  if not name and vim.api.nvim_buf_is_valid(buf) then
    name = vim.api.nvim_buf_get_name(buf)
  end
  if reopenable(name) then
    return { kind = 'file', path = name }
  end

  local source = require('designate.source').current()
  if target and target.source and source and target.source == source.source then
    -- Enough to call the source's `load` directly on restore: no resolve, no
    -- list, and no need for the source to support anything extra.
    return {
      kind = 'source',
      source = target.source,
      changelist = source.changelist,
      path = target.path,
      status = M.status_of(source, target.path),
      side = target.meta and target.meta.side or nil,
    }
  end

  return nil -- a scratch buffer we could not reproduce; not journalled
end

function M.status_of(current, path)
  for _, item in ipairs(current.items or {}) do
    if item.path == path then
      return item.status
    end
  end
  return 'modified'
end

--- The journal's contents for the session as it stands.
function M.snapshot()
  local entries = {}
  local descriptors = {}

  for _, a in ipairs(session.all()) do
    if descriptors[a.buf] == nil then
      descriptors[a.buf] = descriptor(a.buf, a.file) or false
    end
    local d = descriptors[a.buf]
    if d then
      local srow, scol, erow, ecol = session.position(a)
      if srow == nil and a.status ~= 'orphaned' then
        -- The extmark is unreadable but the annotation was never orphaned, so
        -- its buffer was closed rather than its code deleted. Journal where it
        -- last sat: on restore the anchor text is searched for from there, the
        -- same as for any other annotation, instead of coming back detached
        -- from the line it was written about.
        srow, scol, erow, ecol = session.last_position(a)
      end
      table.insert(entries, {
        target = d,
        kind = a.kind,
        body = a.body,
        replacement = a.replacement,
        anchor_text = a.anchor_text,
        -- An annotation that is already orphaned stays orphaned: searching for
        -- its text again would be guessing, which is what orphaning avoids.
        orphaned = srow == nil or nil,
        -- 0-indexed, as the session uses internally.
        srow = srow,
        scol = scol,
        erow = erow,
        ecol = ecol,
      })
    end
  end

  return { version = 1, cwd = vim.fn.getcwd(), writer = writer, entries = entries }
end

function M.write()
  -- An empty session is the only thing that means the work is finished, and it
  -- is asked of the session directly. A snapshot that came back empty says
  -- something quite different — that annotations exist which we could not
  -- describe well enough to restore — and treating the two as the same is how
  -- a gap in coverage turns into the loss the journal is here to prevent.
  if session.count() == 0 then
    -- The journal never outlives the work it protects — but only our own work.
    -- Every nvim exit runs this, and a second editor opened in the same project
    -- has an empty session through no fault of the journal; deleting one it was
    -- never even offered is how an afternoon of comments disappears between
    -- quitting and reopening.
    --
    -- Nor is our own past write enough. Another editor may have replaced the
    -- journal with its own annotations since, and those are not ours to throw
    -- away — so the file itself has to say we are the ones who last wrote it.
    if owns_journal then
      local existing = M.read()
      if not existing or existing.writer == writer then
        M.discard()
      end
    end
    return
  end

  local data = M.snapshot()
  if #data.entries == 0 then
    -- Nothing worth writing, and whatever is already on disk describes more of
    -- this session than we can right now. Leave it: a journal that is behind
    -- beats no journal at all.
    return
  end
  vim.fn.mkdir(dir(), 'p')
  vim.fn.writefile({ vim.json.encode(data) }, M.path())
  -- The journal quotes the code under review; keep it to the owner.
  pcall(vim.fn.setfperm, M.path(), 'rw-------')
  owns_journal = true
end

function M.discard()
  -- A write queued before the user declined must not resurrect the journal.
  generation = generation + 1
  owns_journal = false
  if vim.fn.filereadable(M.path()) == 1 then
    vim.fn.delete(M.path())
  end
end

local function enabled()
  return config ~= nil and config.recovery.enabled
end

-- Stopping the timer is not enough to cancel a pending write: the timer fires
-- on the libuv loop and can only touch the journal from `vim.schedule`, so by
-- the time the timer is stopped the write may already be queued and beyond
-- recall. Every write carries the generation it was scheduled in, and anything
-- that supersedes it bumps the generation, so a stale write is dropped when it
-- finally runs rather than clobbering whatever the journal holds by then.
local function schedule_write()
  if restoring or not enabled() then
    return
  end
  generation = generation + 1
  local seq = generation
  if timer then
    timer:stop()
    timer:close()
  end
  timer = uv.new_timer()
  timer:start(config.recovery.debounce_ms, 0, function()
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    vim.schedule(function()
      if seq ~= generation then
        return
      end
      pcall(M.write)
    end)
  end)
end

--- Flush any pending write immediately.
function M.flush()
  generation = generation + 1
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
  if enabled() then
    pcall(M.write)
  end
end

-- Reading --------------------------------------------------------------------

function M.read()
  if vim.fn.filereadable(M.path()) ~= 1 then
    return nil
  end
  local lines = vim.fn.readfile(M.path())
  local ok, data = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not ok or type(data) ~= 'table' or type(data.entries) ~= 'table' then
    return nil
  end
  return data
end

--- Find `text` again in `buf`, near the line it used to be on.
---
--- Returns the row plus a status: nil when it is exactly where it was left,
--- 'moved' when it was found nearby, and nothing at all when it is gone.
local function reanchor(buf, entry)
  if entry.orphaned then
    return nil
  end

  local text = entry.anchor_text
  local line_count = vim.api.nvim_buf_line_count(buf)
  if text == nil or text == '' then
    -- Nothing to match on: accept the saved line if it still exists.
    if entry.srow and entry.srow < line_count then
      return entry.srow, nil
    end
    return nil
  end

  local function line_at(row)
    if row < 0 or row >= line_count then
      return nil
    end
    return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  end

  local saved = entry.srow or 0
  local scol = entry.scol or 0
  local at_saved = line_at(saved)
  if at_saved and at_saved:sub(scol + 1, scol + #text) == text then
    return saved, nil
  end

  -- Widen outwards from the saved line so the nearest match wins. Reaching this
  -- loop at all means the exact check above failed, so every hit here is a
  -- move — including one on the saved line, which has shifted sideways.
  local window = (config and config.recovery.search_window) or 40
  for offset = 0, window do
    for _, row in ipairs(offset == 0 and { saved } or { saved - offset, saved + offset }) do
      local line = line_at(row)
      if line and line:find(text, 1, true) then
        return row, 'moved'
      end
    end
  end

  return nil
end

--- Rebuild one entry's annotation in `buf`.
local function restore_entry(buf, entry)
  -- A buffer that would not load leaves nothing to re-anchor against, and
  -- asking it for its lines raises. The annotation still comes back, orphaned:
  -- the code it was about could not be produced, which is exactly what an
  -- orphan means and exactly what the user needs to be shown.
  local ok, row, status = pcall(reanchor, buf, entry)
  if not ok then
    row, status = nil, nil
  end
  -- Not `row and status or 'orphaned'`: an exact reattach has a row and a nil
  -- status, which that expression would report as orphaned.
  if not row then
    status = 'orphaned'
  end

  local range = nil
  if row then
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''
    local text = entry.anchor_text or ''
    local scol = entry.scol or 0
    if status == 'moved' and text ~= '' then
      -- The text may have moved sideways as well as down; re-find the column.
      local found = line:find(text, 1, true)
      scol = found and (found - 1) or scol
    end
    scol = math.min(scol, #line)

    local erow = row + ((entry.erow or entry.srow or 0) - (entry.srow or 0))
    erow = math.min(math.max(erow, row), vim.api.nvim_buf_line_count(buf) - 1)
    local end_line = vim.api.nvim_buf_get_lines(buf, erow, erow + 1, false)[1] or ''
    local ecol = math.min(entry.ecol or #end_line, #end_line)
    if erow == row then
      -- A single-line range ends on the line whose start just shifted, so the
      -- end must travel with it — re-indented code otherwise loses its tail.
      ecol = (entry.ecol or #end_line) + (scol - (entry.scol or 0))
      ecol = math.min(math.max(ecol, scol), #end_line)
      if ecol < scol then
        ecol = math.min(scol + #text, #line)
      end
    end

    range = { row, scol, erow, ecol }
  end

  return session.restore(buf, range, entry.kind, {
    body = entry.body,
    replacement = entry.replacement,
    anchor_text = entry.anchor_text,
    status = status,
  })
end

local function find_buffer(name)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == name then
      return buf
    end
  end
  return nil
end

--- Rebuild the read-only scratch buffer a source-backed target lived in.
local function source_buffer(d, lines)
  local name = ('designate://%s/%s/%s/%s'):format(
    d.source, tostring(d.changelist.id), d.side or 'head', d.path)

  -- Reopening the same review in a still-running session must not create a
  -- second buffer for the same file.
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
  local ft = vim.filetype.match({ filename = d.path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  return buf
end

--- Group entries by the buffer they need, materialize each, and rebuild.
local function restore_entries(entries, done)
  local groups, order = {}, {}
  for _, entry in ipairs(entries) do
    local d = entry.target or {}
    local key = d.kind == 'file' and ('file:' .. d.path)
      or ('source:%s:%s:%s:%s'):format(d.source, tostring((d.changelist or {}).id),
        d.side or '-', d.path)
    if not groups[key] then
      groups[key] = { descriptor = d, entries = {} }
      table.insert(order, key)
    end
    table.insert(groups[key].entries, entry)
  end

  local pending = #order
  if pending == 0 then
    done({})
    return
  end

  local restored = {}
  local function finish()
    pending = pending - 1
    if pending == 0 then
      done(restored)
    end
  end

  for _, key in ipairs(order) do
    local group = groups[key]
    local d = group.descriptor

    if d.kind == 'file' then
      -- `bufload` runs whatever autocmd owns the name — oil rebuilding a
      -- listing, fugitive fetching an object — and any of that can fail now
      -- when it worked then. One target nobody can open must not take the rest
      -- of the journal down with it.
      local buf = vim.fn.bufadd(d.path)
      pcall(vim.fn.bufload, buf)
      for _, entry in ipairs(group.entries) do
        table.insert(restored, restore_entry(buf, entry))
      end
      finish()
    elseif d.kind == 'source' then
      local spec = require('designate.source').get(d.source)
      if not spec then
        finish()
      else
        spec.load(d.changelist, { path = d.path, status = d.status }, function(content, err)
          vim.schedule(function()
            local lines = content and (d.side == 'base' and content.base or content.head)
            if not lines then
              -- The changelist may be gone, or `gh` may be unauthenticated.
              -- Say so rather than silently dropping review comments.
              vim.notify(('[designate] could not restore %s: %s')
                :format(d.path, err or 'source returned no content'), vim.log.levels.WARN)
              return finish()
            end

            local buf = source_buffer(d, lines)
            session.register_target(buf, {
              source = d.source,
              path = d.path,
              meta = vim.tbl_extend('force', d.changelist.meta or {},
                d.side and { side = d.side } or {}),
            })
            for _, entry in ipairs(group.entries) do
              table.insert(restored, restore_entry(buf, entry))
            end
            finish()
          end)
        end)
      end
    else
      finish()
    end
  end
end

--- Restore the journal, reporting how many annotations came back and how many
--- could not be reattached to their original code. `cb` receives the list of
--- restored annotations, each carrying its `moved` / `orphaned` status.
function M.restore(cb)
  local data = M.read()
  if not data then
    if cb then cb({}) end
    return
  end

  restoring = true
  restore_entries(data.entries, function(restored)
    restoring = false

    -- Counted over what this restore produced, not over the whole session: a
    -- restore into a live session must not report its existing annotations.
    local moved, orphaned = 0, 0
    for _, a in ipairs(restored) do
      if a.status == 'moved' then
        moved = moved + 1
      elseif a.status == 'orphaned' then
        orphaned = orphaned + 1
      end
    end

    local msg = ('restored %d annotation(s)'):format(#restored)
    if moved > 0 then
      msg = msg .. (', %d moved'):format(moved)
    end
    if orphaned > 0 then
      msg = msg .. (', %d orphaned'):format(orphaned)
    end
    vim.notify('[designate] ' .. msg,
      orphaned > 0 and vim.log.levels.WARN or vim.log.levels.INFO)

    -- Rewritten from the restored session, so a second crash is still covered
    -- and the stale copy does not linger.
    M.flush()
    if cb then cb(restored) end
  end)
end

--- Offer the journal, if there is one. Declining deletes it.
function M.prompt()
  local data = M.read()
  if not data or #data.entries == 0 then
    return
  end

  local n = #data.entries
  vim.ui.select(
    { 'Restore', 'Discard' },
    { prompt = ('[designate] %d unharvested annotation(s) from a previous session'):format(n) },
    function(choice)
      if choice == 'Restore' then
        M.restore()
      elseif choice == 'Discard' then
        M.discard()
      end
      -- `<Esc>` is neither answer, so nothing happens to the journal and the
      -- next startup asks again. Being asked twice costs a keypress; taking
      -- "Discard" to be the meaning of a dismissal costs the work itself, and
      -- every editor opened in this project gets its own chance to make that
      -- mistake.
    end
  )
end

local subscribed = false

function M.setup(cfg)
  config = cfg
  -- Reconfiguring is the one point where re-resolving the project is right:
  -- `recovery.dir` may have moved, and nothing has been journalled yet.
  project = nil

  -- setup() may be called again when a config is reloaded; subscribe only once
  -- so one mutation does not queue N journal writes. `schedule_write` re-reads
  -- `enabled` on every call, so a later setup can still turn recovery off.
  if not subscribed then
    subscribed = true
    session.on_change(schedule_write)
  end

  local augroup = vim.api.nvim_create_augroup('DesignateRecovery', { clear = true })
  if not config.recovery.enabled then
    return
  end
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = augroup,
    callback = function()
      M.flush()
    end,
  })

  if config.recovery.prompt_on_start then
    -- A lazy-loaded plugin is set up long after VimEnter has fired, and a
    -- VimEnter autocmd registered then never runs — which would leave recovery
    -- silently dead for exactly the people who load on a keypress. Ask now.
    if vim.v.vim_did_enter == 1 then
      vim.schedule(M.prompt)
    else
      vim.api.nvim_create_autocmd('VimEnter', {
        group = augroup,
        once = true,
        callback = function()
          vim.schedule(M.prompt)
        end,
      })
    end
  end
end

return M
