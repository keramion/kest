-- Loads every tests/notes/t_*.lua (or only t_<name>.lua when a name is given)
-- and exits non-zero on any failure. Started through run.sh, which isolates it.
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local root = vim.fn.fnamemodify(here, ":h:h")
vim.opt.rtp:prepend(root)
-- Neovim's own Markdown ftplugin starts treesitter and raises when no parser is
-- installed, as under --clean. The plugin does not depend on parsers, so tests
-- run without ftplugins.
vim.cmd("filetype plugin indent off")
package.path = here .. "/?.lua;" .. package.path

local T = require("helpers")
local only = arg and arg[1]

local files = {}
for name, kind in vim.fs.dir(here) do
  local module = name:match("^t_(.+)%.lua$")
  if kind == "file" and module and (not only or module == only) then
    files[#files + 1] = name
  end
end
table.sort(files)

-- A filter that matches nothing must not look like a passing run.
if #files == 0 then
  io.write("no test file matches " .. tostring(only) .. "\n")
  os.exit(1)
end

for _, name in ipairs(files) do
  io.write("== " .. name .. "\n")
  local ok, err = pcall(dofile, here .. "/" .. name)
  if not ok then
    T.test(name .. " loads", function() error(err, 0) end)
  end
end

io.write(string.format("\n%d passed, %d failed\n", T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
