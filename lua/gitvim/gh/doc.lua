local util = require 'gitvim.util'

--- An editable markdown buffer for a GitHub issue, pull request or
--- discussion. The buffer is split into sections, each starting at a header
--- line tracked by an extmark. :w compares every editable section with its
--- original text and hands the changes to the owner.
local M = {}

M.ns = vim.api.nvim_create_namespace 'gitvim.doc'
M.hl_ns = vim.api.nvim_create_namespace 'gitvim.doc.hl'

---@class gitvim.Section
---@field key string
---@field kind 'title'|'info'|'body'|'comment'|'new'|'reply'|'thread'
---@field header string header line, without the leading #s
---@field level? integer heading level; 2 by default
---@field text string original text
---@field editable boolean
---@field id? string GraphQL node id of the thing the section edits
---@field parent? string what a reply answers (comment or thread id)
---@field author? string
---@field can_delete? boolean
---@field data? table anything the owner wants back

---@class gitvim.Edit
---@field section gitvim.Section
---@field text string

---@class gitvim.Doc
---@field buf integer
---@field kind 'issue'|'pr'|'discussion'
---@field root string
---@field owner string
---@field name string
---@field number? integer nil while creating
---@field url? string
---@field id? string node id
---@field sections gitvim.Section[]
---@field marks table<string, integer> section key -> extmark id
---@field data table raw data from the owner
---@field save fun(d: gitvim.Doc, edits: gitvim.Edit[], done: fun(err: string?))
---@field reload fun(d: gitvim.Doc)
---@field create? boolean a new issue or PR: :w always saves
---@field actions? fun(d: gitvim.Doc): gitvim.Action[] extra actions for the menu and keys

---@type table<integer, gitvim.Doc>
M.docs = {}

---@param s gitvim.Section
---@return string
local function header_line(s)
  if s.kind == 'title' then
    return '# ' .. s.text
  end
  return string.rep('#', s.level or 2) .. ' ' .. s.header
end

---@param s gitvim.Section
---@return string[]
local function body_lines(s)
  if s.kind == 'title' then
    return {}
  end
  if s.text == '' then
    return { '' }
  end
  return vim.split(s.text, '\n', { plain = true })
end

--- Replaces the buffer content with the sections.
---@param d gitvim.Doc
function M.render(d)
  local buf = d.buf
  local lines, rows = {}, {}
  for i, s in ipairs(d.sections) do
    if i > 1 then
      lines[#lines + 1] = ''
    end
    rows[s.key] = #lines
    lines[#lines + 1] = header_line(s)
    for _, l in ipairs(body_lines(s)) do
      lines[#lines + 1] = (l:gsub('\r$', ''))
    end
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, M.hl_ns, 0, -1)
  d.marks = {}
  for _, s in ipairs(d.sections) do
    local row = rows[s.key]
    d.marks[s.key] = vim.api.nvim_buf_set_extmark(buf, M.ns, row, 0, {})
    local hl
    if s.kind == 'info' then
      hl = 'Comment'
    elseif s.kind == 'new' or s.kind == 'reply' then
      hl = 'DiagnosticOk'
    elseif not s.editable and s.kind ~= 'title' then
      hl = 'Comment'
    end
    if hl then
      vim.api.nvim_buf_set_extmark(buf, M.hl_ns, row, 0, { end_row = row, end_col = #lines[row + 1], hl_group = hl, priority = 200 })
    end
    if s.editable and s.kind ~= 'new' and s.kind ~= 'reply' and s.kind ~= 'title' then
      vim.api.nvim_buf_set_extmark(buf, M.hl_ns, row, 0, { virt_text = { { ' ✎', 'DiagnosticHint' } }, virt_text_pos = 'eol' })
    end
  end
  vim.bo[buf].modified = false
end

---@param d gitvim.Doc
---@return {s: gitvim.Section, row: integer}[]?, string?
local function positions(d)
  local list = {}
  for _, s in ipairs(d.sections) do
    local m = d.marks[s.key]
    local pos = s.kind == 'title' and { 0 } or m and vim.api.nvim_buf_get_extmark_by_id(d.buf, M.ns, m, {})
    if not pos or not pos[1] then
      return nil, 'section ' .. s.key .. ' lost'
    end
    list[#list + 1] = { s = s, row = pos[1] }
  end
  table.sort(list, function(a, b)
    return a.row < b.row
  end)
  for i, p in ipairs(list) do
    local line = vim.api.nvim_buf_get_lines(d.buf, p.row, p.row + 1, false)[1] or ''
    if not line:match '^#' or (list[i + 1] and list[i + 1].row == p.row) then
      return nil, 'a section header was removed or edited'
    end
  end
  return list
end

---@param lines string[]
---@return string
local function trimmed(lines)
  local a, b = 1, #lines
  while a <= b and lines[a]:match '^%s*$' do
    a = a + 1
  end
  while b >= a and lines[b]:match '^%s*$' do
    b = b - 1
  end
  return table.concat(vim.list_slice(lines, a, b), '\n')
end

--- Current text of every section.
---@param d gitvim.Doc
---@return table<string, string>?, string?
function M.texts(d)
  local list, err = positions(d)
  if not list then
    return nil, err
  end
  local n = vim.api.nvim_buf_line_count(d.buf)
  local res = {}
  for i, p in ipairs(list) do
    if p.s.kind == 'title' then
      local line = vim.api.nvim_buf_get_lines(d.buf, p.row, p.row + 1, false)[1]
      res[p.s.key] = util.trim((line:gsub('^#%s*', '')))
    else
      local stop = list[i + 1] and list[i + 1].row or n
      res[p.s.key] = trimmed(vim.api.nvim_buf_get_lines(d.buf, p.row + 1, stop, false))
    end
  end
  return res
end

--- Edits made to editable sections, and keys of read-only sections changed.
---@param d gitvim.Doc
---@return gitvim.Edit[]?, string[]|string
function M.edits(d)
  local texts, err = M.texts(d)
  if not texts then
    return nil, err or 'unknown error'
  end
  local edits, ignored = {}, {}
  for _, s in ipairs(d.sections) do
    local t = texts[s.key]
    if s.kind == 'new' or s.kind == 'reply' then
      if t ~= '' then
        edits[#edits + 1] = { section = s, text = t }
      end
    elseif t ~= util.trim(s.text) then
      if s.editable then
        edits[#edits + 1] = { section = s, text = t }
      else
        ignored[#ignored + 1] = s.header ~= '' and s.header or s.key
      end
    end
  end
  return edits, ignored
end

---@param d gitvim.Doc
function M.write(d)
  local edits, ignored = M.edits(d)
  if not edits then
    return util.err('Cannot save: ' .. tostring(ignored) .. '. Reload with :e!')
  end
  if type(ignored) == 'table' and #ignored > 0 then
    util.warn('Not editable, changes ignored: ' .. table.concat(ignored, ', '))
  end
  if #edits == 0 and not d.create then
    vim.bo[d.buf].modified = false
    return util.notify 'Nothing to save'
  end
  d.save(d, edits, function(e)
    if e then
      return util.err('GitHub: ' .. e)
    end
    util.notify(d.create and 'Created' or ('Saved %d change(s)'):format(#edits))
    d.reload(d)
  end)
end

--- The section the cursor is in.
---@param d gitvim.Doc
---@return gitvim.Section?
function M.at_cursor(d)
  local list = positions(d)
  if not list then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local cur
  for _, p in ipairs(list) do
    if p.row <= row then
      cur = p.s
    end
  end
  return cur
end

--- Inserts a reply section after a section (and its existing replies).
---@param d gitvim.Doc
---@param after gitvim.Section
---@param reply gitvim.Section
function M.insert_after(d, after, reply)
  local list = positions(d)
  if not list then
    return
  end
  local idx
  for i, p in ipairs(list) do
    if p.s == after then
      idx = i
    end
  end
  if not idx then
    return
  end
  while list[idx + 1] and list[idx + 1].s.parent == (after.parent or after.id) and list[idx + 1].s.kind ~= 'new' do
    idx = idx + 1
  end
  local stop = list[idx + 1] and list[idx + 1].row or vim.api.nvim_buf_line_count(d.buf)
  local new = { '', header_line(reply), '' }
  vim.api.nvim_buf_set_lines(d.buf, stop, stop, false, new)
  table.insert(d.sections, reply)
  d.marks[reply.key] = vim.api.nvim_buf_set_extmark(d.buf, M.ns, stop + 1, 0, {})
  vim.api.nvim_buf_set_extmark(d.buf, M.hl_ns, stop + 1, 0, { end_row = stop + 1, end_col = #new[2], hl_group = 'DiagnosticOk', priority = 200 })
  vim.api.nvim_win_set_cursor(0, { stop + 3, 0 })
  vim.cmd.startinsert()
end

--- Moves the cursor into the new-comment section.
---@param d gitvim.Doc
function M.goto_new(d)
  local list = positions(d)
  for _, p in ipairs(list or {}) do
    if p.s.kind == 'new' then
      local n = vim.api.nvim_buf_line_count(d.buf)
      if p.row + 1 >= n then
        vim.api.nvim_buf_set_lines(d.buf, n, n, false, { '' })
      end
      vim.api.nvim_win_set_cursor(0, { p.row + 2, 0 })
      vim.cmd.startinsert()
      return
    end
  end
end

---@param name string
---@return integer
function M.buffer(name)
  local buf = vim.fn.bufnr(name)
  if buf < 1 then
    buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, name)
  end
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].filetype = 'markdown'
  return buf
end

--- Registers a document and wires :w.
---@param d gitvim.Doc
function M.attach(d)
  M.docs[d.buf] = d
  local group = vim.api.nvim_create_augroup('gitvim.doc.' .. d.buf, { clear = true })
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    group = group,
    buffer = d.buf,
    callback = function()
      local cur = M.docs[d.buf]
      if cur then
        M.write(cur)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = group,
    buffer = d.buf,
    callback = function()
      local cur = M.docs[d.buf]
      if cur then
        cur.reload(cur)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = d.buf,
    callback = function()
      M.docs[d.buf] = nil
    end,
  })
end

---@param buf? integer
---@return gitvim.Doc?
function M.get(buf)
  return M.docs[buf or vim.api.nvim_get_current_buf()]
end

--- A floating editor for a short text; cb gets the trimmed text on save.
---@return integer buf, integer win
---@param title string
---@param text string
---@param cb fun(text: string)
---@param opts? {ft?: string, empty?: boolean} empty: also save an empty text
function M.editor(title, text, cb, opts)
  local origin = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = (opts and opts.ft) or 'markdown'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
  local width = math.min(90, math.floor(vim.o.columns * 0.7))
  local height = math.min(20, math.max(6, #vim.split(text, '\n') + 2))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    border = 'rounded',
    title = ' ' .. title .. '  (<C-s> save, q cancel) ',
    title_pos = 'center',
  })
  vim.wo[win].wrap = true
  local done = false
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
  end
  local function save()
    if done then
      return
    end
    done = true
    local t = util.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    vim.cmd.stopinsert()
    close()
    if t ~= '' or (opts and opts.empty) then
      cb(t)
    end
  end
  vim.api.nvim_buf_set_name(buf, 'gitvim://editor/' .. buf)
  vim.bo[buf].buftype = 'acwrite'
  vim.api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = save })
  vim.keymap.set({ 'n', 'i' }, '<C-s>', save, { buffer = buf })
  vim.keymap.set('n', 'q', close, { buffer = buf })
  vim.keymap.set('n', '<Esc>', close, { buffer = buf })
  if text == '' then
    vim.cmd.startinsert()
  else
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  end
  return buf, win
end

return M
