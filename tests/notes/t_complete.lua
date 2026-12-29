local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local inline = require("rustim.notes.inline")
local complete = require("rustim.notes.complete")

local obsidian = flavor.profiles.obsidian
local gfm = flavor.profiles.gfm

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
