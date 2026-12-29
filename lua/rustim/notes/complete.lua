-- Completion context detection for rustim notes. Columns are 0-based bytes.
local inline = require("rustim.notes.inline")

local M = {}

local function active_opener(line, spans, col)
  return not inline.is_escaped(line, col) and not inline.in_code(spans, col)
end

local function wiki_context(line, before, col, spans)
  local at, inner = before:match("^.*()%[%[([^%[%]|]*)$")
  if not at or not active_opener(line, spans, at - 1) then
    return nil
  end
  local hash = inner:find("#", 1, true)
  if hash then
    local prefix = inner:sub(hash + 1)
    return {
      kind = "heading",
      note = vim.trim(inner:sub(1, hash - 1)),
      prefix = prefix,
      start_col = col - #prefix,
    }
  end
  return {
    kind = "note",
    prefix = inner,
    start_col = col - #inner,
  }
end

local function path_context(line, before, col, spans)
  local at, prefix = before:match("^.*()%]%(([^)%s]*)$")
  if not at or not active_opener(line, spans, at - 1) then
    return nil
  end
  return {
    kind = "path",
    prefix = prefix,
    start_col = col - #prefix,
  }
end

-- ATX headings allow up to three leading spaces and end the marker with
-- whitespace, another `#`, or end of line (see parse.lua).
local function is_heading_marker(line, before, hash_col)
  if not before:sub(1, hash_col):find("^ ? ? ?$") then
    return false
  end
  local after = line:sub(hash_col + 2, hash_col + 2)
  return after == "" or after == " " or after == "\t" or after == "#"
end

local function tag_context(line, before, col, spans)
  local at, prefix = before:match("()#([%w_/\128-\255%-]*)$")
  if not at then
    return nil
  end
  local hash_col = at - 1
  local starts_word = hash_col == 0 or before:sub(hash_col, hash_col):find("^[ \t(]")
  if not starts_word or inline.in_code(spans, hash_col) then
    return nil
  end
  if is_heading_marker(line, before, hash_col) then
    return nil
  end
  return {
    kind = "tag",
    prefix = prefix,
    start_col = col - #prefix,
  }
end

--- Return the completion context ending at 0-based byte `col` in `line`, or nil.
---@param line string
---@param col integer
---@param profile table
---@return {kind:"note"|"heading"|"tag"|"path", prefix:string, start_col:integer, note?:string}|nil
function M.context(line, col, profile)
  if col <= 0 or #line > inline.MAX_LINE then
    return nil
  end
  if col > #line then
    col = #line
  end
  local spans = inline.scan(line, profile)
  if inline.in_code(spans, col) then
    return nil
  end
  local before = line:sub(1, col)
  if profile.wikilinks then
    local ctx = wiki_context(line, before, col, spans)
    if ctx then
      return ctx
    end
  end
  -- Check `](` before tags so `[text](#anchor` stays a link path.
  local path = path_context(line, before, col, spans)
  if path then
    return path
  end
  if profile.tags then
    return tag_context(line, before, col, spans)
  end
  return nil
end

return M
