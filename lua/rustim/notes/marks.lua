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
  local _, _, _, virtual = drawer(out, row)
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
  virtual(l.text_col, opts.nerd and icon or written, TASK, "overlay", e)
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
    -- Hiding a link without any text, such as `![](a.png)`, would leave no trace of it.
    if span.inner_s == span.inner_e and style.group == LINK then
      paint(span.s, span.e, LINK)
      return
    end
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
  for row = first, math.min(last, #lines) - 1 do
    local line, l = lines[row + 1], L[row + 1]
    -- A quote bar stands for the marker, so it also runs through quoted code.
    quote_marks(out, row, line, l.quote, opts)
    -- Code, frontmatter and comment blocks must show exactly what is written.
    if l.ctx == "text" then
      local limit = l.hidden_from or #line
      local first = block_marks(out, row, line, l, limit, opts)
      for _, span in ipairs(inline.scan(line, profile)) do
        if span.s >= first and span.s < limit then
          span_marks(out, row, span, opts)
        end
      end
      local _, conceal = drawer(out, row)
      conceal(limit, #line)
    end
  end
  return out
end

return M
