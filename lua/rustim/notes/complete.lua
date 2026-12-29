-- Completion context detection and item generation for rustim notes.
-- All stored and returned lines and byte columns are 0-based; ends are exclusive.
local flavor = require("rustim.notes.flavor")
local inline = require("rustim.notes.inline")
local resolve = require("rustim.notes.resolve")
local text = require("rustim.notes.text")

local CompletionItemKind = vim.lsp.protocol.CompletionItemKind

local M = {}

local function in_comment(spans, col)
  for _, span in ipairs(spans) do
    if span.kind == "comment" and col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

local function active_opener(line, spans, col)
  return not inline.is_escaped(line, col)
    and not inline.in_code(spans, col)
    and not in_comment(spans, col)
end

local function last_unclosed_after_spans(before, spans, opener, closer)
  local from = 1
  local last_open
  while true do
    local at = before:find(opener, from, true)
    if not at then
      break
    end
    local col = at - 1
    if not inline.is_escaped(before, col) and not inline.in_code(spans, col) and not in_comment(spans, col) then
      last_open = at
    end
    from = at + #opener
  end
  if not last_open then
    return false
  end
  -- Searching from two bytes in matches inline.lua so `<!-->` closes itself.
  return before:find(closer, last_open + 2, true) == nil
end

-- inline.scan owns comment syntax (code spans, escapes, link addresses), so
-- probe with a space-separated closer to detect an opener still open at cursor.
-- The space prevents a trailing `%` or `<!-` from fusing with the probe closer.
local function has_unclosed_opener(before, spans, profile, opener, closer)
  if not before:find(opener, 1, true) then
    return false
  end
  local probe = before .. " " .. closer
  if #probe > inline.MAX_LINE then
    return last_unclosed_after_spans(before, spans, opener, closer)
  end
  for _, span in ipairs(inline.scan(probe, profile)) do
    if span.kind == "comment" and span.e == #probe then
      return true
    end
  end
  return false
end

local function in_unclosed_comment(before, spans, profile)
  if has_unclosed_opener(before, spans, profile, "<!--", "-->") then
    return true
  end
  return profile.comments and has_unclosed_opener(before, spans, profile, "%%", "%%") or false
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
  if not starts_word or inline.in_code(spans, hash_col) or in_comment(spans, hash_col) then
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
  if inline.in_code(spans, col) or in_comment(spans, col) then
    return nil
  end
  local before = line:sub(1, col)
  if in_unclosed_comment(before, spans, profile) then
    return nil
  end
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

local function starts_with(str, prefix)
  return prefix == "" or str:sub(1, #prefix) == prefix
end

local function sorted_doc_rels(ix)
  local rels = {}
  for rel in pairs(ix.docs) do
    rels[#rels + 1] = rel
  end
  table.sort(rels)
  return rels
end

local function note_stem(rel)
  local name = vim.fs.basename(rel)
  return name:sub(-3) == ".md" and name:sub(1, -4) or name
end

local function is_ambiguous(ix, stem)
  local list = ix.by_name[text.fold(stem)]
  return list ~= nil and #list > 1
end

local function sort_by_label(items)
  table.sort(items, function(a, b)
    local af, bf = text.fold(a.label), text.fold(b.label)
    if af ~= bf then
      return af < bf
    end
    return a.label < b.label
  end)
  return items
end

local function make_item(label, new_text, row, start_col, col, opts)
  local item = {
    label = label,
    kind = opts.kind,
    textEdit = {
      range = {
        start = { line = row, character = start_col },
        ["end"] = { line = row, character = col },
      },
      newText = new_text,
    },
  }
  if opts.detail then
    item.detail = opts.detail
  end
  if opts.filter_text then
    item.filterText = opts.filter_text
  end
  if opts.sort_text then
    item.sortText = opts.sort_text
  end
  return item
end

local function note_items(ix, ctx, row, col, suffix)
  local prefix = text.fold(ctx.prefix)
  local items = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    local stem = note_stem(rel)
    if starts_with(text.fold(stem), prefix) or starts_with(text.fold(rel), prefix) then
      local ambiguous = is_ambiguous(ix, stem)
      local target = ambiguous and rel or stem
      local detail = (not ambiguous and rel ~= stem .. ".md") and rel or nil
      items[#items + 1] = make_item(target, target .. suffix, row, ctx.start_col, col, {
        kind = CompletionItemKind.File,
        detail = detail,
      })
    end
  end
  return sort_by_label(items)
end

local function heading_items(ix, from_rel, ctx, row, col, suffix)
  local hit = resolve.link(ix, from_rel, { kind = "wiki", target = ctx.note or "" })
  local doc = hit and ix.docs[hit.rel]
  if not doc then
    return {}
  end
  local prefix = text.fold(ctx.prefix)
  local items = {}
  for i, heading in ipairs(doc.headings) do
    local anchor = resolve.heading_anchor(heading.text)
    if anchor ~= "" and (starts_with(text.fold(heading.text), prefix) or starts_with(text.fold(anchor), prefix)) then
      items[#items + 1] = make_item(heading.text, anchor .. suffix, row, ctx.start_col, col, {
        kind = CompletionItemKind.Reference,
        detail = string.rep("#", heading.level),
        sort_text = string.format("%05d", i),
      })
    end
  end
  return items
end

local function tag_items(ix, ctx, row, col)
  local prefix = text.fold(ctx.prefix)
  local seen = {}
  local items = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    for _, tag in ipairs(ix.docs[rel].tags) do
      local key = text.fold(tag.name)
      if not seen[key] and starts_with(key, prefix) then
        seen[key] = true
        items[#items + 1] = make_item(tag.name, tag.name, row, ctx.start_col, col, {
          kind = CompletionItemKind.Keyword,
        })
      end
    end
  end
  return sort_by_label(items)
end

local function split_parts(path)
  local parts = {}
  if type(path) ~= "string" or path == "" or path == "." then
    return parts
  end
  for seg in path:gmatch("[^/]+") do
    parts[#parts + 1] = seg
  end
  return parts
end

local function relative_path(from_rel, to_rel)
  local from_dir = (type(from_rel) == "string" and from_rel ~= "") and vim.fs.dirname(from_rel) or ""
  local from_parts = split_parts(from_dir)
  local to_parts = split_parts(to_rel)
  local common = 0
  while common < #from_parts and common < #to_parts - 1 and from_parts[common + 1] == to_parts[common + 1] do
    common = common + 1
  end
  local out = {}
  for _ = common + 1, #from_parts do
    out[#out + 1] = ".."
  end
  for i = common + 1, #to_parts do
    out[#out + 1] = to_parts[i]
  end
  return table.concat(out, "/")
end

-- RFC 3986 unreserved characters and `/` stay literal so paths remain valid URL references
-- without splitting on `#`, spaces, or parentheses in inline.lua.
local function percent_encode_path(path)
  return (path:gsub("[^%w%-%._~/]", function(ch)
    return string.format("%%%02X", ch:byte(1))
  end))
end

local function path_items(ix, from_rel, ctx, row, col)
  local prefix = text.fold(ctx.prefix)
  local items = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    local rel_path = relative_path(from_rel, rel)
    local encoded = percent_encode_path(rel_path)
    if starts_with(text.fold(rel_path), prefix) or starts_with(text.fold(encoded), prefix) then
      items[#items + 1] = make_item(rel_path, encoded, row, ctx.start_col, col, {
        kind = CompletionItemKind.File,
        filter_text = encoded,
      })
    end
  end
  return sort_by_label(items)
end

--- Return LSP CompletionItems for `line` at 0-based `row` and byte `col`.
---@param ix table
---@param from_rel string|nil
---@param line string
---@param row integer
---@param col integer
---@return lsp.CompletionItem[]
function M.items(ix, from_rel, line, row, col)
  if not ix or type(line) ~= "string" then
    return {}
  end
  local profile = flavor.get(ix.flavor)
  local ctx = M.context(line, col, profile)
  if not ctx then
    return {}
  end
  if col > #line then
    col = #line
  end
  if ctx.kind == "note" or ctx.kind == "heading" then
    local next_ch = line:sub(col + 1, col + 1)
    local suffix = (line:sub(col + 1, col + 2) == "]]" or next_ch == "#" or next_ch == "|") and "" or "]]"
    if ctx.kind == "note" then
      return note_items(ix, ctx, row, col, suffix)
    end
    return heading_items(ix, from_rel, ctx, row, col, suffix)
  end
  if ctx.kind == "tag" then
    return tag_items(ix, ctx, row, col)
  end
  if ctx.kind == "path" then
    return path_items(ix, from_rel, ctx, row, col)
  end
  return {}
end

return M
