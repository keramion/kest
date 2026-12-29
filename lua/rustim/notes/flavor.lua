-- Flavor profiles, root detection, and GitHub-style heading anchors for rustim notes.
local platform = require("config.platform")
local text = require("rustim.notes.text")

local uv = vim.uv
local M = {}

local GFM_MARKERS = { ".git", ".jj", ".github" }

local BYTE_SPACE = 32
local BYTE_HYPHEN = 45
local BYTE_0 = 48
local BYTE_9 = 57
local BYTE_UNDERSCORE = 95
local BYTE_A = 97
local BYTE_Z = 122

M.profiles = {
  obsidian = {
    name = "obsidian",
    wikilinks = true,
    tags = true,
    mark = true,
    comments = true,
    block_ids = true,
    emoji = false,
    hard_breaks = true,
    callouts = "all",
  },
  gfm = {
    name = "gfm",
    wikilinks = false,
    tags = false,
    mark = false,
    comments = false,
    block_ids = false,
    emoji = true,
    hard_breaks = false,
    callouts = "github",
  },
}

--- Return the named flavor profile, defaulting to gfm for unknown names.
---@param name string|nil
---@return table
function M.get(name)
  return M.profiles[name] or M.profiles.gfm
end

--- Convert heading text into a GitHub anchor slug.
---@param s string
---@return string
function M.slug(s)
  local folded = text.fold(s)
  local pos = vim.str_utf_pos(folded)
  local out = {}
  local len = #folded

  for i = 1, #pos do
    local start_idx = pos[i]
    local end_idx = pos[i + 1] and (pos[i + 1] - 1) or len
    local ch = folded:sub(start_idx, end_idx)
    local b = ch:byte(1)

    if b < 128 then
      if (b >= BYTE_A and b <= BYTE_Z)
        or (b >= BYTE_0 and b <= BYTE_9)
        or b == BYTE_HYPHEN
        or b == BYTE_UNDERSCORE
      then
        out[#out + 1] = ch
      elseif b == BYTE_SPACE then
        -- Spaces stay one-for-one so removed punctuation between spaces yields "--".
        out[#out + 1] = "-"
      end
    else
      -- charclass 0 is blank, 1 is punctuation, and 3 is emoji; other Unicode characters are kept.
      local cls = vim.fn.charclass(ch)
      if cls ~= 0 and cls ~= 1 and cls ~= 3 then
        out[#out + 1] = ch
      end
    end
  end

  return table.concat(out)
end

local function canon_literal(p)
  if p == nil or p == "" then return nil end
  -- platform.canon delegates to vim.fs.normalize, which expands leading ~ even with expand_env = false.
  if p:sub(1, 1) ~= "~" then
    p = vim.fs.normalize(p, { win = platform.is_win, expand_env = false })
  elseif platform.is_win then
    p = p:gsub("\\", "/")
  end
  if platform.is_win then p = p:lower() end
  if #p > 1 and not p:match("^%a:/$") then p = p:gsub("/+$", "") end
  return p
end

local function add_home(homes, candidate)
  if candidate and candidate ~= "" then
    local canon = canon_literal(uv.fs_realpath(candidate) or candidate)
    if canon then homes[canon] = true end
  end
end

local function home_roots()
  local homes = {}
  -- Check both env HOME and os_homedir so overridden environments and real homes are both rejected.
  add_home(homes, vim.env.HOME)
  add_home(homes, uv.os_homedir())
  return homes
end

local function is_excluded_root(canon_dir, homes)
  return not canon_dir or platform.is_fs_root(canon_dir) or homes[canon_dir] == true
end

local function start_dir(path)
  if type(path) ~= "string" or path == "" then return nil end
  local cur = canon_literal(path)
  -- Walk up to the first existing ancestor so symlinks resolve even for unsaved files in new subfolders.
  while cur and cur ~= "" do
    local real = uv.fs_realpath(cur)
    if real then
      local st = uv.fs_stat(real)
      if st and st.type == "directory" then
        return canon_literal(real)
      end
      return canon_literal(vim.fs.dirname(real))
    end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then break end
    cur = parent
  end
  return nil
end

local function has_any_marker(dir, markers)
  for _, marker in ipairs(markers) do
    -- fs_stat accepts files as well as directories because git worktrees store .git as a file.
    if uv.fs_stat(dir .. "/" .. marker) then
      return true
    end
  end
  return false
end

--- Walk up from `path`'s folder to detect the note flavor and canonical root.
--- Returns ("obsidian", root) for .obsidian, ("gfm", root) for .git/.jj/.github,
--- preferring .obsidian when both exist in the same folder, or ("gfm", nil).
---@param path string|nil
---@return string, string|nil
function M.detect(path)
  local cur = start_dir(path)
  local homes = home_roots()
  while cur and not is_excluded_root(cur, homes) do
    if uv.fs_stat(cur .. "/.obsidian") then
      return "obsidian", cur
    end
    if has_any_marker(cur, GFM_MARKERS) then
      return "gfm", cur
    end
    local parent = canon_literal(vim.fs.dirname(cur))
    if not parent or parent == cur then break end
    cur = parent
  end
  return "gfm", nil
end

return M
