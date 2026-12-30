local T = require("helpers")
local text = require("rustim.notes.text")

T.test("lines drops leading UTF-8 BOM", function()
  T.eq(text.lines("\xef\xbb\xbfhello\nworld\n"), { "hello", "world" })
  T.eq(text.lines("\xef\xbb\xbf"), {})
  T.eq(text.lines("a\xef\xbb\xbfb\n"), { "a\xef\xbb\xbfb" })
end)

T.test("lines drops trailing CR from CRLF and EOF", function()
  T.eq(text.lines("a\r\nb\r\n"), { "a", "b" })
  T.eq(text.lines("a\r\nb"), { "a", "b" })
  T.eq(text.lines("a\r"), { "a" })
  T.eq(text.lines("a\r\r\n"), { "a\r" })
  T.eq(text.lines("\r\n"), { "" })
end)

T.test("lines keeps lone CR inside a line", function()
  T.eq(text.lines("a\rb\nc\rd\r\n"), { "a\rb", "c\rd" })
  T.eq(text.lines("a\rb"), { "a\rb" })
end)

T.test("lines returns empty table for empty data", function()
  T.eq(text.lines(""), {})
end)

T.test("lines omits phantom empty last element", function()
  T.eq(text.lines("a\nb\n"), { "a", "b" })
  T.eq(text.lines("a\nb"), { "a", "b" })
  T.eq(text.lines("a\n\n"), { "a", "" })
  T.eq(text.lines("\n"), { "" })
end)

T.test("fold lowercases non-ASCII characters", function()
  T.eq(text.fold("ÜÄ"), "üä")
  T.eq(text.fold("Hello World"), "hello world")
  T.eq(text.fold(""), "")
end)

T.test("read returns lines from regular files up to max_bytes", function()
  local root = T.vault({
    ["ok.md"] = "\xef\xbb\xbfone\r\ntwo\n",
    ["empty.md"] = "",
    ["exact.md"] = "12345",
  })
  local lines, err = text.read(root .. "/ok.md", 1024)
  T.eq(err, nil)
  T.eq(lines, { "one", "two" })

  lines, err = text.read(root .. "/exact.md", 5)
  T.eq(err, nil)
  T.eq(lines, { "12345" })

  lines, err = text.read(root .. "/empty.md", 0)
  T.eq(err, nil)
  T.eq(lines, {})
end)

T.test("read handles files larger than one read chunk", function()
  local long = string.rep("x", 70000)
  local root = T.vault({ ["long.md"] = long .. "\r\nend\n" })
  local lines, err = text.read(root .. "/long.md", 100000)
  T.eq(err, nil)
  T.eq(lines, { long, "end" })
end)

T.test("read refuses files over max_bytes", function()
  local root = T.vault({ ["big.md"] = "123456" })
  local lines, err = text.read(root .. "/big.md", 5)
  T.eq(lines, nil)
  T.eq(type(err), "string")

  local lines0, err0 = text.read(root .. "/big.md", 0)
  T.eq(lines0, nil)
  T.eq(type(err0), "string")
end)

T.test("read refuses directories and other non-regular files", function()
  local root = T.vault({ ["sub/a.md"] = "hi" })
  local lines, err = text.read(root .. "/sub", 1024)
  T.eq(lines, nil)
  T.eq(type(err), "string")

  if vim.fn.executable("mkfifo") == 1 then
    local fifo = root .. "/pipe"
    vim.fn.system({ "mkfifo", fifo })
    if vim.v.shell_error == 0 then
      local flines, ferr = text.read(fifo, 1024)
      T.eq(flines, nil)
      T.eq(type(ferr), "string")
    end
  end
end)

T.test("read fails on missing file", function()
  local root = T.vault({})
  local lines, err = text.read(root .. "/missing.md", 1024)
  T.eq(lines, nil)
  T.eq(type(err), "string")
end)

T.test("read_raw returns the untouched bytes and the file mode", function()
  local root = T.vault({ ["a.md"] = "\xef\xbb\xbfone\r\n" })
  local data, mode = text.read_raw(root .. "/a.md")
  T.eq(data, "\xef\xbb\xbfone\r\n")
  T.eq(type(mode), "number")
end)

T.test("read and read_raw refuse a symlink", function()
  local root = T.vault({ ["a.md"] = "secret" })
  assert(vim.uv.fs_symlink(root .. "/a.md", root .. "/link.md"))
  for _, read in ipairs({ text.read, text.read_raw }) do
    local data, err = read(root .. "/link.md")
    T.eq(data, nil)
    T.eq(type(err), "string")
  end
end)

-- One stray NUL byte in a heading must not drop the whole note from the index.
T.test("a NUL byte in a heading does not raise", function()
  local index = require("rustim.notes.index")
  local ix = index.new("/unused", "gfm")
  local ok, err = pcall(ix.set, ix, "a.md", { "# a\0b" })
  assert(ok, err)
end)

T.test("strip_cr drops one trailing CR per line and keeps the input", function()
  local lines = { "a\r", "b\r\r", "c", "\r", "" }
  T.eq(text.strip_cr(lines), { "a", "b\r", "c", "", "" })
  T.eq(lines[1], "a\r")
end)

T.test("read refuses a path that was swapped for a symlink after the check", function()
  local uv = vim.uv
  local root = T.vault({ ["n.md"] = "safe\n", ["outside"] = "outside\n" })
  local note, lstat = root .. "/n.md", uv.fs_lstat
  uv.fs_lstat = function(p)
    local st = lstat(p)
    if p == note then
      assert(os.remove(note))
      assert(uv.fs_symlink(root .. "/outside", note))
    end
    return st
  end
  local ok, lines = pcall(text.read, note)
  uv.fs_lstat = lstat
  assert(ok, lines)
  T.eq(lines, nil)
end)
