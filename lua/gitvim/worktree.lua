local config = require 'gitvim.config'
local git = require 'gitvim.git'
local util = require 'gitvim.util'

local M = {}

---@class gitvim.Tree
---@field path string
---@field name string worktree directory name
---@field repo string repository name
---@field common string git common dir
---@field branch? string
---@field head? string
---@field main boolean
---@field prunable? boolean
---@field dirty? integer changed files
---@field ahead? integer
---@field behind? integer

---@param dir string
---@param depth integer
---@return string[] directories containing a .git entry
local function scan(dir, depth)
  local res = {}
  if vim.fn.executable 'fd' == 1 then
    local cmd = { 'fd', '--hidden', '--no-ignore', '--prune', '--absolute-path', '--max-depth', tostring(depth) }
    for _, x in ipairs(config.options.worktree.exclude) do
      vim.list_extend(cmd, { '--exclude', x })
    end
    vim.list_extend(cmd, { '--glob', '.git', dir })
    local r = util.run(cmd)
    if r.code == 0 then
      for _, p in ipairs(util.lines(r.stdout)) do
        res[#res + 1] = vim.fs.dirname(vim.fs.normalize((p:gsub('/$', ''))))
      end
      return res
    end
  end
  local skip = {}
  for _, x in ipairs(config.options.worktree.exclude) do
    skip[x] = true
  end
  for name, type in
    vim.fs.dir(dir, {
      depth = depth,
      skip = function(d)
        local b = vim.fs.basename(d)
        return not skip[b] and b ~= '.git'
      end,
    })
  do
    if vim.fs.basename(name) == '.git' and (type == 'directory' or type == 'file') then
      res[#res + 1] = vim.fs.normalize(vim.fs.joinpath(dir, vim.fs.dirname(name)))
    end
  end
  return res
end

---@param path string
---@return string
local function real(path)
  return vim.uv.fs_realpath(path) or path
end

--- A submodule's main worktree is listed as its gitdir (.git/modules/x);
--- the checkout is its toplevel.
---@param path string
---@return string?
local function checkout(path)
  if not path:find('/.git/', 1, true) and not vim.endswith(path, '/.git') then
    return path
  end
  local top = git.ok(path, { 'rev-parse', '--show-toplevel' })
  return top ~= '' and top or nil
end

--- Every worktree of every repository below dir, plus the worktrees of the
--- repository dir is in. Worktrees outside dir are included when they belong
--- to a repository found inside it.
---@param dir string
---@return gitvim.Tree[]
function M.discover(dir)
  dir = vim.fs.normalize(dir)
  local roots = scan(dir, config.options.worktree.depth)
  local up = git.root(dir)
  if up then
    table.insert(roots, 1, up)
  end
  local commons, order = {}, {}
  for _, r in ipairs(roots) do
    local c = git.common_dir(r)
    if c and not commons[c] then
      commons[c] = r
      order[#order + 1] = c
    end
  end
  local seen, res = {}, {}
  for _, c in ipairs(order) do
    local repo = git.repo_name(c)
    for _, w in ipairs(git.worktrees(commons[c])) do
      local path = not w.bare and checkout(w.path)
      local key = path and real(path)
      if path and key and not seen[key] then
        seen[key] = true
        res[#res + 1] = {
          path = path,
          name = vim.fs.basename(path),
          repo = repo,
          common = c,
          branch = w.branch,
          head = w.head,
          main = w.main or false,
          prunable = w.prunable,
        }
      end
    end
  end
  table.sort(res, function(a, b)
    if a.repo ~= b.repo then
      return a.repo < b.repo
    end
    if a.main ~= b.main then
      return a.main
    end
    return a.name < b.name
  end)
  return res
end

--- Fills dirty/ahead/behind for each worktree, in parallel.
---@param trees gitvim.Tree[]
---@param done fun()
function M.status(trees, done)
  local jobs = {}
  for _, t in ipairs(trees) do
    if not t.prunable then
      jobs[#jobs + 1] = function(cb)
        util.spawn({ 'git', '-C', t.path, 'status', '--porcelain=v2', '--branch', '--untracked-files=normal' }, nil, function(r)
          if r.code == 0 then
            local n = 0
            for _, line in ipairs(util.lines(r.stdout)) do
              local a, b = line:match '^# branch%.ab %+(%d+) %-(%d+)'
              if a then
                t.ahead, t.behind = tonumber(a), tonumber(b)
              elseif line:sub(1, 1) ~= '#' then
                n = n + 1
              end
            end
            t.dirty = n
          end
          cb()
        end)
      end
    end
  end
  util.all(jobs, done)
end

---@param t gitvim.Tree
---@return string
function M.format(t)
  local parts = { t.repo .. ' › ' .. (t.main and (t.name .. ' (main)') or t.name) }
  parts[#parts + 1] = '[' .. (t.branch or (t.head and t.head:sub(1, 7) or '?')) .. ']'
  if t.prunable then
    parts[#parts + 1] = '(prunable)'
  end
  if t.dirty and t.dirty > 0 then
    parts[#parts + 1] = '●' .. t.dirty
  end
  if t.ahead and t.ahead > 0 then
    parts[#parts + 1] = '↑' .. t.ahead
  end
  if t.behind and t.behind > 0 then
    parts[#parts + 1] = '↓' .. t.behind
  end
  parts[#parts + 1] = vim.fn.fnamemodify(t.path, ':~')
  return table.concat(parts, '  ')
end

---@param tab integer tabpage handle
---@return string
local function tab_cwd(tab)
  return vim.fs.normalize(vim.fn.getcwd(-1, vim.api.nvim_tabpage_get_number(tab)))
end

--- Whether the tab only shows an empty, unnamed, unmodified buffer.
---@param tab integer
---@return boolean
local function empty_tab(tab)
  local wins = vim.api.nvim_tabpage_list_wins(tab)
  if #wins ~= 1 then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(wins[1])
  return vim.api.nvim_buf_get_name(buf) == ''
    and not vim.bo[buf].modified
    and vim.api.nvim_buf_line_count(buf) == 1
    and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ''
end

--- Switches to a worktree: jumps to the tab already on it, or opens a tab
--- with a tab-local directory there. The current file is reopened at the same
--- relative path when it exists in the target.
---@param path string
function M.switch(path)
  path = vim.fs.normalize(path)
  local target = real(path)
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if real(tab_cwd(tab)) == target and vim.t[tab].gitvim_review == nil then
      vim.api.nvim_set_current_tabpage(tab)
      return
    end
  end
  local rel
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= '' and vim.bo.buftype == '' then
    local root = git.root(name)
    rel = root and git.rel(root, name)
  end
  local cur = vim.api.nvim_get_current_tabpage()
  if not (config.options.worktree.reuse_empty_tab and empty_tab(cur)) then
    vim.cmd 'tabnew'
  end
  vim.cmd.tcd(vim.fn.fnameescape(path))
  if rel and vim.uv.fs_stat(path .. '/' .. rel) then
    vim.cmd.edit(vim.fn.fnameescape(path .. '/' .. rel))
  else
    vim.cmd.edit(vim.fn.fnameescape(path))
  end
  M.invalidate()
  vim.cmd.redrawtabline()
end

--- Picker over the worktrees below the tab's directory.
---@param dir? string
function M.pick(dir)
  dir = dir or vim.fn.getcwd()
  local trees = M.discover(dir)
  if #trees == 0 then
    return util.warn('No git repositories below ' .. vim.fn.fnamemodify(dir, ':~'))
  end
  local function show()
    vim.ui.select(trees, { prompt = 'Worktree (' .. #trees .. ')', format_item = M.format }, function(t)
      if t then
        if t.prunable then
          return util.warn(t.path .. ' is prunable (directory missing)')
        end
        M.switch(t.path)
      end
    end)
  end
  if config.options.worktree.status then
    M.status(trees, show)
  else
    show()
  end
end

--- Adds a worktree for a new or existing branch next to the main worktree.
---@param opts? {branch?: string, path?: string, base?: string}
function M.add(opts)
  opts = opts or {}
  local root = git.root(vim.fn.getcwd())
  if not root then
    return util.err 'Not in a git repository'
  end
  local main = git.worktrees(root)[1]
  local function create(branch, path)
    local args = { 'worktree', 'add' }
    if git.sha(root, 'refs/heads/' .. branch) then
      vim.list_extend(args, { path, branch })
    else
      vim.list_extend(args, { '-b', branch, path, opts.base or 'HEAD' })
    end
    local r = git.run(root, args)
    if r.code ~= 0 then
      return util.err('git worktree add failed: ' .. util.trim(r.stderr))
    end
    M.switch(path)
  end
  local function ask_path(branch)
    local default = vim.fs.dirname(main.path) .. '/' .. vim.fs.basename(main.path) .. '-' .. branch:gsub('[^%w._-]', '-')
    if opts.path then
      return create(branch, opts.path)
    end
    vim.ui.input({ prompt = 'Path: ', default = default, completion = 'dir' }, function(p)
      if p and p ~= '' then
        create(branch, vim.fs.normalize(vim.fn.fnamemodify(p, ':p')):gsub('/$', ''))
      end
    end)
  end
  if opts.branch then
    return ask_path(opts.branch)
  end
  vim.ui.input({ prompt = 'Branch (new or existing): ' }, function(b)
    if b and b ~= '' then
      ask_path(b)
    end
  end)
end

--- Removes a worktree after confirmation; closes its tabs first.
function M.remove()
  local root = git.root(vim.fn.getcwd())
  if not root then
    return util.err 'Not in a git repository'
  end
  local c = git.common_dir(root)
  local list = vim.tbl_filter(function(w)
    return not w.main
  end, git.worktrees(root))
  if #list == 0 then
    return util.notify 'No linked worktrees'
  end
  vim.ui.select(list, {
    prompt = 'Remove worktree',
    format_item = function(w)
      return vim.fs.basename(w.path) .. '  [' .. (w.branch or 'detached') .. ']  ' .. vim.fn.fnamemodify(w.path, ':~')
    end,
  }, function(w)
    if not w then
      return
    end
    local dirty = git.dirty(w.path)
    local msg = ('Remove %s%s?'):format(w.path, dirty and ' (HAS UNCOMMITTED CHANGES)' or '')
    if vim.fn.confirm(msg, '&Yes\n&No', 2) ~= 1 then
      return
    end
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      if real(tab_cwd(tab)) == real(w.path) and #vim.api.nvim_list_tabpages() > 1 then
        vim.cmd.tabclose(vim.api.nvim_tabpage_get_number(tab))
      end
    end
    local args = { 'worktree', 'remove', w.path }
    if dirty then
      table.insert(args, 3, '--force')
    end
    local r = git.run(c and vim.fs.dirname(c) or root, args)
    if r.code ~= 0 then
      return util.err('git worktree remove failed: ' .. util.trim(r.stderr))
    end
    util.notify('Removed ' .. w.path)
  end)
end

---@type table<string, {repo: string, name: string, main: boolean}|false>
local cache = {}

function M.invalidate()
  cache = {}
end

--- Repository and worktree of a directory, cached.
---@param dir string
---@return {repo: string, name: string, main: boolean}?
function M.info(dir)
  local hit = cache[dir]
  if hit ~= nil then
    return hit or nil
  end
  local root = git.root(dir)
  local res = false ---@type {repo: string, name: string, main: boolean}|false
  if root then
    local c = git.common_dir(root)
    if c then
      local gd = git.ok(root, { 'rev-parse', '--path-format=absolute', '--git-dir' })
      local main = gd and vim.fs.normalize(gd) == c
      res = { repo = git.repo_name(c), name = vim.fs.basename(root), main = main or false }
    end
  end
  cache[dir] = res
  return res or nil
end

--- Text for a statusline: "repo › worktree", or "repo" in the main worktree.
---@param opts? {icon?: string}
---@return string
function M.statusline(opts)
  local icon = opts and opts.icon
  if icon == nil then
    icon = vim.g.have_nerd_font and '󰙅 ' or ''
  end
  local i = M.info(vim.fs.normalize(vim.fn.getcwd()))
  if not i then
    return ''
  end
  if i.main or i.name == i.repo then
    return icon .. i.repo
  end
  return icon .. i.repo .. ' › ' .. i.name
end

--- Label of a tab: the review label, else the worktree name.
---@param n integer tab number
---@return string
function M.label(n)
  local tab = vim.api.nvim_list_tabpages()[n]
  local review = tab and vim.t[tab].gitvim_label
  if review then
    return review
  end
  local i = M.info(vim.fs.normalize(vim.fn.getcwd(-1, n)))
  if i then
    return (i.main or i.name == i.repo) and i.repo or i.name
  end
  local win = vim.api.nvim_tabpage_get_win(tab)
  local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
  return name ~= '' and vim.fn.fnamemodify(name, ':t') or '[No Name]'
end

---@return string
function M.tabline()
  local cur = vim.fn.tabpagenr()
  local s = {}
  for n = 1, vim.fn.tabpagenr '$' do
    local label = M.label(n):gsub('%%', '%%%%')
    s[#s + 1] = (n == cur and '%#TabLineSel#' or '%#TabLine#') .. '%' .. n .. 'T ' .. n .. ' ' .. label .. ' '
  end
  s[#s + 1] = '%#TabLineFill#%T'
  return table.concat(s)
end

function M.setup()
  local group = vim.api.nvim_create_augroup('gitvim.worktree', { clear = true })
  vim.api.nvim_create_autocmd({ 'DirChanged', 'FocusGained' }, {
    group = group,
    callback = function()
      M.invalidate()
    end,
  })
  if config.options.worktree.tabline then
    vim.o.tabline = "%!v:lua.require'gitvim.worktree'.tabline()"
  end
end

return M
