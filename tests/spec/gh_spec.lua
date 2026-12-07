local h = require 'tests.helpers'
local api = require 'gitvim.gh.api'
local config = require 'gitvim.config'
local doc = require 'gitvim.gh.doc'
local inline = require 'gitvim.view.inline'

local OK = '{"data":{"x":{"clientMutationId":null}}}'

---@param files? table<string, string>
---@return string
local function repo(files)
  local dir = h.repo(files)
  h.sh('git remote add origin https://github.com/o/r.git', dir)
  vim.cmd.cd(dir)
  return dir
end

---@param name string
---@return Call[]
local function graphql(name)
  return vim.tbl_filter(function(c)
    return c.argv[2] == 'api' and c.argv[3] == 'graphql' and (c.files.input or ''):find(name, 1, true) ~= nil
  end, h.calls 'gh')
end

---@param c Call
---@return table
local function input(c)
  return vim.json.decode(c.files.input)
end

local ISSUE = {
  __typename = 'Issue',
  id = 'I1',
  number = 5,
  title = 'Broken thing',
  body = 'It breaks.',
  url = 'https://github.com/o/r/issues/5',
  state = 'OPEN',
  createdAt = '2026-12-01T10:00:00Z',
  viewerCanUpdate = true,
  author = { login = 'alice' },
  labels = { nodes = { { name = 'bug' } } },
  assignees = { nodes = {} },
  comments = {
    nodes = {
      { id = 'C1', body = 'Seen it too', createdAt = '2026-12-02T10:00:00Z', viewerCanUpdate = false, viewerCanDelete = false, author = { login = 'bob' } },
      { id = 'C2', body = 'Mine', createdAt = '2026-12-03T10:00:00Z', viewerCanUpdate = true, viewerCanDelete = true, author = { login = 'me' } },
    },
  },
}

---@param x table
local function reply_issue(x)
  h.reply('gh', '*issueOrPullRequest(number*', vim.json.encode { data = { repository = { issueOrPullRequest = x } } })
end

---@param buf integer
---@param pat string
---@return integer
local function row_of(buf, pat)
  for i, l in ipairs(h.lines(buf)) do
    if l:find(pat, 1, true) then
      return i
    end
  end
  error('no line with ' .. pat .. ':\n' .. table.concat(h.lines(buf), '\n'))
end

describe('gh api', function()
  it('parses GitHub remotes', function()
    eq({ owner = 'o', name = 'r' }, api.parse_remote 'https://github.com/o/r.git')
    eq({ owner = 'o', name = 'r' }, api.parse_remote 'git@github.com:o/r.git')
    eq({ owner = 'o', name = 'r.nvim' }, api.parse_remote 'ssh://git@github.com/o/r.nvim')
    eq(nil, api.parse_remote 'https://gitlab.com/o/r.git')
  end)
end)

describe('issue document', function()
  before_each(function()
    h.reset()
    h.fake_reset()
    config.setup { diff = { interval = 0 }, watch = { poll = 0 } }
  end)

  it('renders sections and saves only what changed', function()
    local dir = repo()
    reply_issue(ISSUE)
    h.reply('gh', '*updateIssue*', OK)
    h.reply('gh', '*updateIssueComment*', OK)
    h.reply('gh', '*addComment*', OK)
    local issue = require 'gitvim.gh.issue'
    local d
    issue.open(dir, { owner = 'o', name = 'r' }, 5, function(x)
      d = x
    end)
    h.wait_for(function()
      return d
    end, 'loaded')
    local buf = d.buf
    eq('# Broken thing', h.lines(buf)[1])
    ok(h.lines(buf)[3]:find('Issue #5 · open · @alice', 1, true), h.lines(buf)[3])
    row_of(buf, 'labels: bug')
    row_of(buf, '## @bob · 2026-12-02 10:00')

    local body = row_of(buf, 'It breaks.')
    vim.api.nvim_buf_set_lines(buf, body - 1, body, false, { 'It breaks badly.' })
    local mine = row_of(buf, 'Mine')
    vim.api.nvim_buf_set_lines(buf, mine - 1, mine, false, { 'Mine, edited' })
    local seen = row_of(buf, 'Seen it too')
    vim.api.nvim_buf_set_lines(buf, seen - 1, seen, false, { 'not mine to edit' })
    local n = vim.api.nvim_buf_line_count(buf)
    vim.api.nvim_buf_set_lines(buf, n, n, false, { 'A new comment' })
    _G.NOTES = {}
    vim.api.nvim_buf_call(buf, function()
      vim.cmd 'write'
    end)
    h.wait_for(function()
      return #graphql 'issueOrPullRequest' == 2
    end, 'reloaded after save')

    local upd = input(graphql('updateIssue(')[1])
    eq({ id = 'I1', body = 'It breaks badly.' }, upd.variables)
    eq({ id = 'C2', body = 'Mine, edited' }, input(graphql('updateIssueComment')[1]).variables)
    eq({ id = 'I1', body = 'A new comment' }, input(graphql('addComment')[1]).variables)
    local warned = vim.tbl_filter(function(x)
      return x.msg:find('Not editable', 1, true)
    end, _G.NOTES)
    eq(1, #warned)
  end)

  it('refuses to save when a section header was removed', function()
    local dir = repo()
    reply_issue(ISSUE)
    local d
    require('gitvim.gh.issue').open(dir, { owner = 'o', name = 'r' }, 5, function(x)
      d = x
    end)
    h.wait_for(function()
      return d
    end)
    local row = row_of(d.buf, '## @bob')
    vim.api.nvim_buf_set_lines(d.buf, row - 1, row, false, { 'oops' })
    local edits, err = doc.edits(d)
    eq(nil, edits)
    ok(tostring(err):find 'header', tostring(err))
  end)

  it('creates a new issue', function()
    local dir = repo()
    h.reply('gh', 'api -X POST repos/o/r/issues*', '{"number": 9}')
    reply_issue(vim.tbl_extend('force', ISSUE, { number = 9, title = 'Fresh' }))
    require('gitvim.gh.issue').create(dir, { owner = 'o', name = 'r' })
    vim.cmd.stopinsert()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { '# Fresh' })
    local desc = row_of(buf, '## Description')
    vim.api.nvim_buf_set_lines(buf, desc, desc, false, { 'Details' })
    vim.cmd 'write'
    h.wait_for(function()
      return vim.api.nvim_buf_get_name(0):find '/o/r/9$'
    end, function()
      return vim.api.nvim_buf_get_name(0)
    end)
    local post = vim.tbl_filter(function(c)
      return c.argv[4] == 'POST'
    end, h.calls 'gh')[1]
    eq({ title = 'Fresh', body = 'Details' }, vim.json.decode(post.files.input))
  end)
end)

describe('pull request review', function()
  local dir, head
  local function pr_reply(threads)
    h.reply(
      'gh',
      '*pullRequest(number*',
      vim.json.encode {
        data = {
          repository = {
            pullRequest = {
              id = 'PR7',
              number = 7,
              title = 'Feature',
              headRefOid = head,
              headRefName = 'feat',
              baseRefName = 'main',
              files = { nodes = { { path = 'a.lua', viewerViewedState = 'UNVIEWED' } } },
              reviewThreads = { nodes = threads or {} },
            },
          },
        },
      }
    )
  end

  before_each(function()
    h.reset()
    h.fake_reset()
    config.setup { diff = { interval = 0, syntax = false, view = 'inline' }, watch = { poll = 0 } }
    dir = repo { ['a.lua'] = 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n' }
    h.sh('git update-ref refs/remotes/origin/main HEAD && git checkout -q -b feat', dir)
    h.write(dir, { ['a.lua'] = 'one\ntwo\nTHREE\nfour\nfive\nsix\nseven\neight\nnine\nten\n' })
    h.sh('git commit -q -am change && git checkout -q main', dir)
    head = h.sh('git rev-parse feat', dir)
  end)

  ---@return gitvim.PrSession
  local function start(threads)
    pr_reply(threads)
    local review = require 'gitvim.gh.review'
    review.start(dir, { owner = 'o', name = 'r' }, 7)
    h.wait_for(function()
      return review.sessions['o/r#7'] and review.sessions['o/r#7'].review
    end, 'review tab')
    return review.sessions['o/r#7']
  end

  it('opens the PR diff and draws existing threads', function()
    local s = start {
      {
        id = 'T1',
        isResolved = false,
        isOutdated = false,
        path = 'a.lua',
        line = 3,
        diffSide = 'RIGHT',
        viewerCanResolve = true,
        viewerCanUnresolve = false,
        comments = { nodes = { { id = 'RC1', body = 'Why caps?', createdAt = '2026-12-01T10:00:00Z', viewerCanUpdate = false, author = { login = 'bob' } } } },
      },
    }
    eq(head, s.review.cmp.b)
    local buf = vim.api.nvim_get_current_buf()
    eq(3, vim.fn.line '.')
    local marks = h.marks(buf, require('gitvim.gh.review').ns)
    eq(1, #marks)
    eq(2, marks[1][2])
    local text = table.concat(
      vim.tbl_map(function(l)
        return l[1][1]
      end, marks[1][4].virt_lines),
      '\n'
    )
    ok(text:find('@bob', 1, true) and text:find('Why caps?', 1, true), text)
  end)

  it('keeps pending comments and suggestions, then submits them as one review', function()
    local s = start()
    h.reply('gh', 'api -X POST repos/o/r/pulls/7/reviews*', '{"id": 1}')
    local review = require 'gitvim.gh.review'
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    review.comment()
    h.editor_save 'Looks loud'
    eq(1, #s.pending)
    eq({ path = 'a.lua', line = 3, side = 'RIGHT', body = 'Looks loud' }, s.pending[1])
    ok(vim.uv.fs_stat(config.state_dir() .. '/reviews/o-r-7.json'), 'pending saved to disk')

    review.suggest { 3, 4 }
    eq('```suggestion', vim.api.nvim_buf_get_lines(0, 0, 1, false)[1])
    eq({ '```suggestion', 'THREE', 'four', '```' }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    vim.api.nvim_buf_set_lines(0, 1, 2, false, { 'three' })
    vim.cmd 'write'
    eq(2, #s.pending)
    eq(3, s.pending[2].start_line)

    _G.NOTES = {}
    vim.api.nvim_win_set_cursor(0, { 9, 0 })
    review.comment()
    ok(_G.NOTES[1] and _G.NOTES[1].msg:find('changed lines', 1, true), 'refuses lines far from the diff')

    h.select(function(e)
      return e.event == 'REQUEST_CHANGES'
    end)
    review.submit(s)
    h.editor_save 'Please tone it down'
    h.wait_for(function()
      return #s.pending == 0
    end, 'submitted')
    local post = vim.tbl_filter(function(c)
      return c.argv[4] == 'POST'
    end, h.calls 'gh')[1]
    local body = vim.json.decode(post.files.input)
    eq('REQUEST_CHANGES', body.event)
    eq('Please tone it down', body.body)
    eq(head, body.commit_id)
    eq({ path = 'a.lua', line = 3, side = 'RIGHT', body = 'Looks loud' }, body.comments[1])
    eq({ path = 'a.lua', line = 4, side = 'RIGHT', start_line = 3, start_side = 'RIGHT', body = '```suggestion\nthree\nfour\n```' }, body.comments[2])
    eq(nil, vim.uv.fs_stat(config.state_dir() .. '/reviews/o-r-7.json'))
  end)

  it('marks files as viewed from the panel', function()
    local s = start()
    h.reply('gh', '*markFileAsViewed*', OK)
    require('gitvim.gh.review').toggle_viewed(s, 'a.lua')
    h.wait_for(function()
      return s.viewed['a.lua']
    end)
    eq({ id = 'PR7', path = 'a.lua' }, input(graphql('markFileAsViewed')[1]).variables)
    ok(h.lines(s.review.panel)[4]:find '^✓', h.lines(s.review.panel)[4])
  end)

  it('reviews the checked-out PR live in the real files', function()
    h.sh('git checkout -q feat', dir)
    local s = start()
    eq(nil, s.review.cmp.b)
    eq(dir .. '/a.lua', vim.api.nvim_buf_get_name(0))
    ok(inline.bufs[vim.api.nvim_get_current_buf()])
  end)
end)

describe('discussion document', function()
  before_each(function()
    h.reset()
    h.fake_reset()
  end)

  it('replies inside a comment thread', function()
    local dir = repo()
    local d = {
      id = 'D1',
      number = 3,
      title = 'Ideas',
      body = 'Share them',
      url = 'https://github.com/o/r/discussions/3',
      createdAt = '2026-12-01T10:00:00Z',
      viewerCanUpdate = false,
      closed = false,
      author = { login = 'alice' },
      category = { name = 'Ideas', isAnswerable = false },
      labels = { nodes = {} },
      comments = {
        nodes = {
          {
            id = 'DC1',
            body = 'First idea',
            createdAt = '2026-12-02T10:00:00Z',
            viewerCanUpdate = false,
            viewerCanDelete = false,
            isAnswer = false,
            viewerCanMarkAsAnswer = false,
            viewerCanUnmarkAsAnswer = false,
            author = { login = 'bob' },
            replies = { nodes = {} },
          },
        },
      },
    }
    h.reply('gh', '*discussion(number*', vim.json.encode { data = { repository = { discussion = d } } })
    h.reply('gh', '*addDiscussionComment*', OK)
    require('gitvim.gh.discussion').open(dir, { owner = 'o', name = 'r' }, 3)
    local buf = vim.api.nvim_get_current_buf()
    h.wait_for(function()
      return h.lines(buf)[1] == '# Ideas'
    end)
    vim.api.nvim_win_set_cursor(0, { row_of(buf, 'First idea'), 0 })
    require('gitvim.gh.keys').reply(assert(doc.get(buf)))
    vim.cmd.stopinsert()
    vim.api.nvim_put({ 'Nice one' }, 'l', false, true)
    vim.cmd 'write'
    h.wait_for(function()
      return #graphql 'addDiscussionComment' == 1
    end)
    eq({ id = 'D1', body = 'Nice one', reply = 'DC1' }, input(graphql('addDiscussionComment')[1]).variables)
  end)
end)
