local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local index = require("rustim.notes.index")
local inline = require("rustim.notes.inline")
local resolve = require("rustim.notes.resolve")

local obsidian = flavor.get("obsidian")

local function wiki(target, anchor)
  return { kind = "wiki", target = target, anchor = anchor }
end

local function embed(target, anchor)
  return { kind = "embed", target = target, anchor = anchor }
end

T.test("empty target resolves to from_rel and its anchors", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/self.md", {
    "# Intro",
    "paragraph ^blk1",
    "## Details",
  })
  T.eq(resolve.link(ix, "sub/self.md", wiki("")), { rel = "sub/self.md", others = {} })
  T.eq(resolve.link(ix, "sub/self.md", wiki("", "INTRO")), { rel = "sub/self.md", line = 0, others = {} })
  T.eq(resolve.link(ix, "sub/self.md", wiki("", "^blk1")), { rel = "sub/self.md", line = 1, others = {} })
  T.eq(resolve.link(ix, "sub/self.md", wiki("", "missing")), { rel = "sub/self.md", others = {} })
  T.eq(resolve.link(ix, nil, wiki("", "intro")), nil)
  T.eq(resolve.link(ix, "", wiki("", "intro")), nil)
end)

T.test("empty target still resolves unindexed from_rel with nil line", function()
  local ix = index.new("/vault", "obsidian")
  T.eq(resolve.link(ix, "unsaved.md", wiki("", "intro")), { rel = "unsaved.md", others = {} })
end)

T.test("exact rel matches with or without .md and folds Unicode", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("dir/Note.md", { "# One" })
  ix:set("other/Note.md", { "# Two" })
  ix:set("Ordner/Ärger.md", { "# Drei" })
  ix:add_other("img/Photo.PNG")

  T.eq(resolve.link(ix, "other/from.md", wiki("dir/Note")), { rel = "dir/Note.md", others = {} })
  T.eq(resolve.link(ix, "other/from.md", wiki("DIR/note.MD")), { rel = "dir/Note.md", others = {} })
  T.eq(resolve.link(ix, "a.md", wiki("ordner/ärger")), { rel = "Ordner/Ärger.md", others = {} })
  T.eq(resolve.link(ix, "a.md", wiki("IMG/photo.png")), { rel = "img/Photo.PNG", others = {} })
end)

T.test("exact rel with explicit .md does not match double .md", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("dir/note.md.md", { "# Double" })
  T.eq(resolve.link(ix, "a.md", wiki("dir/note.md")), nil)
  T.eq(resolve.link(ix, "a.md", wiki("dir/note.md.md")), { rel = "dir/note.md.md", others = {} })
end)

T.test("duplicates rank by same folder, then shortest rel, then A-Z", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("zz/dup.md", { "# Z" })
  ix:set("a/longer/dup.md", { "# Long" })
  ix:set("b/dup.md", { "# B" })
  ix:set("a/dup.md", { "# A" })

  local before = vim.deepcopy(ix.by_name)

  -- Same folder wins even over a shorter path in another folder.
  T.eq(resolve.link(ix, "a/longer/here.md", wiki("dup")), {
    rel = "a/longer/dup.md",
    others = { "a/dup.md", "b/dup.md", "zz/dup.md" },
  })

  -- Without a same-folder hit, shortest rel wins, then A-Z.
  T.eq(resolve.link(ix, "x/here.md", wiki("dup")), {
    rel = "a/dup.md",
    others = { "b/dup.md", "zz/dup.md", "a/longer/dup.md" },
  })

  -- Lookup must not mutate index lists.
  T.eq(ix.by_name, before)
end)

T.test("same-folder preference works for vault root files", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("alpha.md", { "# Root A" })
  ix:set("sub/alpha.md", { "# Sub A" })

  T.eq(resolve.link(ix, "root.md", wiki("alpha")), {
    rel = "alpha.md",
    others = {},
  })

  -- Exact rel beats by_name for a bare note name matching root; duplicate basenames in subfolders rank normally.
  ix:set("a/beta.md", { "# A" })
  ix:set("b/beta.md", { "# B" })
  T.eq(resolve.link(ix, "b/from.md", wiki("BETA")), {
    rel = "b/beta.md",
    others = { "a/beta.md" },
  })
end)

T.test("alias resolves folded and yields to exact rel and by_name", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("notes/real.md", { "---", "aliases: [Über View]", "---", "# Real" })
  ix:set("a/alt.md", { "---", "aliases: [Shared]", "---", "# A" })
  ix:set("b/alt.md", { "---", "aliases: [shared]", "---", "# B" })
  ix:set("name/shared.md", { "# Actual Name" })

  T.eq(resolve.link(ix, "x.md", wiki("über view")), { rel = "notes/real.md", others = {} })
  T.eq(resolve.link(ix, "b/from.md", wiki("shared")), { rel = "name/shared.md", others = {} })

  ix:remove("name/shared.md")
  T.eq(resolve.link(ix, "b/from.md", wiki("SHARED")), {
    rel = "b/alt.md",
    others = { "a/alt.md" },
  })
end)

T.test("attachments resolve by name for wiki and embed", function()
  local ix = index.new("/vault", "obsidian")
  ix:add_other("assets/diagram.png")
  ix:add_other("docs/assets/diagram.png")

  T.eq(resolve.link(ix, "docs/assets/note.md", embed("DIAGRAM.PNG")), {
    rel = "docs/assets/diagram.png",
    others = { "assets/diagram.png" },
  })
  T.eq(resolve.link(ix, "other.md", wiki("diagram.png", "ignored")), {
    rel = "assets/diagram.png",
    others = { "docs/assets/diagram.png" },
  })
end)

T.test("headings match folded text and block ids match exact name", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("doc.md", {
    "# Übersicht",
    "text",
    "block line ^MyId",
  })

  T.eq(resolve.link(ix, "other.md", wiki("doc", "übersicht")), { rel = "doc.md", line = 0, others = {} })
  T.eq(resolve.link(ix, "other.md", wiki("doc", "^MyId")), { rel = "doc.md", line = 2, others = {} })
  T.eq(resolve.link(ix, "other.md", wiki("doc", "^myid")), { rel = "doc.md", others = {} })
  T.eq(resolve.link(ix, "other.md", wiki("doc", "nope")), { rel = "doc.md", others = {} })
end)

T.test("basename with explicit .md resolves note in subfolder", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/target.md", { "# Target" })
  T.eq(resolve.link(ix, "a.md", wiki("target.md")), { rel = "sub/target.md", others = {} })
end)

T.test("missing targets and wrong folder paths return nil", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/target.md", { "# Target" })
  T.eq(resolve.link(ix, "a.md", wiki("missing")), nil)
  T.eq(resolve.link(ix, "a.md", wiki("wrong/target")), nil)
end)

T.test("non-wiki/embed spans return nil and inline.scan spans resolve", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/target.md", { "# Heading" })

  T.eq(resolve.link(ix, "a.md", { kind = "link", target = "sub/target.md" }), nil)
  T.eq(resolve.link(ix, "a.md", { kind = "image", target = "sub/target.md" }), nil)
  T.eq(resolve.link(ix, "a.md", { kind = "url", target = "https://example.com" }), nil)

  local spans = inline.scan("see [[target#Heading|shown]] and ![[target]]", obsidian)
  T.eq(resolve.link(ix, "a.md", spans[1]), { rel = "sub/target.md", line = 0, others = {} })
  T.eq(resolve.link(ix, "a.md", spans[2]), { rel = "sub/target.md", others = {} })
end)
