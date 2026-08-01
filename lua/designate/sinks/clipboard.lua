-- Built-in clipboard sink.
--
-- Groups entries by location — one bare `path:lnum` header per location, each
-- of its annotations indented below as `  [kind] text` — and yanks the block to
-- the `+` register. Locations keep session order; annotations keep entry order
-- within a location.

local function flatten(text)
  return (vim.trim(text or ''):gsub('%s*\n%s*', ' '))
end

--- One display line for an entry. `body` is appended when it carries something
--- `text` does not, so the reason behind a proposed deletion or substitution
--- survives the round trip.
local function display(entry)
  local text = flatten(entry.text)
  local body = flatten(entry.body)
  if body ~= '' and body ~= text then
    text = text ~= '' and (text .. ' — ' .. body) or body
  end
  return ('  [%s] %s'):format(entry.kind, text)
end

return function(entries)
  local lines = {}
  local last_loc = nil
  for _, e in ipairs(entries) do
    local loc = ('%s:%d'):format(e.file, e.lnum)
    if loc ~= last_loc then
      table.insert(lines, loc)
      last_loc = loc
    end
    table.insert(lines, display(e))
  end
  vim.fn.setreg('+', table.concat(lines, '\n') .. '\n')
  return true
end
