-- The only inline Markdown syntax of the notes plugin. Columns are 0-based
-- bytes and every end is exclusive.
local M = {}

-- A note can hold a minified blob on one line; parsing it would stall the editor.
M.MAX_LINE = 4096

local BACKSLASH = 92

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
  local content = line:sub(inner_s + 1, inner_e)
  if content:find("^ .* $") and content:find("[^ ]") then
    return inner_s + 1, inner_e - 1
  end
  return inner_s, inner_e
end

local function code_spans(line)
  local spans = {}
  local from = 1
  while true do
    local first, last = line:find("`+", from)
    if not first then
      return spans
    end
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

--- Spans of `line`, sorted by `s`. Code spans are part of every flavor, so
--- `profile` does not affect them.
function M.scan(line, profile)
  if #line > M.MAX_LINE then
    return {}
  end
  return code_spans(line)
end

return M
