local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local index = require("rustim.notes.index")
local inline = require("rustim.notes.inline")
local resolve = require("rustim.notes.resolve")

local obsidian = flavor.get("obsidian")
local gfm = flavor.get("gfm")

local function wiki(target, anchor)
  return { kind = "wiki", target = target, anchor = anchor }
end

local function embed(target, anchor)
  return { kind = "embed", target = target, anchor = anchor }
end

local function mdlink(target, anchor)
  return { kind = "link", target = target, anchor = anchor }
end

local function mdimg(target, anchor)
  return { kind = "image", target = target, anchor = anchor }
end

T.test("percent_decode refuses NUL and leaves a malformed escape literal", function()
  T.eq(resolve.percent_decode("a%20b%zz%"), "a b%zz%")
  T.eq(resolve.percent_decode("a%00b"), nil)
end)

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

T.test("non-link spans return nil and inline.scan spans resolve", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("sub/target.md", { "# Heading" })

  T.eq(resolve.link(ix, "a.md", { kind = "url", target = "https://example.com" }), nil)
  T.eq(resolve.link(ix, "a.md", { kind = "tag", name = "tag" }), nil)
  T.eq(resolve.link(ix, "a.md", { kind = "code", target = "sub/target.md" }), nil)

  local spans = inline.scan("see [[target#Heading|shown]] and ![[target]]", obsidian)
  T.eq(resolve.link(ix, "a.md", spans[1]), { rel = "sub/target.md", line = 0, others = {} })
  T.eq(resolve.link(ix, "a.md", spans[2]), { rel = "sub/target.md", others = {} })
end)

T.test("link and image with a scheme return nil in both flavors", function()
  for _, fl in ipairs({ "gfm", "obsidian" }) do
    local ix = index.new("/vault", fl)
    ix:set("http.md", { "# H" })
    ix:set("a.md", { "# H" })

    T.eq(resolve.link(ix, "a.md", mdlink("https://example.com/a.md#sec")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("http://example.com")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("mailto:user@example.com")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("file:///etc/passwd")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("javascript:alert(1)")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("custom+v1.0-x:foo")), nil)
    T.eq(resolve.link(ix, "a.md", mdimg("https://example.com/pic.png")), nil)
    T.eq(resolve.link(ix, "a.md", mdimg("data:image/png;base64,abc")), nil)
  end
end)

T.test("gfm link and image resolve relative paths, leading slash, dot segments, and percent-encoding", function()
  local ix = index.new("/vault", "gfm")
  ix:set("docs/a.md", { "# A" })
  ix:set("docs/sub/b.md", { "# B" })
  ix:set("top.md", { "# Top" })
  ix:set("docs/My Note.md", { "# My Note" })
  ix:set("docs/über.md", { "# Über" })
  ix:set("docs/100%.md", { "# Pct" })
  ix:add_other("assets/pic.png")
  ix:add_other("docs/my pic.png")

  T.eq(resolve.link(ix, "docs/a.md", mdlink("sub/b.md")), { rel = "docs/sub/b.md", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdlink("./sub/./b.md")), { rel = "docs/sub/b.md", others = {} })
  T.eq(resolve.link(ix, "docs/sub/b.md", mdlink("../a.md")), { rel = "docs/a.md", others = {} })
  T.eq(resolve.link(ix, "docs/sub/b.md", mdlink("/top.md")), { rel = "top.md", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdlink("My%20Note.md")), { rel = "docs/My Note.md", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdlink("%C3%BCber.md")), { rel = "docs/über.md", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdlink("100%.md")), { rel = "docs/100%.md", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdimg("../assets/pic.png")), { rel = "assets/pic.png", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdimg("/assets/pic.png")), { rel = "assets/pic.png", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdimg("my%20pic.png")), { rel = "docs/my pic.png", others = {} })
  T.eq(resolve.link(ix, "docs/a.md", mdlink("sub/b.md/")), nil)
  T.eq(resolve.link(ix, "docs/a.md", mdlink("sub/b")), nil)
  T.eq(resolve.link(ix, "docs/a.md", mdlink("top.md")), nil)
  T.eq(resolve.link(ix, "docs/a.md", mdlink("missing.md")), nil)
end)

T.test("gfm empty target resolves to same file and anchors match heading slug", function()
  local ix = index.new("/vault", "gfm")
  ix:set("docs/guide.md", {
    "# Getting Started!",
    "text",
    "## Repeat",
    "more",
    "## Repeat",
    "## Übersicht",
  })

  T.eq(resolve.link(ix, "docs/guide.md", mdlink("", "getting-started")), {
    rel = "docs/guide.md",
    line = 0,
    others = {},
  })
  T.eq(resolve.link(ix, "docs/guide.md", mdlink("", "Getting-Started")), {
    rel = "docs/guide.md",
    line = 0,
    others = {},
  })
  T.eq(resolve.link(ix, "docs/guide.md", mdlink("", "repeat-1")), {
    rel = "docs/guide.md",
    line = 4,
    others = {},
  })
  T.eq(resolve.link(ix, "docs/guide.md", mdlink("", "%C3%BCbersicht")), {
    rel = "docs/guide.md",
    line = 5,
    others = {},
  })
  T.eq(resolve.link(ix, "docs/guide.md", mdlink("", "missing")), {
    rel = "docs/guide.md",
    others = {},
  })
  T.eq(resolve.link(ix, nil, mdlink("", "getting-started")), nil)

  local spans = inline.scan("[go](#getting-started) and [ext](guide.md#repeat-1)", gfm)
  T.eq(resolve.link(ix, "docs/guide.md", spans[1]), { rel = "docs/guide.md", line = 0, others = {} })
  T.eq(resolve.link(ix, "docs/other.md", spans[2]), { rel = "docs/guide.md", line = 4, others = {} })
end)

T.test("gfm and obsidian refuse paths leaving the root including %2e%2e", function()
  for _, fl in ipairs({ "gfm", "obsidian" }) do
    local ix = index.new("/vault", fl)
    ix:set("outside.md", { "# Outside" })
    ix:set("sub/a.md", { "# A" })
    ix:set("sub/b.md", { "# B" })

    T.eq(resolve.link(ix, "sub/a.md", mdlink("../../outside.md")), nil)
    T.eq(resolve.link(ix, "sub/a.md", mdlink("/../outside.md")), nil)
    T.eq(resolve.link(ix, "sub/a.md", mdlink("%2e%2e/%2e%2e/outside.md")), nil)
    T.eq(resolve.link(ix, "sub/a.md", mdlink("%2E%2E/%2E%2E/outside.md")), nil)
    T.eq(resolve.link(ix, "sub/a.md", mdlink("/%2e%2e/outside.md")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("%2e%2e/outside.md")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("sub/%2e%2e/%2e%2e/outside.md")), nil)
    T.eq(resolve.link(ix, "a.md", mdlink("%2e%2e%2foutside.md")), nil)
    T.eq(resolve.link(ix, "sub/a.md", mdlink("b.md%00.txt")), nil)

    -- Stepping up and back inside the root is allowed.
    T.eq(resolve.link(ix, "sub/a.md", mdlink("../sub/b.md")), { rel = "sub/b.md", others = {} })
    T.eq(resolve.link(ix, "sub/a.md", mdlink("%2e%2e/sub/b.md")), { rel = "sub/b.md", others = {} })
  end
end)

T.test("obsidian md links try gfm rule first then wiki rule", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("dir/same.md", { "# Local Section" })
  ix:set("other/same.md", { "# Other" })
  ix:set("vault/target.md", { "# My Target" })
  ix:set("notes/real.md", { "---", "aliases: [Alias Name]", "---", "# Real" })
  ix:set("spaced/My Note.md", { "# Spaced" })
  ix:add_other("assets/logo.png")

  -- GFM rule wins over wiki ranking when relative path exists.
  T.eq(resolve.link(ix, "dir/from.md", mdlink("same.md", "local-section")), {
    rel = "dir/same.md",
    line = 0,
    others = {},
  })

  -- When GFM path does not exist, fall back to wiki rule (name, no .md, alias, attachment).
  T.eq(resolve.link(ix, "dir/from.md", mdlink("target.md", "My Target")), {
    rel = "vault/target.md",
    line = 0,
    others = {},
  })
  T.eq(resolve.link(ix, "dir/from.md", mdlink("target")), {
    rel = "vault/target.md",
    others = {},
  })
  T.eq(resolve.link(ix, "dir/from.md", mdlink("Alias Name")), {
    rel = "notes/real.md",
    others = {},
  })
  T.eq(resolve.link(ix, "dir/from.md", mdlink("My%20Note.md")), {
    rel = "spaced/My Note.md",
    others = {},
  })
  T.eq(resolve.link(ix, "dir/from.md", mdimg("logo.png")), {
    rel = "assets/logo.png",
    others = {},
  })
  T.eq(resolve.link(ix, "dir/from.md", mdlink("vault/target")), {
    rel = "vault/target.md",
    others = {},
  })
end)

T.test("gfm link supports literal colon after slash and double-encoded dots stay harmless", function()
  local ix = index.new("/vault", "gfm")
  ix:set("sub/a:b.md", { "# Colon" })
  ix:set("outside.md", { "# Outside" })

  T.eq(resolve.link(ix, "a.md", mdlink("sub/a:b.md")), { rel = "sub/a:b.md", others = {} })
  T.eq(resolve.link(ix, "a.md", mdlink("%252e%252e/outside.md")), nil)
end)

T.test("backlinks finds wiki, embed, md, and self links sorted by rel, line, col", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("target.md", {
    "# Target",
    "self [[target]] and [again](#target)",
  })
  ix:set("b.md", {
    "first line",
    "see [[target#Target|shown]] and ![[target]]",
    "md [go](target.md) and [sec](target.md#target)",
  })
  ix:set("a.md", {
    "[[target]] before [md](target.md)",
  })
  ix:set("c.md", {
    "external [site](https://example.com/target.md) and [[missing]]",
  })

  T.eq(resolve.backlinks(ix, "target.md"), {
    { rel = "a.md", line = 0, col = 0, end_col = 10 },
    { rel = "a.md", line = 0, col = 18, end_col = 33 },
    { rel = "b.md", line = 1, col = 4, end_col = 27 },
    { rel = "b.md", line = 1, col = 32, end_col = 43 },
    { rel = "b.md", line = 2, col = 3, end_col = 18 },
    { rel = "b.md", line = 2, col = 23, end_col = 46 },
    { rel = "target.md", line = 1, col = 5, end_col = 15 },
    { rel = "target.md", line = 1, col = 20, end_col = 36 },
  })
end)

T.test("backlinks works with gfm markdown links", function()
  local ix = index.new("/vault", "gfm")
  ix:set("docs/target.md", { "# Target" })
  ix:set("docs/sub/child.md", { "see [up](../target.md#target)" })
  ix:set("docs/other.md", { "wiki [[target]] is literal in gfm" })
  ix:set("root.md", { "[abs](/docs/target.md)" })

  T.eq(resolve.backlinks(ix, "docs/target.md"), {
    { rel = "docs/sub/child.md", line = 0, col = 4, end_col = 29 },
    { rel = "root.md", line = 0, col = 0, end_col = 22 },
  })
end)

T.test("backlinks excludes unrelated same-basename links", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a/note.md", { "# A" })
  ix:set("b/note.md", { "# B" })
  ix:set("a/from.md", { "[[note]]" })
  ix:set("b/from.md", { "[[note]]" })
  ix:set("c/from.md", { "[[a/note]] and [[note]]" })

  -- From a/from.md and c/from.md ("a/note" and "note" since a/note.md < b/note.md).
  T.eq(resolve.backlinks(ix, "a/note.md"), {
    { rel = "a/from.md", line = 0, col = 0, end_col = 8 },
    { rel = "c/from.md", line = 0, col = 0, end_col = 10 },
    { rel = "c/from.md", line = 0, col = 15, end_col = 23 },
  })
  -- Only b/from.md resolves to b/note.md; a/from.md and c/from.md do not.
  T.eq(resolve.backlinks(ix, "b/note.md"), {
    { rel = "b/from.md", line = 0, col = 0, end_col = 8 },
  })
end)

T.test("backlinks includes self link only once and reflects index changes without caching", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("self.md", { "link to [[self]]" })

  T.eq(resolve.backlinks(ix, "self.md"), {
    { rel = "self.md", line = 0, col = 8, end_col = 16 },
  })

  ix:set("added.md", { "new [[self]]" })
  T.eq(resolve.backlinks(ix, "self.md"), {
    { rel = "added.md", line = 0, col = 4, end_col = 12 },
    { rel = "self.md", line = 0, col = 8, end_col = 16 },
  })

  ix:remove("added.md")
  T.eq(resolve.backlinks(ix, "self.md"), {
    { rel = "self.md", line = 0, col = 8, end_col = 16 },
  })
end)

T.test("backlinks handles nil/empty/missing targets and multi-line ordering", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("t.md", { "# T" })
  ix:set("m.md", {
    "[[t]]",
    "",
    "x [[t]]",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "[[t]]",
  })

  T.eq(resolve.backlinks(ix, nil), {})
  T.eq(resolve.backlinks(ix, ""), {})
  T.eq(resolve.backlinks(ix, "none.md"), {})
  T.eq(resolve.backlinks(ix, "t.md"), {
    { rel = "m.md", line = 0, col = 0, end_col = 5 },
    { rel = "m.md", line = 2, col = 2, end_col = 7 },
    { rel = "m.md", line = 10, col = 0, end_col = 5 },
  })
end)

T.test("backlinks finds alias links and attachment embeds", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("notes/real.md", { "---", "aliases: [My Alias]", "---", "# Real" })
  ix:set("from.md", { "[[my alias]] and ![[pic.png]]" })
  ix:add_other("pic.png")

  T.eq(resolve.backlinks(ix, "notes/real.md"), {
    { rel = "from.md", line = 0, col = 0, end_col = 12 },
  })
  T.eq(resolve.backlinks(ix, "pic.png"), {
    { rel = "from.md", line = 0, col = 17, end_col = 29 },
  })
end)

local function obsidian_index(notes)
  local ix = index.new("/unused", "obsidian")
  for rel, lines in pairs(notes) do
    ix:set(rel, lines)
  end
  return ix
end

local function wiki_link(ix, from, link)
  return resolve.link(ix, from, inline.scan(link, flavor.profiles.obsidian)[1])
end

-- An extensionless file such as TODO must not take over the link to the note.
T.test("[[todo]] opens todo.md, not an extensionless file", function()
  local ix = obsidian_index({ ["todo.md"] = { "x" } })
  ix:add_other("todo")
  T.eq(wiki_link(ix, "a.md", "[[todo]]").rel, "todo.md")
end)

-- Obsidian writes the shortest unique path, which need not start at the root.
T.test("[[sub/note]] resolves by path suffix", function()
  local ix = obsidian_index({ ["area/sub/note.md"] = {}, ["other/note.md"] = {} })
  local hit = wiki_link(ix, "a.md", "[[sub/note]]")
  T.eq(hit and hit.rel, "area/sub/note.md")
end)

-- Brute-force reference for checking that backlinks filtering never alters results.
local function brute_backlinks(ix, rel)
  local out = {}
  for from_rel, doc in pairs(ix.docs) do
    for _, span in ipairs(doc.links) do
      local hit = resolve.link(ix, from_rel, span)
      if hit and hit.rel == rel then
        out[#out + 1] = { rel = from_rel, line = span.line, col = span.s, end_col = span.e }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.rel ~= b.rel then
      return a.rel < b.rel
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.col < b.col
  end)
  return out
end

T.test("backlinks matches resolving every link for both flavors across edge cases", function()
  local notes = {
    ["docs/Target Note.md"] = {
      "---",
      'aliases: ["Über Alias", "ns/slash-alias", "trail/"]',
      "---",
      "# Heading One",
      "block ^b1",
      "self [[#Heading One]] and [h](#heading-one) and [[Target Note#^b1]]",
    },
    ["docs/other.md"] = {
      "wiki [[Target Note]] [[target note#Heading One|x]] [[docs/Target Note]]",
      "alias [[über alias]] [[NS/SLASH-ALIAS]] [[trail/]]",
      "md [rel](./Target%20Note.md#heading-one) [raw](./Target Note.md) [enc](Target%20Note%2emd)",
      "slash [es](docs%2fTarget%20Note.md) [dot](Target%20Note.md/.) [up](Target%20Note.md/x/..)",
      "md alias [a](%C3%BCber%20alias) [sa](ns/slash-alias) [ts](trail/)",
      "ext [u](https://example.com/Target%20Note.md) [n](Target%20Note.md%00.x)",
      "self-like [[#Heading One]] [s](#heading-one)",
    },
    ["docs/sub/child.md"] = {
      "up [p](../Target%20Note.md) [a](/docs/Target%20Note.md) [w](Target%20Note)",
      "missing [m](../missing.md) [e](Target%20Note.md/)",
    },
    ["dup/same.md"] = { "# D1" },
    ["other/same.md"] = { "# D2" },
    ["dup/from.md"] = { "[[same]] [s](./same.md) [d](./same.md/.)" },
    ["literal/a%20b.md"] = { "# Pct" },
    ["from_pct.md"] = { "[[a%20b]] [p](./literal/a%2520b.md) [w](./literal/a%20b.md)" },
  }
  local targets = {
    "docs/Target Note.md",
    "docs/other.md",
    "docs/sub/child.md",
    "dup/same.md",
    "other/same.md",
    "literal/a%20b.md",
    "assets/pic.png",
    "missing.md",
  }

  for _, fl in ipairs({ "obsidian", "gfm" }) do
    local ix = index.new("/vault", fl)
    for rel, lines in pairs(notes) do
      ix:set(rel, lines)
    end
    ix:add_other("assets/pic.png")
    ix:set("img.md", { "![[pic.png]] ![p](../assets/pic.png) ![d](./assets/pic.png/.)" })
    for _, rel in ipairs(targets) do
      T.eq(resolve.backlinks(ix, rel), brute_backlinks(ix, rel), fl .. " " .. rel)
    end
  end
end)

T.test("backlinks handles trailing slash wiki alias and dot segments", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a/b.md", { "---", 'aliases: ["foo/bar"]', "---", "# B" })
  ix:set("c.md", { "[[foo/bar]] [x](a/b.md/.) [y](a/b.md/z/..) [z](foo/bar)" })
  T.eq(resolve.backlinks(ix, "a/b.md"), brute_backlinks(ix, "a/b.md"))
end)

T.test("backlinks skips resolving links whose target cannot name the note", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("target.md", { "---", "aliases: [Nick]", "---", "# T" })
  ix:set("other.md", { "[[target]] [[nick]] [[unrelated]] [[another]] [u](other.md) [[#H]]" })
  local calls = 0
  local orig = resolve.link
  resolve.link = function(...)
    calls = calls + 1
    return orig(...)
  end
  local ok, hits = pcall(resolve.backlinks, ix, "target.md")
  resolve.link = orig
  assert(ok, hits)
  T.eq(#hits, 2)
  assert(calls <= 2, "expected at most 2 resolve.link calls, got " .. calls)
end)
