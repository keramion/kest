-- Pure link resolution over the in-memory vault index.
local text = require("rustim.notes.text")

local M = {}

local function is_md(s)
  return s:sub(-3) == ".md"
end

local function dir_of(rel)
  if type(rel) ~= "string" or rel == "" then
    return nil
  end
  return vim.fs.dirname(rel)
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

--- Resolve an obsidian `wiki` or `embed` span relative to `from_rel`.
---@param ix table
---@param from_rel string|nil
---@param span table|nil
---@return { rel: string, line?: integer, others: string[] }|nil
function M.link(ix, from_rel, span)
  if not ix or not span or (span.kind ~= "wiki" and span.kind ~= "embed") then
    return nil
  end

  local target = span.target or ""
  if target == "" then
    if type(from_rel) ~= "string" or from_rel == "" then
      return nil
    end
    return {
      rel = from_rel,
      line = find_anchor(ix.docs[from_rel], span.anchor),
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
    line = find_anchor(ix.docs[chosen], span.anchor),
    others = others,
  }
end

return M
