local M = {}

---@class gitvim.Keys
---@field worktree string|false
---@field log string|false
---@field main string|false
---@field base string|false
---@field diff string|false
---@field old string|false
---@field split string|false
---@field files string|false
---@field next_hunk string|false
---@field prev_hunk string|false
---@field next_file string|false
---@field prev_file string|false
---@field issues string|false
---@field prs string|false
---@field discussions string|false
---@field review string|false
---@field submit string|false
---@field comment string|false
---@field suggest string|false
---@field reply string|false
---@field resolve string|false
---@field edit string|false
---@field delete string|false
---@field actions string|false

---@class gitvim.Config
M.defaults = {
  keys = {
    worktree = '<leader>gw',
    log = '<leader>gl',
    main = '<leader>gm',
    base = '<leader>gD',
    diff = '<leader>gv',
    old = '<leader>go',
    split = '<leader>gs',
    files = '<leader>gf',
    next_hunk = ']h',
    prev_hunk = '[h',
    next_file = ']f',
    prev_file = '[f',
    issues = '<leader>gi',
    prs = '<leader>gp',
    discussions = '<leader>gn',
    review = '<leader>gr',
    submit = '<leader>gR',
    comment = '<leader>gc',
    suggest = '<leader>gS',
    reply = '<leader>ga',
    resolve = '<leader>gz',
    edit = '<leader>ge',
    delete = '<leader>gX',
    actions = '<leader>g.',
  },
  worktree = {
    depth = 5, -- how deep to look for repositories below the current directory
    exclude = { 'node_modules', '.direnv', 'vendor', '.venv', 'target', 'dist', 'build' },
    tabline = true, -- name tabs after their worktree
    reuse_empty_tab = true, -- switch in place when the tab only holds an empty buffer
    status = true, -- show dirty and ahead/behind in the picker
  },
  diff = {
    old = true, -- show removed lines; toggled with keys.old
    view = 'inline', -- default view for commits and ranges: 'inline' | 'split'
    interval = 2000, -- ms; refresh of worktree diffs while they are open (0 = off)
    debounce = 150,
    autoread = true,
    word = true,
    syntax = true,
    signs = true,
    max_bytes = 1048576,
    panel_width = 40,
  },
  watch = {
    enabled = true, -- reload buffers changed on disk
    debounce = 100,
    max = 256,
    poll = 3000,
  },
  log = {
    max = 1000,
    graph = true,
  },
  gh = {
    bin = 'gh',
    remote = 'origin',
    limit = 100,
  },
  state_dir = nil, -- default: stdpath('state') .. '/gitvim'
}

---@type gitvim.Config
M.options = vim.deepcopy(M.defaults)

---@param opts? table
function M.setup(opts)
  opts = opts or {}
  M.options = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts)
  if opts.keys == false then
    for k in pairs(M.options.keys) do
      M.options.keys[k] = false
    end
  end
  if opts.worktree and opts.worktree.exclude then
    M.options.worktree.exclude = opts.worktree.exclude
  end
end

---@return string
function M.state_dir()
  return M.options.state_dir or (vim.fn.stdpath 'state' .. '/gitvim')
end

return M
