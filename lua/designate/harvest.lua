-- Harvest: collect the session's annotations and route them to a registered
-- sink. On the sink confirming consumption, the harvested annotations are
-- dropped from the session.
--
-- Unlike critic.nvim, which strips markup out of the buffer text on a
-- successful harvest, there is nothing in the buffer to strip here — harvest
-- never modifies a byte of your files.

local session = require('designate.session')

local M = {}

-- Registered sinks by name. A sink is `function(entries) -> boolean`: return
-- true to confirm consumption (annotations are then dropped from the session);
-- returning false or erroring leaves the session untouched.
local sinks = {
  clipboard = require('designate.sinks.clipboard'),
}

local function notify(msg, level)
  vim.notify('[designate] ' .. msg, level or vim.log.levels.INFO)
end

--- Register a named sink.
--- @param name string sink name usable as `:DesignateHarvest {name}`
--- @param fn function `function(entries) -> boolean`
function M.register_sink(name, fn)
  assert(type(name) == 'string' and name ~= '', 'sink name must be a non-empty string')
  assert(type(fn) == 'function', 'sink must be a function')
  sinks[name] = fn
end

--- Names of all registered sinks (sorted, for command completion).
function M.sink_names()
  local names = {}
  for name in pairs(sinks) do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

--- The text the annotation is attached to, read live from the buffer.
local function selection_text(a, srow, scol, erow, ecol)
  if not srow or not vim.api.nvim_buf_is_valid(a.buf) then
    return a.anchor_text or ''
  end
  local ok, lines = pcall(vim.api.nvim_buf_get_text, a.buf, srow, scol, erow, ecol, {})
  if not ok or not lines then
    return a.anchor_text or ''
  end
  return table.concat(lines, '\n')
end

-- `text` keeps critic.nvim's shape so a sink written for critic.nvim works
-- here unmodified; `body` and `replacement` are additive, giving richer sinks
-- structured access to the same content.
local function entry_text(kind, selection, body, replacement)
  if kind == 'comment' then
    return body
  elseif kind == 'highlight' then
    return body ~= '' and body or selection
  elseif kind == 'insert' then
    return replacement
  elseif kind == 'delete' then
    return selection
  elseif kind == 'substitute' then
    return selection .. ' ~> ' .. replacement
  end
  return body
end

--- Build the sink-facing entry for one annotation.
local function to_entry(a)
  -- `known_position` and the recorded `a.file` rather than the live buffer:
  -- an annotation outlives the buffer it was made in, and a sink that is handed
  -- `[No Name]:0` has been told nothing about where to look.
  local srow, scol, erow, ecol = session.known_position(a)
  local target = session.target(a.buf, a.file) or {}
  local body = a.body or ''
  local replacement = a.replacement or ''
  local selection = selection_text(a, srow, scol, erow, ecol)

  local context = ''
  if srow and vim.api.nvim_buf_is_valid(a.buf) then
    context = vim.api.nvim_buf_get_lines(a.buf, srow, srow + 1, false)[1] or ''
  end

  return {
    -- critic.nvim-compatible fields, all 1-indexed
    file = session.display_path(a.buf, a.file),
    lnum = srow and (srow + 1) or 0,
    col = scol and (scol + 1) or 0,
    end_lnum = erow and (erow + 1) or 0,
    end_col = ecol and (ecol + 1) or 0,
    kind = a.kind,
    text = entry_text(a.kind, selection, body, replacement),
    context = context,
    -- additive
    body = body,
    replacement = replacement,
    selection = selection,
    source = target.source or 'buffers',
    meta = target.meta,
    -- true when the anchor is gone, so lnum/col carry no information
    orphaned = srow == nil or nil,
  }
end

--- Annotations selected by `opts`, in presentation order.
--- opts:
---   current (boolean)        only the current buffer
---   range   ({lnum,lnum})    only annotations starting within these 1-indexed
---                            lines of the current buffer (implies current)
local function collect(opts)
  if opts.current or opts.range then
    local buf = vim.api.nvim_get_current_buf()
    local list = session.list(buf)
    if not opts.range then
      return list
    end
    return vim.tbl_filter(function(a)
      local srow = session.position(a)
      return srow ~= nil and (srow + 1) >= opts.range[1] and (srow + 1) <= opts.range[2]
    end, list)
  end
  return session.all()
end

--- Run one harvest.
function M.run(opts, config)
  opts = opts or {}
  local sink_name = (opts.sink and opts.sink ~= '') and opts.sink
    or config.harvest.default_sink
  local sink = sinks[sink_name]
  if not sink then
    notify('unknown sink: ' .. tostring(sink_name), vim.log.levels.ERROR)
    return false
  end

  local annotations = collect(opts)
  if #annotations == 0 then
    notify('no annotations to harvest')
    return false
  end

  local entries = vim.tbl_map(to_entry, annotations)

  -- The sink decides: only a truthy return confirms consumption. An error or a
  -- falsy return leaves the session untouched.
  local ok, consumed = pcall(sink, entries)
  if not ok then
    notify(('sink "%s" failed: %s'):format(sink_name, tostring(consumed)), vim.log.levels.ERROR)
    return false
  end
  if not consumed then
    notify(('sink "%s" declined; session unchanged'):format(sink_name), vim.log.levels.WARN)
    return false
  end

  for _, a in ipairs(annotations) do
    session.remove(a.id)
  end
  notify(('harvested %d annotation(s) via "%s"'):format(#entries, sink_name))
  return true
end

--- Build entries without running a sink. Useful for previewing and for tests.
function M.entries(opts)
  return vim.tbl_map(to_entry, collect(opts or {}))
end

-- Choosing a sink ------------------------------------------------------------

--- Whether a harvest that named no sink should ask which one to use.
local function should_prompt(config)
  local prompt = config.harvest.prompt
  if prompt == 'multiple' then
    -- One sink is no choice at all, and asking would put a keystroke in front
    -- of the common case for nothing. The question appears by itself the
    -- moment a second sink is registered.
    return #M.sink_names() > 1
  end
  return prompt == true
end

--- The sinks to offer, default first: `vim.ui.select` implementations start on
--- the first item, so the sink you would have got by not being asked is the one
--- already under the cursor.
local function choices(config)
  local default = config.harvest.default_sink
  local names = {}
  if sinks[default] then
    table.insert(names, default)
  end
  for _, name in ipairs(M.sink_names()) do
    if name ~= default then
      table.insert(names, name)
    end
  end
  return names
end

--- Harvest, asking which sink first when configured to.
---
--- Asynchronous when it asks, so unlike `M.run` it reports nothing back — the
--- notification the harvest itself raises is the outcome. Naming a sink skips
--- the question: an explicit choice is not worth confirming.
function M.run_or_prompt(opts, config)
  opts = opts or {}
  if (opts.sink and opts.sink ~= '') or not should_prompt(config) then
    return M.run(opts, config)
  end

  vim.ui.select(choices(config), { prompt = 'Harvest to:' }, function(choice)
    -- Cancelled, which is a decision like any other: the session is left
    -- untouched, exactly as when a sink declines.
    if not choice then
      return
    end
    M.run(vim.tbl_extend('force', opts, { sink = choice }), config)
  end)
end

-- Register the :DesignateHarvest command and the optional keymap.
function M.register(config)
  vim.api.nvim_create_user_command('DesignateHarvest', function(a)
    local range = nil
    if a.range > 0 then
      range = { a.line1, a.line2 }
    end
    M.run_or_prompt({ sink = a.args, current = a.bang, range = range }, config)
  end, {
    nargs = '?',
    bang = true,
    range = true,
    -- customlist completion: Neovim does not prefix-filter for us.
    complete = function(arglead)
      return vim.tbl_filter(function(name)
        return vim.startswith(name, arglead)
      end, M.sink_names())
    end,
    desc = 'Harvest annotations to a sink (! = current buffer only)',
  })

  -- Explicit `harvest.keymap` wins; otherwise derive `{prefix}{keys.harvest}`.
  -- `harvest.keymap = false` (or `prefix = false` with no explicit keymap)
  -- disables the mapping.
  local lhs = config.harvest.keymap
  if lhs == nil and config.prefix then
    lhs = config.prefix .. config.keys.harvest
  end
  if lhs then
    vim.keymap.set('n', lhs, '<Cmd>DesignateHarvest<CR>',
      { desc = 'Designate: harvest annotations' })
  end
end

return M
