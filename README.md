# gitvim.nvim

Worktrees, commits, diffs and GitHub in Neovim.

- **Worktrees**: every repository and worktree below the current directory
  in one searchable list, grouped by repository, with branch, dirty count and
  ahead/behind. Switching is per tab (`:tcd`), and the statusline and tab
  names show which worktree you are in.
- **Commits**: a commit list to pick from instead of typing hashes. Show a
  commit, a range of two marked commits, a commit against the working tree,
  or the whole branch since `main`/`master`.
- **Views**: inline (removed lines as virtual lines, with syntax and word
  diff), side by side (native diff mode), and a panel of changed files.
  Removed lines can be hidden and shown with one key. Working-tree diffs
  update live while files change.
- **GitHub** (`gh`): issues, pull requests and discussions as editable
  markdown buffers. Edit the title, body or your comments and `:w` saves
  only what changed; write in the "New comment" section and `:w` posts it.
  Labels, assignees, reviewers, close/reopen, merge, draft/ready, checks,
  and PR checkout into a new worktree.
- **PR review**: the PR diff against its merge-base with existing review
  threads inline, comments and suggestions on lines or ranges kept as a
  pending review across restarts, replies, resolve, files marked viewed,
  and submit as comment, approve or request changes.
- **Auto-reload**: buffers whose files change on disk reload on their own;
  unsaved changes are never overwritten.

Requires Neovim 0.11+ (developed on 0.12) and git. GitHub features need the
[`gh`](https://cli.github.com) CLI, logged in. `fd` makes worktree discovery
faster but is optional. No plugin dependencies; `vim.ui.select` is used for
pickers, so telescope-ui-select or similar gives them fuzzy search.

## Install

lazy.nvim:

```lua
{ 'MagnusBVillumsen/gitvim', opts = {} }
```

Nix (nixvim or home-manager):

```nix
pkgs.vimUtils.buildVimPlugin {
  pname = "gitvim.nvim";
  version = "unstable";
  src = pkgs.fetchFromGitHub {
    owner = "MagnusBVillumsen";
    repo = "gitvim";
    rev = "…";
    hash = "…";
  };
}
```

and `require('gitvim').setup()`.

## Keys

| Key          | Action                                             |
| ------------ | -------------------------------------------------- |
| `<leader>gw` | Worktrees below the current directory              |
| `<leader>gl` | Commit list                                        |
| `<leader>gm` | Everything changed since the branch left main      |
| `<leader>gD` | Diff the current buffer against a branch or commit |
| `<leader>gv` | Toggle the in-place diff                           |
| `<leader>go` | Show/hide removed lines                            |
| `<leader>gs` | Side by side                                       |
| `<leader>gf` | Changed files                                      |
| `]h` `[h`    | Next/previous hunk (falls back to gitsigns)        |
| `]f` `[f`    | Next/previous changed file                         |
| `<leader>gi` | Issues                                             |
| `<leader>gp` | Pull requests                                      |
| `<leader>gn` | Discussions                                        |
| `<leader>gr` | Review a PR                                        |
| `<leader>gR` | Submit the review                                  |
| `<leader>gc` | Review comment on the line or selection            |
| `<leader>gS` | Suggest a change for the line or selection         |
| `<leader>ga` | Reply (review thread or document)                  |
| `<leader>gz` | Resolve/unresolve a thread                         |
| `<leader>ge` | Edit your comment                                  |
| `<leader>gX` | Delete your comment                                |
| `<leader>g.` | All actions for the open issue, PR or discussion   |

Lists and panels show their own keys with `g?`. Every key can be changed or
turned off (`false`) under `keys`; `keys = false` turns them all off.

## Commands

`:Gitvim {sub}` with completion:

```
worktree [dir]          pick a worktree (add [branch] [path] | remove)
log [args]              commit list (--all, % for the current file)
diff [rev]              toggle the in-place diff, or diff against rev
base | main | old | split | files
compare [spec]          A..B, A...B (from the merge-base), A.. (to the working tree), or one commit
review [n|spec]         review PR n, or the PR of the open document
submit | comment | suggest | reply | resolve | edit | delete
issue [n|new|mine|closed]
pr [n|new|mine|review|closed]
discussion [n|new]
reload[!] | diskdiff
```

## Statusline

```lua
require('gitvim').statusline()        -- "repo › worktree" (nerd-font icon if vim.g.have_nerd_font), "" outside git
require('gitvim').statusline { icon = '' }
```

mini.statusline example:

```lua
require('mini.statusline').setup {
  content = {
    active = function()
      local MiniStatusline = require 'mini.statusline'
      local mode, mode_hl = MiniStatusline.section_mode { trunc_width = 120 }
      return MiniStatusline.combine_groups {
        { hl = mode_hl, strings = { mode } },
        { hl = 'MiniStatuslineDevinfo', strings = { require('gitvim').statusline() } },
        '%<',
        { hl = 'MiniStatuslineFilename', strings = { MiniStatusline.section_filename { trunc_width = 140 } } },
        '%=',
        { hl = mode_hl, strings = { MiniStatusline.section_location { trunc_width = 75 } } },
      }
    end,
  },
}
```

## Configuration

Defaults:

```lua
require('gitvim').setup {
  keys = { --[[ see above ]] },
  worktree = {
    depth = 5,
    exclude = { 'node_modules', '.direnv', 'vendor', '.venv', 'target', 'dist', 'build' },
    tabline = true,
    reuse_empty_tab = true,
    status = true,
  },
  diff = {
    old = true,
    view = 'inline', -- or 'split'
    interval = 2000,
    debounce = 150,
    autoread = true,
    word = true,
    syntax = true,
    signs = true,
    max_bytes = 1048576,
    panel_width = 40,
  },
  watch = { enabled = true, debounce = 100, max = 256, poll = 3000 },
  log = { max = 1000, graph = true },
  gh = { bin = 'gh', remote = 'origin', limit = 100 },
  state_dir = nil, -- stdpath('state') .. '/gitvim'
}
```

See `:h gitvim` for details.

## Development

```
nix develop
make test   # headless, temporary repositories and a fake gh
make lint   # stylua --check
```

## License

MIT
