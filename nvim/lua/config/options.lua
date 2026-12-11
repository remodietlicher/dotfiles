-- Options are automatically loaded before lazy.nvim startup
-- Default options that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/options.lua
-- Add any additional options here

-- Disable format-on-save. Formatting still runs on demand via keymaps
-- (<leader>cf and the custom <leader>af). Toggle live with <leader>uf
-- (buffer) or <leader>uF (global).
vim.g.autoformat = false

-- LazyVim's "root" (<leader>ff, <leader>sg, <leader>/, <leader>e, ...) is the
-- working directory, not the current file's LSP or .git root.
vim.g.root_spec = { "cwd" }
