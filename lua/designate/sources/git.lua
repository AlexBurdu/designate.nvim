-- The `git` source: review a local diff.
--
-- Needs no network, which makes it the reference implementation of the source
-- contract as well as a useful source in its own right.
--
--   :DesignateReview git            -- working tree against HEAD
--   :DesignateReview git HEAD~3     -- working tree against HEAD~3
--   :DesignateReview git main..     -- HEAD against main
--   :DesignateReview git main...    -- HEAD against the merge base with main

local M = {}

--- Command runner, overridable so tests can drive the source without shelling
--- out. `fn(args, cwd, cb)` must call `cb(stdout_lines)` or `cb(nil, err)`.
M.executor = nil

local function run(args, cwd, cb)
  if M.executor then
    M.executor(args, cwd, cb)
    return
  end
  vim.system(args, { text = true, cwd = cwd }, function(res)
    if res.code ~= 0 then
      cb(nil, vim.trim(res.stderr or '') ~= '' and vim.trim(res.stderr) or
        ('`%s` exited %d'):format(table.concat(args, ' '), res.code))
      return
    end
    local out = (res.stdout or ''):gsub('\n$', '')
    cb(out == '' and {} or vim.split(out, '\n', { plain = true }))
  end)
end

--- Split a user argument into base and head revisions. A nil head means the
--- working tree.
--- @return string base, string|nil head, string range
local function parse_range(arg)
  arg = arg and vim.trim(arg) or ''
  if arg == '' then
    return 'HEAD', nil, 'HEAD'
  end

  local a, b = arg:match('^(.-)%.%.%.(.*)$')
  if a then
    -- Three-dot: compare against the merge base. Resolved below.
    return (a ~= '' and a or 'HEAD'), (b ~= '' and b or 'HEAD'), arg
  end

  a, b = arg:match('^(.-)%.%.(.*)$')
  if a then
    return (a ~= '' and a or 'HEAD'), (b ~= '' and b or nil), arg
  end

  return arg, nil, arg
end

--- Parse `git diff --name-status` output into items.
local function parse_status(lines)
  local items = {}
  for _, line in ipairs(lines) do
    local parts = vim.split(line, '\t', { plain = true })
    local code = parts[1]
    if code and code ~= '' then
      local letter = code:sub(1, 1)
      -- Renames and copies report the old path first, then the new one.
      local path = (letter == 'R' or letter == 'C') and parts[3] or parts[2]
      local old_path = (letter == 'R' or letter == 'C') and parts[2] or nil
      if path then
        local status = ({
          A = 'added', D = 'deleted', M = 'modified',
          R = 'renamed', C = 'copied', T = 'typechanged',
        })[letter] or 'modified'
        table.insert(items, {
          path = path,
          status = status,
          meta = old_path and { old_path = old_path } or nil,
        })
      end
    end
  end
  return items
end

function M.register(source)
  source.register_source('git', {
    resolve = function(arg, cb)
      local base, head, range = parse_range(arg)

      run({ 'git', 'rev-parse', '--show-toplevel' }, nil, function(out, err)
        if not out or not out[1] then
          cb(nil, err or 'not inside a git repository')
          return
        end
        local root = out[1]

        local function finish(resolved_base)
          cb({
            id = range,
            title = ('git %s → %s'):format(resolved_base, head or 'working tree'),
            meta = { root = root, base = resolved_base, head = head or 'working tree' },
          })
        end

        -- Three-dot ranges diff against the merge base, matching git's own
        -- semantics for `a...b`.
        if range:find('...', 1, true) then
          run({ 'git', 'merge-base', base, head or 'HEAD' }, root, function(mb)
            finish(mb and mb[1] or base)
          end)
        else
          finish(base)
        end
      end)
    end,

    list = function(changelist, cb)
      local args = { 'git', 'diff', '--name-status', changelist.meta.base }
      if changelist.meta.head ~= 'working tree' then
        table.insert(args, changelist.meta.head)
      end
      run(args, changelist.meta.root, function(lines, err)
        if not lines then
          cb(nil, err)
          return
        end
        cb(parse_status(lines))
      end)
    end,

    load = function(changelist, item, cb)
      local root = changelist.meta.root
      local base_rev, head_rev = changelist.meta.base, changelist.meta.head
      local base_path = (item.meta and item.meta.old_path) or item.path

      local content = {}
      local pending = 2
      local function done()
        pending = pending - 1
        if pending == 0 then
          cb(content)
        end
      end

      -- An added file has no base side; a deleted one has no head side. A
      -- missing blob is expected in those cases, so a failure means "no side"
      -- rather than an error.
      if item.status == 'added' then
        done()
      else
        run({ 'git', 'show', ('%s:%s'):format(base_rev, base_path) }, root, function(lines)
          content.base = lines
          done()
        end)
      end

      if item.status == 'deleted' then
        done()
      elseif head_rev == 'working tree' then
        local full = root .. '/' .. item.path
        content.head = vim.fn.filereadable(full) == 1 and vim.fn.readfile(full) or nil
        done()
      else
        run({ 'git', 'show', ('%s:%s'):format(head_rev, item.path) }, root, function(lines)
          content.head = lines
          done()
        end)
      end
    end,
  })
end

return M
