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
  T.eq(got, {
    hide(0, 2, 1),
    paint(2, 5, "RustimNotesH1", 1),
    hide(2, 3, 1),
    hide(4, 5, 1),
    hide(2, 3, 2),
    hide(4, 5, 2),
  })
end)

local function overlay(col, text, group, row, end_col)
  return { row or 0, col, { end_col = end_col, virt_text = { { text, group } }, virt_text_pos = "overlay" } }
end

local function inline_text(col, text, group)
  return { 0, col, { virt_text = { { text, group } }, virt_text_pos = "inline" } }
end

local RULE, QUOTE, TASK = "RustimNotesRule", "RustimNotesQuote", "RustimNotesTask"
local nerd = { nerd = true, width = 4 }
local narrow = { nerd = false, width = 4 }

for level = 1, 6 do
  case("heading " .. level, ("#"):rep(level) .. " T", {
    hide(0, level + 1),
    paint(level + 1, level + 2, "RustimNotesH" .. level),
  })
end
case("heading hides closing hashes", "  ## a ##", {
  hide(2, 5),
  paint(5, 6, "RustimNotesH2"),
  hide(6, 9),
})
case("heading of closing hashes only", "# #", { hide(0, 1), hide(1, 3) })
case("empty heading", "##", { hide(0, 2) })
case("seven hashes are text", "####### a", {})
case("heading keeps inline marks", "# *a*", {
  hide(0, 2),
  paint(2, 5, "RustimNotesH1"),
  hide(2, 3),
  hide(4, 5),
})

case("open task", "- [ ] a", { overlay(2, "[ ]", TASK, 0, 5) })
case("done task", "- [X] a", { overlay(2, "[x]", TASK, 0, 5) })
case("other task state", "1. [-] a", { overlay(3, "[-]", TASK, 0, 6) })
case("non-ascii task state", "- [é] a", { overlay(2, "[?]", TASK, 0, 6) })
case("open task icon", "- [ ]", { overlay(2, "\u{f0131}  ", TASK, 0, 5) }, obsidian, nerd)
case("done task icon", "- [x]", { overlay(2, "\u{f0132}  ", TASK, 0, 5) }, obsidian, nerd)
case("other task icon", "- [/]", { overlay(2, "\u{f0856}  ", TASK, 0, 5) }, obsidian, nerd)
case("no inline marks inside a checkbox", "- [*] a*", { overlay(2, "[*]", TASK, 0, 5) })

case("hr", "***", { overlay(0, "----", RULE) }, obsidian, narrow)
case("hr with a nerd font", " - - -", { overlay(1, "────", RULE) }, obsidian, nerd)

case("quote", "> a", { overlay(0, "|", QUOTE, 0, 1) })
case("nested quote", " > > a > b", { overlay(1, "|", QUOTE, 0, 2), overlay(3, "|", QUOTE, 0, 4) })
case("quote with a nerd font", ">a", { overlay(0, "│", QUOTE, 0, 1) }, obsidian, nerd)

T.test("quote bars run through quoted code", function()
  T.eq(compute({ "> ```", "> **a**", "> ```" }), {
    overlay(0, "|", QUOTE, 0, 1),
    overlay(0, "|", QUOTE, 1, 1),
    overlay(0, "|", QUOTE, 2, 1),
  })
end)

local function callout_marks(e, label_text, type)
  return {
    overlay(0, "|", QUOTE, 0, 1),
    inline_text(2, label_text, "RustimNotesCallout" .. type),
    hide(2, e),
  }
end

case("callout", "> [!tip] x", callout_marks(8, "! Tip", "Tip"))
case("callout alias", "> [!FAQ]", callout_marks(8, "! Question", "Question"))
case("unknown callout is a note", "> [!zzz]", callout_marks(8, "! Note", "Note"))
case("github keeps important apart", "> [!important]", callout_marks(14, "! Important", "Important"), flavor.get("gfm"))
case("folded callout", "> [!bug]-", callout_marks(9, "! Bug -", "Bug"))
case("unfolded callout", "> [!bug]+", callout_marks(9, "! Bug +", "Bug"))

T.test("callout icons and fold signs with a nerd font", function()
  local function text_of(line)
    return compute({ line }, obsidian, nerd)[2][3].virt_text[1][1]
  end
  T.eq(text_of("> [!bug]-"), "\u{f00e4} Bug \u{f0142}")
  T.eq(text_of("> [!zzz]+"), "\u{f03eb} Note \u{f0140}")
end)

case("open %% hides the rest", "a %% b **c**", { hide(2, 12) })
case("marks before an open %% stay", "*a* %% #t", { hide(0, 1), hide(2, 3), hide(4, 9) })
case("open %% after a list marker", "- %% [x]", { hide(2, 8) })
case("open %% after a checkbox", "- [ ] %% a", { overlay(2, "[ ]", TASK, 0, 5), hide(6, 10) })
case("open %% in a heading", "# a %% b #", { hide(0, 2), paint(2, 4, "RustimNotesH1"), hide(4, 10) })
case("open %% in a quote", "> a %% b", { overlay(0, "|", QUOTE, 0, 1), hide(4, 8) })
case("a mid-line <!-- is not a comment", "a <!-- b *c*", { hide(9, 10), hide(11, 12) })
case("%% is text in gfm", "a %% b", {}, flavor.get("gfm"))

T.test("parse records where an open comment hides a line", function()
  local function from(line)
    return parse.lines({ line }, obsidian)[1].hidden_from
  end
  T.eq(from("a %% b"), 2)
  T.eq(from("> <!-- x --> a %% b"), 15)
  T.eq(from("a `%%` b"), nil)
  T.eq(from("a %%b%% c"), nil)
  T.eq(from("a <!-- b"), nil)
  T.eq(from("%% b"), nil)
end)

T.test("ascii mode draws only ascii", function()
  local lines = {
    "# a", "- [é] b", "- [ ] c", "***", "> [!faq]- t", "", "> [!ü]+", "![[n]]", "a %% é",
  }
  local got = compute(lines, obsidian, narrow)
  assert(#got > 0)
  for _, mark in ipairs(got) do
    local drawn = mark[3].conceal or ""
    for _, chunk in ipairs(mark[3].virt_text or {}) do
      drawn = drawn .. chunk[1]
    end
    assert(not drawn:find("[\128-\255]"), drawn)
  end
end)

-- What each row looks like on screen once its marks are applied.
local function shown(lines, profile, opts, first, last)
  profile = profile or obsidian
  first, last = first or 0, last or #lines
  local got = marks.compute(lines, parse.lines(lines, profile), first, last, profile, opts or narrow)
  local out = {}
  for row = first, last - 1 do
    local line, before, instead, hidden = lines[row + 1], {}, {}, {}
    for _, mark in ipairs(got) do
      local col, m = mark[2], mark[3]
      if mark[1] == row then
        local drawn = ""
        for _, chunk in ipairs(m.virt_text or {}) do
          drawn = drawn .. chunk[1]
        end
        if m.virt_text_pos == "inline" then
          before[col] = (before[col] or "") .. drawn
        elseif m.virt_text_pos == "overlay" then
          instead[col] = drawn
          for i = col + 1, m.end_col - 1 do
            hidden[i] = true
          end
        elseif m.conceal then
          for i = col, m.end_col - 1 do
            hidden[i] = true
          end
        end
      end
    end
    local text = {}
    for col = 0, #line do
      text[#text + 1] = before[col] or ""
      if col < #line and not hidden[col] then
        text[#text + 1] = instead[col] or line:sub(col + 1, col + 1)
      end
    end
    out[#out + 1] = table.concat(text)
  end
  return out
end

local function tbl(name, lines, expected, profile, opts)
  T.test(name, function()
    T.eq(shown(lines, profile, opts), expected)
  end)
end

tbl("table aligns left, center, right and none",
  { "| l | c | r | n |", "|:--|:-:|--:|---|", "| long | long | long | long |", "|a|b|c|d|" }, {
    "| l    |  c   |    r | n    |",
    "|------|------|------|------|",
    "| long | long | long | long |",
    "| a    |  b   |    c | d    |",
  })

tbl("table padding already in the source does not count",
  { "| h      | h |", "|-------:|---|", "| abc    |   x   |" }, {
    "|   h | h |",
    "|-----|---|",
    "| abc | x |",
  })

tbl("table measures wide characters by display width",
  { "| a | b |", "|--:|---|", "| 日本 | é |" }, {
    "|    a | b |",
    "|------|---|",
    "| 日本 | é |",
  })

tbl("table measures what inline marks leave visible",
  { "| h | i |", "|--:|--:|", "| **b** | [[Note\\|al]] |", "| abc | ![[N]] |" }, {
    "|   h |        i |",
    "|-----|----------|",
    "|   b |       al |",
    "| abc | embed: N |",
  })

tbl("table without outer pipes and with empty cells",
  { "a | bb", "--|---", "| | x |" }, {
    " a | bb ",
    "---|----",
    "|   | x  |",
  })

tbl("table in a quote", { "> | a |", "> |---|", "> | bb |" }, {
  "| | a  |",
  "| |----|",
  "| | bb |",
})

tbl("table cells beyond the header stay as written", { "|a|", "|-|", "|bb| **c** |" }, {
  "| a  |",
  "|----|",
  "| bb | c |",
})

tbl("no inline construct reaches across table cells", { "| **a | b** |", "|---|---|" }, {
  "| **a | b** |",
  "|-----|-----|",
})

tbl("table hides what an open comment hides", { "| a | b |", "|---|---|", "| c %% d | e |" }, {
  "| a | b |",
  "|---|---|",
  "| c ",
})

tbl("table uses box characters with a nerd font", { "|a|", "|-|" }, {
  "│ a │",
  "│───│",
}, obsidian, nerd)

T.test("a partial range pads as the whole table does", function()
  local lines = { "text", "|h|i|", "|:-|-:|", "|a|b|", "|wider|**widest**|", "", "|x|", "|-|" }
  local whole = shown(lines)
  for row = 0, #lines - 1 do
    T.eq(shown(lines, nil, nil, row, row + 1), { whole[row + 1] }, "row " .. row)
  end
  T.eq(whole[4], "| a     |      b |")
  local got = marks.compute(lines, parse.lines(lines, obsidian), 3, 4, obsidian, narrow)
  for _, mark in ipairs(got) do
    T.eq(mark[1], 3)
  end
end)

T.test("table bars are overlays and padding is inline", function()
  local got = compute({ "|a|", "|-|" })
  T.eq(got[1], overlay(0, "|", RULE, 0, 1))
  T.eq(got[2], { 0, 1, { virt_text = { { " " } }, virt_text_pos = "inline" } })
end)

-- Padding, concealing and overlays meet on the same bytes, and only the screen
-- shows how Neovim combines them.
T.test("a drawn table lines up on screen", function()
  local lines = { "| h | i | j |", "|:-:|--:|---|", "| **bold** | ![[N]] | |", "|x|y|日本|" }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.wo.conceallevel, vim.wo.concealcursor, vim.wo.wrap = 2, "n", false
  local ns = vim.api.nvim_create_namespace("t_marks")
  for _, mark in ipairs(compute(lines, obsidian, { nerd = true, width = 80 })) do
    vim.api.nvim_buf_set_extmark(buf, ns, mark[1], mark[2], mark[3])
  end
  vim.cmd("redraw!")
  local screen = {}
  for row = 1, #lines do
    local text = {}
    for col = 1, 30 do
      text[#text + 1] = vim.fn.screenstring(row, col)
    end
    screen[row] = vim.trim(table.concat(text))
  end
  T.eq(screen, {
    "│  h   │   i │ j    │",
    "│──────│─────│──────│",
    "│ bold │ 󰈔 N │      │",
    "│  x   │   y │ 日本 │",
  })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local function screen_row(line, profile, opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  vim.api.nvim_set_current_buf(buf)
  vim.wo.conceallevel, vim.wo.concealcursor, vim.wo.wrap = 2, "n", false
  local ns = vim.api.nvim_create_namespace("t_marks_row")
  for _, mark in ipairs(compute({ line }, profile, opts)) do
    vim.api.nvim_buf_set_extmark(buf, ns, mark[1], mark[2], mark[3])
  end
  vim.cmd("redraw!")
  local chars = {}
  for col = 1, 30 do
    chars[#chars + 1] = vim.fn.screenstring(1, col)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  return (table.concat(chars):gsub(" +$", ""))
end

T.test("a link, image or mark is never concealed to nothing", function()
  local cases = {
    { "[%%x%%](a.md)", obsidian },
    { "[[a|%%x%%]]", obsidian },
    { "[<!--x-->](a.md)", flavor.get("gfm") },
    { "![%%x%%](a.png)", obsidian },
    { "==%%x%%==", obsidian },
  }
  for _, c in ipairs(cases) do
    T.eq(screen_row(c[1], c[2], narrow), c[1])
  end
end)

T.test("a construct left as written still lets its wrapper be drawn", function()
  T.eq(screen_row("**==%%x%%==**", obsidian, narrow), "==%%x%%==")
  T.eq(shown({ "| [%%x%%](a) |", "|---|" })[1], "| [%%x%%](a) |")
end)

T.test("wide-character task states are concealed with their whole brackets", function()
  T.eq(screen_row("- [日] hi", obsidian, narrow), "- [?] hi")
  T.eq(screen_row("- [😀] hi", obsidian, narrow), "- [?] hi")
  local nerd_row = screen_row("- [日] hi", obsidian, nerd)
  assert(not nerd_row:find("]", 1, true), "stray closing bracket left visible: " .. nerd_row)
end)

T.test("shared cache matches uncached output and invalidates widths when nerd changes", function()
  local inline = require("rustim.notes.inline")
  local lines = { "| h | i |", "|--:|---|", "| **b** | ![[Note]] |", "", "**x** ==%%y%%==" }
  local L = parse.lines(lines, obsidian)
  local cache = {}

  local uncached_text = marks.compute(lines, L, 0, #lines, obsidian, narrow)
  local cached_text = marks.compute(lines, L, 0, #lines, obsidian, narrow, cache)
  T.eq(cached_text, uncached_text)

  local scans, scan = 0, inline.scan
  inline.scan = function(...)
    scans = scans + 1
    return scan(...)
  end
  local ok, err = pcall(function()
    T.eq(marks.compute(lines, L, 0, #lines, obsidian, narrow, cache), uncached_text)
    T.eq(scans, 0, "cached lines must not be rescanned")
  end)
  inline.scan = scan
  assert(ok, err)

  -- Switching nerd mode changes embed width, so table column widths must be recomputed.
  local uncached_nerd = marks.compute(lines, L, 0, #lines, obsidian, nerd)
  local cached_nerd = marks.compute(lines, L, 0, #lines, obsidian, nerd, cache)
  T.eq(cached_nerd, uncached_nerd)
end)
