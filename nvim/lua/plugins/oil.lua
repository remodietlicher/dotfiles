-- S3 browser: oil.nvim's S3 adapter, read-only by default.
--
-- oil shows a bucket prefix as a buffer; <CR> descends into a prefix or opens an
-- object. It shells out to the `aws` CLI, so it uses whatever profile and
-- credentials that has (AWS_PROFILE etc. from ~/.zshrc.local; nothing here).
--
-- oil is only used for S3 here: default_file_explorer = false keeps it from
-- taking over directory buffers from snacks' explorer.
--
-- Usage:
--   :S3                 list buckets
--   :S3 bucket/prefix   open a bucket or prefix (a trailing / is added)
--   :S3Write            toggle writes (rename/delete/create/upload) on and off
--   -, _                parent dir / cwd; g? shows oil's keymaps
--
-- Read-only mode patches the adapter, not just the buffer: listings are
-- nomodifiable (oil asks adapter.is_modifiable on every render), object
-- buffers are 'readonly', and perform_action/write_file refuse, so not even
-- :w! or a stale modified buffer reaches `aws s3 rm/mv/cp`.

vim.g.oil_s3_readonly = true

-- oil registers the adapter as oil-sss:// on nvim < 0.12 (no digits in schemes).
local scheme = vim.fn.has("nvim-0.12") == 1 and "oil-s3://" or "oil-sss://"

local function patch_s3_adapter()
  local s3 = require("oil.adapters.s3")
  if s3._readonly_patched then
    return
  end
  s3._readonly_patched = true

  local is_modifiable, perform_action = s3.is_modifiable, s3.perform_action
  local read_file, write_file = s3.read_file, s3.write_file
  local refused = "S3 is read-only (:S3Write to allow writes)"

  s3.is_modifiable = function(bufnr)
    return not vim.g.oil_s3_readonly and is_modifiable(bufnr)
  end
  s3.perform_action = function(action, cb)
    if vim.g.oil_s3_readonly then
      return cb(refused)
    end
    return perform_action(action, cb)
  end
  s3.read_file = function(bufnr)
    read_file(bufnr)
    vim.bo[bufnr].readonly = vim.g.oil_s3_readonly
  end
  s3.write_file = function(bufnr)
    if vim.g.oil_s3_readonly then
      vim.notify(refused, vim.log.levels.ERROR)
      return
    end
    return write_file(bufnr)
  end
end

return {
  {
    "stevearc/oil.nvim",
    cmd = { "Oil", "S3", "S3Write" },
    opts = {
      default_file_explorer = false,
      -- Always show the confirmation popup, also once writes are on.
      skip_confirm_for_simple_edits = false,
    },
    config = function(_, opts)
      require("oil").setup(opts)
      patch_s3_adapter()

      vim.api.nvim_create_user_command("S3", function(cmd)
        local path = cmd.args
        if path ~= "" and not vim.endswith(path, "/") then
          path = path .. "/"
        end
        vim.cmd.edit(scheme .. path)
      end, { nargs = "?", desc = "Browse S3 (oil)" })

      vim.api.nvim_create_user_command("S3Write", function()
        vim.g.oil_s3_readonly = not vim.g.oil_s3_readonly
        vim.notify("S3 " .. (vim.g.oil_s3_readonly and "read-only" or "WRITABLE"), vim.log.levels.WARN)
        -- Update open S3 buffers so 'modifiable'/'readonly' follow the toggle.
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
          if vim.api.nvim_buf_is_loaded(buf) and vim.startswith(vim.api.nvim_buf_get_name(buf), scheme) then
            if vim.endswith(vim.api.nvim_buf_get_name(buf), "/") then
              vim.bo[buf].modifiable = not vim.g.oil_s3_readonly
            else
              vim.bo[buf].readonly = vim.g.oil_s3_readonly
            end
          end
        end
      end, { desc = "Toggle S3 writes (oil)" })
    end,
  },
}
