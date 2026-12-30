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

local function refresh(ix)
  local calls = 0
  ix:refresh(function(got)
    assert(got == ix, "callback argument")
    calls = calls + 1
  end)
  T.eq(calls, 0, "callback must be asynchronous")
  T.eq(vim.wait(20000, function() return calls > 0 end), true, "refresh finished")
  vim.wait(50)
  T.eq(calls, 1)
end

-- Records which files are reloaded from now on.
local function spy_reload(ix)
  local seen, reload = {}, ix.reload
  ix.reload = function(self, rel)
    seen[#seen + 1] = rel
    return reload(self, rel)
  end
  return seen
end

local function built(files)
  local root = T.vault(files)
  local ix = index.new(root, "obsidian")
  build(ix)
  return ix, root
end

local function note_names(ix)
  local notes = vim.tbl_keys(ix.docs)
  table.sort(notes)
  return notes
end

local function with_max_files(max, fn)
  local old = index.MAX_FILES
  index.MAX_FILES = max
  local ok, err = pcall(fn)
  index.MAX_FILES = old
  assert(ok, err)
end

-- Stands in for vault.list so that a listing can be partial on demand.
local function with_list(md, other, partial, fn)
  local vault = require("rustim.notes.vault")
  local list = vault.list
  vault.list = function(_, cb)
    vim.schedule(function()
      cb(vim.list_slice(md), vim.list_slice(other), partial)
    end)
  end
  local ok, err = pcall(fn)
  vault.list = list
  assert(ok, err)
end

T.test("build leaves out AppleDouble files and does not count them toward MAX_FILES", function()
  with_max_files(1, function()
    local ix = built({ ["Note.md"] = "# Note", ["._Note.md"] = "x", ["sub/._Other.md"] = "x", ["._dir/a.md"] = "x" })
    T.eq(note_names(ix), { "Note.md" })
    T.eq(ix.other, {})
    T.eq(ix.skipped, 0)
  end)
end)

T.test("refresh leaves out AppleDouble files and does not count them toward MAX_FILES", function()
  with_max_files(1, function()
    local ix, root = built({ ["Note.md"] = "# Note" })
    vim.fn.mkdir(root .. "/sub", "p")
    write(root .. "/._Note.md", "x")
    write(root .. "/sub/._Other.md", "x")
    refresh(ix)
    T.eq(note_names(ix), { "Note.md" })
    T.eq(ix.other, {})
    T.eq(ix.skipped, 0)
  end)
end)

-- The per-file check must hold even if a listing or a caller names the file.
T.test("refresh and reload refuse AppleDouble files named directly", function()
  local ix = built({ ["Note.md"] = "# Note", ["._Note.md"] = "x", ["sub/._Other.md"] = "x" })
  with_list({ "._Note.md", "Note.md", "sub/._Other.md" }, {}, false, function()
    refresh(ix)
  end)
  ix:reload("._Note.md")
  ix:reload("sub/._Other.md")
  T.eq(note_names(ix), { "Note.md" })
  T.eq({ ix.stats["._Note.md"], ix.stats["sub/._Other.md"] }, {})
  T.eq(ix.skipped, 0)
end)

T.test("refresh does not re-read unchanged files", function()
  local ix = built({ ["a.md"] = "# A", ["sub/b.md"] = "# B", ["p.png"] = "x" })
  local seen = spy_reload(ix)
  refresh(ix)
  T.eq(seen, {})
  T.eq(vim.tbl_count(ix.docs), 2)
  T.eq(ix.other, { ["p.png"] = true })
end)

T.test("refresh reloads a file whose size, seconds or nanoseconds changed", function()
  local ix, root = built({ ["size.md"] = "# a", ["sec.md"] = "# a", ["nsec.md"] = "# a", ["same.md"] = "# a" })
  -- A known baseline, so that each file below differs in exactly one respect.
  for rel in pairs(ix.stats) do
    assert(uv.fs_utime(root .. "/" .. rel, 1000, 1000))
    ix:reload(rel)
  end
  for rel, change in pairs({
    ["size.md"] = { "# longer", 1000 },
    ["sec.md"] = { "# b", 1005 },
    ["nsec.md"] = { "# c", 1000.5 },
  }) do
    write(root .. "/" .. rel, change[1])
    assert(uv.fs_utime(root .. "/" .. rel, change[2], change[2]))
  end
  local seen = spy_reload(ix)
  refresh(ix)
  table.sort(seen)
  T.eq(seen, { "nsec.md", "sec.md", "size.md" })
  T.eq(ix.docs["size.md"].headings[1].text, "longer")
  T.eq(ix.docs["sec.md"].headings[1].text, "b")
  T.eq(ix.docs["nsec.md"].headings[1].text, "c")
end)

T.test("refresh adds new files and removes gone ones", function()
  local ix, root = built({ ["gone.md"] = "---\naliases: al\n---\n", ["gone.png"] = "x", ["keep.md"] = "" })
  assert(uv.fs_unlink(root .. "/gone.md"))
  assert(uv.fs_unlink(root .. "/gone.png"))
  write(root .. "/new.md", "# New")
  write(root .. "/new.png", "x")
  refresh(ix)
  T.eq(note_names(ix), { "keep.md", "new.md" })
  T.eq(ix.other, { ["new.png"] = true })
  T.eq(ix.by_alias, {})
  T.eq({ ix.by_name.gone, ix.by_name["gone.png"] }, {})
  T.eq(ix.stats["gone.md"], nil)
end)

T.test("refresh leaves dirty entries alone", function()
  local ix, root = built({ ["changed.md"] = "# disk", ["gone.md"] = "# disk" })
  for _, rel in ipairs({ "changed.md", "gone.md", "fresh.md" }) do
    ix:set(rel, { "# unsaved" }, { dirty = true })
  end
  write(root .. "/changed.md", "# changed on disk")
  assert(uv.fs_unlink(root .. "/gone.md"))
  refresh(ix)
  for _, rel in ipairs({ "changed.md", "gone.md", "fresh.md" }) do
    T.eq(ix.docs[rel].headings[1].text, "unsaved", rel)
    T.eq(ix.dirty[rel], true, rel)
  end
end)

T.test("refresh removes nothing after a partial listing", function()
  local ix, root = built({ ["a.md"] = "# a", ["b.md"] = "# b", ["p.png"] = "x" })
  write(root .. "/new.md", "# new")
  write(root .. "/a.md", "# changed")
  with_list({ "a.md", "new.md" }, {}, true, function()
    refresh(ix)
  end)
  T.eq(note_names(ix), { "a.md", "b.md", "new.md" })
  T.eq(ix.other, { ["p.png"] = true })
  T.eq(ix.docs["a.md"].headings[1].text, "changed")
end)

T.test("refresh counts an oversized file once and forgets it when gone", function()
  local ix, root = built({ ["big.md"] = string.rep("a", index.MAX_BYTES + 1), ["a.md"] = "" })
  T.eq(ix.skipped, 1)
  refresh(ix)
  refresh(ix)
  T.eq(ix.skipped, 1)
  assert(uv.fs_unlink(root .. "/big.md"))
  refresh(ix)
  T.eq(ix.skipped, 0)
end)

T.test("refresh counts files beyond MAX_FILES once and follows the cap", function()
  with_max_files(2, function()
    local ix, root = built({ ["b.md"] = "", ["c.md"] = "", ["d.md"] = "" })
    T.eq(ix.skipped, 1)
    refresh(ix)
    refresh(ix)
    T.eq(ix.skipped, 1)
    write(root .. "/a.md", "")
    refresh(ix)
    T.eq(note_names(ix), { "a.md", "b.md" })
    T.eq(ix.skipped, 2)
    assert(uv.fs_unlink(root .. "/a.md"))
    assert(uv.fs_unlink(root .. "/b.md"))
    refresh(ix)
    T.eq(ix.skipped, 0)
    T.eq(note_names(ix), { "c.md", "d.md" })
  end)
end)

T.test("a second build does not count files beyond MAX_FILES again", function()
  with_max_files(1, function()
    local ix = built({ ["a.md"] = "", ["b.md"] = "" })
    build(ix)
    T.eq(ix.skipped, 1)
  end)
end)

T.test("refresh during a build finishes the index and still calls back the build", function()
  local ix = index.new(many_notes(50), "obsidian")
  local order = {}
  ix:build(function() order[#order + 1] = "build" end)
  ix:refresh(function() order[#order + 1] = "refresh" end)
  T.eq(vim.wait(20000, function() return #order >= 2 end), true, "both finished")
  vim.wait(50)
  T.eq(order, { "build", "refresh" })
  T.eq(ix.ready, true)
  T.eq(vim.tbl_count(ix.docs), 50)
end)

T.test("close cancels a refresh", function()
  local ix, root = built({ ["a.md"] = "" })
  write(root .. "/b.md", "")
  local called = false
  ix:refresh(function() called = true end)
  ix:close()
  vim.wait(500)
  T.eq({ called, vim.tbl_count(ix.docs) }, { false, 1 })
end)

local function with_home(home, fn)
  local old_home = vim.env.HOME
  vim.env.HOME = home
  local ok, err = pcall(fn)
  vim.env.HOME = old_home
  assert(ok, err)
end

-- Security invariant: $HOME and / must never be indexed, even through a direct reload.
T.test("index.reload refuses to index files inside HOME or /", function()
  local fake_home = T.vault({ ["secret.md"] = "# Secret\n" })
  local ix_home = index.new(fake_home, "obsidian")
  with_home(fake_home, function()
    ix_home:reload("secret.md")
  end)
  T.eq(ix_home.docs["secret.md"], nil, "file inside $HOME must not be indexed")

  local ix_root = index.new("/", "obsidian")
  ix_root:reload("etc/hosts")
  T.eq(ix_root.other["etc/hosts"], nil, "file inside / must not be indexed")
end)

T.test("build and refresh index nothing when the root is HOME", function()
  local fake_home = T.vault({ ["secret.md"] = "# Secret\n" })
  local ix = index.new(fake_home, "obsidian")
  with_home(fake_home, function()
    local done = 0
    local function finished()
      done = done + 1
    end
    ix:build(finished)
    assert(vim.wait(2000, function()
      return done == 1
    end), "build did not finish")
    ix:refresh(finished)
    assert(vim.wait(2000, function()
      return done == 2
    end), "refresh did not finish")
  end)
  T.eq(ix.docs, {})
end)

T.test("reload rechecks HOME exclusion even after a build succeeded", function()
  local root = T.vault({ ["a.md"] = "# Before\n" })
  local ix = index.new(root, "obsidian")
  T.eq(build(ix), 1)
  T.eq(ix.docs["a.md"].headings[1].text, "Before")
  write(root .. "/a.md", "# After\n")
  with_home(root, function()
    ix:reload("a.md")
  end)
  T.eq(ix.docs["a.md"], nil)
end)

T.test("a note with a line over MAX_LINE is counted in skipped once", function()
  local inline = require("rustim.notes.inline")
  local long = string.rep("x", inline.MAX_LINE + 1)
  local ix, root = built({ ["long.md"] = long .. "\n[[other]]\n", ["other.md"] = "b\n" })
  T.eq(ix.skipped, 1)
  T.eq(ix.docs["long.md"] ~= nil, true)
  T.eq(#ix.docs["long.md"].links, 1)

  ix:reload("long.md")
  T.eq(ix.skipped, 1)

  write(root .. "/long.md", "short\n")
  ix:reload("long.md")
  T.eq(ix.skipped, 0)

  write(root .. "/long.md", long .. "\n")
  ix:reload("long.md")
  T.eq(ix.skipped, 1)

  write(root .. "/long.md", string.rep("a", index.MAX_BYTES + 1))
  ix:reload("long.md")
  T.eq(ix.skipped, 1)

  assert(uv.fs_unlink(root .. "/long.md"))
  ix:reload("long.md")
  T.eq(ix.skipped, 0)
end)

T.test("rename updates a wikilink on a line longer than 4096 bytes (A1)", function()
  local root = T.vault({
    ["a.md"] = string.rep("word ", 900) .. "[[b]]\n",
    ["b.md"] = "b\n",
  })
  local ix = index.new(root, "obsidian")
  T.eq(build(ix), 1)
  local R = require("rustim.notes.rename")
  local res = R.apply(ix, assert(R.plan(ix, { kind = "note", from = "b.md", to = "c.md" })))
  T.eq(res.failed, {})
  local content = io.open(root .. "/a.md"):read("*a")
  T.eq(content:find("[[b]]", 1, true), nil)
  T.eq(content:find("[[c]]", 1, true) ~= nil, true)
end)

T.test("build drops files that are gone", function()
  local ix, root = built({ ["a.md"] = "a\n", ["b.md"] = "b\n" })
  assert(uv.fs_unlink(root .. "/b.md"))
  build(ix)
  T.eq(note_names(ix), { "a.md" })
end)

T.test("a refresh during a build still reads every file", function()
  local ix = built({ ["a.md"] = "[[b]]\n", ["b.md"] = "b\n" })
  ix.flavor = "gfm"
  build(ix)
  ix.flavor = "obsidian"
  local calls = 0
  local function count() calls = calls + 1 end
  ix:build(count)
  ix:refresh(count)
  T.eq(vim.wait(20000, function() return calls == 2 end), true, "both callbacks fired")
  T.eq(#ix.docs["a.md"].links, 1)
end)

T.test("a partial listing is remembered until the next complete one", function()
  local ix = built({ ["a.md"] = "a\n" })
  T.eq(ix.partial_listing, false)
  with_list({ "a.md" }, {}, true, function() refresh(ix) end)
  T.eq(ix.partial_listing, true)
  refresh(ix)
  T.eq(ix.partial_listing, false)
end)

T.test("symlinks leading out of the vault are counted as unindexed", function()
  local outside = T.vault({ ["y.md"] = "[[a]]\n" })
  local root = T.vault({ ["a.md"] = "a\n", ["sub/b.md"] = "b\n" })
  assert(uv.fs_symlink(outside, root .. "/shared"))
  assert(uv.fs_symlink(outside .. "/y.md", root .. "/sub/y.md"))
  -- Neither a link to a note of the vault nor one to nowhere hides anything.
  assert(uv.fs_symlink("../a.md", root .. "/sub/alias.md"))
  assert(uv.fs_symlink(outside .. "/gone.md", root .. "/sub/gone.md"))
  local ix = index.new(root, "obsidian")
  build(ix)
  T.eq(ix.unindexed, 2)
  T.eq(ix.skipped, 0)
  refresh(ix)
  T.eq(ix.unindexed, 2)
  assert(uv.fs_unlink(root .. "/shared"))
  refresh(ix)
  T.eq(ix.unindexed, 1)
end)

T.test("a file that cannot be read is counted as unindexed once", function()
  local ix, root = built({ ["a.md"] = "a\n" })
  local text = require("rustim.notes.text")
  local read = text.read
  text.read = function() return nil, "denied" end
  local ok, err = pcall(function()
    ix:reload("a.md")
    ix:reload("a.md")
    T.eq(ix.unindexed, 1)
  end)
  text.read = read
  assert(ok, err)
  refresh(ix)
  T.eq(ix.unindexed, 0)
  T.eq(note_names(ix), { "a.md" })
  assert(uv.fs_unlink(root .. "/a.md"))
end)
