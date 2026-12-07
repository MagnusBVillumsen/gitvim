local api = require 'gitvim.gh.api'
local config = require 'gitvim.config'
local doc = require 'gitvim.gh.doc'
local git = require 'gitvim.git'
local util = require 'gitvim.util'

--- Pull request lists, creation and actions beyond those of issues.
local M = {}

---@param d gitvim.Doc
---@param args string[]
---@param what string
---@param after? fun(out: string)
local function gh(d, args, what, after)
  local cmd = vim.list_extend({ 'pr' }, args)
  vim.list_extend(cmd, { '--repo', d.owner .. '/' .. d.name })
  api.run(d.root, cmd, function(err, out)
    if err then
      return util.err(what .. ': ' .. err)
    end
    if after then
      after(out or '')
    end
    d.reload(d)
  end)
end

local METHODS = {
  { flag = '--squash', desc = 'Squash and merge' },
  { flag = '--merge', desc = 'Create a merge commit' },
  { flag = '--rebase', desc = 'Rebase and merge' },
  { flag = '--auto', desc = 'Merge automatically when checks pass (squash)', extra = '--squash' },
}

---@param d gitvim.Doc
function M.merge(d)
  local x = d.data
  if x.state ~= 'OPEN' then
    return util.warn 'The pull request is not open'
  end
  if x.isDraft then
    return util.warn 'The pull request is a draft; mark it ready first'
  end
  vim.ui.select(METHODS, {
    prompt = ('Merge #%d into %s'):format(d.number, x.baseRefName),
    format_item = function(m)
      return m.desc
    end,
  }, function(m)
    if not m then
      return
    end
    if vim.fn.confirm(('%s #%d "%s"?'):format(m.desc, d.number, x.title), '&Yes\n&No', 2) ~= 1 then
      return
    end
    local args = { 'merge', tostring(d.number), m.flag }
    if m.extra then
      args[#args + 1] = m.extra
    end
    gh(d, args, 'Merge', function()
      util.notify(m.flag == '--auto' and 'Auto-merge enabled' or ('Merged #%d'):format(d.number))
    end)
  end)
end

---@param d gitvim.Doc
function M.draft(d)
  local args = { 'ready', tostring(d.number) }
  if not d.data.isDraft then
    args[#args + 1] = '--undo'
  end
  gh(d, args, 'Draft')
end

---@param d gitvim.Doc
function M.reviewers(d)
  api.run(d.root, { 'api', '--paginate', ('repos/%s/%s/assignees'):format(d.owner, d.name), '--jq', '.[].login' }, function(err, out)
    if err then
      return util.err(err)
    end
    local on = {}
    for _, n in ipairs(d.data.reviewRequests and d.data.reviewRequests.nodes or {}) do
      local r = n.requestedReviewer
      if r and r.login then
        on[r.login] = true
      end
    end
    vim.ui.select(util.lines(out or ''), {
      prompt = 'Request review (pick to toggle)',
      format_item = function(v)
        return (on[v] and '✓ ' or '  ') .. v
      end,
    }, function(v)
      if v then
        gh(d, { 'edit', tostring(d.number), on[v] and '--remove-reviewer' or '--add-reviewer', v }, 'Reviewers')
      end
    end)
  end)
end

--- Shows `gh pr checks` in a scratch window.
---@param d gitvim.Doc
function M.checks(d)
  api.run(d.root, { 'pr', 'checks', tostring(d.number), '--repo', d.owner .. '/' .. d.name }, function(err, out)
    -- gh exits non-zero when checks fail or are pending; the table is still useful.
    local text = out and out ~= '' and out or err or 'No checks'
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'wipe'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, util.lines(text))
    vim.cmd 'botright split'
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_height(0, math.min(15, vim.api.nvim_buf_line_count(buf) + 1))
    vim.keymap.set('n', 'q', '<cmd>close<cr>', { buffer = buf })
  end)
end

--- Default path of a new worktree for a PR: next to the others when the
--- repository keeps them in a worktrees/ directory, else beside the repo.
---@param root string
---@param n integer
---@return string
function M.worktree_path(root, n)
  local main = root
  local list = git.worktrees(root)
  if list and list[1] then
    main = list[1].path
  end
  local parent = vim.fs.dirname(main)
  local name = vim.fs.basename(main) .. '-pr' .. n
  for _, dir in ipairs { main .. '/worktrees', parent .. '/worktrees' } do
    if vim.fn.isdirectory(dir) == 1 then
      return dir .. '/' .. name
    end
  end
  return parent .. '/' .. name
end

---@param root string
---@param n integer
---@param path string
---@param done? fun(path: string)
function M.checkout_worktree(root, n, path, done)
  util.spawn({ 'git', 'worktree', 'add', '--detach', path }, { cwd = root }, function(r)
    if r.code ~= 0 then
      return util.err('git worktree add: ' .. util.trim(r.stderr))
    end
    util.spawn({ config.options.gh.bin, 'pr', 'checkout', tostring(n) }, { cwd = path }, function(c)
      if c.code ~= 0 then
        return util.err('gh pr checkout: ' .. util.trim(c.stderr))
      end
      util.notify(('PR #%d checked out in %s'):format(n, path))
      require('gitvim.worktree').invalidate()
      if done then
        done(path)
      else
        require('gitvim.worktree').switch(path)
      end
    end)
  end)
end

--- Checks the PR out here or in a new worktree.
---@param d gitvim.Doc
function M.checkout(d)
  local choices = {
    { key = 'worktree', desc = 'In a new worktree (opens in a new tab)' },
    { key = 'here', desc = 'Here, in ' .. d.root },
  }
  vim.ui.select(choices, {
    prompt = 'Check out #' .. d.number,
    format_item = function(c)
      return c.desc
    end,
  }, function(c)
    if not c then
      return
    end
    if c.key == 'here' then
      if git.dirty(d.root) then
        return util.err 'The working tree has uncommitted changes'
      end
      return gh(d, { 'checkout', tostring(d.number) }, 'Checkout', function()
        vim.cmd 'checktime'
        util.notify(('Checked out #%d'):format(d.number))
      end)
    end
    vim.ui.input({ prompt = 'Worktree path: ', default = M.worktree_path(d.root, d.number), completion = 'dir' }, function(path)
      if path and path ~= '' then
        M.checkout_worktree(d.root, d.number, vim.fn.expand(path))
      end
    end)
  end)
end

---@param d gitvim.Doc
---@return gitvim.Action[]
function M.actions(d)
  local review = require 'gitvim.gh.review'
  local function start(x)
    review.start(x.root, { owner = x.owner, name = x.name }, x.number)
  end
  return {
    { name = 'review', desc = 'Review the changes', run = start },
    {
      name = 'submit',
      desc = 'Submit review',
      run = function()
        review.submit()
      end,
    },
    { name = 'checkout', desc = 'Check out', run = M.checkout },
    { name = 'merge', desc = 'Merge', run = M.merge },
    { name = 'draft', desc = d.data.isDraft and 'Mark ready for review' or 'Convert to draft', run = M.draft },
    { name = 'reviewers', desc = 'Request reviewers', run = M.reviewers },
    { name = 'checks', desc = 'Show checks', run = M.checks },
  }
end

local FILTERS = {
  { name = 'open', desc = 'Open', args = {} },
  { name = 'review', desc = 'Review requested from me', args = { '--search', 'review-requested:@me' } },
  { name = 'mine', desc = 'Mine', args = { '--author', '@me' } },
  { name = 'closed', desc = 'Closed and merged', args = { '--state', 'closed' } },
}

--- Lists pull requests and opens the chosen one.
---@param filter? string 'open'|'mine'|'review'|'closed'
function M.list(filter)
  local root, repo = api.here()
  if not root or not repo then
    return
  end
  local f = FILTERS[1]
  for _, x in ipairs(FILTERS) do
    if x.name == filter then
      f = x
    end
  end
  local args = { 'pr', 'list', '--limit', tostring(config.options.gh.limit), '--json', 'number,title,author,isDraft,headRefName,reviewDecision,state' }
  vim.list_extend(args, f.args)
  api.json(root, args, function(err, list)
    if err then
      return util.err('gh pr list: ' .. err)
    end
    table.insert(list, 1, { new = true })
    for _, other in ipairs(FILTERS) do
      if other ~= f then
        list[#list + 1] = { filter = other }
      end
    end
    vim.ui.select(list, {
      prompt = ('Pull requests %s/%s: %s'):format(repo.owner, repo.name, f.desc),
      format_item = function(p)
        if p.new then
          return '✚ New pull request from the current branch'
        end
        if p.filter then
          return '⇢ ' .. p.filter.desc
        end
        local state = p.state ~= 'OPEN' and ('[' .. p.state:lower() .. '] ') or (p.isDraft and '[draft] ' or '')
        local decision = p.reviewDecision and p.reviewDecision ~= '' and ('  ' .. p.reviewDecision:lower():gsub('_', ' ')) or ''
        return ('#%d %s%s  @%s  %s%s'):format(p.number, state, p.title, p.author and p.author.login or '?', p.headRefName, decision)
      end,
    }, function(p)
      if not p then
        return
      end
      if p.new then
        return M.create(root, repo)
      end
      if p.filter then
        return M.list(p.filter.name)
      end
      require('gitvim.gh.issue').open(root, repo, p.number)
    end)
  end)
end

---@param root string
---@param base string
---@return string title, string body
local function draft_text(root, base)
  local subjects = util.lines(git.ok(root, { 'log', '--reverse', '--format=%s', base .. '..HEAD' }) or '')
  if #subjects == 1 then
    local body = git.ok(root, { 'log', '-1', '--format=%b' }) or ''
    return subjects[1], util.trim(body)
  end
  local branch = git.ok(root, { 'branch', '--show-current' }) or ''
  local items = vim.tbl_map(function(s)
    return '- ' .. s
  end, subjects)
  return (branch:gsub('[-_/]', ' ')), table.concat(items, '\n')
end

---@param root string
---@param done fun(ok: boolean)
local function ensure_pushed(root, done)
  local upstream = git.ok(root, { 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}' })
  local ahead = upstream and git.ok(root, { 'rev-list', '--count', '@{upstream}..HEAD' }) or nil
  if upstream and ahead == '0' then
    return done(true)
  end
  local msg = upstream and ('Push %s new commit(s) to %s?'):format(ahead, upstream) or 'The branch is not on GitHub yet. Push it?'
  if vim.fn.confirm(msg, '&Yes\n&No', 1) ~= 1 then
    return done(false)
  end
  util.notify 'Pushing…'
  util.spawn({ 'git', 'push', '-u', config.options.gh.remote, 'HEAD' }, { cwd = root }, function(r)
    if r.code ~= 0 then
      util.err('git push: ' .. util.trim(r.stderr))
      return done(false)
    end
    done(true)
  end)
end

--- Opens a buffer for a new pull request from the current branch; :w creates it.
---@param root string
---@param repo gitvim.Repo
function M.create(root, repo)
  local branch = git.ok(root, { 'branch', '--show-current' })
  if not branch or branch == '' then
    return util.err 'Not on a branch'
  end
  local default = git.default_branch(root)
  local base = default and default:gsub('^' .. vim.pesc(config.options.gh.remote) .. '/', '') or 'main'
  if branch == base then
    return util.err('You are on ' .. base .. '; create a branch first')
  end
  local title, body = draft_text(root, default or base)
  local buf = doc.buffer(('gitvim://github/%s/%s/new-pr/%s'):format(repo.owner, repo.name, branch))
  local info = ('New pull request %s → %s · :w creates it · first line of the description "draft" makes a draft'):format(branch, base)
  ---@type gitvim.Doc
  local d = {
    buf = buf,
    kind = 'pr',
    root = root,
    owner = repo.owner,
    name = repo.name,
    create = true,
    sections = {
      { key = 'title', kind = 'title', header = '', text = title, editable = true },
      { key = 'info', kind = 'info', header = info, text = '', editable = false },
      { key = 'body', kind = 'body', header = 'Description', text = body, editable = true },
    },
    marks = {},
    data = {},
    save = function(x, _, done)
      local texts = doc.texts(x) or {}
      if (texts.title or '') == '' then
        return done 'the title (first line) is empty'
      end
      local text = texts.body or ''
      local draft = text:match '^draft%s*\n' or text == 'draft'
      if draft then
        text = text:gsub('^draft%s*\n?', '')
      end
      ensure_pushed(root, function(ok)
        if not ok then
          return done 'the branch must be pushed first'
        end
        local args = { 'pr', 'create', '--title', texts.title, '--body-file', '-', '--base', base, '--head', branch }
        if draft then
          args[#args + 1] = '--draft'
        end
        api.run(root, args, function(err, out)
          if err then
            return done(err)
          end
          x.number = tonumber((out or ''):match '/pull/(%d+)')
          done(nil)
        end, { stdin = text })
      end)
    end,
    reload = function(x)
      if x.number then
        vim.bo[x.buf].modified = false
        local old = x.buf
        require('gitvim.gh.issue').open(root, repo, x.number)
        pcall(vim.api.nvim_buf_delete, old, { force = true })
      end
    end,
  }
  doc.attach(d)
  vim.api.nvim_win_set_buf(0, buf)
  doc.render(d)
  vim.bo[buf].modified = true
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
end

return M
