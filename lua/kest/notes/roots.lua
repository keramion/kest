-- Canonical folder paths and the folders that are never a vault. Kept apart so
-- that both root detection (flavor) and path confinement (vault) can use it.
local platform = require("config.platform")

local uv = vim.uv
local M = {}

-- An absolute POSIX path with no doubled or trailing slash and no name starting
-- with a dot. Both normalizers below would return it unchanged, and they run
-- several times per file while indexing.
local function is_clean_posix(p)
  if platform.is_win or p:sub(1, 1) ~= "/" then
    return false
  end
  return p == "/" or (p:sub(-1) ~= "/" and not p:find("//", 1, true) and not p:find("/.", 1, true))
end

local function canon(p)
  if p == nil or p == "" then return nil end
  if is_clean_posix(p) then
    return p
  end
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

M.is_clean_posix = is_clean_posix
M.canon = canon

--- The canonical realpath of the folder `root`, or nil if it does not resolve.
---@param root string
---@return string|nil
function M.real(root)
  if type(root) ~= "string" or root == "" or root:find("%z") then return nil end
  return canon(uv.fs_realpath(root))
end

--- True if nothing below `root` may be indexed: `/`, `$HOME` or any folder
--- above it, or a root that does not resolve.
---@param root string
---@return boolean
function M.excluded(root)
  local real_root = M.real(root)
  if not real_root or platform.is_fs_root(real_root) then return true end
  for _, candidate in ipairs({ vim.env.HOME, uv.os_homedir() }) do
    if candidate and candidate ~= "" then
      local h = canon(uv.fs_realpath(candidate) or candidate)
      -- `under` for two canonical paths, where `real_root` has no trailing slash.
      if h and (h == real_root or vim.startswith(h, (real_root:gsub("/$", "")) .. "/")) then
        return true
      end
    end
  end
  return false
end

return M
