local util = require 'gitvim.util'

local M = {}

---@param root string
---@param args string[]
---@param opts? {env?: table<string,string>, stdin?: string}
---@return gitvim.Result
function M.run(root, args, opts)
  local cmd = { 'git', '-C', root }
  vim.list_extend(cmd, args)
  return util.run(cmd, opts)
end

---@param root string
---@param args string[]
---@param opts? {env?: table<string,string>, stdin?: string}
---@return string?, string?
function M.ok(root, args, opts)
  local r = M.run(root, args, opts)
  if r.code ~= 0 then
    return nil, util.trim(r.stderr)
  end
  return util.trim(r.stdout)
end

---@type table<string, string|false>
M.roots = {}

---@param path? string File or directory; defaults to the current buffer or cwd
---@return string?
function M.root(path)
  if not path or path == '' then
    local name = vim.api.nvim_buf_get_name(0)
    path = (name ~= '' and vim.bo.buftype == '') and name or vim.fn.getcwd()
  end
  local dir = vim.fn.isdirectory(path) == 1 and path or vim.fs.dirname(path)
  while dir and vim.fn.isdirectory(dir) == 0 do
    local up = vim.fs.dirname(dir)
    if up == dir then
      break
    end
    dir = up
  end
  local hit = M.roots[dir]
  if hit ~= nil then
    return hit or nil
  end
  local r = M.ok(dir, { 'rev-parse', '--show-toplevel' })
  local root = r and vim.fs.normalize(r) or nil
  M.roots[dir] = root or false
  return root
end

---@param root string
---@param abs string
---@return string?
function M.rel(root, abs)
  abs = vim.fs.normalize(abs)
  if abs:sub(1, #root + 1) == root .. '/' then
    return abs:sub(#root + 2)
  end
  local real = vim.uv.fs_realpath(abs)
  local rroot = vim.uv.fs_realpath(root)
  if real and rroot and real:sub(1, #rroot + 1) == rroot .. '/' then
    return real:sub(#rroot + 2)
  end
end

---@param root string
---@param rev string
---@return string?
function M.sha(root, rev)
  return (M.ok(root, { 'rev-parse', '--verify', '-q', rev .. '^{commit}' }))
end

---@param root string
---@param name string
---@return string
function M.path(root, name)
  local p = M.ok(root, { 'rev-parse', '--path-format=absolute', '--git-path', name })
  return p or (root .. '/.git/' .. name)
end

--- Name of the worktree, "main" for the primary one.
---@param root string
---@return string
function M.worktree(root)
  local gd = M.ok(root, { 'rev-parse', '--path-format=absolute', '--git-dir' }) or ''
  local cd = M.ok(root, { 'rev-parse', '--path-format=absolute', '--git-common-dir' }) or ''
  if gd == cd then
    return 'main'
  end
  return (vim.fs.basename(gd):gsub('[^%w._-]', '_'))
end

---@param root string
---@param sha string
---@param path string
---@return string? content, boolean? exists
function M.blob(root, sha, path)
  local r = M.run(root, { 'cat-file', 'blob', sha .. ':' .. path })
  if r.code ~= 0 then
    return nil, false
  end
  return r.stdout, true
end

M.EMPTY_TREE = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

---@param root string
---@return string?
function M.common_dir(root)
  local d = M.ok(root, { 'rev-parse', '--path-format=absolute', '--git-common-dir' })
  return d and vim.fs.normalize(d) or nil
end

--- Display name of the repository a worktree belongs to.
---@param common string
---@return string
function M.repo_name(common)
  common = common:gsub('/$', '')
  if vim.fs.basename(common) == '.git' then
    return vim.fs.basename(vim.fs.dirname(common))
  end
  return (vim.fs.basename(common):gsub('%.git$', ''))
end

--- Tree of the working tree including untracked, non-ignored files. Uses a
--- copy of the real index so stat info makes `add -A` fast and the real index
--- is never written.
---@param root string
---@return string? tree, string? err
function M.tree(root)
  local idx = vim.fn.tempname() .. '.gitvim-index'
  local real = M.path(root, 'index')
  local st = vim.uv.fs_stat(real)
  if st then
    vim.uv.fs_copyfile(real, idx)
    -- Git spots "racily clean" entries by comparing them with the index
    -- mtime; a fresh copy would hide same-second, same-size edits.
    vim.uv.fs_utime(idx, st.atime.sec + st.atime.nsec / 1e9, st.mtime.sec + st.mtime.nsec / 1e9)
  end
  local env = { GIT_INDEX_FILE = idx }
  local r = M.run(root, { 'add', '-A', '--', '.' }, { env = env })
  local tree, err
  if r.code == 0 then
    tree, err = M.ok(root, { 'write-tree' }, { env = env })
  else
    err = util.trim(r.stderr)
  end
  os.remove(idx)
  return tree, err
end

--- The branch PRs usually target: origin/HEAD, else main or master.
---@param root string
---@return string?
function M.default_branch(root)
  local head = M.ok(root, { 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD' })
  if head and head ~= '' then
    return head
  end
  for _, b in ipairs { 'origin/main', 'origin/master', 'main', 'master' } do
    if M.sha(root, b) then
      return b
    end
  end
end

---@param root string
---@param a string
---@param b string
---@return string?
function M.merge_base(root, a, b)
  return (M.ok(root, { 'merge-base', a, b }))
end

--- Parent of a commit, or the empty tree for a root commit.
---@param root string
---@param sha string
---@return string
function M.parent(root, sha)
  return M.sha(root, sha .. '^') or M.EMPTY_TREE
end

---@class gitvim.Commit
---@field sha string
---@field short string
---@field date string
---@field author string
---@field refs string
---@field subject string

---@class gitvim.LogLine
---@field graph string
---@field commit? gitvim.Commit

---@param root string
---@param args? string[] extra git log arguments (revs, paths, --all)
---@param opts? {max?: integer, graph?: boolean}
---@return gitvim.LogLine[]?, string?
function M.log(root, args, opts)
  opts = opts or {}
  local cmd = { 'log', '--color=never', '--date=short', '--format=%x01%H%x00%h%x00%ad%x00%an%x00%D%x00%s' }
  if opts.graph ~= false then
    table.insert(cmd, 2, '--graph')
  end
  if opts.max then
    cmd[#cmd + 1] = '-n' .. opts.max
  end
  local paths = {}
  for _, a in ipairs(args or {}) do
    if a:sub(1, 1) == '-' or M.sha(root, a) or a:find('..', 1, true) then
      cmd[#cmd + 1] = a
    else
      paths[#paths + 1] = a
    end
  end
  if #paths > 0 then
    cmd[#cmd + 1] = '--'
    vim.list_extend(cmd, paths)
  end
  local r = M.run(root, cmd)
  if r.code ~= 0 then
    return nil, util.trim(r.stderr)
  end
  local res = {}
  for _, line in ipairs(util.lines(r.stdout)) do
    local graph, rest = line:match '^([^\1]*)\1(.*)$'
    if rest then
      local f = vim.split(rest, '\0', { plain = true })
      res[#res + 1] = {
        graph = graph,
        commit = { sha = f[1], short = f[2], date = f[3], author = f[4], refs = f[5] or '', subject = f[6] or '' },
      }
    else
      res[#res + 1] = { graph = line }
    end
  end
  return res
end

---@class gitvim.Worktree
---@field path string
---@field head? string
---@field branch? string short name, nil when detached
---@field bare? boolean
---@field prunable? boolean
---@field main? boolean first entry: the main worktree

--- Worktrees of the repository that root belongs to.
---@param root string
---@return gitvim.Worktree[]
function M.worktrees(root)
  local out = M.ok(root, { 'worktree', 'list', '--porcelain' }) or ''
  local res, cur = {}, nil
  for _, line in ipairs(vim.split(out, '\n', { plain = true })) do
    local k, v = line:match '^(%S+)%s?(.*)$'
    if k == 'worktree' then
      cur = { path = vim.fs.normalize(v), main = #res == 0 }
      res[#res + 1] = cur
    elseif cur and k == 'HEAD' then
      cur.head = v
    elseif cur and k == 'branch' then
      cur.branch = (v:gsub('^refs/heads/', ''))
    elseif cur and k == 'bare' then
      cur.bare = true
    elseif cur and k == 'prunable' then
      cur.prunable = true
    end
  end
  return res
end

---@class gitvim.Numstat
---@field add integer
---@field del integer

---@param root string
---@param a string
---@param b string
---@return table<string, gitvim.Numstat>
function M.numstat(root, a, b)
  local out = M.ok(root, { 'diff-tree', '-r', '-z', '--no-renames', '--numstat', a, b }) or ''
  local res = {}
  for _, rec in ipairs(vim.split(out, '\0', { plain = true })) do
    local add, del, path = rec:match '^(%S+)\t(%S+)\t(.+)$'
    if path then
      res[path] = { add = tonumber(add) or 0, del = tonumber(del) or 0 }
    end
  end
  return res
end

---@param root string
---@return boolean
function M.dirty(root)
  local out = M.ok(root, { 'status', '--porcelain', '--untracked-files=no' })
  return out ~= nil and out ~= ''
end

---@class gitvim.Change
---@field status string A, M, D, T
---@field path string
---@field add? integer added lines, filled in by compare.changes
---@field del? integer

---@param root string
---@param a string tree-ish
---@param b string tree-ish
---@return gitvim.Change[]
function M.changes(root, a, b)
  local out = M.ok(root, { 'diff-tree', '-r', '-z', '--no-renames', '--name-status', a, b }) or ''
  local parts = vim.split(out, '\0', { plain = true })
  local res = {}
  local i = 1
  while i < #parts do
    local st, p = parts[i], parts[i + 1]
    if st ~= '' and p and p ~= '' then
      res[#res + 1] = { status = st:sub(1, 1), path = p }
    end
    i = i + 2
  end
  table.sort(res, function(x, y)
    return x.path < y.path
  end)
  return res
end

return M
