local M = {}

---@param cmd string
---@param cwd? string
---@return string
function M.sh(cmd, cwd)
  local r = vim.system({ 'sh', '-c', cmd }, { cwd = cwd, text = true }):wait()
  if r.code ~= 0 then
    error(('command failed (%d): %s\n%s%s'):format(r.code, cmd, r.stdout, r.stderr), 2)
  end
  return vim.trim(r.stdout)
end

---@param files? table<string, string>
---@return string
function M.repo(files)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  dir = vim.uv.fs_realpath(dir)
  M.sh('git init -q && git commit -q --allow-empty -m init', dir)
  if files then
    M.write(dir, files)
    M.sh('git add -A && git commit -q -m files', dir)
  end
  return dir
end

---@param dir string
---@param files table<string, string>
function M.write(dir, files)
  for p, s in pairs(files) do
    local f = dir .. '/' .. p
    vim.fn.mkdir(vim.fs.dirname(f), 'p')
    local h = assert(io.open(f, 'wb'))
    h:write(s)
    h:close()
  end
end

function M.fake_reset()
  local d = vim.env.GITVIM_FAKE_DIR
  vim.fn.delete(d, 'rf')
  vim.fn.mkdir(d .. '/log', 'p')
  vim.fn.mkdir(d .. '/reply', 'p')
end

local n = 0
---@param name string
---@param glob string
---@param out string
---@param code? integer
function M.reply(name, glob, out, code)
  n = n + 1
  local f = ('%s/reply/%s.%03d'):format(vim.env.GITVIM_FAKE_DIR, name, n)
  local h = assert(io.open(f, 'wb'))
  h:write(glob .. '\n' .. (code or 0) .. '\n' .. out)
  h:close()
end

---@class Call
---@field argv string[]
---@field files table<string, string>

---@param name? string
---@return Call[]
function M.calls(name)
  local d = vim.env.GITVIM_FAKE_DIR .. '/log'
  local names = vim.fn.readdir(d)
  table.sort(names)
  local res = {}
  for _, f in ipairs(names) do
    if not f:find('.', 1, true) then
      local s = require('gitvim.util').read(d .. '/' .. f) or ''
      local argv = vim.split(s, '\0', { plain = true })
      argv[#argv] = nil
      if not name or argv[1] == name then
        local files = {}
        for _, x in ipairs { 'input', 'comments-file', 'body-file' } do
          local p = d .. '/' .. f .. '.' .. x
          if vim.uv.fs_stat(p) then
            files[x] = require('gitvim.util').read(p)
          end
        end
        res[#res + 1] = { argv = argv, files = files }
      end
    end
  end
  return res
end

---@param dir string
---@param rel string
---@return integer
function M.open(dir, rel)
  vim.cmd.edit(vim.fn.fnameescape(dir .. '/' .. rel))
  return vim.api.nvim_get_current_buf()
end

---@param buf integer
---@param ns integer
---@return vim.api.keyset.get_extmark_item[]
function M.marks(buf, ns)
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

function M.wipe()
  vim.cmd.stopinsert()
  vim.cmd 'silent! %bwipeout!'
end

--- Turns off every diff, closes extra tabs and wipes all buffers.
function M.reset()
  local inline = require 'gitvim.view.inline'
  for r in pairs(inline.roots) do
    inline.disable(r)
  end
  pcall(vim.cmd, 'silent! only!')
  pcall(vim.cmd, 'silent! tabonly!')
  require('gitvim.view.review').tabs = {}
  require('gitvim.gh.review').sessions = {}
  vim.t.gitvim_review, vim.t.gitvim_label = nil, nil
  M.wipe()
end

---@param dir string
---@param a? string
---@param b? string
---@return gitvim.Cmp
function M.cmp(dir, a, b)
  return assert(require('gitvim.compare').new(dir, a or 'HEAD', b))
end

--- Answers the next vim.ui.select with the item for which pick returns true
--- (or the first), and vim.ui.input with the default unless a value is given.
---@param pick? fun(item: any, text: string): boolean
function M.select(pick)
  vim.ui.select = function(items, opts, cb)
    for _, it in ipairs(items) do
      local text = opts and opts.format_item and opts.format_item(it) or tostring(it)
      if not pick or pick(it, text) then
        return cb(it)
      end
    end
    cb(nil)
  end
end

---@param value? string
function M.input(value)
  vim.ui.input = function(opts, cb)
    cb(value or (opts and opts.default))
  end
end

--- Waits until fn returns a truthy value; fails with msg otherwise.
---@param fn fun(): any
---@param msg? string|fun(): string
function M.wait_for(fn, msg)
  if not vim.wait(3000, function()
    return fn() and true or false
  end, 10) then
    error('timed out: ' .. (type(msg) == 'function' and msg() or msg or ''), 2)
  end
end

--- Saves the floating editor that is open with the given text.
---@param text string
function M.editor_save(text)
  local buf = vim.api.nvim_get_current_buf()
  assert(vim.api.nvim_buf_get_name(buf):find('gitvim://editor/', 1, true), 'no editor open')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n'))
  vim.cmd 'write'
end

---@param buf integer
---@return string[]
function M.lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

return M
