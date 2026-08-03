-- Headless spec: nvim --headless -u NONE -l tests/prompt_spec.lua
--
-- Which sink a harvest goes to when the invocation names none. `<Leader>ry` and
-- a bare `:DesignateHarvest` take no argument, so with more than one sink
-- registered something has to decide — and deciding silently is only defensible
-- while there is nothing to decide between.
--
-- Its own spec because the sink registry is module state with no way to
-- unregister: these checks care how many sinks exist, so they need a process
-- that no other spec has been registering sinks in.

vim.opt.runtimepath:append(vim.fn.fnamemodify('.', ':p'))

local designate = require('designate')
local session = require('designate.session')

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

local function fixture(lines, path)
  session.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  session.register_target(buf, { source = 'buffers', path = path or 'src/main.lua' })
  return buf
end

--- Register a sink that records what it was handed and returns `result`.
local function recording_sink(name, result)
  local record = { calls = 0, entries = nil }
  designate.register_sink(name, function(entries)
    record.calls = record.calls + 1
    record.entries = entries
    return result
  end)
  return record
end

--- Answer the next `vim.ui.select` with `answer` — an item, or nil to cancel —
--- and record what was offered.
local function stub_select(answer)
  local record = { calls = 0, items = nil, prompt = nil }
  vim.ui.select = function(items, opts, on_choice)
    record.calls = record.calls + 1
    record.items = items
    record.prompt = opts and opts.prompt
    on_choice(answer)
  end
  return record
end

--- Harvest through the command, which is what the keymap invokes.
local function harvest_via_command(harvest_config, cmd)
  designate.setup({
    float = false,
    recovery = { enabled = false },
    harvest = harvest_config,
  })
  vim.cmd(cmd or 'DesignateHarvest')
end

-- 'multiple' -------------------------------------------------------------------

check('one sink is no choice, so nothing is asked', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local asked = stub_select(nil)
  harvest_via_command({ default_sink = 'clipboard', prompt = 'multiple' })
  eq(asked.calls, 0, 'not asked')
  eq(session.count(), 0, 'harvested straight to the default sink')
end)

check('a second sink makes the harvest ask which one', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local chosen = recording_sink('chosen', true)
  local asked = stub_select('chosen')
  harvest_via_command({ default_sink = 'clipboard', prompt = 'multiple' })
  eq(asked.calls, 1, 'asked once')
  eq(asked.items[1], 'clipboard', 'the default is offered first')
  eq(vim.tbl_contains(asked.items, 'chosen'), true, 'the new sink is offered')
  eq(chosen.calls, 1, 'the chosen sink ran')
  eq(session.count(), 0, 'session cleared')
end)

check('declining to choose leaves every annotation in place', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local unwanted = recording_sink('unwanted', true)
  local asked = stub_select(nil)
  harvest_via_command({ default_sink = 'clipboard', prompt = 'multiple' })
  eq(asked.calls, 1, 'asked')
  eq(unwanted.calls, 0, 'no sink ran')
  eq(session.count(), 1, 'annotation survives')
end)

-- Explicit choices -------------------------------------------------------------

check('naming a sink outright is never second-guessed', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local named = recording_sink('named', true)
  local asked = stub_select(nil)
  harvest_via_command({ default_sink = 'clipboard', prompt = true }, 'DesignateHarvest named')
  eq(asked.calls, 0, 'not asked')
  eq(named.calls, 1, 'the named sink ran')
end)

check('prompt = false always goes straight to the default sink', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local default = recording_sink('always_default', true)
  local asked = stub_select(nil)
  harvest_via_command({ default_sink = 'always_default', prompt = false })
  eq(asked.calls, 0, 'not asked')
  eq(default.calls, 1, 'the default sink ran')
end)

check('prompt = true asks even when only one sink could be meant', function()
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local asked = stub_select('clipboard')
  harvest_via_command({ default_sink = 'clipboard', prompt = true })
  eq(asked.calls, 1, 'asked')
  eq(asked.prompt, 'Harvest to:', 'prompt text')
  eq(session.count(), 0, 'harvested to the chosen sink')
end)

-- Scope ------------------------------------------------------------------------

check('the scope survives the question', function()
  -- The bang is read before the prompt opens and must still be in force when
  -- the answer arrives, or answering would quietly widen the harvest to the
  -- whole session.
  local b1 = fixture({ 'alpha' }, 'a.lua')
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { 'beta' })
  session.register_target(b2, { source = 'buffers', path = 'b.lua' })
  session.add(b1, { 0, 0, 0, 5 }, 'comment', { body = 'in a' })
  session.add(b2, { 0, 0, 0, 4 }, 'comment', { body = 'in b' })
  vim.api.nvim_win_set_buf(0, b1)

  local scoped = recording_sink('scoped_prompt', true)
  stub_select('scoped_prompt')
  harvest_via_command({ default_sink = 'clipboard', prompt = 'multiple' }, 'DesignateHarvest!')
  eq(#scoped.entries, 1, 'only the current buffer')
  eq(scoped.entries[1].file, 'a.lua', 'file')
  eq(session.count(), 1, 'the other buffer keeps its annotation')
end)

check('a range survives the question too', function()
  local buf = fixture({ 'one', 'two', 'three', 'four' })
  session.add(buf, { 0, 0, 0, 3 }, 'comment', { body = 'first' })
  session.add(buf, { 2, 0, 2, 5 }, 'comment', { body = 'third' })

  local ranged = recording_sink('ranged_prompt', true)
  stub_select('ranged_prompt')
  harvest_via_command({ default_sink = 'clipboard', prompt = 'multiple' }, '2,4DesignateHarvest')
  eq(#ranged.entries, 1, 'only annotations inside the range')
  eq(ranged.entries[1].text, 'third', 'the right one')
  eq(session.count(), 1, 'the out-of-range annotation survives')
end)

-- The programmatic API ---------------------------------------------------------

check('designate.harvest never prompts, so it stays synchronous', function()
  -- A caller that already decided in code is not a user to be asked, and an API
  -- that sometimes returns nothing because a picker opened is unusable.
  local buf = fixture({ 'x' })
  session.add(buf, { 0, 0, 0, 1 }, 'comment', { body = 'a' })
  local api_sink = recording_sink('api_default', true)
  designate.setup({
    float = false,
    recovery = { enabled = false },
    harvest = { default_sink = 'api_default', prompt = true },
  })
  local asked = stub_select(nil)
  eq(designate.harvest({}), true, 'reports consumption')
  eq(asked.calls, 0, 'not asked')
  eq(api_sink.calls, 1, 'the default sink ran')
end)

print(('\n%d passed, %d failed'):format(passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
end
vim.cmd('qall!')
