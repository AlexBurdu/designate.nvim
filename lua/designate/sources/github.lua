-- The `github` source: review a pull request.
--
--   :DesignateReview github               -- the PR for the current branch
--   :DesignateReview github 42
--   :DesignateReview github https://github.com/owner/repo/pull/42
--   :DesignateReview github owner/repo#42
--
-- Review output never goes back to GitHub. A pull request is content to read,
-- and annotations go wherever the configured sink sends them, so none of the
-- usual difficulty of mapping comments onto diff positions arises here.
--
-- Shells out to `gh`, which supplies authentication.

local M = {}

--- Command runner, overridable so tests can drive the source without a network
--- or a `gh` binary. `fn(args, cb)` must call `cb(stdout)` or `cb(nil, err)`.
M.executor = nil

local function run(args, cb)
  if M.executor then
    M.executor(args, cb)
    return
  end
  if vim.fn.executable('gh') ~= 1 then
    cb(nil, '`gh` is not installed')
    return
  end
  vim.system(args, { text = true }, function(res)
    if res.code ~= 0 then
      local err = vim.trim(res.stderr or '')
      cb(nil, err ~= '' and err or ('`gh` exited %d'):format(res.code))
      return
    end
    cb(res.stdout or '')
  end)
end

local function run_json(args, cb)
  run(args, function(out, err)
    if not out then
      cb(nil, err)
      return
    end
    local ok, decoded = pcall(vim.json.decode, out)
    if not ok then
      cb(nil, 'could not parse the response from `gh`')
      return
    end
    cb(decoded)
  end)
end

--- Pull a PR number and an `owner/repo` out of the user's argument.
local function parse_arg(arg)
  arg = arg and vim.trim(arg) or ''
  if arg == '' then
    return nil, nil -- infer both from the current branch and directory
  end

  local owner, repo, number = arg:match('github%.com/([^/]+)/([^/]+)/pull/(%d+)')
  if owner then
    return number, owner .. '/' .. repo
  end

  owner, repo, number = arg:match('^([^/#%s]+)/([^/#%s]+)#(%d+)$')
  if owner then
    return number, owner .. '/' .. repo
  end

  if arg:match('^%d+$') then
    return arg, nil
  end

  return nil, nil
end

local status_map = {
  added = 'added',
  removed = 'deleted',
  modified = 'modified',
  renamed = 'renamed',
  copied = 'copied',
  changed = 'modified',
  unchanged = 'modified',
}

function M.register(source)
  source.register_source('github', {
    resolve = function(arg, cb)
      local number, repo = parse_arg(arg)

      local args = { 'gh', 'pr', 'view' }
      if number then
        table.insert(args, number)
      end
      if repo then
        vim.list_extend(args, { '-R', repo })
      end
      vim.list_extend(args, {
        '--json', 'number,title,headRefOid,baseRefOid,headRefName,baseRefName,url',
      })

      run_json(args, function(pr, err)
        if not pr or not pr.number then
          cb(nil, err or 'no pull request found for this branch')
          return
        end

        -- `gh` reports the canonical URL, which names the repository even when
        -- the user gave only a number.
        local resolved = repo or (pr.url or ''):match('github%.com/([^/]+/[^/]+)/pull/')
        if not resolved then
          cb(nil, 'could not determine the repository')
          return
        end

        cb({
          id = tostring(pr.number),
          title = ('#%d %s'):format(pr.number, pr.title or ''),
          meta = {
            repo = resolved,
            number = pr.number,
            head_sha = pr.headRefOid,
            base_sha = pr.baseRefOid,
            head_ref = pr.headRefName,
            base_ref = pr.baseRefName,
            url = pr.url,
          },
        })
      end)
    end,

    list = function(changelist, cb)
      run_json({
        'gh', 'api', ('repos/%s/pulls/%d/files'):format(
          changelist.meta.repo, changelist.meta.number),
        '--paginate',
      }, function(files, err)
        if not files then
          cb(nil, err)
          return
        end
        local items = {}
        for _, f in ipairs(files) do
          table.insert(items, {
            path = f.filename,
            status = status_map[f.status] or 'modified',
            additions = f.additions,
            deletions = f.deletions,
            meta = f.previous_filename and { old_path = f.previous_filename } or nil,
          })
        end
        cb(items)
      end)
    end,

    load = function(changelist, item, cb)
      local repo = changelist.meta.repo
      local base_path = (item.meta and item.meta.old_path) or item.path

      --- Fetch one side's blob as raw text.
      local function blob(path, ref, done)
        run({
          'gh', 'api',
          ('repos/%s/contents/%s?ref=%s'):format(repo, vim.uri_encode(path), ref),
          '-H', 'Accept: application/vnd.github.raw',
        }, function(out)
          if not out then
            done(nil)
            return
          end
          done(vim.split((out:gsub('\n$', '')), '\n', { plain = true }))
        end)
      end

      local content = {}
      local pending = 2
      local function done()
        pending = pending - 1
        if pending == 0 then
          if not content.head and not content.base then
            cb(nil, 'could not fetch file contents')
            return
          end
          cb(content)
        end
      end

      -- An added file has no base side; a deleted one has no head side.
      if item.status == 'added' then
        done()
      else
        blob(base_path, changelist.meta.base_sha, function(lines)
          content.base = lines
          done()
        end)
      end

      if item.status == 'deleted' then
        done()
      else
        blob(item.path, changelist.meta.head_sha, function(lines)
          content.head = lines
          done()
        end)
      end
    end,
  })
end

return M
