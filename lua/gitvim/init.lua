local config = require 'gitvim.config'
local util = require 'gitvim.util'

--- gitvim: worktrees, commits, diffs and GitHub in Neovim.
local M = {}

---@param name string
local function mod(name)
  return require('gitvim.' .. name)
end

---@return gitvim.Review?
local function current_review()
  return mod('view.review').get()
end

---@param cmp gitvim.Cmp?
---@param err string?
---@param opts? gitvim.ReviewOpts
local function open_review(cmp, err, opts)
  if not cmp then
    return util.err(err or 'Nothing to compare')
  end
  mod('view.review').open(cmp, opts)
end

---@return string?
local function root()
  local r = mod('git').root()
  if not r then
    util.err 'Not in a git repository'
  end
  return r
end

--- Everything changed since the branch left main/master, in a review tab.
function M.main()
  local r = root()
  if r then
    open_review(mod('compare').branch(r))
  end
end

--- Opens a review tab for a commit, a range A..B, or a rev against the working tree.
---@param spec? string
---@param opts? gitvim.ReviewOpts
function M.compare(spec, opts)
  local r = root()
  if not r then
    return
  end
  local compare = mod 'compare'
  if not spec or spec == '' then
    return open_review(compare.new(r, 'HEAD', nil, 'uncommitted'), nil, opts)
  end
  local a, b = spec:match '^(.-)%.%.%.?(.*)$'
  if a then
    a = a ~= '' and a or 'HEAD'
    if b == '' then
      return open_review(compare.new(r, a, nil, a .. '..worktree'), nil, opts)
    end
    if spec:find('...', 1, true) then
      a = mod('git').merge_base(r, a, b) or a
    end
    return open_review(compare.new(r, a, b, spec), nil, opts)
  end
  open_review(compare.commit(r, spec))
end

--- Side by side: toggles the review tab's view, or opens the in-place
--- comparison (or uncommitted changes) side by side.
function M.split()
  local rv = current_review()
  if rv then
    return mod('view.review').toggle_mode(rv)
  end
  local ip = mod('view.inline').get()
  if ip then
    return open_review(ip.cmp, nil, { mode = 'split', path = mod('compare').path_of(ip.cmp, 0) })
  end
  M.compare(nil, { mode = 'split' })
end

--- Changed files: the panel of a review tab, the in-place diff's files, or
--- a review tab of uncommitted changes.
function M.files()
  local rv = current_review()
  if rv then
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(rv.tab)) do
      if vim.api.nvim_win_get_buf(w) == rv.panel then
        return vim.api.nvim_set_current_win(w)
      end
    end
    return
  end
  if mod('view.inline').get() then
    return mod('view.inline').files()
  end
  M.compare()
end

function M.toggle_old()
  mod('view.inline').toggle_old()
  local rv = current_review()
  if rv then
    mod('view.review').render_panel(rv)
  end
end

---@param dir 1|-1
function M.hunk(dir)
  local rv = current_review()
  if rv then
    return mod('view.review').hunk(rv, dir)
  end
  if mod('view.inline').nav(dir) then
    return
  end
  local ok, gs = pcall(require, 'gitsigns')
  if ok then
    return gs.nav_hunk(dir > 0 and 'next' or 'prev')
  end
  vim.cmd('normal! ' .. (dir > 0 and ']c' or '[c'))
end

---@param dir 1|-1
function M.file(dir)
  local rv = current_review()
  if rv then
    return mod('view.review').step(rv, dir)
  end
  if not mod('view.inline').nav_file(dir) then
    util.notify('No diff is open (try ' .. (config.options.keys.diff or ':Gitvim diff') .. ')')
  end
end

---@param what 'issue'|'pr'|'discussion'
---@param arg? string
function M.github(what, arg)
  local api = mod 'gh.api'
  local r, repo = api.here()
  if not r or not repo then
    return
  end
  local n = arg and tonumber((arg:gsub('^#', '')))
  if what == 'issue' then
    local issue = mod 'gh.issue'
    if n then
      return issue.open(r, repo, n)
    elseif arg == 'new' then
      return issue.create(r, repo)
    end
    return issue.list { state = arg == 'closed' and 'closed' or 'open', mine = arg == 'mine' }
  elseif what == 'pr' then
    if n then
      return mod('gh.issue').open(r, repo, n)
    elseif arg == 'new' then
      return mod('gh.pr').create(r, repo)
    end
    return mod('gh.pr').list(arg)
  end
  local disc = mod 'gh.discussion'
  if n then
    return disc.open(r, repo, n)
  elseif arg == 'new' then
    return disc.create(r, repo)
  end
  disc.list()
end

--- Starts a PR review: number, the PR of the current document, or a picker.
---@param arg? string
function M.review(arg)
  local n = arg and tonumber((arg:gsub('^#', '')))
  if arg and arg ~= '' and not n then
    return M.compare(arg)
  end
  local d = mod('gh.doc').get()
  if not n and d and d.kind == 'pr' and d.number then
    n = d.number
  end
  mod('gh.review').pick(n)
end

---@return {[1]: integer, [2]: integer}?
local function visual_range()
  local m = vim.fn.mode()
  if m == 'v' or m == 'V' or m == '\22' then
    local a, b = vim.fn.line 'v', vim.fn.line '.'
    vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'nx', false)
    return { a, b }
  end
end

---@class gitvim.Sub
---@field run fun(args: string[], bang: boolean, range?: {[1]: integer, [2]: integer})
---@field complete? string[]|fun(): string[]

---@type table<string, gitvim.Sub>
local SUBS = {
  worktree = {
    run = function(a)
      local wt = mod 'worktree'
      if a[1] == 'add' then
        return wt.add { branch = a[2], path = a[3] }
      elseif a[1] == 'remove' then
        return wt.remove()
      end
      wt.pick(a[1] and vim.fn.expand(a[1]) or nil)
    end,
    complete = { 'add', 'remove' },
  },
  log = {
    run = function(a)
      mod('log').open(a)
    end,
    complete = { '--all', '%' },
  },
  diff = {
    run = function(a)
      local inline = mod 'view.inline'
      if not a[1] then
        return inline.toggle()
      end
      local r = root()
      if not r then
        return
      end
      local cmp, err = mod('compare').new(r, a[1], nil, a[1])
      if not cmp then
        return util.err(err or '')
      end
      inline.enable(cmp)
    end,
  },
  base = {
    run = function()
      mod('view.inline').pick_base()
    end,
  },
  main = { run = M.main },
  old = { run = M.toggle_old },
  split = { run = M.split },
  files = { run = M.files },
  compare = {
    run = function(a)
      M.compare(a[1])
    end,
  },
  review = {
    run = function(a)
      M.review(a[1])
    end,
  },
  submit = {
    run = function()
      mod('gh.review').submit()
    end,
  },
  comment = {
    run = function(_, _, range)
      mod('gh.review').comment(range)
    end,
  },
  suggest = {
    run = function(_, _, range)
      mod('gh.review').suggest(range)
    end,
  },
  reply = {
    run = function()
      mod('gh.review').reply()
    end,
  },
  resolve = {
    run = function()
      mod('gh.review').resolve()
    end,
  },
  edit = {
    run = function()
      mod('gh.review').edit()
    end,
  },
  delete = {
    run = function()
      mod('gh.review').delete()
    end,
  },
  issue = {
    run = function(a)
      M.github('issue', a[1])
    end,
    complete = { 'new', 'mine', 'closed' },
  },
  pr = {
    run = function(a)
      M.github('pr', a[1])
    end,
    complete = { 'new', 'mine', 'review', 'closed' },
  },
  discussion = {
    run = function(a)
      M.github('discussion', a[1])
    end,
    complete = { 'new' },
  },
  reload = {
    run = function(_, bang)
      mod('watch').reload(vim.api.nvim_get_current_buf(), bang)
    end,
  },
  diskdiff = {
    run = function()
      mod('watch').diskdiff()
    end,
  },
}

---@param opts {fargs: string[], bang: boolean, range: integer, line1: integer, line2: integer}
function M.command(opts)
  local args = vim.deepcopy(opts.fargs)
  local name = table.remove(args, 1) or 'worktree'
  local bang = opts.bang
  if name:sub(-1) == '!' then
    name, bang = name:sub(1, -2), true
  end
  local sub = SUBS[name]
  if not sub then
    return util.err('Unknown subcommand: ' .. name)
  end
  local range = opts.range > 0 and { opts.line1, opts.line2 } or nil
  sub.run(args, bang, range)
end

---@param lead string
---@param line string
---@return string[]
function M.complete(lead, line)
  local words = vim.split(line, '%s+', { trimempty = true })
  local n = #words + (line:match '%s$' and 1 or 0)
  local list
  if n <= 2 then
    list = vim.tbl_keys(SUBS)
    table.sort(list)
  else
    local sub = SUBS[words[2]]
    local c = sub and sub.complete
    list = type(c) == 'function' and c() or c or {}
  end
  return vim.tbl_filter(function(x)
    return vim.startswith(x, lead)
  end, list)
end

function M.create_command()
  vim.api.nvim_create_user_command('Gitvim', M.command, {
    nargs = '*',
    bang = true,
    range = true,
    complete = M.complete,
    desc = 'gitvim: worktrees, commits, diffs and GitHub',
  })
end

local function keymaps()
  local k = config.options.keys
  local function map(modes, lhs, fn, desc)
    if lhs then
      vim.keymap.set(modes, lhs, fn, { desc = desc })
    end
  end
  local function gh(fn)
    return function()
      mod('gh.review')[fn](visual_range())
    end
  end
  map('n', k.worktree, function()
    mod('worktree').pick()
  end, 'Git: worktrees')
  map('n', k.log, function()
    mod('log').open()
  end, 'Git: commit log')
  map('n', k.main, M.main, 'Git: changes since main')
  map('n', k.base, function()
    mod('view.inline').pick_base()
  end, 'Git: diff against…')
  map('n', k.diff, function()
    mod('view.inline').toggle()
  end, 'Git: toggle diff')
  map('n', k.old, M.toggle_old, 'Git: show/hide removed lines')
  map('n', k.split, M.split, 'Git: side by side')
  map('n', k.files, M.files, 'Git: changed files')
  map('n', k.next_hunk, function()
    M.hunk(1)
  end, 'Next hunk')
  map('n', k.prev_hunk, function()
    M.hunk(-1)
  end, 'Previous hunk')
  map('n', k.next_file, function()
    M.file(1)
  end, 'Next changed file')
  map('n', k.prev_file, function()
    M.file(-1)
  end, 'Previous changed file')
  map('n', k.issues, function()
    M.github 'issue'
  end, 'GitHub: issues')
  map('n', k.prs, function()
    M.github 'pr'
  end, 'GitHub: pull requests')
  map('n', k.discussions, function()
    M.github 'discussion'
  end, 'GitHub: discussions')
  map('n', k.review, function()
    M.review()
  end, 'GitHub: review PR')
  map('n', k.submit, function()
    mod('gh.review').submit()
  end, 'GitHub: submit review')
  map({ 'n', 'x' }, k.comment, gh 'comment', 'GitHub: review comment')
  map({ 'n', 'x' }, k.suggest, gh 'suggest', 'GitHub: suggest change')
  map('n', k.reply, gh 'reply', 'GitHub: reply to thread')
  map('n', k.resolve, gh 'resolve', 'GitHub: resolve thread')
  map('n', k.edit, gh 'edit', 'GitHub: edit comment')
  map('n', k.delete, gh 'delete', 'GitHub: delete comment')
end

--- The current worktree for a statusline, e.g. "repo › worktree".
---@param opts? {icon?: string}
---@return string
function M.statusline(opts)
  return mod('worktree').statusline(opts)
end

---@param opts? table see gitvim.config
function M.setup(opts)
  config.setup(opts)
  local render = mod 'view.render'
  render.highlights()
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup('gitvim', { clear = true }),
    callback = function()
      render.highlights()
      mod('view.inline').redraw_all()
    end,
  })
  mod('watch').setup()
  mod('worktree').setup()
  mod('view.review').setup()
  keymaps()
  M.create_command()
end

return M
