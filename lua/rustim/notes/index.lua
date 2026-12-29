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
    -- Remembered so that reloading the same file again does not count it twice.
    local counted = self.oversized[rel]
    unmap(self, rel)
    self.stats[rel] = nil
    if not counted then
      self.oversized[rel] = true
      self.skipped = self.skipped + 1
    end
    return
  else
    local lines = text.read(path, M.MAX_BYTES)
    if not lines then
      return self:remove(rel)
    end
    self:set(rel, lines)
  end
  self.stats[rel] = { mtime = st.mtime, size = st.size }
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
