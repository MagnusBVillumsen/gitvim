local config = require 'gitvim.config'
local git = require 'gitvim.git'
local util = require 'gitvim.util'

local M = {}

---@class gitvim.Cmp
---@field root string
---@field a string old side: commit or tree sha
---@field b? string new side: commit sha; nil means the working tree
---@field label string
---@field pr? gitvim.PrRef
---@field old table<string, string[]|false> cache of old-side contents

---@class gitvim.PrRef
---@field number integer
---@field owner string
---@field name string
---@field id string
---@field head string
---@field base string

---@param root string
---@param a string rev for the old side
---@param b? string rev for the new side; nil for the working tree
---@param label? string
---@return gitvim.Cmp?, string?
function M.new(root, a, b, label)
  local sa = a == git.EMPTY_TREE and a or git.sha(root, a)
  if not sa then
    return nil, 'Unknown revision: ' .. a
  end
  local sb
  if b then
    sb = git.sha(root, b)
    if not sb then
      return nil, 'Unknown revision: ' .. b
    end
  end
  local default = sa:sub(1, 7) .. '..' .. (sb and sb:sub(1, 7) or 'worktree')
  return { root = root, a = sa, b = sb, label = label or default, old = {} }
end

--- The changes of a single commit.
---@param root string
---@param rev string
---@return gitvim.Cmp?, string?
function M.commit(root, rev)
  local sha = git.sha(root, rev)
  if not sha then
    return nil, 'Unknown revision: ' .. rev
  end
  local subject = git.ok(root, { 'log', '-1', '--format=%s', sha }) or ''
  return M.new(root, git.parent(root, sha), sha, sha:sub(1, 7) .. ' ' .. subject)
end

--- Everything on the current branch and in the working tree since it left
--- the default branch.
---@param root string
---@return gitvim.Cmp?, string?
function M.branch(root)
  local base = git.default_branch(root)
  if not base then
    return nil, 'No main/master branch found'
  end
  local mb = git.merge_base(root, 'HEAD', base)
  if not mb then
    return nil, 'No merge-base with ' .. base
  end
  return M.new(root, mb, nil, 'since ' .. base)
end

---@param cmp gitvim.Cmp
---@return boolean
function M.live(cmp)
  return cmp.b == nil
end

---@param cmp gitvim.Cmp
---@return string? tree
local function new_tree(cmp)
  if cmp.b then
    return cmp.b
  end
  return (git.tree(cmp.root))
end

---@param cmp gitvim.Cmp
---@return gitvim.Change[]
function M.changes(cmp)
  local tree = new_tree(cmp)
  if not tree then
    return {}
  end
  local list = git.changes(cmp.root, cmp.a, tree)
  local stats = git.numstat(cmp.root, cmp.a, tree)
  for _, c in ipairs(list) do
    local s = stats[c.path]
    if s then
      c.add, c.del = s.add, s.del
    end
  end
  return list
end

---@param content string?
---@return string[]|false
local function to_lines(content)
  if content and (#content > config.options.diff.max_bytes or content:find('\0', 1, true)) then
    return false
  end
  return util.lines(content or '')
end

--- Old-side lines of a path; false for binary or large files.
---@param cmp gitvim.Cmp
---@param path string
---@return string[]|false
function M.old(cmp, path)
  if cmp.old[path] == nil then
    cmp.old[path] = to_lines((git.blob(cmp.root, cmp.a, path)))
  end
  return cmp.old[path]
end

local function detect_ft(buf, path, lines)
  local ft = vim.filetype.match { filename = path, contents = lines, buf = buf }
  if ft then
    vim.bo[buf].filetype = ft
  end
end

--- A read-only buffer with a file's content at a revision.
---@param root string
---@param rev string commit or tree sha
---@param path string
---@return integer buf
function M.revbuf(root, rev, path)
  local name = ('gitvim://%s/%s'):format(rev:sub(1, 8), path)
  local buf = vim.fn.bufnr(name)
  if buf > 0 and vim.b[buf].gitvim_root == root then
    return buf
  end
  buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  local content = git.blob(root, rev, path)
  local lines = to_lines(content)
  if lines == false then
    lines = { '[binary or large file]' }
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.b[buf].gitvim_root = root
  vim.b[buf].gitvim_rev = rev
  vim.b[buf].gitvim_path = path
  detect_ft(buf, path, lines)
  return buf
end

--- An empty read-only buffer standing in for a file missing on one side.
---@param path string
---@param what string
---@return integer
function M.missing(path, what)
  local name = ('gitvim://%s/%s'):format(what, path)
  local buf = vim.fn.bufnr(name)
  if buf > 0 then
    return buf
  end
  buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].modifiable = false
  vim.b[buf].gitvim_path = path
  detect_ft(buf, path, {})
  return buf
end

--- Buffer for the new side of a path: the real file for the working tree.
---@param cmp gitvim.Cmp
---@param change gitvim.Change
---@return integer
function M.new_buf(cmp, change)
  if change.status == 'D' then
    return M.missing(change.path, 'deleted')
  end
  if cmp.b then
    return M.revbuf(cmp.root, cmp.b, change.path)
  end
  local buf = vim.fn.bufadd(cmp.root .. '/' .. change.path)
  vim.bo[buf].buflisted = true
  vim.fn.bufload(buf)
  return buf
end

--- Buffer for the old side of a path.
---@param cmp gitvim.Cmp
---@param change gitvim.Change
---@return integer
function M.old_buf(cmp, change)
  if change.status == 'A' then
    return M.missing(change.path, 'added')
  end
  return M.revbuf(cmp.root, cmp.a, change.path)
end

--- Path relative to the comparison root for a buffer showing its new side.
---@param cmp gitvim.Cmp
---@param buf integer
---@return string?
function M.path_of(cmp, buf)
  local p = vim.b[buf].gitvim_path
  if p then
    return p
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' or vim.bo[buf].buftype ~= '' then
    return nil
  end
  return git.rel(cmp.root, name)
end

return M
