-- The only block-level Markdown syntax of the notes plugin. Columns are 0-based
-- bytes.
local flavor = require("rustim.notes.flavor")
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

-- The column of the `%%` that leaves a comment open on `line`, or nil.
-- inline.scan owns what counts as a delimiter (code spans, escapes, addresses):
-- an appended closer yields a comment reaching the end only if some `%%` was
-- still waiting for one.
local function open_percent(line, profile)
  if not (profile.comments and line:find("%%", 1, true)) then
    return nil
  end
  local probe = line .. " %%"
  if #probe > inline.MAX_LINE then
    -- Such a line has no inline constructs, so the exact column cannot matter.
    return select(2, line:gsub("%%%%", "")) % 2 == 1 and #line or nil
  end
  for _, span in ipairs(inline.scan(probe, profile)) do
    if span.kind == "comment" and span.e == #probe then
      return span.s
    end
  end
end

-- The column behind the HTML comments that start `line`, 0 without one, or nil
-- if the last of them is still open. An HTML comment must start its line, since
-- `<!--` in prose is usually a mention of it.
local function html_comments_end(line)
  local done = 0
  while true do
    local from = content_col(line:sub(done + 1)) + done + 1
    if line:sub(from, from + 3) ~= "<!--" then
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

-- The delimiter that ends a comment block left open by `line`, or nil.
-- `%%` also opens after text: its closer looks like its opener, so missing one
-- opener would invert every later block.
local function opens_comment(line, profile)
  local rest = html_comments_end(line)
  if not rest then
    return "-->"
  end
  if open_percent(line:sub(rest + 1), profile) then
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

-- The byte range of a text line that no comment hides. A comment block that
-- starts or ends inside a line leaves part of that line with ctx "text".
local function uncommented(line, l, profile)
  -- Every `>` of the quote prefix comes before `text_col`.
  local _, off = quote_prefix(line, l.quote)
  local first = off + (html_comments_end(line:sub(off + 1)) or 0)
  local last = open_percent(line:sub(first + 1), profile)
  return first, last and first + last or #line
end

local LINK_KINDS = { wiki = true, embed = true, link = true, image = true }

-- What a reader sees of a heading: its content between `from` and `to` without
-- delimiters, link targets, comments, block ids and escaping backslashes.
local function visible_text(line, spans, from, to)
  -- A closing run of `#` is part of the heading syntax.
  local closing = line:find("[ \t]+#+[ \t]*$", from + 1)
  if closing then
    to = math.min(to, closing - 1)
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
  for at in line:gmatch("()%p") do
    local col = at - 1
    if not literal[col] and inline.is_escaped(line, col) then
      hidden[col - 1] = true
    end
  end

  local out = {}
  for col = from, to - 1 do
    if not hidden[col] then
      out[#out + 1] = line:sub(col + 1, col + 1)
    end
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

--- Everything a note declares: what the index keeps of it.
---@param src string[]
---@param profile table
---@return table
function M.document(src, profile)
  local doc = { props = {}, headings = {}, links = {}, tags = {}, blocks = {}, tasks = {} }
  local slugs = {}

  for i, l in ipairs(M.lines(src, profile)) do
    if l.ctx == "text" then
      local line, row = src[i], i - 1
      local first, last = uncommented(line, l, profile)
      local spans = vim.tbl_filter(function(span)
        return span.s >= first and span.s < last
      end, inline.scan(line, profile))

      for _, span in ipairs(spans) do
        if LINK_KINDS[span.kind] then
          span.line = row
          doc.links[#doc.links + 1] = span
        elseif span.kind == "tag" then
          doc.tags[#doc.tags + 1] = { name = span.name, line = row, col = span.s, end_col = span.e }
        elseif span.kind == "blockid" then
          doc.blocks[#doc.blocks + 1] = { id = span.name, line = row }
        end
      end

      if l.kind == "heading" and l.text_col >= first and l.text_col < last then
        local title = visible_text(line, spans, l.text_col + l.level, last)
        doc.headings[#doc.headings + 1] = {
          level = l.level,
          text = title,
          line = row,
          slug = unique_slug(slugs, flavor.slug(title)),
        }
      end
      if l.task and l.text_col < last then
        doc.tasks[#doc.tasks + 1] = { line = row, col = l.text_col, state = l.task }
      end
    end
  end

  return doc
end

return M
