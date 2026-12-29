-- Minimal test helpers shared by tests/notes/t_*.lua.
local H = { passed = 0, failed = 0 }

function H.test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    H.passed = H.passed + 1
    io.write("  [PASS] " .. name .. "\n")
  else
    H.failed = H.failed + 1
    io.write("  [FAIL] " .. name .. ": " .. tostring(err) .. "\n")
  end
end

function H.eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s: expected %s, got %s", msg or "not equal",
      vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

--- Build a throwaway vault from `{ ["sub/a.md"] = "text", ... }` and return its
--- real path (macOS puts TMPDIR behind a symlink, which confinement checks see).
function H.vault(files)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  for rel, text in pairs(files) do
    local path = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local fd = assert(vim.uv.fs_open(path, "w", 420)) -- 0644
    assert(vim.uv.fs_write(fd, text, 0))
    assert(vim.uv.fs_close(fd))
  end
  return assert(vim.uv.fs_realpath(root))
end

return H
