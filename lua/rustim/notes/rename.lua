-- Rename planning for rustim notes.
local flavor = require("rustim.notes.flavor")
local fsops = require("config.fsops")
local index = require("rustim.notes.index")
local inline = require("rustim.notes.inline")
local parse = require("rustim.notes.parse")
local resolve = require("rustim.notes.resolve")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local uv = vim.uv
local M = {}

local function is_md(s)
  return s:sub(-3) == ".md"
end

local function strip_md(s)
  return is_md(text.fold(s)) and s:sub(1, -4) or s
end

local function name_key(rel)
  local base = vim.fs.basename(rel)
  return text.fold(is_md(base) and base:sub(1, -4) or base)
end

local function percent_decode(s)
  return (s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function list_replace(base, drop_rel, add_rel)
  local out = {}
  local added = false
  if base then
    for _, entry in ipairs(base) do
      if entry ~= drop_rel then
        if entry == add_rel then
          added = true
        end
        out[#out + 1] = entry
      end
    end
  end
  if add_rel and not added then
    out[#out + 1] = add_rel
  end
  table.sort(out)
  return out[1] and out or false
end

-- Shallow overlay representing `ix` after moving `from_rel` to `to_rel`, so
-- uniqueness checks reuse resolve.link without mutating or copying the index.
local function post_move_index(ix, from_rel, to_rel)
  local doc = ix.docs[from_rel]
  local docs = setmetatable({ [from_rel] = false, [to_rel] = doc }, { __index = ix.docs })

  local from_key = name_key(from_rel)
  local to_key = name_key(to_rel)
  local name_overrides = {}
  if from_key == to_key then
    name_overrides[from_key] = list_replace(ix.by_name[from_key], from_rel, to_rel)
  else
    name_overrides[from_key] = list_replace(ix.by_name[from_key], from_rel, nil)
    name_overrides[to_key] = list_replace(ix.by_name[to_key], nil, to_rel)
  end
  local by_name = setmetatable(name_overrides, { __index = ix.by_name })

  local alias_overrides = {}
  for _, alias in ipairs(doc.props.aliases or {}) do
    local key = text.fold(alias)
    alias_overrides[key] = list_replace(ix.by_alias[key], from_rel, to_rel)
  end
  local by_alias = setmetatable(alias_overrides, { __index = ix.by_alias })

  return {
    flavor = ix.flavor,
    docs = docs,
    other = ix.other,
    by_name = by_name,
    by_alias = by_alias,
  }
end

local function resolves_uniquely(post_ix, from_rel, kind, target, expected_rel)
  local hit = resolve.link(post_ix, from_rel, { kind = kind, target = target })
  return hit ~= nil and hit.rel == expected_rel and not hit.others[1]
end

local function wiki_target(post_ix, from_rel, span, to_rel)
  local had_md = is_md(text.fold(span.target))
  local base = vim.fs.basename(to_rel)
  local bare = had_md and base or strip_md(base)
  if resolves_uniquely(post_ix, from_rel, span.kind, bare, to_rel) then
    return bare
  end
  local rel_target = had_md and to_rel or strip_md(to_rel)
  if resolves_uniquely(post_ix, from_rel, span.kind, rel_target, to_rel) then
    return rel_target
  end
  -- A non-md file can share the stem at the same path; `.md` disambiguates it.
  return to_rel
end

local function split_segs(rel)
  local segs = {}
  for seg in rel:gmatch("[^/]+") do
    segs[#segs + 1] = seg
  end
  return segs
end

-- Mirrors resolve.lua's path normalization so rename can tell direct relative
-- markdown links apart from obsidian wiki fallbacks.
local function normalize_md_path(from_rel, decoded)
  if decoded:sub(-1) == "/" then
    return nil
  end
  local parts = {}
  local rest
  if decoded:sub(1, 1) == "/" then
    rest = decoded:sub(2)
  else
    rest = decoded
    local from_dir = vim.fs.dirname(from_rel)
    if from_dir and from_dir ~= "." then
      parts = split_segs(from_dir)
    end
  end
  for seg in rest:gmatch("[^/]+") do
    if seg == ".." then
      if not parts[1] then
        return nil
      end
      parts[#parts] = nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  return parts[1] and table.concat(parts, "/") or nil
end

local function relative_path(from_rel, to_rel)
  local from_dir = vim.fs.dirname(from_rel)
  local from_segs = (from_dir and from_dir ~= ".") and split_segs(from_dir) or {}
  local to_segs = split_segs(to_rel)
  local i = 1
  while i <= #from_segs and i <= #to_segs and from_segs[i] == to_segs[i] do
    i = i + 1
  end
  local out = {}
  for _ = i, #from_segs do
    out[#out + 1] = ".."
  end
  for j = i, #to_segs do
    out[#out + 1] = to_segs[j]
  end
  return table.concat(out, "/")
end

local function encode_md_target(target, has_angle, was_pct)
  if was_pct then
    return (target:gsub("[^A-Za-z0-9%-._~/]", function(ch)
      return string.format("%%%02X", ch:byte())
    end))
  end
  if has_angle then
    -- `#` splits the destination even inside `<...>`, and `<`, `>`, `\` affect framing.
    return (target:gsub("[#%c<>\\]", function(ch)
      return string.format("%%%02X", ch:byte())
    end))
  end
  if target:find("[%s%c#()<>\\]") or target:find("%%%x%x") then
    return (target:gsub("[%s%c#()<>\\%%]", function(ch)
      return string.format("%%%02X", ch:byte())
    end))
  end
  return target
end

local function wiki_link_part(line, span)
  local open_len = span.kind == "embed" and 3 or 2
  local raw = line:sub(span.s + 1, span.e)
  local open_delim = span.kind == "embed" and "![[" or "[["
  if raw:sub(1, open_len) ~= open_delim or raw:sub(-2) ~= "]]" then
    return nil
  end
  local content = raw:sub(open_len + 1, -3)
  local pipe = content:find("|", 1, true)
  local link = content
  if pipe then
    local escaped = inline.is_escaped(content, pipe - 1)
    link = content:sub(1, pipe - (escaped and 2 or 1))
  end
  return open_len, link
end

local function wiki_target_range(line, span)
  local open_len, link = wiki_link_part(line, span)
  if not open_len then
    return nil
  end
  local hash = link:find("#", 1, true)
  local target_region = hash and link:sub(1, hash - 1) or link
  local lead = target_region:match("^%s*")
  local trail = target_region:match("%s*$")
  local col = span.s + open_len + #lead
  local end_col = span.s + open_len + #target_region - #trail
  if end_col < col or line:sub(col + 1, end_col) ~= span.target then
    return nil
  end
  return col, end_col
end

local function wiki_anchor_range(line, span)
  local open_len, link = wiki_link_part(line, span)
  if not open_len then
    return nil
  end
  local hash = link:find("#", 1, true)
  if not hash then
    return nil
  end
  local anchor_region = link:sub(hash + 1)
  local lead = anchor_region:match("^%s*")
  local trail = anchor_region:match("%s*$")
  local col = span.s + open_len + hash + #lead
  local end_col = span.s + open_len + #link - #trail
  if end_col < col or line:sub(col + 1, end_col) ~= span.anchor then
    return nil
  end
  return col, end_col
end

-- Mirrors inline.lua destination scanning so edits touch only the target bytes,
-- leaving `<...>`, `#anchor`, `"title"`, and enclosing links (e.g. `[![img](a)](b)`) intact.
local function scan_md_dest(line, start_1based)
  local i = line:match("^[ \t]*()", start_1based)
  if not i or i > #line then
    return nil
  end
  if line:sub(i, i) == "<" then
    local j = i + 1
    while j <= #line do
      local c = line:sub(j, j)
      if c == ">" then
        return true, i + 1, j
      elseif c == "<" then
        return nil
      end
      j = j + (c == "\\" and 2 or 1)
    end
    return nil
  end

  local depth, j = 0, i
  while j <= #line do
    local c = line:sub(j, j)
    if c:find("^[%s%c]") or (c == ")" and depth == 0) then
      break
    end
    if c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    end
    j = j + (line:find("^\\%p", j) and 2 or 1)
  end
  if depth ~= 0 then
    return nil
  end
  return false, i, j
end

local function target_end_in_raw_dest(raw_dest)
  local j = 1
  while j <= #raw_dest do
    if raw_dest:find("^\\%p", j) then
      if raw_dest:sub(j + 1, j + 1) == "#" then
        return j
      end
      j = j + 2
    elseif raw_dest:sub(j, j) == "#" then
      return j
    else
      j = j + 1
    end
  end
  return #raw_dest + 1
end

local function md_edit(line, span, effective_from_rel, to_rel)
  if line:sub(span.inner_e + 1, span.inner_e + 2) ~= "](" then
    return nil
  end
  local has_angle, inner_start, inner_end = scan_md_dest(line, span.inner_e + 3)
  if has_angle == nil then
    return nil
  end
  local raw_dest = line:sub(inner_start, inner_end - 1)
  local raw_target = raw_dest:sub(1, target_end_in_raw_dest(raw_dest) - 1)
  local unescaped = raw_target:gsub("\\(%p)", "%1")
  if unescaped ~= span.target then
    return nil
  end

  local was_pct = raw_target:find("%%%x%x") ~= nil
  local decoded = percent_decode(span.target)
  local had_md = is_md(text.fold(decoded))
  local dest_to = had_md and to_rel or strip_md(to_rel)
  local new_target
  if decoded:sub(1, 1) == "/" then
    new_target = "/" .. dest_to
  else
    new_target = relative_path(effective_from_rel, dest_to)
    if decoded:sub(1, 2) == "./" and new_target:sub(1, 3) ~= "../" and new_target:sub(1, 1) ~= "/" then
      new_target = "./" .. new_target
    end
  end
  new_target = encode_md_target(new_target, has_angle, was_pct)
  local col = inner_start - 1
  return {
    line = span.line,
    col = col,
    end_col = col + #raw_target,
    old = raw_target,
    new = new_target,
  }
end

local function md_anchor_edit(line, span, new_anchor)
  if line:sub(span.inner_e + 1, span.inner_e + 2) ~= "](" then
    return nil
  end
  local has_angle, inner_start, inner_end = scan_md_dest(line, span.inner_e + 3)
  if has_angle == nil then
    return nil
  end
  local raw_dest = line:sub(inner_start, inner_end - 1)
  local hash_pos = target_end_in_raw_dest(raw_dest)
  if hash_pos > #raw_dest then
    return nil
  end
  local raw_anchor = raw_dest:sub(hash_pos + 1)
  local unescaped = raw_anchor:gsub("\\(%p)", "%1")
  if unescaped ~= span.anchor then
    return nil
  end
  local was_pct = raw_anchor:find("%%%x%x") ~= nil
  local col = inner_start + hash_pos - 1
  return {
    line = span.line,
    col = col,
    end_col = col + #raw_anchor,
    old = raw_anchor,
    new = encode_md_target(new_anchor, has_angle, was_pct),
  }
end

local function buffer_lines(real_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if vault.local_path(buf) == real_path then
        return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      end
    end
  end
  return nil
end

local function read_note_lines(ix, rel)
  local real_root = vault.inside(ix.root, ".")
  local real_path = vault.inside(ix.root, rel)
  if not real_root or not real_path then
    return nil, "path is outside vault: " .. rel
  end
  if ix.dirty[rel] then
    local blines = buffer_lines(real_path)
    if blines then
      return blines, nil
    end
  end
  -- Refuse symlinks inside the vault even if one was swapped in after indexing.
  local cur = real_root
  for seg in rel:gmatch("[^/]+") do
    cur = (cur:sub(-1) == "/" and cur or (cur .. "/")) .. seg
    local lst = uv.fs_lstat(cur)
    if not lst or lst.type == "link" then
      return nil, "cannot read non-regular file: " .. rel
    end
  end
  local lines, err = text.read(real_path, index.MAX_BYTES)
  if not lines then
    return nil, err or ("cannot read note: " .. rel)
  end
  return lines, nil
end

local function span_lookup(doc)
  local map = {}
  for _, span in ipairs(doc.links) do
    local key = span.line .. ":" .. span.s .. ":" .. span.e
    map[key] = span
  end
  return map
end

local function sort_edits(list)
  table.sort(list, function(a, b)
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.col < b.col
  end)
end

local function group_backlinks(ix, rel)
  local grouped, order = {}, {}
  for _, bl in ipairs(resolve.backlinks(ix, rel)) do
    local list = grouped[bl.rel]
    if not list then
      list = {}
      grouped[bl.rel] = list
      order[#order + 1] = bl.rel
    end
    list[#list + 1] = bl
  end
  return grouped, order
end

local function heading_edit(line, row, l, profile, new_text)
  if not l or l.ctx ~= "text" or l.kind ~= "heading" then
    return nil
  end
  local from = l.text_col + l.level
  local after_ws = line:match("^[ \t]*()", from + 1) - 1
  local close_col = parse.closing_hashes(line, from)
  local end_col = close_col or #line:gsub("[ \t]+$", "")
  if not close_col then
    -- Preserve a trailing block ID attached to the heading line.
    for _, span in ipairs(inline.scan(line, profile)) do
      if span.kind == "blockid" and span.e == end_col and span.s > after_ws then
        end_col = #line:sub(1, span.s):gsub("[ \t]+$", "")
        break
      end
    end
  end
  if end_col < after_ws then
    end_col = after_ws
  end
  local prefix = after_ws == from and " " or ""
  return {
    line = row,
    col = after_ws,
    end_col = end_col,
    old = line:sub(after_ws + 1, end_col),
    new = prefix .. new_text,
  }
end

local function plan_note(ix, req)
  local clean_from, ferr = fsops.validate_name(req.from)
  if not clean_from then
    return nil, ferr
  end
  local _, fwerr = vault.writable(ix.root, clean_from)
  if fwerr then
    return nil, fwerr
  end
  if not ix.docs[clean_from] then
    return nil, "source note not found: " .. clean_from
  end

  local clean_to, terr = fsops.validate_name(req.to)
  if not clean_to then
    return nil, terr
  end
  local to_path, twerr = vault.writable(ix.root, clean_to)
  if not to_path then
    return nil, twerr
  end
  if clean_to == clean_from then
    return nil, "source and target are the same"
  end
  if ix.docs[clean_to] or ix.other[clean_to] or uv.fs_lstat(to_path) then
    return nil, "target already exists: " .. clean_to
  end

  local post_ix = post_move_index(ix, clean_from, clean_to)
  local grouped, order = group_backlinks(ix, clean_from)

  local edits = {}
  local moved_lines
  for _, rel in ipairs(order) do
    local lines, rerr = read_note_lines(ix, rel)
    if not lines then
      return nil, rerr
    end
    if rel == clean_from then
      moved_lines = lines
    end
    local spans = span_lookup(ix.docs[rel])
    local effective_from = (rel == clean_from) and clean_to or rel
    local file_edits = {}
    for _, bl in ipairs(grouped[rel]) do
      local span = spans[bl.line .. ":" .. bl.col .. ":" .. bl.end_col]
      -- Empty-target links (`[[#h]]`, `[j](#h)`) point within the same file, so moving it keeps them valid.
      if span and span.target and span.target ~= "" then
        local line = lines[span.line + 1]
        if not line then
          return nil, "index is out of sync with disk: " .. rel
        end
        local edit
        if span.kind == "wiki" or span.kind == "embed" then
          local col, end_col = wiki_target_range(line, span)
          if not col then
            return nil, "index is out of sync with disk: " .. rel
          end
          local new_target = wiki_target(post_ix, effective_from, span, clean_to)
          edit = { line = span.line, col = col, end_col = end_col, old = span.target, new = new_target }
        elseif span.kind == "link" or span.kind == "image" then
          edit = md_edit(line, span, effective_from, clean_to)
          if not edit then
            return nil, "index is out of sync with disk: " .. rel
          end
        end
        if edit and edit.old ~= edit.new then
          file_edits[#file_edits + 1] = edit
        end
      end
    end
    if file_edits[1] then
      edits[rel] = file_edits
    end
  end

  -- Moving across folders shifts the base directory for direct relative md links
  -- and images inside the moved note; self-links were already handled above.
  if vim.fs.dirname(clean_from) ~= vim.fs.dirname(clean_to) then
    local file_edits = edits[clean_from] or {}
    for _, span in ipairs(ix.docs[clean_from].links) do
      if (span.kind == "link" or span.kind == "image")
        and span.target
        and span.target ~= ""
        and not inline.has_scheme(span.target)
      then
        local decoded = percent_decode(span.target)
        if decoded:sub(1, 1) ~= "/" then
          local hit = resolve.link(ix, clean_from, span)
          if hit and hit.rel ~= clean_from and normalize_md_path(clean_from, decoded) == hit.rel then
            if not moved_lines then
              local rerr
              moved_lines, rerr = read_note_lines(ix, clean_from)
              if not moved_lines then
                return nil, rerr
              end
            end
            local line = moved_lines[span.line + 1]
            if not line then
              return nil, "index is out of sync with disk: " .. clean_from
            end
            local edit = md_edit(line, span, clean_to, hit.rel)
            if not edit then
              return nil, "index is out of sync with disk: " .. clean_from
            end
            if edit.old ~= edit.new then
              file_edits[#file_edits + 1] = edit
            end
          end
        end
      end
    end
    if file_edits[1] then
      sort_edits(file_edits)
      edits[clean_from] = file_edits
    end
  end

  return {
    move = { from = clean_from, to = clean_to },
    edits = edits,
    skipped = ix.skipped,
  }, nil
end

local function plan_heading(ix, req)
  local clean_rel, rerr = fsops.validate_name(req.rel)
  if not clean_rel then
    return nil, rerr
  end
  local _, werr = vault.writable(ix.root, clean_rel)
  if werr then
    return nil, werr
  end
  local doc = ix.docs[clean_rel]
  if not doc then
    return nil, "note not found: " .. clean_rel
  end
  if type(req.line) ~= "number" or req.line < 0 or math.floor(req.line) ~= req.line then
    return nil, "invalid heading line"
  end
  local old_heading
  for _, h in ipairs(doc.headings) do
    if h.line == req.line then
      old_heading = h
      break
    end
  end
  if not old_heading then
    return nil, "heading not found at line " .. tostring(req.line)
  end
  if type(req.new) ~= "string" or req.new:find("[\r\n%z]") then
    return nil, "invalid heading text"
  end
  local new_text = vim.trim(req.new)
  if new_text == "" then
    return nil, "heading text cannot be empty"
  end
  if new_text == old_heading.text then
    return nil, "heading is unchanged"
  end

  local target_lines, rderr = read_note_lines(ix, clean_rel)
  if not target_lines then
    return nil, rderr
  end
  local profile = flavor.get(ix.flavor)
  local block_lines = parse.lines(target_lines, profile)
  local old_line = target_lines[req.line + 1]
  local h_edit = old_line and heading_edit(old_line, req.line, block_lines[req.line + 1], profile, new_text)
  if not h_edit then
    return nil, "index is out of sync with disk: " .. clean_rel
  end

  -- Re-parse the edited note so duplicate-heading slug shifts and visible text
  -- come from parse.document rather than duplicating its rules here.
  local new_lines = vim.list_slice(target_lines)
  new_lines[req.line + 1] = old_line:sub(1, h_edit.col) .. h_edit.new .. old_line:sub(h_edit.end_col + 1)
  local new_doc = parse.document(new_lines, profile)
  local new_by_line = {}
  for _, h in ipairs(new_doc.headings) do
    new_by_line[h.line] = h
  end
  local slug_map = {}
  for _, h in ipairs(doc.headings) do
    local new_h = new_by_line[h.line]
    if new_h and h.slug ~= new_h.slug then
      slug_map[h.slug] = new_h.slug
    end
  end
  local target_new_h = new_by_line[req.line]
  local new_wiki_anchor = resolve.heading_anchor(target_new_h and target_new_h.text or new_text)

  local edits = { [clean_rel] = { h_edit } }
  local grouped, order = group_backlinks(ix, clean_rel)
  for _, rel in ipairs(order) do
    local lines = (rel == clean_rel) and target_lines or nil
    if not lines then
      local lerr
      lines, lerr = read_note_lines(ix, rel)
      if not lines then
        return nil, lerr
      end
    end
    local spans = span_lookup(ix.docs[rel])
    local file_edits = edits[rel] or {}
    for _, bl in ipairs(grouped[rel]) do
      local span = spans[bl.line .. ":" .. bl.col .. ":" .. bl.end_col]
      if span and span.anchor and span.anchor ~= "" then
        local overlaps_heading = rel == clean_rel
          and span.line == req.line
          and span.s < h_edit.end_col
          and span.e > h_edit.col
        if not overlaps_heading then
          local line = lines[span.line + 1]
          if not line then
            return nil, "index is out of sync with disk: " .. rel
          end
          local edit
          if span.kind == "wiki" or span.kind == "embed" then
            if span.anchor:sub(1, 1) ~= "^" and new_wiki_anchor ~= "" then
              local hit = resolve.link(ix, rel, span)
              if hit and hit.rel == clean_rel and hit.line == req.line then
                local col, end_col = wiki_anchor_range(line, span)
                if not col then
                  return nil, "index is out of sync with disk: " .. rel
                end
                edit = { line = span.line, col = col, end_col = end_col, old = span.anchor, new = new_wiki_anchor }
              end
            end
          elseif span.kind == "link" or span.kind == "image" then
            local decoded_target = percent_decode(span.target or "")
            local uses_slug = (not span.target or span.target == "")
              or (normalize_md_path(rel, decoded_target) == clean_rel)
            if uses_slug then
              local new_slug = slug_map[text.fold(percent_decode(span.anchor))]
              if new_slug and new_slug ~= "" then
                edit = md_anchor_edit(line, span, new_slug)
                if not edit then
                  return nil, "index is out of sync with disk: " .. rel
                end
              end
            elseif new_wiki_anchor ~= "" then
              local hit = resolve.link(ix, rel, span)
              if hit and hit.rel == clean_rel and hit.line == req.line then
                edit = md_anchor_edit(line, span, new_wiki_anchor)
                if not edit then
                  return nil, "index is out of sync with disk: " .. rel
                end
              end
            end
          end
          if edit and edit.old ~= edit.new then
            file_edits[#file_edits + 1] = edit
          end
        end
      end
    end
    if file_edits[1] then
      sort_edits(file_edits)
      edits[rel] = file_edits
    end
  end

  return {
    edits = edits,
    skipped = ix.skipped,
  }, nil
end

--- Build a rename plan without touching disk or mutating `ix`.
---@param ix table
---@param req table { kind = "note", from = string, to = string } | { kind = "heading", rel = string, line = integer, new = string }
---@return table|nil plan, string|nil err
function M.plan(ix, req)
  if not ix or not ix.ready then
    return nil, "index is not ready"
  end
  if type(req) ~= "table" then
    return nil, "unsupported rename request"
  end
  if req.kind == "note" then
    return plan_note(ix, req)
  end
  if req.kind == "heading" then
    return plan_heading(ix, req)
  end
  return nil, "unsupported rename request"
end

return M
