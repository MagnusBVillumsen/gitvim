local compare = require 'gitvim.compare'
local config = require 'gitvim.config'
local inline = require 'gitvim.view.inline'
local render = require 'gitvim.view.render'
local util = require 'gitvim.util'

--- A review tab: a panel of changed files on the left and the selected file
--- on the right, as an inline diff or side by side.
local M = {}

---@class gitvim.Review
---@field tab integer
---@field cmp gitvim.Cmp
---@field mode 'inline'|'split'
---@field changes gitvim.Change[]
---@field idx integer
---@field panel integer panel buffer
---@field new_win? integer
---@field old_win? integer
---@field marks? table<string, string> per-path marker shown in the panel (e.g. viewed)
---@field on_close? fun(r: gitvim.Review)
---@field keys? gitvim.PanelKey[]

---@class gitvim.PanelKey
---@field [1] string lhs
---@field [2] fun(r: gitvim.Review, c: gitvim.Change?) c: the file under the cursor
---@field [3] string description

---@type table<integer, gitvim.Review>
M.tabs = {}

M.ns = vim.api.nvim_create_namespace 'gitvim.panel'

local HEADER = 3

---@param tab? integer
---@return gitvim.Review?
function M.get(tab)
  return M.tabs[tab or vim.api.nvim_get_current_tabpage()]
end

---@return boolean
function M.has_live()
  for _, r in pairs(M.tabs) do
    if compare.live(r.cmp) then
      return true
    end
  end
  return false
end

---@param win? integer
---@return boolean
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---@param r gitvim.Review
---@return integer?
local function panel_win(r)
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(r.tab)) do
    if vim.api.nvim_win_get_buf(w) == r.panel then
      return w
    end
  end
end

---@param r gitvim.Review
function M.render_panel(r)
  if not vim.api.nvim_buf_is_valid(r.panel) then
    return
  end
  local lines = {
    r.cmp.label,
    ('%d file(s)  [%s]%s'):format(#r.changes, r.mode, config.options.diff.old and '' or '  removed lines hidden'),
    '',
  }
  local add, del = 0, 0
  for _, c in ipairs(r.changes) do
    add, del = add + (c.add or 0), del + (c.del or 0)
    local mark = r.marks and r.marks[c.path] or ' '
    lines[#lines + 1] = ('%s %s %s  +%d -%d'):format(mark, c.status, c.path, c.add or 0, c.del or 0)
  end
  lines[2] = lines[2] .. ('  +%d -%d'):format(add, del)
  if #r.changes == 0 then
    lines[#lines + 1] = '  (no changes)'
  end
  vim.bo[r.panel].modifiable = true
  vim.api.nvim_buf_set_lines(r.panel, 0, -1, false, lines)
  vim.bo[r.panel].modifiable = false
  vim.api.nvim_buf_clear_namespace(r.panel, M.ns, 0, -1)
  vim.api.nvim_buf_set_extmark(r.panel, M.ns, 0, 0, { line_hl_group = 'GitvimPanelHeader' })
  vim.api.nvim_buf_set_extmark(r.panel, M.ns, 1, 0, { line_hl_group = 'Comment' })
  for i, c in ipairs(r.changes) do
    local row = HEADER + i - 1
    vim.api.nvim_buf_set_extmark(r.panel, M.ns, row, 2, { end_col = 3, hl_group = 'GitvimStatus' .. (c.status == 'T' and 'M' or c.status) })
    if i == r.idx then
      vim.api.nvim_buf_set_extmark(r.panel, M.ns, row, 0, { line_hl_group = 'GitvimPanelCurrent' })
    end
  end
  local w = panel_win(r)
  if w and r.idx > 0 and vim.api.nvim_get_current_win() ~= w then
    pcall(vim.api.nvim_win_set_cursor, w, { HEADER + r.idx, 0 })
  end
end

---@param r gitvim.Review
---@param buf integer
local function release(r, buf)
  local a = inline.bufs[buf]
  if a and a.cmp == r.cmp then
    inline.detach(buf)
    local ip = inline.roots[r.cmp.root]
    if ip and vim.bo[buf].buftype == '' then
      local path = compare.path_of(ip.cmp, buf)
      if path then
        inline.attach(buf, ip.cmp, path)
      end
    end
  end
end

---@param r gitvim.Review
---@return integer
local function content_win(r)
  if valid(r.new_win) then
    return r.new_win --[[@as integer]]
  end
  local pw = panel_win(r)
  vim.api.nvim_set_current_win(pw or 0)
  vim.cmd 'belowright vsplit'
  r.new_win = vim.api.nvim_get_current_win()
  if pw then
    vim.api.nvim_win_set_width(pw, config.options.diff.panel_width)
  end
  return r.new_win --[[@as integer]]
end

---@param r gitvim.Review
---@param i integer
---@param opts? {focus?: boolean, line?: integer}
function M.show(r, i, opts)
  opts = opts or {}
  local c = r.changes[i]
  if not c then
    return
  end
  r.idx = i
  local nw = content_win(r)
  local prev_new = vim.api.nvim_win_get_buf(nw)
  local new = compare.new_buf(r.cmp, c)
  vim.api.nvim_win_set_buf(nw, new)
  if prev_new ~= new then
    release(r, prev_new)
  end

  if r.mode == 'split' then
    local old = compare.old_buf(r.cmp, c)
    if not valid(r.old_win) then
      vim.api.nvim_set_current_win(nw)
      vim.cmd 'leftabove vsplit'
      r.old_win = vim.api.nvim_get_current_win()
    end
    local prev_old = vim.api.nvim_win_get_buf(r.old_win)
    vim.api.nvim_win_set_buf(r.old_win, old)
    if prev_old ~= old then
      release(r, prev_old)
    end
    for _, w in ipairs { r.old_win, nw } do
      vim.api.nvim_win_call(w, function()
        vim.cmd 'diffthis'
      end)
    end
    vim.wo[r.old_win].scrollbind = true
    inline.attach(old, r.cmp, c.path, { diff = false, side = 'old' })
    inline.attach(new, r.cmp, c.path, { diff = false })
  else
    if valid(r.old_win) then
      local ob = vim.api.nvim_win_get_buf(r.old_win)
      vim.api.nvim_win_close(r.old_win, true)
      release(r, ob)
    end
    r.old_win = nil
    vim.api.nvim_win_call(nw, function()
      vim.cmd 'diffoff'
    end)
    inline.attach(new, r.cmp, c.path)
  end
  M.render_panel(r)
  local pw = panel_win(r)
  if pw then
    vim.api.nvim_win_set_width(pw, config.options.diff.panel_width)
  end
  if opts.focus ~= false then
    vim.api.nvim_set_current_win(nw)
    local line = opts.line
    if not line then
      local a = inline.bufs[new]
      local h = a and a.hunks[1]
      line = h and math.max(h.new_start, 1) or 1
    end
    pcall(vim.api.nvim_win_set_cursor, nw, { math.min(line, vim.api.nvim_buf_line_count(new)), 0 })
    vim.cmd 'normal! zz'
  end
end

--- Index of a path in the changes, or nil.
---@param r gitvim.Review
---@param path string
---@return integer?
local function index_of(r, path)
  for i, c in ipairs(r.changes) do
    if c.path == path then
      return i
    end
  end
end

---@param r gitvim.Review
function M.refresh(r)
  local cur = r.changes[r.idx]
  r.changes = compare.changes(r.cmp)
  r.idx = cur and index_of(r, cur.path) or (r.changes[1] and 1 or 0)
  M.render_panel(r)
  if not valid(r.new_win) and r.idx > 0 then
    M.show(r, r.idx, { focus = false })
  end
end

function M.refresh_live()
  for _, r in pairs(M.tabs) do
    if compare.live(r.cmp) then
      M.refresh(r)
    end
  end
end

---@param r gitvim.Review
function M.toggle_mode(r)
  r.mode = r.mode == 'inline' and 'split' or 'inline'
  if r.idx > 0 then
    local line = valid(r.new_win) and vim.api.nvim_win_get_cursor(r.new_win)[1] or nil
    M.show(r, r.idx, { line = line })
  else
    M.render_panel(r)
  end
end

---@param r gitvim.Review
---@param dir 1|-1
function M.step(r, dir)
  if #r.changes == 0 then
    return
  end
  local i = r.idx + dir
  if i < 1 then
    i = #r.changes
  elseif i > #r.changes then
    i = 1
  end
  M.show(r, i)
end

--- Next/previous hunk; continues into the next/previous file.
---@param r gitvim.Review
---@param dir 1|-1
function M.hunk(r, dir)
  if vim.wo.diff then
    local before = vim.fn.line '.'
    vim.cmd('normal! ' .. (dir > 0 and ']c' or '[c'))
    if vim.fn.line '.' ~= before then
      return
    end
  else
    local l = inline.hunk_in_buf(dir)
    if l then
      vim.api.nvim_win_set_cursor(0, { l, 0 })
      vim.cmd 'normal! zz'
      return
    end
  end
  local i = r.idx + dir
  if i < 1 or i > #r.changes then
    return util.notify(dir > 0 and 'Last change' or 'First change')
  end
  M.show(r, i)
  if dir < 0 then
    local a = inline.bufs[vim.api.nvim_get_current_buf()]
    local h = a and a.hunks[#a.hunks]
    if h then
      vim.api.nvim_win_set_cursor(0, { math.max(h.new_start, 1), 0 })
    elseif vim.wo.diff then
      vim.cmd 'normal! G[c'
    end
  end
end

---@param r gitvim.Review
function M.close(r)
  M.tabs[r.tab] = nil
  for _, w in ipairs { r.new_win, r.old_win } do
    if valid(w) then
      release(r, vim.api.nvim_win_get_buf(w))
    end
  end
  if r.on_close then
    r.on_close(r)
  end
  if vim.api.nvim_tabpage_is_valid(r.tab) and #vim.api.nvim_list_tabpages() > 1 then
    vim.cmd.tabclose(vim.api.nvim_tabpage_get_number(r.tab))
  end
end

local HELP = {
  '<CR>/o  open file',
  's       toggle inline / side by side',
  'x       show/hide removed lines',
  ']f [f   next/previous file',
  ']h [h   next/previous hunk',
  'R       refresh',
  'q       close the review tab',
}

---@param r gitvim.Review
local function panel_keys(r)
  local function map(lhs, fn, desc)
    vim.keymap.set('n', lhs, fn, { buffer = r.panel, nowait = true, desc = desc })
  end
  local function under()
    local row = vim.api.nvim_win_get_cursor(0)[1] - HEADER
    return r.changes[row] and row or nil
  end
  map('<CR>', function()
    local i = under()
    if i then
      M.show(r, i)
    end
  end, 'Open file')
  map('o', function()
    local i = under()
    if i then
      M.show(r, i, { focus = false })
    end
  end, 'Preview file')
  map('s', function()
    M.toggle_mode(r)
  end, 'Toggle inline / side by side')
  map('x', function()
    inline.toggle_old()
    M.render_panel(r)
  end, 'Show/hide removed lines')
  map('R', function()
    M.refresh(r)
  end, 'Refresh')
  map('q', function()
    M.close(r)
  end, 'Close review')
  local help = vim.deepcopy(HELP)
  for _, k in ipairs(r.keys or {}) do
    map(k[1], function()
      local i = under()
      k[2](r, i and r.changes[i] or r.changes[r.idx])
    end, k[3])
    help[#help + 1] = ('%-7s %s'):format(k[1], k[3])
  end
  map('g?', function()
    util.notify(table.concat(help, '\n'))
  end, 'Help')
end

---@class gitvim.ReviewOpts
---@field mode? 'inline'|'split'
---@field path? string file to show first
---@field line? integer
---@field marks? table<string, string>
---@field on_close? fun(r: gitvim.Review)
---@field keys? gitvim.PanelKey[] extra panel keys

--- Opens a review tab for a comparison.
---@param cmp gitvim.Cmp
---@param opts? gitvim.ReviewOpts
---@return gitvim.Review
function M.open(cmp, opts)
  opts = opts or {}
  render.highlights()
  inline.ensure()
  vim.cmd 'tabnew'
  local tab = vim.api.nvim_get_current_tabpage()
  vim.cmd.tcd(vim.fn.fnameescape(cmp.root))
  vim.t[tab].gitvim_review = true
  local label = cmp.label
  if #label > 30 then
    label = label:sub(1, 29) .. '…'
  end
  vim.t[tab].gitvim_label = ' ' .. label
  local panel = vim.api.nvim_get_current_buf()
  vim.bo[panel].buftype = 'nofile'
  vim.bo[panel].bufhidden = 'wipe'
  vim.bo[panel].swapfile = false
  vim.bo[panel].filetype = 'gitvim-panel'
  pcall(vim.api.nvim_buf_set_name, panel, 'gitvim://review/' .. tab)
  vim.wo.number, vim.wo.relativenumber, vim.wo.signcolumn = false, false, 'no'
  vim.wo.cursorline, vim.wo.winfixwidth, vim.wo.wrap = true, true, false

  ---@type gitvim.Review
  local r = {
    tab = tab,
    cmp = cmp,
    mode = opts.mode or config.options.diff.view,
    changes = compare.changes(cmp),
    idx = 0,
    panel = panel,
    marks = opts.marks,
    on_close = opts.on_close,
    keys = opts.keys,
  }
  M.tabs[tab] = r
  panel_keys(r)
  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = panel,
    once = true,
    callback = function()
      vim.schedule(function()
        if M.tabs[tab] == r then
          M.close(r)
        end
      end)
    end,
  })
  local first = opts.path and index_of(r, opts.path) or 1
  if r.changes[first] then
    M.show(r, first, { line = opts.line })
  else
    M.render_panel(r)
  end
  if compare.live(cmp) then
    inline.ensure_timer()
  end
  return r
end

--- The changed file under the cursor, for actions that work on files.
---@return gitvim.Review?, gitvim.Change?
function M.current()
  local r = M.get()
  if not r then
    return nil
  end
  return r, r.changes[r.idx]
end

function M.setup()
  vim.api.nvim_create_autocmd('TabClosed', {
    group = vim.api.nvim_create_augroup('gitvim.review', { clear = true }),
    callback = function()
      for tab, r in pairs(M.tabs) do
        if not vim.api.nvim_tabpage_is_valid(tab) then
          M.tabs[tab] = nil
          for buf, a in pairs(inline.bufs) do
            if a.cmp == r.cmp then
              release(r, buf)
            end
          end
          if r.on_close then
            r.on_close(r)
          end
        end
      end
    end,
  })
end

return M
