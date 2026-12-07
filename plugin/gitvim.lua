if vim.g.loaded_gitvim then
  return
end
vim.g.loaded_gitvim = true

vim.api.nvim_create_user_command('Gitvim', function(opts)
  require('gitvim').command(opts)
end, {
  nargs = '*',
  bang = true,
  range = true,
  complete = function(lead, line)
    return require('gitvim').complete(lead, line)
  end,
  desc = 'gitvim: worktrees, commits, diffs and GitHub',
})
