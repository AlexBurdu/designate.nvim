-- designate.nvim — review annotations held out-of-band.
--
-- Annotations are anchored to extmarks in the session, never written into the
-- buffer text, so annotated source still compiles and `git diff` stays empty.

local session = require('designate.session')
local render = require('designate.render')
local annotate = require('designate.annotate')
local panel = require('designate.panel')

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
  },

  panel = {
    width = 44,
    position = 'right', -- 'right' | 'left'
    -- Move the cursor into the panel when it opens.
    focus = false,
  },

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

  render.setup(M.config)
  panel.setup(M.config)
  annotate.setup(M.config)

  if M.config.prefix then
    annotate.register_keymaps(M.config)
    vim.keymap.set('n', M.config.prefix .. M.config.keys.panel, panel.toggle,
      { desc = 'Designate: toggle panel' })
  end

  vim.api.nvim_create_user_command('DesignatePanel', panel.toggle, {
    desc = 'Toggle the designate annotation panel',
  })

  vim.api.nvim_create_user_command('DesignateClear', function()
    local n = session.count()
    session.clear()
    vim.notify(('[designate] cleared %d annotation(s)'):format(n))
  end, { desc = 'Drop every annotation in the session' })
end

-- Public API ----------------------------------------------------------------

M.session = session

--- Every annotation in the session, grouped by buffer and ordered by position.
function M.annotations()
  return session.all()
end

return M
