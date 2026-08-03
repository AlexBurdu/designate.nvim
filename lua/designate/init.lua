-- designate.nvim — review annotations held out-of-band.
--
-- Annotations are anchored to extmarks in the session, never written into the
-- buffer text, so annotated source still compiles and `git diff` stays empty.

local session = require('designate.session')
local render = require('designate.render')
local annotate = require('designate.annotate')
local panel = require('designate.panel')
local harvest = require('designate.harvest')
local source = require('designate.source')
local recovery = require('designate.recovery')

local M = {}

local defaults = {
  -- Keymap prefix. Set to false to register no keymaps at all.
  prefix = '<Leader>r',
  keys = {
    comment = 'c',
    highlight = 'h',
    insert = 'i',
    delete = 'd',
    substitute = 's',
    edit = 'e',
    remove = 'x',
    panel = 'l',
    harvest = 'y',
  },

  review = {
    default_source = 'buffers',
    -- Open a two-sided item in a native diff split when the source supplies a
    -- base as well as a head.
    diff = true,
    diff_position = 'right', -- which side the head lands on
  },

  harvest = {
    default_sink = 'clipboard',
    -- Ask which sink to harvest to when none is named. 'multiple' asks only
    -- once there is something to choose between, so a single-sink setup keeps
    -- its one keystroke and a second sink starts being offered the moment it
    -- is registered. true always asks; false always uses `default_sink`.
    prompt = 'multiple', -- 'multiple' | true | false
    -- nil derives `{prefix}{keys.harvest}`; false disables the mapping.
    keymap = nil,
  },

  -- Crash recovery, not persistence: a write-behind journal whose only purpose
  -- is undoing an accidental exit. It is offered once on startup and deleted
  -- as soon as the work it protects is harvested, cleared, or declined.
  recovery = {
    enabled = true,
    debounce_ms = 500,
    -- Offer the journal on VimEnter. Disable to restore manually with
    -- `require('designate.recovery').restore()`.
    prompt_on_start = true,
    -- How many lines either side of the saved position to search for the
    -- anchored text before giving up and orphaning the annotation.
    search_window = 40,
    -- Where journals live. nil uses `stdpath('state')/designate`.
    dir = nil,
  },

  panel = {
    width = 44,
    position = 'right', -- 'right' | 'left'
    -- Move the cursor into the panel when it opens.
    focus = false,
    -- The panel is an ordinary vertical split and resizes like one: `<C-w>=`,
    -- `<C-w><`, a mouse drag. Set true to pin it at `width` instead, which
    -- keeps it steady as other windows come and go — at the price of `<C-w>=`
    -- silently doing nothing to it, since equalizing is exactly the automatic
    -- resize that pinning suppresses.
    fixed_width = false,
  },

  -- How file paths are shown in the panel and written into harvested entries:
  -- 'relative' to the cwd, or 'absolute'. `:DesignatePaths` and `p` in the
  -- panel switch between them at any time — absolute paths are what a reader
  -- outside this nvim needs to open the file.
  paths = 'relative', -- 'relative' | 'absolute'

  -- How annotation text is entered: a floating scratch buffer that holds
  -- multiple lines and highlights proposed code, or a single-line
  -- `vim.ui.input` prompt.
  editor = 'float', -- 'float' | 'input'

  -- Rendering
  signs = true,
  virt_text = true,
  max_virt_width = 60,
  -- CursorHold float showing the full body. Honours `updatetime`.
  float = true,

  icons = {
    comment = '●',
    highlight = '◆',
    insert = '✚',
    delete = '✖',
    substitute = '⇄',
  },
}

M.config = vim.deepcopy(defaults)

function M.setup(opts)
  M.config = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})

  session.path_style(M.config.paths)
  render.setup(M.config)
  panel.setup(M.config)
  annotate.setup(M.config)
  source.setup(M.config)
  recovery.setup(M.config)

  if M.config.prefix then
    annotate.register_keymaps(M.config)
    vim.keymap.set('n', M.config.prefix .. M.config.keys.panel, panel.toggle,
      { desc = 'Designate: toggle panel' })
  end

  vim.api.nvim_create_user_command('DesignatePanel', panel.toggle, {
    desc = 'Toggle the designate annotation panel',
  })

  vim.api.nvim_create_user_command('DesignatePaths', function(a)
    if a.args ~= '' and a.args ~= 'relative' and a.args ~= 'absolute' then
      return vim.notify(('[designate] unknown path style: %s'):format(a.args),
        vim.log.levels.ERROR)
    end
    local style = a.args ~= '' and a.args or nil
    if style then
      session.path_style(style)
      panel.refresh()
    else
      style = panel.toggle_paths()
    end
    vim.notify(('[designate] paths are %s'):format(style))
  end, {
    nargs = '?',
    complete = function(arglead)
      return vim.tbl_filter(function(name)
        return vim.startswith(name, arglead)
      end, { 'relative', 'absolute' })
    end,
    desc = 'Show paths relative to the cwd or in full (no argument toggles)',
  })

  vim.api.nvim_create_user_command('DesignateReview', function(a)
    -- First word selects the source; the rest is passed to it verbatim.
    local name, arg = a.args:match('^(%S*)%s*(.*)$')
    source.review(name, arg ~= '' and arg or nil, function()
      panel.show_changelist()
    end)
  end, {
    nargs = '*',
    complete = function(arglead, line)
      -- Only complete the source name, which is the first argument.
      if line:match('^%s*%S+%s+%S*$') == nil then
        return {}
      end
      return vim.tbl_filter(function(name)
        return vim.startswith(name, arglead)
      end, source.source_names())
    end,
    desc = 'Review a changelist from a registered source',
  })

  harvest.register(M.config)

  vim.api.nvim_create_user_command('DesignateClear', function()
    local n = session.count()
    session.clear()
    vim.notify(('[designate] cleared %d annotation(s)'):format(n))
  end, { desc = 'Drop every annotation in the session' })
end

-- Public API ----------------------------------------------------------------

M.session = session
M.recovery = recovery

--- Every annotation in the session, grouped by buffer and ordered by position.
function M.annotations()
  return session.all()
end

--- Register a harvest sink: `function(entries) -> boolean`. A truthy return
--- confirms consumption and clears the harvested annotations; a falsy return or
--- an error leaves the session untouched.
function M.register_sink(name, fn)
  harvest.register_sink(name, fn)
end

--- Names of every registered sink.
function M.sink_names()
  return harvest.sink_names()
end

--- Register a content source: a table of three callbacks,
--- `resolve(arg, cb)`, `list(changelist, cb)` and `load(changelist, item, cb)`.
--- Any callback may report failure with `cb(nil, 'message')`.
function M.register_source(name, spec)
  source.register_source(name, spec)
end

--- Names of every registered source.
function M.source_names()
  return source.source_names()
end

--- Start a review programmatically. See `:DesignateReview`.
function M.review(name, arg, cb)
  source.review(name, arg, cb or function()
    panel.show_changelist()
  end)
end

--- Run a harvest programmatically. See `:DesignateHarvest`. Never prompts for a
--- sink — it falls straight through to `default_sink` — so it stays synchronous
--- and reports whether the harvest was consumed.
function M.harvest(opts)
  return harvest.run(opts, M.config)
end

--- Build harvest entries without invoking a sink.
function M.entries(opts)
  return harvest.entries(opts)
end

return M
