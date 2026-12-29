local T = require("helpers")
local flavor = require("rustim.notes.flavor")

T.test("profiles match contract flags", function()
  T.eq(flavor.profiles.obsidian, {
    name = "obsidian",
    wikilinks = true,
    tags = true,
    mark = true,
    comments = true,
    block_ids = true,
    emoji = false,
    hard_breaks = true,
    callouts = "all",
  })
  T.eq(flavor.profiles.gfm, {
    name = "gfm",
    wikilinks = false,
    tags = false,
    mark = false,
    comments = false,
    block_ids = false,
    emoji = true,
    hard_breaks = false,
    callouts = "github",
  })
end)

T.test("get returns known profiles and falls back to gfm", function()
  T.eq(flavor.get("obsidian"), flavor.profiles.obsidian)
  T.eq(flavor.get("gfm"), flavor.profiles.gfm)
  T.eq(flavor.get("unknown"), flavor.profiles.gfm)
  T.eq(flavor.get(""), flavor.profiles.gfm)
  T.eq(flavor.get(nil), flavor.profiles.gfm)
  T.eq(flavor.get("OBSIDIAN"), flavor.profiles.gfm)
end)

T.test("slug folds, drops ASCII punctuation, and turns spaces into hyphens", function()
  T.eq(flavor.slug("A, b!"), "a-b")
  T.eq(flavor.slug("a_b-c 123"), "a_b-c-123")
  T.eq(flavor.slug(""), "")
  T.eq(flavor.slug("a\tb"), "ab")
  T.eq(flavor.slug("  a  b  "), "--a--b--")
end)

T.test("slug handles non-ASCII letters, punctuation, and blanks", function()
  T.eq(flavor.slug("Über Ärger"), "über-ärger")
  T.eq(flavor.slug("a — b"), "a--b")
  T.eq(flavor.slug("a’b"), "ab")
  T.eq(flavor.slug("a\u{00a0}b"), "ab")
  T.eq(flavor.slug("中文 标题"), "中文-标题")
end)
