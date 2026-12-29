-- Pure link resolution over the in-memory vault index.
local text = require("rustim.notes.text")

local M = {}

-- Matches the scheme rule in inline.lua so URLs with a scheme never resolve as vault paths.
local SCHEME_PATTERN = "^%a[%w+.%-]*:"

local function is_md(s)
  return s:sub(-3) == ".md"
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

-- Exact rel matches share the same basename key as `target_folded`, so looking
-- them up through `ix.by_name` avoids scanning all vault entries.
local function exact_matches(ix, target_folded)
  local target_is_md = is_md(target_folded)
  local base = vim.fs.basename(target_folded)
  local with_md = not target_is_md and (target_folded .. ".md") or nil
  local out, seen = {}, {}

  local function scan(list)
    if not list then
      return
    end
    for _, rel in ipairs(list) do
      local rel_folded = text.fold(rel)
      if rel_folded == target_folded or (with_md and ix.docs[rel] and rel_folded == with_md) then
        add_unique(out, seen, rel)
      end
    end
  end

  scan(ix.by_name[base])
  if target_is_md then
    -- Notes are keyed in `by_name` without `.md`, so explicit `.md` targets live there.
    scan(ix.by_name[base:sub(1, -4)])
  end
  return out
end

local function name_matches(ix, target_folded)
  local out, seen = {}, {}
  collect_list(out, seen, ix.by_name[target_folded])
  if not out[1] and is_md(target_folded) then
    collect_list(out, seen, ix.by_name[target_folded:sub(1, -4)])
  end
  return out
end

local function alias_matches(ix, target_folded)
  local out, seen = {}, {}
  collect_list(out, seen, ix.by_alias[target_folded])
  return out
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
  local wanted = text.fold(anchor)
  for _, heading in ipairs(doc.headings) do
    if text.fold(heading.text) == wanted then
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
  local candidates = exact_matches(ix, target_folded)
  if not candidates[1] then
    candidates = name_matches(ix, target_folded)
  end
  if not candidates[1] then
    candidates = alias_matches(ix, target_folded)
  end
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

-- Returns (rel, false) for a path inside the root, (nil, true) when
-- normalization leaves the root, and (nil, false) for a trailing slash
-- (a directory path, not a file).
local function normalize_gfm(from_rel, decoded)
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
  if target:find(SCHEME_PATTERN) then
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

  local rel, escaped = normalize_gfm(from_rel, decoded)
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
