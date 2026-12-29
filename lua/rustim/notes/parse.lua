-- The only block-level Markdown syntax of the notes plugin. Columns are 0-based
-- bytes.
local inline = require("rustim.notes.inline")
local text = require("rustim.notes.text")

local M = {}

local function entry(ctx, kind, text_col)
  return { ctx = ctx, kind = kind, quote = 0, text_col = text_col }
end

local function content_col(line)
  return (line:find("[^ \t]") or #line + 1) - 1
end

-- From four columns on a line is indented code, which counts as plain text, so
-- headings and fences may be indented by three spaces at most.
local function block_start(line)
  return line:match("^ ? ? ?()")
end

local function heading_level(line)
  local hashes, after = line:match("^(#+)(.?)", block_start(line))
  if hashes and #hashes <= 6 and (after == "" or after == " ") then
    return #hashes
  end
end

-- Index of the line that ends the frontmatter. Without one, a leading `---` is
-- only a rule and must not swallow the note.
local function frontmatter_end(src)
  if not (src[1] and src[1]:find("^%-%-%-[ \t]*$")) then
    return nil
  end
  for i = 2, #src do
    if src[i]:find("^%-%-%-[ \t]*$") or src[i]:find("^%.%.%.[ \t]*$") then
      return i
    end
  end
end

-- True if `line` leaves a `%%` comment open. inline.scan owns what counts as a
-- delimiter (code spans, escapes, addresses): an appended closer yields a
-- comment reaching the end only if some `%%` was still waiting for one.
local function opens_percent(line, profile)
  if not (profile.comments and line:find("%%", 1, true)) then
    return false
  end
  local probe = line .. " %%"
  if #probe > inline.MAX_LINE then
    return select(2, line:gsub("%%%%", "")) % 2 == 1
  end
  for _, span in ipairs(inline.scan(probe, profile)) do
    if span.kind == "comment" and span.e == #probe then
      return true
    end
  end
  return false
end

-- The delimiter that ends a comment block left open by `line`, or nil.
-- An HTML comment must start its line, since `<!--` in prose is usually a
-- mention of it. `%%` also opens after text: its closer looks like its opener,
-- so missing one opener would invert every later block.
local function opens_comment(line, profile)
  local from = content_col(line) + 1
  while line:sub(from, from + 3) == "<!--" do
    -- Searching from the dashes of the opener accepts `<!-->` as closed.
    local _, close = line:find("-->", from + 2, true)
    if not close then
      return "-->"
    end
    line = line:sub(close + 1)
    from = content_col(line) + 1
  end
  if opens_percent(line, profile) then
    return "%%"
  end
end

-- Strips at most `limit` quote markers. Returns how many there were and the
-- byte column behind the last one. A limit keeps a `>` that belongs to the
-- content of a quoted fence or comment.
local function quote_prefix(line, limit)
  local depth, pos = 0, 1
  while depth < limit do
    local stop = line:match("^ ? ? ?>[ \t]?()", pos)
    if not stop then
      break
    end
    depth, pos = depth + 1, stop
  end
  return depth, pos - 1
end

local function is_rule(line)
  local rest = line:sub(block_start(line))
  local char = rest:match("^[-*_]")
  if not char then
    return false
  end
  local marks = rest:gsub("[ \t]", "")
  return #marks >= 3 and marks == char:rep(#marks)
end

-- Returns the indent, the marker and the 0-based column of the item's content.
-- Any indent counts, because nested items are often four or more columns in.
local function list_item(line)
  local indent, marker = line:match("^([ \t]*)([-*+])")
  if not marker then
    indent, marker = line:match("^([ \t]*)(%d+[.)])")
    -- Nine digits is the CommonMark limit for an ordered marker.
    if not marker or #marker > 10 then
      return nil
    end
  end
  local after = #indent + #marker + 1
  if not line:find("^[ \t]", after) and after <= #line then
    return nil
  end
  return #indent, marker, after - 1 + content_col(line:sub(after))
end

-- A fence opens at any indent and also behind a list marker, because code under
-- a list item sits at the item's column. Missing one there would turn its closer
-- into an opener and hide the rest of the note.
local function opening_fence(line, in_list)
  local _, _, content = list_item(line)
  local col = content or content_col(line)
  -- Outside a list, four columns make indented code, which is plain text.
  if not (content or in_list) and col > 3 then
    return nil
  end
  local at = col + 1
  local run = line:match("^```+", at) or line:match("^~~~+", at)
  if not run then
    return nil
  end
  local info = line:sub(at + #run)
  -- A backtick in the info string means this is inline code such as ```a```.
  if run:sub(1, 1) == "`" and info:find("`", 1, true) then
    return nil
  end
  return { char = run:sub(1, 1), length = #run, col = col, item = content ~= nil }, info:match("[^ \t]+")
end

-- The closer may sit up to three columns right of the opener, as in CommonMark.
local function closes_fence(line, fence)
  local lead, run = line:match("^([ \t]*)(" .. fence.char .. "+)[ \t]*$")
  return run ~= nil and #run >= fence.length and #lead <= fence.col + 3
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
-- `body` behind the quote markers.
local function block_entry(body, off, closer, profile)
  local col = content_col(body)
  -- A line with text ahead of the opener is still mostly visible.
  if closer and body:find(closer == "%%" and "%%" or "<!--", col + 1, true) == col + 1 then
    return entry("comment", "comment", off + col)
  end

  local level = heading_level(body)
  if level then
    local out = entry("text", "heading", off + col)
    out.level = level
    return out
  end

  -- Rules come before items: `- - -` and `* * *` look like both.
  if is_rule(body) then
    return entry("text", "hr", off + col)
  end

  local indent, marker, content = list_item(body)
  if marker then
    local out = entry("text", "item", off + content)
    out.indent, out.marker = indent, marker
    out.task = task_state(body:sub(content + 1))
    return out
  end

  if body:find("^%[%^[^%[%] \t]+%]:", block_start(body)) then
    return entry("text", "footnote", off + col)
  end

  return entry("text", col == #body and "blank" or "para", off + col)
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

-- Tables need the line after the header, so they are found once every line has
-- its own kind. Only paragraph lines can be rows: any other block ends a table.
local function add_tables(src, out, offs)
  local function is_row(i, depth)
    local l = out[i]
    return l ~= nil and l.kind == "para" and l.quote == depth
  end

  -- Four or more columns of indent make indented code, not a table.
  local function indented(i)
    return content_col(src[i]:sub(offs[i] + 1)) > 3
  end

  local i = 1
  while i < #src do
    local depth = out[i].quote
    local align, cells
    if is_row(i, depth) and is_row(i + 1, depth) and not out[i].callout then
      if not (indented(i) or indented(i + 1)) then
        align = alignments(src[i + 1], offs[i + 1])
        cells = align and row_cells(src[i], offs[i])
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
          cells = row_cells(src[row], offs[row]),
        }
      end
      i = stop
    else
      i = i + 1
    end
  end
end

--- Classify every line of a note; `result[i]` describes `src[i]`.
---@param src string[]
---@param profile table
---@return table[]
function M.lines(src, profile)
  local out, offs = {}, {}
  local front_end = frontmatter_end(src)
  local fence, closer
  -- Quote depth of the open fence or comment, and of the previous line.
  local block_depth, previous = 0, 0
  -- True while indented lines can still belong to a list item.
  local in_list = false

  for i, line in ipairs(src) do
    if front_end and i <= front_end then
      out[i], offs[i] = entry("front", "front", 0), 0
    else
      local limit = (fence or closer) and block_depth or math.huge
      local depth, off = quote_prefix(line, limit)
      -- Leaving a quote ends every block inside it.
      if (fence or closer) and depth < block_depth then
        fence, closer = nil, nil
        depth, off = quote_prefix(line, math.huge)
      end
      local body = line:sub(off + 1)

      if fence then
        if closes_fence(body, fence) then
          out[i] = entry("fence", "fence", off + content_col(body))
          fence = nil
        else
          out[i] = entry("code", "code", off)
        end
      elseif closer then
        out[i] = entry("comment", "comment", off)
        local _, last = body:find(closer, 1, true)
        if last then
          closer = opens_comment(body:sub(last + 1), profile)
        end
      else
        block_depth = depth
        local opened, lang = opening_fence(body, in_list)
        if opened then
          in_list = opened.item or (in_list and opened.col > 0)
          fence = opened
          out[i] = entry("fence", "fence", off + content_col(body))
          out[i].lang = lang
        else
          closer = opens_comment(body, profile)
          out[i] = block_entry(body, off, closer, profile)
          if out[i].kind == "item" then
            in_list = true
          elseif out[i].kind ~= "blank" and content_col(body) == 0 then
            in_list = false
          end
          if depth > previous and out[i].kind == "para" then
            local found = callout(body, profile)
            if found then
              found.title_col = off + found.title_col
              out[i].callout = found
            end
          end
        end
      end
      out[i].quote, offs[i] = depth, off
      previous = depth
    end
  end

  add_tables(src, out, offs)
  return out
end

return M
