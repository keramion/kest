-- The only block-level Markdown syntax of the notes plugin. Columns are 0-based
-- bytes.
local flavor = require("rustim.notes.flavor")
local inline = require("rustim.notes.inline")
local text = require("rustim.notes.text")

local M = {}

-- Bytes are compared in place, because taking substrings on every line of a
-- vault dominated the indexing time.
local TAB, SPACE, QUOTE, HASH, APOSTROPHE = ("\t \"#'"):byte(1, -1)
local STAR, PLUS, DASH, DOT, LESS = ("*+-.<"):byte(1, -1)
local GREATER, BRACKET, UNDERSCORE, BACKTICK = (">[_`"):byte(1, -1)
local ZERO, NINE = ("09"):byte(1, -1)
-- Tab to carriage return: the control characters `%s` counts as blank.
local FIRST_CONTROL_SPACE, LAST_CONTROL_SPACE = ("\t\r"):byte(1, -1)

local function entry(out, ctx, kind, text_col)
  if out then
    out.ctx = ctx
    out.kind = kind
    out.quote = 0
    out.text_col = text_col
    out.level = nil
    out.indent = nil
    out.marker = nil
    out.task = nil
    out.lang = nil
    out.callout = nil
    out.hidden_from = nil
    out.table = nil
    return out
  end
  return { ctx = ctx, kind = kind, quote = 0, text_col = text_col }
end

-- 1-based byte index of the first character at or after `from` that is not a
-- space or tab, or `#line + 1` if none exists. Scanning bytes directly avoids
-- allocating a substring when checking past the start of a line.
local function first_nonblank(line, from)
  local len = #line
  for i = from or 1, len do
    local b = line:byte(i)
    if b ~= SPACE and b ~= TAB then
      return i
    end
  end
  return len + 1
end

local function content_col(line)
  return first_nonblank(line, 1) - 1
end

-- The column reached after the first `upto` bytes of `line`: a tab runs to the
-- next multiple of four.
local function column(line, upto)
  local col = 0
  for i = 1, upto do
    col = line:byte(i) == TAB and col + 4 - col % 4 or col + 1
  end
  return col
end

-- Columns of indent before byte `col` of the content behind a quote prefix of
-- `off` bytes. Tab stops count from the start of the line, and a tab after `>`
-- gives only one of its columns to the marker.
local function indentation(line, off, col)
  local base = column(line, off)
  if off > 0 and line:byte(off) == TAB then
    base = column(line, off - 1) + 1
  end
  return column(line, off + col) - base
end

-- From four columns on a line is indented code, which counts as plain text, so
-- headings and fences may be indented by three spaces at most.
local function block_start(line)
  local i = 1
  while i <= 3 and line:byte(i) == SPACE do
    i = i + 1
  end
  return i
end

local function heading_level(line, start)
  local s = start or block_start(line)
  if line:byte(s) ~= HASH then
    return nil
  end
  local i = s + 1
  while i <= s + 6 and line:byte(i) == HASH do
    i = i + 1
  end
  local level = i - s
  if level <= 6 then
    local after = line:byte(i)
    if not after or after == SPACE or after == TAB then
      return level
    end
  end
end

-- True if `line` is a frontmatter fence (`---`, or `...` when `allow_dots`).
local function is_front_delim(line, allow_dots)
  if #line < 3 then
    return false
  end
  local b = line:byte(1)
  if b ~= DASH and not (allow_dots and b == DOT) then
    return false
  end
  if line:byte(2) ~= b or line:byte(3) ~= b then
    return false
  end
  return first_nonblank(line, 4) > #line
end

-- Index of the line that ends the frontmatter. Without one, a leading `---` is
-- only a rule and must not swallow the note.
local function frontmatter_end(src)
  if not (src[1] and is_front_delim(src[1], false)) then
    return nil
  end
  for i = 2, #src do
    if is_front_delim(src[i], true) then
      return i
    end
  end
end

-- The column behind the HTML comments that start `line`, 0 without one, or nil
-- if the last of them is still open. An HTML comment must start its line, since
-- `<!--` in prose is usually a mention of it.
local function html_comments_end(line)
  local done = 0
  while true do
    local from = first_nonblank(line, done + 1)
    if line:byte(from) ~= LESS or line:sub(from, from + 3) ~= "<!--" then
      return done
    end
    -- Searching from the dashes of the opener accepts `<!-->` as closed.
    local _, close = line:find("-->", from + 2, true)
    if not close then
      return nil
    end
    done = close
  end
end

-- The delimiter that ends a comment block left open by `line`, or nil, and for
-- `%%` the byte column of its opener. Also returns the byte offset after any
-- leading closed HTML comments so callers do not rescan them.
-- `%%` also opens after text: its closer looks like its opener, so missing one
-- opener would invert every later block.
local function opens_comment(line, profile)
  local rest = html_comments_end(line)
  if not rest then
    return "-->", nil, 0
  end
  if not (profile.comments and line:find("%%", rest + 1, true)) then
    return nil, nil, rest
  end
  local col = inline.open_percent(rest == 0 and line or line:sub(rest + 1), profile)
  if col then
    return "%%", rest + col, rest
  end
  return nil, nil, rest
end

-- Strips at most `limit` quote markers. Returns how many there were and the
-- byte column behind the last one. A limit keeps a `>` that belongs to the
-- content of a quoted fence or comment.
local function quote_prefix(line, limit)
  local depth, pos = 0, 1
  while depth < limit do
    local b = line:byte(pos)
    if b ~= GREATER and b ~= SPACE then
      break
    end
    local i = pos
    while i < pos + 3 and line:byte(i) == SPACE do
      i = i + 1
    end
    if line:byte(i) ~= GREATER then
      break
    end
    i = i + 1
    local sep = line:byte(i)
    if sep == SPACE or sep == TAB then
      i = i + 1
    end
    depth, pos = depth + 1, i
  end
  return depth, pos - 1
end

-- Scans bytes in place so non-rule lines (most lines in a note) do not allocate
-- substrings via gsub/rep.
local function is_rule(body, start)
  local s = start or block_start(body)
  local char = body:byte(s)
  if char ~= DASH and char ~= STAR and char ~= UNDERSCORE then
    return false
  end
  local count = 1
  for i = s + 1, #body do
    local b = body:byte(i)
    if b == char then
      count = count + 1
    elseif b ~= SPACE and b ~= TAB then
      return false
    end
  end
  return count >= 3
end

-- Returns the indent, the marker and the 0-based column of the item's content.
-- Any indent counts, because nested items are often four or more columns in.
local function list_item(line, col)
  col = col or content_col(line)
  local b = line:byte(col + 1)
  if not b then
    return nil
  end
  local marker
  if b == DASH or b == STAR or b == PLUS then
    marker = line:sub(col + 1, col + 1)
  elseif b >= ZERO and b <= NINE then
    marker = line:match("^%d+[.)]", col + 1)
    -- Nine digits is the CommonMark limit for an ordered marker.
    if not marker or #marker > 10 then
      return nil
    end
  else
    return nil
  end
  local after = col + #marker + 1
  local sep = line:byte(after)
  if sep and sep ~= SPACE and sep ~= TAB then
    return nil
  end
  return col, marker, first_nonblank(line, after) - 1
end

-- A fence opens at any indent and also behind a list marker, because code under
-- a list item sits at the item's column. Missing one there would turn its closer
-- into an opener and hide the rest of the note.
local function opening_fence(line, off, body, in_list)
  -- A fence requires at least three consecutive backticks or tildes; skip
  -- list/indentation checks on lines that contain neither.
  if not (body:find("```", 1, true) or body:find("~~~", 1, true)) then
    return nil
  end
  local body_col = content_col(body)
  local _, _, content = list_item(body, body_col)
  local col = content or body_col
  local indent = indentation(line, off, col)
  -- Outside a list, four columns make indented code, which is plain text.
  if not (content or in_list) and indent > 3 then
    return nil
  end
  local at = col + 1
  local run = body:match("^```+", at) or body:match("^~~~+", at)
  if not run then
    return nil
  end
  local info = body:sub(at + #run)
  -- A backtick in the info string means this is inline code such as ```a```.
  if run:byte(1) == BACKTICK and info:find("`", 1, true) then
    return nil
  end
  return { char = run:sub(1, 1), length = #run, indent = indent, item = content ~= nil }, info:match("[^ \t]+")
end

-- The closer may sit up to three columns right of the opener, as in CommonMark.
local function closes_fence(line, off, fence)
  local lead, run = line:sub(off + 1):match("^([ \t]*)(" .. fence.char .. "+)[ \t]*$")
  return run ~= nil and #run >= fence.length and indentation(line, off, #lead) <= fence.indent + 3
end

-- The state may be any one character, including a multibyte one.
local function task_state(text)
  local state, after = text:match("^%[([%z\1-\127\194-\244][\128-\191]*)%]()")
  if state and (after > #text or text:find("^[ \t]", after)) then
    return state
  end
end

local GITHUB_CALLOUTS = { note = true, tip = true, important = true, warning = true, caution = true }

-- The returned `title_col` is relative to `line`.
local function callout(line, profile)
  local kind, fold, after = line:match("^ ? ? ?%[!([^%[%]]+)%]([+-]?)()")
  if not kind or not (after > #line or line:find("^[ \t]", after)) then
    return nil
  end
  kind = text.fold(kind)
  if profile.callouts ~= "all" and not GITHUB_CALLOUTS[kind] then
    return nil
  end
  return {
    type = kind,
    fold = fold ~= "" and fold or nil,
    title_col = after - 1 + content_col(line:sub(after)),
  }
end

-- A line that starts no fence and continues no block. `off` is the column of
-- `body` behind the quote markers. Also returns `col` (first non-blank column
-- in `body`) so callers do not rescan leading whitespace.
local function block_entry(body, off, closer, profile, reuse)
  local col = content_col(body)
  if col == #body then
    return entry(reuse, "text", "blank", off + col), col
  end

  -- A line with text ahead of the opener is still mostly visible.
  if closer and body:find(closer == "%%" and "%%" or "<!--", col + 1, true) == col + 1 then
    return entry(reuse, "comment", "comment", off + col), col
  end

  local start = block_start(body)
  local level = heading_level(body, start)
  if level then
    local out = entry(reuse, "text", "heading", off + col)
    out.level = level
    return out, col
  end

  -- Rules come before items: `- - -` and `* * *` look like both.
  if is_rule(body, start) then
    return entry(reuse, "text", "hr", off + col), col
  end

  local indent, marker, content = list_item(body, col)
  if marker then
    local out = entry(reuse, "text", "item", off + content)
    out.indent, out.marker = indent, marker
    if body:byte(content + 1) == BRACKET then
      out.task = task_state(body:sub(content + 1))
    end
    return out, col
  end

  if body:byte(start) == BRACKET and body:find("^%[%^[^%[%] \t]+%]:", start) then
    return entry(reuse, "text", "footnote", off + col), col
  end

  return entry(reuse, "text", "para", off + col), col
end

-- Byte ranges between the pipes of a table row, starting at column `from`. The
-- outer pipes are optional and delimit no cell of their own.
local function row_cells(line, from)
  local cells = {}
  local start = from + content_col(line:sub(from + 1))
  if line:sub(start + 1, start + 1) == "|" then
    start = start + 1
  end
  local at = line:find("|", start + 1, true)
  while at do
    if not inline.is_escaped(line, at - 1) then
      cells[#cells + 1] = { s = start, e = at - 1 }
      start = at
    end
    at = line:find("|", at + 1, true)
  end
  if line:find("[^ \t]", start + 1) then
    cells[#cells + 1] = { s = start, e = #line }
  end
  return cells
end

-- The column alignments if `line` is a delimiter row, otherwise nil.
local function alignments(line, from)
  -- Without a pipe `---` is a rule or plain text, never a table.
  if not line:find("|", from + 1, true) then
    return nil
  end
  local align = {}
  for i, cell in ipairs(row_cells(line, from)) do
    local left, right = line:sub(cell.s + 1, cell.e):match("^[ \t]*(:?)%-+(:?)[ \t]*$")
    if not left then
      return nil
    end
    if left == ":" then
      align[i] = right == ":" and "center" or "left"
    else
      align[i] = right == ":" and "right" or "none"
    end
  end
  return align[1] and align or nil
end

-- The column behind the `depth` quote markers of a parsed line.
local function quote_end(line, depth)
  local _, off = quote_prefix(line, depth)
  return off
end

-- Tables need the line after the header, so they are found once every line has
-- its own kind. Only paragraph lines can be rows: any other block ends a table.
-- Scanning starts at line `from`, which no table may reach into from above. Lines
-- behind `parsed` were classified by an earlier scan, so once this one stands
-- where that one stood too, the rest is already right.
local function add_tables(src, out, from, parsed)
  local function is_row(i, depth)
    local l = out[i]
    return l ~= nil and (l.kind == "para" or l.kind == "table") and l.quote == depth
  end

  -- Four or more columns of indent make indented code, not a table.
  local function indented(i)
    return content_col(src[i]:sub(quote_end(src[i], out[i].quote) + 1)) > 3
  end

  local function cells_of(i)
    return row_cells(src[i], quote_end(src[i], out[i].quote))
  end

  local i = from
  while i <= #src do
    if i > parsed and not (out[i].table and out[i].table.first ~= i - 1) then
      return
    end

    local depth = out[i].quote
    local align, cells
    if is_row(i, depth) and is_row(i + 1, depth) and not out[i].callout then
      if not (indented(i) or indented(i + 1)) then
        align = alignments(src[i + 1], quote_end(src[i + 1], depth))
        cells = align and cells_of(i)
      end
    end

    if align and #cells == #align then
      local stop = i + 2
      while is_row(stop, depth) and not indented(stop) do
        stop = stop + 1
      end
      for row = i, stop - 1 do
        out[row].kind = "table"
        out[row].table = {
          first = i - 1,
          last = stop - 1,
          row = row == i and "head" or row == i + 1 and "delim" or "body",
          align = align,
          cells = cells_of(row),
        }
      end
      i = stop
    else
      if out[i].table then
        out[i].kind, out[i].table = "para", nil
      end
      i = i + 1
    end
  end
end

-- What one line hands on to the next. A state is never changed once made, so
-- that the many lines which change nothing share it.
--   fence, closer   the open fence or the delimiter of the open comment block
--   depth           quote depth of that block, 0 without one
--   previous        quote depth of the line
--   in_list         indented lines can still belong to a list item
local INITIAL = { depth = 0, previous = 0, in_list = false }

local function next_state(state, fence, closer, depth, previous, in_list, mutate)
  if not (fence or closer) then
    depth = 0
  end
  if mutate then
    state.fence, state.closer, state.depth, state.previous, state.in_list =
      fence, closer, depth, previous, in_list
    return state
  end
  if
    fence == state.fence
    and closer == state.closer
    and depth == state.depth
    and previous == state.previous
    and in_list == state.in_list
  then
    return state
  end
  return { fence = fence, closer = closer, depth = depth, previous = previous, in_list = in_list }
end

local function same_state(a, b)
  local f, g = a.fence, b.fence
  return a.closer == b.closer
    and a.depth == b.depth
    and a.previous == b.previous
    and a.in_list == b.in_list
    and (f == g or (f ~= nil and g ~= nil and f.char == g.char and f.length == g.length and f.indent == g.indent))
end

-- Classifies a line that follows `state` and is not part of the frontmatter.
-- When `reuse` is provided (only by callers that discard each line immediately
-- and own a private `state`), both `reuse` and `state` are updated in place to
-- avoid per-line table allocations during bulk indexing.
-- Returns the entry, the state behind it, and the 0-based column where
-- uncommented text starts.
local function step(state, line, profile, reuse)
  local fence, closer = state.fence, state.closer
  local block_depth, in_list = state.depth, state.in_list

  local limit = (fence or closer) and block_depth or math.huge
  local depth, off = quote_prefix(line, limit)
  -- Leaving a quote ends every block inside it.
  if (fence or closer) and depth < block_depth then
    fence, closer = nil, nil
    depth, off = quote_prefix(line, math.huge)
  end
  local body = off == 0 and line or line:sub(off + 1)

  local out
  local html_end = 0
  if fence then
    if closes_fence(line, off, fence) then
      out = entry(reuse, "fence", "fence", off + content_col(body))
      fence = nil
    else
      out = entry(reuse, "code", "code", off)
    end
  elseif closer then
    out = entry(reuse, "comment", "comment", off)
    local _, last = body:find(closer, 1, true)
    if last then
      closer = opens_comment(body:sub(last + 1), profile)
    end
  else
    block_depth = depth
    local opened, lang = opening_fence(line, off, body, in_list)
    if opened then
      in_list = opened.item or (in_list and opened.indent > 0)
      -- Only the opening line asks for it, and states must compare by what counts.
      opened.item = nil
      fence = opened
      out = entry(reuse, "fence", "fence", off + content_col(body))
      out.lang = lang
    else
      local opener_col, body_col
      closer, opener_col, html_end = opens_comment(body, profile)
      out, body_col = block_entry(body, off, closer, profile, reuse)
      -- A comment that opens behind text hides only the rest of this line.
      if opener_col and out.ctx == "text" then
        out.hidden_from = off + opener_col
      end
      if out.kind == "item" then
        in_list = true
      elseif out.kind ~= "blank" and body_col == 0 then
        in_list = false
      end
      if depth > state.previous and out.kind == "para" and body:byte(block_start(body)) == BRACKET then
        local found = callout(body, profile)
        if found then
          found.title_col = off + found.title_col
          out.callout = found
        end
      end
    end
  end
  out.quote = depth
  return out, next_state(state, fence, closer, block_depth, depth, in_list, reuse ~= nil), off + html_end
end

--- Like `lines`, but keeps what `update` needs to follow later edits:
--- `{src, profile, L, states, front_end}`, where `states[i]` is the parser state
--- behind `src[i]`. The result takes over `src`.
---@param src string[]
---@param profile table
---@return table
local function tracked(src, profile)
  local L, states = {}, {}
  local front_end = frontmatter_end(src)
  local state = INITIAL
  for i, line in ipairs(src) do
    if front_end and i <= front_end then
      L[i] = entry(nil, "front", "front", 0)
    else
      L[i], state = step(state, line, profile)
    end
    states[i] = state
  end
  add_tables(src, L, 1, #src)
  return { src = src, profile = profile, L = L, states = states, front_end = front_end }
end
M.tracked = tracked

--- Classify every line of a note; `result[i]` describes `src[i]`.
---@param src string[]
---@param profile table
---@return table[]
function M.lines(src, profile)
  return tracked(src, profile).L
end

-- Puts `items` in place of `list[first + 1 .. old_last]`.
local function splice(list, first, old_last, items)
  local count, delta = #list, #items - (old_last - first)
  if delta ~= 0 then
    table.move(list, old_last + 1, count, old_last + 1 + delta)
    for i = count, count + delta + 1, -1 do
      list[i] = nil
    end
  end
  for i = 1, #items do
    list[first + i] = items[i]
  end
end

-- The frontmatter end of `src` after rows `[first, new_last)` changed, avoiding a
-- search through the whole note where the earlier result already answers it.
local function updated_front_end(src, front_end, first, new_last)
  if front_end and first >= front_end then
    return front_end
  end
  if not front_end and first > 0 and src[1] and is_front_delim(src[1], false) then
    -- There was no closing line, so only a changed one can be it now.
    for i = math.max(first + 1, 2), new_last do
      if is_front_delim(src[i], true) then
        return i
      end
    end
    return nil
  end
  return frontmatter_end(src)
end

--- Brings a `tracked` result up to date in place after its rows
--- `[first, old_last)` were replaced by `new`. Only the lines from `first` until
--- the parser agrees with the earlier result again are parsed.
---@param result table
---@param first integer
---@param old_last integer
---@param new string[]
function M.update(result, first, old_last, new)
  local src, L, states = result.src, result.L, result.states
  local old_front = result.front_end
  local new_last = first + #new
  local delta = new_last - old_last
  -- The earlier state before the first unchanged line, read before it is lost.
  local earlier = states[old_last] or INITIAL

  splice(src, first, old_last, new)
  local blank = {}
  for i = 1, #new do
    blank[i] = false
  end
  splice(L, first, old_last, blank)
  splice(states, first, old_last, blank)

  local front_end = updated_front_end(src, old_front, first, new_last)
  result.front_end = front_end
  -- Gaining or losing the frontmatter changes lines above the edit as well.
  local restart = (front_end == nil) == (old_front == nil) and first or 0

  local state = restart > 0 and states[restart] or INITIAL
  local stop = #src
  -- Rows are 0-based here: row `j` is `src[j + 1]`.
  for j = restart, #src - 1 do
    if
      j >= new_last
      and j >= (front_end or 0)
      and j - delta >= (old_front or 0)
      and same_state(state, earlier)
    then
      stop = j
      break
    end
    local i = j + 1
    if j >= new_last then
      earlier = states[i]
    end
    if front_end and i <= front_end then
      L[i] = entry(nil, "front", "front", 0)
    else
      L[i], state = step(state, src[i], result.profile)
    end
    states[i] = state
  end

  if delta ~= 0 then
    for i = stop + 1, #src do
      local tbl = L[i].table
      if tbl then
        tbl.first, tbl.last = tbl.first + delta, tbl.last + delta
      end
    end
  end

  -- The line above the first parsed one may now head a table, or belong to one
  -- that has to be read again from its header.
  local from = math.max(restart, 1)
  if restart > 0 and L[restart].table then
    from = L[restart].table.first + 1
  end
  add_tables(src, L, from, stop)
end

local LINK_KINDS = { wiki = true, embed = true, link = true, image = true }

-- A backward scan, because a pattern anchored at the end retries every blank of
-- a long run and takes quadratic time.
local function last_content(line, to)
  while to > 0 do
    local b = line:byte(to)
    if b ~= SPACE and b ~= TAB then
      break
    end
    to = to - 1
  end
  return to
end

--- The column where the closing run of `#` of a heading starts, including the
--- blanks before it, or nil. `from` is the column behind the opening run.
function M.closing_hashes(line, from)
  local stop = last_content(line, #line)
  local hashes = stop
  while hashes > from and line:byte(hashes) == HASH do
    hashes = hashes - 1
  end
  local blanks = hashes
  while blanks > from do
    local b = line:byte(blanks)
    if b ~= SPACE and b ~= TAB then
      break
    end
    blanks = blanks - 1
  end
  if hashes < stop and blanks < hashes then
    return blanks
  end
end

-- Trims Lua `%s` bytes (space, tab, LF, VT, FF, CR) from `line[first..last]`
-- without allocating an intermediate substring before trimming.
local function trim_bytes(line, first, last)
  while first <= last do
    local b = line:byte(first)
    if b ~= SPACE and (b < FIRST_CONTROL_SPACE or b > LAST_CONTROL_SPACE) then
      break
    end
    first = first + 1
  end
  while last >= first do
    local b = line:byte(last)
    if b ~= SPACE and (b < FIRST_CONTROL_SPACE or b > LAST_CONTROL_SPACE) then
      break
    end
    last = last - 1
  end
  return line:sub(first, last)
end

-- What a reader sees of a heading: its content between `from` and `to` without
-- delimiters, link targets, comments, block ids and escaping backslashes.
local function visible_text(line, spans, from, to)
  -- A closing run of `#` is part of the heading syntax.
  local closing = M.closing_hashes(line, from)
  if closing and closing < to then
    to = closing
  end

  -- Fast path: without spans or backslashes, nothing in the heading is hidden.
  if #spans == 0 and not line:find("\\", from + 1, true) then
    return trim_bytes(line, from + 1, to)
  end

  local hidden, literal = {}, {}
  local function mark(set, s, e)
    for col = s, e - 1 do
      set[col] = true
    end
  end
  for _, span in ipairs(spans) do
    if span.kind == "comment" or span.kind == "blockid" then
      mark(hidden, span.s, span.e)
    else
      mark(hidden, span.s, span.inner_s)
      mark(hidden, span.inner_e, span.e)
    end
    -- Backslashes are ordinary characters in code and addresses.
    if span.kind == "code" or span.kind == "url" then
      mark(literal, span.s, span.e)
    end
  end
  if line:find("\\", from + 1, true) then
    for at in line:gmatch("()%p") do
      local col = at - 1
      if not literal[col] and inline.is_escaped(line, col) then
        hidden[col - 1] = true
      end
    end
  end

  local out = {}
  local run_start
  for col = from, to - 1 do
    if not hidden[col] then
      run_start = run_start or col
    elseif run_start then
      out[#out + 1] = line:sub(run_start + 1, col)
      run_start = nil
    end
  end
  if run_start then
    out[#out + 1] = line:sub(run_start + 1, to)
  end
  return vim.trim(table.concat(out))
end

-- Repeated headings get `-1`, `-2` as on GitHub, skipping anchors that another
-- heading already took. `used` maps each taken anchor to its last suffix.
local function unique_slug(used, base)
  local slug = base
  while used[slug] do
    used[base] = used[base] + 1
    slug = base .. "-" .. used[base]
  end
  used[slug] = 0
  return slug
end

-- Frontmatter is read as a small YAML subset. Columns below are 1-based and
-- inclusive until a tag is recorded.

local function is_blank_or_comment(line, from)
  local at = line:find("[^ \t]", from)
  return not at or line:find("^#[ \t]", at) ~= nil or line:find("^#$", at) ~= nil
end

local function closing_quote(line, open)
  local quote = line:sub(open, open)
  local i = open + 1
  while i <= #line do
    local c = line:sub(i, i)
    if c == "\\" and quote == '"' then
      i = i + 2
    elseif c ~= quote then
      i = i + 1
    elseif quote == "'" and line:sub(i + 1, i + 1) == "'" then
      i = i + 2
    else
      return i
    end
  end
end

local function quoted_value(line, open, close)
  local inner = line:sub(open + 1, close - 1)
  if line:sub(open, open) == "'" then
    return (inner:gsub("''", "'"))
  end
  return (inner:gsub('\\([\\"])', "%1"))
end

-- `key: value` inside a list makes the item a map, not a string.
local function is_map(value)
  return value:find(":[ \t]") ~= nil or value:sub(-1) == ":"
end

-- The scalar from column `from` to the end of the line, or nil if it is not one.
local function scalar(line, from)
  local first = line:sub(from, from)
  if first == '"' or first == "'" then
    local close = closing_quote(line, from)
    if not close or not is_blank_or_comment(line, close + 1) then
      return nil
    end
    return { value = quoted_value(line, from, close), from = from + 1, to = close - 1, quoted = true }
  end
  if line:find("^[%[{|>&*]", from) then
    return nil
  end
  -- Stricter than YAML: `#` must be followed by a blank to start a comment, so
  -- that `tags: #a` and `Issue #12` keep their text.
  local comment = line:find("[ \t]#[ \t]", from) or line:find("[ \t]#$", from)
  local to = last_content(line, comment and comment - 1 or #line)
  return { value = line:sub(from, to), from = from, to = to }
end

local function flow_list(line, open)
  local items = {}
  local i = open + 1
  while true do
    i = line:find("[^ \t]", i)
    if not i then
      return nil
    end
    local c = line:sub(i, i)
    if c == "]" then
      break
    end

    local item, stop
    if c == '"' or c == "'" then
      local close = closing_quote(line, i)
      if not close then
        return nil
      end
      item = { value = quoted_value(line, i, close), from = i + 1, to = close - 1, quoted = true }
      stop = line:find("[^ \t]", close + 1)
    else
      stop = line:find("[,%[%]{}]", i)
      if not stop or stop == i then
        return nil
      end
      local to = last_content(line, stop - 1)
      item = { value = line:sub(i, to), from = i, to = to }
      if is_map(item.value) then
        return nil
      end
    end
    items[#items + 1] = item

    local separator = stop and line:sub(stop, stop)
    if separator == "]" then
      i = stop
      break
    elseif separator ~= "," then
      return nil
    end
    i = stop + 1
  end
  return is_blank_or_comment(line, i + 1) and items or nil
end

-- The items of the block list on the rows `rows`, and whether every row was a
-- plain item. Anything nested is left out and clears the flag.
local function block_list(src, rows)
  local items, plain = {}, true
  local indent, item
  for _, row in ipairs(rows) do
    local line = src[row]
    local col = line:find("[^ \t]")
    local is_item = line:find("^%-[ \t]", col) or line:find("^%-$", col)
    indent = indent or col
    if is_item and col == indent then
      local from = line:find("[^ \t]", col + 1)
      item = nil
      if from and not is_blank_or_comment(line, from) then
        item = scalar(line, from)
        if item and not item.quoted and (is_map(item.value) or line:find("^%-[ \t]", from)) then
          item = nil
        end
        if item then
          item.row = row
          items[#items + 1] = item
        else
          plain = false
        end
      end
    else
      -- A deeper line belongs to the item above, which then is no plain string.
      plain = false
      if item and col > indent then
        items[#items] = nil
        item = nil
      end
    end
  end
  return items, plain
end

-- What could not be read, as written: the text behind the colon and the lines
-- that belong to the key.
local function raw_value(src, row, from, stop)
  local parts = {}
  if from then
    parts[1] = src[row]:sub(from, last_content(src[row], #src[row]))
  end
  while stop > row and not src[stop]:find("[^ \t]") do
    stop = stop - 1
  end
  for i = row + 1, stop do
    parts[#parts + 1] = src[i]
  end
  return table.concat(parts, "\n")
end

local function item_values(items)
  local values = {}
  for i = 1, #items do
    values[i] = items[i].value
  end
  return values
end

-- The value of the key on `row`, whose lines end at `stop`. Returns the items of
-- a list or a single scalar as `items`, and `value` for `props` unless
-- `need_value` is false (list keys rebuild their own list from `items`).
local function property(src, row, colon, stop, need_value)
  local line = src[row]
  local from = first_nonblank(line, colon + 1)
  if from > #line or is_blank_or_comment(line, from) then
    from = nil
  end

  local rows
  if stop > row then
    rows = {}
    for i = row + 1, stop do
      local col = first_nonblank(src[i], 1)
      if col <= #src[i] and src[i]:byte(col) ~= HASH then
        rows[#rows + 1] = i
      end
    end
  end

  local items, value
  if rows and rows[1] then
    if not from and src[rows[1]]:find("^[ \t]*%-") then
      local plain
      items, plain = block_list(src, rows)
      if plain and need_value then
        value = item_values(items)
      end
    end
  elseif not from then
    items, value = {}, ""
  elseif line:byte(from) == BRACKET then
    items = flow_list(line, from)
    if need_value and items then
      value = item_values(items)
    end
  else
    local item = scalar(line, from)
    if item then
      items, value = { item }, item.value
    end
  end

  items = items or {}
  -- Only block items sit on a row of their own.
  for _, item in ipairs(items) do
    item.row = item.row or row
  end
  local used_raw = value == nil
  return items, need_value and (value or raw_value(src, row, from, stop)) or nil, used_raw
end

local LIST_KEYS = { tags = "tags", tag = "tags", aliases = "aliases", alias = "aliases" }

local function is_null(item)
  return not item.quoted and (item.value == "~" or item.value == "null")
end

-- Tags hold no commas, so `a, b` is two tags however it was written. The ranges
-- come from the line itself and include a written `#`.
local function add_tags(doc, line, row, item)
  local list = doc.props.tags
  for at, piece in line:sub(item.from, item.to):gmatch("()([^,]+)") do
    local lead = piece:find("[^ \t]")
    if lead then
      local written = piece:sub(lead, last_content(piece, #piece))
      local name = written:gsub("^#+", "")
      if name ~= "" then
        local col = item.from + at + lead - 3
        list[#list + 1] = name
        doc.tags[#doc.tags + 1] = { name = name, line = row - 1, col = col, end_col = col + #written }
      end
    end
  end
end

-- Extracts wikilinks and embeds from a raw frontmatter value slice, shifting
-- byte columns back to the full line so backlinks and rename edit in place.
local function add_frontmatter_links(doc, profile, line, row, from, to)
  local slice = line:sub(from, to)
  if not slice:find("[[", 1, true) then
    return
  end
  local offset = from - 1
  local line_idx = row - 1
  for _, span in ipairs(inline.scan(slice, profile)) do
    if span.kind == "wiki" or span.kind == "embed" then
      span.s = span.s + offset
      span.e = span.e + offset
      span.inner_s = span.inner_s + offset
      span.inner_e = span.inner_e + offset
      span.line = line_idx
      doc.links[#doc.links + 1] = span
    end
  end
end

-- End column (1-based inclusive) of `line` from `from` before an unquoted YAML
-- comment (`[ \t]#` followed by blank or end of line), or nil if all comment.
local function yaml_value_end(line, from)
  local len = #line
  local i = first_nonblank(line, from)
  if i > len or is_blank_or_comment(line, i) then
    return nil
  end
  local quote
  while i <= len do
    local b = line:byte(i)
    if quote then
      if quote == QUOTE and b == 92 then
        i = i + 2
      elseif b == quote then
        if quote == APOSTROPHE and line:byte(i + 1) == APOSTROPHE then
          i = i + 2
        else
          quote = nil
          i = i + 1
        end
      else
        i = i + 1
      end
    elseif b == QUOTE or b == APOSTROPHE then
      quote = b
      i = i + 1
    elseif (b == SPACE or b == TAB) and line:byte(i + 1) == HASH then
      local after = line:byte(i + 2)
      if not after or after == SPACE or after == TAB then
        return i - 1
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return len
end

local function read_frontmatter(src, stop, doc, profile)
  local row = 2
  while row < stop do
    local line = src[row]
    local colon
    local b = line:byte(1)
    -- Indented lines, comments and list items are no keys.
    if b and b ~= SPACE and b ~= TAB and b ~= HASH and b ~= DASH then
      local close = (b == QUOTE or b == APOSTROPHE) and closing_quote(line, 1)
      colon = line:find(":[ \t]", close or 1) or line:find(":$", close or 1)
    end

    local last = row
    if colon and colon > 1 then
      while last + 1 < stop do
        local following = src[last + 1]
        if not (following == "" or following:find("^[ \t#]") or following:find("^%-[ \t]") or following == "-") then
          break
        end
        last = last + 1
      end

      local key = line:sub(1, last_content(line, colon - 1))
      local quote = key:sub(1, 1)
      if (quote == '"' or quote == "'") and closing_quote(key, 1) == #key then
        key = quoted_value(key, 1, #key)
      end

      local list_key = LIST_KEYS[key]
      local items, value, used_raw = property(src, row, colon, last, list_key == nil)
      if not list_key then
        doc.props[key] = value
        if profile.wikilinks then
          if not used_raw then
            for _, item in ipairs(items) do
              add_frontmatter_links(doc, profile, src[item.row], item.row, item.from, item.to)
            end
          else
            for r = row, last do
              local rline = src[r]
              if rline:find("[[", r == row and colon + 1 or 1, true) then
                local start = r == row and colon + 1 or 1
                local finish = yaml_value_end(rline, start)
                if finish then
                  add_frontmatter_links(doc, profile, rline, r, start, finish)
                end
              end
            end
          end
        end
      else
        doc.props[list_key] = doc.props[list_key] or {}
        for _, item in ipairs(items) do
          if not is_null(item) then
            if list_key == "tags" then
              add_tags(doc, src[item.row], item.row, item)
            elseif item.value ~= "" then
              table.insert(doc.props.aliases, item.value)
            end
          end
        end
      end
    end
    row = last + 1
  end
end

--- Everything a note declares: what the index keeps of it.
---@param src string[]
---@param profile table
---@return table
function M.document(src, profile)
  local doc = { props = {}, headings = {}, links = {}, tags = {}, blocks = {}, tasks = {} }
  local slugs = {}

  local front_end = frontmatter_end(src)
  if front_end then
    read_frontmatter(src, front_end, doc, profile)
  end

  -- Step directly with private reusable `state` and `scratch` tables without
  -- building `L`/`states` arrays or running `add_tables`: table classification
  -- never changes `ctx`, headings, tasks, or comment bounds.
  local state = { depth = 0, previous = 0, in_list = false }
  local scratch = {}
  local links, tags, blocks, headings, tasks = doc.links, doc.tags, doc.blocks, doc.headings, doc.tasks
  for i = (front_end or 0) + 1, #src do
    local line = src[i]
    local l, first
    l, state, first = step(state, line, profile, scratch)
    if l.ctx == "text" and l.kind ~= "blank" then
      local row = i - 1
      local last = l.hidden_from or #line
      local raw_spans = inline.scan(line, profile)
      local spans = raw_spans
      if #raw_spans > 0 and (first > 0 or last < #line) then
        spans = {}
        for j = 1, #raw_spans do
          local span = raw_spans[j]
          if span.s >= first and span.s < last then
            spans[#spans + 1] = span
          end
        end
      end

      for j = 1, #spans do
        local span = spans[j]
        local kind = span.kind
        if LINK_KINDS[kind] then
          span.line = row
          links[#links + 1] = span
        elseif kind == "tag" then
          tags[#tags + 1] = { name = span.name, line = row, col = span.s, end_col = span.e }
        elseif kind == "blockid" then
          blocks[#blocks + 1] = { id = span.name, line = row }
        end
      end

      if l.kind == "heading" and l.text_col >= first and l.text_col < last then
        local title = visible_text(line, spans, l.text_col + l.level, last)
        headings[#headings + 1] = {
          level = l.level,
          text = title,
          line = row,
          slug = unique_slug(slugs, flavor.slug(title)),
        }
      end
      if l.task and l.text_col < last then
        tasks[#tasks + 1] = { line = row, col = l.text_col, state = l.task }
      end
    end
  end

  return doc
end

return M
