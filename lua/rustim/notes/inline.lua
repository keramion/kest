-- The only inline Markdown syntax of the notes plugin. Columns are 0-based
-- bytes and every end is exclusive.
local M = {}

-- A note can hold a very long paragraph on one line; linear scanning handles up
-- to 64 KiB safely while still capping pathological single-line blobs.
M.MAX_LINE = 65536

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

local function by_start(a, b)
  return a.s < b.s
end

-- Small unsorted lists are scanned directly to avoid allocating and sorting
-- merged copies on ordinary note lines.
local function in_list(spans, col)
  local n = #spans
  if n == 0 then
    return false
  end
  for i = 1, n do
    local span = spans[i]
    if col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

-- Requires `spans` to be sorted by `s` and disjoint when `#spans > 8`.
local function in_any(spans, col)
  local n = #spans
  if n == 0 then
    return false
  end
  if n <= 8 then
    return in_list(spans, col)
  end
  local lo, hi = 1, n
  while lo <= hi do
    local mid = math.floor((lo + hi) * 0.5)
    local span = spans[mid]
    if col < span.s then
      hi = mid - 1
    elseif col >= span.e then
      lo = mid + 1
    else
      return true
    end
  end
  return false
end

-- Returns a sorted list of disjoint { s, e } ranges when `n > 8`, leaving small
-- arrays unsorted for linear scanning with no allocation overhead.
local function prepare_ranges(ranges)
  local n = #ranges
  if n <= 8 then
    return ranges
  end
  local ordered = true
  for i = 2, n do
    if ranges[i].s <= ranges[i - 1].e then
      ordered = false
      break
    end
  end
  if ordered then
    return ranges
  end
  local copy = {}
  for i = 1, n do
    copy[i] = { s = ranges[i].s, e = ranges[i].e }
  end
  table.sort(copy, by_start)
  local merged = { copy[1] }
  local m = 1
  for i = 2, n do
    local r = copy[i]
    if r.s <= merged[m].e then
      if r.e > merged[m].e then
        merged[m].e = r.e
      end
    else
      m = m + 1
      merged[m] = r
    end
  end
  return merged
end

-- Indexes all backtick runs by length once after a miss, so hostile lines with
-- hundreds of distinct unclosed run lengths do not rescan the tail repeatedly.
local function build_backtick_index(line)
  local by_len = {}
  local pos = 1
  while true do
    local first, last = line:find("`+", pos)
    if not first then
      return { by_len = by_len, ptrs = {} }
    end
    local length = last - first + 1
    local list = by_len[length]
    if not list then
      list = {}
      by_len[length] = list
    end
    list[#list + 1] = { first, last }
    pos = last + 1
  end
end

-- A closing run must be exactly as long as the opening one. Backslashes are
-- literal inside code, so they are deliberately not considered here.
local function closing_run(line, from, length, bt_ref)
  local bt = bt_ref[1]
  if bt then
    local list = bt.by_len[length]
    if not list then
      return nil
    end
    local p = bt.ptrs[length] or 1
    while p <= #list and list[p][1] < from do
      p = p + 1
    end
    bt.ptrs[length] = p
    local hit = list[p]
    if hit then
      return hit[1], hit[2]
    end
    return nil
  end
  local pos = from
  local misses = 0
  while true do
    local first, last = line:find("`+", pos)
    if not first then
      bt_ref[1] = build_backtick_index(line)
      return nil
    end
    if last - first + 1 == length then
      return first, last
    end
    misses = misses + 1
    if misses > 8 then
      bt_ref[1] = build_backtick_index(line)
      return closing_run(line, last + 1, length, bt_ref)
    end
    pos = last + 1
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

-- Code spans and, if `destinations` is given, one-line comments: the constructs
-- whose content is not parsed. They share one pass because whichever opens first
-- swallows the delimiters of the others. No comment opens in an address.
local function opaque_spans(line, destinations, percent_comments)
  local has_code = line:find("`", 1, true) ~= nil
  if not has_code and not destinations then
    return {}
  end
  local sorted_dests
  if destinations and #destinations > 0 then
    sorted_dests = {}
    for i = 1, #destinations do
      sorted_dests[i] = destinations[i]
    end
    table.sort(sorted_dests, by_start)
  end
  local di, max_active_e = 1, -1
  local html_at = destinations ~= nil and line:find(HTML_COMMENT.open, 1, true) or nil
  local pct_at = (destinations ~= nil and percent_comments) and line:find(PERCENT_COMMENT.open, 1, true) or nil
  local bt_ref
  local spans = {}
  local from = 1
  local first, last

  while true do
    if has_code and (not last or last < from) then
      first, last = line:find("`+", from)
      if not first then
        has_code = false
      end
    end
    if html_at and html_at < from then
      html_at = line:find(HTML_COMMENT.open, from, true)
    end
    if pct_at and pct_at < from then
      pct_at = line:find(PERCENT_COMMENT.open, from, true)
    end
    local at, syntax
    if pct_at and (not html_at or pct_at < html_at) then
      at, syntax = pct_at, PERCENT_COMMENT
    elseif html_at then
      at, syntax = html_at, HTML_COMMENT
    end
    if at and (not first or at < first) then
      local col = at - 1
      local protected = false
      if sorted_dests then
        -- Destinations are processed once in start order; any opaque span covering
        -- `range.s` starts at or before `range.s <= col` and so is already in `spans`.
        while di <= #sorted_dests and sorted_dests[di].s <= col do
          local range = sorted_dests[di]
          di = di + 1
          if range.e > max_active_e and not in_any(spans, range.s) then
            max_active_e = range.e
          end
        end
        protected = col < max_active_e
      end
      if M.is_escaped(line, col) or protected then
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
          -- No closer exists anywhere past `at + 2`, so later openers cannot close.
          if syntax == HTML_COMMENT then
            html_at = nil
          else
            pct_at = nil
          end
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
        local close_first, close_last
        if bt_ref then
          close_first, close_last = closing_run(line, from, length, bt_ref)
        else
          -- Fast path for the common case where the first run closes immediately.
          local f, l = line:find("`+", from)
          if f and l - f + 1 == length then
            close_first, close_last = f, l
          elseif f then
            bt_ref = {}
            close_first, close_last = closing_run(line, from, length, bt_ref)
          end
        end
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

-- Precomputes matching parentheses within one maximal non-blank, non-control
-- chunk so repeated unclosed `[a](` sequences do not rescan the same bytes.
local function scan_dest_chunk(line, start)
  local len = #line
  local j = start
  local match, stack = {}, {}
  while j <= len do
    local b = line:byte(j)
    -- Matches Lua's `[%s%c]` for ASCII bytes without allocating a 1-byte string.
    if b <= 32 or b == 127 then
      break
    end
    if b == 40 then -- "("
      stack[#stack + 1] = j
    elseif b == 41 then -- ")"
      local open = table.remove(stack)
      if open then
        match[open] = j
      end
    end
    if b == BACKSLASH and line:find("^\\%p", j) then
      j = j + 2
    else
      j = j + 1
    end
  end
  return j, match
end

-- Returns the end index (1-based, exclusive) of a non-angle destination starting
-- at `i`, memoizing depth-0 stops so sibling `(x)` pairs stay linear overall.
local function non_angle_stop(line, i, ctx)
  if i >= ctx.chunk_stop then
    ctx.chunk_stop, ctx.match = scan_dest_chunk(line, i)
    ctx.dest_end = {}
  end
  local dest_end = ctx.dest_end
  local cached = dest_end[i]
  if cached ~= nil then
    return cached or nil
  end
  local match, stop = ctx.match, ctx.chunk_stop
  local visited = {}
  local j = i
  local res = stop
  while j < stop do
    cached = dest_end[j]
    if cached ~= nil then
      res = cached or nil
      break
    end
    visited[#visited + 1] = j
    local b = line:byte(j)
    if b == 41 then -- ")"
      res = j
      break
    elseif b == 40 then -- "("
      local close = match[j]
      if not close then
        res = nil
        break
      end
      j = close + 1
    elseif b == BACKSLASH and line:find("^\\%p", j) then
      j = j + 2
    else
      j = j + 1
    end
  end
  local val = res or false
  for k = 1, #visited do
    dest_end[visited[k]] = val
  end
  return res
end

-- Returns the raw destination starting at 1-based `i`, the index after it,
-- and the (lazily created) paren memo context.
local function destination(line, i, ctx)
  local len = #line
  if line:byte(i) == 60 then -- "<"
    local j = i + 1
    while j <= len do
      local b = line:byte(j)
      if b == 62 then -- ">"
        return line:sub(i + 1, j - 1), j + 1, ctx
      elseif b == 60 then -- "<"
        return nil, nil, ctx
      end
      j = j + (b == BACKSLASH and 2 or 1)
    end
    return nil, nil, ctx
  end

  if not ctx then
    -- Fast path avoids allocating paren/memo tables on normal destinations
    -- that contain no nested `(`.
    local j = i
    while j <= len do
      local b = line:byte(j)
      if b <= 32 or b == 127 or b == 41 then
        return line:sub(i, j - 1), j, nil
      end
      if b == 40 then -- "("
        ctx = { chunk_stop = 0, match = nil, dest_end = nil }
        break
      end
      if b == BACKSLASH and line:find("^\\%p", j) then
        j = j + 2
      else
        j = j + 1
      end
    end
    if not ctx then
      return line:sub(i, j - 1), j, nil
    end
  end
  local stop = non_angle_stop(line, i, ctx)
  if not stop then
    return nil, nil, ctx
  end
  return line:sub(i, stop - 1), stop, ctx
end

-- Parses `(destination "title")` with its `(` at 1-based `open`. Returns the
-- destination, the 0-based end of the closing parenthesis, and the memo context.
local function link_tail(line, open, opaque, ctx)
  local dest, i
  dest, i, ctx = destination(line, skip_blanks(line, open + 1), ctx)
  if not dest then
    return nil, nil, ctx
  end

  local after = skip_blanks(line, i)
  -- A title must be set apart from the destination by a blank.
  if after > i and line:sub(after, after) == '"' then
    local j = after + 1
    while j <= #line and line:sub(j, j) ~= '"' do
      j = j + (line:sub(j, j) == "\\" and 2 or 1)
    end
    if j > #line then
      return nil, nil, ctx
    end
    after = skip_blanks(line, j + 1)
  end

  if line:sub(after, after) ~= ")" or in_any(opaque, after - 1) then
    return nil, nil, ctx
  end
  return dest, after, ctx
end

local function unescape_dest(dest)
  if dest:find("\\", 1, true) then
    return (dest:gsub("\\(%p)", "%1"))
  end
  return dest
end

M.unescape_dest = unescape_dest

--- Split a raw Markdown destination into `(target_end, anchor_start)` 1-based byte
--- positions (matching `split_destination`: escaped `\#` acts as the `#` separator).
--- When there is no `#`, returns `(#raw_dest + 1, nil)`.
---@param raw_dest string
---@return integer target_end, integer|nil anchor_start
function M.raw_dest_split(raw_dest)
  local j = 1
  while j <= #raw_dest do
    if raw_dest:find("^\\%p", j) then
      if raw_dest:sub(j + 1, j + 1) == "#" then
        return j, j + 2
      end
      j = j + 2
    elseif raw_dest:sub(j, j) == "#" then
      return j, j + 1
    else
      j = j + 1
    end
  end
  return #raw_dest + 1, nil
end

local function split_destination(dest)
  dest = unescape_dest(dest)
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
  local link_gen = 0
  local dest_ctx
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
        openers[#openers + 1] = { col = col, image = image, gen = link_gen }
      else
        local opener = table.remove(openers)
        local live = opener and (opener.image or opener.gen == link_gen)
        if live and line:byte(at + 1) == 40 then -- "("
          local dest, close
          dest, close, dest_ctx = link_tail(line, at + 1, opaque, dest_ctx)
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
            -- Links do not nest: bumping the generation invalidates all outer
            -- non-image openers in O(1), while images may still sit in a link.
            if not opener.image then
              link_gen = link_gen + 1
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

local function scan_url_at(line, at, s, scheme, opaque, taken, spans)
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
    return true
  end
  return false
end

-- `taken` holds the constructs a URL belongs to when it starts inside one.
local function add_urls(line, opaque, taken, spans)
  local has_http = line:find("://", 1, true) ~= nil
  local has_mailto = line:find(":", 1, true) ~= nil and line:find("[Mm][Aa][Ii][Ll][Tt][Oo]:") ~= nil
  if not has_http and not has_mailto then
    return
  end
  local start_count = #spans
  if has_http then
    for at in line:gmatch("()[Hh][Tt][Tt][Pp]") do
      local s = at - 1
      -- A redirect or archive address holds a second one, which is not its own link.
      local nested = spans[#spans] and s < spans[#spans].e
      -- Check the preceding byte before matching the scheme so long runs of "http" stay linear.
      local word_before = s > 0 and line:sub(s, s):find("%w")
      if not (nested or word_before or in_any(opaque, s) or in_any(taken, s)) then
        local scheme = line:match("^[Hh][Tt][Tt][Pp][Ss]?://", at)
        if scheme then
          scan_url_at(line, at, s, scheme, opaque, taken, spans)
        end
      end
    end
  end
  if has_mailto then
    local http_ranges = #spans > start_count and prepare_ranges(vim.list_slice(spans, start_count + 1)) or nil
    for at in line:gmatch("()[Mm][Aa][Ii][Ll][Tt][Oo]:") do
      local s = at - 1
      local word_before = s > 0 and line:sub(s, s):find("%w")
      local nested = http_ranges and in_any(http_ranges, s)
      if not (nested or word_before or in_any(opaque, s) or in_any(taken, s)) then
        local scheme = line:sub(at, at + 6)
        local url = line:match('^[^%s%c<>"`]+', at)
        local angle = s > 0
          and line:byte(s) == 60 -- "<"
          and line:byte(at + #url) == 62 -- ">"
          and not M.is_escaped(line, s - 1)
        if not angle then
          url = trim_url(url)
          if s >= 2 and line:byte(s - 1) == 61 and line:byte(s) == 61 then
            url = trim_url((url:gsub("==$", "")))
          end
        end
        local body = url:sub(#scheme + 1)
        local addr = body:match("^([^?]*)")
        if addr and addr:find("^[^%s@]+@[^%s@]+$") then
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
    if #spans > start_count + 1 then
      table.sort(spans, by_start)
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
    taken = #links > 0 and append(append({}, links), wikis) or wikis
  end
  taken = prepare_ranges(taken)
  add_urls(line, opaque, taken, urls)
  return wikis, links, urls
end

-- The byte ranges that are an address and not visible text.
local function destination_ranges(wikis, links, urls)
  local ranges = {}
  local n = 0
  for i = 1, #wikis do
    local span = wikis[i]
    n = n + 1
    ranges[n] = { s = span.s, e = span.alias and span.inner_s or span.e }
  end
  for i = 1, #links do
    local span = links[i]
    n = n + 1
    ranges[n] = { s = span.inner_e, e = span.e }
  end
  for i = 1, #urls do
    local span = urls[i]
    n = n + 1
    ranges[n] = { s = span.inner_s, e = span.inner_e }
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

local function is_block_id_byte(b)
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45
end

local function add_block_id(line, opaque, spans)
  if not line:find("^", 1, true) then
    return
  end
  local stop = #line
  while stop > 0 do
    local b = line:byte(stop)
    if b ~= 32 and b ~= 9 then
      break
    end
    stop = stop - 1
  end
  local j = stop
  while j > 0 and is_block_id_byte(line:byte(j)) do
    j = j - 1
  end
  if j == stop or j == 0 or line:byte(j) ~= 94 then -- "^"
    return
  end
  local s = j - 1
  local prev = s > 0 and line:byte(s)
  if (not prev or prev == 32 or prev == 9) and not in_any(opaque, s) then
    local name = line:sub(j + 1, stop)
    spans[#spans + 1] = { kind = "blockid", s = s, e = stop, inner_s = s, inner_e = stop, name = name }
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

-- Key for the CommonMark `openers_bottom` table: pairing depends only on the
-- closer's character, length mod 3, and whether it can also open.
local function closer_key(run)
  local base = run.char == "*" and 0 or run.char == "_" and 6 or 12
  return base + (run.length % 3) * 2 + (run.can_open and 1 or 0)
end

-- Matches `run` against the openers on `stack`, then keeps what is left of it
-- as an opener. Openers take from their inner end and closers from theirs, so
-- that `***x***` nests emphasis around strong. `bottoms` is allocated lazily
-- when a closer fails to match so normal lines avoid per-scope overhead.
local function match_run(stack, bottoms, run, spans)
  if run.can_close and run.s < run.e then
    local key
    local bottom = 0
    if bottoms then
      key = closer_key(run)
      bottom = bottoms[key] or 0
    end
    local i = #stack
    local stack_len = i
    while run.s < run.e and i > bottom do
      local opener = stack[i]
      if pairs_with(opener, run) then
        local double = opener.e - opener.s >= 2 and run.e - run.s >= 2
        local width = double and 2 or 1
        local kind = run.char == "~" and "strike" or double and "strong" or "emph"
        spans[#spans + 1] = { kind = kind, s = opener.e - width, e = run.s + width, inner_s = opener.e, inner_e = run.s }
        opener.e = opener.e - width
        run.s = run.s + width
        -- Openers inside the new span can no longer close without crossing it.
        for above = stack_len, i + 1, -1 do
          stack[above] = nil
        end
        if opener.s == opener.e then
          stack[i] = nil
          i = i - 1
        end
        stack_len = i
        if bottoms then
          for k, b in pairs(bottoms) do
            if b > stack_len then
              bottoms[k] = stack_len
            end
          end
          if bottom > stack_len then
            bottom = stack_len
          end
        end
      else
        i = i - 1
      end
    end
    if run.s < run.e and stack_len > 0 then
      if not bottoms then
        bottoms = {}
        key = closer_key(run)
      end
      bottoms[key] = stack_len
    end
    if run.can_open and run.s < run.e then
      stack[stack_len + 1] = run
    end
    return bottoms
  elseif run.can_open and run.s < run.e then
    stack[#stack + 1] = run
  end
  return bottoms
end

-- Strong, emphasis and strike. Each link has its own stack of openers, so that
-- no pair crosses the boundary of a link text or alias.
local function add_emphasis(line, hidden, containers, spans)
  if not (line:find("*", 1, true) or line:find("_", 1, true) or line:find("~~", 1, true)) then
    return
  end
  local n = #containers
  local ci, active
  if n > 8 then
    for i = 2, n do
      if containers[i].s < containers[i - 1].s then
        local sorted = {}
        for j = 1, n do
          sorted[j] = containers[j]
        end
        table.sort(sorted, by_start)
        containers = sorted
        break
      end
    end
    ci, active = 1, {}
  end

  local stacks, bottoms_by_scope = {}, nil
  local from = 1
  while true do
    local at = line:find("[*_~]", from)
    if not at then
      return
    end
    local run
    run, from = delimiter_run(line, at, hidden)
    if run then
      local col = run.s
      local scope = -1
      if n <= 8 then
        for i = 1, n do
          local span = containers[i]
          if col >= span.s and col < span.e and span.s > scope then
            scope = span.s
          end
        end
      else
        while ci <= n and containers[ci].s <= col do
          active[#active + 1] = containers[ci]
          ci = ci + 1
        end
        while #active > 0 and active[#active].e <= col do
          active[#active] = nil
        end
        local top = active[#active]
        if top then
          scope = top.s
        end
      end
      local stack = stacks[scope]
      if not stack then
        stack = {}
        stacks[scope] = stack
      end
      local bottoms = bottoms_by_scope and bottoms_by_scope[scope] or nil
      local new_bottoms = match_run(stack, bottoms, run, spans)
      if new_bottoms and not bottoms then
        bottoms_by_scope = bottoms_by_scope or {}
        bottoms_by_scope[scope] = new_bottoms
      end
    end
  end
end

-- Every inline construct (code, comment, wiki, link, URL scheme `://`, tag,
-- emoji, mark, block id, emphasis, strike) contains at least one of these ASCII
-- bytes, so lines without them need no further scanning.
local MAYBE_INLINE = "[`%[<#:=^*_~%%]"

local EMPTY = {}

local function parse_line(line, profile)
  if #line == 0 or not line:find(MAYBE_INLINE) then
    return {}
  end

  local opaque = line:find("`", 1, true) and opaque_spans(line) or EMPTY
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

  local hidden = prepare_ranges(append(destination_ranges(wikis, links, urls), opaque))
  -- Tag and emoji names may hold `_`, which must not act as a delimiter.
  local words = {}
  if profile.tags then
    add_tags(line, hidden, words)
  end
  if profile.emoji then
    add_emoji(line, hidden, words)
  end
  if #words > 0 then
    append(spans, words)
  end
  if profile.mark then
    add_marks(line, hidden, spans)
  end
  if profile.block_ids then
    add_block_id(line, opaque, spans)
  end
  if #words > 0 then
    hidden = prepare_ranges(append(hidden, words))
  end
  local containers = #wikis > 0 and (#links > 0 and append(append({}, wikis), links) or wikis) or links
  add_emphasis(line, hidden, containers, spans)

  if #spans > 1 then
    table.sort(spans, by_start)
  end
  return spans
end

--- Narrowest inline span matching `kinds` at 0-based byte column `col`, respecting
--- `block_line` context and `hidden_from`. Returns nil outside text blocks.
---@param line string
---@param block_line table|nil
---@param col integer
---@param profile table
---@param kinds table<string, boolean>
---@return table|nil
function M.link_at(line, block_line, col, profile, kinds)
  if not block_line or (block_line.ctx ~= "text" and block_line.ctx ~= "front") then
    return nil
  end
  if block_line.hidden_from and col >= block_line.hidden_from then
    return nil
  end
  local best
  for _, span in ipairs(M.scan(line, profile)) do
    if block_line.hidden_from and span.s >= block_line.hidden_from then
      break
    end
    if kinds[span.kind] and col >= span.s and col < span.e then
      if not best or (span.e - span.s) < (best.e - best.s) then
        best = span
      end
    end
  end
  return best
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
