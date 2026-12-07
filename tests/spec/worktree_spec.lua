local h = require 'tests.helpers'
local config = require 'gitvim.config'
local worktree = require 'gitvim.worktree'

---@return string base, string proj, string feat, string other
local function layout()
  local base = vim.fn.tempname()
  vim.fn.mkdir(base .. '/dev', 'p')
  base = assert(vim.uv.fs_realpath(base)) .. '/dev'
  local proj = base .. '/proj'
  vim.fn.mkdir(proj, 'p')
  h.sh('git init -q && git commit -q --allow-empty -m init && echo worktrees/ >> .git/info/exclude', proj)
  local feat = proj .. '/worktrees/proj-feat'
  h.sh('git worktree add -q -b feat ' .. feat, proj)
  local other = base .. '/nested/other'
  vim.fn.mkdir(other, 'p')
  h.sh('git init -q && git commit -q --allow-empty -m init', other)
  return base, proj, feat, other
end

describe('worktree', function()
  before_each(function()
    h.reset()
    config.setup { diff = { interval = 0 }, watch = { poll = 0 } }
    worktree.invalidate()
  end)

  it('finds every worktree below a directory, grouped by repository', function()
    local base, proj, feat, other = layout()
    local trees = worktree.discover(base)
    local got = vim.tbl_map(function(t)
      return { t.repo, t.name, t.main, t.path, t.branch }
    end, trees)
    eq({
      { 'other', 'other', true, other, 'main' },
      { 'proj', 'proj', true, proj, 'main' },
      { 'proj', 'proj-feat', false, feat, 'feat' },
    }, got)
    ok(worktree.format(trees[3]):find('proj › proj-feat  [feat]', 1, true), worktree.format(trees[3]))
  end)

  it('lists a submodule by its checkout, not its gitdir', function()
    local base, proj = layout()
    local lib = base .. '/lib'
    vim.fn.mkdir(lib, 'p')
    h.sh('git init -q && git commit -q --allow-empty -m init', lib)
    h.sh('git -c protocol.file.allow=always submodule add -q ' .. lib .. ' sub && git commit -q -m sub', proj)
    local paths = vim.tbl_map(function(t)
      return t.path
    end, worktree.discover(proj))
    ok(vim.tbl_contains(paths, proj .. '/sub'), vim.inspect(paths))
    for _, p in ipairs(paths) do
      ok(not p:find('/.git/', 1, true), p)
    end
  end)

  it('fills dirty and ahead counts', function()
    local base, _, feat = layout()
    h.write(feat, { ['x.txt'] = 'x' })
    local trees = worktree.discover(base)
    local done = false
    worktree.status(trees, function()
      done = true
    end)
    h.wait_for(function()
      return done
    end)
    eq(1, trees[3].dirty)
    eq(0, trees[2].dirty)
  end)

  it('switches per tab and shows the worktree in statusline and tabline', function()
    local _, proj, feat = layout()
    h.write(proj, { ['a.txt'] = 'main\n' })
    h.write(feat, { ['a.txt'] = 'feat\n' })
    vim.cmd.cd(proj)
    vim.cmd.edit(proj .. '/a.txt')
    eq('proj', worktree.statusline { icon = '' })

    worktree.switch(feat)
    eq(2, #vim.api.nvim_list_tabpages())
    eq(feat .. '/a.txt', vim.api.nvim_buf_get_name(0))
    eq('proj › proj-feat', worktree.statusline { icon = '' })
    local line = worktree.tabline()
    ok(line:find(' 1 proj ', 1, true) and line:find(' 2 proj-feat ', 1, true), line)

    vim.cmd 'tabprevious'
    eq('proj', worktree.statusline { icon = '' })
    worktree.switch(feat)
    eq(2, #vim.api.nvim_list_tabpages(), 'reuses the tab already on the worktree')
    eq(2, vim.fn.tabpagenr())
  end)

  it('picks a worktree from the list', function()
    local base, _, feat = layout()
    vim.cmd.cd(base)
    h.select(function(t)
      return t.name == 'proj-feat'
    end)
    worktree.pick(base)
    h.wait_for(function()
      return vim.fn.getcwd() == feat
    end, function()
      return vim.fn.getcwd()
    end)
  end)
end)
