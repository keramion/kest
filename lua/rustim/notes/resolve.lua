-- Pure link resolution over the in-memory vault index.
local inline = require("rustim.notes.inline")
local text = require("rustim.notes.text")

local M = {}

local function is_md(s)
  return s:sub(-3) == ".md"
end

local function has_extension(s)
  local base = vim.fs.basename(s)
  return base:match("^.+%..+$") ~= nil
end

--- Normalize a heading for Obsidian wikilink anchors. Obsidian replaces these
--- characters with spaces in links; collapsing horizontal whitespace lets
--- single-space and multi-space forms match each other.
---@param s string
---@return string
function M.heading_anchor(s)
  return vim.trim((s:gsub("[%[%]|#^]", " "):gsub("[ \t]+", " ")))
end

local function dir_of(rel)
  if type(rel) ~= "string" or rel == "" then
    return nil
  end
  return vim.fs.dirname(rel)
end

-- Single-pass percent-decoding rejects decoded NUL bytes and leaves malformed `%` literal.
local function percent_decode(s)
  local decoded = s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
  if decoded:find("%z") then
    return nil
  end
  return decoded
end

local function add_unique(out, seen, rel)
  if not seen[rel] then
    seen[rel] = true
    out[#out + 1] = rel
  end
end

local function collect_list(out, seen, list)
  if not list then
    return
  end
  for _, rel in ipairs(list) do
    add_unique(out, seen, rel)
  end
end

-- The files a path target can name. Notes are keyed in `by_name` without `.md`,
-- so a target that spells it out is looked up both ways.
local function named(ix, target_folded)
  local base = vim.fs.basename(target_folded)
  local out, seen = {}, {}
  collect_list(out, seen, ix.by_name[base])
  if is_md(target_folded) then
    collect_list(out, seen, ix.by_name[base:sub(1, -4)])
  end
  return out
end

local function path_matches(ix, target_folded, matches)
  local with_md = not is_md(target_folded) and (target_folded .. ".md") or nil
  return vim.tbl_filter(function(rel)
    local folded = text.fold(rel)
    return matches(folded, target_folded) or (with_md ~= nil and ix.docs[rel] ~= nil and matches(folded, with_md))
  end, named(ix, target_folded))
end

local function equals(a, b)
  return a == b
end

local function exact_matches(ix, target_folded)
  return path_matches(ix, target_folded, equals)
end

-- Obsidian writes the shortest unique path, which need not start at the root.
local function suffix_matches(ix, target_folded)
  if not target_folded:find("/", 1, true) or target_folded:sub(-1) == "/" then
    return {}
  end
  return path_matches(ix, target_folded, function(folded, path)
    return vim.endswith(folded, "/" .. path)
  end)
end

-- A copy, because ranking sorts the candidates in place.
local function name_matches(ix, target_folded)
  local list = ix.by_name[target_folded]
  if not list and is_md(target_folded) then
    list = ix.by_name[target_folded:sub(1, -4)]
  end
  return vim.list_slice(list or {})
end

local function alias_matches(ix, target_folded)
  local out, seen = {}, {}
  collect_list(out, seen, ix.by_alias[target_folded])
  return out
end

local TIERS = { exact_matches, suffix_matches, name_matches }

local function wiki_candidates(ix, target_folded)
  local function is_note(rel)
    return ix.docs[rel] ~= nil
  end
  -- A target without extension means a note: every way of finding one comes
  -- before an extensionless file of that name.
  local passes = has_extension(target_folded) and { false } or { true, false }
  for _, notes_only in ipairs(passes) do
    for _, find in ipairs(TIERS) do
      local found = find(ix, target_folded)
      if notes_only then
        found = vim.tbl_filter(is_note, found)
      end
      if found[1] then
        return found
      end
    end
  end
  return alias_matches(ix, target_folded)
end

local function rank(candidates, from_rel)
  local from_dir = dir_of(from_rel)
  table.sort(candidates, function(a, b)
    if from_dir then
      local a_same = dir_of(a) == from_dir
      local b_same = dir_of(b) == from_dir
      if a_same ~= b_same then
        return a_same
      end
    end
    if #a ~= #b then
      return #a < #b
    end
    return a < b
  end)
  local others = {}
  for i = 2, #candidates do
    others[#others + 1] = candidates[i]
  end
  return candidates[1], others
end

local function find_anchor(doc, anchor)
  if not doc or type(anchor) ~= "string" or anchor == "" then
    return nil
  end
  if anchor:sub(1, 1) == "^" then
    local id = anchor:sub(2)
    for _, block in ipairs(doc.blocks) do
      if block.id == id then
        return block.line
      end
    end
    return nil
  end
  local wanted = text.fold(M.heading_anchor(anchor))
  if wanted == "" then
    return nil
  end
  for _, heading in ipairs(doc.headings) do
    if text.fold(M.heading_anchor(heading.text)) == wanted then
      return heading.line
    end
  end
  return nil
end

local function find_slug_anchor(doc, anchor)
  if not doc or type(anchor) ~= "string" or anchor == "" then
    return nil
  end
  local decoded = percent_decode(anchor)
  if not decoded then
    return nil
  end
  local wanted = text.fold(decoded)
  for _, heading in ipairs(doc.headings) do
    if heading.slug == wanted then
      return heading.line
    end
  end
  return nil
end

local function resolve_wiki(ix, from_rel, target, anchor)
  if target == "" then
    if type(from_rel) ~= "string" or from_rel == "" then
      return nil
    end
    return {
      rel = from_rel,
      line = find_anchor(ix.docs[from_rel], anchor),
      others = {},
    }
  end

  local target_folded = text.fold(target)
  local candidates = wiki_candidates(ix, target_folded)
  if not candidates[1] then
    return nil
  end

  local chosen, others = rank(candidates, from_rel)
  return {
    rel = chosen,
    line = find_anchor(ix.docs[chosen], anchor),
    others = others,
  }
end

--- The root-relative path that the decoded Markdown link path `decoded` names in
--- the note `from_rel`. Returns (rel, false), (nil, true) if it leaves the root,
--- or (nil, false) for a trailing slash, which names a folder.
function M.md_path(from_rel, decoded)
  local parts = {}
  local rest
  if decoded:sub(1, 1) == "/" then
    rest = decoded:sub(2)
  else
    rest = decoded
    local from_dir = dir_of(from_rel)
    if from_dir and from_dir ~= "." then
      for seg in from_dir:gmatch("[^/]+") do
        parts[#parts + 1] = seg
      end
    end
  end

  for seg in rest:gmatch("[^/]+") do
    if seg == ".." then
      if not parts[1] then
        return nil, true
      end
      parts[#parts] = nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end

  if decoded:sub(-1) == "/" then
    return nil, false
  end
  return table.concat(parts, "/"), false
end

local function resolve_md(ix, from_rel, target, anchor)
  -- A URL with a scheme is never a path inside the vault.
  if inline.has_scheme(target) then
    return nil
  end

  if target == "" then
    if type(from_rel) ~= "string" or from_rel == "" then
      return nil
    end
    return {
      rel = from_rel,
      line = find_slug_anchor(ix.docs[from_rel], anchor),
      others = {},
    }
  end

  local decoded = percent_decode(target)
  if not decoded then
    return nil
  end

  local rel, escaped = M.md_path(from_rel, decoded)
  -- Refusing root escapes before any obsidian wiki fallback prevents traversal via aliases.
  if escaped then
    return nil
  end
  if rel and (ix.docs[rel] or ix.other[rel]) then
    return {
      rel = rel,
      line = find_slug_anchor(ix.docs[rel], anchor),
      others = {},
    }
  end

  if ix.flavor == "obsidian" then
    local decoded_anchor = anchor and percent_decode(anchor) or nil
    if not anchor or decoded_anchor then
      return resolve_wiki(ix, from_rel, decoded, decoded_anchor)
    end
  end
  return nil
end

--- Resolve a `wiki`, `embed`, `link`, or `image` span relative to `from_rel`.
---@param ix table
---@param from_rel string|nil
---@param span table|nil
---@return { rel: string, line?: integer, others: string[] }|nil
function M.link(ix, from_rel, span)
  if not ix or not span then
    return nil
  end

  local target = span.target or ""
  if span.kind == "wiki" or span.kind == "embed" then
    return resolve_wiki(ix, from_rel, target, span.anchor)
  end
  if span.kind == "link" or span.kind == "image" then
    return resolve_md(ix, from_rel, target, span.anchor)
  end
  return nil
end

--- Find every link in `ix.docs` that resolves to `rel`, sorted by rel, line, col.
--- Computed on demand so edits to the index never leave stale backlinks behind.
---@param ix table
---@param rel string|nil
---@return { rel: string, line: integer, col: integer, end_col: integer }[]
function M.backlinks(ix, rel)
  local out = {}
  if not ix or type(rel) ~= "string" or rel == "" then
    return out
  end

  for from_rel, doc in pairs(ix.docs) do
    for _, span in ipairs(doc.links) do
      local hit = M.link(ix, from_rel, span)
      if hit and hit.rel == rel then
        out[#out + 1] = {
          rel = from_rel,
          line = span.line,
          col = span.s,
          end_col = span.e,
        }
      end
    end
  end

  table.sort(out, function(a, b)
    if a.rel ~= b.rel then
      return a.rel < b.rel
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.col < b.col
  end)
  return out
end

return M
