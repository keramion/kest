local T = require("helpers")
local index = require("rustim.notes.index")

local uv = vim.uv

local function note_with_alias(alias)
  return { "---", "aliases: [" .. alias .. "]", "---", "# Title" }
end

local function write(path, data)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, data, 0))
  assert(uv.fs_close(fd))
end

T.test("new starts empty", function()
  local ix = index.new("/vault", "obsidian")
  T.eq(ix.root, "/vault")
  T.eq(ix.flavor, "obsidian")
  T.eq({ ix.docs, ix.other, ix.by_name, ix.by_alias, ix.stats, ix.dirty }, { {}, {}, {}, {}, {}, {} })
  T.eq(ix.skipped, 0)
  T.eq(ix.ready, false)
  T.eq(index.MAX_FILES, 20000)
  T.eq(index.MAX_BYTES, 2 * 1024 * 1024)
end)

T.test("set twice leaves no stale by_name or by_alias entry", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/Note.md", note_with_alias("Old"))
  ix:set("sub/Note.md", note_with_alias("New, new"))
  T.eq(ix.by_name, { note = { "sub/Note.md" } })
  T.eq(ix.by_alias, { new = { "sub/Note.md" } })
  T.eq(ix.docs["sub/Note.md"].headings[1].text, "Title")
end)

T.test("set parses with the flavor of the index", function()
  local obsidian, gfm = index.new("/vault", "obsidian"), index.new("/vault", "gfm")
  obsidian:set("a.md", { "[[b]]" })
  gfm:set("a.md", { "[[b]]" })
  T.eq(#obsidian.docs["a.md"].links, 1)
  T.eq(#gfm.docs["a.md"].links, 0)
end)

T.test("set tracks unsaved text in dirty", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a.md", { "x" }, { dirty = true })
  T.eq(ix.dirty, { ["a.md"] = true })
  ix:set("a.md", { "x" })
  T.eq(ix.dirty, {})
end)

T.test("shared names are sorted and survive removing one owner", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("z/Same.md", note_with_alias("x"))
  ix:set("a/same.md", note_with_alias("X"))
  ix:set("m/SAME.md", note_with_alias("x"))
  T.eq(ix.by_name.same, { "a/same.md", "m/SAME.md", "z/Same.md" })
  T.eq(ix.by_alias.x, { "a/same.md", "m/SAME.md", "z/Same.md" })
  ix:remove("m/SAME.md")
  T.eq(ix.by_name.same, { "a/same.md", "z/Same.md" })
  T.eq(ix.by_alias.x, { "a/same.md", "z/Same.md" })
end)

T.test("add_other maps the basename with extension once", function()
  local ix = index.new("/vault", "obsidian")
  ix:add_other("img/Photo.PNG")
  ix:add_other("img/Photo.PNG")
  T.eq(ix.other, { ["img/Photo.PNG"] = true })
  T.eq(ix.by_name, { ["photo.png"] = { "img/Photo.PNG" } })
  T.eq(ix.docs, {})
end)

T.test("remove cleans maps", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a.md", note_with_alias("al"), { dirty = true })
  ix:add_other("p.png")
  ix.stats["a.md"] = { mtime = { sec = 0, nsec = 0 }, size = 1 }
  ix:remove("a.md")
  ix:remove("p.png")
  ix:remove("never-there.md")
  T.eq({ ix.docs, ix.other, ix.by_name, ix.by_alias, ix.stats, ix.dirty }, { {}, {}, {}, {}, {}, {} })
end)

T.test("unicode basename is folded", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("Ärger ÉCOLE.md", note_with_alias("Über"))
  T.eq(ix.by_name, { ["ärger école"] = { "Ärger ÉCOLE.md" } })
  T.eq(ix.by_alias, { ["über"] = { "Ärger ÉCOLE.md" } })
end)

T.test("reload reads the file, sets stats and clears dirty", function()
  local root = T.vault({ ["sub/a.md"] = "# Disk\n" })
  local ix = index.new(root, "obsidian")
  ix:set("sub/a.md", { "# Buffer" }, { dirty = true })
  ix:reload("sub/a.md")
  T.eq(ix.docs["sub/a.md"].headings[1].text, "Disk")
  T.eq(ix.dirty, {})
  local st = assert(uv.fs_stat(root .. "/sub/a.md"))
  T.eq(ix.stats["sub/a.md"], { mtime = st.mtime, size = st.size })
end)

T.test("reload removes a missing file", function()
  local root = T.vault({ ["a.md"] = "---\naliases: al\n---\n" })
  local ix = index.new(root, "obsidian")
  ix:reload("a.md")
  assert(uv.fs_unlink(root .. "/a.md"))
  ix:reload("a.md")
  T.eq({ ix.docs, ix.by_name, ix.by_alias, ix.stats }, { {}, {}, {}, {} })
end)

T.test("reload adds other files without parsing them", function()
  local root = T.vault({ ["p.png"] = "[[x]]" })
  local ix = index.new(root, "obsidian")
  ix:reload("p.png")
  T.eq(ix.other, { ["p.png"] = true })
  T.eq(ix.docs, {})
  T.eq(ix.stats["p.png"].size, 5)
end)

T.test("reload never follows a symlink or leaves the root", function()
  local outside = T.vault({ ["secret.md"] = "# Secret" })
  local root = T.vault({ ["real/a.md"] = "# A" })
  assert(uv.fs_symlink(outside .. "/secret.md", root .. "/out.md"))
  assert(uv.fs_symlink(root .. "/real/a.md", root .. "/in.md"))
  assert(uv.fs_symlink(root .. "/real", root .. "/linked"))
  local ix = index.new(root, "obsidian")
  for _, rel in ipairs({ "out.md", "in.md", "linked/a.md", "../" .. vim.fs.basename(outside) .. "/secret.md" }) do
    ix:reload(rel)
  end
  T.eq({ ix.docs, ix.other, ix.by_name, ix.stats }, { {}, {}, {}, {} })
end)

T.test("oversized file is counted in skipped once and not indexed", function()
  local root = T.vault({ ["big.md"] = "small" })
  local ix = index.new(root, "obsidian")
  ix:reload("big.md")
  write(root .. "/big.md", string.rep("a", index.MAX_BYTES + 1))
  ix:reload("big.md")
  ix:reload("big.md")
  T.eq(ix.skipped, 1)
  T.eq({ ix.docs, ix.by_name, ix.stats }, { {}, {}, {} })
  write(root .. "/big.md", "small")
  ix:reload("big.md")
  T.eq(ix.skipped, 0)
  T.eq(ix.by_name, { big = { "big.md" } })
  write(root .. "/big.md", string.rep("a", index.MAX_BYTES + 1))
  ix:reload("big.md")
  assert(uv.fs_unlink(root .. "/big.md"))
  ix:reload("big.md")
  T.eq(ix.skipped, 0)
end)

T.test("reload leaves files in skipped folders out of the index", function()
  local root = T.vault({ [".obsidian/a.md"] = "# a", ["x/.trash/b.md"] = "# b", ["target.md"] = "# t" })
  local ix = require("rustim.notes.index").new(vim.uv.fs_realpath(root), "obsidian")
  for _, rel in ipairs({ ".obsidian/a.md", "x/.trash/b.md", "target.md" }) do
    ix:reload(rel)
  end
  T.eq(vim.tbl_keys(ix.docs), { "target.md" })
end)

-- Runs a build to completion and returns how often its callback fired. The extra
-- wait gives a second, wrong call the chance to arrive.
local function build(ix)
  local calls, got = 0, nil
  ix:build(function(built)
    calls, got = calls + 1, built
  end)
  T.eq(calls, 0, "callback must be asynchronous")
  T.eq(vim.wait(20000, function() return calls > 0 end), true, "build finished")
  vim.wait(50)
  T.eq(got == ix, true, "callback argument")
  return calls
end

local function many_notes(count)
  local files = {}
  for i = 1, count do
    files[("d%d/n%d.md"):format(i % 20, i)] = "# Note\n[[n1]] #tag\n"
  end
  return T.vault(files)
end

T.test("build indexes a vault and calls back once", function()
  local root = T.vault({
    ["a.md"] = "---\naliases: al\n---\n",
    ["sub/b.md"] = "# B",
    ["p.png"] = "x",
    [".obsidian/c.md"] = "# hidden",
  })
  local ix = index.new(root, "obsidian")
  T.eq(build(ix), 1)
  T.eq(ix.ready, true)
  T.eq(ix.skipped, 0)
  local notes = vim.tbl_keys(ix.docs)
  table.sort(notes)
  T.eq(notes, { "a.md", "sub/b.md" })
  T.eq(ix.other, { ["p.png"] = true })
  T.eq(ix.by_alias, { al = { "a.md" } })
  T.eq(ix.stats["sub/b.md"].size, 3)
end)

T.test("build of an empty vault still calls back", function()
  local ix = index.new(T.vault({}), "obsidian")
  T.eq(build(ix), 1)
  T.eq(ix.ready, true)
end)

T.test("build counts files beyond MAX_FILES in skipped", function()
  local root = T.vault({ ["a.md"] = "", ["b.md"] = "", ["c.md"] = "", ["d.png"] = "", ["e.png"] = "" })
  local ix = index.new(root, "obsidian")
  local max = index.MAX_FILES
  index.MAX_FILES = 2
  local ok, err = pcall(build, ix)
  index.MAX_FILES = max
  assert(ok, err)
  T.eq(ix.skipped, 3)
  T.eq(vim.tbl_count(ix.docs) + vim.tbl_count(ix.other), 2)
end)

T.test("a file that fails to index is skipped and the build still ends", function()
  local root = T.vault({ ["a.md"] = "", ["bad.md"] = "", ["c.md"] = "" })
  local ix = index.new(root, "obsidian")
  local set = ix.set
  ix.set = function(self, rel, ...)
    assert(rel ~= "bad.md", "boom")
    return set(self, rel, ...)
  end
  T.eq(build(ix), 1)
  T.eq(ix.skipped, 1)
  T.eq(vim.tbl_count(ix.docs), 2)
  ix.set = nil
  ix:reload("bad.md")
  T.eq(ix.skipped, 0)
end)

T.test("a second timer keeps ticking during a 2000-file build", function()
  local ix = index.new(many_notes(2000), "obsidian")
  local ticks, done = 0, false
  local ticker = assert(uv.new_timer())
  ticker:start(1, 1, function()
    -- Only ticks between the first and the last file say anything about slicing.
    if next(ix.docs) and not ix.ready then
      ticks = ticks + 1
    end
  end)
  ix:build(function() done = true end)
  local finished = vim.wait(20000, function() return done end)
  ticker:stop()
  ticker:close()
  T.eq(finished, true)
  T.eq(vim.tbl_count(ix.docs), 2000)
  assert(ticks >= 3, "ticks during build: " .. ticks)
end)

T.test("close before the listing arrives cancels the build", function()
  local ix = index.new(many_notes(10), "obsidian")
  local called = false
  ix:build(function() called = true end)
  ix:close()
  vim.wait(500)
  T.eq({ called, ix.ready, ix.docs }, { false, false, {} })
end)

T.test("close stops a running build", function()
  local ix = index.new(many_notes(2000), "obsidian")
  local called = false
  ix:build(function() called = true end)
  T.eq(vim.wait(20000, function() return next(ix.docs) ~= nil end, 1), true)
  ix:close()
  local count = vim.tbl_count(ix.docs)
  assert(count < 2000, "build ended before close")
  vim.wait(300)
  T.eq({ called, ix.ready, vim.tbl_count(ix.docs) }, { false, false, count })
  ix:close()
end)

T.test("build keeps unsaved buffer text", function()
  local root = vim.uv.fs_realpath(T.vault({ ["a.md"] = "# disk" }))
  local ix = require("rustim.notes.index").new(root, "obsidian")
  ix:set("a.md", { "# unsaved" }, { dirty = true })
  local done = false
  ix:build(function()
    done = true
  end)
  vim.wait(2000, function()
    return done
  end)
  T.eq(done, true)
  T.eq(ix.docs["a.md"].headings[1].text, "unsaved")
end)
