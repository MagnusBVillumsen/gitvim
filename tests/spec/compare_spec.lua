local h = require 'tests.helpers'
local compare = require 'gitvim.compare'
local config = require 'gitvim.config'
local inline = require 'gitvim.view.inline'
local log = require 'gitvim.log'
local render = require 'gitvim.view.render'
local review = require 'gitvim.view.review'

---@return string dir, string c1, string c2
local function history()
  local dir = h.repo { ['a.lua'] = 'one\ntwo\n', ['gone.txt'] = 'bye\n' }
  local c1 = h.sh('git rev-parse HEAD', dir)
  h.write(dir, { ['a.lua'] = 'one\nTWO\n', ['new.txt'] = 'hi\n' })
  os.remove(dir .. '/gone.txt')
  h.sh('git add -A && git commit -q -m second', dir)
  local c2 = h.sh('git rev-parse HEAD', dir)
  return dir, c1, c2
end

---@param buf integer
---@return integer
local function adds(buf)
  local n = 0
  for _, m in ipairs(h.marks(buf, render.ns)) do
    if m[4].line_hl_group == 'GitvimAdd' then
      n = n + 1
    end
  end
  return n
end

describe('compare', function()
  before_each(function()
    h.reset()
    config.setup { diff = { interval = 0, syntax = false }, watch = { poll = 0 } }
  end)

  it('describes a commit with its changed files and line counts', function()
    local dir, _, c2 = history()
    local cmp = assert(compare.commit(dir, c2))
    eq(c2:sub(1, 7) .. ' second', cmp.label)
    local got = vim.tbl_map(function(c)
      return ('%s %s +%d -%d'):format(c.status, c.path, c.add, c.del)
    end, compare.changes(cmp))
    eq({ 'M a.lua +1 -1', 'D gone.txt +0 -1', 'A new.txt +1 -0' }, got)
  end)

  it('diffs the root commit against the empty tree', function()
    local dir = h.repo()
    local cmp = assert(compare.commit(dir, 'HEAD'))
    eq(require('gitvim.git').EMPTY_TREE, cmp.a)
    eq({}, compare.changes(cmp))
  end)

  it('covers commits and uncommitted work since the branch left main', function()
    local dir = h.repo { ['a.txt'] = 'a\n' }
    h.sh('git checkout -q -b feat', dir)
    h.write(dir, { ['b.txt'] = 'b\n' })
    h.sh('git add -A && git commit -q -m b', dir)
    h.write(dir, { ['c.txt'] = 'c\n' })
    local cmp = assert(compare.branch(dir))
    eq('since main', cmp.label)
    local paths = vim.tbl_map(function(c)
      return c.path
    end, compare.changes(cmp))
    eq({ 'b.txt', 'c.txt' }, paths)
  end)

  it('rejects unknown revisions', function()
    local dir = h.repo()
    local cmp, err = compare.new(dir, 'nope')
    eq(nil, cmp)
    ok(err:find 'nope')
  end)
end)

describe('review tab', function()
  before_each(function()
    h.reset()
    config.setup { diff = { interval = 0, syntax = false, view = 'inline' }, watch = { poll = 0 } }
  end)

  it('lists files in a panel and shows them inline or side by side', function()
    local dir, _, c2 = history()
    local r = review.open(assert(compare.commit(dir, c2)))
    eq(2, #vim.api.nvim_list_tabpages())
    eq(true, vim.t.gitvim_review)
    local panel = h.lines(r.panel)
    eq(c2:sub(1, 7) .. ' second', panel[1])
    ok(panel[4]:find('M a.lua', 1, true), panel[4])

    local buf = vim.api.nvim_get_current_buf()
    eq(('gitvim://%s/a.lua'):format(c2:sub(1, 8)), vim.api.nvim_buf_get_name(buf))
    eq(1, adds(buf))
    eq(2, vim.fn.line '.', 'starts at the first hunk')

    review.toggle_mode(r)
    eq('split', r.mode)
    ok(r.old_win and vim.api.nvim_win_is_valid(r.old_win))
    eq(true, vim.wo[r.old_win].diff)
    eq(0, adds(buf), 'split view leaves highlighting to diff mode')

    review.step(r, 1)
    eq(2, r.idx)
    ok(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(r.new_win)):find('deleted/gone.txt', 1, true))
    review.close(r)
    eq(1, #vim.api.nvim_list_tabpages())
  end)

  it('hides and shows removed lines', function()
    local dir, _, c2 = history()
    review.open(assert(compare.commit(dir, c2)))
    local buf = vim.api.nvim_get_current_buf()
    local function virt()
      for _, m in ipairs(h.marks(buf, render.ns)) do
        if m[4].virt_lines then
          return true
        end
      end
      return false
    end
    eq(true, virt())
    inline.toggle_old()
    eq(false, virt())
    inline.toggle_old()
    eq(true, virt())
  end)

  it('shows the working tree with real, editable files', function()
    local dir = h.repo { ['a.lua'] = 'a\n' }
    h.write(dir, { ['a.lua'] = 'a\nb\n' })
    review.open(h.cmp(dir))
    local buf = vim.api.nvim_get_current_buf()
    eq(dir .. '/a.lua', vim.api.nvim_buf_get_name(buf))
    eq(1, adds(buf))
  end)
end)

describe('log', function()
  before_each(function()
    h.reset()
    config.setup { diff = { interval = 0, syntax = false }, log = { graph = false }, watch = { poll = 0 } }
  end)

  it('lists commits and opens one', function()
    local dir, _, c2 = history()
    vim.cmd.cd(dir)
    log.open()
    local buf = vim.api.nvim_get_current_buf()
    eq('gitvim-log', vim.bo[buf].filetype)
    local lines = h.lines(buf)
    ok(lines[1]:find(c2:sub(1, 7), 1, true) and lines[1]:find('second', 1, true), lines[1])
    eq(3, #lines)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    log.actions.show(buf)
    eq(2, #vim.api.nvim_list_tabpages())
    eq(c2:sub(1, 7) .. ' second', review.get().cmp.label)
  end)

  it('marks two commits for a range covering both', function()
    local dir, c1, c2 = history()
    vim.cmd.cd(dir)
    log.open()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    log.actions.mark(buf)
    eq(c2, log.bufs[buf].mark)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    log.actions.mark(buf)
    local r = assert(review.get())
    eq(c1:sub(1, 7) .. '..' .. c2:sub(1, 7), r.cmp.label)
    local paths = vim.tbl_map(function(c)
      return c.path
    end, r.changes)
    eq({ 'a.lua', 'new.txt' }, paths, 'c1 itself added a.lua and gone.txt; gone.txt is deleted again by c2')
  end)
end)
