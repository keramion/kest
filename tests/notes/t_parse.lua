local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local inline = require("rustim.notes.inline")
local parse = require("rustim.notes.parse")

local obsidian, gfm = flavor.profiles.obsidian, flavor.profiles.gfm

local function field(name, src, profile)
  local out = {}
  for i, l in ipairs(parse.lines(src, profile or obsidian)) do
    out[i] = l[name]
  end
  return out
end

local function kinds(src, profile)
  return field("kind", src, profile)
end

T.test("blank and para, with quote and text_col", function()
  T.eq(parse.lines({ "a", "", "  \t", "  b" }, gfm), {
    { ctx = "text", kind = "para", quote = 0, text_col = 0 },
    { ctx = "text", kind = "blank", quote = 0, text_col = 0 },
    { ctx = "text", kind = "blank", quote = 0, text_col = 3 },
    { ctx = "text", kind = "para", quote = 0, text_col = 2 },
  })
  T.eq(parse.lines({}, gfm), {})
end)

T.test("headings need one to six # and a space or the end", function()
  local src = { "# a", "###### b", "##", "####### c", "#d", "   ## e", "    # f" }
  T.eq(kinds(src), { "heading", "heading", "heading", "para", "para", "heading", "para" })
  T.eq(field("level", src), { 1, 6, 2, nil, nil, 2 })
  T.eq(field("text_col", src)[6], 3)
end)

T.test("fenced code with backticks and tildes", function()
  local src = { "```lua title", "# x", "```", "~~~", "```", "~~~", "after" }
  T.eq(kinds(src), { "fence", "code", "fence", "fence", "code", "fence", "para" })
  T.eq(field("ctx", src), { "fence", "code", "fence", "fence", "code", "fence", "text" })
  T.eq(field("lang", src), { "lua" })
end)

T.test("a fence inside a longer fence does not close it", function()
  local src = { "````md", "```lua", "x", "```", "`````", "# h" }
  T.eq(kinds(src), { "fence", "code", "code", "code", "fence", "heading" })
end)

T.test("closing fences carry no info string", function()
  T.eq(kinds({ "```", "``` lua", "```  " }), { "fence", "code", "fence" })
end)

T.test("an unclosed fence runs to the end", function()
  T.eq(kinds({ "~~~", "# a", "", "%%" }), { "fence", "code", "code", "code" })
end)

T.test("not a fence: short run, inline code, deep indent", function()
  T.eq(kinds({ "``", "```a``` b", "    ```", "# h" }), { "para", "para", "para", "heading" })
end)

T.test("frontmatter closed by --- or ...", function()
  for _, close in ipairs({ "---", "..." }) do
    local src = { "---", "a: 1", "# c", close, "---" }
    T.eq(kinds(src), { "front", "front", "front", "front", "hr" })
    T.eq(field("ctx", src), { "front", "front", "front", "front", "text" })
  end
end)

T.test("unclosed or late frontmatter is not front", function()
  T.eq(kinds({ "---", "a: 1", "# h" }), { "hr", "para", "heading" })
  T.eq(kinds({ "", "---", "a", "---" }), { "blank", "hr", "para", "hr" })
end)

T.test("%% blocks span lines", function()
  local src = { "%%", "# a", "```", "%%", "# b" }
  T.eq(kinds(src), { "comment", "comment", "comment", "comment", "heading" })
  T.eq(field("ctx", src), { "comment", "comment", "comment", "comment", "text" })
end)

T.test("%% after text keeps that line and hides the next ones", function()
  T.eq(kinds({ "# t %% x", "# a", "y %%", "# b" }), { "heading", "comment", "comment", "heading" })
end)

T.test("%% can close and reopen on one line", function()
  T.eq(kinds({ "%%", "%% a %%", "# x", "%%", "# b" }), { "comment", "comment", "comment", "comment", "heading" })
end)

T.test("%% that inline syntax does not treat as a comment opens no block", function()
  for _, line in ipairs({ "%% a %%", "`%%`", "\\%%", "http://a.test/%%20", "[a](x%%y)" }) do
    T.eq(kinds({ line, "# h" }), { "para", "heading" }, line)
  end
end)

T.test("%% on a line too long for inline parsing", function()
  local long = string.rep("x", inline.MAX_LINE)
  T.eq(kinds({ "%%" .. long, "# a" }), { "comment", "comment" })
  T.eq(kinds({ "%%" .. long .. "%%", "# a" }), { "para", "heading" })
end)

T.test("%% is plain text without profile.comments", function()
  T.eq(kinds({ "%%", "# a" }, gfm), { "para", "heading" })
end)

T.test("html comment blocks in every profile", function()
  for _, profile in ipairs({ obsidian, gfm }) do
    local src = { "<!-- a", "# b", "```", "c -->", "# d" }
    T.eq(kinds(src, profile), { "comment", "comment", "comment", "comment", "heading" })
  end
end)

T.test("one-line or mid-line html comments open no block", function()
  for _, line in ipairs({ "<!-- a -->", "<!-->", "<!-- %% -->", "use <!-- here", "`<!--`" }) do
    T.eq(kinds({ line, "# h" }), { "para", "heading" }, line)
  end
  T.eq(kinds({ "<!-- a --> <!--", "# b" }), { "comment", "comment" })
end)

T.test("comment openers inside fences and frontmatter are ignored", function()
  T.eq(kinds({ "---", "a: '%%'", "---", "```", "<!--", "```", "# h" }),
    { "front", "front", "front", "fence", "code", "fence", "heading" })
end)

T.test("quote depth and text_col, at most three spaces before >", function()
  local src = { "> a", ">b", "> > c", ">> d", "   > e", "    > f", ">" }
  T.eq(field("quote", src), { 1, 1, 2, 2, 1, 0, 1 })
  T.eq(field("text_col", src), { 2, 1, 4, 3, 5, 4, 1 })
  T.eq(kinds(src), { "para", "para", "para", "para", "para", "para", "blank" })
end)

T.test("headings and comment blocks inside quotes", function()
  local src = { "> # h", "> %%", "> # x", "> %%", "> # y" }
  T.eq(kinds(src), { "heading", "comment", "comment", "comment", "heading" })
  T.eq(field("text_col", src), { 2, 2, 2, 2, 2 })
end)

T.test("fences inside quotes", function()
  local src = { "> ```lua", "> > x", "> ```", "> # h" }
  T.eq(kinds(src), { "fence", "code", "fence", "heading" })
  T.eq(field("quote", src), { 1, 1, 1, 1 })
  T.eq(field("text_col", src), { 2, 2, 2, 2 })
  T.eq(field("lang", src), { "lua" })
end)

T.test("leaving a quote ends its fence and comment", function()
  T.eq(kinds({ "> ```", "> x", "# h" }), { "fence", "code", "heading" })
  T.eq(kinds({ "> ```", "", "```", "# x" }), { "fence", "blank", "fence", "code" })
  T.eq(kinds({ "> <!--", "# h" }), { "comment", "heading" })
  T.eq(kinds({ "```", "> ```", "```" }), { "fence", "code", "fence" })
end)

T.test("bullet and ordered list items", function()
  local src = { "- a", "  * b", "    + c", "1. d", "12) e", "-", "-a", "1.a", "1234567890. f" }
  T.eq(kinds(src), { "item", "item", "item", "item", "item", "item", "para", "para", "para" })
  T.eq(field("marker", src), { "-", "*", "+", "1.", "12)", "-" })
  T.eq(field("indent", src), { 0, 2, 4, 0, 0, 0 })
  T.eq(field("text_col", src), { 2, 4, 6, 3, 4, 1, 0, 0, 0 })
end)

T.test("task state is any single character", function()
  local src = { "- [ ] a", "- [x] b", "1. [/] c", "- [ü]", "- [xx] d", "- [a](u)", "- [[n]]", "[x] e" }
  T.eq(field("task", src), { " ", "x", "/", "ü" })
  T.eq(kinds(src)[8], "para")
end)

T.test("text_col of a quoted task points at its box", function()
  T.eq(parse.lines({ "> - [ ] x" }, gfm), {
    { ctx = "text", kind = "item", quote = 1, text_col = 4, indent = 0, marker = "-", task = " " },
  })
end)

T.test("callouts on the first line of a quote", function()
  local src = { "> [!NOTE]", "> [!tip]", "", "> [!my type]- Title", "> > [!faq]+  T", "", "[!note]" }
  T.eq(field("callout", src), {
    [1] = { type = "note", title_col = 9 },
    [4] = { type = "my type", fold = "-", title_col = 14 },
    [5] = { type = "faq", fold = "+", title_col = 13 },
  })
end)

T.test("gfm knows only the five github callouts", function()
  for _, type in ipairs({ "note", "tip", "important", "warning", "caution" }) do
    T.eq(field("callout", { "> [!" .. type .. "]" }, gfm)[1].type, type)
  end
  T.eq(field("callout", { "> [!faq]" }, gfm), {})
end)

T.test("not a callout", function()
  T.eq(field("callout", { "> [!note](u)" }), {})
  T.eq(field("callout", { "> ```", "> [!note]", "> ```" }), {})
end)

T.test("horizontal rules win over list items", function()
  local src = { "", "---", "* * *", "___", "  - - -", "> ***", "--", "-*-", "    ---" }
  T.eq(kinds(src), { "blank", "hr", "hr", "hr", "hr", "hr", "para", "para", "para" })
end)

T.test("footnote definitions", function()
  local src = { "[^a]: x", "> [^long-1]:", "[^a] x", "[^]: x", "    [^a]: x" }
  T.eq(kinds(src), { "footnote", "footnote", "para", "para", "para" })
end)

T.test("table with alignment and an escaped pipe", function()
  local src = { "x", "| a | b\\|c | d | e |", "|:--|:-:|--:|---|", "| 1 | 2 |", "3", "", "4" }
  local L = parse.lines(src, obsidian)
  T.eq(kinds(src), { "para", "table", "table", "table", "table", "blank", "para" })
  local align = { "left", "center", "right", "none" }
  T.eq(L[2].table, {
    first = 1, last = 5, row = "head", align = align,
    cells = { { s = 1, e = 4 }, { s = 5, e = 11 }, { s = 12, e = 15 }, { s = 16, e = 19 } },
  })
  T.eq(L[3].table.row, "delim")
  T.eq(L[4].table, {
    first = 1, last = 5, row = "body", align = align, cells = { { s = 1, e = 4 }, { s = 5, e = 8 } },
  })
  T.eq(L[5].table.cells, { { s = 0, e = 1 } })
end)

T.test("tables without outer pipes, in quotes", function()
  local src = { "> a | b", "> --|--", "> c | d", "e | f" }
  local L = parse.lines(src, gfm)
  T.eq(kinds(src, gfm), { "table", "table", "table", "para" })
  T.eq(L[1].table.cells, { { s = 2, e = 4 }, { s = 5, e = 7 } })
  T.eq({ L[1].table.first, L[1].table.last }, { 0, 3 })
end)

T.test("a block start ends a table", function()
  for _, line in ipairs({ "# h", "- a", "> q", "```", "---", "[^a]: x", "    code" }) do
    T.eq(kinds({ "|a|", "|-|", line })[3] ~= "table", true, line)
  end
end)

T.test("pipe lines without a matching delimiter row are para", function()
  T.eq(kinds({ "a | b", "c | d" }), { "para", "para" })
  T.eq(kinds({ "| a | b |", "|---|" }), { "para", "para" })
  T.eq(kinds({ "a", "---" }), { "para", "hr" })
  T.eq(kinds({ "|a|", "> |-|" }), { "para", "para" })
  T.eq(kinds({ "```", "|a|", "|-|", "```" }), { "fence", "code", "code", "fence" })
end)

T.test("a fence on a list item line or under it does not swallow the note", function()
  local parse_lines = require("rustim.notes.parse").lines
  local profile = require("rustim.notes.flavor").get("gfm")
  local function kinds(src)
    return vim.tbl_map(function(line)
      return line.kind
    end, parse_lines(src, profile))
  end
  T.eq(kinds({ "- ```sh", "  ls", "  ```", "after" }), { "fence", "code", "fence", "para" })
  T.eq(kinds({ "- a", "    ```", "    x", "    ```", "after" }), { "item", "fence", "code", "fence", "para" })
  T.eq(kinds({ "```", "    ```", "```", "after" }), { "fence", "code", "fence", "para" })
end)

local function doc(src, profile)
  return parse.document(src, profile or obsidian)
end

local function each(list, name)
  return vim.tbl_map(function(item)
    return item[name]
  end, list)
end

local EMPTY = { props = {}, headings = {}, links = {}, tags = {}, blocks = {}, tasks = {} }

T.test("document of an empty note", function()
  T.eq(doc({}), EMPTY)
end)

T.test("document extracts nothing from code, frontmatter or comments", function()
  local hidden = "# h [[w]] ![[e]] [a](u) ![i](p) #tag ^id"
  T.eq(doc({
    "---", hidden, "---",
    "```", hidden, "- [ ] t", "```",
    "%%", hidden, "- [ ] t", "%%",
    "<!--", hidden, "-->",
    "`[[w]] #tag ^id`",
    "%% [[w]] #tag %%",
    "<!-- [[w]] #tag -->",
    "> <!-- [[w]] --> <!-- #tag -->",
  }), EMPTY)
end)

T.test("document stops at a comment that the line leaves open", function()
  local d = doc({ "# A [[in]] %% [[out]] #no", "[[hidden]]", "%%", "- [ ] t #yes %% ^no", "%%" })
  T.eq(each(d.headings, "text"), { "A in" })
  T.eq(each(d.links, "target"), { "in" })
  T.eq(each(d.tags, "name"), { "yes" })
  T.eq(d.blocks, {})
  T.eq(each(d.tasks, "line"), { 3 })
end)

T.test("document keeps what follows a leading html comment", function()
  T.eq(each(doc({ "<!-- [[a]] --> [[b]]" }).links, "target"), { "b" })
end)

T.test("document headings", function()
  local d = doc({ "# A [[b|c]]", "> ### x ###", "## *e* `f` [g](h) ==i== %%j%% ^k", "#", "# C#", "# a \\* b" })
  T.eq(d.headings[1], { level = 1, text = "A c", line = 0, slug = "a-c" })
  T.eq(d.headings[2], { level = 3, text = "x", line = 1, slug = "x" })
  T.eq(each(d.headings, "text"), { "A c", "x", "e f g i", "", "C#", "a * b" })
end)

T.test("document numbers repeated slugs without collisions", function()
  local d = doc({ "# a", "# A", "# a-1", "## a" })
  T.eq(each(d.headings, "slug"), { "a", "a-1", "a-1-1", "a-2" })
end)

T.test("document links", function()
  local d = doc({ "x [[n#h|al]] ![[e]]", "- [t](p.md#s) ![i](i.png)", "http://a.test #t" })
  T.eq(each(d.links, "kind"), { "wiki", "embed", "link", "image" })
  T.eq(each(d.links, "line"), { 0, 0, 1, 1 })
  T.eq(d.links[1], {
    kind = "wiki", s = 2, e = 12, inner_s = 8, inner_e = 10,
    target = "n", anchor = "h", alias = "al", line = 0,
  })
end)

T.test("document tags, also in headings", function()
  local d = doc({ "# h #one", "| #two |" })
  T.eq(d.tags, { { name = "one", line = 0, col = 4, end_col = 8 }, { name = "two", line = 1, col = 2, end_col = 6 } })
  T.eq(d.headings[1].text, "h #one")
end)

T.test("document blocks and tasks", function()
  local d = doc({ "text ^ab-1", "> - [x] done ^t", "1. [ ] open" })
  T.eq(d.blocks, { { id = "ab-1", line = 0 }, { id = "t", line = 1 } })
  T.eq(d.tasks, { { line = 1, col = 4, state = "x" }, { line = 2, col = 3, state = " " } })
end)

T.test("document follows the profile", function()
  local d = doc({ "# :tada: [[w]] #t ^b" }, gfm)
  T.eq(d.headings[1].text, "tada [[w]] #t ^b")
  T.eq({ d.links, d.tags, d.blocks }, { {}, {}, {} })
end)
