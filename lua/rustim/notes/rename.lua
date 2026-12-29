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

local DIR_MODE = tonumber("755", 8)
local PERM_MASK = tonumber("777", 8)
local READ_CHUNK = 65536
local UTF8_BOM = "\239\187\191"
local TMP_SUFFIX = ".rustim-tmp"
local MAX_TMP_TRIES = 8

-- Non-blocking open prevents a FIFO swapped in after lstat from hanging the editor.
local OPEN_READ_FLAGS = "r"
if uv.constants and uv.constants.O_RDONLY and uv.constants.O_NONBLOCK then
  OPEN_READ_FLAGS = bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK)
end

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
  -- Keep the existing target (including aliases) when it still resolves uniquely to the destination.
  if resolves_uniquely(post_ix, from_rel, span.kind, span.target, to_rel) then
    return span.target
  end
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
  -- Obsidian and Windows reject these in note names, and several break wikilink or URL syntax.
  if clean_to:find("[%[%]#^|:]") then
    return nil, "destination name cannot contain [, ], #, ^, |, or :"
  end
  if vault.excluded(clean_to) then
    return nil, "destination folder is not indexed: " .. clean_to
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

  local profile = flavor.get(ix.flavor)
  local post_ix = post_move_index(ix, clean_from, clean_to)
  local grouped, order = group_backlinks(ix, clean_from)

  local edits = {}
  local moved_lines, moved_doc
  for _, rel in ipairs(order) do
    local lines, rerr = read_note_lines(ix, rel)
    if not lines then
      return nil, rerr
    end
    -- Re-parse the freshly read lines so stale index offsets never rewrite code or moved text.
    local fresh_doc = parse.document(lines, profile)
    if rel == clean_from then
      moved_lines = lines
      moved_doc = fresh_doc
    end
    local spans = span_lookup(fresh_doc)
    local effective_from = (rel == clean_from) and clean_to or rel
    local file_edits = {}
    for _, bl in ipairs(grouped[rel]) do
      local span = spans[bl.line .. ":" .. bl.col .. ":" .. bl.end_col]
      if not span then
        return nil, "index is out of sync with disk: " .. rel
      end
      -- Empty-target links (`[[#h]]`, `[j](#h)`) point within the same file, so moving it keeps them valid.
      if span.target and span.target ~= "" then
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
          local decoded = percent_decode(span.target)
          local is_direct_path = not inline.has_scheme(span.target)
            and resolve.md_path(rel, decoded) == clean_from
          if is_direct_path or not resolves_uniquely(post_ix, effective_from, span.kind, span.target, clean_to) then
            edit = md_edit(line, span, effective_from, clean_to)
            if not edit then
              return nil, "index is out of sync with disk: " .. rel
            end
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
  -- and images, and can change which file a same-folder-ranked wikilink picks.
  if vim.fs.dirname(clean_from) ~= vim.fs.dirname(clean_to) then
    if not moved_lines then
      local rerr
      moved_lines, rerr = read_note_lines(ix, clean_from)
      if not moved_lines then
        return nil, rerr
      end
      moved_doc = parse.document(moved_lines, profile)
    end
    local file_edits = edits[clean_from] or {}
    for _, span in ipairs(moved_doc.links) do
      if span.target and span.target ~= "" then
        if span.kind == "wiki" or span.kind == "embed" then
          local hit = resolve.link(ix, clean_from, span)
          if hit and hit.rel ~= clean_from then
            local after = resolve.link(post_ix, clean_to, span)
            if not after or after.rel ~= hit.rel then
              local line = moved_lines[span.line + 1]
              if not line then
                return nil, "index is out of sync with disk: " .. clean_from
              end
              local col, end_col = wiki_target_range(line, span)
              if not col then
                return nil, "index is out of sync with disk: " .. clean_from
              end
              local new_target = wiki_target(post_ix, clean_to, span, hit.rel)
              if span.target ~= new_target then
                file_edits[#file_edits + 1] = {
                  line = span.line,
                  col = col,
                  end_col = end_col,
                  old = span.target,
                  new = new_target,
                }
              end
            end
          end
        elseif (span.kind == "link" or span.kind == "image") and not inline.has_scheme(span.target) then
          local decoded = percent_decode(span.target)
          if decoded:sub(1, 1) ~= "/" then
            local hit = resolve.link(ix, clean_from, span)
            if hit and hit.rel ~= clean_from and resolve.md_path(clean_from, decoded) == hit.rel then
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
    local spans = span_lookup(parse.document(lines, profile))
    local file_edits = edits[rel] or {}
    for _, bl in ipairs(grouped[rel]) do
      local span = spans[bl.line .. ":" .. bl.col .. ":" .. bl.end_col]
      if not span then
        return nil, "index is out of sync with disk: " .. rel
      end
      if span.anchor and span.anchor ~= "" then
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
              or (resolve.md_path(rel, decoded_target) == clean_rel)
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

local function check_no_symlink(real_root, rel, require_file)
  local cur = real_root
  local segs = split_segs(rel)
  for i, seg in ipairs(segs) do
    cur = (cur:sub(-1) == "/" and cur or (cur .. "/")) .. seg
    local lst = uv.fs_lstat(cur)
    if not lst then
      if i < #segs and not require_file then
        return true, nil
      end
      if require_file then
        return false, "file does not exist"
      end
      return true, nil
    end
    if lst.type == "link" then
      return false, "path is a symlink"
    end
    if i < #segs and lst.type ~= "directory" then
      return false, "parent path is not a directory"
    end
    if i == #segs and require_file and lst.type ~= "file" then
      return false, "not a regular file"
    end
  end
  return true, nil
end

local function loaded_buffers_for(real_path)
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if vault.local_path(buf) == real_path then
        out[#out + 1] = buf
      end
    end
  end
  return out
end

local function has_modified_buffer(real_path)
  for _, buf in ipairs(loaded_buffers_for(real_path)) do
    if vim.bo[buf].modified then
      return true
    end
  end
  return false
end

local function read_raw(path, max_bytes)
  local st, serr = uv.fs_lstat(path)
  if not st then
    return nil, serr
  end
  if st.type ~= "file" then
    return nil, "not a regular file"
  end
  if st.size > max_bytes then
    return nil, "file exceeds maximum size"
  end
  local fd, oerr = uv.fs_open(path, OPEN_READ_FLAGS, 0)
  if not fd then
    return nil, oerr
  end
  -- Re-check the opened descriptor in case the path changed between lstat and open.
  local fst, fserr = uv.fs_fstat(fd)
  if not fst then
    uv.fs_close(fd)
    return nil, fserr
  end
  if fst.type ~= "file" then
    uv.fs_close(fd)
    return nil, "not a regular file"
  end
  if fst.size > max_bytes then
    uv.fs_close(fd)
    return nil, "file exceeds maximum size"
  end
  local chunks, total = {}, 0
  while true do
    local ask = math.min((max_bytes - total) + 1, READ_CHUNK)
    local chunk, rerr = uv.fs_read(fd, ask, total)
    if not chunk then
      uv.fs_close(fd)
      return nil, rerr
    end
    if #chunk == 0 then
      break
    end
    total = total + #chunk
    if total > max_bytes then
      uv.fs_close(fd)
      return nil, "file exceeds maximum size"
    end
    chunks[#chunks + 1] = chunk
  end
  uv.fs_close(fd)
  return table.concat(chunks), fst.mode
end

-- Mirrors text.lines (drops leading UTF-8 BOM and one trailing CR per line) so
-- 0-based edit coordinates patch raw bytes without altering BOM or line endings.
local function line_ranges(raw)
  local i = (raw:sub(1, 3) == UTF8_BOM) and 4 or 1
  local len = #raw
  local ranges = {}
  while i <= len do
    local nl = raw:find("\n", i, true)
    local stop = nl and (nl - 1) or len
    if stop >= i and raw:byte(stop) == 13 then
      stop = stop - 1
    end
    ranges[#ranges + 1] = { s = i, e = stop }
    if not nl then
      break
    end
    i = nl + 1
  end
  return ranges
end

local function apply_file_edits(raw, raw_edits)
  if type(raw_edits) ~= "table" then
    return nil, "invalid edits list"
  end
  if #raw_edits == 0 then
    return raw, nil
  end
  local edits = vim.list_slice(raw_edits)
  sort_edits(edits)
  local ranges = line_ranges(raw)
  local chunks = {}
  local cursor = 1
  local prev_line, prev_end = -1, -1

  for _, edit in ipairs(edits) do
    if type(edit) ~= "table"
      or type(edit.line) ~= "number" or edit.line < 0 or math.floor(edit.line) ~= edit.line
      or type(edit.col) ~= "number" or edit.col < 0 or math.floor(edit.col) ~= edit.col
      or type(edit.end_col) ~= "number" or edit.end_col < edit.col or math.floor(edit.end_col) ~= edit.end_col
      or type(edit.old) ~= "string" or type(edit.new) ~= "string"
    then
      return nil, "invalid edit entry"
    end
    local r = ranges[edit.line + 1]
    if not r then
      return nil, "file changed since plan: missing line " .. tostring(edit.line)
    end
    local line_len = r.e - r.s + 1
    if edit.end_col > line_len then
      return nil, "file changed since plan: column out of range"
    end
    if edit.line == prev_line and edit.col < prev_end then
      return nil, "overlapping edits"
    end
    local es = r.s + edit.col
    local ee = r.s + edit.end_col - 1
    if raw:sub(es, ee) ~= edit.old then
      return nil, "file changed since plan: expected '" .. edit.old .. "'"
    end
    chunks[#chunks + 1] = raw:sub(cursor, es - 1)
    chunks[#chunks + 1] = edit.new
    cursor = ee + 1
    prev_line, prev_end = edit.line, edit.end_col
  end
  chunks[#chunks + 1] = raw:sub(cursor)
  return table.concat(chunks), nil
end

local function ensure_dirs(real_root, dir)
  if dir == real_root then
    return {}, nil
  end
  local prefix = real_root:sub(-1) == "/" and real_root or (real_root .. "/")
  if not vim.startswith(dir, prefix) then
    return nil, "path is outside vault"
  end
  local created = {}
  local cur = real_root
  for seg in dir:sub(#prefix + 1):gmatch("[^/]+") do
    cur = (cur:sub(-1) == "/" and cur or (cur .. "/")) .. seg
    -- Refuse symlinks swapped in between preflight and mkdir.
    local lst = uv.fs_lstat(cur)
    if not lst then
      local ok, err, name = uv.fs_mkdir(cur, DIR_MODE)
      if not ok then
        if name ~= "EEXIST" then
          for i = #created, 1, -1 do
            uv.fs_rmdir(created[i])
          end
          return nil, err
        end
        lst = uv.fs_lstat(cur)
        if not lst or lst.type ~= "directory" then
          for i = #created, 1, -1 do
            uv.fs_rmdir(created[i])
          end
          return nil, "parent path is not a directory"
        end
      else
        created[#created + 1] = cur
      end
    elseif lst.type ~= "directory" then
      return nil, "parent path is not a directory"
    end
  end
  return created, nil
end

local function move_file(real_root, from_path, to_path)
  local created_dirs, derr = ensure_dirs(real_root, vim.fs.dirname(to_path))
  if not created_dirs then
    return false, derr
  end
  local function cleanup_dirs()
    for i = #created_dirs, 1, -1 do
      uv.fs_rmdir(created_dirs[i])
    end
  end

  local linked, lerr, lname = uv.fs_link(from_path, to_path)
  if linked then
    local unlinked, uerr = uv.fs_unlink(from_path)
    if not unlinked then
      -- Remove the new link so the vault never ends up with duplicate copies.
      uv.fs_unlink(to_path)
      cleanup_dirs()
      return false, uerr or "failed to unlink source file"
    end
    return true, nil
  end
  -- Another device, or a filesystem without hard links (exFAT, many network
  -- shares), needs a copy. `excl` still refuses to overwrite.
  if lname == "EEXIST" then
    cleanup_dirs()
    return false, lerr or "failed to link destination file"
  end

  local copied, cerr = uv.fs_copyfile(from_path, to_path, { excl = true })
  if not copied then
    cleanup_dirs()
    return false, cerr or "failed to copy file"
  end
  local unlinked, uerr = uv.fs_unlink(from_path)
  if not unlinked then
    uv.fs_unlink(to_path)
    cleanup_dirs()
    return false, uerr or "failed to unlink source file after copy"
  end
  return true, nil
end

local function random_hex(nbytes)
  local bytes = uv.random(nbytes)
  if not bytes then
    return tostring(uv.hrtime())
  end
  return (bytes:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

local function open_tmp(target_path, perm)
  local dir = vim.fs.dirname(target_path)
  local base = vim.fs.basename(target_path)
  for _ = 1, MAX_TMP_TRIES do
    local suffix = random_hex(6) .. TMP_SUFFIX
    local tmp_path = (#base <= 200) and (target_path .. "." .. suffix) or (dir .. "/." .. suffix)
    -- "wx" guarantees a fresh sibling file and refuses to follow or clobber anything.
    local fd, err, name = uv.fs_open(tmp_path, "wx", perm)
    if fd then
      return fd, tmp_path, nil
    end
    if name ~= "EEXIST" then
      return nil, nil, err or "failed to create temp file"
    end
  end
  return nil, nil, "failed to allocate unique temp file"
end

local function write_atomic(path, content, mode)
  local perm = bit.band(mode, PERM_MASK)
  local fd, tmp_path, oerr = open_tmp(path, perm)
  if not fd then
    return false, oerr
  end
  -- Bypass process umask so modes like 0664 or 0755 are preserved verbatim.
  local cok, cerr = uv.fs_fchmod(fd, perm)
  if not cok then
    uv.fs_close(fd)
    uv.fs_unlink(tmp_path)
    return false, cerr or "failed to preserve file mode"
  end
  local offset = 0
  while offset < #content do
    local n, werr = uv.fs_write(fd, content:sub(offset + 1), offset)
    if not n or n <= 0 then
      uv.fs_close(fd)
      uv.fs_unlink(tmp_path)
      return false, werr or "short write"
    end
    offset = offset + n
  end
  local closed, clerr = uv.fs_close(fd)
  if not closed then
    uv.fs_unlink(tmp_path)
    return false, clerr or "failed to close temp file"
  end
  -- Re-check right before rename so a symlink swapped in during write is never replaced.
  local st = uv.fs_lstat(path)
  if not st or st.type ~= "file" then
    uv.fs_unlink(tmp_path)
    return false, "target changed to non-regular file"
  end
  local renamed, rerr = uv.fs_rename(tmp_path, path)
  if not renamed then
    uv.fs_unlink(tmp_path)
    return false, rerr or "failed to rename temp file"
  end
  return true, nil
end

-- Neovim keeps an unlisted, unloaded buffer behind after nvim_buf_set_name, which
-- would make a later A -> B -> A rename fail with E95 unless we clear that ghost first.
local function clear_ghost_buffer(path)
  -- Compare literal names directly because vim.fn.bufnr treats path as a pattern.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf)
      and not vim.api.nvim_buf_is_loaded(buf)
      and not vim.bo[buf].buflisted
      and not vim.bo[buf].modified
      and vim.api.nvim_buf_get_name(buf) == path
    then
      pcall(vim.api.nvim_buf_delete, buf, { force = false })
    end
  end
end

--- Summarize a rename plan as human-readable lines.
---@param plan table|nil
---@return string[]
function M.describe(plan)
  if type(plan) ~= "table" then
    return {}
  end
  local out = {}
  if plan.move then
    out[#out + 1] = string.format("move %s -> %s", plan.move.from, plan.move.to)
  end
  if type(plan.edits) == "table" then
    local rels = vim.tbl_keys(plan.edits)
    table.sort(rels)
    for _, rel in ipairs(rels) do
      local list = plan.edits[rel]
      local n = type(list) == "table" and #list or 0
      if n > 0 then
        out[#out + 1] = string.format("edit %s (%d change%s)", rel, n, n == 1 and "" or "s")
      end
    end
  end
  if type(plan.skipped) == "number" and plan.skipped > 0 then
    out[#out + 1] = string.format(
      "warning: %d file%s skipped during indexing (not updated)",
      plan.skipped,
      plan.skipped == 1 and "" or "s"
    )
  end
  return out
end

--- The notes of `plan` with unsaved changes. `apply` refuses these, so the prompt
--- names them before asking for a confirmation that could not be honoured.
---@return string[]
local function unsaved_notes(ix, plan)
  local rels = vim.tbl_keys(plan.edits or {})
  if plan.move and not (plan.edits or {})[plan.move.from] then
    rels[#rels + 1] = plan.move.from
  end
  table.sort(rels)
  return vim.tbl_filter(function(rel)
    local path = vault.inside(ix.root, rel)
    return path ~= nil and has_modified_buffer(path)
  end, rels)
end

--- Execute a rename plan in four stages: preflight checks, file move, atomic
--- rewrites via sibling `.rustim-tmp` files, and buffer/index updates.
---@param ix table
---@param plan table
---@return { done: string[], failed: { [1]: string, [2]: string }[] }
function M.apply(ix, plan)
  local done, failed = {}, {}
  local function fail(rel, reason)
    failed[#failed + 1] = { rel, reason }
  end

  if type(ix) ~= "table" or type(ix.root) ~= "string" then
    fail("", "invalid index")
    return { done = done, failed = failed }
  end
  if type(plan) ~= "table" then
    fail("", "invalid rename plan")
    return { done = done, failed = failed }
  end
  local real_root = vault.inside(ix.root, ".")
  if not real_root then
    fail("", "vault root does not exist")
    return { done = done, failed = failed }
  end

  -- (1) Preflight: refuse everything if any check fails.
  local move_from, move_to, from_path, to_path
  if plan.move ~= nil then
    if type(plan.move) ~= "table" or type(plan.move.from) ~= "string" or type(plan.move.to) ~= "string" then
      fail("", "invalid move entry")
      return { done = done, failed = failed }
    end
    move_from, move_to = plan.move.from, plan.move.to
    local fp, ferr = vault.writable(real_root, move_from)
    if not fp then
      fail(move_from, ferr or "source path is not writable")
    else
      local ok, serr = check_no_symlink(real_root, move_from, true)
      if not ok then
        fail(move_from, serr)
      elseif has_modified_buffer(fp) then
        fail(move_from, "buffer has unsaved changes")
      else
        from_path = fp
      end
    end

    local tp, terr = vault.writable(real_root, move_to)
    if not tp then
      fail(move_to, terr or "destination path is not writable")
    elseif from_path and tp == from_path then
      fail(move_to, "source and target are the same")
    else
      local ok, serr = check_no_symlink(real_root, move_to, false)
      if not ok then
        fail(move_to, serr)
      elseif uv.fs_lstat(tp) then
        fail(move_to, "destination already exists")
      elseif has_modified_buffer(tp) then
        fail(move_to, "destination buffer has unsaved changes")
      -- Refuse any loaded buffer at the destination so nvim_buf_set_name cannot fail with E95 after the move.
      elseif loaded_buffers_for(tp)[1] then
        fail(move_to, "destination buffer is already open")
      else
        to_path = tp
      end
    end
  end

  local raw_edits = type(plan.edits) == "table" and plan.edits or {}
  local edit_rels = vim.tbl_keys(raw_edits)
  table.sort(edit_rels)

  local prepared = {}
  local checked_modified = {}
  if from_path then
    checked_modified[from_path] = true
  end
  for _, rel in ipairs(edit_rels) do
    local file_edits = raw_edits[rel]
    local path, werr = vault.writable(real_root, rel)
    if not path then
      fail(rel, werr or "path is not writable")
    elseif to_path and path == to_path then
      fail(rel, "destination already exists")
    else
      local sok, serr = check_no_symlink(real_root, rel, true)
      if not sok then
        fail(rel, serr)
      elseif not checked_modified[path] and has_modified_buffer(path) then
        fail(rel, "buffer has unsaved changes")
      else
        checked_modified[path] = true
        local raw, mode_or_err = read_raw(path, index.MAX_BYTES)
        if not raw then
          fail(rel, mode_or_err or "cannot read file")
        else
          local updated, aerr = apply_file_edits(raw, file_edits)
          if not updated then
            fail(rel, aerr)
          elseif #file_edits > 0 then
            prepared[#prepared + 1] = {
              rel = rel,
              path = path,
              content = updated,
              mode = mode_or_err,
            }
          end
        end
      end
    end
  end

  if #failed > 0 then
    return { done = done, failed = failed }
  end

  -- (2) Move source file before editing; abort all edits if the move fails.
  local moved = false
  if move_from then
    local mok, merr = move_file(real_root, from_path, to_path)
    if not mok then
      fail(move_from, merr or "move failed")
      return { done = done, failed = failed }
    end
    moved = true
  end

  -- (3) Rewrite each affected file via a sibling .rustim-tmp file, preserving mode.
  local move_had_edits = false
  local other_entries = {}
  for _, entry in ipairs(prepared) do
    local is_moved = moved and entry.path == from_path
    local target_rel = is_moved and move_to or entry.rel
    local target_path = is_moved and to_path or entry.path
    if is_moved then
      move_had_edits = true
    else
      other_entries[#other_entries + 1] = entry
    end
    local wok, werr = write_atomic(target_path, entry.content, entry.mode)
    if wok then
      done[#done + 1] = target_rel
    else
      fail(target_rel, werr or "write failed")
    end
  end
  if moved and not move_had_edits then
    done[#done + 1] = move_to
  end
  table.sort(done)

  -- (4) Update open buffers and refresh the index.
  if moved then
    for _, buf in ipairs(loaded_buffers_for(from_path)) do
      clear_ghost_buffer(to_path)
      local nok, nerr = pcall(vim.api.nvim_buf_set_name, buf, to_path)
      if not nok then
        fail(move_to, "buffer rename failed: " .. tostring(nerr))
      else
        local eok, eerr = pcall(vim.api.nvim_buf_call, buf, function()
          vim.cmd("silent edit!")
        end)
        if not eok then
          fail(move_to, "buffer reload failed: " .. tostring(eerr))
        end
      end
    end
    local rok, rerr = pcall(ix.remove, ix, move_from)
    if not rok then
      fail(move_from, "index remove failed: " .. tostring(rerr))
    end
    local lok, lerr = pcall(ix.reload, ix, move_to)
    if not lok then
      fail(move_to, "index reload failed: " .. tostring(lerr))
    end
  end

  for _, entry in ipairs(other_entries) do
    for _, buf in ipairs(loaded_buffers_for(entry.path)) do
      local cok, cerr = pcall(vim.cmd, "silent checktime " .. buf)
      if not cok then
        fail(entry.rel, "checktime failed: " .. tostring(cerr))
      end
    end
    local lok, lerr = pcall(ix.reload, ix, entry.rel)
    if not lok then
      fail(entry.rel, "index reload failed: " .. tostring(lerr))
    end
  end

  return { done = done, failed = failed }
end

local LINK_KINDS = { wiki = true, embed = true, link = true, image = true }

local function notify(msg, level)
  vim.notify("notes: " .. msg, level or vim.log.levels.WARN)
end

local function link_under_cursor(line, block_line, col, profile)
  if not block_line or block_line.ctx ~= "text" then
    return nil
  end
  local best
  for _, span in ipairs(inline.scan(line, profile)) do
    if block_line.hidden_from and span.s >= block_line.hidden_from then
      break
    end
    -- Prefer the narrowest span so nested image links inside markdown links resolve independently.
    if LINK_KINDS[span.kind] and col >= span.s and col < span.e then
      if not best or (span.e - span.s) < (best.e - best.s) then
        best = span
      end
    end
  end
  return best
end

local function heading_text_at(doc, row)
  for _, h in ipairs(doc.headings) do
    if h.line == row then
      return h.text
    end
  end
  return nil
end

local function cursor_target(ix, rel, buf, profile)
  local win = (buf == vim.api.nvim_get_current_buf())
    and vim.api.nvim_get_current_win()
    or vim.fn.bufwinid(buf)
  local cursor = (win ~= -1 and vim.api.nvim_win_is_valid(win))
    and vim.api.nvim_win_get_cursor(win)
    or { 1, 0 }
  local row = cursor[1] - 1
  local col = cursor[2]

  -- Strip one trailing CR per line so CRLF buffers parse identically to files read via text.lines.
  local raw = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local src = {}
  for i, line in ipairs(raw) do
    src[i] = line:byte(-1) == 13 and line:sub(1, -2) or line
  end

  local block_line = parse.lines(src, profile)[row + 1]
  local line = src[row + 1]
  local span = line and link_under_cursor(line, block_line, col, profile) or nil
  if span then
    local hit = resolve.link(ix, rel, span)
    if not hit or not ix.docs[hit.rel] then
      return nil, "link target is not an indexed note"
    end
    return { kind = "note", from = hit.rel }, nil
  end

  if block_line and block_line.ctx == "text" and block_line.kind == "heading" then
    local htext = heading_text_at(ix.docs[rel], row)
    if not htext then
      return nil, "heading is out of sync with index; refresh and retry"
    end
    return { kind = "heading", rel = rel, line = row, old = htext }, nil
  end

  return { kind = "note", from = rel }, nil
end

local function open_preview(lines)
  local sbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[sbuf].buftype = "nofile"
  vim.bo[sbuf].bufhidden = "wipe"
  vim.bo[sbuf].swapfile = false
  vim.bo[sbuf].buflisted = false
  vim.bo[sbuf].modifiable = true
  local display = lines[1] and lines or { "(no changes)" }
  vim.api.nvim_buf_set_lines(sbuf, 0, -1, false, display)
  -- Lock after writing so the preview scratch buffer cannot be edited accidentally.
  vim.bo[sbuf].modifiable = false
  local height = math.max(3, math.min(#display, 12))
  local swin = vim.api.nvim_open_win(sbuf, false, { split = "below", height = height })
  pcall(vim.cmd, "redraw")
  return swin, sbuf
end

local function close_preview(swin, sbuf)
  if swin and vim.api.nvim_win_is_valid(swin) then
    pcall(vim.api.nvim_win_close, swin, true)
  end
  if sbuf and vim.api.nvim_buf_is_valid(sbuf) then
    pcall(vim.api.nvim_buf_delete, sbuf, { force = true })
  end
end

--- Interactive rename for the link target, heading line, or note under the cursor.
--- Shows the plan in a read-only scratch buffer (never the quickfix list) and asks
--- for confirmation before applying changes on disk.
---@param ctx table
function M.ui(ctx)
  if type(ctx) ~= "table" or not ctx.ix or not ctx.ix.ready then
    notify("index is not ready")
    return
  end
  local ix = ctx.ix
  local rel = ctx.rel
  if type(rel) ~= "string" or rel == "" or not ix.docs[rel] then
    notify("current buffer is not an indexed note")
    return
  end
  local buf = ctx.buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then
    notify("invalid buffer")
    return
  end

  local profile = ctx.profile or flavor.get(ix.flavor)
  local target, terr = cursor_target(ix, rel, buf, profile)
  if not target then
    notify(terr)
    return
  end

  local name_opts
  if target.kind == "note" then
    name_opts = {
      prompt = string.format("Rename note '%s' to: ", target.from),
      default = target.from,
    }
  else
    name_opts = {
      prompt = string.format("Rename heading '%s' to: ", target.old),
      default = target.old,
    }
  end

  vim.ui.input(name_opts, function(input)
    if input == nil then
      return
    end
    local req
    if target.kind == "note" then
      local clean, cerr = fsops.validate_name(input)
      if not clean then
        notify(cerr)
        return
      end
      req = { kind = "note", from = target.from, to = is_md(clean) and clean or (clean .. ".md") }
    else
      req = { kind = "heading", rel = target.rel, line = target.line, new = input }
    end

    local plan, perr = M.plan(ix, req)
    if not plan then
      notify(perr or "cannot plan rename")
      return
    end

    local unsaved = unsaved_notes(ix, plan)
    if unsaved[1] then
      notify("save these notes first: " .. table.concat(unsaved, ", "))
      return
    end

    local swin, sbuf = open_preview(M.describe(plan))
    local skipped = (type(plan.skipped) == "number" and plan.skipped > 0) and plan.skipped or 0
    local confirm_prompt = string.format(
      "Apply rename? This cannot be undone with u (%d file%s skipped). [y/N] ",
      skipped,
      skipped == 1 and "" or "s"
    )

    vim.ui.input({ prompt = confirm_prompt }, function(answer)
      close_preview(swin, sbuf)
      if not fsops.is_yes(answer) then
        notify("rename cancelled", vim.log.levels.INFO)
        return
      end

      local res = M.apply(ix, plan)
      if #res.failed > 0 then
        local parts = {}
        for _, item in ipairs(res.failed) do
          parts[#parts + 1] = (item[1] ~= "" and (item[1] .. ": ") or "") .. item[2]
        end
        notify(
          string.format(
            "rename failed for %d file%s (%d updated): %s",
            #res.failed,
            #res.failed == 1 and "" or "s",
            #res.done,
            table.concat(parts, "; ")
          ),
          vim.log.levels.ERROR
        )
        return
      end

      notify(
        string.format("renamed (%d file%s updated)", #res.done, #res.done == 1 and "" or "s"),
        vim.log.levels.INFO
      )
    end)
  end)
end

return M
