local M = {}

---@class gitvim.Result
---@field code integer
---@field stdout string
---@field stderr string

---@param cmd string[]
---@param opts? {cwd?: string, env?: table<string,string>, stdin?: string, timeout?: integer}
---@return gitvim.Result
function M.run(cmd, opts)
  opts = opts or {}
  local ok, obj = pcall(vim.system, cmd, { cwd = opts.cwd, env = opts.env, stdin = opts.stdin, text = true })
  if not ok then
    return { code = 127, stdout = '', stderr = tostring(obj) }
  end
  local r = obj:wait(opts.timeout or 60000)
  return { code = r.code, stdout = r.stdout or '', stderr = r.stderr or '' }
end

---@param cmd string[]
---@param opts? {cwd?: string, env?: table<string,string>, stdin?: string}
---@param cb fun(r: gitvim.Result)
function M.spawn(cmd, opts, cb)
  opts = opts or {}
  local ok, err = pcall(vim.system, cmd, { cwd = opts.cwd, env = opts.env, stdin = opts.stdin, text = true }, function(r)
    vim.schedule(function()
      cb { code = r.code, stdout = r.stdout or '', stderr = r.stderr or '' }
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb { code = 127, stdout = '', stderr = tostring(err) }
    end)
  end
end

--- Runs async jobs in parallel and calls done with their results in order.
---@param jobs fun(cb: fun(v: any))[]
---@param done fun(results: any[])
function M.all(jobs, done)
  local res, left = {}, #jobs
  if left == 0 then
    return done(res)
  end
  for i, job in ipairs(jobs) do
    job(function(v)
      res[i] = v
      left = left - 1
      if left == 0 then
        done(res)
      end
    end)
  end
end

---@param msg string
---@param level? integer
function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = 'gitvim' })
end

---@param msg string
function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

---@param msg string
function M.err(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

---@param s string
---@return string
function M.trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

---@param s string
---@return string[]
function M.lines(s)
  if s == '' then
    return {}
  end
  local t = vim.split(s, '\n', { plain = true })
  if t[#t] == '' then
    t[#t] = nil
  end
  return t
end

---@param s string
---@return any?
function M.json(s)
  local ok, v = pcall(vim.json.decode, s, { luanil = { object = true, array = true } })
  return ok and v or nil
end

---@param path string
---@return string?
function M.read(path)
  local f = io.open(path, 'rb')
  if not f then
    return nil
  end
  local s = f:read '*a'
  f:close()
  return s
end

---@param path string
---@param s string
---@return boolean
function M.write(path, s)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local tmp = path .. '.tmp'
  local f = io.open(tmp, 'wb')
  if not f then
    return false
  end
  f:write(s)
  f:close()
  return os.rename(tmp, path) == true
end

---@param fn function
---@param ms integer
---@return function
function M.debounce(fn, ms)
  local timer = assert(vim.uv.new_timer())
  return function(...)
    local args = { ... }
    timer:stop()
    timer:start(ms, 0, function()
      vim.schedule(function()
        fn(unpack(args))
      end)
    end)
  end
end

---@param ft string
---@return string
function M.lang(ft)
  local ok, l = pcall(vim.treesitter.language.get_lang, ft)
  return (ok and l) or ft
end

---@param iso string? ISO 8601 timestamp
---@return string
function M.date(iso)
  if not iso or iso == '' then
    return ''
  end
  return (iso:gsub('T(%d+:%d+).*$', ' %1'))
end

--- Opens a URL with the system handler.
---@param url string
function M.browse(url)
  if vim.ui.open then
    vim.ui.open(url)
  else
    vim.fn.jobstart({ 'xdg-open', url }, { detach = true })
  end
end

---@param text string
---@return string
function M.fence(text)
  local n = 3
  for run in text:gmatch '`+' do
    n = math.max(n, #run + 1)
  end
  return string.rep('`', n)
end

---@param code string
---@param ft string
---@return string
function M.codeblock(code, ft)
  local f = M.fence(code)
  return f .. (ft or '') .. '\n' .. code .. (code:sub(-1) == '\n' and '' or '\n') .. f
end

---@param l1 integer
---@param l2 integer
---@return string
function M.range(l1, l2)
  return l1 == l2 and tostring(l1) or (l1 .. '-' .. l2)
end

return M
