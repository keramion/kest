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

-- The shapes every mark is built from, bound to one row.
local function drawer(out, row)
  local function add(col, mark)
    out[#out + 1] = { row, col, mark }
  end
  local function conceal(s, e)
    if e > s then
      add(s, { end_col = e, conceal = "" })
    end
  end
  local function paint(s, e, group)
    if e > s then
      add(s, { end_col = e, hl_group = group })
    end
  end
  local function virtual(col, text, group, pos, e)
    add(col, { end_col = e, virt_text = { { text, group } }, virt_text_pos = pos })
  end
  return add, conceal, paint, virtual
end

local function quote_marks(out, row, line, depth, opts)
  local _, _, _, virtual = drawer(out, row)
  local at = 0
  -- The first `>` of a quoted line are its markers; later ones are content.
  for _ = 1, depth do
    at = line:find(">", at + 1, true)
    virtual(at - 1, opts.nerd and QUOTE_BAR or QUOTE_TEXT, QUOTE, "overlay", at)
  end
end

local function heading_marks(out, row, line, l, limit)
  local _, conceal, paint = drawer(out, row)
  local from = l.text_col + l.level
  local closing = parse.closing_hashes(line, from)
  if closing and closing >= limit then
    closing = nil
  end
  local stop = closing or limit
  local start = math.min((line:find("[^ \t]", from + 1) or #line + 1) - 1, stop)
  conceal(l.text_col, start)
  paint(start, stop, "RustimNotesH" .. l.level)
  if closing then
    conceal(closing, limit)
  end
end

local function task_marks(out, row, l, opts)
  local _, conceal, _, virtual = drawer(out, row)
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
    virtual(l.text_col, label, TASK, "overlay", e)
  else
    conceal(l.text_col, e)
    virtual(l.text_col, label, TASK, "inline")
  end
  return e
end

local function callout_marks(out, row, line, l, limit, opts)
  local _, conceal, _, virtual = drawer(out, row)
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
  virtual(l.text_col, label, "RustimNotesCallout" .. name, "inline")
  conceal(l.text_col, e)
  return e
end

-- Draws what the block syntax of a text line replaces, and returns the column
-- before which inline constructs belong to that replacement.
local function block_marks(out, row, line, l, limit, opts)
  if l.kind == "heading" then
    heading_marks(out, row, line, l, limit)
  elseif l.kind == "hr" then
    local _, _, _, virtual = drawer(out, row)
    virtual(l.text_col, (opts.nerd and RULE_CHAR or RULE_TEXT):rep(opts.width), RULE, "overlay")
    return #line
  elseif l.task then
    return task_marks(out, row, l, opts)
  elseif l.callout then
    return callout_marks(out, row, line, l, limit, opts)
  end
  return 0
end

local function span_marks(out, row, span, opts)
  local add, conceal, paint = drawer(out, row)

  local style = CONCEALED[span.kind]
  if span.kind == "comment" then
    conceal(span.s, span.e)
  elseif HIGHLIGHTED[span.kind] then
    paint(span.inner_s, span.inner_e, HIGHLIGHTED[span.kind])
  elseif style then
    if span.kind == "embed" then
      add(span.s, {
        virt_text = { { opts.nerd and EMBED_ICON or EMBED_TEXT, LINK } },
        virt_text_pos = "inline",
      })
    end
    conceal(span.s, span.inner_s)
    if style.group then
      paint(span.inner_s, span.inner_e, style.group)
    end
    conceal(span.inner_e, span.e)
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
  -- Inner constructs are shorter, so they are decided before their wrappers.
  local by_length = vim.list_slice(spans)
  table.sort(by_length, function(a, b)
    return a.e - a.s < b.e - b.s
  end)
  local hidden, written = {}, {}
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
  local _, _, paint = drawer(out, row)
  for _, span in ipairs(spans) do
    if not inside_written(span) then
      if vim.tbl_contains(written, span) then
        local group = CONCEALED[span.kind].group
        if group == LINK then
          paint(span.s, span.e, group)
        end
      else
        span_marks(out, row, span, opts)
      end
    end
  end
end

-- The spans that can be drawn in a table row: each must lie within one cell,
-- because a pipe ends the cell even where it would otherwise continue a construct.
local function cell_spans(line, cells, profile)
  local out = {}
  for _, cell in ipairs(cells) do
    out[#out + 1] = {}
  end
  local i = 1
  for _, span in ipairs(inline.scan(line, profile)) do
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
local function row_layout(row, line, l, profile, opts)
  local limit = l.hidden_from or #line
  local cells = {}
  for _, cell in ipairs(l.table.cells) do
    if cell.s < limit then
      cells[#cells + 1] = { s = cell.s, e = math.min(cell.e, limit) }
    end
  end
  local spans = cell_spans(line, cells, profile)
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
  return widths
end

local function table_marks(out, row, line, l, cells, widths, opts)
  local _, conceal, _, virtual = drawer(out, row)
  local limit = l.hidden_from or #line
  local bar = opts.nerd and QUOTE_BAR or QUOTE_TEXT
  local function draw_bar(col)
    if col < limit and line:sub(col + 1, col + 1) == "|" then
      virtual(col, bar, RULE, "overlay", col + 1)
    end
  end
  local function pad(col, count)
    virtual(col, (" "):rep(count), nil, "inline")
  end

  draw_bar(l.text_col)
  for column, cell in ipairs(cells) do
    local width = widths[column]
    if not width then
      -- A cell beyond the header has no column to line up with.
      vim.list_extend(out, cell.drawn)
    elseif l.table.row == "delim" then
      conceal(cell.s, cell.e)
      virtual(cell.s, (opts.nerd and RULE_CHAR or RULE_TEXT):rep(width + 2), RULE, "inline")
    else
      local spare = width - cell.width
      local align = l.table.align[column]
      local left = align == "right" and spare or align == "center" and math.floor(spare / 2) or 0
      -- One column of margin on each side keeps the text off the bars.
      pad(cell.s, left + 1)
      if cell.from == cell.to then
        conceal(cell.s, cell.e)
      else
        conceal(cell.s, cell.from)
        vim.list_extend(out, cell.drawn)
        conceal(cell.to, cell.e)
      end
      pad(cell.e, spare - left + 1)
    end
    draw_bar(l.table.cells[column].e)
  end
end

--- Extmarks for the rows `first` up to but excluding `last`, as
--- `{row, col, opts}`. `L` is what `parse.lines` returned for `lines`.
---@param lines string[]
---@param L table[]
---@param first integer
---@param last integer
---@param profile table
---@param opts {nerd: boolean, width: integer}
---@return table[]
function M.compute(lines, L, first, last, profile, opts)
  local out = {}
  -- Measuring a table visits all of its rows, so each is laid out only once.
  local layouts, widths = {}, {}
  local function layout(row)
    local l = L[row + 1]
    layouts[row] = layouts[row] or row_layout(row, lines[row + 1], l, profile, opts)
    return layouts[row], l.table.row == "delim"
  end
  for row = first, math.min(last, #lines) - 1 do
    local line, l = lines[row + 1], L[row + 1]
    -- A quote bar stands for the marker, so it also runs through quoted code.
    quote_marks(out, row, line, l.quote, opts)
    -- Code, frontmatter and comment blocks must show exactly what is written.
    if l.ctx == "text" then
      local limit = l.hidden_from or #line
      if l.kind == "table" then
        widths[l.table.first] = widths[l.table.first] or column_widths(l.table, layout)
        table_marks(out, row, line, l, layout(row), widths[l.table.first], opts)
      else
        local first = block_marks(out, row, line, l, limit, opts)
        local spans = vim.tbl_filter(function(span)
          return span.s >= first and span.s < limit
        end, inline.scan(line, profile))
        draw_spans(out, row, line, spans, opts)
      end
      local _, conceal = drawer(out, row)
      conceal(limit, #line)
    end
  end
  return out
end

return M
