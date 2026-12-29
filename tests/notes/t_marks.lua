local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local marks = require("rustim.notes.marks")
local parse = require("rustim.notes.parse")

local obsidian = flavor.get("obsidian")

local function compute(lines, profile, opts)
  profile = profile or obsidian
  return marks.compute(lines, parse.lines(lines, profile), 0, #lines, profile, opts or { nerd = false, width = 80 })
end

local function hide(s, e, row)
  return { row or 0, s, { end_col = e, conceal = "" } }
end

local function paint(s, e, group, row)
  return { row or 0, s, { end_col = e, hl_group = group } }
end

local function label(col, text)
  return { 0, col, { virt_text = { { text, "RustimNotesLink" } }, virt_text_pos = "inline" } }
end

local LINK, TAG, MARK = "RustimNotesLink", "RustimNotesTag", "RustimNotesMark"

local function case(name, line, expected, profile, opts)
  T.test(name, function()
    T.eq(compute({ line }, profile, opts), expected)
  end)
end

case("strong", "a **b** c", { hide(2, 4), hide(5, 7) })
case("emph", "*b*", { hide(0, 1), hide(2, 3) })
case("strike", "~~b~~", { hide(0, 2), hide(3, 5) })
case("code hides its padding too", "`` `b` ``", { hide(0, 3), hide(6, 9) })
case("mark", "==b==", { hide(0, 2), paint(2, 3, MARK), hide(3, 5) })
case("wiki shows the target", "[[Note]]", { hide(0, 2), paint(2, 6, LINK), hide(6, 8) })
case("wiki shows the alias", "[[Note|al]]", { hide(0, 7), paint(7, 9, LINK), hide(9, 11) })
case("link shows the text", "[t](a.md)", { hide(0, 1), paint(1, 2, LINK), hide(2, 9) })
case("image shows the alt text", "![t](a.png)", { hide(0, 2), paint(2, 3, LINK), hide(3, 11) })
case("a link without text stays readable", "![](a.png)", { paint(0, 10, LINK) })
case("embed is labelled", "![[Note]]", {
  label(0, "embed: "),
  hide(0, 3),
  paint(3, 7, LINK),
  hide(7, 9),
})
case("embed has an icon with a nerd font", "![[N]]", {
  label(0, "\u{f0214} "),
  hide(0, 3),
  paint(3, 4, LINK),
  hide(4, 6),
}, obsidian, { nerd = true, width = 80 })
case("url is highlighted", "<https://a.b>", { paint(1, 12, LINK) })
case("tag is highlighted", "a #tag", { paint(2, 6, TAG) })
case("comment is hidden", "a %%b%% c", { hide(2, 7) })
case("html comment is hidden", "a <!--b--> c", { hide(2, 10) }, flavor.get("gfm"))
case("block id is left alone", "a ^id", {})
case("emoji is left alone", ":smile:", {}, flavor.get("gfm"))

T.test("nothing on front, fence, code and comment lines", function()
  local lines = { "---", "k: **a**", "---", "``` **a**", "**a**", "```", "%%", "**a**", "%%" }
  T.eq(compute(lines), {})
end)

T.test("only rows in [first,last) are marked, on any text block", function()
  local lines = { "*a*", "# *b*", "- *c*", "*d*" }
  local got = marks.compute(lines, parse.lines(lines, obsidian), 1, 3, obsidian, { nerd = false, width = 80 })
  T.eq(got, { hide(2, 3, 1), hide(4, 5, 1), hide(2, 3, 2), hide(4, 5, 2) })
end)
