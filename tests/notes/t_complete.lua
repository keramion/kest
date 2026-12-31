local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local index = require("rustim.notes.index")
local inline = require("rustim.notes.inline")
local complete = require("rustim.notes.complete")

local obsidian = flavor.profiles.obsidian
local gfm = flavor.profiles.gfm

local function apply_edit(line, item)
  local r = item.textEdit.range
  return line:sub(1, r.start.character) .. item.textEdit.newText .. line:sub(r["end"].character + 1)
end

local function labels(items)
  local out = {}
  for _, item in ipairs(items) do
    out[#out + 1] = item.label
  end
  return out
end

local function new_texts(items)
  local out = {}
  for _, item in ipairs(items) do
    out[#out + 1] = item.textEdit.newText
  end
  return out
end

T.test("wikilink note context with and without prefix", function()
  T.eq(complete.context("[[pre", 5, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 2,
  })
  T.eq(complete.context("[[", 2, obsidian), {
    kind = "note",
    prefix = "",
    start_col = 2,
  })
  T.eq(complete.context("see [[my note", 13, obsidian), {
    kind = "note",
    prefix = "my note",
    start_col = 6,
  })
  T.eq(complete.context("![[img", 6, obsidian), {
    kind = "note",
    prefix = "img",
    start_col = 3,
  })
end)

T.test("wikilink heading context splits note and prefix", function()
  T.eq(complete.context("[[note#pre", 10, obsidian), {
    kind = "heading",
    note = "note",
    prefix = "pre",
    start_col = 7,
  })
  T.eq(complete.context("[[note#", 7, obsidian), {
    kind = "heading",
    note = "note",
    prefix = "",
    start_col = 7,
  })
  T.eq(complete.context("[[#sec", 6, obsidian), {
    kind = "heading",
    note = "",
    prefix = "sec",
    start_col = 3,
  })
  T.eq(complete.context("[[ note #sec", 12, obsidian), {
    kind = "heading",
    note = "note",
    prefix = "sec",
    start_col = 9,
  })
  T.eq(complete.context("[[note#a#b", 10, obsidian), {
    kind = "heading",
    note = "note",
    prefix = "a#b",
    start_col = 7,
  })
end)

T.test("after a closed ]] context is nil, and a later [[ still matches", function()
  T.eq(complete.context("[[note]]", 8, obsidian), nil)
  T.eq(complete.context("[[note]]", 7, obsidian), nil)
  T.eq(complete.context("[[note]] more", 13, obsidian), nil)
  T.eq(complete.context("[[note]]", 6, obsidian), {
    kind = "note",
    prefix = "note",
    start_col = 2,
  })
  T.eq(complete.context("[[note]] [[ot", 13, obsidian), {
    kind = "note",
    prefix = "ot",
    start_col = 11,
  })
  T.eq(complete.context("[[note|ali", 10, obsidian), nil)
  T.eq(complete.context("\\[[pre", 6, obsidian), nil)
end)

T.test("tag context matches prose tags and rejects heading markers", function()
  T.eq(complete.context("#pre", 4, obsidian), {
    kind = "tag",
    prefix = "pre",
    start_col = 1,
  })
  T.eq(complete.context("text #pre", 9, obsidian), {
    kind = "tag",
    prefix = "pre",
    start_col = 6,
  })
  T.eq(complete.context("text #", 6, obsidian), {
    kind = "tag",
    prefix = "",
    start_col = 6,
  })
  T.eq(complete.context("(#a/b-c_1", 9, obsidian), {
    kind = "tag",
    prefix = "a/b-c_1",
    start_col = 2,
  })
  T.eq(complete.context("# heading #ta", 13, obsidian), {
    kind = "tag",
    prefix = "ta",
    start_col = 11,
  })
  T.eq(complete.context("# heading", 1, obsidian), nil)
  T.eq(complete.context("# heading", 2, obsidian), nil)
  T.eq(complete.context("# heading", 5, obsidian), nil)
  T.eq(complete.context("#", 1, obsidian), nil)
  T.eq(complete.context("   #", 4, obsidian), nil)
  T.eq(complete.context("##", 1, obsidian), nil)
  T.eq(complete.context("##", 2, obsidian), nil)
  T.eq(complete.context("##tag", 5, obsidian), nil)
  T.eq(complete.context("foo#bar", 7, obsidian), nil)
  T.eq(complete.context("[[note]] #ta", 12, obsidian), {
    kind = "tag",
    prefix = "ta",
    start_col = 10,
  })
end)

T.test("markdown link path context works in both obsidian and gfm", function()
  T.eq(complete.context("[x](pre", 7, obsidian), {
    kind = "path",
    prefix = "pre",
    start_col = 4,
  })
  T.eq(complete.context("[x](dir/sub", 11, gfm), {
    kind = "path",
    prefix = "dir/sub",
    start_col = 4,
  })
  T.eq(complete.context("[x](", 4, gfm), {
    kind = "path",
    prefix = "",
    start_col = 4,
  })
  T.eq(complete.context("![alt](pic", 10, gfm), {
    kind = "path",
    prefix = "pic",
    start_col = 7,
  })
  T.eq(complete.context("](pre", 5, obsidian), {
    kind = "path",
    prefix = "pre",
    start_col = 2,
  })
  -- Inside a link destination `#` belongs to the path, not a tag.
  T.eq(complete.context("[x](#sec", 8, obsidian), {
    kind = "path",
    prefix = "#sec",
    start_col = 4,
  })
  T.eq(complete.context("[x](a.md)", 9, gfm), nil)
  T.eq(complete.context("[x](a.md \"ti", 12, gfm), nil)
  T.eq(complete.context("[x]\\](pre", 9, gfm), nil)
end)

T.test("gfm has no note or tag context", function()
  T.eq(complete.context("[[pre", 5, gfm), nil)
  T.eq(complete.context("[[note#pre", 10, gfm), nil)
  T.eq(complete.context("[[#pre", 6, gfm), nil)
  T.eq(complete.context("#pre", 4, gfm), nil)
  T.eq(complete.context("text #pre", 9, gfm), nil)
end)

T.test("code spans suppress context and cannot supply openers", function()
  T.eq(complete.context("`[[pre`", 6, obsidian), nil)
  T.eq(complete.context("`[[note#pre`", 11, obsidian), nil)
  T.eq(complete.context("`#pre`", 5, obsidian), nil)
  T.eq(complete.context("`](pre`", 6, gfm), nil)
  T.eq(complete.context("`[[`pre", 7, obsidian), nil)
  T.eq(complete.context("`#`pre", 6, obsidian), nil)
  T.eq(complete.context("`](`pre", 7, gfm), nil)
  T.eq(complete.context("`a` [[pre", 9, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 6,
  })
  T.eq(complete.context("`a` #pre", 8, obsidian), {
    kind = "tag",
    prefix = "pre",
    start_col = 5,
  })
end)

T.test("utf-8 columns are byte based and over-long lines return nil", function()
  local line = "[[über#café"
  T.eq(complete.context(line, #line, obsidian), {
    kind = "heading",
    note = "über",
    prefix = "café",
    start_col = #"[[über#",
  })
  local tag_line = "text #café"
  T.eq(complete.context(tag_line, #tag_line, obsidian), {
    kind = "tag",
    prefix = "café",
    start_col = #"text #",
  })
  T.eq(complete.context("[[pre", 0, obsidian), nil)
  T.eq(complete.context("[[a" .. string.rep("x", inline.MAX_LINE), 5, obsidian), nil)
end)

T.test("closed and unclosed comments suppress context", function()
  T.eq(complete.context("<!-- [[pre -->", 10, obsidian), nil)
  T.eq(complete.context("<!-- #pre -->", 9, obsidian), nil)
  T.eq(complete.context("<!-- ](pre -->", 10, gfm), nil)
  T.eq(complete.context("%% [[pre %%", 8, obsidian), nil)
  T.eq(complete.context("%% #pre %%", 7, obsidian), nil)

  T.eq(complete.context("<!-- [[pre", 10, obsidian), nil)
  T.eq(complete.context("<!-- #pre", 9, obsidian), nil)
  T.eq(complete.context("<!-- ](pre", 10, gfm), nil)
  T.eq(complete.context("%% [[pre", 8, obsidian), nil)
  T.eq(complete.context("%% #pre", 7, obsidian), nil)
  T.eq(complete.context("%%% [[pre", 9, obsidian), nil)
  T.eq(complete.context("<!-- a --> <!-- [[pre", 21, obsidian), nil)
  T.eq(complete.context("%% a %% %% [[pre", 16, obsidian), nil)
  T.eq(complete.context("%% a <!-- [[pre", 15, obsidian), nil)
  T.eq(complete.context("<!-- a %% [[pre", 15, obsidian), nil)

  -- In GFM `%%` is ordinary text, not a comment delimiter.
  T.eq(complete.context("%% ](pre", 8, gfm), {
    kind = "path",
    prefix = "pre",
    start_col = 5,
  })
  T.eq(complete.context("%% ](pre %%", 8, gfm), {
    kind = "path",
    prefix = "pre",
    start_col = 5,
  })

  -- After a closed comment completion resumes, and hidden openers do not leak out.
  T.eq(complete.context("<!-- a --> [[pre", 16, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 13,
  })
  T.eq(complete.context("%% a %% [[pre", 13, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 10,
  })
  T.eq(complete.context("<!--> [[pre", 11, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 8,
  })
  T.eq(complete.context("<!-- [[ -->pre", 14, obsidian), nil)
  T.eq(complete.context("<!-- # -->pre", 13, obsidian), nil)

  -- Comment openers in code spans, escaped, or inside link addresses open no comment.
  T.eq(complete.context("`<!--` [[pre", 12, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 9,
  })
  T.eq(complete.context("`%%` [[pre", 10, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 7,
  })
  T.eq(complete.context("\\<!-- [[pre", 11, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 8,
  })
  T.eq(complete.context("\\%% [[pre", 9, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 6,
  })
  T.eq(complete.context("[x](https://a.com/<!--) [[pre", 29, obsidian), {
    kind = "note",
    prefix = "pre",
    start_col = 26,
  })
  T.eq(complete.context("<!-- a --> [[a" .. string.rep("x", inline.MAX_LINE - 20), inline.MAX_LINE - 6, obsidian).kind, "note")
  -- Unclosed HTML comment near MAX_LINE still suppresses completion.
  local near_max = string.rep("x", inline.MAX_LINE - 10) .. "<!-- [[pre"
  T.eq(complete.context(near_max, #near_max, obsidian), nil)
end)

T.test("obsidian note completion replaces whole prefix including spaces and closes brackets", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("My Note.md", { "# Title" })
  ix:set("Other.md", { "# Other" })
  ix:set("sub/Unique.md", { "# Unique" })

  local line = "see [[My No"
  local items = complete.items(ix, "Other.md", line, 3, #line)
  T.eq(#items, 1)
  T.eq(items[1].label, "My Note")
  T.eq(items[1].textEdit, {
    range = {
      start = { line = 3, character = 6 },
      ["end"] = { line = 3, character = #line },
    },
    newText = "My Note]]",
  })
  T.eq(apply_edit(line, items[1]), "see [[My Note]]")

  -- Case-insensitive match.
  local lower = "[[my no"
  local lower_items = complete.items(ix, "Other.md", lower, 0, #lower)
  T.eq(new_texts(lower_items), { "My Note]]" })

  -- Existing `]]` is not doubled.
  local closed = "see [[My No]]"
  local closed_items = complete.items(ix, "Other.md", closed, 0, 11)
  T.eq(#closed_items, 1)
  T.eq(closed_items[1].textEdit.newText, "My Note")
  T.eq(apply_edit(closed, closed_items[1]), "see [[My Note]]")

  -- Folder prefix matches a unique nested note.
  local sub_items = complete.items(ix, "Other.md", "[[sub/U", 0, 7)
  T.eq(new_texts(sub_items), { "Unique]]" })

  -- Empty prefix lists all notes sorted.
  local all_items = complete.items(ix, "Other.md", "[[", 0, 2)
  T.eq(labels(all_items), { "My Note", "Other", "Unique" })

  -- No matches returns empty list.
  T.eq(complete.items(ix, "Other.md", "[[zzz", 0, 5), {})
end)

T.test("ambiguous basenames insert the rel path", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a/Same.md", { "# A" })
  ix:set("b/same.md", { "# B" })
  ix:set("Solo.md", { "# Solo" })

  local items = complete.items(ix, "Solo.md", "[[sa", 0, 4)
  T.eq(labels(items), { "a/Same.md", "b/same.md" })
  T.eq(new_texts(items), { "a/Same.md]]", "b/same.md]]" })
end)

T.test("heading completion resolves current note, named note, and alias", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("Here.md", { "# Alpha", "## Beta", "### Gamma" })
  ix:set("Target.md", { "---", "aliases: [tgt]", "---", "# Intro", "## Details Here" })

  local cur_items = complete.items(ix, "Here.md", "[[#b", 1, 4)
  T.eq(#cur_items, 1)
  T.eq(cur_items[1].label, "Beta")
  T.eq(cur_items[1].textEdit, {
    range = {
      start = { line = 1, character = 3 },
      ["end"] = { line = 1, character = 4 },
    },
    newText = "Beta]]",
  })

  local other_items = complete.items(ix, "Here.md", "[[Target#", 0, 9)
  T.eq(labels(other_items), { "Intro", "Details Here" })
  T.eq(new_texts(other_items), { "Intro]]", "Details Here]]" })

  local alias_closed = "[[tgt#Det]]"
  local alias_items = complete.items(ix, "Here.md", alias_closed, 0, 9)
  T.eq(#alias_items, 1)
  T.eq(alias_items[1].textEdit.newText, "Details Here")
  T.eq(apply_edit(alias_closed, alias_items[1]), "[[tgt#Details Here]]")

  T.eq(complete.items(ix, "Here.md", "[[Missing#", 0, 10), {})
end)

T.test("tag completion deduplicates inline and frontmatter tags without adding hash", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a.md", { "---", "tags: [alpha/one, Beta]", "---", "text #beta #alpha/two" })
  ix:set("b.md", { "more #Alpha/One #gamma" })

  local line = "use #al"
  local items = complete.items(ix, "a.md", line, 2, #line)
  T.eq(labels(items), { "alpha/one", "alpha/two" })
  T.eq(items[1].textEdit, {
    range = {
      start = { line = 2, character = 5 },
      ["end"] = { line = 2, character = #line },
    },
    newText = "alpha/one",
  })
  T.eq(apply_edit(line, items[1]), "use #alpha/one")

  local all_tags = complete.items(ix, "a.md", "#", 0, 1)
  -- Bare `#` at start of line is a heading marker, not a tag context.
  T.eq(all_tags, {})
  local prose_tags = complete.items(ix, "a.md", "text #", 0, 6)
  T.eq(labels(prose_tags), { "alpha/one", "alpha/two", "Beta", "gamma" })
end)

T.test("gfm path completion returns relative percent-encoded md paths only", function()
  local ix = index.new("/vault", "gfm")
  ix:set("top.md", { "# Top" })
  ix:set("sub/a.md", { "# A" })
  ix:set("sub/My Note.md", { "# My Note" })
  ix:set("sub/deep/café (1).md", { "# Cafe" })
  ix:add_other("sub/pic.png")

  local line = "[go]("
  local items = complete.items(ix, "sub/a.md", line, 4, #line)
  T.eq(new_texts(items), {
    "../top.md",
    "a.md",
    "deep/caf%C3%A9%20%281%29.md",
    "My%20Note.md",
  })
  T.eq(items[4].textEdit, {
    range = {
      start = { line = 4, character = 5 },
      ["end"] = { line = 4, character = #line },
    },
    newText = "My%20Note.md",
  })

  -- Matching works with both encoded and unencoded prefixes.
  local enc_line = "[go](My%20N"
  local enc_items = complete.items(ix, "sub/a.md", enc_line, 0, #enc_line)
  T.eq(new_texts(enc_items), { "My%20Note.md" })
  T.eq(apply_edit(enc_line, enc_items[1]), "[go](My%20Note.md")

  local utf_line = "[go](deep/café"
  local utf_items = complete.items(ix, "sub/a.md", utf_line, 0, #utf_line)
  T.eq(new_texts(utf_items), { "deep/caf%C3%A9%20%281%29.md" })

  -- Comments, code spans, and obsidian-only contexts yield no items.
  T.eq(complete.items(ix, "sub/a.md", "<!-- [go](", 0, 10), {})
  T.eq(complete.items(ix, "sub/a.md", "[[My", 0, 4), {})
  T.eq(complete.items(ix, "sub/a.md", "text #al", 0, 8), {})
end)

T.test("unicode note names fold case when matching prefix", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("Überblick.md", { "# Start" })
  local line = "[[über"
  local items = complete.items(ix, "Other.md", line, 0, #line)
  T.eq(new_texts(items), { "Überblick]]" })
end)

-- Accepting a completion must give a link that reaches the chosen heading.
T.test("completed heading with brackets or a pipe still resolves", function()
  local resolve = require("rustim.notes.resolve")
  for _, heading in ipairs({ "Index [0]", "a | b" }) do
    local ix = index.new("/unused", "obsidian")
    ix:set("n.md", { "intro", "## " .. heading })
    local line = "[[n#"
    local item = complete.items(ix, "a.md", line, 0, #line)[1]
    assert(item, "no completion for " .. heading)
    local link = line:sub(1, item.textEdit.range.start.character) .. item.textEdit.newText
    local span = inline.scan(link, flavor.profiles.obsidian)[1]
    local hit = span and resolve.link(ix, "a.md", span)
    T.eq(hit and hit.line, 1, link)
  end
end)

-- Completing inside an existing link must not close it early and leave `#Sec]]` behind as stray text.
T.test("note completion before an existing #anchor does not add ]]", function()
  local root = T.vault({ ["Alpha.md"] = "## Sec\n", ["doc.md"] = "" })
  local ix = index.new(root, "obsidian")
  ix:set("Alpha.md", { "## Sec" })
  ix:set("doc.md", { "" })
  ix.ready = true
  local line = "[[Al#Sec]]"
  local items = complete.items(ix, "doc.md", line, 0, 4)
  T.eq(#items, 1)
  T.eq(items[1].textEdit.newText, "Alpha")
end)

T.test("note completion with 5000 notes stays under 25 ms", function()
  local root = T.vault({})
  local ix = index.new(root, "obsidian")
  for i = 1, 5000 do
    ix:set(("d%d/Note %d.md"):format(i % 50, (i * 7919) % 5000), {})
  end
  local s = vim.uv.hrtime()
  local items = complete.items(ix, "a.md", "[[", 0, 2)
  local ms = (vim.uv.hrtime() - s) / 1e6
  T.eq(#items, 5000)
  T.eq(items[1].label, "Note 0")
  T.eq(items[5000].label, "Note 999")
  io.write(("  completion 5000 notes: %.2f ms\n"):format(ms))
  assert(ms < 25, ("completion %.1f ms, budget 25"):format(ms))
end)

T.test("note completion tracks ambiguity transitions when notes and attachments change", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("a/Same.md", {})
  ix:set("z/Other.md", {})
  T.eq(labels(complete.items(ix, "z/Other.md", "[[", 0, 2)), { "Other", "Same" })

  -- Adding a colliding note switches both to rel paths and re-sorts them.
  ix:set("b/same.md", {})
  local collided = complete.items(ix, "z/Other.md", "[[", 0, 2)
  T.eq(labels(collided), { "a/Same.md", "b/same.md", "Other" })
  T.eq(collided[1].detail, nil)

  -- Adding a third collision keeps all three as rel paths.
  ix:set("c/SAME.md", {})
  T.eq(labels(complete.items(ix, "z/Other.md", "[[", 0, 2)), { "a/Same.md", "b/same.md", "c/SAME.md", "Other" })

  -- Dropping back to two keeps rel paths; dropping to one restores the stem and detail.
  ix:remove("c/SAME.md")
  T.eq(labels(complete.items(ix, "z/Other.md", "[[", 0, 2)), { "a/Same.md", "b/same.md", "Other" })
  ix:remove("b/same.md")
  local resolved = complete.items(ix, "z/Other.md", "[[", 0, 2)
  T.eq(labels(resolved), { "Other", "Same" })
  T.eq(resolved[2].detail, "a/Same.md")

  -- An attachment whose full basename matches a note's stem also makes the note ambiguous.
  ix:set("sub/pic.png.md", {})
  T.eq(labels(complete.items(ix, "z/Other.md", "[[pic", 0, 5)), { "pic.png" })
  ix:add_other("img/pic.png")
  T.eq(labels(complete.items(ix, "z/Other.md", "[[pic", 0, 5)), { "sub/pic.png.md" })
  ix:remove("img/pic.png")
  T.eq(labels(complete.items(ix, "z/Other.md", "[[pic", 0, 5)), { "pic.png" })
end)
