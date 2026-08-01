-- Headless spec: nvim --headless -u NONE -l tests/github_spec.lua
--
-- The `gh` command runner is replaced with a stub returning recorded responses,
-- so this spec touches no network and needs no `gh` binary.

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
designate.setup({ float = false, recovery = { enabled = false } })

local session = require('designate.session')
local source = require('designate.source')
local github = require('designate.sources.github')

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

local function settle()
  for _ = 1, 40 do
    vim.wait(1, function() return false end)
  end
end

-- Recorded responses, shaped as the real `gh` returns them ------------------

local PR_JSON = vim.json.encode({
  number = 42,
  title = 'Fix auth redirect',
  headRefOid = 'headsha',
  baseRefOid = 'basesha',
  headRefName = 'fix-auth',
  baseRefName = 'main',
  url = 'https://github.com/acme/web/pull/42',
})

local FILES_JSON = vim.json.encode({
  { filename = 'src/auth.ts', status = 'modified', additions = 12, deletions = 3 },
  { filename = 'src/new.ts', status = 'added', additions = 5, deletions = 0 },
  { filename = 'src/old.ts', status = 'removed', additions = 0, deletions = 9 },
  {
    filename = 'src/renamed.ts',
    status = 'renamed',
    additions = 1,
    deletions = 1,
    previous_filename = 'src/before.ts',
  },
})

--- Install a stub runner and record every command it is handed.
local function stub_gh(overrides)
  overrides = overrides or {}
  local calls = {}
  github.executor = function(args, cb)
    table.insert(calls, table.concat(args, ' '))
    local joined = table.concat(args, ' ')

    if overrides.fail then
      cb(nil, overrides.fail)
      return
    end
    if joined:match('gh pr view') then
      cb(overrides.pr or PR_JSON)
    elseif joined:match('/pulls/%d+/files') then
      cb(overrides.files or FILES_JSON)
    elseif joined:match('/contents/') then
      local ref = joined:match('ref=(%S+)')
      local path = joined:match('/contents/([^?]+)')
      if overrides.blob_fail then
        cb(nil, 'not found')
      else
        cb(('%s at %s\nsecond line\n'):format(path, ref))
      end
    else
      cb(nil, 'unexpected command: ' .. joined)
    end
  end
  return calls
end

local function reset()
  session.clear()
  vim.cmd('silent! only')
  vim.cmd('enew')
end

local function review(arg)
  reset()
  designate.review('github', arg, function() end)
  settle()
  return source.current()
end

-- Resolve --------------------------------------------------------------------

check('a bare review asks gh for the current branch pull request', function()
  local calls = stub_gh()
  local current = review(nil)
  eq(calls[1]:match('^gh pr view %-%-json') ~= nil, true, 'no PR number passed')
  eq(current.changelist.id, '42', 'changelist id')
  eq(current.changelist.title, '#42 Fix auth redirect', 'title')
end)

check('a PR number is passed through to gh', function()
  local calls = stub_gh()
  review('42')
  eq(calls[1]:match('gh pr view 42') ~= nil, true, 'number passed')
  eq(calls[1]:match('%-R') == nil, true, 'no repo override for a bare number')
end)

check('a pull request URL supplies the repository', function()
  local calls = stub_gh()
  review('https://github.com/acme/web/pull/42')
  eq(calls[1]:match('gh pr view 42 %-R acme/web') ~= nil, true, 'number and repo passed')
end)

check('owner/repo#number is accepted', function()
  local calls = stub_gh()
  review('acme/web#42')
  eq(calls[1]:match('gh pr view 42 %-R acme/web') ~= nil, true, 'number and repo passed')
end)

check('the repository is recovered from the canonical URL gh reports', function()
  stub_gh()
  local current = review('42')
  eq(current.changelist.meta.repo, 'acme/web', 'repo')
  eq(current.changelist.meta.head_sha, 'headsha', 'head sha')
  eq(current.changelist.meta.base_sha, 'basesha', 'base sha')
end)

check('a gh failure is reported and adopts no changelist', function()
  reset()
  stub_gh({ fail = 'gh: not authenticated' })
  local before = source.current()
  designate.review('github', '1', function() end)
  settle()
  eq(source.current(), before, 'no changelist adopted')
end)

check('unparseable output is reported, not raised', function()
  reset()
  stub_gh({ pr = 'not json at all' })
  local before = source.current()
  local ok = pcall(designate.review, 'github', '1', function() end)
  settle()
  eq(ok, true, 'no error raised')
  eq(source.current(), before, 'no changelist adopted')
end)

-- List -----------------------------------------------------------------------

check('files are listed with statuses mapped to the core vocabulary', function()
  local calls = stub_gh()
  local current = review('42')
  eq(calls[2], 'gh api repos/acme/web/pulls/42/files --paginate', 'files command')

  local status = {}
  for _, item in ipairs(current.items) do
    status[item.path] = item.status
  end
  eq(status, {
    ['src/auth.ts'] = 'modified',
    ['src/new.ts'] = 'added',
    ['src/old.ts'] = 'deleted',
    ['src/renamed.ts'] = 'renamed',
  }, 'statuses')
end)

check('a rename records the previous path', function()
  stub_gh()
  local current = review('42')
  for _, item in ipairs(current.items) do
    if item.path == 'src/renamed.ts' then
      eq(item.meta.old_path, 'src/before.ts', 'old path')
      return
    end
  end
  error('renamed item not listed')
end)

-- Load -----------------------------------------------------------------------

check('a modified file fetches both blobs at the right refs', function()
  local calls = stub_gh()
  review('42')
  source.open_path('src/auth.ts')
  settle()

  local fetched = {}
  for _, c in ipairs(calls) do
    local path, ref = c:match('/contents/([^?]+)%?ref=(%S+)')
    if path then
      fetched[path .. '@' .. ref] = true
    end
  end
  eq(fetched, {
    ['src/auth.ts@basesha'] = true,
    ['src/auth.ts@headsha'] = true,
  }, 'both sides fetched')
end)

check('an added file fetches only the head blob', function()
  local calls = stub_gh()
  review('42')
  local before = #calls
  source.open_path('src/new.ts')
  settle()

  local refs = {}
  for i = before + 1, #calls do
    local ref = calls[i]:match('ref=(%S+)')
    if ref then
      table.insert(refs, ref)
    end
  end
  eq(refs, { 'headsha' }, 'head only')
end)

check('a deleted file fetches only the base blob', function()
  local calls = stub_gh()
  review('42')
  local before = #calls
  source.open_path('src/old.ts')
  settle()

  local refs = {}
  for i = before + 1, #calls do
    local ref = calls[i]:match('ref=(%S+)')
    if ref then
      table.insert(refs, ref)
    end
  end
  eq(refs, { 'basesha' }, 'base only')
end)

check('a renamed file fetches the old path on the base side', function()
  local calls = stub_gh()
  review('42')
  local before = #calls
  source.open_path('src/renamed.ts')
  settle()

  local fetched = {}
  for i = before + 1, #calls do
    local path, ref = calls[i]:match('/contents/([^?]+)%?ref=(%S+)')
    if path then
      fetched[ref] = path
    end
  end
  eq(fetched, {
    basesha = 'src/before.ts',
    headsha = 'src/renamed.ts',
  }, 'old path on the base side')
end)

check('fetched content lands in a materialized buffer', function()
  stub_gh()
  review('42')
  source.open_path('src/new.ts')
  settle()
  local buf = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(buf), 'designate://github/42/head/src/new.ts', 'buffer name')
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    { 'src/new.ts at headsha', 'second line' }, 'content')
  eq(vim.bo[buf].filetype, 'typescript', 'filetype from the path')
end)

check('a blob fetch failure opens nothing', function()
  stub_gh({ blob_fail = true })
  review('42')
  local before = vim.api.nvim_get_current_buf()
  source.open_path('src/auth.ts')
  settle()
  eq(vim.api.nvim_get_current_buf(), before, 'no buffer opened')
end)

-- Provenance -----------------------------------------------------------------

check('harvested entries carry the pull request provenance', function()
  stub_gh()
  review('42')
  source.open_path('src/new.ts')
  settle()

  local buf = vim.api.nvim_get_current_buf()
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'check this' })

  local e = require('designate.harvest').entries()[1]
  eq(e.source, 'github', 'source')
  eq(e.file, 'src/new.ts', 'path')
  eq(e.meta.repo, 'acme/web', 'repo')
  eq(e.meta.number, 42, 'pr number')
  eq(e.meta.url, 'https://github.com/acme/web/pull/42', 'url')
end)

github.executor = nil

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
