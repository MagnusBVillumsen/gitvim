local api = require 'gitvim.gh.api'
local compare = require 'gitvim.compare'
local config = require 'gitvim.config'
local diff = require 'gitvim.diff'
local doc = require 'gitvim.gh.doc'
local git = require 'gitvim.git'
local inline = require 'gitvim.view.inline'
local review = require 'gitvim.view.review'
local util = require 'gitvim.util'

--- Reviewing a pull request: its diff in a review tab, existing threads
--- drawn at their lines, pending comments kept on disk until submitted.
local M = {}

M.ns = vim.api.nvim_create_namespace 'gitvim.threads'

---@class gitvim.Pending
---@field path string
---@field line integer
---@field start_line? integer
---@field side 'LEFT'|'RIGHT'
---@field body string

---@class gitvim.ThreadComment
---@field id string
---@field author string
---@field body string
---@field at string
---@field mine boolean the viewer can edit it

---@class gitvim.Thread
---@field id string
---@field path string
---@field line? integer nil when outdated
---@field start_line? integer
---@field side 'LEFT'|'RIGHT'
---@field resolved boolean
---@field outdated boolean
---@field can_resolve boolean
---@field can_unresolve boolean
---@field comments gitvim.ThreadComment[]

---@class gitvim.PrSession
---@field key string
---@field root string
---@field pr gitvim.PrRef
---@field title string
---@field threads gitvim.Thread[]
---@field pending gitvim.Pending[]
---@field commit string commit the pending comments were made against
---@field viewed table<string, boolean>
---@field review? gitvim.Review

---@type table<string, gitvim.PrSession>
M.sessions = {}

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id number title headRefOid headRefName baseRefName
      files(first: 100) { nodes { path viewerViewedState } }
      reviewThreads(first: 100) {
        nodes {
          id isResolved isOutdated path line startLine diffSide viewerCanResolve viewerCanUnresolve
          comments(first: 50) { nodes { id body createdAt viewerCanUpdate author { login } } }
        }
      }
    }
  }
}]]

local MUT = {
  viewed = 'mutation($id: ID!, $path: String!) { markFileAsViewed(input: {pullRequestId: $id, path: $path}) { clientMutationId } }',
  unviewed = 'mutation($id: ID!, $path: String!) { unmarkFileAsViewed(input: {pullRequestId: $id, path: $path}) { clientMutationId } }',
  edit = 'mutation($id: ID!, $body: String!) { updatePullRequestReviewComment(input: {pullRequestReviewCommentId: $id, body: $body}) { clientMutationId } }',
  delete = 'mutation($id: ID!) { deletePullRequestReviewComment(input: {id: $id}) { clientMutationId } }',
  reply = 'mutation($id: ID!, $body: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) { clientMutationId } }',
  resolve = 'mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { clientMutationId } }',
  unresolve = 'mutation($id: ID!) { unresolveReviewThread(input: {threadId: $id}) { clientMutationId } }',
}

---@param owner string
---@param name string
---@param n integer
---@return string
local function key_of(owner, name, n)
  return ('%s/%s#%d'):format(owner, name, n)
end

---@param s gitvim.PrSession
---@return string
local function pending_file(s)
  return ('%s/reviews/%s-%s-%d.json'):format(config.state_dir(), s.pr.owner, s.pr.name, s.pr.number)
end

---@param s gitvim.PrSession
local function save_pending(s)
  local f = pending_file(s)
  if #s.pending == 0 then
    os.remove(f)
    return
  end
  vim.fn.mkdir(vim.fs.dirname(f), 'p')
  util.write(f, vim.json.encode { commit = s.commit, comments = s.pending })
end

---@param s gitvim.PrSession
local function load_pending(s)
  local data = util.json(util.read(pending_file(s)) or '')
  if type(data) == 'table' and type(data.comments) == 'table' then
    s.pending = data.comments
    s.commit = data.commit or s.pr.head
  end
end

---@param raw table
---@return gitvim.Thread
local function thread(raw)
  local comments = {}
  for _, c in ipairs(raw.comments.nodes) do
    comments[#comments + 1] = {
      id = c.id,
      author = c.author and c.author.login or 'ghost',
      body = c.body or '',
      at = c.createdAt,
      mine = c.viewerCanUpdate,
    }
  end
  return {
    id = raw.id,
    path = raw.path,
    line = raw.line ~= vim.NIL and raw.line or nil,
    start_line = raw.startLine ~= vim.NIL and raw.startLine or nil,
    side = raw.diffSide == 'LEFT' and 'LEFT' or 'RIGHT',
    resolved = raw.isResolved,
    outdated = raw.isOutdated,
    can_resolve = raw.viewerCanResolve,
    can_unresolve = raw.viewerCanUnresolve,
    comments = comments,
  }
end

---@param s gitvim.PrSession
---@return table<string, string>
local function marks(s)
  local res = {}
  for p, v in pairs(s.viewed) do
    if v then
      res[p] = '✓'
    end
  end
  return res
end

---@param s gitvim.PrSession
local function redraw(s)
  inline.redraw_all()
  if s.review then
    s.review.marks = marks(s)
    review.render_panel(s.review)
  end
end

--- Re-fetches threads and viewed files.
---@param s gitvim.PrSession
---@param done? fun(err: string?)
function M.refresh(s, done)
  api.graphql(s.root, QUERY, { owner = s.pr.owner, name = s.pr.name, number = s.pr.number }, function(err, data)
    if err then
      util.err(err)
      return done and done(err)
    end
    local pr = data.repository.pullRequest
    s.threads = vim.tbl_map(thread, pr.reviewThreads.nodes)
    s.viewed = {}
    for _, f in ipairs(pr.files.nodes) do
      s.viewed[f.path] = f.viewerViewedState == 'VIEWED'
    end
    redraw(s)
    for _, d in pairs(doc.docs) do
      if d.kind == 'pr' and d.owner == s.pr.owner and d.name == s.pr.name and d.number == s.pr.number and not vim.bo[d.buf].modified then
        d.reload(d)
      end
    end
    if done then
      done(nil)
    end
  end)
end

---@param s gitvim.PrSession
---@param a gitvim.Attached
---@return {line: integer, text: string[], hl: string, sign: string}[]
local function items(s, a)
  local res = {}
  local side = a.side == 'old' and 'LEFT' or 'RIGHT'
  local function place(line, item_side)
    if item_side == side then
      return line
    end
    if side == 'RIGHT' and a.diff then
      return (diff.map_line(a.hunks, line))
    end
  end
  for _, th in ipairs(s.threads) do
    local line = th.path == a.path and th.line and place(th.line, th.side)
    if line then
      local first = th.comments[1]
      local where = th.side ~= side and ' (on a removed line)' or ''
      local text = {}
      if th.resolved then
        text[1] = ('💬 @%s · resolved · %d comment(s)%s'):format(first and first.author or '?', #th.comments, where)
      else
        for i, c in ipairs(th.comments) do
          text[#text + 1] = (i == 1 and '💬 ' or '  ↳ ') .. '@' .. c.author .. ' · ' .. util.date(c.at) .. (i == 1 and where or '')
          for _, l in ipairs(vim.split(c.body, '\n', { plain = true })) do
            text[#text + 1] = '    ' .. l:gsub('\r$', '')
          end
        end
      end
      res[#res + 1] = { line = line, text = text, hl = th.resolved and 'GitvimThreadResolved' or 'GitvimThread', sign = '󰍩' }
    end
  end
  for _, p in ipairs(s.pending) do
    local line = p.path == a.path and place(p.line, p.side)
    if line then
      local range = p.start_line and (' L%d-%d'):format(p.start_line, p.line) or ''
      local text = { '✎ pending' .. range }
      for _, l in ipairs(vim.split(p.body, '\n', { plain = true })) do
        text[#text + 1] = '    ' .. l
      end
      res[#res + 1] = { line = line, text = text, hl = 'GitvimPending', sign = '✎' }
    end
  end
  return res
end

---@param buf integer
local function clear(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  end
end

---@param a gitvim.Attached
---@return gitvim.PrSession?
local function session_of(a)
  local pr = a.cmp.pr
  return pr and M.sessions[key_of(pr.owner, pr.name, pr.number)]
end

---@param buf integer
---@param a gitvim.Attached
local function draw(buf, a)
  clear(buf)
  local s = session_of(a)
  if not s then
    return
  end
  local n = vim.api.nvim_buf_line_count(buf)
  local width = math.max(vim.o.columns - 10, 40)
  for _, it in ipairs(items(s, a)) do
    local row = math.min(math.max(it.line, 1), n) - 1
    local lines = {}
    for _, t in ipairs(it.text) do
      lines[#lines + 1] = { { t .. string.rep(' ', math.max(width - vim.fn.strdisplaywidth(t), 0)), it.hl } }
    end
    vim.api.nvim_buf_set_extmark(buf, M.ns, row, 0, { virt_lines = lines, sign_text = it.sign, sign_hl_group = 'GitvimCommentSign' })
  end
end

--- What is at the cursor in a PR review buffer.
---@class gitvim.Here
---@field s gitvim.PrSession
---@field a gitvim.Attached
---@field buf integer
---@field side 'LEFT'|'RIGHT'
---@field l1 integer
---@field l2 integer

---@param range? {[1]: integer, [2]: integer}
---@return gitvim.Here?
local function here(range)
  local buf = vim.api.nvim_get_current_buf()
  local a = inline.bufs[buf]
  local s = a and session_of(a)
  if not a or not s then
    util.warn 'Not in a pull request review (start one with :Gitvim review)'
    return nil
  end
  local l = vim.api.nvim_win_get_cursor(0)[1]
  local l1, l2 = l, l
  if range then
    l1, l2 = math.min(range[1], range[2]), math.max(range[1], range[2])
  end
  return { s = s, a = a, buf = buf, side = a.side == 'old' and 'LEFT' or 'RIGHT', l1 = l1, l2 = l2 }
end

---@param h gitvim.Here
---@return gitvim.Thread?
local function thread_at(h)
  for _, it in ipairs(h.s.threads) do
    if it.path == h.a.path and it.line and it.side == h.side and it.line >= h.l1 and (it.start_line or it.line) <= h.l2 then
      return it
    end
  end
  if h.side == 'RIGHT' and h.a.diff then
    for _, it in ipairs(h.s.threads) do
      if it.path == h.a.path and it.line and it.side == 'LEFT' and diff.map_line(h.a.hunks, it.line) == h.l1 then
        return it
      end
    end
  end
end

---@param h gitvim.Here
---@return integer?
local function pending_at(h)
  for i, p in ipairs(h.s.pending) do
    if p.path == h.a.path and p.side == h.side and p.line >= h.l1 and (p.start_line or p.line) <= h.l2 then
      return i
    end
  end
end

--- GitHub only accepts comments on lines of the diff, including 3 lines of
--- context around each hunk.
---@param h gitvim.Here
---@return boolean
local function in_diff(h)
  local old = compare.old(h.a.cmp, h.a.path)
  if old == false then
    return false
  end
  local new
  if h.a.cmp.b then
    new = util.lines(git.blob(h.a.cmp.root, h.a.cmp.b, h.a.path) or '')
  else
    new = util.lines(util.read(h.a.cmp.root .. '/' .. h.a.path) or '')
  end
  for _, hk in ipairs(diff.hunks(old, new)) do
    local s, c = hk.new_start, hk.new_count
    if h.side == 'LEFT' then
      s, c = hk.old_start, hk.old_count
    end
    if c == 0 then
      s = s + 1
    end
    if h.l1 >= s - 3 and h.l2 <= s + math.max(c, 1) - 1 + 3 then
      return true
    end
  end
  return false
end

---@param h gitvim.Here
---@return boolean ok
local function check_lines(h)
  if not in_diff(h) then
    util.warn 'GitHub only takes comments on changed lines and the 3 lines around them'
    return false
  end
  if not h.a.cmp.b and h.side == 'RIGHT' then
    local head = git.blob(h.a.cmp.root, h.s.pr.head, h.a.path) or ''
    local cur = table.concat(vim.api.nvim_buf_get_lines(h.buf, 0, -1, false), '\n') .. '\n'
    if head ~= cur then
      util.warn 'The file differs from the PR head; the comment may land on another line'
    end
  end
  return true
end

---@param h gitvim.Here
---@param body string
local function add_pending(h, body)
  local s = h.s
  if #s.pending == 0 then
    s.commit = s.pr.head
  end
  s.pending[#s.pending + 1] = {
    path = h.a.path,
    line = h.l2,
    start_line = h.l1 < h.l2 and h.l1 or nil,
    side = h.side,
    body = body,
  }
  save_pending(s)
  redraw(s)
  util.notify(('Pending comment added (%d). Submit with %s'):format(#s.pending, config.options.keys.submit or ':Gitvim submit'))
end

--- Adds a pending comment on the cursor line or range.
---@param range? {[1]: integer, [2]: integer}
function M.comment(range)
  local h = here(range)
  if not h or not check_lines(h) then
    return
  end
  local where = h.a.path .. ':' .. (h.l1 < h.l2 and (h.l1 .. '-' .. h.l2) or h.l1)
  doc.editor('Comment ' .. where, '', function(text)
    add_pending(h, text)
  end)
end

--- Adds a pending suggestion replacing the cursor line or range.
---@param range? {[1]: integer, [2]: integer}
function M.suggest(range)
  local h = here(range)
  if not h or not check_lines(h) then
    return
  end
  if h.side ~= 'RIGHT' then
    return util.warn 'Suggestions go on the new side'
  end
  local lines = vim.api.nvim_buf_get_lines(h.buf, h.l1 - 1, h.l2, false)
  local text = '```suggestion\n' .. table.concat(lines, '\n') .. '\n```'
  local _, win = doc.editor('Suggest ' .. h.a.path .. ':' .. h.l1, text, function(t)
    add_pending(h, t)
  end)
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
end

--- Replies to the thread at the cursor line.
function M.reply()
  local h = here()
  local th = h and thread_at(h)
  if not h or not th then
    return util.warn 'No thread on this line'
  end
  doc.editor('Reply to @' .. (th.comments[1] and th.comments[1].author or '?'), '', function(text)
    api.graphql(h.s.root, MUT.reply, { id = th.id, body = text }, function(err)
      if err then
        return util.err(err)
      end
      M.refresh(h.s)
    end)
  end)
end

--- Resolves or unresolves the thread at the cursor line.
function M.resolve()
  local h = here()
  local th = h and thread_at(h)
  if not h or not th then
    return util.warn 'No thread on this line'
  end
  if not (th.resolved and th.can_unresolve or not th.resolved and th.can_resolve) then
    return util.warn 'You cannot change this thread'
  end
  api.graphql(h.s.root, th.resolved and MUT.unresolve or MUT.resolve, { id = th.id }, function(err)
    if err then
      return util.err(err)
    end
    M.refresh(h.s)
  end)
end

---@param th gitvim.Thread
---@return gitvim.ThreadComment?
local function last_mine(th)
  for i = #th.comments, 1, -1 do
    if th.comments[i].mine then
      return th.comments[i]
    end
  end
end

--- Edits the pending comment, or your last comment in the thread, at the cursor line.
function M.edit()
  local h = here()
  if not h then
    return
  end
  local i = pending_at(h)
  if i then
    local p = h.s.pending[i]
    return doc.editor('Edit pending comment', p.body, function(text)
      p.body = text
      save_pending(h.s)
      redraw(h.s)
    end)
  end
  local th = thread_at(h)
  local c = th and last_mine(th)
  if not c then
    return util.warn 'Nothing of yours to edit on this line'
  end
  doc.editor('Edit comment', c.body, function(text)
    api.graphql(h.s.root, MUT.edit, { id = c.id, body = text }, function(err)
      if err then
        return util.err(err)
      end
      M.refresh(h.s)
    end)
  end)
end

--- Deletes the pending comment, or your last comment in the thread, at the cursor line.
function M.delete()
  local h = here()
  if not h then
    return
  end
  local i = pending_at(h)
  if i then
    if vim.fn.confirm('Delete the pending comment?', '&Yes\n&No', 2) == 1 then
      table.remove(h.s.pending, i)
      save_pending(h.s)
      redraw(h.s)
    end
    return
  end
  local th = thread_at(h)
  local c = th and last_mine(th)
  if not c then
    return util.warn 'Nothing of yours to delete on this line'
  end
  if vim.fn.confirm('Delete your comment on GitHub?', '&Yes\n&No', 2) ~= 1 then
    return
  end
  api.graphql(h.s.root, MUT.delete, { id = c.id }, function(err)
    if err then
      return util.err(err)
    end
    M.refresh(h.s)
  end)
end

---@param s gitvim.PrSession
---@param path string
function M.toggle_viewed(s, path)
  local on = not s.viewed[path]
  api.graphql(s.root, on and MUT.viewed or MUT.unviewed, { id = s.pr.id, path = path }, function(err)
    if err then
      return util.err(err)
    end
    s.viewed[path] = on
    redraw(s)
  end)
end

---@param s gitvim.PrSession
---@param path string
---@param line integer
---@param side 'LEFT'|'RIGHT'
local function jump(s, path, line, side)
  local r = s.review
  if not r or not vim.api.nvim_tabpage_is_valid(r.tab) then
    return util.warn 'The review tab is closed'
  end
  vim.api.nvim_set_current_tabpage(r.tab)
  local idx
  for i, c in ipairs(r.changes) do
    if c.path == path then
      idx = i
    end
  end
  if not idx then
    return util.warn(path .. ' is not changed in this comparison')
  end
  if side == 'LEFT' and r.mode ~= 'split' then
    review.show(r, idx)
    local a = inline.bufs[vim.api.nvim_get_current_buf()]
    line = a and (diff.map_line(a.hunks, line)) or line
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
    return
  end
  review.show(r, idx, { line = line })
  if side == 'LEFT' and r.old_win then
    vim.api.nvim_set_current_win(r.old_win)
    pcall(vim.api.nvim_win_set_cursor, r.old_win, { line, 0 })
  end
end

--- Picks a thread or pending comment and jumps to it.
---@param s gitvim.PrSession
---@param what 'threads'|'pending'
function M.list(s, what)
  local list = {}
  if what == 'threads' then
    for _, th in ipairs(s.threads) do
      local c = th.comments[1]
      local flags = (th.resolved and ' [resolved]' or '') .. (th.outdated and ' [outdated]' or '')
      list[#list + 1] = {
        path = th.path,
        line = th.line,
        side = th.side,
        text = ('%s:%s @%s%s: %s'):format(th.path, th.line or '?', c and c.author or '?', flags, c and c.body:gsub('%s+', ' ') or ''),
      }
    end
  else
    for _, p in ipairs(s.pending) do
      list[#list + 1] = { path = p.path, line = p.line, side = p.side, text = ('%s:%d %s'):format(p.path, p.line, p.body:gsub('%s+', ' ')) }
    end
  end
  if #list == 0 then
    return util.notify('No ' .. what)
  end
  vim.ui.select(list, {
    prompt = ('PR #%d %s'):format(s.pr.number, what),
    format_item = function(x)
      return x.text
    end,
  }, function(x)
    if not x then
      return
    end
    if not x.line then
      return util.warn 'The thread is outdated; open the PR (gx) to see it'
    end
    jump(s, x.path, x.line, x.side)
  end)
end

local EVENTS = {
  { event = 'COMMENT', desc = 'Comment' },
  { event = 'APPROVE', desc = 'Approve' },
  { event = 'REQUEST_CHANGES', desc = 'Request changes' },
}

--- Submits the review with the pending comments.
---@param s? gitvim.PrSession
function M.submit(s)
  s = s or M.current()
  if not s then
    return util.warn 'No pull request review here'
  end
  vim.ui.select(EVENTS, {
    prompt = ('Submit review of #%d with %d comment(s)'):format(s.pr.number, #s.pending),
    format_item = function(e)
      return e.desc
    end,
  }, function(e)
    if not e then
      return
    end
    doc.editor(e.desc .. ' — review summary (optional)', '', function(body)
      if body == '' and e.event ~= 'APPROVE' and #s.pending == 0 then
        return util.warn 'Write a summary or add comments first'
      end
      local comments = {}
      for _, p in ipairs(s.pending) do
        local c = { path = p.path, body = p.body, line = p.line, side = p.side }
        if p.start_line then
          c.start_line, c.start_side = p.start_line, p.side
        end
        comments[#comments + 1] = c
      end
      local payload = { event = e.event, body = body, commit_id = s.commit or s.pr.head, comments = comments }
      local path = ('repos/%s/%s/pulls/%d/reviews'):format(s.pr.owner, s.pr.name, s.pr.number)
      api.rest(s.root, 'POST', path, payload, function(err)
        if err then
          return util.err('Submitting the review failed: ' .. err .. ' (pending comments are kept)')
        end
        s.pending = {}
        save_pending(s)
        util.notify(('Review submitted: %s'):format(e.desc))
        M.refresh(s)
      end)
    end, { empty = true })
  end)
end

--- The session of the current tab or buffer.
---@return gitvim.PrSession?
function M.current()
  local r = review.get()
  if r and r.cmp.pr then
    return M.sessions[key_of(r.cmp.pr.owner, r.cmp.pr.name, r.cmp.pr.number)]
  end
  local a = inline.bufs[vim.api.nvim_get_current_buf()]
  if a then
    return session_of(a)
  end
  local d = doc.get()
  if d and d.kind == 'pr' and d.number then
    return M.sessions[key_of(d.owner, d.name, d.number)]
  end
end

---@param s gitvim.PrSession
---@return gitvim.PanelKey[]
local function panel_keys(s)
  return {
    {
      'v',
      function(_, c)
        if c then
          M.toggle_viewed(s, c.path)
        end
      end,
      'toggle viewed',
    },
    {
      'S',
      function()
        M.submit(s)
      end,
      'submit review',
    },
    {
      'T',
      function()
        M.list(s, 'threads')
      end,
      'jump to a thread',
    },
    {
      'P',
      function()
        M.list(s, 'pending')
      end,
      'jump to a pending comment',
    },
    {
      'gr',
      function()
        M.refresh(s)
      end,
      'reload threads',
    },
  }
end

local function setup_overlay()
  if not inline.overlays.gh then
    inline.overlay('gh', { draw = draw, clear = clear })
  end
end

---@param root string
---@param refs string[]
---@param done fun(err: string?)
local function fetch(root, refs, done)
  local cmd = { 'git', 'fetch', '--quiet', config.options.gh.remote }
  vim.list_extend(cmd, refs)
  util.spawn(cmd, { cwd = root }, function(r)
    done(r.code ~= 0 and util.trim(r.stderr) or nil)
  end)
end

---@param root string
---@param sha string
---@return boolean
local function has(root, sha)
  return git.ok(root, { 'cat-file', '-e', sha .. '^{commit}' }) ~= nil
end

--- Opens the review tab of pull request n.
---@param root string
---@param repo gitvim.Repo
---@param n integer
function M.start(root, repo, n)
  local key = key_of(repo.owner, repo.name, n)
  local existing = M.sessions[key]
  if existing and existing.review and review.get(existing.review.tab) == existing.review then
    vim.api.nvim_set_current_tabpage(existing.review.tab)
    return M.refresh(existing)
  end
  util.notify(('Loading PR #%d…'):format(n))
  api.graphql(root, QUERY, { owner = repo.owner, name = repo.name, number = n }, function(err, data)
    if err then
      return util.err(err)
    end
    local pr = data.repository.pullRequest
    local remote = config.options.gh.remote
    local base = remote .. '/' .. pr.baseRefName
    local function open()
      local mb = git.merge_base(root, pr.headRefOid, base) or base
      local live = git.sha(root, 'HEAD') == pr.headRefOid
      local cmp, cerr = compare.new(root, mb, not live and pr.headRefOid or nil, ('PR #%d %s'):format(n, pr.title))
      if not cmp then
        return util.err(cerr or 'Cannot compare')
      end
      cmp.pr = { number = n, owner = repo.owner, name = repo.name, id = pr.id, head = pr.headRefOid, base = pr.baseRefName }
      ---@type gitvim.PrSession
      local s = {
        key = key,
        root = root,
        pr = cmp.pr,
        title = pr.title,
        threads = vim.tbl_map(thread, pr.reviewThreads.nodes),
        pending = {},
        commit = pr.headRefOid,
        viewed = {},
      }
      for _, f in ipairs(pr.files.nodes) do
        s.viewed[f.path] = f.viewerViewedState == 'VIEWED'
      end
      load_pending(s)
      if s.commit ~= pr.headRefOid and #s.pending > 0 then
        util.warn(('%d pending comment(s) were made on an older commit of the PR'):format(#s.pending))
      end
      M.sessions[key] = s
      setup_overlay()
      s.review = review.open(cmp, {
        marks = marks(s),
        keys = panel_keys(s),
        on_close = function()
          s.review = nil
        end,
      })
      if live then
        util.notify 'Reviewing the checked-out PR: files are live and editable'
      end
    end
    if has(root, pr.headRefOid) and git.sha(root, base) then
      return open()
    end
    fetch(root, { ('+refs/pull/%d/head'):format(n), pr.baseRefName }, function(ferr)
      if ferr or not has(root, pr.headRefOid) then
        return util.err('Fetching the PR failed: ' .. (ferr or 'head commit missing'))
      end
      open()
    end)
  end)
end

--- Picks an open PR to review, or reviews n.
---@param n? integer
function M.pick(n)
  local root, repo = api.here()
  if not root or not repo then
    return
  end
  if n then
    return M.start(root, repo, n)
  end
  api.json(root, { 'pr', 'list', '--limit', tostring(config.options.gh.limit), '--json', 'number,title,author,isDraft,headRefName' }, function(err, list)
    if err then
      return util.err(err)
    end
    vim.ui.select(list, {
      prompt = 'Review pull request',
      format_item = function(p)
        return ('#%d %s%s  @%s  %s'):format(p.number, p.isDraft and '[draft] ' or '', p.title, p.author and p.author.login or '?', p.headRefName)
      end,
    }, function(p)
      if p then
        M.start(root, repo, p.number)
      end
    end)
  end)
end

return M
