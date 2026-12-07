local api = require 'gitvim.gh.api'
local config = require 'gitvim.config'
local doc = require 'gitvim.gh.doc'
local util = require 'gitvim.util'

--- GitHub Discussions as editable documents.
local M = {}

local AUTHORED = 'id body createdAt viewerCanUpdate viewerCanDelete author { login }'

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    discussion(number: $number) {
      id number title body url createdAt viewerCanUpdate closed
      author { login }
      category { name isAnswerable }
      labels(first: 30) { nodes { name } }
      comments(first: 100) {
        nodes {
          ]] .. AUTHORED .. [[ isAnswer viewerCanMarkAsAnswer viewerCanUnmarkAsAnswer
          replies(first: 100) { nodes { ]] .. AUTHORED .. [[ } }
        }
      }
    }
  }
}]]

local LIST = [[
query($owner: String!, $name: String!, $first: Int!) {
  repository(owner: $owner, name: $name) {
    discussions(first: $first, orderBy: {field: UPDATED_AT, direction: DESC}) {
      nodes { number title closed updatedAt author { login } category { name } answer { id } comments { totalCount } }
    }
  }
}]]

local CATEGORIES = [[
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    id
    discussionCategories(first: 50) { nodes { id name emoji description } }
  }
}]]

local MUT = {
  create = 'mutation($repo: ID!, $category: ID!, $title: String!, $body: String!) { createDiscussion(input: {repositoryId: $repo, categoryId: $category, title: $title, body: $body}) { discussion { number } } }',
  update = 'mutation($id: ID!, $title: String, $body: String) { updateDiscussion(input: {discussionId: $id, title: $title, body: $body}) { clientMutationId } }',
  comment = 'mutation($id: ID!, $body: String!, $reply: ID) { addDiscussionComment(input: {discussionId: $id, body: $body, replyToId: $reply}) { clientMutationId } }',
  edit = 'mutation($id: ID!, $body: String!) { updateDiscussionComment(input: {commentId: $id, body: $body}) { clientMutationId } }',
  delete = 'mutation($id: ID!) { deleteDiscussionComment(input: {id: $id}) { clientMutationId } }',
  answer = 'mutation($id: ID!) { markDiscussionCommentAsAnswer(input: {id: $id}) { clientMutationId } }',
  unanswer = 'mutation($id: ID!) { unmarkDiscussionCommentAsAnswer(input: {id: $id}) { clientMutationId } }',
}

---@param x table
---@return string
local function login(x)
  return x.author and x.author.login or 'ghost'
end

---@param c table
---@param level integer
---@param parent? string
---@return gitvim.Section
local function comment_section(c, level, parent)
  local answer = c.isAnswer and ' · ✓ answer' or ''
  return {
    key = 'c' .. c.id,
    kind = 'comment',
    level = level,
    header = '@' .. login(c) .. ' · ' .. util.date(c.createdAt) .. answer,
    text = c.body or '',
    editable = c.viewerCanUpdate,
    can_delete = c.viewerCanDelete,
    id = c.id,
    parent = parent,
    author = login(c),
    data = c,
  }
end

---@param x table discussion
---@return gitvim.Section[]
function M.sections(x)
  local info = {
    ('Discussion #%d'):format(x.number),
    x.category and x.category.name or '?',
    '@' .. login(x),
    util.date(x.createdAt),
  }
  if x.closed then
    info[#info + 1] = 'closed'
  end
  local labels = {}
  for _, l in ipairs(x.labels and x.labels.nodes or {}) do
    labels[#labels + 1] = l.name
  end
  local s = {
    { key = 'title', kind = 'title', header = '', text = x.title, editable = x.viewerCanUpdate, id = x.id },
    {
      key = 'info',
      kind = 'info',
      header = table.concat(info, ' · '),
      text = #labels > 0 and ('labels: ' .. table.concat(labels, ', ')) or '',
      editable = false,
    },
    { key = 'body', kind = 'body', header = 'Description · @' .. login(x), text = x.body or '', editable = x.viewerCanUpdate, id = x.id },
  }
  for _, c in ipairs(x.comments and x.comments.nodes or {}) do
    s[#s + 1] = comment_section(c, 2)
    for _, r in ipairs(c.replies and c.replies.nodes or {}) do
      s[#s + 1] = comment_section(r, 3, c.id)
    end
  end
  s[#s + 1] = { key = 'new', kind = 'new', header = '✚ New comment (write below, :w to post)', text = '', editable = true }
  return s
end

---@param d gitvim.Doc
---@param edits gitvim.Edit[]
---@param done fun(err: string?)
local function save(d, edits, done)
  local steps = {}
  local fields = {}
  for _, e in ipairs(edits) do
    local s = e.section
    if s.kind == 'title' then
      fields.title = e.text
    elseif s.kind == 'body' then
      fields.body = e.text
    elseif s.kind == 'new' or s.kind == 'reply' then
      steps[#steps + 1] = function(cb)
        api.graphql(d.root, MUT.comment, { id = d.id, body = e.text, reply = s.parent }, cb)
      end
    elseif s.kind == 'comment' then
      steps[#steps + 1] = function(cb)
        api.graphql(d.root, MUT.edit, { id = s.id, body = e.text }, cb)
      end
    end
  end
  if fields.title or fields.body then
    table.insert(steps, 1, function(cb)
      api.graphql(d.root, MUT.update, { id = d.id, title = fields.title, body = fields.body }, cb)
    end)
  end
  api.chain(steps, done)
end

---@param d gitvim.Doc
---@param done? fun(err: string?)
function M.load(d, done)
  api.graphql(d.root, QUERY, { owner = d.owner, name = d.name, number = d.number }, function(err, data)
    local x = not err and data.repository and data.repository.discussion
    if not x then
      err = err or 'not found'
      util.err(('Discussion #%d: %s'):format(d.number, err))
      if done then
        done(err)
      end
      return
    end
    if vim.api.nvim_buf_is_valid(d.buf) then
      d.id, d.url, d.data = x.id, x.url, x
      d.sections = M.sections(x)
      doc.render(d)
    end
    if done then
      done(nil)
    end
  end)
end

---@param d gitvim.Doc
local function comment_at_cursor(d)
  local s = doc.at_cursor(d)
  if s and s.kind == 'comment' then
    return s
  end
end

--- Deletes the comment under the cursor.
---@param d gitvim.Doc
function M.delete(d)
  local s = comment_at_cursor(d)
  if not s or not s.can_delete then
    return util.warn 'No comment you can delete under the cursor'
  end
  if vim.fn.confirm(('Delete the comment by @%s?'):format(s.author or '?'), '&Yes\n&No', 2) ~= 1 then
    return
  end
  api.graphql(d.root, MUT.delete, { id = s.id }, function(err)
    if err then
      return util.err(err)
    end
    M.load(d)
  end)
end

--- Marks or unmarks the comment under the cursor as the answer.
---@param d gitvim.Doc
function M.answer(d)
  local s = comment_at_cursor(d)
  local c = s and s.data
  if not s or not c or s.parent then
    return util.warn 'Put the cursor in a top-level comment'
  end
  if c.isAnswer then
    if not c.viewerCanUnmarkAsAnswer then
      return util.warn 'You cannot unmark this answer'
    end
  elseif not c.viewerCanMarkAsAnswer then
    return util.warn 'You cannot mark this comment as the answer'
  end
  api.graphql(d.root, c.isAnswer and MUT.unanswer or MUT.answer, { id = s.id }, function(err)
    if err then
      return util.err(err)
    end
    M.load(d)
  end)
end

---@return gitvim.Action[]
local function actions()
  return {
    { name = 'delete', desc = 'Delete the comment under the cursor', run = M.delete },
    { name = 'answer', desc = 'Mark/unmark the comment under the cursor as the answer', run = M.answer },
  }
end

---@param root string
---@param repo gitvim.Repo
---@param n integer
function M.open(root, repo, n)
  local buf = doc.buffer(('gitvim://github/%s/%s/discussions/%d'):format(repo.owner, repo.name, n))
  ---@type gitvim.Doc
  local d = doc.get(buf)
    or {
      buf = buf,
      kind = 'discussion',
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
      actions = actions,
    }
  doc.attach(d)
  require('gitvim.gh.keys').attach(d)
  vim.api.nvim_win_set_buf(0, buf)
  if #d.sections == 0 then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { ('Loading discussion #%d…'):format(n) })
    vim.bo[buf].modified = false
  end
  M.load(d)
end

--- Opens a buffer for a new discussion in a category; :w creates it.
---@param root string
---@param repo gitvim.Repo
function M.create(root, repo)
  api.graphql(root, CATEGORIES, { owner = repo.owner, name = repo.name }, function(err, data)
    if err then
      return util.err(err)
    end
    local cats = data.repository.discussionCategories.nodes
    if #cats == 0 then
      return util.err 'Discussions are not enabled for this repository'
    end
    vim.ui.select(cats, {
      prompt = 'Category',
      format_item = function(c)
        return c.name .. (c.description ~= '' and ('  — ' .. c.description) or '')
      end,
    }, function(cat)
      if not cat then
        return
      end
      local buf = doc.buffer(('gitvim://github/%s/%s/discussions/new'):format(repo.owner, repo.name))
      ---@type gitvim.Doc
      local d = {
        buf = buf,
        kind = 'discussion',
        root = root,
        owner = repo.owner,
        name = repo.name,
        create = true,
        sections = {
          { key = 'title', kind = 'title', header = '', text = '', editable = true },
          { key = 'info', kind = 'info', header = ('New discussion in %s · :w creates it'):format(cat.name), text = '', editable = false },
          { key = 'body', kind = 'body', header = 'Description', text = '', editable = true },
        },
        marks = {},
        data = {},
        save = function(x, _, done)
          local texts = doc.texts(x) or {}
          if (texts.title or '') == '' then
            return done 'the title (first line) is empty'
          end
          if (texts.body or '') == '' then
            return done 'the description is empty'
          end
          local vars = { repo = data.repository.id, category = cat.id, title = texts.title, body = texts.body }
          api.graphql(root, MUT.create, vars, function(cerr, res)
            if cerr then
              return done(cerr)
            end
            x.number = res.createDiscussion.discussion.number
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
    end)
  end)
end

--- Lists discussions and opens the chosen one.
function M.list()
  local root, repo = api.here()
  if not root or not repo then
    return
  end
  api.graphql(root, LIST, { owner = repo.owner, name = repo.name, first = math.min(config.options.gh.limit, 100) }, function(err, data)
    if err then
      return util.err(err)
    end
    local list = vim.deepcopy(data.repository.discussions.nodes)
    table.insert(list, 1, { new = true })
    vim.ui.select(list, {
      prompt = ('Discussions %s/%s'):format(repo.owner, repo.name),
      format_item = function(x)
        if x.new then
          return '✚ New discussion'
        end
        local flags = (x.answer ~= vim.NIL and x.answer and '✓ ' or '') .. (x.closed and '[closed] ' or '')
        return ('#%d %s%s  [%s]  @%s  💬%d'):format(x.number, flags, x.title, x.category and x.category.name or '?', login(x), x.comments.totalCount)
      end,
    }, function(x)
      if not x then
        return
      end
      if x.new then
        return M.create(root, repo)
      end
      M.open(root, repo, x.number)
    end)
  end)
end

return M
