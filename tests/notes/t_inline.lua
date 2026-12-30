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
  T.eq(inline.MAX_LINE, 65536)
  T.eq(scan("`a`" .. string.rep("x", 65534)), {})
  T.eq(scan("`a`" .. string.rep("x", 65533)), { code(0, 3, 1, 2) })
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

local function md(kind, s, e, inner_s, inner_e, target, anchor)
  return { kind = kind, s = s, e = e, inner_s = inner_s, inner_e = inner_e, target = target, anchor = anchor }
end

local function bare(s, e, target)
  return md("url", s, e, s, e, target)
end

T.test("link text may contain balanced brackets", function()
  T.eq(scan("[a [b] c](x.md)"), { md("link", 0, 15, 1, 8, "x.md") })
end)

T.test("a destination may contain balanced parentheses", function()
  T.eq(scan("[w](u_(x).md)"), { md("link", 0, 13, 1, 2, "u_(x).md") })
end)

T.test("target and anchor split at the first hash, as written", function()
  T.eq(scan("[n](my%20note.md#a-b)"), { md("link", 0, 21, 1, 2, "my%20note.md", "a-b") })
  T.eq(scan("[t](#a)"), { md("link", 0, 7, 1, 2, "", "a") })
  T.eq(scan("[t](a#b#c)"), { md("link", 0, 10, 1, 2, "a", "b#c") })
end)

T.test("an angle destination may contain spaces", function()
  T.eq(scan("[s](<a b.md>)"), { md("link", 0, 13, 1, 2, "a b.md") })
end)

T.test("an image includes its exclamation mark", function()
  T.eq(scan("![alt](i.png)"), { md("image", 0, 13, 2, 5, "i.png") })
  T.eq(scan("\\![a](i.png)"), { md("link", 2, 12, 3, 4, "i.png") })
end)

T.test("a title is allowed and ignored", function()
  T.eq(scan('[a](x.md "T )")'), { md("link", 0, 15, 1, 2, "x.md") })
  T.eq(scan('[a]( <x.md> "T" )'), { md("link", 0, 17, 1, 2, "x.md") })
end)

T.test("a backslash before punctuation is not part of the target", function()
  T.eq(scan("[a](x\\).md)"), { md("link", 0, 11, 1, 2, "x).md") })
end)

T.test("an incomplete or empty link gives nothing", function()
  for _, line in ipairs({
    "[a]", "[a] (x)", "[a](x", "[a](x y)", "[a](<x)", '[a](x "t)', '[a](<x>"t")',
    "[a]()", "[a](#)", "\\[a](x)", "[a\\](x)", "a](x)",
  }) do
    T.eq(scan(line), {}, line)
  end
end)

T.test("code binds tighter than a link", function()
  T.eq(scan("`[a](x)`"), { code(0, 8, 1, 7) })
  T.eq(scan("[a`](x)`"), { code(2, 8, 3, 7) })
  T.eq(scan("[`]`](x)"), { md("link", 0, 8, 1, 4, "x"), code(1, 4, 2, 3) })
end)

T.test("an image may be link text, a link may not", function()
  T.eq(scan("[![i](i.png)](x)"), { md("link", 0, 16, 1, 12, "x"), md("image", 1, 12, 3, 4, "i.png") })
  T.eq(scan("[a [b](c) d](e)"), { md("link", 3, 9, 4, 5, "c") })
end)

T.test("a wiki link is not also a Markdown link", function()
  local spans = wiki("[[a]](b)")
  T.eq({ #spans, spans[1].kind }, { 1, "wiki" })
  T.eq(inline.scan("[[a]](b)", gfm), { md("link", 0, 8, 1, 4, "b") })
  spans = wiki("[see [[a]]](b)")
  T.eq({ #spans, spans[1].kind, spans[2].kind }, { 2, "link", "wiki" })
end)

T.test("a bare URL drops trailing punctuation and an unmatched parenthesis", function()
  T.eq(scan("see http://x.y/a)."), { bare(4, 16, "http://x.y/a") })
  T.eq(scan("(https://x.y/a_(b))?!"), { bare(1, 18, "https://x.y/a_(b)") })
end)

T.test("an angle URL is one span with its brackets", function()
  T.eq(scan("<https://x.y>"), { md("url", 0, 13, 1, 12, "https://x.y") })
end)

T.test("a URL with a scheme is not split", function()
  T.eq(scan("[h](https://x.y/#f)"), { md("link", 0, 19, 1, 2, "https://x.y/#f") })
  T.eq(scan("[m](mailto:a@b.c#d)"), { md("link", 0, 19, 1, 2, "mailto:a@b.c#d") })
  T.eq(scan("http://x.y/#f"), { bare(0, 13, "http://x.y/#f") })
end)

T.test("only http, https, and mailto are bare URLs", function()
  for _, line in ipairs({ "ftp://x.y", "mailto:", "mailto:nope", "xhttp://x.y", "http://", "http://.", "`http://x.y`" }) do
    local urls = vim.tbl_filter(function(span)
      return span.kind == "url"
    end, scan(line))
    T.eq(urls, {}, line)
  end
  T.eq(scan("mailto:a@b.c"), { bare(0, 12, "mailto:a@b.c") })
end)

T.test("a URL ends before a code span and is not repeated inside a link", function()
  T.eq(scan("http://a`b`"), { bare(0, 8, "http://a"), code(8, 11, 9, 10) })
  T.eq(scan("[http://a](b)"), { md("link", 0, 13, 1, 9, "b") })
end)

T.test("wiki links and code spans come back in order", function()
  T.eq(wiki("[[a]] `b` [[c]]"), {
    { kind = "wiki", s = 0, e = 5, inner_s = 2, inner_e = 3, target = "a" },
    code(6, 9, 7, 8),
    { kind = "wiki", s = 10, e = 15, inner_s = 12, inner_e = 13, target = "c" },
  })
end)

T.test("emphasis delimiters around a bare URL are not part of it", function()
  for _, line in ipairs({ "**http://x.y**", "_http://x.y_", "~~http://x.y~~" }) do
    local urls = vim.tbl_filter(function(span)
      return span.kind == "url"
    end, scan(line))
    T.eq(urls[1].target, "http://x.y", line)
  end
end)

local flavor = require("rustim.notes.flavor")

local function obs(line)
  return inline.scan(line, flavor.profiles.obsidian)
end

local function of_kind(kind, line)
  return vim.tbl_filter(function(span)
    return span.kind == kind
  end, obs(line))
end

local function kinds(line)
  return vim.tbl_map(function(span)
    return span.kind
  end, obs(line))
end

local function names(line)
  return vim.tbl_map(function(span)
    return span.name
  end, of_kind("tag", line))
end

local function tag(s, e, name)
  return { kind = "tag", s = s, e = e, inner_s = s, inner_e = e, name = name }
end

T.test("a tag starts at line start, after a blank or after a parenthesis", function()
  T.eq(obs("#a/b"), { tag(0, 4, "a/b") })
  T.eq(obs("x #a_1-b."), { tag(2, 8, "a_1-b") })
  T.eq(obs("(#a)"), { tag(1, 3, "a") })
  T.eq(obs("\t#a"), { tag(1, 3, "a") })
  T.eq(names("#über #1a"), { "über", "1a" })
end)

T.test("digits alone, headings and glued hashes are not tags", function()
  for _, line in ipairs({ "#1", "#2026", "a#b", "# H", "## H", "\\#a", "#", "[#a](x)" }) do
    T.eq(names(line), {}, line)
  end
end)

T.test("a link destination or URL holds no tag", function()
  for _, line in ipairs({
    "http://x/#frag", "http://x/(#frag", "[x](#frag)", "[x]( #frag )", '[x](y "a #t")',
    "![x](#frag)", "[[a #b]]", "[[N# #b|x]]",
  }) do
    T.eq(names(line), {}, line)
  end
  T.eq(names("[see #t](x)"), { "t" })
end)

T.test("a mark reports its delimiters and its content", function()
  T.eq(obs("a ==b c== d"), { { kind = "mark", s = 2, e = 9, inner_s = 4, inner_e = 7 } })
  T.eq(kinds("==a== ==`b`=="), { "mark", "mark", "code" })
end)

T.test("spaced, longer, escaped or unclosed equals signs mark nothing", function()
  for _, line in ipairs({
    "a == b == c", "====", "===a===", "==a", "\\==a==", "`==a==`", "==a`==`",
    "[x](a==b) c==", "http://x.y/?a==b c==",
  }) do
    T.eq(of_kind("mark", line), {}, line)
  end
end)

T.test("a marked URL ends before the delimiters", function()
  T.eq(kinds("==http://x.y=="), { "mark", "url" })
  T.eq(of_kind("url", "==http://x.y==")[1].target, "http://x.y")
end)

T.test("a comment hides everything inside it", function()
  T.eq(obs("%% #t %%"), { { kind = "comment", s = 0, e = 8, inner_s = 2, inner_e = 6 } })
  for _, line in ipairs({
    "%% [[a]] %%", "%% [a](b) %%", "%% http://x.y %%", "%%http://x.y%%", "%% ==a== %%",
    "%% `c` %%", "%% ` %%", "%% x ^abc %%",
  }) do
    T.eq(kinds(line), { "comment" }, line)
  end
  T.eq(kinds("%% ` %% `b`"), { "comment", "code" })
end)

T.test("percent signs in code or a destination open no comment", function()
  T.eq(kinds("`%%` #t %%"), { "code", "tag" })
  T.eq(kinds("[a](x%%y) #t %%"), { "link", "tag" })
  T.eq(kinds("[[50%% off]] #t %%"), { "wiki", "tag" })
  T.eq(kinds("http://x/%%41 #t %%"), { "url", "tag" })
  T.eq(kinds("\\%% #t %%"), { "tag" })
  T.eq(kinds("%% #t"), { "tag" })
end)

T.test("a block id ends the line", function()
  local id = { kind = "blockid", s = 2, e = 6, inner_s = 2, inner_e = 6, name = "abc" }
  T.eq(obs("x ^abc"), { id })
  T.eq(obs("x ^abc  "), { id })
  T.eq(kinds("^a-1"), { "blockid" })
  for _, line in ipairs({ "^abc x", "x^abc", "x ^", "x ^a_b", "`x ^abc`", "`x` ^" }) do
    T.eq(of_kind("blockid", line), {}, line)
  end
end)

T.test("gfm has no tags, marks, comments or block ids", function()
  T.eq(inline.scan("#t ==m== %% c %% ^id", flavor.profiles.gfm), {})
end)

local function span(kind, s, e, width)
  return { kind = kind, s = s, e = e, inner_s = s + width, inner_e = e - width }
end

local function emoji(s, e, name)
  return { kind = "emoji", s = s, e = e, inner_s = s + 1, inner_e = e - 1, name = name }
end

local function gfm_scan(line)
  return inline.scan(line, flavor.profiles.gfm)
end

T.test("strong, emphasis and strike report their delimiters", function()
  T.eq(obs("**a**"), { span("strong", 0, 5, 2) })
  T.eq(obs("__a__"), { span("strong", 0, 5, 2) })
  T.eq(obs("*a*"), { span("emph", 0, 3, 1) })
  T.eq(obs("_a_"), { span("emph", 0, 3, 1) })
  T.eq(obs("~~x~~"), { span("strike", 0, 5, 2) })
  T.eq(gfm_scan("**a**"), { span("strong", 0, 5, 2) })
end)

T.test("a triple run gives one strong and one emph", function()
  T.eq(obs("***a***"), { span("emph", 0, 7, 1), span("strong", 1, 6, 2) })
  T.eq(obs("___a___"), { span("emph", 0, 7, 1), span("strong", 1, 6, 2) })
end)

T.test("spaced, unpaired, escaped or wrong-length delimiters give nothing", function()
  for _, line in ipairs({
    "a * b * c", "** a**", "**a **", "*a", "a*", "***", "****", "\\*a*", "*a\\*",
    "~x~", "~~~x~~~", "~~ x~~", "**a~~",
  }) do
    T.eq(obs(line), {}, line)
  end
end)

T.test("underscores do not apply between letters or digits", function()
  for _, line in ipairs({ "a_b_c", "a__b__c", "1_2_3", "ü_b_ü", "_a_b", "a_b_" }) do
    T.eq(obs(line), {}, line)
  end
  T.eq(obs("„_a_“"), { span("emph", 3, 6, 1) })
  T.eq(obs("a*b*c"), { span("emph", 1, 4, 1) })
end)

T.test("emphasis nests without crossing", function()
  T.eq(obs("**a *b* c**"), { span("strong", 0, 11, 2), span("emph", 4, 7, 1) })
  T.eq(obs("*a**b*"), { span("emph", 0, 6, 1) })
  T.eq(obs("*a _b* c_"), { span("emph", 0, 6, 1) })
end)

T.test("emphasis stays on one side of a link boundary", function()
  T.eq(kinds("[**b**](u)"), { "link", "strong" })
  T.eq(kinds("**[b](u)**"), { "strong", "link" })
  T.eq(kinds("[[n|_a_]]"), { "wiki", "emph" })
  T.eq(kinds("*a [b* c](u)"), { "link" })
end)

T.test("code, comments, addresses and tags hold no emphasis", function()
  for _, line in ipairs({
    "`**a**`", "%% **a** %%", "[[_a_]]", "[x](_a_)", "http://x.y/_a_", "#_a_",
  }) do
    for _, kind in ipairs({ "strong", "emph", "strike" }) do
      T.eq(of_kind(kind, line), {}, line)
    end
  end
end)

T.test("an emoji needs a name with a letter", function()
  T.eq(gfm_scan(":smile:"), { emoji(0, 7, "smile") })
  T.eq(gfm_scan(":+1: :e-mail:"), { emoji(5, 13, "e-mail") })
  T.eq(gfm_scan("12:30:45"), {})
  T.eq(gfm_scan(":30:x:"), { emoji(3, 6, "x") })
  T.eq(gfm_scan(":a_b_:"), { emoji(0, 6, "a_b_") })
  T.eq(obs(":smile:"), {})
  for _, line in ipairs({ ":Smile:", ": a :", "\\:a:", "`:a:`", "[x](:a:)" }) do
    T.eq(vim.tbl_filter(function(found)
      return found.kind == "emoji"
    end, gfm_scan(line)), {}, line)
  end
end)

local function html(s, e)
  return { kind = "comment", s = s, e = e, inner_s = s + 4, inner_e = e - 3 }
end

T.test("an HTML comment hides everything inside it in every flavor", function()
  T.eq(obs("a <!-- [[x]] #t --> b"), { html(2, 19) })
  for _, line in ipairs({
    "a <!-- [b](c) ![d](e) --> f",
    "a <!-- **b** _c_ ~~d~~ ==e== --> f",
    "a <!-- http://x.y :smile: ` %% ^id --> f",
  }) do
    for _, each in ipairs({ flavor.profiles.obsidian, flavor.profiles.gfm }) do
      local found = inline.scan(line, each)
      T.eq({ #found, found[1].kind }, { 1, "comment" }, line)
    end
  end
  T.eq(kinds("x <!-- ^abc -->"), { "comment" })
end)

T.test("two comments on a line are two spans", function()
  T.eq(obs("<!-- a --> #t <!-- b -->"), { html(0, 10), tag(11, 13, "t"), html(14, 24) })
end)

T.test("the shortest comments keep their inner range inside the span", function()
  T.eq(obs("a <!--> b"), { { kind = "comment", s = 2, e = 7, inner_s = 6, inner_e = 6 } })
  T.eq(obs("a <!---> b"), { { kind = "comment", s = 2, e = 8, inner_s = 6, inner_e = 6 } })
end)

T.test("an HTML comment opens neither in code nor when escaped", function()
  T.eq(kinds("`<!--` #t -->"), { "code", "tag" })
  T.eq(kinds("\\<!-- #t -->"), { "tag" })
  T.eq(kinds("\\\\<!-- #t -->"), { "comment" })
end)

T.test("an unclosed HTML comment gives no span", function()
  T.eq(kinds("a <!-- #t"), { "tag" })
  T.eq(kinds("a <!-- `b` --"), { "code" })
end)

T.test("an HTML comment opens in no address", function()
  T.eq(kinds("[a](x<!--y) #t -->"), { "link", "tag" })
  T.eq(kinds("[a](<!--y-->)"), { "link" })
  T.eq(kinds("[[a <!--]] #t -->"), { "wiki", "tag" })
  T.eq(kinds("[[a|<!-- b -->]]"), { "wiki", "comment" })
end)

T.test("brackets inside a comment make no address that shields a later one", function()
  T.eq(kinds("<!-- [[ --> x <!-- ]] #t -->"), { "comment", "comment" })
  T.eq(kinds("%% [[ %% x %% ]] #t %%"), { "comment", "comment" })
end)

T.test("the comment that opens first swallows the other kind", function()
  T.eq(kinds("<!-- %% --> #t %%"), { "comment", "tag" })
  T.eq(kinds("%% <!-- %% #t -->"), { "comment", "tag" })
end)

local obs = require("rustim.notes.flavor").profiles.obsidian

-- Overlapping URL spans confuse resolvers, renderers and highlighters on redirect and archive URLs.
T.test("inline.scan does not emit nested overlapping url spans", function()
  local spans = inline.scan("https://example.com/?next=http://evil.com", obs)
  local urls = vim.tbl_filter(function(s)
    return s.kind == "url"
  end, spans)
  T.eq(#urls, 1)
  T.eq(urls[1].target, "https://example.com/?next=http://evil.com")
end)

local function tag_names(line)
  local names = {}
  for _, s in ipairs(inline.scan(line, obs)) do
    if s.kind == "tag" then
      names[#names + 1] = s.name
    end
  end
  return names
end

-- Matching all raw non-ASCII bytes would sweep CJK full stops and em dashes into tag names.
T.test("inline.scan stops tag names before Unicode punctuation", function()
  T.eq(tag_names("#tag。 #foo—bar"), { "tag", "foo" })
  T.eq(tag_names("#。 #12。 #a\227\128\128b"), { "a" })
end)

T.test("inline.scan keeps emoji and letters of every script in tag names", function()
  -- The escaped bytes are the joiners U+200C and U+200D and the selector U+FE0F.
  local names = {
    "café",
    "日本語",
    "می\226\128\140روم",
    "👩\226\128\141💻",
    "❤\239\184\143",
    "✅done",
    "a/б-γ_1",
  }
  for _, name in ipairs(names) do
    T.eq(tag_names("#" .. name), { name })
  end
end)

T.test("early exits return nothing on plain prose and partial triggers", function()
  local plain_lines = {
    "",
    "Just plain text with numbers 12345 and punctuation.,;!?()-+",
    "> quoted line without syntax",
    "---",
    "single = and ~ and < and % and ] and ( and !",
    "brackets [without] parens or double brackets",
    "colon: without scheme or closing colon",
    "http without colon-slash-slash",
    "slash / and // without colon",
  }
  for _, line in ipairs(plain_lines) do
    for _, prof in ipairs({ flavor.profiles.obsidian, flavor.profiles.gfm, {} }) do
      T.eq(inline.scan(line, prof), {}, line)
    end
  end
end)

T.test("a long paragraph over 4096 bytes still reports its wikilinks", function()
  local prefix = string.rep("word ", 900)
  local line = prefix .. "[[b]]"
  T.eq(inline.scan(line, flavor.profiles.obsidian), {
    { kind = "wiki", s = #prefix, e = #prefix + 5, inner_s = #prefix + 2, inner_e = #prefix + 3, target = "b" },
  })
end)

T.test("hostile 64 KiB lines of each opener stay under 50 ms", function()
  local max = inline.MAX_LINE
  local function fit(s)
    return #s > max and s:sub(1, max) or s
  end
  local inc_ticks = {}
  local len = 0
  for i = 1, 400 do
    local chunk = string.rep("`", i) .. " "
    if len + #chunk > max then
      break
    end
    inc_ticks[#inc_ticks + 1] = chunk
    len = len + #chunk
  end

  local cases = {
    { "backtick-increasing", table.concat(inc_ticks), flavor.profiles.obsidian },
    { "backtick-closed", fit(string.rep("`a` ", 16384)), flavor.profiles.obsidian },
    { "html-comment-unclosed", fit(string.rep("<!-- ", 13107)), flavor.profiles.obsidian },
    { "html-comment-with-links", fit(string.rep("[a](b) ", 4600) .. string.rep("<!-- ", 6500)), flavor.profiles.obsidian },
    { "percent-unclosed", fit(string.rep("%%%", 21845)), flavor.profiles.obsidian },
    { "percent-with-links", fit(string.rep("[a](b) ", 4600) .. string.rep("%% ", 10000)), flavor.profiles.obsidian },
    { "wiki-open", fit(string.rep("[[", 32768)), flavor.profiles.obsidian },
    { "wiki-embed-open", fit(string.rep("![[", 21845)), flavor.profiles.obsidian },
    { "wiki-after-code", fit(string.rep("`a` ", 8192) .. string.rep("[[b]] ", 5460)), flavor.profiles.obsidian },
    { "link-unclosed", fit(string.rep("[a](", 16384)), flavor.profiles.obsidian },
    { "link-sibling-parens", fit("[a](" .. string.rep("[a](x)", 10900)), flavor.profiles.obsidian },
    { "link-nested-parens", fit(string.rep("[a]((", 13107)), flavor.profiles.obsidian },
    { "link-angle", fit(string.rep("[a](<", 13107)), flavor.profiles.obsidian },
    { "link-title", fit(string.rep('[a](x "', 9362)), flavor.profiles.obsidian },
    { "link-outer-brackets", fit(string.rep("[", 30000) .. string.rep("[a](b)", 5922)), flavor.profiles.obsidian },
    { "image-unclosed", fit(string.rep("![a](", 13107)), flavor.profiles.obsidian },
    { "url-http", fit(string.rep("http://", 9362)), flavor.profiles.obsidian },
    { "url-http-run", fit(string.rep("http", 16000) .. " ://"), flavor.profiles.obsidian },
    { "url-mailto-run", fit(string.rep("mailto", 10900) .. ":"), flavor.profiles.obsidian },
    { "url-dots", fit("http://" .. string.rep(".", 65500)), flavor.profiles.obsidian },
    { "tag-many", fit(string.rep("#a ", 21845)), flavor.profiles.obsidian },
    { "tag-after-code", fit(string.rep("`a` ", 8192) .. string.rep("#t ", 10922)), flavor.profiles.obsidian },
    { "mark-unclosed", fit(string.rep("== ", 21845)), flavor.profiles.obsidian },
    { "mark-many", fit(string.rep("==a== ", 10922)), flavor.profiles.obsidian },
    { "blockid-carets", fit(string.rep("^", 65536)), flavor.profiles.obsidian },
    { "emph-rule-of-3", fit(string.rep(" **a", 8192) .. string.rep("a* ", 8192)), flavor.profiles.obsidian },
    { "emph-cross-delim", fit(string.rep(" _a", 10922) .. string.rep("a* ", 10922)), flavor.profiles.obsidian },
    { "strike-and-emph", fit(string.rep(" ~~a", 8192) .. string.rep("a* ", 8192)), flavor.profiles.obsidian },
    { "emph-in-links", fit(string.rep("[a](b)", 5461) .. string.rep("*", 32768)), flavor.profiles.obsidian },
    { "emoji-digits", fit(string.rep(":1", 32768)), flavor.profiles.gfm },
    { "backslash-run", string.rep("\\", 65535) .. "*", flavor.profiles.obsidian },
  }

  for _, case in ipairs(cases) do
    local name, line, prof = case[1], case[2], case[3]
    local start = vim.uv.hrtime()
    inline.scan(line, prof)
    local elapsed_ms = (vim.uv.hrtime() - start) / 1e6
    assert(elapsed_ms < 50, string.format("%s (%d bytes) took %.1f ms", name, #line, elapsed_ms))
  end
end)
