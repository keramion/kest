local T = require("helpers")
local inline = require("rustim.notes.inline")
-- Code spans are the same in every flavor.
local profile = {}

local function scan(line)
  return inline.scan(line, profile)
end

local function code(s, e, inner_s, inner_e)
  return { kind = "code", s = s, e = e, inner_s = inner_s, inner_e = inner_e }
end

T.test("a code span reports its delimiters and its content", function()
  T.eq(scan("a `b` c"), { code(2, 5, 3, 4) })
end)

T.test("spans come back in order", function()
  T.eq(scan("`a` `b`"), { code(0, 3, 1, 2), code(4, 7, 5, 6) })
end)

T.test("a double-backtick span may contain a backtick", function()
  T.eq(scan("``a`b``"), { code(0, 7, 2, 5) })
end)

T.test("one padding space on each side is not visible text", function()
  T.eq(scan("`` ` ``"), { code(0, 7, 3, 4) })
  T.eq(scan("`  a  `"), { code(0, 7, 2, 5) })
  T.eq(scan("` a`"), { code(0, 4, 1, 3) })
  T.eq(scan("`  `"), { code(0, 4, 1, 3) })
end)

T.test("an unclosed backtick gives nothing", function()
  T.eq(scan("a `b c"), {})
  T.eq(scan("``a`"), {})
end)

T.test("an unclosed run does not hide a later span", function()
  T.eq(scan("`` a `b`"), { code(5, 8, 6, 7) })
end)

T.test("an escaped backtick opens nothing", function()
  T.eq(scan("\\`a`"), {})
end)

T.test("an escaped backslash leaves the backtick active", function()
  T.eq(scan("\\\\`a`"), { code(2, 5, 3, 4) })
end)

T.test("only the first backtick of an escaped run is literal", function()
  T.eq(scan("\\``a`"), { code(2, 5, 3, 4) })
end)

T.test("a backslash does not escape the closing backtick", function()
  T.eq(scan("`a\\` b"), { code(0, 4, 1, 3) })
end)

T.test("a line over MAX_LINE bytes is not parsed", function()
  T.eq(inline.MAX_LINE, 4096)
  T.eq(scan("`a`" .. string.rep("x", 4997)), {})
  T.eq(scan("`a`" .. string.rep("x", 4094)), {})
  T.eq(scan("`a`" .. string.rep("x", 4093)), { code(0, 3, 1, 2) })
end)

T.test("is_escaped counts the backslashes before a byte", function()
  T.eq(inline.is_escaped("a*", 1), false)
  T.eq(inline.is_escaped("\\*", 1), true)
  T.eq(inline.is_escaped("\\\\*", 2), false)
  T.eq(inline.is_escaped("\\\\\\*", 3), true)
  T.eq(inline.is_escaped("*", 0), false)
end)

T.test("in_code covers a span with its delimiters", function()
  local spans = scan("a `b` c")
  T.eq(inline.in_code(spans, 1), false)
  T.eq(inline.in_code(spans, 2), true)
  T.eq(inline.in_code(spans, 4), true)
  T.eq(inline.in_code(spans, 5), false)
end)

local obsidian = { name = "obsidian", wikilinks = true }
local gfm = { name = "gfm", wikilinks = false }

local function wiki(line)
  return inline.scan(line, obsidian)
end

T.test("a wiki link splits into target, anchor and alias", function()
  T.eq(wiki("[[N#H|x]]"), {
    { kind = "wiki", s = 0, e = 9, inner_s = 6, inner_e = 7, target = "N", anchor = "H", alias = "x" },
  })
end)

T.test("an embed includes its exclamation mark", function()
  T.eq(wiki("![[i.png]]"), {
    { kind = "embed", s = 0, e = 10, inner_s = 3, inner_e = 8, target = "i.png" },
  })
end)

T.test("a link within the same note has an empty target", function()
  T.eq(wiki("[[#H]]"), {
    { kind = "wiki", s = 0, e = 6, inner_s = 2, inner_e = 4, target = "", anchor = "H" },
  })
end)

T.test("a block anchor keeps its caret", function()
  T.eq(wiki("[[N#^id]]"), {
    { kind = "wiki", s = 0, e = 9, inner_s = 2, inner_e = 7, target = "N", anchor = "^id" },
  })
end)

T.test("the escaped pipe of a table cell separates the alias", function()
  T.eq(wiki("[[a\\|b]]"), {
    { kind = "wiki", s = 0, e = 8, inner_s = 5, inner_e = 6, target = "a", alias = "b" },
  })
end)

T.test("a link without target or anchor gives nothing", function()
  T.eq(wiki("[[]]"), {})
  T.eq(wiki("[[ ]]"), {})
  T.eq(wiki("![[ ]]"), {})
  local padded = wiki("[[ N # H |x]]")[1]
  T.eq({ padded.target, padded.anchor, padded.alias }, { "N", "H", "x" })
  T.eq(wiki("[[|x]]"), {})
end)

T.test("a flavor without wiki links finds none", function()
  T.eq(inline.scan("[[N]] ![[i.png]]", gfm), {})
end)

T.test("an escaped bracket opens or closes no link", function()
  T.eq(wiki("\\[[x]]"), {})
  T.eq(wiki("[[x\\]]"), {})
end)

T.test("an escaped backslash leaves the link active", function()
  T.eq(wiki("\\\\[[x]]"), {
    { kind = "wiki", s = 2, e = 7, inner_s = 4, inner_e = 5, target = "x" },
  })
end)

T.test("an escaped exclamation mark leaves a plain link", function()
  T.eq(wiki("\\![[x]]"), {
    { kind = "wiki", s = 2, e = 7, inner_s = 4, inner_e = 5, target = "x" },
  })
end)

T.test("nothing inside backticks is a link", function()
  T.eq(wiki("`[[x]]`"), { code(0, 7, 1, 6) })
  T.eq(wiki("`![[x]]`"), { code(0, 8, 1, 7) })
end)

T.test("wiki links and code spans come back in order", function()
  T.eq(wiki("[[a]] `b` [[c]]"), {
    { kind = "wiki", s = 0, e = 5, inner_s = 2, inner_e = 3, target = "a" },
    code(6, 9, 7, 8),
    { kind = "wiki", s = 10, e = 15, inner_s = 12, inner_e = 13, target = "c" },
  })
end)
