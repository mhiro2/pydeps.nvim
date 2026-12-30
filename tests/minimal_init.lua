local cwd = vim.fn.getcwd()
local mini_path = vim.env.MINI_PATH or (cwd .. "/deps/mini.nvim")
local treesitter_install_dir = vim.env.TREESITTER_INSTALL_DIR or (cwd .. "/deps/treesitter")

vim.opt.runtimepath:append(cwd)
vim.opt.runtimepath:append(mini_path)

if vim.fn.isdirectory(treesitter_install_dir) == 1 then
  vim.opt.runtimepath:append(treesitter_install_dir)
end

package.path = table.concat({
  cwd .. "/?.lua",
  cwd .. "/?/init.lua",
  package.path,
}, ";")

-- Keep index settings of the machine running the tests out of the results.
vim.env.UV_NO_CONFIG = "1"
for _, name in ipairs({ "CONFIG_FILE", "DEFAULT_INDEX", "INDEX", "INDEX_URL", "EXTRA_INDEX_URL", "FIND_LINKS" }) do
  vim.env["UV_" .. name] = nil
end

vim.opt.swapfile = false
vim.opt.writebackup = false
vim.opt.shortmess:append("W")

local MiniTest = require("mini.test")
MiniTest.setup({
  execute = {
    reporter = MiniTest.gen_reporter.stdout(),
  },
})
