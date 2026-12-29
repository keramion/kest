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
    T.eq(kinds(src), { "front", "front", "front", "front", "para" })
    T.eq(field("ctx", src), { "front", "front", "front", "front", "text" })
  end
end)

T.test("unclosed or late frontmatter is not front", function()
  T.eq(kinds({ "---", "a: 1", "# h" }), { "para", "para", "heading" })
  T.eq(kinds({ "", "---", "a", "---" }), { "blank", "para", "para", "para" })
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
