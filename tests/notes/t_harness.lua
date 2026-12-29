local T = require("helpers")

T.test("vault() writes nested files under a real path", function()
  local root = T.vault({ ["sub/a.md"] = "hello\n" })
  T.eq(vim.fn.readfile(root .. "/sub/a.md"), { "hello" })
  T.eq(root, vim.uv.fs_realpath(root))
end)

T.test("state is private to the test run", function()
  local state = vim.fn.stdpath("state")
  T.eq(vim.startswith(state, vim.uv.os_homedir() .. "/.local/state"), false, state)
end)
