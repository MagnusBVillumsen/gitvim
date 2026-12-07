local compare = require 'gitvim.compare'
local config = require 'gitvim.config'
local diff = require 'gitvim.diff'
local git = require 'gitvim.git'
local render = require 'gitvim.view.render'
local util = require 'gitvim.util'

--- Inline diffs drawn into buffers: green added lines, removed lines as red
--- virtual lines. A buffer is attached to a comparison and a path; buffers
--- of the working tree redraw live while they are edited or reloaded.
local M = {}

---@class gitvim.Attached
---@field cmp gitvim.Cmp
---@field path string
---@field diff boolean draw the diff (false: overlays only, e.g. in split view)
---@field side 'new'|'old'
---@field hunks gitvim.Hunk[]

---@type table<integer, gitvim.Attached>
M.bufs = {}

---@alias gitvim.Overlay fun(buf: integer, a: gitvim.Attached)

---@type table<string, {draw: gitvim.Overlay, clear: fun(buf: integer)}>
M.overlays = {}

---@class gitvim.InPlace
---@field cmp gitvim.Cmp
---@field changes gitvim.Change[]
---@field items {path: string, lnum: integer, text: string}[]

--- In-place mode: every buffer of a root shows its diff against a base.
---@type table<string, gitvim.InPlace>
M.roots = {}

local QF_TITLE = 'gitvim diff'
local redraws = {} ---@type table<integer, function>
local group ---@type integer?
local timer ---@type uv.uv_timer_t?

---@param buf integer
function M.draw(buf)
  local a = M.bufs[buf]
  if not a or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if a.diff then
    local old = compare.old(a.cmp, a.path)
    if old == false then
      a.hunks = {}
      render.clear(buf)
    else
      a.hunks = diff.hunks(old, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      render.draw(buf, a.hunks, { old = old })
    end
  else
    a.hunks = {}
    render.clear(buf)
  end
  for _, ov in pairs(M.overlays) do
    ov.draw(buf, a)
  end
end

function M.redraw_all()
  for buf in pairs(M.bufs) do
    M.draw(buf)
  end
end

---@param buf integer
---@param cmp gitvim.Cmp
---@param path string
---@param opts? {diff?: boolean, side?: 'new'|'old'}
function M.attach(buf, cmp, path, opts)
  opts = opts or {}
  M.ensure()
  render.highlights()
  M.bufs[buf] = { cmp = cmp, path = path, diff = opts.diff ~= false, side = opts.side or 'new', hunks = {} }
  if compare.live(cmp) and vim.bo[buf].buftype == '' and not redraws[buf] then
    redraws[buf] = util.debounce(function()
      M.draw(buf)
    end, config.options.diff.debounce)
    if config.options.diff.autoread then
      vim.bo[buf].autoread = true
    end
  end
  M.draw(buf)
end

---@param buf integer
function M.detach(buf)
  M.bufs[buf] = nil
  redraws[buf] = nil
  render.clear(buf)
  for _, ov in pairs(M.overlays) do
    ov.clear(buf)
  end
end

---@param name string
---@param ov {draw: gitvim.Overlay, clear: fun(buf: integer)}?
function M.overlay(name, ov)
  local old = M.overlays[name]
  if old then
    for buf in pairs(M.bufs) do
      old.clear(buf)
    end
  end
  M.overlays[name] = ov
  M.redraw_all()
end

--- Shows or hides removed lines everywhere.
function M.toggle_old()
  config.options.diff.old = not config.options.diff.old
  M.redraw_all()
  util.notify(config.options.diff.old and 'Showing removed lines' or 'Hiding removed lines')
end

---@param buf integer
---@return string? root
---@return string? path
local function file_of(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= '' then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' or name:find '^%a[%w+.-]*://' then
    return nil
  end
  local root = git.root(name)
  if not root then
    return nil
  end
  return root, git.rel(root, name)
end

---@param buf integer
local function attach_in_place(buf)
  local root, path = file_of(buf)
  local ip = root and M.roots[root]
  if not ip or not path then
    return
  end
  local cur = M.bufs[buf]
  if cur and cur.cmp ~= ip.cmp and vim.t.gitvim_review then
    return -- a review tab owns this buffer right now
  end
  M.attach(buf, ip.cmp, path)
end

---@param path string
---@param root string
---@return string[]
local function current_lines(root, path)
  local abs = root .. '/' .. path
  local buf = vim.fn.bufnr(abs)
  if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  return util.lines(util.read(abs) or '')
end

--- Recomputes changed files and hunks of an in-place root.
---@param root string
---@param opts? {qf?: boolean}
function M.refresh(root, opts)
  local ip = M.roots[root]
  if not ip then
    return
  end
  ip.changes = compare.changes(ip.cmp)
  local items = {}
  for _, c in ipairs(ip.changes) do
    local old = c.status == 'A' and {} or compare.old(ip.cmp, c.path)
    if c.status == 'D' then
      items[#items + 1] = { path = c.path, lnum = 1, text = 'deleted' }
    elseif old == false then
      items[#items + 1] = { path = c.path, lnum = 1, text = 'binary or large' }
    else
      for _, h in ipairs(diff.hunks(old, current_lines(root, c.path))) do
        items[#items + 1] = {
          path = c.path,
          lnum = math.max(h.new_start, 1),
          text = ('%s +%d -%d'):format(c.status, h.new_count, h.old_count),
        }
      end
    end
  end
  ip.items = items
  local info = vim.fn.getqflist { title = 0 }
  if (opts and opts.qf) or info.title == QF_TITLE then
    local list = {}
    for _, it in ipairs(items) do
      list[#list + 1] = { filename = root .. '/' .. it.path, lnum = it.lnum, text = it.text }
    end
    vim.fn.setqflist({}, (opts and opts.qf) and ' ' or 'r', { title = QF_TITLE, items = list })
  end
end

--- Debounced refresh of everything live, driven by the file watcher.
M.kick = util.debounce(function()
  for root in pairs(M.roots) do
    M.refresh(root)
  end
  local review = package.loaded['gitvim.view.review']
  if review then
    review.refresh_live()
  end
end, 300)

local function any_live()
  if next(M.roots) then
    return true
  end
  local review = package.loaded['gitvim.view.review']
  return review ~= nil and review.has_live()
end

local function tick()
  if not any_live() then
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    return
  end
  if config.options.watch.enabled then
    require('gitvim.watch').check_all()
  elseif vim.api.nvim_get_mode().mode:sub(1, 1) ~= 'c' then
    pcall(vim.cmd.checktime)
  end
  M.kick()
end

--- Starts the refresh timer while live comparisons exist.
function M.ensure_timer()
  local iv = config.options.diff.interval
  if timer or iv <= 0 then
    return
  end
  timer = assert(vim.uv.new_timer())
  timer:start(iv, iv, vim.schedule_wrap(tick))
end

function M.setup()
  group = vim.api.nvim_create_augroup('gitvim.inline', { clear = true })
  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufWinEnter', 'FileChangedShellPost' }, {
    group = group,
    callback = function(ev)
      if next(M.roots) then
        attach_in_place(ev.buf)
      end
      if ev.event ~= 'BufWinEnter' and M.bufs[ev.buf] then
        M.draw(ev.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = group,
    callback = function(ev)
      local f = redraws[ev.buf]
      if f then
        f()
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    callback = function()
      if any_live() then
        M.kick()
      end
    end,
  })
  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = M.redraw_all,
  })
  vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufDelete' }, {
    group = group,
    callback = function(ev)
      M.bufs[ev.buf] = nil
      redraws[ev.buf] = nil
    end,
  })
end

function M.ensure()
  if not group then
    M.setup()
  end
end

--- Turns on in-place diffs for a root.
---@param cmp gitvim.Cmp
---@param opts? {qf?: boolean, quiet?: boolean}
function M.enable(cmp, opts)
  opts = opts or {}
  M.ensure()
  M.disable(cmp.root)
  M.roots[cmp.root] = { cmp = cmp, changes = {}, items = {} }
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      attach_in_place(buf)
    end
  end
  M.refresh(cmp.root, { qf = opts.qf ~= false })
  if compare.live(cmp) then
    M.ensure_timer()
  end
  if not opts.quiet then
    util.notify(('Diff vs %s: %d file(s) changed'):format(cmp.label, #M.roots[cmp.root].changes))
  end
end

---@param root string
function M.disable(root)
  local ip = M.roots[root]
  if not ip then
    return
  end
  M.roots[root] = nil
  for buf, a in pairs(M.bufs) do
    if a.cmp == ip.cmp then
      M.detach(buf)
    end
  end
end

---@param root? string
---@return gitvim.InPlace?
function M.get(root)
  root = root or git.root()
  return root and M.roots[root] or nil
end

---@type table<string, gitvim.Cmp>
local last = {}

--- Toggles the in-place diff for the current repository, against HEAD or
--- the base used last.
function M.toggle()
  local root = git.root()
  if not root then
    return util.err 'Not in a git repository'
  end
  if M.roots[root] then
    last[root] = M.roots[root].cmp
    return M.disable(root)
  end
  local cmp = last[root] ---@type gitvim.Cmp?
  if not cmp then
    local err
    cmp, err = compare.new(root, 'HEAD', nil, 'HEAD')
    if not cmp then
      return util.err(err or 'HEAD not found')
    end
  end
  M.enable(cmp)
end

--- Picker over bases for the in-place diff.
function M.pick_base()
  local root = git.root()
  if not root then
    return util.err 'Not in a git repository'
  end
  local items = { { label = 'HEAD (uncommitted changes)', rev = 'HEAD' } }
  local def = git.default_branch(root)
  if def then
    local mb = git.merge_base(root, 'HEAD', def)
    if mb then
      items[#items + 1] = { label = 'merge-base with ' .. def .. ' (whole branch)', rev = mb }
    end
  end
  local refs = git.ok(root, { 'for-each-ref', '--sort=-committerdate', '--count=30', '--format=%(refname:short)', 'refs/heads', 'refs/remotes' }) or ''
  for _, r in ipairs(util.lines(refs)) do
    if not r:find '/HEAD$' and r ~= 'origin' then
      items[#items + 1] = { label = 'branch ' .. r, rev = r }
    end
  end
  local log = git.log(root, {}, { max = 30, graph = false }) or {}
  for _, l in ipairs(log) do
    local c = l.commit
    if c then
      items[#items + 1] = { label = ('commit %s %s  %s'):format(c.short, c.date, c.subject), rev = c.sha }
    end
  end
  vim.ui.select(items, {
    prompt = 'Diff against',
    format_item = function(i)
      return i.label
    end,
  }, function(i)
    if not i then
      return
    end
    local cmp, err = compare.new(root, i.rev, nil, i.label)
    if not cmp then
      return util.err(err or '')
    end
    M.enable(cmp)
  end)
end

--- Hunk positions of an in-place root, with live hunks for the current buffer.
---@param root string
---@return {path: string, lnum: integer}[]
local function positions(root)
  local ip = assert(M.roots[root])
  local _, cur = file_of(0)
  local res = {}
  for _, it in ipairs(ip.items) do
    if it.path ~= cur then
      res[#res + 1] = { path = it.path, lnum = it.lnum }
    end
  end
  local a = M.bufs[vim.api.nvim_get_current_buf()]
  if cur and a then
    for _, h in ipairs(a.hunks) do
      res[#res + 1] = { path = cur, lnum = math.max(h.new_start, 1) }
    end
  end
  table.sort(res, function(x, y)
    return x.path == y.path and x.lnum < y.lnum or x.path < y.path
  end)
  return res
end

---@param list {path: string, lnum: integer}[]
---@param cur string
---@param line integer
---@param dir 1|-1
---@return {path: string, lnum: integer}?
local function step(list, cur, line, dir)
  if dir > 0 then
    for _, p in ipairs(list) do
      if p.path > cur or (p.path == cur and p.lnum > line) then
        return p
      end
    end
    return list[1]
  end
  for i = #list, 1, -1 do
    local p = list[i]
    if p.path < cur or (p.path == cur and p.lnum < line) then
      return p
    end
  end
  return list[#list]
end

--- Next/previous hunk in the current buffer; nil when there is none in
--- that direction.
---@param dir 1|-1
---@return integer?
function M.hunk_in_buf(dir)
  local a = M.bufs[vim.api.nvim_get_current_buf()]
  if not a then
    return nil
  end
  local line = vim.fn.line '.'
  local target
  for _, h in ipairs(a.hunks) do
    local l = math.max(h.new_start, 1)
    if dir > 0 and l > line then
      target = l
      break
    elseif dir < 0 and l < line then
      target = l
    end
  end
  return target
end

--- Jumps to the next/previous hunk across all changed files of the in-place
--- root. Returns false when no in-place diff is on.
---@param dir 1|-1
---@return boolean
function M.nav(dir)
  local root = git.root()
  if not root or not M.roots[root] then
    return false
  end
  local list = positions(root)
  if #list == 0 then
    util.notify 'No changes'
    return true
  end
  local _, cur = file_of(0)
  local target = step(list, cur or '', vim.fn.line '.', dir)
  if not target then
    return true
  end
  if target.path ~= cur then
    vim.cmd.edit(vim.fn.fnameescape(root .. '/' .. target.path))
  end
  vim.api.nvim_win_set_cursor(0, { math.min(target.lnum, vim.api.nvim_buf_line_count(0)), 0 })
  vim.cmd 'normal! zz'
  return true
end

--- Next/previous changed file of the in-place root.
---@param dir 1|-1
---@return boolean handled
function M.nav_file(dir)
  local root = git.root()
  local ip = root and M.roots[root]
  if not ip then
    return false
  end
  local files = vim.tbl_filter(function(c)
    return c.status ~= 'D'
  end, ip.changes)
  if #files == 0 then
    util.notify 'No changes'
    return true
  end
  local _, cur = file_of(0)
  local list = vim.tbl_map(function(c)
    return { path = c.path, lnum = 0 }
  end, files)
  local target = step(list, cur or '', dir > 0 and math.huge or -1, dir)
  if target then
    vim.cmd.edit(vim.fn.fnameescape(root .. '/' .. target.path))
    local items = vim.tbl_filter(function(it)
      return it.path == target.path
    end, ip.items)
    if items[1] then
      pcall(vim.api.nvim_win_set_cursor, 0, { items[1].lnum, 0 })
    end
  end
  return true
end

--- Picker over changed files of the in-place root.
function M.files()
  local root = git.root()
  local ip = root and M.roots[root]
  if not root or not ip then
    return util.warn 'In-place diff is off'
  end
  M.refresh(root)
  vim.ui.select(ip.changes, {
    prompt = 'Changed vs ' .. ip.cmp.label,
    format_item = function(c)
      return ('%s %s  +%d -%d'):format(c.status, c.path, c.add or 0, c.del or 0)
    end,
  }, function(c)
    if c and c.status ~= 'D' then
      vim.cmd.edit(vim.fn.fnameescape(root .. '/' .. c.path))
      for _, it in ipairs(ip.items) do
        if it.path == c.path then
          pcall(vim.api.nvim_win_set_cursor, 0, { it.lnum, 0 })
          break
        end
      end
    end
  end)
end

return M
