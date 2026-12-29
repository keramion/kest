-- In-memory index of one vault. Keys are paths below the root with "/"; nothing
-- is written to disk.
local flavor = require("rustim.notes.flavor")
local parse = require("rustim.notes.parse")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local uv = vim.uv

local M = {}

M.MAX_FILES = 20000
M.MAX_BYTES = 2 * 1024 * 1024

-- Indexing shares the main loop with the editor, so it yields after this long.
local SLICE_NS = 5 * 1000 * 1000

local Index = {}
Index.__index = Index

local function is_note(rel)
  return rel:sub(-3) == ".md"
end

local function name_key(rel)
  local name = vim.fs.basename(rel)
  return text.fold(is_note(name) and name:sub(1, -4) or name)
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

-- Forgets everything the maps know about `rel`, but keeps its disk state.
local function unmap(ix, rel)
  local doc = ix.docs[rel]
  if doc then
    for _, alias in ipairs(doc.props.aliases or {}) do
      map_drop(ix.by_alias, text.fold(alias), rel)
    end
  end
  if doc or ix.other[rel] then
    map_drop(ix.by_name, name_key(rel), rel)
  end
  ix.docs[rel], ix.other[rel], ix.dirty[rel] = nil, nil, nil
end

-- Skipped files are remembered so that reloading one does not count it twice.
local function skip(ix, rel)
  local counted = ix.oversized[rel]
  unmap(ix, rel)
  ix.stats[rel] = nil
  if not counted then
    ix.oversized[rel] = true
    ix.skipped = ix.skipped + 1
  end
end

local function unskip(ix, rel)
  if ix.oversized[rel] then
    ix.oversized[rel] = nil
    ix.skipped = ix.skipped - 1
  end
end

--- Index `lines` as the content of the note `rel`, replacing what was known.
---@param rel string
---@param lines string[]
---@param opts? { dirty?: boolean } dirty marks unsaved buffer text
function Index:set(rel, lines, opts)
  local doc = parse.document(lines, flavor.get(self.flavor))
  unmap(self, rel)
  unskip(self, rel)
  self.docs[rel] = doc
  self.dirty[rel] = opts and opts.dirty or nil
  map_add(self.by_name, name_key(rel), rel)
  for _, alias in ipairs(doc.props.aliases or {}) do
    map_add(self.by_alias, text.fold(alias), rel)
  end
end

--- Record a file that is linkable by name but never parsed.
---@param rel string
function Index:add_other(rel)
  self.other[rel] = true
  map_add(self.by_name, name_key(rel), rel)
end

---@param rel string
function Index:remove(rel)
  unmap(self, rel)
  unskip(self, rel)
  self.stats[rel] = nil
end

-- The path and stat of `rel` if it is a regular file that listing would report:
-- inside the root, outside skipped folders and reached without any symlink.
local function disk_file(root, rel)
  if vault.excluded(rel) or not vault.inside(root, rel) then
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

--- Bring `rel` up to date with the disk, discarding unsaved text.
---@param rel string
function Index:reload(rel)
  local path, st = disk_file(self.root, rel)
  if not path then
    return self:remove(rel)
  end

  if not is_note(rel) then
    self:add_other(rel)
  elseif st.size > M.MAX_BYTES then
    return skip(self, rel)
  else
    local lines = text.read(path, M.MAX_BYTES)
    if not lines then
      return self:remove(rel)
    end
    self:set(rel, lines)
  end
  self.stats[rel] = { mtime = st.mtime, size = st.size }
end

--- Index every file of the vault without blocking the editor, then call `cb(ix)`.
--- A build that is still running is cancelled first.
---@param cb fun(ix: table)
function Index:build(cb)
  self:close()
  -- A pending listing or an already queued callback cannot be withdrawn, so each
  -- of them checks that its build is still the current one.
  local job = {}
  self.job = job

  vault.list(self.root, function(md, other)
    if self.job ~= job then
      return
    end
    -- Notes come first, so the cap drops attachments before it drops notes.
    local rels = vim.list_extend(md, other)
    local last = math.min(#rels, M.MAX_FILES)
    self.skipped = self.skipped + #rels - last
    local i = 1
    job.timer = assert(uv.new_timer())

    local step
    step = vim.schedule_wrap(function()
      if self.job ~= job then
        return
      end
      local deadline = uv.hrtime() + SLICE_NS
      while i <= last and uv.hrtime() < deadline do
        -- Unsaved buffer text wins over the disk. One broken file must not end
        -- the chain, or `cb` would never fire.
        if not (self.dirty[rels[i]] or pcall(self.reload, self, rels[i])) then
          skip(self, rels[i])
        end
        i = i + 1
      end
      if i <= last then
        -- One-shot and re-armed, so slow slices cannot pile up in the queue.
        job.timer:start(1, 0, step)
      else
        self:close()
        self.ready = true
        cb(self)
      end
    end)
    job.timer:start(1, 0, step)
  end)
end

--- Stop a running build; its callback never fires.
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
    stats = {},
    dirty = {},
    oversized = {},
    skipped = 0,
    ready = false,
  }, Index)
end

return M
