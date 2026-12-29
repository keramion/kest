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

local function framed(body)
  local src = { "---" }
  vim.list_extend(src, body)
  src[#src + 1] = "---"
  return src
end

local function front(body)
  return doc(framed(body))
end

-- The text each recorded range covers, so that columns are checked against the source.
local function covered(src, tags)
  return vim.tbl_map(function(t)
    return src[t.line + 1]:sub(t.col + 1, t.end_col)
  end, tags)
end

T.test("props: scalars with and without quotes", function()
  local d = front({
    "title: My note",
    'a: "x # y: z"',
    "b: 'it''s'",
    'c: "say \\"hi\\" \\\\ there"',
    "with space: 1   # comment",
    "url: http://a.test/#top",
    "issue: Issue #12",
    "empty:",
    '"quoted key": v',
  })
  T.eq(d.props, {
    title = "My note", a = "x # y: z", b = "it's", c = 'say "hi" \\ there', ["with space"] = "1",
    url = "http://a.test/#top", issue = "Issue #12", empty = "", ["quoted key"] = "v",
  })
end)

T.test("props: flow and block lists", function()
  local d = front({
    "a: [x, 'y, z', \"w]\"] # c",
    "b: []",
    "c:",
    "  - one",
    "  # comment",
    "",
    '  - "two"',
    "d:",
    "- three",
    "- ",
    "e: # comment",
    "  - four",
  })
  T.eq(d.props, {
    a = { "x", "y, z", "w]" }, b = {}, c = { "one", "two" }, d = { "three" }, e = { "four" },
  })
end)

T.test("props: anything else stays the raw string", function()
  local d = front({
    "map:",
    "  k: v",
    "  l: w",
    "",
    "block: |",
    "  one",
    "",
    "  # two",
    "folded: >- ",
    "  x",
    "flow: {a: 1}",
    "nested: [[a], b]",
    "maps:",
    "  - k: v",
    "    l: w",
    "long: one",
    "  two",
  })
  T.eq(d.props, {
    map = "  k: v\n  l: w",
    block = "|\n  one\n\n  # two",
    folded = ">-\n  x",
    flow = "{a: 1}",
    nested = "[[a], b]",
    maps = "  - k: v\n    l: w",
    long = "one\n  two",
  })
end)

T.test("props: tags in every form, with columns", function()
  for _, case in ipairs({
    { { "tags: a, b" }, { "a", "b" }, { "a", "b" } },
    { { "tags: a" }, { "a" }, { "a" } },
    { { "tags: #a, #b/c" }, { "a", "b/c" }, { "#a", "#b/c" } },
    { { 'tags: "#a, b" # c' }, { "a", "b" }, { "#a", "b" } },
    { { "tags: [a, '#b', \"c\"]" }, { "a", "b", "c" }, { "a", "#b", "c" } },
    { { "tags:", "  - a", '  - "#ü"' }, { "a", "ü" }, { "a", "#ü" } },
    { { "tag: a", "tags: [b]" }, { "a", "b" }, { "a", "b" } },
  }) do
    local body, names, texts = case[1], case[2], case[3]
    local d = front(body)
    local msg = table.concat(body, " / ")
    T.eq(d.props, { tags = names }, msg)
    T.eq(each(d.tags, "name"), names, msg)
    T.eq(covered(framed(body), d.tags), texts, msg)
  end
end)

T.test("props: aliases are lists and keep their commas", function()
  T.eq(front({ "aliases: One, two" }).props, { aliases = { "One, two" } })
  T.eq(front({ "alias: 'A b'", "aliases:", "  - c" }).props, { aliases = { "A b", "c" } })
  T.eq(front({ "aliases: [x, y]" }).props, { aliases = { "x", "y" } })
end)

T.test("props: tags and aliases are lists even without usable values", function()
  for _, value in ipairs({ "", " ~", " null", " []", " {a: 1}", " |", " [a, b" }) do
    local d = front({ "tags:" .. value, "aliases:" .. value })
    T.eq({ d.props, d.tags }, { { tags = {}, aliases = {} }, {} }, value)
  end
  T.eq(front({ "tags:", "  - a: 1", "  - ok" }).props, { tags = { "ok" } })
end)

T.test("props: body tags follow frontmatter tags", function()
  local d = doc({ "---", "tags: a", "---", "#b" })
  T.eq(d.tags, { { name = "a", line = 1, col = 6, end_col = 7 }, { name = "b", line = 3, col = 0, end_col = 2 } })
end)

T.test("props: only from closed frontmatter", function()
  T.eq(doc({ "---", "a: 1" }).props, {})
  T.eq(doc({ "", "---", "a: 1", "---" }).props, {})
end)

T.test("props: malformed yaml never raises", function()
  local d = front({
    ": no key", "just text", "  orphan: 1", "- stray", 'a: "open', "b: [x, 'y]", "c: ]", "d:e",
    "f: 'x' y", "g: [,]", "h: [a] b", "\t", "i: *",
  })
  T.eq(d.props, { a = '"open', b = "[x, 'y]", c = "]", f = "'x' y", g = "[,]", h = "[a] b", i = "*" })
  local pool = { "---", "a:", " - ", "tags: [", '"', "'", "]", "[", ",", "#", ":", "  ", "|", "\\", "-" }
  math.randomseed(1)
  for _ = 1, 3000 do
    local body = {}
    for i = 1, math.random(0, 6) do
      local parts = {}
      for p = 1, math.random(0, 5) do
        parts[p] = pool[math.random(#pool)]
      end
      body[i] = table.concat(parts)
    end
    front(body)
  end
end)

T.test("props: long blank runs stay fast", function()
  local gap = string.rep(" ", 200000)
  local start = vim.uv.hrtime()
  front({ "a: x" .. gap .. "y", "tags: [p" .. gap .. "q]", "b:", "  - c" .. gap .. "d" })
  T.eq(vim.uv.hrtime() - start < 1e9, true)
end)

T.test("props: input through text.lines with CRLF and BOM", function()
  local lines = require("rustim.notes.text").lines('\239\187\191---\r\ntitle: "x"\r\ntags:\r\n  - a\r\n---\r\n#b\r\n')
  local d = doc(lines)
  T.eq(d.props, { title = "x", tags = { "a" } })
  T.eq(each(d.tags, "name"), { "a", "b" })
end)

-- A trailing-hash pattern backtracks quadratically on long space runs and hangs Neovim.
T.test("parse.document handles a heading with 20k spaces without quadratic slowdown", function()
  local src = { "# " .. string.rep(" ", 20000) .. "a" }
  local start = vim.uv.hrtime()
  local d = parse.document(src, obsidian)
  local elapsed_ms = (vim.uv.hrtime() - start) / 1e6
  T.eq(d.headings[1].text, "a")
  assert(elapsed_ms < 100, string.format("heading parse took %.1f ms", elapsed_ms))
end)

-- A naive fallback near MAX_LINE would leak links after `%%`.
T.test("parse.document hides links after an unclosed %% on a 4094-byte line", function()
  local line = string.rep("a", 4081) .. "%% [[secret]]"
  T.eq(#line, 4094)
  T.eq(parse.document({ line, "%%" }, obsidian).links, {})
end)

-- Otherwise `%%` inside backticks opens a comment block and hides the rest of the note.
T.test("parse.lines does not open a comment block from code-quoted %% on a 4094-byte line", function()
  local line = string.rep("a", 4086) .. " `%%` ok"
  T.eq(#line, 4094)
  local d = parse.document({ line, "# visible heading" }, obsidian)
  T.eq(#d.headings, 1)
  T.eq(d.headings[1].text, "visible heading")
end)

-- CommonMark 2.2 and 4.5: a leading tab expands to 4 columns.
T.test("parse.lines does not close a column-0 fence with a tab-indented fence line", function()
  T.eq(kinds({ "```lua", "\t```", "```", "# after" }, gfm), { "fence", "code", "fence", "heading" })
  T.eq(kinds({ "```", "  \t```", "```" }, gfm), { "fence", "code", "fence" })
end)

T.test("tab stops for fences count from the start of the line", function()
  T.eq(kinds({ "\t```" }, gfm), { "para" })
  -- Behind `> ` a tab reaches column 4, which is only two columns of indent.
  T.eq(kinds({ "> \t```", "> x", "> ```" }, gfm), { "fence", "code", "fence" })
  T.eq(kinds({ ">\t```", "> ```" }, gfm), { "fence", "fence" })
  T.eq(kinds({ ">\t\t```" }, gfm), { "para" })
  -- The item's content starts at column 4, so its closer may sit up to column 7.
  T.eq(kinds({ "-\t```", "\t  ```", "# after" }, gfm), { "fence", "fence", "heading" })
end)

-- CommonMark 4.2: a tab may follow the opening hashes as well as a space.
T.test("parse.lines recognizes an ATX heading separated by a tab", function()
  local L = parse.lines({ "#\tTitle" }, gfm)
  T.eq(L[1].kind, "heading")
  T.eq(L[1].level, 1)
end)

T.test("long blank runs stay fast in blank and closed headings", function()
  local gap = string.rep(" \t", 20000)
  local start = vim.uv.hrtime()
  local d = parse.document({ "#" .. gap, "#" .. gap .. "##" .. gap, "# a" .. gap .. "b", "```" .. gap .. "`" }, obsidian)
  local elapsed_ms = (vim.uv.hrtime() - start) / 1e6
  T.eq({ d.headings[1].text, d.headings[2].text }, { "", "" })
  assert(elapsed_ms < 500, string.format("took %.1f ms", elapsed_ms))
end)

T.test("closing_hashes needs a blank before the closing run", function()
  T.eq(parse.closing_hashes("# a ##  ", 1), 3)
  T.eq(parse.closing_hashes("# a\t#", 1), 3)
  T.eq(parse.closing_hashes("# #", 1), 1)
  T.eq(parse.closing_hashes("# a#", 1), nil)
  T.eq(parse.closing_hashes("# a", 1), nil)
  T.eq(parse.closing_hashes("#", 1), nil)
end)

-- Lines that open, close or interrupt every construct `lines` keeps state for.
local PIECES = {
  "", "", "text", "text", "  indented", "    code | x", "# head", "- - -",
  "```", "```lua", "~~~", "````", "  ```", "- ```", "1. ~~~", "> ```", "> > ```",
  "%%", "a %% b", "%% c %%", "<!--", "-->", "x --> <!--", "<!-- c -->",
  "---", "---", "...", "k: v",
  "> q", "> > q", ">", "> [!note] t", "> [!tip]-", "> - item",
  "- item", "* [ ] task", "  - nested", "      deep",
  "| a | b |", "|---|---|", "a | b", "-|-", "|:--|", "| c |", "> | a | b |", "> |---|---|",
  "[^1]: note",
}

local function random_lines(count)
  local out = {}
  for i = 1, count do
    out[i] = PIECES[math.random(#PIECES)]
  end
  return out
end

-- Replaces rows `[first, old_last)` in both a plain copy and the tracked result
-- and requires the latter to be what parsing from scratch gives.
local function edit(src, result, first, old_last, new, label)
  local after = vim.list_slice(src, 1, first)
  vim.list_extend(after, new)
  vim.list_extend(after, src, old_last + 1)
  parse.update(result, first, old_last, vim.list_slice(new))
  local fresh = parse.tracked(vim.list_slice(after), result.profile)
  if not vim.deep_equal(result, fresh) then
    error(("%s: rows [%d, %d) of %s replaced by %s: expected %s, got %s"):format(label, first, old_last,
      vim.inspect(src), vim.inspect(new), vim.inspect(fresh.L), vim.inspect(result.L)), 0)
  end
  T.eq(result.L, parse.lines(after, result.profile), label)
  return after
end

T.test("tracked gives the same classification as lines", function()
  local src = { "---", "a: 1", "---", "- ```", "  x", "  ```", "> %%", "> y", "| a |", "|---|" }
  T.eq(parse.tracked(src, obsidian).L, parse.lines(src, obsidian))
end)

T.test("update follows edits that open and close blocks and tables", function()
  local cases = {
    { { "a", "b", "c" }, 0, 0, { "```" } },
    { { "```", "b", "```", "c" }, 0, 1, {} },
    { { "---", "a", "b" }, 2, 3, { "---" } },
    { { "---", "a", "---", "b" }, 2, 3, {} },
    { { "a", "---", "b" }, 0, 1, { "---" } },
    { { "| a | b |", "|---|---|", "| 1 | 2 |", "| 3 | 4 |" }, 3, 4, {} },
    { { "| a | b |", "|---|---|", "| 1 | 2 |", "| 3 | 4 |" }, 1, 2, { "x" } },
    { { "h", "x", "| 1 | 2 |" }, 1, 2, { "|---|---|" } },
    { { "x", "| a |", "|---|", "| 1 |" }, 0, 0, { "new", "" } },
    { { "| a |", "|---|", "|---|", "| 1 |" }, 0, 1, {} },
    { { "> a", "> [!note]" }, 0, 1, { "b" } },
    { { "- a", "", "      ```", "x" }, 0, 1, { "b" } },
    { {}, 0, 0, { "%%", "a" } },
    { { "%%", "a" }, 0, 2, {} },
  }
  for i, case in ipairs(cases) do
    local src = case[1]
    edit(src, parse.tracked(vim.list_slice(src), obsidian), case[2], case[3], case[4], "case " .. i)
  end
end)

T.test("update equals a full parse for many random edits", function()
  for seed = 1, 1500 do
    math.randomseed(seed)
    local profile = seed % 4 == 0 and gfm or obsidian
    local src = random_lines(math.random(0, 24))
    if seed % 3 == 0 then
      table.insert(src, 1, "---")
    end
    local result = parse.tracked(vim.list_slice(src), profile)
    for step = 1, 12 do
      local first = math.random(8) == 1 and 0 or math.random(0, #src)
      local old_last = math.min(#src, first + math.random(0, 3))
      src = edit(src, result, first, old_last, random_lines(math.random(0, 3)), ("seed %d step %d"):format(seed, step))
    end
  end
end)

T.test("update leaves the rows far from an edit alone", function()
  local src = {}
  for _ = 1, 300 do
    vim.list_extend(src, { "## h", "```", "x", "```", "| a |", "|---|", "" })
  end
  local result = parse.tracked(src, obsidian)
  local before = vim.list_slice(result.L)
  parse.update(result, 700, 701, { "changed" })
  local replaced = 0
  for i, l in ipairs(result.L) do
    replaced = replaced + (rawequal(l, before[i]) and 0 or 1)
  end
  assert(replaced <= 2, replaced .. " rows were parsed again")
end)

T.test("frontmatter wikilinks and embeds are recorded with real byte columns", function()
  local src = {
    "---",
    'related: "[[b]]"',
    "embed: '![[i.png]]'",
    "plain: [[c#H|Alias]]",
    'pair: "[[d]] and [[e]]" # [[ignored]]',
    'list: ["[[f]]", "![[g.png]]"]',
    "block:",
    '  - "[[h]]"',
    "  - [[i]] # [[ignored2]]",
    "meta:",
    '  nested: "[[j]]"',
    "raw_list: [ [[k]] ]",
    "# [[comment_line]]",
    "md: [x](y.md) ![z](z.png) #t",
    "tags: [a]",
    "aliases: [One]",
    "---",
    "body [[body_link]]",
  }
  local d = doc(src, obsidian)
  local got = {}
  for _, l in ipairs(d.links) do
    got[#got + 1] = {
      kind = l.kind,
      target = l.target,
      anchor = l.anchor,
      alias = l.alias,
      line = l.line,
      text = src[l.line + 1]:sub(l.s + 1, l.e),
    }
  end
  T.eq(got, {
    { kind = "wiki", target = "b", line = 1, text = "[[b]]" },
    { kind = "embed", target = "i.png", line = 2, text = "![[i.png]]" },
    { kind = "wiki", target = "c", anchor = "H", alias = "Alias", line = 3, text = "[[c#H|Alias]]" },
    { kind = "wiki", target = "d", line = 4, text = "[[d]]" },
    { kind = "wiki", target = "e", line = 4, text = "[[e]]" },
    { kind = "wiki", target = "f", line = 5, text = "[[f]]" },
    { kind = "embed", target = "g.png", line = 5, text = "![[g.png]]" },
    { kind = "wiki", target = "h", line = 7, text = "[[h]]" },
    { kind = "wiki", target = "i", line = 8, text = "[[i]]" },
    { kind = "wiki", target = "j", line = 10, text = "[[j]]" },
    { kind = "wiki", target = "k", line = 11, text = "[[k]]" },
    { kind = "wiki", target = "body_link", line = 17, text = "[[body_link]]" },
  })
  T.eq(doc(src, gfm).links, {})
end)

T.test("frontmatter wikilinks use exact byte offsets after multibyte keys", function()
  local src = { "---", 'bezüg: "für [[b]]"', "---" }
  local d = doc(src, obsidian)
  T.eq(#d.links, 1)
  local l = d.links[1]
  T.eq(l.line, 1)
  T.eq(src[2]:sub(l.s + 1, l.e), "[[b]]")
  T.eq(src[2]:sub(l.inner_s + 1, l.inner_e), "b")
end)

T.test("rename updates a frontmatter wikilink (A2)", function()
  local root = T.vault({
    ["a.md"] = '---\nrelated: "[[b]]"\n---\nbody\n',
    ["b.md"] = "b\n",
  })
  local ix = require("rustim.notes.index").new(root, "obsidian")
  local done = false
  ix:build(function()
    done = true
  end)
  assert(vim.wait(10000, function()
    return done
  end))
  local R = require("rustim.notes.rename")
  local res = R.apply(ix, assert(R.plan(ix, { kind = "note", from = "b.md", to = "c.md" })))
  T.eq(res.failed, {})
  local content = io.open(root .. "/a.md"):read("*a")
  T.eq(content:find("[[b]]", 1, true), nil)
  T.eq(content:find("[[c]]", 1, true) ~= nil, true)
end)
