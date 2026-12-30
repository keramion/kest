-- In-memory index of one vault. Keys are paths below the root with "/"; nothing
-- is written to disk.
local flavor = require("rustim.notes.flavor")
local inline = require("rustim.notes.inline")
local parse = require("rustim.notes.parse")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local uv = vim.uv

local M = {}

M.MAX_FILES = 20000
M.MAX_BYTES = 2 * 1024 * 1024

-- Indexing shares the main loop with the editor, so it yields after this long.
-- Kept well below the 8 ms responsiveness budget to leave room for the final
-- file in a slice, event dispatch, and Lua garbage collection pauses.
local SLICE_NS = 3 * 1000 * 1000

local Index = {}
Index.__index = Index

local function is_note(rel)
  return rel:sub(-3) == ".md"
end

local function base_stem(rel)
  local name = vim.fs.basename(rel)
  return is_note(name) and name:sub(1, -4) or name
end

local function name_key(rel)
  return text.fold(base_stem(rel))
end

-- Chunked sorted array of note completion entries ordered by (fold_label, label).
-- Keeping chunks bounded avoids O(n^2) array shifts when indexing large vaults
-- while letting `complete` emit all notes in order with no per-keystroke sort.
local CHUNK_MAX = 256
local CHUNK_HALF = 128

local function note_less(a, b)
  if a.fold_label ~= b.fold_label then
    return a.fold_label < b.fold_label
  end
  return a.label < b.label
end

local function set_entry_presentation(entry, ambiguous)
  if ambiguous then
    entry.label = entry.rel
    entry.fold_label = entry.fold_rel
    entry.detail = nil
  else
    entry.label = entry.stem
    entry.fold_label = entry.fold_stem
    entry.detail = entry.rel ~= entry.stem .. ".md" and entry.rel or nil
  end
end

local function find_chunk(chunks, entry)
  local low, high = 1, #chunks
  while low < high do
    local mid = math.floor((low + high) / 2)
    local chunk = chunks[mid]
    if note_less(chunk[#chunk], entry) then
      low = mid + 1
    else
      high = mid
    end
  end
  return low
end

local function chunks_insert(chunks, entry)
  if #chunks == 0 then
    chunks[1] = { entry }
    return
  end
  local ci = find_chunk(chunks, entry)
  local chunk = chunks[ci]
  local low, high = 1, #chunk + 1
  while low < high do
    local mid = math.floor((low + high) / 2)
    if note_less(chunk[mid], entry) then
      low = mid + 1
    else
      high = mid
    end
  end
  table.insert(chunk, low, entry)
  if #chunk > CHUNK_MAX then
    local right = {}
    local n = 0
    for i = CHUNK_HALF + 1, #chunk do
      n = n + 1
      right[n] = chunk[i]
      chunk[i] = nil
    end
    table.insert(chunks, ci + 1, right)
  end
end

local function chunks_remove(chunks, entry)
  if #chunks == 0 then
    return
  end
  local ci = find_chunk(chunks, entry)
  local chunk = chunks[ci]
  local low, high = 1, #chunk
  while low < high do
    local mid = math.floor((low + high) / 2)
    if note_less(chunk[mid], entry) then
      low = mid + 1
    else
      high = mid
    end
  end
  if chunk[low] ~= entry then
    return
  end
  table.remove(chunk, low)
  if #chunk == 0 then
    table.remove(chunks, ci)
  end
end

-- When a name key crosses between 1 and 2 owners, only the single existing note
-- changes between stem and rel presentation, so keeping `note_chunks` sorted is O(1) entries.
local function refresh_sibling(ix, key, ambiguous)
  local list = ix.by_name[key]
  if not list or #list ~= 1 then
    return
  end
  local sole = ix.note_entries[list[1]]
  if not sole then
    return
  end
  chunks_remove(ix.note_chunks, sole)
  set_entry_presentation(sole, ambiguous)
  chunks_insert(ix.note_chunks, sole)
end

-- Lists stay sorted and free of repeats, so lookups do not depend on the order
-- in which files were indexed. Insertion is binary because names such as
-- "index" can be shared by thousands of files.
local function map_add(map, key, rel)
  local list = map[key]
  if not list then
    map[key] = { rel }
    return
  end
  local low, high = 1, #list + 1
  while low < high do
    local mid = math.floor((low + high) / 2)
    if list[mid] < rel then
      low = mid + 1
    else
      high = mid
    end
  end
  if list[low] ~= rel then
    table.insert(list, low, rel)
  end
end

local function map_drop(map, key, rel)
  local list = map[key]
  if not list then
    return
  end
  for i, entry in ipairs(list) do
    if entry == rel then
      table.remove(list, i)
      break
    end
  end
  if not list[1] then
    map[key] = nil
  end
end

-- `unindexed` counts what a rename would leave untouched without knowing its
-- content: files that could not be read and symlinks that lead out of the vault.
local function set_unreadable(ix, rel, unreadable)
  if (ix.unreadable[rel] or false) == unreadable then
    return
  end
  ix.unreadable[rel] = unreadable or nil
  ix.unindexed = ix.unindexed + (unreadable and 1 or -1)
end

-- Forgets everything the maps know about `rel`, but keeps its disk state.
local function unmap(ix, rel)
  set_unreadable(ix, rel, false)
  local doc = ix.docs[rel]
  local was_other = ix.other[rel]
  if doc then
    for _, alias in ipairs(doc.props.aliases or {}) do
      map_drop(ix.by_alias, text.fold(alias), rel)
    end
    local entry = ix.note_entries[rel]
    if entry then
      chunks_remove(ix.note_chunks, entry)
      ix.note_entries[rel] = nil
    end
  end
  if doc or was_other then
    local key = name_key(rel)
    map_drop(ix.by_name, key, rel)
    refresh_sibling(ix, key, false)
  end
  ix.docs[rel], ix.other[rel], ix.dirty[rel] = nil, nil, nil
end

-- Skipped files are remembered so that reloading one does not count it twice.
local function skip(ix, rel)
  local counted = ix.oversized[rel] or ix.long_lines[rel]
  unmap(ix, rel)
  ix.stats[rel] = nil
  ix.long_lines[rel] = nil
  if not counted then
    ix.skipped = ix.skipped + 1
  end
  ix.oversized[rel] = true
end

local function unskip(ix, rel)
  if ix.oversized[rel] then
    ix.oversized[rel] = nil
    ix.skipped = ix.skipped - 1
  elseif ix.long_lines[rel] then
    ix.long_lines[rel] = nil
    ix.skipped = ix.skipped - 1
  end
end

local function has_long_line(lines)
  local max_line = inline.MAX_LINE
  for i = 1, #lines do
    if #lines[i] > max_line then
      return true
    end
  end
  return false
end

--- Index `lines` as the content of the note `rel`, replacing what was known.
---@param rel string
---@param lines string[]
---@param opts? { dirty?: boolean } dirty marks unsaved buffer text
function Index:set(rel, lines, opts)
  local doc = parse.document(lines, flavor.get(self.flavor))
  unmap(self, rel)
  unskip(self, rel)
  if has_long_line(lines) then
    self.long_lines[rel] = true
    self.skipped = self.skipped + 1
  end
  self.docs[rel] = doc
  self.dirty[rel] = opts and opts.dirty or nil
  local stem = base_stem(rel)
  local fold_stem = text.fold(stem)
  refresh_sibling(self, fold_stem, true)
  map_add(self.by_name, fold_stem, rel)
  local entry = {
    rel = rel,
    stem = stem,
    fold_stem = fold_stem,
    fold_rel = text.fold(rel),
  }
  set_entry_presentation(entry, #self.by_name[fold_stem] > 1)
  self.note_entries[rel] = entry
  chunks_insert(self.note_chunks, entry)
  for _, alias in ipairs(doc.props.aliases or {}) do
    map_add(self.by_alias, text.fold(alias), rel)
  end
end

--- Record a file that is linkable by name but never parsed.
---@param rel string
function Index:add_other(rel)
  if self.other[rel] then
    return
  end
  local key = name_key(rel)
  if not self.docs[rel] then
    refresh_sibling(self, key, true)
  end
  self.other[rel] = true
  map_add(self.by_name, key, rel)
end

---@param rel string
function Index:remove(rel)
  unmap(self, rel)
  unskip(self, rel)
  self.stats[rel] = nil
end

-- The path and stat of `rel` if it is a regular file that listing would report:
-- inside an indexable root, outside skipped folders and reached without any
-- symlink. `root_checked` skips repeating the root-level exclusion check within
-- a single build/refresh pass; every per-file check still runs.
local function disk_file(root, rel, root_checked)
  if (not root_checked and vault.excluded_root(root)) or vault.excluded(rel) or not vault.inside(root, rel) then
    return nil
  end
  local path, st = root, nil
  for part in rel:gmatch("[^/]+") do
    path = path .. "/" .. part
    st = uv.fs_lstat(path)
    if not st or st.type == "link" then
      return nil
    end
  end
  if st and st.type == "file" then
    return path, st
  end
end

local function reload_file(ix, rel, root_checked)
  local path, st = disk_file(ix.root, rel, root_checked)
  if not path then
    return ix:remove(rel)
  end

  if not is_note(rel) then
    ix:add_other(rel)
  elseif st.size > M.MAX_BYTES then
    return skip(ix, rel)
  else
    local lines = text.read(path, M.MAX_BYTES)
    if not lines then
      ix:remove(rel)
      return set_unreadable(ix, rel, true)
    end
    ix:set(rel, lines)
  end
  ix.stats[rel] = { mtime = st.mtime, size = st.size }
end

--- Bring `rel` up to date with the disk, discarding unsaved text.
---@param rel string
function Index:reload(rel)
  reload_file(self, rel, false)
end

-- Files beyond the cap are only counted, so each listing replaces the last count
-- instead of adding to it.
local function set_overflow(ix, count)
  ix.skipped = ix.skipped - ix.overflow + count
  ix.overflow = count
end

-- Splits a listing at the cap. Notes come first, so the cap drops attachments
-- before it drops notes.
local function capped(md, other)
  local rels = vim.list_extend(md, other)
  return vim.list_slice(rels, 1, M.MAX_FILES), vim.list_slice(rels, M.MAX_FILES + 1)
end

-- One broken file must not end the chain of slices, or no callback would fire.
-- Use the fast path only when `ix.reload` has not been replaced on the instance.
local function index_file(ix, rel, root_checked)
  local ok
  if root_checked and ix.reload == Index.reload then
    ok = pcall(reload_file, ix, rel, true)
  else
    ok = pcall(ix.reload, ix, rel)
  end
  if not ok then
    skip(ix, rel)
  end
end

-- The listing reports no symlinks, so whatever is reachable only through one is
-- invisible to it. The returned function walks the folders until `deadline` and
-- gives the number of notes and folders behind such links once it is done. A
-- folder that cannot be opened counts too.
local function link_scan(root)
  local dirs, dir, handle, count = { "" }, nil, nil, 0

  local function refused(rel)
    local target = uv.fs_realpath(root .. "/" .. rel)
    local st = target and uv.fs_stat(target)
    if not st then
      return false
    end
    if st.type == "directory" then
      return not vault.excluded(rel .. "/") and not vault.inside(root, rel)
    end
    return is_note(rel) and not vault.inside(root, rel)
  end

  return function(deadline)
    repeat
      if handle then
        local name, kind = uv.fs_scandir_next(handle)
        if not name then
          handle = nil
        else
          local rel = dir .. name
          if not kind or kind == "unknown" then
            local st = uv.fs_lstat(root .. "/" .. rel)
            kind = st and st.type
          end
          if kind == "directory" and not vault.excluded(rel .. "/") then
            dirs[#dirs + 1] = rel .. "/"
          elseif kind == "link" and refused(rel) then
            count = count + 1
          end
        end
      else
        dir = table.remove(dirs)
        if not dir then
          return count
        end
        handle = uv.fs_scandir(root .. "/" .. dir)
        if not handle then
          count = count + 1
        end
      end
    until uv.hrtime() >= deadline
  end
end

-- Lists the vault, asks `plan` which files to work on and passes them to `visit`
-- in slices. A job that is still running is cancelled first.
local function run(ix, callbacks, full, plan, visit)
  ix:close()
  -- A pending listing or an already queued callback cannot be withdrawn, so each
  -- of them checks that its job is still the current one.
  local job = { callbacks = callbacks }
  ix.job = job

  vault.list(ix.root, function(md, other, partial)
    if ix.job ~= job then
      return
    end
    -- Root exclusion cannot vary across files of one listing; check it once per pass.
    local root_ok = not vault.excluded_root(ix.root)
    local rels = root_ok and plan(md, other, partial) or {}
    local scan = root_ok and link_scan(ix.root)
    local links
    local i = 1
    job.timer = assert(uv.new_timer())

    local step
    step = vim.schedule_wrap(function()
      if ix.job ~= job then
        return
      end
      local deadline = uv.hrtime() + SLICE_NS
      while i <= #rels and uv.hrtime() < deadline do
        visit(rels[i], root_ok)
        i = i + 1
      end
      if i > #rels and scan then
        links = scan(deadline)
        if links then
          ix.unindexed = ix.unindexed - ix.links + links
          ix.links = links
          scan = nil
        end
      end
      if i <= #rels or scan then
        -- Zero delay returns control to the loop so input and other timers run
        -- first, without sleeping between slices.
        job.timer:start(0, 0, step)
      else
        ix:close()
        ix.ready = true
        if full then
          ix.rebuild = false
        end
        for _, cb in ipairs(job.callbacks) do
          cb(ix)
        end
      end
    end)
    job.timer:start(0, 0, step)
  end)
end

local function unchanged(ix, rel)
  local old = ix.stats[rel]
  if not old then
    return false
  end
  local st = uv.fs_lstat(ix.root .. "/" .. rel)
  return st ~= nil
    and st.type == "file"
    and st.size == old.size
    and st.mtime.sec == old.mtime.sec
    and st.mtime.nsec == old.mtime.nsec
end

-- Brings the index in line with a new listing. A `full` pass reads every file
-- again, the other one only those whose size or mtime changed.
local function sync(ix, callbacks, full)
  -- Only what was known before the listing started can be called gone: a file
  -- saved while it runs may be missing from it.
  local known = vim.tbl_extend("force", {}, ix.docs, ix.other, ix.oversized, ix.unreadable)
  local gone = {}

  run(ix, callbacks, full, function(md, other, partial)
    local rels, over = capped(md, other)
    ix.partial_listing = partial and true or false
    if partial and not full then
      set_overflow(ix, math.max(ix.overflow, #over))
    else
      set_overflow(ix, #over)
    end
    for _, rel in ipairs(rels) do
      known[rel] = nil
    end
    for rel in pairs(known) do
      -- After a partial listing, what was not listed may still exist, so nothing
      -- is forgotten unseen. A full pass still has to look at it on disk.
      if not partial then
        gone[rel] = true
        rels[#rels + 1] = rel
      elseif full then
        rels[#rels + 1] = rel
      end
    end
    return rels
  end, function(rel, root_ok)
    -- Unsaved buffer text wins over the disk.
    if ix.dirty[rel] then
      return
    end
    if gone[rel] then
      ix:remove(rel)
    elseif full or not unchanged(ix, rel) then
      index_file(ix, rel, root_ok)
    end
  end)
end

--- Index every file of the vault without blocking the editor, then call `cb(ix)`.
--- Files that are gone are dropped. A build or refresh that is still running is
--- cancelled first.
---@param cb fun(ix: table)
function Index:build(cb)
  -- Stays set until a full pass ends, so that nothing can cut it short.
  self.rebuild = true
  sync(self, { cb }, true)
end

--- List the vault again and bring the index up to date without re-reading
--- unchanged files or touching unsaved text, then call `cb(ix)`. A build or
--- refresh that is still running is taken over, and its callback fires too.
--- While a build is unfinished, every file is read again, because size and mtime
--- say nothing about whether it was parsed under the current flavor.
---@param cb fun(ix: table)
function Index:refresh(cb)
  local callbacks = vim.list_extend({}, self.job and self.job.callbacks or {})
  callbacks[#callbacks + 1] = cb
  sync(self, callbacks, self.rebuild)
end

--- Stop a running build or refresh; its callbacks never fire.
function Index:close()
  local job = self.job
  self.job = nil
  if job and job.timer then
    job.timer:stop()
    job.timer:close()
  end
end

--- An empty index for the vault at `root`, a real path.
---@param root string
---@param flavor_name string
function M.new(root, flavor_name)
  return setmetatable({
    root = root,
    flavor = flavor_name,
    docs = {},
    other = {},
    by_name = {},
    by_alias = {},
    note_entries = {},
    note_chunks = {},
    stats = {},
    dirty = {},
    oversized = {},
    long_lines = {},
    skipped = 0,
    overflow = 0,
    partial_listing = false,
    unindexed = 0,
    unreadable = {},
    links = 0,
    rebuild = false,
    ready = false,
  }, Index)
end

return M
