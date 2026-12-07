local config = require 'gitvim.config'
local doc = require 'gitvim.gh.doc'
local util = require 'gitvim.util'

--- Keys and the action menu of GitHub document buffers.
local M = {}

---@class gitvim.Action
---@field name string
---@field desc string
---@field run fun(d: gitvim.Doc)

local n = 0

--- The section a reply under s belongs to: a review thread or a top-level
--- discussion comment. nil when the document has no threads (issues).
---@param d gitvim.Doc
---@param s gitvim.Section
---@return gitvim.Section?
local function anchor(d, s)
  if s.kind == 'thread' then
    return s
  end
  if s.parent then
    for _, x in ipairs(d.sections) do
      if x.id == s.parent then
        return x
      end
    end
  end
  if d.kind == 'discussion' and s.kind == 'comment' then
    return s
  end
end

---@param d gitvim.Doc
---@param s gitvim.Section
local function quote(d, s)
  local texts = doc.texts(d) or {}
  local text = texts[s.key] or s.text
  local lines = { ('@%s wrote:'):format(s.author or '?') }
  for _, l in ipairs(vim.split(text, '\n', { plain = true })) do
    lines[#lines + 1] = '> ' .. l
  end
  lines[#lines + 1] = ''
  doc.goto_new(d)
  vim.cmd.stopinsert()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  vim.api.nvim_buf_set_lines(d.buf, row - 1, row - 1, false, lines)
  vim.api.nvim_win_set_cursor(0, { row + #lines, 0 })
  vim.cmd.startinsert()
end

--- Starts a reply to the section under the cursor.
---@param d gitvim.Doc
function M.reply(d)
  local s = doc.at_cursor(d)
  if not s or s.kind == 'new' or s.kind == 'reply' then
    return doc.goto_new(d)
  end
  local a = anchor(d, s)
  if not a then
    if s.kind == 'comment' or s.kind == 'body' then
      return quote(d, s)
    end
    return doc.goto_new(d)
  end
  n = n + 1
  doc.insert_after(d, a, {
    key = 'reply' .. n,
    kind = 'reply',
    level = 3,
    header = '↳ Reply (write below, :w to post)',
    text = '',
    editable = true,
    parent = a.id,
  })
end

---@param d gitvim.Doc
---@return gitvim.Action[]
function M.list(d)
  local list = {
    { name = 'comment', desc = 'New comment', run = doc.goto_new },
    { name = 'reply', desc = 'Reply to the comment or thread under the cursor', run = M.reply },
  }
  if d.actions then
    vim.list_extend(list, d.actions(d))
  end
  vim.list_extend(list, {
    {
      name = 'browse',
      desc = 'Open in the browser',
      run = function(x)
        if x.url then
          util.browse(x.url)
        end
      end,
    },
    {
      name = 'yank',
      desc = 'Copy URL',
      run = function(x)
        if x.url then
          vim.fn.setreg('"', x.url)
          pcall(vim.fn.setreg, '+', x.url)
          util.notify('Copied ' .. x.url)
        end
      end,
    },
    {
      name = 'reload',
      desc = 'Reload (drops unsaved edits)',
      run = function(x)
        if vim.bo[x.buf].modified and vim.fn.confirm('Drop unsaved edits?', '&Yes\n&No', 2) ~= 1 then
          return
        end
        x.reload(x)
      end,
    },
  })
  return list
end

---@param d gitvim.Doc
---@param name string
function M.run(d, name)
  for _, a in ipairs(M.list(d)) do
    if a.name == name then
      return a.run(d)
    end
  end
  util.warn(('%s is not available here'):format(name))
end

---@param d gitvim.Doc
function M.menu(d)
  vim.ui.select(M.list(d), {
    prompt = 'GitHub',
    format_item = function(a)
      return a.desc
    end,
  }, function(a)
    if a then
      a.run(d)
    end
  end)
end

--- Buffer-local keys of a document.
---@param d gitvim.Doc
function M.attach(d)
  local keys = config.options.keys
  local buf = d.buf
  local function map(lhs, name, desc)
    if lhs then
      vim.keymap.set('n', lhs, function()
        local cur = doc.get(buf)
        if cur then
          M.run(cur, name)
        end
      end, { buffer = buf, desc = desc })
    end
  end
  map(keys.comment, 'comment', 'GitHub: new comment')
  map(keys.reply, 'reply', 'GitHub: reply')
  map(keys.delete, 'delete', 'GitHub: delete comment')
  map(keys.resolve, 'resolve', 'GitHub: resolve/unresolve thread')
  map(keys.review, 'review', 'GitHub: review PR')
  map(keys.submit, 'submit', 'GitHub: submit review')
  map('gx', 'browse', 'GitHub: open in browser')
  if keys.actions then
    vim.keymap.set('n', keys.actions, function()
      local cur = doc.get(buf)
      if cur then
        M.menu(cur)
      end
    end, { buffer = buf, desc = 'GitHub: actions' })
  end
end

return M
