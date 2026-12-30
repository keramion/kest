-- Turns the blocks and inline spans of a note into extmarks. It is pure: it only
-- returns what to draw, so that the caller owns the buffer. Columns are 0-based
-- bytes and every end is exclusive.
local inline = require("rustim.notes.inline")
local parse = require("rustim.notes.parse")

local M = {}

local LINK, TAG, MARK = "RustimNotesLink", "RustimNotesTag", "RustimNotesMark"
local TASK, RULE, QUOTE = "RustimNotesTask", "RustimNotesRule", "RustimNotesQuote"

-- Without a Nerd Font an icon would show as a replacement box.
local EMBED_ICON, EMBED_TEXT = "\u{f0214} ", "embed: "
local QUOTE_BAR, QUOTE_TEXT = "│", "|"
local RULE_CHAR, RULE_TEXT = "─", "-"

-- An overlay covers only its own width, so each icon is padded to that of `[x]`.
local OPEN_ICON, DONE_ICON, OTHER_ICON = "\u{f0131}  ", "\u{f0132}  ", "\u{f0856}  "

local FOLD_ICONS = { ["-"] = "\u{f0142}", ["+"] = "\u{f0140}" }
local CALLOUT_TEXT = "!"

local CALLOUT_ICONS = {
  Note = "\u{f03eb}",
  Abstract = "\u{f0219}",
  Info = "\u{f02fc}",
  Todo = "\u{f0132}",
  Tip = "\u{f0335}",
  Success = "\u{f012c}",
  Question = "\u{f02d7}",
  Warning = "\u{f0026}",
  Failure = "\u{f0156}",
  Danger = "\u{f140b}",
  Bug = "\u{f00e4}",
  Example = "\u{f0279}",
  Quote = "\u{f0757}",
  Important = "\u{f0028}",
  Caution = "\u{f0029}",
}

-- `important` and `caution` stay apart because GitHub styles them on their own.
local CALLOUT_ALIASES = {
  summary = "Abstract",
  tldr = "Abstract",
  hint = "Tip",
  check = "Success",
  done = "Success",
  help = "Question",
  faq = "Question",
  attention = "Warning",
  fail = "Failure",
  missing = "Failure",
  error = "Danger",
  cite = "Quote",
}
for name in pairs(CALLOUT_ICONS) do
  CALLOUT_ALIASES[name:lower()] = name
end

-- Kinds that lose their delimiters, with the group of what stays visible. The
-- others that are only styled are already coloured by Markdown highlighting.
local CONCEALED = {
  code = {},
  strong = {},
  emph = {},
  strike = {},
  mark = { group = MARK },
  wiki = { group = LINK },
  embed = { group = LINK },
  link = { group = LINK },
  image = { group = LINK },
}

-- Kinds that stay as written.
local HIGHLIGHTED = { url = LINK, tag = TAG }

-- Primitives every mark is built from; kept flat to avoid closure allocations
-- on lines with thousands of spans.
local function conceal(out, row, s, e)
  if e > s then
    out[#out + 1] = { row, s, { end_col = e, conceal = "" } }
  end
end

local function paint(out, row, s, e, group)
  if e > s then
    out[#out + 1] = { row, s, { end_col = e, hl_group = group } }
  end
end

local function virtual(out, row, col, text, group, pos, e)
  out[#out + 1] = { row, col, { end_col = e, virt_text = { { text, group } }, virt_text_pos = pos } }
end

local function quote_marks(out, row, line, depth, opts)
  local at = 0
  -- The first `>` of a quoted line are its markers; later ones are content.
  for _ = 1, depth do
    at = line:find(">", at + 1, true)
    virtual(out, row, at - 1, opts.nerd and QUOTE_BAR or QUOTE_TEXT, QUOTE, "overlay", at)
  end
end

local function heading_marks(out, row, line, l, limit)
  local from = l.text_col + l.level
  local closing = parse.closing_hashes(line, from)
  if closing and closing >= limit then
    closing = nil
  end
  local stop = closing or limit
  local start = math.min((line:find("[^ \t]", from + 1) or #line + 1) - 1, stop)
  conceal(out, row, l.text_col, start)
  paint(out, row, start, stop, "RustimNotesH" .. l.level)
  if closing then
    conceal(out, row, closing, limit)
  end
end

local function task_marks(out, row, l, opts)
  local state = l.task
  local icon, written
  if state == " " then
    icon, written = OPEN_ICON, "[ ]"
  elseif state == "x" or state == "X" then
    icon, written = DONE_ICON, "[x]"
  else
    icon, written = OTHER_ICON, "[" .. (state:match("^[!-~]$") or "?") .. "]"
  end
  local e = l.text_col + #state + 2
  local label = opts.nerd and icon or written
  -- An overlay covers only its own width, so it would leave the end of a box
  -- with a wider or narrower state on screen.
  if vim.fn.strdisplaywidth(state) == 1 then
    virtual(out, row, l.text_col, label, TASK, "overlay", e)
  else
    conceal(out, row, l.text_col, e)
    virtual(out, row, l.text_col, label, TASK, "inline")
  end
  return e
end

local function callout_marks(out, row, line, l, limit, opts)
  local fold = l.callout.fold
  local e = line:find("]", l.text_col + 1, true) + (fold and 1 or 0)
  if e > limit then
    return 0
  end
  local name = CALLOUT_ALIASES[l.callout.type] or "Note"
  local label = (opts.nerd and CALLOUT_ICONS[name] or CALLOUT_TEXT) .. " " .. name
  if fold then
    label = label .. " " .. (opts.nerd and FOLD_ICONS[fold] or fold)
  end
  virtual(out, row, l.text_col, label, "RustimNotesCallout" .. name, "inline")
  conceal(out, row, l.text_col, e)
  return e
end

-- Draws what the block syntax of a text line replaces, and returns the column
-- before which inline constructs belong to that replacement.
local function block_marks(out, row, line, l, limit, opts)
  if l.kind == "heading" then
    heading_marks(out, row, line, l, limit)
  elseif l.kind == "hr" then
    virtual(out, row, l.text_col, (opts.nerd and RULE_CHAR or RULE_TEXT):rep(opts.width), RULE, "overlay")
    return #line
  elseif l.task then
    return task_marks(out, row, l, opts)
  elseif l.callout then
    return callout_marks(out, row, line, l, limit, opts)
  end
  return 0
end

local function span_marks(out, row, span, opts)
  local style = CONCEALED[span.kind]
  if span.kind == "comment" then
    conceal(out, row, span.s, span.e)
  elseif HIGHLIGHTED[span.kind] then
    paint(out, row, span.inner_s, span.inner_e, HIGHLIGHTED[span.kind])
  elseif style then
    if span.kind == "embed" then
      out[#out + 1] = {
        row,
        span.s,
        {
          virt_text = { { opts.nerd and EMBED_ICON or EMBED_TEXT, LINK } },
          virt_text_pos = "inline",
        },
      }
    end
    conceal(out, row, span.s, span.inner_s)
    if style.group then
      paint(out, row, span.inner_s, span.inner_e, style.group)
    end
    conceal(out, row, span.inner_e, span.e)
  end
end

local function shows_something(line, span, hidden)
  local at = line:find("[^ \t]", span.inner_s + 1)
  while at and at <= span.inner_e do
    if not hidden[at - 1] then
      return true
    end
    at = line:find("[^ \t]", at + 1)
  end
  return false
end

-- Draws `spans` of one line. A construct whose delimiters and comments would hide
-- all it shows, such as `![](a.png)` or `==%%x%%==`, would leave no trace, so it
-- stays as written together with everything inside it.
local function draw_spans(out, row, line, spans, opts)
  if #spans == 0 then
    return
  end
  -- Without comments or overlapping spans, nothing inside a span can be hidden by
  -- another, so sorting and building a byte-level visibility map is unnecessary.
  local simple = true
  local prev_e = 0
  for i = 1, #spans do
    local span = spans[i]
    if span.kind == "comment" or span.s < prev_e then
      simple = false
      break
    end
    prev_e = span.e
  end
  if simple then
    for i = 1, #spans do
      local span = spans[i]
      local style = CONCEALED[span.kind]
      if style then
        local at = line:find("[^ \t]", span.inner_s + 1)
        if at and at <= span.inner_e then
          span_marks(out, row, span, opts)
        elseif style.group == LINK then
          paint(out, row, span.s, span.e, LINK)
        end
      else
        span_marks(out, row, span, opts)
      end
    end
    return
  end

  -- Inner constructs are shorter, so they are decided before their wrappers.
  local by_length = vim.list_slice(spans)
  table.sort(by_length, function(a, b)
    return a.e - a.s < b.e - b.s
  end)
  local hidden, written, written_set = {}, {}, {}
  local function set(s, e, value)
    for col = s, e - 1 do
      hidden[col] = value
    end
  end
  for _, span in ipairs(by_length) do
    if span.kind == "comment" then
      set(span.s, span.e, true)
    elseif CONCEALED[span.kind] then
      if shows_something(line, span, hidden) then
        set(span.s, span.inner_s, true)
        set(span.inner_e, span.e, true)
      else
        set(span.s, span.e, nil)
        written[#written + 1] = span
        written_set[span] = true
      end
    end
  end

  local function inside_written(span)
    for _, outer in ipairs(written) do
      if span ~= outer and span.s >= outer.s and span.e <= outer.e then
        return true
      end
    end
    return false
  end
  for _, span in ipairs(spans) do
    if not inside_written(span) then
      if written_set[span] then
        local group = CONCEALED[span.kind].group
        if group == LINK then
          paint(out, row, span.s, span.e, group)
        end
      else
        span_marks(out, row, span, opts)
      end
    end
  end
end

-- The spans that can be drawn in a table row: each must lie within one cell,
-- because a pipe ends the cell even where it would otherwise continue a construct.
local function cell_spans(line, cells, spans)
  local out = {}
  for _, cell in ipairs(cells) do
    out[#out + 1] = {}
  end
  local i = 1
  for _, span in ipairs(spans) do
    while cells[i] and span.s >= cells[i].e do
      i = i + 1
    end
    if cells[i] and span.s >= cells[i].s and span.e <= cells[i].e then
      table.insert(out[i], span)
    end
  end
  return out
end

-- The columns a reader sees of bytes `s` to `e` once `drawn` is applied.
local function shown_width(line, s, e, drawn)
  local hidden, width = {}, 0
  for _, item in ipairs(drawn) do
    local col, mark = item[2], item[3]
    if mark.conceal then
      for at = col, mark.end_col - 1 do
        hidden[at] = true
      end
    end
    for _, chunk in ipairs(mark.virt_text or {}) do
      width = width + vim.fn.strdisplaywidth(chunk[1])
    end
  end
  local kept = {}
  for at = s, e - 1 do
    if not hidden[at] then
      kept[#kept + 1] = line:sub(at + 1, at + 1)
    end
  end
  return width + vim.fn.strdisplaywidth(table.concat(kept))
end

-- What is to be drawn in each cell of a table row. The blanks around the content
-- are left out of it, as padding typed for the source would defeat the alignment.
local function row_layout(row, line, l, scanned, opts)
  local limit = l.hidden_from or #line
  local cells = {}
  for _, cell in ipairs(l.table.cells) do
    if cell.s < limit then
      cells[#cells + 1] = { s = cell.s, e = math.min(cell.e, limit) }
    end
  end
  local spans = cell_spans(line, cells, scanned)
  for i, cell in ipairs(cells) do
    local content = line:sub(cell.s + 1, cell.e)
    local lead = #content:match("^[ \t]*")
    cell.from = cell.s + lead
    cell.to = cell.from + #vim.trim(content:sub(lead + 1))
    cell.drawn = {}
    draw_spans(cell.drawn, row, line, spans[i], opts)
    cell.width = shown_width(line, cell.from, cell.to, cell.drawn)
  end
  return cells
end

-- A column is as wide as its widest cell anywhere in the table, so that drawing
-- only a part of it pads that part the same way.
local function column_widths(tbl, layout)
  local widths = {}
  for column = 1, #tbl.align do
    widths[column] = 0
  end
  for row = tbl.first, tbl.last - 1 do
    local cells, is_delim = layout(row)
    if not is_delim then
      for column = 1, math.min(#cells, #widths) do
        widths[column] = math.max(widths[column], cells[column].width)
      end
    end
  end
  widths._len = tbl.last - tbl.first
  return widths
end

local function table_marks(out, row, line, l, cells, widths, opts)
  local limit = l.hidden_from or #line
  local bar = opts.nerd and QUOTE_BAR or QUOTE_TEXT
  local function draw_bar(col)
    if col < limit and line:sub(col + 1, col + 1) == "|" then
      virtual(out, row, col, bar, RULE, "overlay", col + 1)
    end
  end
  local function pad(col, count)
    virtual(out, row, col, (" "):rep(count), nil, "inline")
  end

  draw_bar(l.text_col)
  for column, cell in ipairs(cells) do
    local width = widths[column]
    if not width then
      -- A cell beyond the header has no column to line up with.
      vim.list_extend(out, cell.drawn)
    elseif l.table.row == "delim" then
      conceal(out, row, cell.s, cell.e)
      virtual(out, row, cell.s, (opts.nerd and RULE_CHAR or RULE_TEXT):rep(width + 2), RULE, "inline")
    else
      local spare = width - cell.width
      local align = l.table.align[column]
      local left = align == "right" and spare or align == "center" and math.floor(spare / 2) or 0
      -- One column of margin on each side keeps the text off the bars.
      pad(cell.s, left + 1)
      if cell.from == cell.to then
        conceal(out, row, cell.s, cell.e)
      else
        conceal(out, row, cell.s, cell.from)
        vim.list_extend(out, cell.drawn)
        conceal(out, row, cell.to, cell.e)
      end
      pad(cell.e, spare - left + 1)
    end
    draw_bar(l.table.cells[column].e)
  end
end

--- Extmarks for the rows `first` up to but excluding `last`, as
--- `{row, col, opts}`. `L` is what `parse.lines` returned for `lines`.
--- When `cache` is given, `inline.scan` results, table column widths, and
--- unchanged non-table line marks are reused across calls; callers own
--- shifting/invalidating `cache.lines` and clearing `cache.widths` on edits.
---@param lines string[]
---@param L table[]
---@param first integer
---@param last integer
---@param profile table
---@param opts {nerd: boolean, width: integer}
---@param cache? table
---@return table[]
function M.compute(lines, L, first, last, profile, opts, cache)
  local out = {}
  local cached_lines, widths
  if cache then
    if cache.profile ~= profile then
      cache.profile, cache.nerd, cache.lines, cache.widths = profile, opts.nerd, {}, {}
    else
      if not cache.lines then
        cache.lines = {}
      end
      -- Embed labels differ in width between nerd and ASCII modes.
      if not cache.widths or cache.nerd ~= opts.nerd then
        cache.widths, cache.nerd = {}, opts.nerd
      end
    end
    cached_lines, widths = cache.lines, cache.widths
  else
    widths = {}
  end

  local function line_entry(row, line)
    if not cached_lines then
      return nil
    end
    local entry = cached_lines[row + 1]
    if entry and entry.line == line then
      return entry
    end
    entry = { line = line }
    cached_lines[row + 1] = entry
    return entry
  end

  local function scan_line(row, line, entry)
    if not cached_lines then
      return inline.scan(line, profile)
    end
    entry = entry or line_entry(row, line)
    if entry.spans then
      return entry.spans
    end
    local spans = inline.scan(line, profile)
    entry.spans = spans
    return spans
  end

  -- Measuring a table visits all of its rows, so each is laid out only once.
  local layouts = {}
  local function layout(row)
    local l = L[row + 1]
    if not layouts[row] then
      local line = lines[row + 1]
      layouts[row] = row_layout(row, line, l, scan_line(row, line), opts)
    end
    return layouts[row], l.table.row == "delim"
  end

  local out_n = 0
  local function append_marks(src)
    for i = 1, #src do
      out_n = out_n + 1
      out[out_n] = src[i]
    end
  end

  for row = first, math.min(last, #lines) - 1 do
    local line, l = lines[row + 1], L[row + 1]
    if l.ctx == "text" and l.kind ~= "table" and l.kind ~= "hr" then
      local entry = line_entry(row, line)
      -- Checking `entry.l == l` catches classification changes caused by edits on
      -- other lines (fences, comments, callouts, tables) in one pointer compare.
      if entry and entry.marks and entry.l == l and entry.row == row and entry.nerd == opts.nerd then
        append_marks(entry.marks)
      else
        local row_out = {}
        quote_marks(row_out, row, line, l.quote, opts)
        local limit = l.hidden_from or #line
        local content_start = block_marks(row_out, row, line, l, limit, opts)
        local spans = scan_line(row, line, entry)
        if content_start > 0 or limit < #line then
          local visible = {}
          local n = 0
          for i = 1, #spans do
            local span = spans[i]
            if span.s >= content_start and span.s < limit then
              n = n + 1
              visible[n] = span
            end
          end
          spans = visible
        end
        draw_spans(row_out, row, line, spans, opts)
        conceal(row_out, row, limit, #line)
        if entry then
          entry.marks, entry.l, entry.row, entry.nerd = row_out, l, row, opts.nerd
        end
        append_marks(row_out)
      end
    else
      local row_out = out
      if out_n ~= #out then
        out_n = #out
      end
      -- A quote bar stands for the marker, so it also runs through quoted code.
      quote_marks(row_out, row, line, l.quote, opts)
      -- Code, frontmatter and comment blocks must show exactly what is written.
      if l.ctx == "text" then
        local limit = l.hidden_from or #line
        if l.kind == "table" then
          widths[l.table.first] = widths[l.table.first] or column_widths(l.table, layout)
          table_marks(row_out, row, line, l, layout(row), widths[l.table.first], opts)
        else
          -- `hr` replaces the whole line with a rule, so no inline spans are drawn.
          block_marks(row_out, row, line, l, limit, opts)
        end
        conceal(row_out, row, limit, #line)
      end
      out_n = #out
    end
  end
  return out
end

return M
