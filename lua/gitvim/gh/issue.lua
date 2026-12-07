local api = require 'gitvim.gh.api'
local config = require 'gitvim.config'
local doc = require 'gitvim.gh.doc'
local util = require 'gitvim.util'

--- Issues and pull requests as editable documents.
local M = {}

local COMMENT = [[
  id body createdAt viewerCanUpdate viewerCanDelete author { login }
]]

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    issueOrPullRequest(number: $number) {
      __typename
      ... on Issue {
        id number title body url state stateReason createdAt viewerCanUpdate
        author { login }
        labels(first: 30) { nodes { name } }
        assignees(first: 20) { nodes { login } }
        milestone { title }
        comments(first: 100) { nodes { ]] .. COMMENT .. [[ } }
      }
      ... on PullRequest {
        id number title body url state createdAt viewerCanUpdate isDraft
        headRefName baseRefName headRefOid mergeable reviewDecision
        additions deletions changedFiles
        author { login }
        labels(first: 30) { nodes { name } }
        assignees(first: 20) { nodes { login } }
        milestone { title }
        reviewRequests(first: 20) { nodes { requestedReviewer { ... on User { login } ... on Team { name } } } }
        comments(first: 100) { nodes { ]] .. COMMENT .. [[ } }
        reviews(first: 50) { nodes { id state body submittedAt author { login } } }
        reviewThreads(first: 100) {
          nodes {
            id isResolved isOutdated path line originalLine startLine diffSide viewerCanResolve viewerCanUnresolve
            comments(first: 50) { nodes { id databaseId body createdAt viewerCanUpdate viewerCanDelete author { login } } }
          }
        }
        commits(last: 1) {
          nodes { commit { statusCheckRollup { state contexts(first: 50) { nodes {
            __typename
            ... on CheckRun { name conclusion status }
            ... on StatusContext { context state }
          } } } } }
        }
      }
    }
  }
}]]

---@param list? {nodes?: table[]}
---@param f fun(x: table): string?
---@return string[]
local function names(list, f)
  local res = {}
  for _, n in ipairs(list and list.nodes or {}) do
    local v = f(n)
    if v then
      res[#res + 1] = v
    end
  end
  return res
end

---@param x table
---@return string
local function login(x)
  return x and x.author and x.author.login or 'ghost'
end

---@param pr table
---@return string?
local function checks(pr)
  local c = pr.commits and pr.commits.nodes and pr.commits.nodes[1]
  local roll = c and c.commit and c.commit.statusCheckRollup
  if not roll then
    return nil
  end
  local bad = {}
  for _, n in ipairs(roll.contexts and roll.contexts.nodes or {}) do
    local state = n.conclusion or n.state or n.status
    if state and not vim.tbl_contains({ 'SUCCESS', 'NEUTRAL', 'SKIPPED' }, state) then
      bad[#bad + 1] = (n.name or n.context or '?') .. ':' .. state:lower()
    end
  end
  local s = 'checks: ' .. roll.state:lower()
  if #bad > 0 then
    s = s .. ' (' .. table.concat(bad, ', ') .. ')'
  end
  return s
end

---@param x table issue or PR
---@return string[]
local function info_lines(x)
  local pr = x.__typename == 'PullRequest'
  local state = x.state:lower()
  if pr and x.isDraft and state == 'open' then
    state = 'draft'
  end
  local first = { ('%s #%d'):format(pr and 'PR' or 'Issue', x.number), state, '@' .. login(x), util.date(x.createdAt) }
  if pr then
    first[#first + 1] = ('%s → %s'):format(x.headRefName, x.baseRefName)
  end
  local lines = { table.concat(first, ' · ') }
  local labels = names(x.labels, function(n)
    return n.name
  end)
  local assignees = names(x.assignees, function(n)
    return '@' .. n.login
  end)
  local meta = {}
  if #labels > 0 then
    meta[#meta + 1] = 'labels: ' .. table.concat(labels, ', ')
  end
  if #assignees > 0 then
    meta[#meta + 1] = 'assignees: ' .. table.concat(assignees, ', ')
  end
  if x.milestone then
    meta[#meta + 1] = 'milestone: ' .. x.milestone.title
  end
  if pr then
    local reviewers = names(x.reviewRequests, function(n)
      local r = n.requestedReviewer
      return r and ('@' .. (r.login or r.name or '?')) or nil
    end)
    if #reviewers > 0 then
      meta[#meta + 1] = 'review requested: ' .. table.concat(reviewers, ', ')
    end
    meta[#meta + 1] = ('+%d -%d in %d file(s)'):format(x.additions or 0, x.deletions or 0, x.changedFiles or 0)
    if x.reviewDecision then
      meta[#meta + 1] = 'review: ' .. x.reviewDecision:lower():gsub('_', ' ')
    end
    if x.mergeable and x.mergeable ~= 'MERGEABLE' then
      meta[#meta + 1] = 'mergeable: ' .. x.mergeable:lower()
    end
    local ck = checks(x)
    if ck then
      meta[#meta + 1] = ck
    end
  end
  if #meta > 0 then
    lines[#lines + 1] = table.concat(meta, ' · ')
  end
  return lines
end

---@param th table review thread
---@return string
function M.thread_header(th)
  local where = th.path .. ':' .. (th.line or th.originalLine or '?')
  local flags = {}
  if th.isResolved then
    flags[#flags + 1] = 'resolved'
  end
  if th.isOutdated then
    flags[#flags + 1] = 'outdated'
  end
  return '💬 ' .. where .. (#flags > 0 and (' (' .. table.concat(flags, ', ') .. ')') or '')
end

--- Builds the sections of an issue or PR.
---@param x table
---@return gitvim.Section[]
function M.sections(x)
  local pr = x.__typename == 'PullRequest'
  local info = info_lines(x)
  local s = {
    { key = 'title', kind = 'title', header = '', text = x.title, editable = x.viewerCanUpdate, id = x.id },
    { key = 'info', kind = 'info', header = info[1], text = table.concat(vim.list_slice(info, 2), '\n'), editable = false },
    {
      key = 'body',
      kind = 'body',
      header = 'Description · @' .. login(x),
      text = x.body or '',
      editable = x.viewerCanUpdate,
      id = x.id,
    },
  }

  local events = {}
  for _, c in ipairs(x.comments and x.comments.nodes or {}) do
    events[#events + 1] = { at = c.createdAt, kind = 'comment', c = c }
  end
  if pr then
    for _, r in ipairs(x.reviews and x.reviews.nodes or {}) do
      if r.state ~= 'PENDING' and (r.body ~= '' or r.state ~= 'COMMENTED') then
        events[#events + 1] = { at = r.submittedAt or '', kind = 'review', c = r }
      end
    end
    for _, th in ipairs(x.reviewThreads and x.reviewThreads.nodes or {}) do
      local first = th.comments.nodes[1]
      events[#events + 1] = { at = first and first.createdAt or '', kind = 'thread', c = th }
    end
  end
  table.sort(events, function(a, b)
    return a.at < b.at
  end)
  for _, e in ipairs(events) do
    local c = e.c
    if e.kind == 'comment' then
      s[#s + 1] = {
        key = 'c' .. c.id,
        kind = 'comment',
        header = '@' .. login(c) .. ' · ' .. util.date(c.createdAt),
        text = c.body or '',
        editable = c.viewerCanUpdate,
        can_delete = c.viewerCanDelete,
        id = c.id,
        author = login(c),
      }
    elseif e.kind == 'review' then
      s[#s + 1] = {
        key = 'r' .. c.id,
        kind = 'comment',
        header = ('@%s %s · %s'):format(login(c), c.state:lower():gsub('_', ' '), util.date(c.submittedAt)),
        text = c.body or '',
        editable = false,
        id = c.id,
        author = login(c),
      }
    else
      s[#s + 1] = {
        key = 't' .. c.id,
        kind = 'thread',
        header = M.thread_header(c),
        text = '',
        editable = false,
        id = c.id,
        data = c,
      }
      for _, tc in ipairs(c.comments.nodes) do
        s[#s + 1] = {
          key = 'tc' .. tc.id,
          kind = 'comment',
          level = 3,
          header = '@' .. login(tc) .. ' · ' .. util.date(tc.createdAt),
          text = tc.body or '',
          editable = tc.viewerCanUpdate,
          can_delete = tc.viewerCanDelete,
          id = tc.id,
          parent = c.id,
          author = login(tc),
          data = { review_comment = true, database_id = tc.databaseId },
        }
      end
    end
  end
  s[#s + 1] = { key = 'new', kind = 'new', header = '✚ New comment (write below, :w to post)', text = '', editable = true }
  return s
end

local MUT = {
  update_issue = 'mutation($id: ID!, $title: String, $body: String) { updateIssue(input: {id: $id, title: $title, body: $body}) { clientMutationId } }',
  update_pr = 'mutation($id: ID!, $title: String, $body: String) { updatePullRequest(input: {pullRequestId: $id, title: $title, body: $body}) { clientMutationId } }',
  update_comment = 'mutation($id: ID!, $body: String!) { updateIssueComment(input: {id: $id, body: $body}) { clientMutationId } }',
  update_review_comment = 'mutation($id: ID!, $body: String!) { updatePullRequestReviewComment(input: {pullRequestReviewCommentId: $id, body: $body}) { clientMutationId } }',
  add_comment = 'mutation($id: ID!, $body: String!) { addComment(input: {subjectId: $id, body: $body}) { clientMutationId } }',
  reply_thread = 'mutation($id: ID!, $body: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) { clientMutationId } }',
  delete_comment = 'mutation($id: ID!) { deleteIssueComment(input: {id: $id}) { clientMutationId } }',
  delete_review_comment = 'mutation($id: ID!) { deletePullRequestReviewComment(input: {id: $id}) { clientMutationId } }',
  resolve = 'mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { clientMutationId } }',
  unresolve = 'mutation($id: ID!) { unresolveReviewThread(input: {threadId: $id}) { clientMutationId } }',
}
M.MUT = MUT

---@param d gitvim.Doc
---@param edits gitvim.Edit[]
---@param done fun(err: string?)
local function save(d, edits, done)
  local pr = d.kind == 'pr'
  local steps = {}
  local fields = {}
  for _, e in ipairs(edits) do
    local s = e.section
    if s.kind == 'title' then
      fields.title = e.text
    elseif s.kind == 'body' then
      fields.body = e.text
    elseif s.kind == 'new' then
      steps[#steps + 1] = function(cb)
        api.graphql(d.root, MUT.add_comment, { id = d.id, body = e.text }, cb)
      end
    elseif s.kind == 'reply' then
      steps[#steps + 1] = function(cb)
        api.graphql(d.root, MUT.reply_thread, { id = s.parent, body = e.text }, cb)
      end
    elseif s.kind == 'comment' then
      local q = (s.data and s.data.review_comment) and MUT.update_review_comment or MUT.update_comment
      steps[#steps + 1] = function(cb)
        api.graphql(d.root, q, { id = s.id, body = e.text }, cb)
      end
    end
  end
  if fields.title or fields.body then
    table.insert(steps, 1, function(cb)
      api.graphql(d.root, pr and MUT.update_pr or MUT.update_issue, { id = d.id, title = fields.title, body = fields.body }, cb)
    end)
  end
  api.chain(steps, done)
end

---@param d gitvim.Doc
---@param x table
local function fill(d, x)
  d.kind = x.__typename == 'PullRequest' and 'pr' or 'issue'
  d.id, d.url, d.data = x.id, x.url, x
  d.sections = M.sections(x)
  doc.render(d)
end

--- Fetches and (re)draws an issue or PR document.
---@param d gitvim.Doc
---@param done? fun(err: string?)
function M.load(d, done)
  api.graphql(d.root, QUERY, { owner = d.owner, name = d.name, number = d.number }, function(err, data)
    if err then
      util.err(('#%d: %s'):format(d.number, err))
      if done then
        done(err)
      end
      return
    end
    local x = data.repository and data.repository.issueOrPullRequest
    if not x then
      util.err(('#%d not found'):format(d.number))
      if done then
        done 'not found'
      end
      return
    end
    if vim.api.nvim_buf_is_valid(d.buf) then
      fill(d, x)
    end
    if done then
      done(nil)
    end
  end)
end

---@param d gitvim.Doc
---@param args string[] gh issue/pr subcommand and its arguments
---@param what string
local function cli(d, args, what)
  local cmd = { d.kind == 'pr' and 'pr' or 'issue' }
  vim.list_extend(cmd, args)
  vim.list_extend(cmd, { '--repo', d.owner .. '/' .. d.name })
  api.run(d.root, cmd, function(err)
    if err then
      return util.err(what .. ': ' .. err)
    end
    M.load(d)
  end)
end

--- Picks one of all values; picking a set value unsets it.
---@param d gitvim.Doc
---@param what string
---@param all string[]
---@param set string[]
---@param add string gh flag adding a value
---@param rm string gh flag removing a value
local function toggle(d, what, all, set, add, rm)
  local on = {}
  for _, v in ipairs(set) do
    on[v] = true
  end
  vim.ui.select(all, {
    prompt = what .. ' (pick to toggle)',
    format_item = function(v)
      return (on[v] and '✓ ' or '  ') .. v
    end,
  }, function(v)
    if v then
      cli(d, { 'edit', tostring(d.number), on[v] and rm or add, v }, what)
    end
  end)
end

---@param d gitvim.Doc
---@param args string[]
---@param cb fun(list: string[])
local function names_of(d, args, cb)
  api.run(d.root, args, function(err, out)
    if err then
      return util.err(err)
    end
    cb(util.lines(out or ''))
  end)
end

---@param d gitvim.Doc
---@return gitvim.Section?
local function thread_at_cursor(d)
  local s = doc.at_cursor(d)
  if not s then
    return nil
  end
  if s.kind == 'thread' then
    return s
  end
  for _, x in ipairs(d.sections) do
    if s.parent and x.kind == 'thread' and x.id == s.parent then
      return x
    end
  end
end

--- Resolves or unresolves the review thread under the cursor.
---@param d gitvim.Doc
function M.resolve(d)
  local th = thread_at_cursor(d)
  if not th then
    return util.warn 'No review thread under the cursor'
  end
  local resolved = th.data.isResolved
  if not (resolved and th.data.viewerCanUnresolve or not resolved and th.data.viewerCanResolve) then
    return util.warn 'You cannot change this thread'
  end
  api.graphql(d.root, resolved and MUT.unresolve or MUT.resolve, { id = th.id }, function(err)
    if err then
      return util.err(err)
    end
    util.notify(resolved and 'Thread unresolved' or 'Thread resolved')
    M.load(d)
  end)
end

--- Deletes the comment under the cursor.
---@param d gitvim.Doc
function M.delete(d)
  local s = doc.at_cursor(d)
  if not s or s.kind ~= 'comment' or not s.can_delete then
    return util.warn 'No comment you can delete under the cursor'
  end
  if vim.fn.confirm(('Delete the comment by @%s?'):format(s.author or '?'), '&Yes\n&No', 2) ~= 1 then
    return
  end
  local q = (s.data and s.data.review_comment) and MUT.delete_review_comment or MUT.delete_comment
  api.graphql(d.root, q, { id = s.id }, function(err)
    if err then
      return util.err(err)
    end
    util.notify 'Comment deleted'
    M.load(d)
  end)
end

---@param d gitvim.Doc
function M.labels(d)
  names_of(d, { 'label', 'list', '--limit', '500', '--json', 'name', '--jq', '.[].name' }, function(all)
    local set = names(d.data.labels, function(x)
      return x.name
    end)
    toggle(d, 'Labels', all, set, '--add-label', '--remove-label')
  end)
end

---@param d gitvim.Doc
function M.assignees(d)
  names_of(d, { 'api', '--paginate', ('repos/%s/%s/assignees'):format(d.owner, d.name), '--jq', '.[].login' }, function(all)
    local set = names(d.data.assignees, function(x)
      return x.login
    end)
    toggle(d, 'Assignees', all, set, '--add-assignee', '--remove-assignee')
  end)
end

--- Closes or reopens.
---@param d gitvim.Doc
function M.state(d)
  local x = d.data
  local num = tostring(d.number)
  if x.state == 'MERGED' then
    return util.warn 'The pull request is merged'
  end
  if x.state == 'CLOSED' then
    return cli(d, { 'reopen', num }, 'Reopen')
  end
  if d.kind == 'pr' then
    if vim.fn.confirm(('Close PR #%d without merging?'):format(d.number), '&Yes\n&No', 2) == 1 then
      cli(d, { 'close', num }, 'Close')
    end
    return
  end
  vim.ui.select({ 'completed', 'not planned' }, { prompt = 'Close issue #' .. num .. ' as' }, function(reason)
    if reason then
      cli(d, { 'close', num, '--reason', reason }, 'Close')
    end
  end)
end

---@param d gitvim.Doc
---@return gitvim.Action[]
function M.actions(d)
  local list = {
    { name = 'delete', desc = 'Delete the comment under the cursor', run = M.delete },
    { name = 'labels', desc = 'Labels', run = M.labels },
    { name = 'assignees', desc = 'Assignees', run = M.assignees },
    { name = 'state', desc = d.data.state == 'CLOSED' and 'Reopen' or 'Close', run = M.state },
  }
  if d.kind == 'pr' then
    table.insert(list, 2, { name = 'resolve', desc = 'Resolve/unresolve the thread under the cursor', run = M.resolve })
    vim.list_extend(list, require('gitvim.gh.pr').actions(d))
  end
  return list
end

--- Opens issue or PR number n of the repository at root.
---@param root string
---@param repo gitvim.Repo
---@param n integer
---@param done? fun(d: gitvim.Doc?)
function M.open(root, repo, n, done)
  local buf = doc.buffer(('gitvim://github/%s/%s/%d'):format(repo.owner, repo.name, n))
  ---@type gitvim.Doc
  local d = doc.get(buf)
    or {
      buf = buf,
      kind = 'issue',
      root = root,
      owner = repo.owner,
      name = repo.name,
      number = n,
      sections = {},
      marks = {},
      data = {},
      save = save,
      reload = function(x)
        M.load(x)
      end,
      actions = M.actions,
    }
  doc.attach(d)
  require('gitvim.gh.keys').attach(d)
  vim.api.nvim_win_set_buf(0, buf)
  if #d.sections == 0 then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { ('Loading #%d…'):format(n) })
    vim.bo[buf].modified = false
  end
  M.load(d, function(err)
    if done then
      done(not err and d or nil)
    end
  end)
end

--- Lists issues and opens the chosen one.
---@param opts? {state?: string, search?: string, mine?: boolean}
function M.list(opts)
  opts = opts or {}
  local root, repo = api.here()
  if not root or not repo then
    return
  end
  local args = { 'issue', 'list', '--limit', tostring(config.options.gh.limit), '--json', 'number,title,author,labels,state,updatedAt,comments' }
  vim.list_extend(args, { '--state', opts.state or 'open' })
  if opts.search then
    vim.list_extend(args, { '--search', opts.search })
  end
  if opts.mine then
    vim.list_extend(args, { '--assignee', '@me' })
  end
  api.json(root, args, function(err, list)
    if err then
      return util.err('gh issue list: ' .. err)
    end
    table.insert(list, 1, { new = true })
    vim.ui.select(list, {
      prompt = ('Issues %s/%s (%d)'):format(repo.owner, repo.name, #list - 1),
      format_item = function(i)
        if i.new then
          return '✚ New issue'
        end
        local labels = names({ nodes = i.labels }, function(n)
          return n.name
        end)
        return ('#%d %s%s  @%s%s'):format(
          i.number,
          i.state == 'CLOSED' and '[closed] ' or '',
          i.title,
          i.author and i.author.login or '?',
          #labels > 0 and ('  [' .. table.concat(labels, ', ') .. ']') or ''
        )
      end,
    }, function(i)
      if not i then
        return
      end
      if i.new then
        return M.create(root, repo)
      end
      M.open(root, repo, i.number)
    end)
  end)
end

--- Opens a buffer for a new issue; :w creates it.
---@param root string
---@param repo gitvim.Repo
function M.create(root, repo)
  local buf = doc.buffer(('gitvim://github/%s/%s/new-issue'):format(repo.owner, repo.name))
  ---@type gitvim.Doc
  local d = {
    buf = buf,
    kind = 'issue',
    root = root,
    owner = repo.owner,
    name = repo.name,
    create = true,
    sections = {
      { key = 'title', kind = 'title', header = '', text = '', editable = true },
      { key = 'info', kind = 'info', header = ('New issue in %s/%s · :w creates it'):format(repo.owner, repo.name), text = '', editable = false },
      { key = 'body', kind = 'body', header = 'Description', text = '', editable = true },
    },
    marks = {},
    data = {},
    save = function(x, _, done)
      local texts = doc.texts(x) or {}
      if (texts.title or '') == '' then
        return done 'the title (first line) is empty'
      end
      api.rest(x.root, 'POST', ('repos/%s/%s/issues'):format(repo.owner, repo.name), { title = texts.title, body = texts.body or '' }, function(err, res)
        if err then
          return done(err)
        end
        x.number = res.number
        done(nil)
      end)
    end,
    reload = function(x)
      if x.number then
        vim.bo[x.buf].modified = false
        local old = x.buf
        M.open(root, repo, x.number)
        pcall(vim.api.nvim_buf_delete, old, { force = true })
      end
    end,
  }
  doc.attach(d)
  vim.api.nvim_win_set_buf(0, buf)
  doc.render(d)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd 'startinsert!'
end

return M
