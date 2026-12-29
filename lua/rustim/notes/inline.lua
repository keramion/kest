-- The only inline Markdown syntax of the notes plugin. Columns are 0-based
-- bytes and every end is exclusive.
local M = {}

-- A note can hold a minified blob on one line; parsing it would stall the editor.
M.MAX_LINE = 4096

local BACKSLASH = 92

--- True if `target` starts with a URL scheme and so is an address, not a path.
function M.has_scheme(target)
  return target:find("^%a[%w+.%-]*:") ~= nil
end

--- True if an odd number of backslashes precedes byte `col`: pairs of
--- backslashes escape each other and leave the byte active.
function M.is_escaped(line, col)
  local i = col
  while i > 0 and line:byte(i) == BACKSLASH do
    i = i - 1
  end
  return (col - i) % 2 == 1
end

--- True if byte `col` lies in a code span of `spans`. Delimiters count, so that
--- no other construct can start or end on them.
function M.in_code(spans, col)
  for _, span in ipairs(spans) do
    if span.kind == "code" and col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

local function in_any(spans, col)
  for i = 1, #spans do
    local span = spans[i]
    if col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

-- A closing run must be exactly as long as the opening one. Backslashes are
-- literal inside code, so they are deliberately not considered here.
local function closing_run(line, from, length)
  while true do
    local first, last = line:find("`+", from)
    if not first then
      return nil
    end
    if last - first + 1 == length then
      return first, last
    end
    from = last + 1
  end
end

-- One space on each side is padding that lets content start or end with a
-- backtick. Content made only of spaces is kept as written.
local function trim_padding(line, inner_s, inner_e)
  if inner_e - inner_s >= 2 and line:byte(inner_s + 1) == 32 and line:byte(inner_e) == 32 then
    if line:find("[^ ]", inner_s + 1) <= inner_e then
      return inner_s + 1, inner_e - 1
    end
  end
  return inner_s, inner_e
end

local HTML_COMMENT = { open = "<!--", close = "-->", unclosed_skip = 1 }
-- An unclosed `%%` is used up, so that the second `%` of `%%%` opens nothing.
local PERCENT_COMMENT = { open = "%%", close = "%%", unclosed_skip = 2 }

-- The 1-based start and the syntax of the next comment opener, if any.
local function next_comment(line, from, percent_comments)
  local html = line:find(HTML_COMMENT.open, from, true)
  local percent = percent_comments and line:find(PERCENT_COMMENT.open, from, true)
  if percent and (not html or percent < html) then
    return percent, PERCENT_COMMENT
  end
  return html, HTML_COMMENT
end

-- True if byte `col` is part of an address. A range that starts inside a comment
-- or code span was read from hidden text and protects nothing.
local function in_address(destinations, spans, col)
  for _, range in ipairs(destinations) do
    if col >= range.s and col < range.e and not in_any(spans, range.s) then
      return true
    end
  end
  return false
end

-- Code spans and, if `destinations` is given, one-line comments: the constructs
-- whose content is not parsed. They share one pass because whichever opens first
-- swallows the delimiters of the others. No comment opens in an address.
local function opaque_spans(line, destinations, percent_comments)
  local has_code = line:find("`", 1, true) ~= nil
  if not has_code and not destinations then
    return {}
  end
  local spans = {}
  local from = 1
  while true do
    local first, last
    if has_code then
      first, last = line:find("`+", from)
    end
    local at, syntax
    if destinations then
      at, syntax = next_comment(line, from, percent_comments)
    end
    if at and (not first or at < first) then
      local col = at - 1
      if M.is_escaped(line, col) or in_address(destinations, spans, col) then
        from = at + 1
      else
        -- Searching from two bytes in lets `<!-->` close itself, as in HTML.
        local close_first, close_last = line:find(syntax.close, at + 2, true)
        if close_first then
          local inner_s = col + #syntax.open
          spans[#spans + 1] = {
            kind = "comment",
            s = col,
            e = close_last,
            inner_s = inner_s,
            inner_e = math.max(inner_s, close_first - 1),
          }
          from = close_last + 1
        else
          from = at + syntax.unclosed_skip
        end
      end
    elseif not first then
      return spans
    else
      from = last + 1
      -- An escape makes only the first backtick literal; the rest can still open.
      if M.is_escaped(line, first - 1) then
        first = first + 1
      end
      local length = last - first + 1
      if length > 0 then
        local close_first, close_last = closing_run(line, from, length)
        if close_first then
          local inner_s, inner_e = trim_padding(line, last, close_first - 1)
          spans[#spans + 1] = {
            kind = "code",
            s = first - 1,
            e = close_last,
            inner_s = inner_s,
            inner_e = inner_e,
          }
          from = close_last + 1
        end
      end
    end
  end
end

local BANG = 33

local function trim_ascii_edges(s)
  local first, last = s:byte(1), s:byte(-1)
  if first and first > 32 and last > 32 then
    return s
  end
  return vim.trim(s)
end

-- `content` is what stands between the double brackets, starting at byte `col`.
local function wiki_span(content, col)
  local pipe = content:find("|", 1, true)
  local link = content
  if pipe then
    -- Table cells need `\|` to keep the pipe from ending the cell, so that
    -- backslash belongs to the separator and not to the target.
    local escaped = M.is_escaped(content, pipe - 1)
    link = content:sub(1, pipe - (escaped and 2 or 1))
  end

  local hash = link:find("#", 1, true)
  -- Obsidian ignores spaces around names, so `[[ N ]]` must find the note `N`.
  local target = trim_ascii_edges(hash and link:sub(1, hash - 1) or link)
  local anchor = hash and trim_ascii_edges(link:sub(hash + 1))
  if anchor == "" then
    anchor = nil
  end
  if target == "" and not anchor then
    return nil
  end

  local alias = pipe and content:sub(pipe + 1)
  if alias == "" then
    alias = nil
  end

  return {
    kind = "wiki",
    s = col - 2,
    e = col + #content + 2,
    inner_s = alias and col + pipe or col,
    inner_e = alias and col + #content or col + #link,
    target = target,
    anchor = anchor,
    alias = alias,
  }
end

local function add_wiki_spans(line, opaque, spans)
  if not (line:find("[[", 1, true) and line:find("]]", 1, true)) then
    return
  end
  -- Excluding brackets from the content makes the innermost pair win.
  for open, content in line:gmatch("()%[%[([^%[%]]+)%]%]") do
    local s = open - 1
    local close = s + 2 + #content
    local active = not (M.is_escaped(line, s) or M.is_escaped(line, close))
    if active and not (in_any(opaque, s) or in_any(opaque, close)) then
      local span = wiki_span(content, s + 2)
      if span then
        local bang = s - 1
        if bang >= 0 and line:byte(bang + 1) == BANG and not M.is_escaped(line, bang) and not in_any(opaque, bang) then
          span.kind, span.s = "embed", bang
        end
        spans[#spans + 1] = span
      end
    end
  end
end

local function skip_blanks(line, i)
  return line:match("^[ \t]*()", i)
end

-- Returns the raw destination starting at 1-based `i` and the index after it.
local function destination(line, i)
  local len = #line
  if line:byte(i) == 60 then -- "<"
    local j = i + 1
    while j <= len do
      local b = line:byte(j)
      if b == 62 then -- ">"
        return line:sub(i + 1, j - 1), j + 1
      elseif b == 60 then -- "<"
        return nil
      end
      j = j + (b == BACKSLASH and 2 or 1)
    end
    return nil
  end

  local depth, j = 0, i
  while j <= len do
    local b = line:byte(j)
    -- Matches Lua's `[%s%c]` for ASCII bytes without allocating a 1-byte string.
    if b <= 32 or b == 127 or (b == 41 and depth == 0) then
      break
    end
    if b == 40 then -- "("
      depth = depth + 1
    elseif b == 41 then -- ")"
      depth = depth - 1
    end
    if b == BACKSLASH and line:find("^\\%p", j) then
      j = j + 2
    else
      j = j + 1
    end
  end
  if depth ~= 0 then
    return nil
  end
  return line:sub(i, j - 1), j
end

-- Parses `(destination "title")` with its `(` at 1-based `open`. Returns the
-- destination and the 0-based end of the closing parenthesis.
local function link_tail(line, open, opaque)
  local dest, i = destination(line, skip_blanks(line, open + 1))
  if not dest then
    return nil
  end

  local after = skip_blanks(line, i)
  -- A title must be set apart from the destination by a blank.
  if after > i and line:sub(after, after) == '"' then
    local j = after + 1
    while j <= #line and line:sub(j, j) ~= '"' do
      j = j + (line:sub(j, j) == "\\" and 2 or 1)
    end
    if j > #line then
      return nil
    end
    after = skip_blanks(line, j + 1)
  end

  if line:sub(after, after) ~= ")" or in_any(opaque, after - 1) then
    return nil
  end
  return dest, after
end

local function split_destination(dest)
  if dest:find("\\", 1, true) then
    dest = dest:gsub("\\(%p)", "%1")
  end
  local hash = dest:find("#", 1, true)
  -- In a URL the fragment is part of the address, not a heading of a note.
  if not hash or M.has_scheme(dest) then
    return dest ~= "" and dest or nil
  end
  local target, anchor = dest:sub(1, hash - 1), dest:sub(hash + 1)
  if anchor == "" then
    anchor = nil
  end
  if target == "" and not anchor then
    return nil
  end
  return target, anchor
end

-- Brackets are matched with a stack, which lets link text hold balanced pairs.
-- `wikis` is passed separately so that their brackets are never read twice.
local function add_links(line, opaque, wikis, spans)
  if not line:find("](", 1, true) then
    return
  end
  local openers = {}
  local from = 1
  while true do
    local at = line:find("[%[%]]", from)
    if not at then
      return
    end
    from = at + 1
    local col = at - 1
    if not (M.is_escaped(line, col) or in_any(opaque, col) or in_any(wikis, col)) then
      if line:byte(at) == 91 then -- "["
        local image = col > 0
          and line:byte(col) == BANG
          and not M.is_escaped(line, col - 1)
          and not in_any(opaque, col - 1)
        openers[#openers + 1] = { col = col, image = image }
      else
        local opener = table.remove(openers)
        if opener and not opener.dead and line:byte(at + 1) == 40 then -- "("
          local dest, close = link_tail(line, at + 1, opaque)
          local target, anchor
          if dest then
            target, anchor = split_destination(dest)
          end
          if target then
            spans[#spans + 1] = {
              kind = opener.image and "image" or "link",
              s = opener.image and opener.col - 1 or opener.col,
              e = close,
              inner_s = opener.col + 1,
              inner_e = col,
              target = target,
              anchor = anchor,
            }
            from = close + 1
            -- Links do not nest: the innermost wins. Images may sit in a link.
            if not opener.image then
              for _, outer in ipairs(openers) do
                outer.dead = not outer.image
              end
            end
          end
        end
      end
    end
  end
end

local function count(text, char)
  return select(2, text:gsub("%" .. char, ""))
end

-- Punctuation after a URL usually belongs to the sentence around it, and so
-- does a `)` that the URL never opened.
local function trim_url(url)
  local unmatched = count(url, ")") - count(url, "(")
  local length = #url
  while length > 0 do
    local c = url:sub(length, length)
    if c == ")" and unmatched > 0 then
      unmatched = unmatched - 1
    elseif not c:find("^[.,;:!?*_~]") then
      break
    end
    length = length - 1
  end
  return url:sub(1, length)
end

-- `taken` holds the constructs a URL belongs to when it starts inside one.
local function add_urls(line, opaque, taken, spans)
  if not line:find("://", 1, true) then
    return
  end
  for at in line:gmatch("()[Hh][Tt][Tt][Pp]") do
    local s = at - 1
    -- A redirect or archive address holds a second one, which is not its own link.
    local nested = spans[#spans] and s < spans[#spans].e
    if not (nested or in_any(opaque, s) or in_any(taken, s)) then
      local scheme = line:match("^%a+://", at)
      local word_before = s > 0 and line:sub(s, s):find("%w")
      local web = scheme and (scheme:lower() == "http://" or scheme:lower() == "https://")
      if web and not word_before then
        local url = line:match('^[^%s%c<>"`]+', at)
        local angle = s > 0
          and line:byte(s) == 60 -- "<"
          and line:byte(at + #url) == 62 -- ">"
          and not M.is_escaped(line, s - 1)
        if not angle then
          url = trim_url(url)
          -- `=` is common in URLs, so it is dropped only where it closes a mark.
          if s >= 2 and line:byte(s - 1) == 61 and line:byte(s) == 61 then
            url = trim_url((url:gsub("==$", "")))
          end
        end
        if #url > #scheme then
          spans[#spans + 1] = {
            kind = "url",
            s = angle and s - 1 or s,
            e = s + #url + (angle and 1 or 0),
            inner_s = s,
            inner_e = s + #url,
            target = url,
          }
        end
      end
    end
  end
end

local function append(dst, src)
  for i = 1, #src do
    dst[#dst + 1] = src[i]
  end
  return dst
end

local function links_and_urls(line, profile, opaque)
  local wikis, links, urls = {}, {}, {}
  if profile.wikilinks then
    add_wiki_spans(line, opaque, wikis)
  end
  add_links(line, opaque, wikis, links)
  local taken = links
  if #wikis > 0 then
    taken = append(append({}, links), wikis)
  end
  add_urls(line, opaque, taken, urls)
  return wikis, links, urls
end

-- The byte ranges that are an address and not visible text.
local function destination_ranges(wikis, links, urls)
  local ranges = {}
  for _, span in ipairs(wikis) do
    ranges[#ranges + 1] = { s = span.s, e = span.alias and span.inner_s or span.e }
  end
  for _, span in ipairs(links) do
    ranges[#ranges + 1] = { s = span.inner_e, e = span.e }
  end
  for _, span in ipairs(urls) do
    ranges[#ranges + 1] = { s = span.inner_s, e = span.inner_e }
  end
  return ranges
end

-- Vim classes the zero-width (non-)joiner as punctuation, but they sit inside
-- words and emoji.
local JOINERS = { ["\226\128\140"] = true, ["\226\128\141"] = true }

-- The part of `run` before its first Unicode blank or punctuation.
local function tag_name(run)
  local from = 1
  while true do
    local at = run:find("[\128-\255]", from)
    if not at then
      return run
    end
    local last = at + vim.str_utf_end(run, at)
    local char = run:sub(at, last)
    -- 0 is blank, 1 punctuation; emoji and the letters of every script are higher.
    if vim.fn.charclass(char) <= 1 and not JOINERS[char] then
      return run:sub(1, at - 1)
    end
    from = last + 1
  end
end

local function add_tags(line, hidden, spans)
  if not line:find("#", 1, true) then
    return
  end
  for at, run in line:gmatch("()#([%w_/\128-\255%-]+)") do
    local s = at - 1
    local prev = s > 0 and line:byte(s)
    local starts_word = s == 0 or prev == 32 or prev == 9 or prev == 40
    if starts_word and not in_any(hidden, s) then
      local name = tag_name(run)
      -- Digits alone are an issue or item number.
      if name:find("%D") then
        local e = s + 1 + #name
        -- The `#` stays on screen, so it is part of the visible text.
        spans[#spans + 1] = { kind = "tag", s = s, e = e, inner_s = s, inner_e = e, name = name }
      end
    end
  end
end

local function add_marks(line, hidden, spans)
  if not line:find("==", 1, true) then
    return
  end
  local open
  for at, run in line:gmatch("()(=+)") do
    local s, length = at - 1, #run
    if M.is_escaped(line, s) then
      s, length = s + 1, length - 1
    end
    -- Longer runs are rules or ASCII art, not delimiters.
    if length == 2 and not in_any(hidden, s) then
      -- A blank on the inner side means a comparison in prose.
      if open and line:sub(s, s):find("^%S") then
        spans[#spans + 1] = { kind = "mark", s = open, e = s + 2, inner_s = open + 2, inner_e = s }
        open = nil
      elseif line:find("^%S", s + 3) then
        open = s
      end
    end
  end
end

local function add_block_id(line, opaque, spans)
  if not line:find("^", 1, true) then
    return
  end
  local at, name = line:match("()%^([A-Za-z0-9%-]+)[ \t]*$")
  if not at then
    return
  end
  local s = at - 1
  if (s == 0 or line:sub(s, s):find("^[ \t]")) and not in_any(opaque, s) then
    local e = s + 1 + #name
    spans[#spans + 1] = { kind = "blockid", s = s, e = e, inner_s = s, inner_e = e, name = name }
  end
end

local function add_emoji(line, hidden, spans)
  if not line:find(":", 1, true) then
    return
  end
  local from = 1
  while true do
    local at = line:find(":", from, true)
    if not at then
      return
    end
    -- A rejected colon pair must leave its second colon free to open a name.
    from = at + 1
    local name = line:match("^:([a-z0-9_+%-]+):", at)
    local s = at - 1
    -- Without a letter it is a time or a ratio, as in `12:30:45`.
    if name and name:find("%l") and not (M.is_escaped(line, s) or in_any(hidden, s)) then
      local e = s + #name + 2
      spans[#spans + 1] = { kind = "emoji", s = s, e = e, inner_s = s + 1, inner_e = e - 1, name = name }
      from = e + 1
    end
  end
end

-- Lua's `%w` is ASCII only, so other characters are classified by Vim, which
-- tells letters apart from punctuation such as typographic quotes.
local function is_word(char)
  if char:byte(1) == nil or char:byte(1) < 128 then
    return char:find("^%w") ~= nil
  end
  local class = vim.fn.charclass(char)
  -- 0 is blank, 1 punctuation, 3 emoji; the rest are kinds of word characters.
  return class == 2 or class > 3
end

-- The character that ends right before 0-based byte `col`.
local function char_before(line, col)
  if col == 0 then
    return ""
  end
  if line:byte(col) < 128 then
    return line:sub(col, col)
  end
  return line:sub(col + vim.str_utf_start(line, col), col)
end

-- The character that starts at 0-based byte `col`.
local function char_at(line, col)
  if col >= #line then
    return ""
  end
  local b = line:byte(col + 1)
  if b < 128 then
    return line:sub(col + 1, col + 1)
  end
  return line:sub(col + 1, col + 1 + vim.str_utf_end(line, col + 1))
end

-- The unescaped, visible part of the delimiter run at 1-based `at`, and the
-- index after the whole run.
local function delimiter_run(line, at, hidden)
  local byte = line:byte(at)
  local last = at
  while line:byte(last + 1) == byte do
    last = last + 1
  end
  local s = at - 1
  if M.is_escaped(line, s) then
    s = s + 1
  end
  local length = last - s
  -- 126 is "~".
  if length == 0 or (byte == 126 and length ~= 2) or in_any(hidden, s) then
    return nil, last + 1
  end

  local prev = s > 0 and line:byte(s)
  local next_b = line:byte(last + 1)
  local can_open = next_b ~= nil and next_b ~= 32 and next_b ~= 9
  local can_close = prev ~= false and prev ~= 32 and prev ~= 9
  -- `snake_case` names are common in notes and must stay as written. 95 is "_".
  if byte == 95 then
    can_open = can_open and not is_word(char_before(line, s))
    can_close = can_close and not is_word(char_at(line, last))
  end
  return { char = line:sub(at, at), s = s, e = last, length = length, can_open = can_open, can_close = can_close }, last + 1
end

local function pairs_with(opener, closer)
  if opener.char ~= closer.char then
    return false
  end
  -- CommonMark's "rule of 3": without it the `**` inside `*a**b*` would be
  -- split up to end the emphasis that the first `*` opened.
  local either_way = opener.can_close or closer.can_open
  return not (either_way and (opener.length + closer.length) % 3 == 0 and opener.length % 3 ~= 0)
end

-- Matches `run` against the openers on `stack`, then keeps what is left of it
-- as an opener. Openers take from their inner end and closers from theirs, so
-- that `***x***` nests emphasis around strong.
local function match_run(stack, run, spans)
  local i = #stack
  while run.can_close and run.s < run.e and i > 0 do
    local opener = stack[i]
    if pairs_with(opener, run) then
      local double = opener.e - opener.s >= 2 and run.e - run.s >= 2
      local width = double and 2 or 1
      local kind = run.char == "~" and "strike" or double and "strong" or "emph"
      spans[#spans + 1] = { kind = kind, s = opener.e - width, e = run.s + width, inner_s = opener.e, inner_e = run.s }
      opener.e = opener.e - width
      run.s = run.s + width
      -- Openers inside the new span can no longer close without crossing it.
      for above = #stack, i + 1, -1 do
        stack[above] = nil
      end
      if opener.s == opener.e then
        stack[i] = nil
        i = i - 1
      end
    else
      i = i - 1
    end
  end
  if run.can_open and run.s < run.e then
    stack[#stack + 1] = run
  end
end

-- The start of the innermost link or wiki link around byte `col`, or -1.
local function enclosing(containers, col)
  local start = -1
  for _, span in ipairs(containers) do
    if col >= span.s and col < span.e and span.s > start then
      start = span.s
    end
  end
  return start
end

-- Strong, emphasis and strike. Each link has its own stack of openers, so that
-- no pair crosses the boundary of a link text or alias.
local function add_emphasis(line, hidden, containers, spans)
  if not (line:find("*", 1, true) or line:find("_", 1, true) or line:find("~~", 1, true)) then
    return
  end
  local stacks = {}
  local from = 1
  while true do
    local at = line:find("[*_~]", from)
    if not at then
      return
    end
    local run
    run, from = delimiter_run(line, at, hidden)
    if run then
      local scope = enclosing(containers, run.s)
      stacks[scope] = stacks[scope] or {}
      match_run(stacks[scope], run, spans)
    end
  end
end

-- Every inline construct (code, comment, wiki, link, URL scheme `://`, tag,
-- emoji, mark, block id, emphasis, strike) contains at least one of these ASCII
-- bytes, so lines without them need no further scanning.
local MAYBE_INLINE = "[`%[<#:=^*_~%%]"

local function parse_line(line, profile)
  if #line == 0 or not line:find(MAYBE_INLINE) then
    return {}
  end

  local opaque = line:find("`", 1, true) and opaque_spans(line) or {}
  local wikis, links, urls = links_and_urls(line, profile, opaque)
  -- Comments and destinations depend on each other, so the destinations are
  -- found without comments first and the line is then parsed around them.
  if next_comment(line, 1, profile.comments) then
    opaque = opaque_spans(line, destination_ranges(wikis, links, urls), profile.comments)
    wikis, links, urls = links_and_urls(line, profile, opaque)
  end

  local spans = {}
  append(spans, opaque)
  append(spans, wikis)
  append(spans, links)
  append(spans, urls)

  local hidden = append(destination_ranges(wikis, links, urls), opaque)
  -- Tag and emoji names may hold `_`, which must not act as a delimiter.
  local words = {}
  if profile.tags then
    add_tags(line, hidden, words)
  end
  if profile.emoji then
    add_emoji(line, hidden, words)
  end
  append(spans, words)
  if profile.mark then
    add_marks(line, hidden, spans)
  end
  if profile.block_ids then
    add_block_id(line, opaque, spans)
  end
  if #words > 0 then
    append(hidden, words)
  end
  local containers = #wikis > 0 and append(append({}, wikis), links) or links
  add_emphasis(line, hidden, containers, spans)

  if #spans > 1 then
    table.sort(spans, function(a, b)
      return a.s < b.s
    end)
  end
  return spans
end

--- Spans of `line`, sorted by `s`. Code spans and emphasis are part of every
--- flavor; the other kinds depend on `profile`.
function M.scan(line, profile)
  if #line > M.MAX_LINE then
    return {}
  end
  return parse_line(line, profile)
end

--- The column of the `%%` that leaves a comment open on `line`, or nil.
function M.open_percent(line, profile)
  if not (profile.comments and line:find("%%", 1, true)) then
    return nil
  end
  if #line > M.MAX_LINE then
    -- Such a line has no inline constructs, so the exact column cannot matter.
    return select(2, line:gsub("%%%%", "")) % 2 == 1 and #line or nil
  end
  -- An appended closer yields a comment reaching the end only if some `%%` was
  -- still waiting for one. The probe skips the length limit, which is about the
  -- line as written.
  local probe = line .. " %%"
  for _, span in ipairs(parse_line(probe, profile)) do
    if span.kind == "comment" and span.e == #probe then
      return span.s
    end
  end
end

return M
