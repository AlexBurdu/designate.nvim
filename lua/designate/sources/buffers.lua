-- The `buffers` source: whatever you already have open.
--
-- The zero-config default. It fetches nothing — every item names a live buffer
-- via `item.buf`, so the core annotates the real buffer rather than a copy of
-- it, and `load` is never called.

local M = {}

--- Listed, loaded, on-disk buffers in buffer-number order.
local function reviewable()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf)
      and vim.fn.buflisted(buf) == 1
      and vim.bo[buf].buftype == ''
      and vim.api.nvim_buf_get_name(buf) ~= '' then
      table.insert(out, buf)
    end
  end
  return out
end

function M.register(source)
  source.register_source('buffers', {
    resolve = function(_, cb)
      cb({ id = 'open', title = 'Open buffers' })
    end,

    list = function(_, cb)
      local items = {}
      for _, buf in ipairs(reviewable()) do
        table.insert(items, {
          path = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':.'),
          status = 'open',
          buf = buf,
        })
      end
      cb(items)
    end,

    -- Never reached: every item carries a live buffer. Present because the
    -- contract requires all three callbacks.
    load = function(_, item, cb)
      if item.buf and vim.api.nvim_buf_is_valid(item.buf) then
        cb({ head = vim.api.nvim_buf_get_lines(item.buf, 0, -1, false) })
      else
        cb(nil, 'buffer is no longer valid')
      end
    end,
  })
end

return M
