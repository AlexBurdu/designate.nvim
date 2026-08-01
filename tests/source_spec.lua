-- Headless spec: nvim --headless -u NONE -l tests/source_spec.lua
--
-- Exercises the public source contract through a stub source defined here, the
-- same way a third-party source would be written. No network, no git.

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
designate.setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local source = require('designate.source')
local harvest = require('designate.harvest')

local passed, failed = 0, 0

local function check(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print('ok   - ' .. name)
  else
    failed = failed + 1
    print('FAIL - ' .. name .. '\n       ' .. tostring(err))
  end
end

local function eq(actual, expected, what)
  if not vim.deep_equal(actual, expected) then
    error(('%s: expected %s, got %s'):format(
      what or 'value', vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

--- Drain scheduled callbacks: the core defers every source callback onto the
--- main loop, which does not run on its own inside a headless -l script.
local function settle()
  for _ = 1, 20 do
    vim.wait(1, function() return false end)
  end
end

--- A stub source recording what the core asked it for.
--- @param behaviour table overrides for resolve/list/load results
local function stub(name, behaviour)
  behaviour = behaviour or {}
  local log = { resolve = 0, list = 0, loaded = {} }

  designate.register_source(name, {
    resolve = function(arg, cb)
      log.resolve = log.resolve + 1
      log.resolve_arg = arg
      if behaviour.resolve_error then
        cb(nil, behaviour.resolve_error)
        return
      end
      cb(behaviour.changelist or {
        id = '42',
        title = 'Stub changelist',
        meta = { project = 'acme/web' },
      })
    end,

    list = function(changelist, cb)
      log.list = log.list + 1
      log.list_changelist = changelist
      if behaviour.list_error then
        cb(nil, behaviour.list_error)
        return
      end
      cb(behaviour.items or {
        { path = 'src/auth.ts', status = 'modified', additions = 2, deletions = 1 },
        { path = 'src/util.ts', status = 'added', additions = 5, deletions = 0 },
      })
    end,

    load = function(_, item, cb)
      table.insert(log.loaded, item.path)
      if behaviour.load_error then
        cb(nil, behaviour.load_error)
        return
      end
      local content = behaviour.content and behaviour.content[item.path]
      cb(content or { head = { 'head one', 'head two' }, base = { 'base one' } })
    end,
  })

  return log
end

local function reset()
  session.clear()
  vim.cmd('silent! only')
end

-- Registration ---------------------------------------------------------------

check('a source must define all three callbacks', function()
  eq(pcall(designate.register_source, 'bad', {}), false, 'empty spec rejected')
  eq(pcall(designate.register_source, 'bad', { resolve = function() end }), false,
    'partial spec rejected')
  eq(pcall(designate.register_source, '', {
    resolve = function() end, list = function() end, load = function() end,
  }), false, 'empty name rejected')
end)

check('registered sources appear in source_names, sorted', function()
  stub('zebra')
  local names = designate.source_names()
  eq(vim.tbl_contains(names, 'buffers'), true, 'built-in buffers source')
  eq(vim.tbl_contains(names, 'git'), true, 'built-in git source')
  eq(vim.tbl_contains(names, 'zebra'), true, 'custom source')
  local sorted = vim.deepcopy(names)
  table.sort(sorted)
  eq(names, sorted, 'sorted')
end)

-- Review flow ----------------------------------------------------------------

check('review resolves then lists, passing the argument through verbatim', function()
  reset()
  local log = stub('flow')
  designate.review('flow', 'my-arg', function() end)
  settle()

  eq(log.resolve, 1, 'resolve called once')
  eq(log.resolve_arg, 'my-arg', 'argument passed through')
  eq(log.list, 1, 'list called once')
  eq(log.list_changelist.id, '42', 'list handed the resolved changelist')

  local current = source.current()
  eq(current.source, 'flow', 'current source name')
  eq(#current.items, 2, 'items recorded')
end)

check('load is lazy: listing a changelist fetches no content', function()
  reset()
  local log = stub('lazy')
  designate.review('lazy', nil, function() end)
  settle()
  eq(log.loaded, {}, 'no item loaded yet')

  source.open_path('src/auth.ts')
  settle()
  eq(log.loaded, { 'src/auth.ts' }, 'only the opened item loaded')
end)

check('resolve reporting an error aborts without touching the session', function()
  reset()
  local before = source.current()
  stub('failing_resolve', { resolve_error = 'no such pull request' })
  designate.review('failing_resolve', nil, function() end)
  settle()
  eq(source.current(), before, 'no changelist adopted')
end)

check('list reporting an error aborts without adopting the changelist', function()
  reset()
  local before = source.current()
  stub('failing_list', { list_error = 'network unreachable' })
  designate.review('failing_list', nil, function() end)
  settle()
  eq(source.current(), before, 'no changelist adopted')
end)

check('an unknown source is reported, not raised', function()
  reset()
  local ok = pcall(designate.review, 'nonexistent', nil, function() end)
  eq(ok, true, 'no error raised')
end)

-- Materializing --------------------------------------------------------------

check('a two-sided item opens base and head in a diff split', function()
  reset()
  stub('twosided')
  designate.review('twosided', nil, function() end)
  settle()
  source.open_path('src/auth.ts')
  settle()

  local names = {}
  local diffs = 0
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local n = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if n:match('^designate://') then
      table.insert(names, n)
      if vim.wo[win].diff then
        diffs = diffs + 1
      end
    end
  end
  table.sort(names)
  eq(names, {
    'designate://twosided/42/base/src/auth.ts',
    'designate://twosided/42/head/src/auth.ts',
  }, 'both sides materialized')
  eq(diffs, 2, 'both windows in diff mode')
end)

check('a head-only item opens a single buffer, no diff', function()
  reset()
  stub('headonly', { content = { ['src/auth.ts'] = { head = { 'only head' } } } })
  designate.review('headonly', nil, function() end)
  settle()
  source.open_path('src/auth.ts')
  settle()

  local buf = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(buf), 'designate://headonly/42/head/src/auth.ts', 'buffer name')
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'only head' }, 'content')
  eq(vim.wo[0].diff, false, 'no diff mode')
end)

check('a deleted file with only a base still opens', function()
  reset()
  stub('baseonly', { content = { ['src/auth.ts'] = { base = { 'gone now' } } } })
  designate.review('baseonly', nil, function() end)
  settle()
  source.open_path('src/auth.ts')
  settle()

  local buf = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(buf), 'designate://baseonly/42/base/src/auth.ts', 'buffer name')
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'gone now' }, 'content')
end)

check('materialized buffers are read-only scratch buffers with a filetype', function()
  reset()
  stub('typed', { items = { { path = 'src/main.lua', status = 'modified' } },
    content = { ['src/main.lua'] = { head = { 'local x = 1' } } } })
  designate.review('typed', nil, function() end)
  settle()
  source.open_path('src/main.lua')
  settle()

  local buf = vim.api.nvim_get_current_buf()
  eq(vim.bo[buf].filetype, 'lua', 'filetype from the path')
  eq(vim.bo[buf].buftype, 'nofile', 'scratch buffer')
  eq(vim.bo[buf].modifiable, false, 'read-only')
end)

check('reopening an item reuses the buffer and keeps its annotations', function()
  reset()
  local log = stub('reuse', { content = { ['src/auth.ts'] = { head = { 'a', 'b' } } } })
  designate.review('reuse', nil, function() end)
  settle()

  source.open_path('src/auth.ts')
  settle()
  local first = vim.api.nvim_get_current_buf()
  session.add(first, { 0, 0, 0, 1 }, 'comment', { body = 'keep me' })

  vim.cmd('enew')
  source.open_path('src/auth.ts')
  settle()

  eq(vim.api.nvim_get_current_buf(), first, 'same buffer reused')
  eq(session.count(), 1, 'annotation survived reopening')
  eq(#log.loaded, 2, 'load called again, but the buffer was not rebuilt')
end)

check('a load error opens nothing', function()
  reset()
  stub('failing_load', { load_error = 'blob not found' })
  designate.review('failing_load', nil, function() end)
  settle()
  local before = vim.api.nvim_get_current_buf()
  source.open_path('src/auth.ts')
  settle()
  eq(vim.api.nvim_get_current_buf(), before, 'no buffer opened')
end)

check('opening a path outside the changelist is reported, not raised', function()
  reset()
  stub('scoped')
  designate.review('scoped', nil, function() end)
  settle()
  eq(pcall(source.open_path, 'nope.ts'), true, 'no error raised')
end)

-- Provenance -----------------------------------------------------------------

check('changelist and item meta reach harvested entries', function()
  reset()
  stub('provenance', {
    items = { { path = 'src/auth.ts', status = 'modified', meta = { old_path = 'src/old.ts' } } },
    content = { ['src/auth.ts'] = { head = { 'x' } } },
  })
  designate.review('provenance', nil, function() end)
  settle()
  source.open_path('src/auth.ts')
  settle()

  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'note' })

  local e = harvest.entries()[1]
  eq(e.source, 'provenance', 'source name')
  eq(e.file, 'src/auth.ts', 'path')
  eq(e.meta.project, 'acme/web', 'changelist meta')
  eq(e.meta.old_path, 'src/old.ts', 'item meta')
end)

check('diffed sides are distinguishable by meta.side', function()
  reset()
  stub('sides')
  designate.review('sides', nil, function() end)
  settle()
  source.open_path('src/auth.ts')
  settle()

  local sides = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name:match('^designate://sides/') then
      sides[session.target(buf).meta.side] = true
    end
  end
  eq(sides, { base = true, head = true }, 'both sides tagged')
end)

-- The buffers source ---------------------------------------------------------

check('the buffers source lists open files and annotates them directly', function()
  reset()
  local tmp = vim.fn.tempname() .. '.lua'
  vim.fn.writefile({ 'local x = 1' }, tmp)
  vim.cmd('edit ' .. tmp)
  local real = vim.api.nvim_get_current_buf()

  designate.review('buffers', nil, function() end)
  settle()

  local current = source.current()
  eq(current.source, 'buffers', 'source name')
  local found = false
  for _, item in ipairs(current.items) do
    if item.buf == real then
      found = true
      -- A live buffer means the core annotates the file itself, not a copy.
      source.open_item(item)
      settle()
    end
  end
  eq(found, true, 'the open buffer is listed')
  eq(vim.api.nvim_get_current_buf(), real, 'the real buffer is used, not a scratch copy')
  eq(session.target(real).source, 'buffers', 'registered as a target')

  vim.fn.delete(tmp)
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
