local config = require 'gitvim.config'
local git = require 'gitvim.git'
local util = require 'gitvim.util'

--- GitHub through the gh CLI, async.
local M = {}

---@alias gitvim.Cb fun(err: string?, data: any)

---@class gitvim.Repo
---@field owner string
---@field name string

---@type table<string, gitvim.Repo|false>
local repos = {}

--- owner/name of a remote URL on github.com, or nil.
---@param url string
---@return gitvim.Repo?
function M.parse_remote(url)
  local owner, name = url:match 'github%.com[:/]+([^/]+)/([^/]+)$'
  if not owner then
    return nil
  end
  name = name:gsub('%.git$', ''):gsub('/$', '')
  return { owner = owner, name = name }
end

---@param root string
---@return gitvim.Repo?
function M.repo(root)
  local hit = repos[root]
  if hit ~= nil then
    return hit or nil
  end
  local url = git.ok(root, { 'remote', 'get-url', config.options.gh.remote }) or ''
  local r = M.parse_remote(url)
  repos[root] = r or false
  return r
end

---@param r gitvim.Result
---@return string
local function errtext(r)
  local s = util.trim(r.stderr ~= '' and r.stderr or r.stdout)
  local j = util.json(r.stdout)
  if type(j) == 'table' then
    if j.message then
      s = j.message
    elseif j.errors and j.errors[1] then
      s = j.errors[1].message or s
    end
  end
  return s ~= '' and s or ('gh exited with ' .. r.code)
end

--- Runs gh and returns stdout.
---@param root string
---@param args string[]
---@param cb gitvim.Cb
---@param opts? {stdin?: string}
function M.run(root, args, cb, opts)
  local cmd = { config.options.gh.bin }
  vim.list_extend(cmd, args)
  util.spawn(cmd, { cwd = root, stdin = opts and opts.stdin }, function(r)
    if r.code ~= 0 then
      return cb(errtext(r))
    end
    cb(nil, r.stdout)
  end)
end

--- Runs gh and decodes JSON output.
---@param root string
---@param args string[]
---@param cb gitvim.Cb
function M.json(root, args, cb)
  M.run(root, args, function(err, out)
    if err then
      return cb(err)
    end
    local data = util.json(out or '')
    if data == nil then
      return cb('Invalid JSON from gh: ' .. (out or ''):sub(1, 200))
    end
    cb(nil, data)
  end)
end

---@param body table
---@return string path
local function input_file(body)
  local f = vim.fn.tempname() .. '.json'
  util.write(f, vim.json.encode(body))
  return f
end

--- A GraphQL query or mutation.
---@param root string
---@param query string
---@param vars table
---@param cb gitvim.Cb data on success
function M.graphql(root, query, vars, cb)
  local f = input_file { query = query, variables = vars }
  M.run(root, { 'api', 'graphql', '--input', f }, function(err, out)
    os.remove(f)
    local data = out and util.json(out)
    if type(data) == 'table' and data.errors and data.errors[1] then
      return cb(data.errors[1].message or 'GraphQL error')
    end
    if err then
      return cb(err)
    end
    if type(data) ~= 'table' or not data.data then
      return cb('Unexpected GraphQL response: ' .. (out or ''):sub(1, 200))
    end
    cb(nil, data.data)
  end)
end

--- A REST call; path may use {owner} and {repo} placeholders.
---@param root string
---@param method string
---@param path string
---@param body? table
---@param cb gitvim.Cb
function M.rest(root, method, path, body, cb)
  local args = { 'api', '-X', method, path }
  local f
  if body then
    f = input_file(body)
    vim.list_extend(args, { '--input', f })
  end
  M.run(root, args, function(err, out)
    if f then
      os.remove(f)
    end
    if err then
      return cb(err)
    end
    cb(nil, util.json(out or '') or {})
  end)
end

--- Runs async steps one after another; stops at the first error.
---@param steps fun(cb: fun(err: string?))[]
---@param done fun(err: string?)
function M.chain(steps, done)
  local i = 0
  local function nxt(err)
    if err then
      return done(err)
    end
    i = i + 1
    if i > #steps then
      return done(nil)
    end
    steps[i](nxt)
  end
  nxt()
end

--- The repository of the current buffer or directory, or an error.
---@return string? root, gitvim.Repo? repo
function M.here()
  local root = git.root()
  if not root then
    util.err 'Not in a git repository'
    return nil
  end
  local repo = M.repo(root)
  if not repo then
    util.err('Remote ' .. config.options.gh.remote .. ' is not on github.com')
    return nil
  end
  return root, repo
end

return M
