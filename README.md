# designate.nvim

Review code in Neovim without writing a single byte into it.

Annotations are anchored to **extmarks**, not to line numbers and not to markup
in the buffer text. Annotated source still compiles, `git diff` stays empty, and
comments follow the code as you edit around them.

Anything you can put a cursor in can be annotated, including buffers another
plugin owns — an `oil.nvim` directory listing, a `fugitive://` object — and an
annotation outlives the buffer it was made in.

```
 SOURCES ──▶ SESSION (targets + annotations) ──▶ SINKS
 buffers          extmark-anchored                clipboard
 git                                              <your own>
 github
 <your own>
```

Both ends are pluggable; everything between them is core and source-agnostic.
Review output **never** goes back to the system the code came from — GitHub is
*a source*, not a destination. Your comments go to the sinks you register, or to
the clipboard.

## Install

lazy.nvim:

```lua
{
  'AlexBurdu/designate.nvim',
  config = function()
    require('designate').setup({})
  end,
}
```

Requires Neovim 0.10+. The `github` source additionally needs the
[`gh`](https://cli.github.com) CLI on `PATH`; nothing else has dependencies.

## Commands

| Command | |
|---|---|
| `:DesignateReview [source] [arg]` | start reviewing a changelist |
| `:DesignatePanel` | toggle the side panel |
| `:DesignateHarvest[!] [sink]` | send annotations to a sink (`!` = current buffer only; accepts a range) |
| `:DesignatePaths [relative\|absolute]` | how paths are shown and harvested; no argument toggles |
| `:DesignateClear` | drop every annotation in the session |

Source and sink names complete on the command line.

## Keymaps

Default prefix `<Leader>r`; every key is configurable, and `prefix = false`
registers none of them.

| Key | Mode | Action |
|---|---|---|
| `<Leader>rc` | n/v | comment on the line or selection |
| `<Leader>rh` | n/v | highlight |
| `<Leader>ri` | n/v | propose an insertion |
| `<Leader>rd` | n/v | propose a deletion |
| `<Leader>rs` | n/v | propose a substitution |
| `<Leader>re` | n | edit the annotation under the cursor |
| `<Leader>rx` | n | remove the annotation under the cursor |
| `<Leader>rl` | n | toggle the panel |
| `<Leader>ry` | n | harvest — to the default sink, or a picker once a second sink exists |

In the annotation editor (a floating scratch buffer):

| Key | |
|---|---|
| `<C-s>` | save and close (also works from insert mode) |
| `:w` | save and close |
| `q` / `<C-c>` | discard |
| `:q` | close, but only with nothing left unsaved — `:q!` discards |
| `<Tab>` | switch between the proposed text and the note, for `insert` and `substitute` |

In the panel:

| Key | |
|---|---|
| `<CR>` | jump to the annotation |
| `o` | open it but keep the cursor in the panel |
| `<Tab>` | switch between the annotation list and the changelist's file list |
| `e` | edit the annotation |
| `d` / `x` | remove it |
| `p` | toggle relative / absolute paths (the statusline says which is in force) |
| `R` | refresh |
| `q` | close the panel |

## Kinds

| Kind | Meaning | Carries |
|---|---|---|
| `comment` | a plain remark on a range | `body` |
| `highlight` | draw attention, remark optional | `body` |
| `insert` | propose adding text here | `replacement` |
| `delete` | propose removing this range | `body` (the reason) |
| `substitute` | propose replacing this range | `replacement` |

## Entry schema

What a sink receives: a list of these, in presentation order (grouped by buffer,
ordered by position within each). Field names and `kind` values are deliberately
identical to [critic.nvim](https://github.com/AlexBurdu/critic.nvim), so **a
sink written for critic.nvim works here unmodified**. The rest is additive.

| Field | |
|---|---|
| `file` | path of the annotated target, relative or absolute per `:DesignatePaths` |
| `lnum` `col` `end_lnum` `end_col` | 1-indexed range; all `0` when orphaned |
| `kind` | `comment` \| `highlight` \| `insert` \| `delete` \| `substitute` |
| `text` | critic.nvim-compatible rendering (`old ~> new` for substitutions) |
| `context` | the full first line of the annotated range |
| `body` | what you wrote |
| `replacement` | proposed text, for `insert` and `substitute` |
| `selection` | the annotated text, read live from the buffer |
| `source` | name of the source the target came from |
| `meta` | the source's `changelist.meta` merged with `item.meta`; `nil` for `buffers` |
| `orphaned` | `true` when the anchor is gone, so the position carries no information |

## Sink contract

A sink is **synchronous**: `function(entries) -> boolean`. A truthy return
confirms consumption and the annotations are dropped from the session; falsy or
an error leaves everything untouched. It is called exactly once, inside a
`pcall`. Sinks that need the network can use `vim.system():wait()`.

```lua
local designate = require('designate')

designate.register_sink('notes', function(entries)
  local lines = {}
  for _, e in ipairs(entries) do
    table.insert(lines, ('- [ ] %s:%d — %s'):format(e.file, e.lnum, e.text))
  end
  vim.fn.writefile(lines, vim.fn.expand('~/review-notes.md'), 'a')
  return true -- consumed; annotations are dropped from the session
end)
```

`:DesignateHarvest notes` now routes there, and the name completes on the
command line. There are two sinks registered now, so `<Leader>ry` starts asking
which one you meant — see [Choosing a sink](#choosing-a-sink).

A sink that POSTs somewhere, refusing to consume anything if the request fails:

```lua
designate.register_sink('tracker', function(entries)
  local res = vim.system({
    'curl', '-sf', '-X', 'POST', 'https://reviews.example.com/api/reviews',
    '-H', 'content-type: application/json',
    '--data-binary', '@-',
  }, { stdin = vim.json.encode(entries) }):wait()

  if res.code ~= 0 then
    vim.notify('tracker rejected the review; nothing was cleared', vim.log.levels.ERROR)
    return false -- the session survives, so nothing is lost
  end
  return true
end)
```

## Source contract

A source is a table of three callbacks. All are **callback-style**, because the
interesting sources are network-bound and must not block the editor; a
synchronous source just calls `cb` immediately. Any callback may report failure
with `cb(nil, 'message')`, which is surfaced through `vim.notify` and aborts
that operation without touching the session.

```lua
require('designate').register_source('gitlab', {
  -- Turn a user argument into a changelist. `arg` is whatever follows the
  -- source name in :DesignateReview, or nil meaning "infer from context".
  resolve = function(arg, cb)
    vim.system({ 'glab', 'mr', 'view', arg or '', '--output', 'json' }, { text = true },
      function(res)
        if res.code ~= 0 then
          return cb(nil, vim.trim(res.stderr))
        end
        local mr = vim.json.decode(res.stdout)
        cb({
          id = tostring(mr.iid),
          title = mr.title,
          -- `meta` is opaque to the core and is copied verbatim onto every
          -- harvested entry, so a sink can tell which MR a comment came from.
          meta = { project = mr.project_id, sha = mr.sha, base = mr.diff_refs.base_sha },
        })
      end)
  end,

  -- List the reviewable files.
  list = function(changelist, cb)
    cb({
      { path = 'src/auth.ts', status = 'modified', additions = 12, deletions = 3 },
    })
  end,

  -- Fetch one item's content. Called lazily, only when the file is opened.
  load = function(changelist, item, cb)
    -- `head` and `base` are line arrays. base = nil for an added file, head =
    -- nil for a deleted one. Supply only one side and no diff split is offered.
    cb({ head = { 'line one', 'line two' }, base = { 'line one' } })
  end,
})
```

`:DesignateReview gitlab !456` now works, and `gitlab` completes on the command
line.

Instead of returning content, an item may name a live buffer as `item.buf`, in
which case the core annotates that buffer directly rather than materializing a
copy — this is how the built-in `buffers` source works, and `load` is then never
called.

Everything downstream is core and source-agnostic: scratch buffers, filetype
detection, the diff split, extmark anchoring, the panel, annotating, harvest and
recovery. **A source supplies metadata and bytes; nothing more.**

Because review output never returns to the origin system, a source never has to
compute diff positions, reconcile hunk headers, or care whether a line falls
inside the diff — the hard parts of pull-request comment tooling simply do not
arise.

### Built-in sources

| Name | Argument | |
|---|---|---|
| `buffers` | — | whatever you already have open; the zero-config default |
| `git` | rev or range (`HEAD~3`, `main..`, `main...`) | local diff, no network |
| `github` | PR number, URL, or nothing to infer from the branch | via `gh` |

## Lua API

```lua
local designate = require('designate')

designate.register_sink(name, fn)     -- see "Sink contract"
designate.sink_names()
designate.register_source(name, spec) -- see "Source contract"
designate.source_names()

designate.review(name, arg, cb)       -- as :DesignateReview
designate.harvest(opts)               -- as :DesignateHarvest; opts: { sink, current, range }
designate.entries(opts)               -- build entries without running a sink
designate.annotations()               -- every annotation, in presentation order

designate.session                     -- the low-level store; .path_style(style) too
designate.recovery                    -- .restore(cb), .prompt(), .discard()
designate.config
```

## Configuration

Defaults shown.

```lua
require('designate').setup({
  prefix = '<Leader>r', -- false registers no keymaps at all
  keys = {
    comment = 'c', highlight = 'h', insert = 'i', delete = 'd', substitute = 's',
    edit = 'e', remove = 'x', panel = 'l', harvest = 'y',
  },

  review = {
    default_source = 'buffers',
    diff = true,             -- diff split when a source supplies both sides
    diff_position = 'right', -- which side the head lands on
  },

  harvest = {
    default_sink = 'clipboard',
    prompt = 'multiple', -- ask which sink; 'multiple' only once there are two
    keymap = nil,        -- nil derives `{prefix}{keys.harvest}`; false disables it
  },

  panel = {
    width = 44,
    position = 'right',  -- 'right' | 'left'
    focus = false,       -- move the cursor into the panel when it opens
    fixed_width = false, -- true pins the width, at the cost of `<C-w>=`
  },

  recovery = {
    enabled = true,
    debounce_ms = 500,
    prompt_on_start = true, -- else restore manually via the API
    search_window = 40,     -- lines either side to search before orphaning
    dir = nil,              -- nil uses `stdpath('state')/designate`
  },

  paths = 'relative', -- 'relative' | 'absolute'

  editor = 'float', -- 'float' (multi-line scratch buffer) | 'input'

  signs = true,
  virt_text = true,
  max_virt_width = 60,
  float = true, -- CursorHold preview; honours `updatetime`

  icons = {
    comment = '●', highlight = '◆', insert = '✚', delete = '✖', substitute = '⇄',
  },
})
```

`paths` is display only — anchoring, the journal and every source key off the
buffer's real name, so switching it can never move an annotation. Absolute is
what a reader outside this nvim needs in order to open the file; buffers a
source fetched have no local path and keep the name the source gave them either
way.

### Highlights

All groups are defined with `default = true` and derive their colors from
standard groups, so they travel across colorschemes and you can override any of
them freely: `DesignateComment`, `DesignateHighlight`, `DesignateInsert`,
`DesignateDelete`, `DesignateSubstitute`, `DesignateVirtText`,
`DesignateOrphan`.

## How it behaves

Annotations show as a range highlight, a gutter sign, and end-of-line virtual
text. Rest the cursor on one and a float shows the full body (`CursorHold`, so
it honours `updatetime`). The panel lists everything in the session, grouped by
file, and its statusline carries the count on the left and the path style in
force — with the key that changes it — on the right.

The panel is an ordinary vertical split and resizes like one — `<C-w>=`,
`<C-w><`, `:vertical resize 60`, a mouse drag. `panel.width` only decides what
it opens at. Set `panel.fixed_width = true` to pin it there instead, which
holds it steady as other windows come and go; the price is that `<C-w>=` then
does nothing to it, equalizing being precisely the automatic resize that
pinning suppresses.

### Reviewing a changelist

```vim
:DesignateReview                    " open buffers (the default)
:DesignateReview git HEAD~3         " working tree against HEAD~3
:DesignateReview git main...        " HEAD against the merge base with main
:DesignateReview github 42          " a pull request, by number, URL, or none for the current branch
```

Two-sided items open in a native diff split — `]c` / `[c` hunk navigation, no
`diffview.nvim` dependency. You can annotate either side.

### The annotation editor

An untouched float closes on the first `:q`, and so does one you reopened and
left alone. Type something and `:q` refuses, the way it would over any unwritten
buffer; that holds for text in the field `<Tab>` has swapped out of sight too.
`q`, `<C-c>` and `:q!` discard on purpose.

### Harvesting

`:DesignateHarvest` collects the session's annotations, hands them to a sink,
and — only if the sink confirms — drops them from the session. There is nothing
in your buffer to strip, so **harvest never modifies a byte of your files**. A
sink that returns `false` or raises leaves the session exactly as it was.

The default `clipboard` sink yanks to `+`:

```
lua/designate/render.lua:84
  [comment] this returns true for insert — operator precedence
  [substitute] proposes_text[annotation.kind] ~> explicit lookup
lua/designate/panel.lua:216
  [highlight] worth a test
```

#### Choosing a sink

`:DesignateHarvest notes` names one outright. `<Leader>ry` and a bare
`:DesignateHarvest` name none, so `harvest.prompt` decides what happens:

| | |
|---|---|
| `'multiple'` *(default)* | ask, but only once a second sink is registered |
| `true` | always ask |
| `false` | never ask; always `default_sink` |

The default keeps a single-sink setup at one keystroke and starts offering the
choice by itself the moment you register a second one — no config change to
remember. The question is a `vim.ui.select`, so it lands in whatever picker you
already use, with `default_sink` first and therefore preselected. Cancelling
consumes nothing, exactly like a sink declining.

`designate.harvest(opts)` never asks — a caller that decided in code is not a
user to be prompted — which is what lets it stay synchronous and return whether
the harvest was consumed.

### Crash recovery

The session lives in memory and dies with the nvim process — reviews are not
durable objects. But losing an afternoon of comments to a stray `:qa!` is
another matter, so a debounced write-behind journal is kept under
`stdpath('state')/designate/`, and offered **once** on the next startup.

One journal per checkout, so a review survives `:cd`, a file explorer that
moves the working directory, and reopening nvim from a subdirectory. Only the
session that wrote a journal will clear it: a second editor open in the same
project has an empty session of its own, and exiting it must not throw away
work that was never offered back.

Closing a buffer does not retract the annotations on it, and it does not blur
them together either. An annotation records the file it was made in and where it
last sat, so one whose buffer was wiped — by `:bd`, by a picker, by
`bufhidden=wipe`, by a file explorer tidying up listings behind you — still
harvests under its own path and line, still heads its own group in the panel,
and is still journalled and comes back on its own line. A closed buffer is not
an orphan: orphaned means the *code* could not be found, and only that reports
position `0`. The journal is deleted only because the session is empty, never
because an annotation could not be written down.

Buffers a plugin owns are journalled too. An `oil://` listing or a `fugitive://`
object is not a readable file, but `:edit` reopens it through the autocmd its
owner registered, and that is the only thing recovery needs. The exception is
`term://`: reopening a terminal would run its command again, so annotations
made in one are not journalled.

Extmarks cannot be serialized, so the journal records each annotation's position
*plus the text it was anchored to*, and restore searches for that text near the
saved line, the way `patch` applies a hunk with an offset:

- exact match at the saved line → reattached silently;
- match within `search_window` lines → reattached, flagged **moved** in the
  panel and the float, cleared once you edit the annotation;
- no match → kept with its text, flagged **orphaned**, attached to nothing. An
  orphan is never silently reattached to code that merely looks similar.

The journal never outlives the work it protects: a successful harvest,
`:DesignateClear`, or answering the prompt with **Discard** all delete it.
Dismissing the prompt with `<Esc>` is not an answer: the journal stays and you
are asked again next time.

## Tests

```sh
tests/run.sh            # every spec
tests/run.sh harvest    # one spec
```

Headless, no network: the `github` source takes its command runner from an
overridable `executor`, and the source contract itself is exercised through a
stub source defined in the spec.

## Related

[critic.nvim](https://github.com/AlexBurdu/critic.nvim) — the same workflow for
prose, where CriticMarkup written *into* the text is the right answer. The two
are compatible at the sink boundary.

## License

Apache 2.0
