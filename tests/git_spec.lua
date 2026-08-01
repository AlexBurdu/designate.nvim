-- Headless spec: nvim --headless -u NONE -l tests/git_spec.lua
--
-- Drives the git source against a real throwaway repository, so the shelled-out
-- commands are exercised as written. No network.

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
designate.setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local source = require('designate.source')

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

--- Wait for a condition the async source callbacks will eventually satisfy.
local function until_true(fn, what)
  if not vim.wait(5000, fn, 10) then
    error('timed out waiting for ' .. (what or 'condition'), 2)
  end
end

-- Fixture repository ---------------------------------------------------------

local repo = vim.fn.tempname()
vim.fn.mkdir(repo, 'p')

local function git(...)
  local args = { 'git', '-C', repo }
  for _, a in ipairs({ ... }) do
    table.insert(args, a)
  end
  local res = vim.system(args, { text = true }):wait()
  if res.code ~= 0 then
    error(('git %s failed: %s'):format(table.concat({ ... }, ' '), res.stderr))
  end
  return res.stdout
end

local function write(path, lines)
  vim.fn.mkdir(vim.fn.fnamemodify(repo .. '/' .. path, ':h'), 'p')
  vim.fn.writefile(lines, repo .. '/' .. path)
end

git('init', '-q', '-b', 'main')
git('config', 'user.email', 'spec@example.invalid')
git('config', 'user.name', 'Spec')

write('src/keep.lua', { 'local keep = 1', 'return keep' })
write('src/gone.lua', { 'local gone = true' })
git('add', '-A')
git('commit', '-q', '-m', 'first')

write('src/keep.lua', { 'local keep = 2', 'return keep' })
write('src/added.lua', { 'local added = true' })
vim.fn.delete(repo .. '/src/gone.lua')
git('add', '-A')
git('commit', '-q', '-m', 'second')

-- Run every review from inside the fixture repo.
local original_cwd = vim.fn.getcwd()
vim.cmd('cd ' .. repo)

local function reset()
  session.clear()
  vim.cmd('silent! only')
  vim.cmd('enew')
end

local function review(arg)
  reset()
  local done = false
  designate.review('git', arg, function() done = true end)
  until_true(function() return done end, 'review to finish')
  return source.current()
end

local function open(path)
  local before = vim.api.nvim_get_current_buf()
  source.open_path(path)
  until_true(function()
    return vim.api.nvim_get_current_buf() ~= before
  end, 'item to open')
end

-- Resolve --------------------------------------------------------------------

check('a bare review compares the working tree against HEAD', function()
  write('src/keep.lua', { 'local keep = 3', 'return keep' })
  local current = review(nil)
  eq(current.changelist.meta.base, 'HEAD', 'base')
  eq(current.changelist.meta.head, 'working tree', 'head')
  local paths = vim.tbl_map(function(i) return i.path end, current.items)
  eq(paths, { 'src/keep.lua' }, 'listed files')
  -- Restore, so later cases see a clean tree.
  write('src/keep.lua', { 'local keep = 2', 'return keep' })
end)

check('a single revision compares the working tree against it', function()
  local current = review('HEAD~1')
  eq(current.changelist.meta.base, 'HEAD~1', 'base')
  eq(current.changelist.meta.head, 'working tree', 'head')
end)

check('a two-dot range compares two revisions', function()
  local current = review('HEAD~1..HEAD')
  eq(current.changelist.meta.base, 'HEAD~1', 'base')
  eq(current.changelist.meta.head, 'HEAD', 'head')
end)

check('a three-dot range resolves the merge base', function()
  local sha = vim.trim(git('rev-parse', 'HEAD~1'))
  local current = review('HEAD~1...HEAD')
  eq(current.changelist.meta.base, sha, 'base resolved to the merge base sha')
  eq(current.changelist.meta.head, 'HEAD', 'head')
end)

-- List -----------------------------------------------------------------------

check('statuses are reported per file', function()
  local current = review('HEAD~1..HEAD')
  local status = {}
  for _, item in ipairs(current.items) do
    status[item.path] = item.status
  end
  eq(status, {
    ['src/keep.lua'] = 'modified',
    ['src/added.lua'] = 'added',
    ['src/gone.lua'] = 'deleted',
  }, 'statuses')
end)

-- Load -----------------------------------------------------------------------

check('a modified file opens as a diff of both revisions', function()
  review('HEAD~1..HEAD')
  open('src/keep.lua')

  local contents = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    local side = name:match('designate://git/[^/]+/(%a+)/')
    if side then
      contents[side] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
  eq(contents.base, { 'local keep = 1', 'return keep' }, 'base content')
  eq(contents.head, { 'local keep = 2', 'return keep' }, 'head content')
end)

check('an added file has no base side', function()
  review('HEAD~1..HEAD')
  open('src/added.lua')
  local buf = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(buf):match('/(%a+)/src'), 'head', 'head side only')
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'local added = true' }, 'content')
end)

check('a deleted file has no head side', function()
  review('HEAD~1..HEAD')
  open('src/gone.lua')
  local buf = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(buf):match('/(%a+)/src'), 'base', 'base side only')
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'local gone = true' }, 'content')
end)

check('working-tree review reads the head side from disk', function()
  write('src/keep.lua', { 'local keep = 99', 'return keep' })
  review(nil)
  open('src/keep.lua')

  local head
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.api.nvim_buf_get_name(buf):match('/head/') then
      head = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
  eq(head, { 'local keep = 99', 'return keep' }, 'head read from the working tree')
  write('src/keep.lua', { 'local keep = 2', 'return keep' })
end)

-- Provenance -----------------------------------------------------------------

check('harvested entries carry the git source and revisions', function()
  review('HEAD~1..HEAD')
  open('src/added.lua')
  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 6, 0, 11 }, 'comment', { body = 'name it something else' })

  local e = require('designate.harvest').entries()[1]
  eq(e.source, 'git', 'source')
  eq(e.file, 'src/added.lua', 'path')
  eq(e.meta.base, 'HEAD~1', 'base revision')
  eq(e.meta.head, 'HEAD', 'head revision')
  eq(e.text, 'name it something else', 'text')
end)

-- Failure --------------------------------------------------------------------

check('an unknown revision is reported, not raised', function()
  reset()
  local ok = pcall(designate.review, 'git', 'no-such-rev', function() end)
  vim.wait(500, function() return false end)
  eq(ok, true, 'no error raised')
end)

vim.cmd('cd ' .. original_cwd)
vim.fn.delete(repo, 'rf')

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
