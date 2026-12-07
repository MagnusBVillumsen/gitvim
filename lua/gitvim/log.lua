local compare = require 'gitvim.compare'
local config = require 'gitvim.config'
local git = require 'gitvim.git'
local render = require 'gitvim.view.render'
local util = require 'gitvim.util'

--- A buffer listing commits. Pick one to see its changes, mark two to see
--- the range between them, or compare a commit with the working tree.
local M = {}

M.ns = vim.api.nvim_create_namespace 'gitvim.log'

---@class gitvim.LogState
---@field root string
---@field args string[]
---@field lines gitvim.LogLine[]
---@field mark? string sha marked with v
---@field prev? integer buffer shown before the log

---@type table<integer, gitvim.LogState>
M.bufs = {}

---@param s gitvim.LogState
---@return string[] lines, {row: integer, col: integer, len: integer, hl: string}[] spans
local function format(s)
  local out, spans = {}, {}
  for i, l in ipairs(s.lines) do
    local c = l.commit
    if not c then
      out[#out + 1] = l.graph
      spans[#spans + 1] = { row = i - 1, col = 0, len = #l.graph, hl = 'Comment' }
    else
      local parts = { l.graph }
      local col = #l.graph
      local function add(text, hl)
        if text == '' then
          return
        end
        spans[#spans + 1] = { row = i - 1, col = col, len = #text, hl = hl }
        parts[#parts + 1] = text
        col = col + #text + 1
      end
      add(c.short, 'Identifier')
      add(c.date, 'Comment')
      add(c.author, 'String')
      if c.refs ~= '' then
        add('(' .. c.refs .. ')', 'Function')
      end
      parts[#parts + 1] = c.subject
      out[#out + 1] = table.concat(parts, ' ')
    end
  end
  return out, spans
end

---@param buf integer
function M.render(buf)
  local s = M.bufs[buf]
  if not s then
    return
  end
  local lines, err = git.log(s.root, s.args, { max = config.options.log.max, graph = config.options.log.graph })
  if not lines then
    return util.err('git log failed: ' .. (err or ''))
  end
  s.lines = lines
  local text, spans = format(s)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  for _, sp in ipairs(spans) do
    vim.api.nvim_buf_set_extmark(buf, M.ns, sp.row, sp.col, { end_col = sp.col + sp.len, hl_group = sp.hl })
  end
  for i, l in ipairs(lines) do
    if s.mark and l.commit and l.commit.sha == s.mark then
      vim.api.nvim_buf_set_extmark(buf, M.ns, i - 1, 0, { line_hl_group = 'GitvimMark', sign_text = '▶' })
    end
  end
end

---@param buf integer
---@return gitvim.Commit?
local function under(buf)
  local s = M.bufs[buf]
  local l = s and s.lines[vim.api.nvim_win_get_cursor(0)[1]]
  return l and l.commit
end

---@param buf integer
---@param sha string
---@return integer?
local function row_of(buf, sha)
  for i, l in ipairs(M.bufs[buf].lines) do
    if l.commit and l.commit.sha == sha then
      return i
    end
  end
end

---@param cmp gitvim.Cmp?
---@param err string?
---@param mode? 'inline'|'split'
local function open(cmp, err, mode)
  if not cmp then
    return util.err(err or 'Nothing to compare')
  end
  require('gitvim.view.review').open(cmp, { mode = mode })
end

--- Actions on the commit under the cursor.
M.actions = {}

---@param buf integer
---@param mode? 'inline'|'split'
function M.actions.show(buf, mode)
  local c = under(buf)
  if c then
    local cmp, err = compare.commit(M.bufs[buf].root, c.sha)
    open(cmp, err, mode)
  end
end

--- From the commit to the working tree, including uncommitted changes.
---@param buf integer
function M.actions.since(buf)
  local c = under(buf)
  if c then
    open(compare.new(M.bufs[buf].root, c.sha, nil, 'since ' .. c.short))
  end
end

---@param buf integer
function M.actions.branch(buf)
  open(compare.branch(M.bufs[buf].root))
end

--- Marks a commit; the second mark opens the range covering both commits.
---@param buf integer
function M.actions.mark(buf)
  local s = M.bufs[buf]
  local c = under(buf)
  if not c then
    return
  end
  if not s.mark or s.mark == c.sha then
    s.mark = s.mark ~= c.sha and c.sha or nil
    M.render(buf)
    if s.mark then
      util.notify('Marked ' .. c.short .. '; press v on another commit for the range')
    end
    return
  end
  local a, b =
    s.mark, --[[@as string]]
    c.sha
  local ra, rb = row_of(buf, a) or 0, row_of(buf, b) or 0
  if ra < rb then
    a, b = b, a -- the log is newest first: the lower row is older
  end
  s.mark = nil
  M.render(buf)
  local root = s.root
  open(compare.new(root, git.parent(root, a), b, a:sub(1, 7) .. '..' .. b:sub(1, 7)))
end

--- Compares a branch or ref (old side) with the commit (new side).
---@param buf integer
function M.actions.against(buf)
  local s = M.bufs[buf]
  local c = under(buf)
  if not c then
    return
  end
  local refs = git.ok(s.root, { 'for-each-ref', '--sort=-committerdate', '--format=%(refname:short)', 'refs/heads', 'refs/remotes', 'refs/tags' }) or ''
  local list = vim.tbl_filter(function(r)
    return not r:find '/HEAD$'
  end, util.lines(refs))
  vim.ui.select(list, { prompt = 'Compare ' .. c.short .. ' against' }, function(ref)
    if ref then
      open(compare.new(s.root, ref, c.sha, ref .. '..' .. c.short))
    end
  end)
end

---@param buf integer
function M.actions.yank(buf)
  local c = under(buf)
  if c then
    vim.fn.setreg('"', c.sha)
    pcall(vim.fn.setreg, '+', c.sha)
    util.notify('Copied ' .. c.sha)
  end
end

---@param buf integer
function M.actions.browse(buf)
  local c = under(buf)
  if c then
    util.spawn({ config.options.gh.bin, 'browse', c.sha }, { cwd = M.bufs[buf].root }, function(r)
      if r.code ~= 0 then
        util.err('gh browse failed: ' .. util.trim(r.stderr))
      end
    end)
  end
end

---@param buf integer
function M.actions.all(buf)
  local s = M.bufs[buf]
  if vim.tbl_contains(s.args, '--all') then
    s.args = vim.tbl_filter(function(a)
      return a ~= '--all'
    end, s.args)
  else
    table.insert(s.args, 1, '--all')
  end
  M.render(buf)
end

---@param buf integer
function M.actions.close(buf)
  local s = M.bufs[buf]
  if s and s.prev and vim.api.nvim_buf_is_valid(s.prev) then
    vim.api.nvim_win_set_buf(0, s.prev)
  elseif #vim.api.nvim_list_wins() > 1 then
    vim.cmd.close()
  else
    vim.cmd.enew()
  end
end

local KEYS = {
  { '<CR>', 'show', 'Show commit (default view)' },
  { 'i', 'inline', 'Show commit inline' },
  { 's', 'split', 'Show commit side by side' },
  { 'v', 'mark', 'Mark; on a second commit: range covering both' },
  { 'm', 'since', 'Commit → working tree (incl. uncommitted)' },
  { 'M', 'branch', 'Whole branch since main/master' },
  { 'b', 'against', 'Compare a branch/ref with this commit' },
  { 'y', 'yank', 'Copy hash' },
  { 'o', 'browse', 'Open on GitHub' },
  { 'a', 'all', 'Toggle all branches' },
  { 'R', 'refresh', 'Refresh' },
  { 'q', 'close', 'Close' },
}

---@param buf integer
local function keymaps(buf)
  for _, k in ipairs(KEYS) do
    vim.keymap.set('n', k[1], function()
      local name = k[2]
      if name == 'inline' or name == 'split' then
        M.actions.show(buf, name --[[@as 'inline'|'split']])
      elseif name == 'refresh' then
        M.render(buf)
      else
        M.actions[name](buf)
      end
    end, { buffer = buf, nowait = true, desc = k[3] })
  end
  vim.keymap.set('n', 'g?', function()
    local lines = vim.tbl_map(function(k)
      return ('%-5s %s'):format(k[1], k[3])
    end, KEYS)
    util.notify(table.concat(lines, '\n'))
  end, { buffer = buf, desc = 'Help' })
end

--- Opens the commit log of the current repository.
---@param args? string[] extra git log arguments, e.g. a path or --all
function M.open(args)
  local root = git.root()
  if not root then
    return util.err 'Not in a git repository'
  end
  render.highlights()
  args = vim.tbl_map(function(a)
    return a == '%' and (git.rel(root, vim.api.nvim_buf_get_name(0)) or a) or a
  end, args or {})
  local prev = vim.api.nvim_get_current_buf()
  local name = 'gitvim://log/' .. root .. (#args > 0 and (' ' .. table.concat(args, ' ')) or '')
  local buf = vim.fn.bufnr(name)
  if buf < 1 then
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, name)
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'hide'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'gitvim-log'
    keymaps(buf)
  end
  M.bufs[buf] = { root = root, args = args, lines = {}, prev = prev ~= buf and prev or nil }
  vim.api.nvim_win_set_buf(0, buf)
  vim.wo.wrap, vim.wo.cursorline = false, true
  M.render(buf)
end

return M
