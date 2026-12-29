-- Turns the inline spans of a note into extmarks. It is pure: it only returns
-- what to draw, so that the caller owns the buffer. Columns are 0-based bytes
-- and every end is exclusive.
local inline = require("rustim.notes.inline")

local M = {}

local LINK, TAG, MARK = "RustimNotesLink", "RustimNotesTag", "RustimNotesMark"

-- Without a Nerd Font an icon would show as a replacement box.
local EMBED_ICON, EMBED_TEXT = "\u{f0214} ", "embed: "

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

local function span_marks(out, row, span, opts)
  local function add(col, mark)
    out[#out + 1] = { row, col, mark }
  end
  local function conceal(s, e)
    if e > s then
      add(s, { end_col = e, conceal = "" })
    end
  end
  local function paint(s, e, group)
    add(s, { end_col = e, hl_group = group })
  end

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
    -- Code, frontmatter and comment blocks must show exactly what is written.
    if L[row + 1].ctx == "text" then
      for _, span in ipairs(inline.scan(lines[row + 1], profile)) do
        span_marks(out, row, span, opts)
      end
    end
  end
  return out
end

return M
