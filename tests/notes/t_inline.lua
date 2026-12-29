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
