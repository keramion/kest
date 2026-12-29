-- Path confinement and local-buffer checks for rustim notes.
local flavor = require("rustim.notes.flavor")
local fsops = require("config.fsops")
local platform = require("config.platform")

local uv = vim.uv
local M = {}

local REMOTE_URI_PATTERN = "^%a[%w+.-]+://"
local DIR_MODE = tonumber("755", 8)
local FILE_MODE = tonumber("644", 8)

local function canon_real(p)
  if p == nil or p == "" then return nil end
  -- platform.canon delegates to vim.fs.normalize, which expands $VAR and leading ~.
  if p:find("$", 1, true) or p:sub(1, 1) == "~" then
    if platform.is_win then p = p:gsub("\\", "/"):lower() end
    if #p > 1 and not p:match("^%a:/$") then p = p:gsub("/+$", "") end
    return p
  end
  return platform.canon(p)
end

local function is_abs(p)
  if p:sub(1, 1) == "/" then return true end
  if platform.is_win and (p:match("^%a:[/\\]") or p:match("^[/\\][/\\]")) then
    return true
  end
  return false
end

--- Clean separators, drop "." segments, and reject ".." without expanding ~ or $VAR.
---@param p string
---@return string|nil
local function normalize_literal(p)
  local s = platform.is_win and p:gsub("\\", "/") or p
  local prefix = ""
  if platform.is_win then
    local drive = s:match("^(%a:/)")
    if drive then
      prefix = drive:lower()
      s = s:sub(4)
    elseif s:sub(1, 2) == "//" then
      prefix = "//"
      s = s:sub(3)
    end
  elseif s:sub(1, 1) == "/" then
    prefix = "/"
    s = s:sub(2)
  end

  local parts = {}
  for seg in s:gmatch("[^/]+") do
    if seg == ".." then
      return nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end

  local out = prefix .. table.concat(parts, "/")
  if platform.is_win then out = out:lower() end
  return out
end

local function under(path, root)
  if path == root then return true end
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  return vim.startswith(path, prefix)
end

local function real_root_of(root)
  if type(root) ~= "string" or root == "" or root:find("%z") then return nil end
  return canon_real(uv.fs_realpath(root))
end

--- Resolve `abs_path` to its realpath, or to the realpath of its nearest existing
--- ancestor plus the remaining segments. Refuses dangling symlinks and symlink loops.
--- Follows the `real` pattern from lua/config/trust.lua without expanding ~ or $VAR.
---@param abs_path string
---@param allow_existing_dotdot boolean
---@return string|nil
local function real(abs_path, allow_existing_dotdot)
  if type(abs_path) ~= "string" or abs_path == "" or abs_path:find("%z") then return nil end

  if allow_existing_dotdot then
    local rp = uv.fs_realpath(abs_path)
    if rp then return canon_real(rp) end
  end

  local cur = normalize_literal(abs_path)
  if not cur or cur == "" then return nil end

  local rp = uv.fs_realpath(cur)
  if rp then return canon_real(rp) end

  local tail = {}
  while cur do
    local crp = uv.fs_realpath(cur)
    if crp then
      local base = canon_real(crp)
      if not base then return nil end
      for i = #tail, 1, -1 do
        base = (base:sub(-1) == "/" and base or (base .. "/")) .. tail[i]
      end
      return canon_real(base)
    end
    -- Refuse unresolved links so a dangling or looping symlink can never smuggle a target in.
    local lst = uv.fs_lstat(cur)
    if lst and lst.type == "link" then return nil end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then break end
    tail[#tail + 1] = vim.fs.basename(cur)
    cur = parent
  end
  return nil
end

local function inside_real(real_root, path)
  if not real_root or type(path) ~= "string" or path == "" or path:find("%z") then return nil end
  local abs = is_abs(path) and path or ((real_root:sub(-1) == "/" and real_root or (real_root .. "/")) .. path)
  local resolved = real(abs, false)
  if not resolved or not under(resolved, real_root) then return nil end
  return resolved
end

local function has_dot_component(rel)
  for part in rel:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then return true end
  end
  return false
end

--- Return the resolved realpath of `path` if it stays inside `root`, else nil.
--- Relative paths are resolved against `root`. Rejects "..", dangling symlinks,
--- symlink loops, and anything resolving outside `root`.
---@param root string
---@param path string
---@return string|nil
function M.inside(root, path)
  return inside_real(real_root_of(root), path)
end

--- Validate a vault-relative write target and return its resolved realpath.
--- Requires a safe relative name, a `.md` extension, no dot-prefixed component
--- below `root` (checked both before and after symlink resolution), and `inside`.
---@param root string
---@param rel string
---@return string|nil, string|nil
function M.writable(root, rel)
  if type(rel) == "string" and platform.is_win then
    rel = rel:gsub("\\", "/")
  end
  local clean, err = fsops.validate_name(rel)
  if not clean then return nil, err end
  if has_dot_component(clean) then
    return nil, "hidden paths are not writable"
  end
  if clean:sub(-3) ~= ".md" then
    return nil, "only .md files are writable"
  end

  local real_root = real_root_of(root)
  if not real_root then return nil, "vault root does not exist" end
  local resolved = inside_real(real_root, clean)
  if not resolved then return nil, "path is outside vault" end

  local prefix = real_root:sub(-1) == "/" and real_root or (real_root .. "/")
  if not vim.startswith(resolved, prefix) then
    return nil, "path is outside vault"
  end
  -- Re-check the resolved relative path so symlinks cannot redirect writes into
  -- hidden directories (e.g. .obsidian) or non-Markdown files.
  local resolved_rel = resolved:sub(#prefix + 1)
  if has_dot_component(resolved_rel) then
    return nil, "hidden paths are not writable"
  end
  if resolved_rel:sub(-3) ~= ".md" then
    return nil, "only .md files are writable"
  end
  return resolved, nil
end

--- Return the resolved local path of `buf`, or nil unless `buf` is a plain local file.
---@param buf integer|nil
---@return string|nil
function M.local_path(buf)
  buf = buf or 0
  if not vim.api.nvim_buf_is_valid(buf) then return nil end
  if vim.bo[buf].buftype ~= "" then return nil end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or name:match(REMOTE_URI_PATTERN) then return nil end
  if vim.b[buf].rustim_remote_uri ~= nil then return nil end

  local abs = is_abs(name) and name or ((canon_real(uv.cwd()) or "/") .. "/" .. name)
  local resolved = real(abs, true)
  if not resolved then return nil end

  for _, kind in ipairs({ "run", "state" }) do
    local base = vim.fn.stdpath(kind)
    if base and base ~= "" then
      local mdir = real(base .. "/rustim-remote", true)
      if mdir and under(resolved, mdir) then return nil end
    end
  end
  return resolved
end

--- Return the realpath root and detected flavor for `path`, or nil without a marker.
---@param path string|nil
---@return { root: string, flavor: string }|nil
function M.root_for(path)
  if type(path) ~= "string" or path == "" then return nil end
  local name, root = flavor.detect(path)
  if not root then return nil end
  local real_root = real_root_of(root)
  if not real_root then return nil end
  return { root = real_root, flavor = name }
end

local function ensure_dirs(real_root, dir)
  if dir == real_root then return true, nil end
  local prefix = real_root:sub(-1) == "/" and real_root or (real_root .. "/")
  if not vim.startswith(dir, prefix) then
    return false, "path is outside vault"
  end
  local cur = real_root
  for seg in dir:sub(#prefix + 1):gmatch("[^/]+") do
    cur = (cur:sub(-1) == "/" and cur or (cur .. "/")) .. seg
    -- Use lstat so a symlink swapped in after writable() is refused instead of followed.
    local lst = uv.fs_lstat(cur)
    if not lst then
      local ok, err, name = uv.fs_mkdir(cur, DIR_MODE)
      if not ok then
        if name ~= "EEXIST" then return false, err end
        lst = uv.fs_lstat(cur)
        if not lst or lst.type ~= "directory" then
          return false, "parent path is not a directory: " .. cur
        end
      end
    elseif lst.type ~= "directory" then
      return false, "parent path is not a directory: " .. cur
    end
  end
  return true, nil
end

--- Create a new Markdown file inside `root`, creating missing parent folders.
--- Refuses overwrites atomically by opening with "wx".
---@param root string
---@param rel string
---@param text string
---@return boolean, string|nil
function M.write_new(root, rel, text)
  if type(text) ~= "string" then
    return false, "content must be a string"
  end
  local path, werr = M.writable(root, rel)
  if not path then return false, werr end
  local real_root = real_root_of(root)
  if not real_root then return false, "vault root does not exist" end

  local dok, derr = ensure_dirs(real_root, vim.fs.dirname(path))
  if not dok then return false, derr end

  -- "wx" creates exclusively so an existing file can never be overwritten.
  local fd, oerr = uv.fs_open(path, "wx", FILE_MODE)
  if not fd then return false, oerr end

  local offset = 0
  while offset < #text do
    local n, err = uv.fs_write(fd, text:sub(offset + 1), offset)
    if not n or n <= 0 then
      uv.fs_close(fd)
      uv.fs_unlink(path)
      return false, err or "short write"
    end
    offset = offset + n
  end

  local closed, cerr = uv.fs_close(fd)
  if not closed then return false, cerr end
  return true, nil
end

--- Read notes configuration from `vim.g.rustim_notes` and `RUSTIM_NOTES_VAULT`.
---@return { enabled: boolean, vault: string|nil }
function M.configured()
  local raw = vim.g.rustim_notes
  if raw == false then
    return { enabled = false, vault = nil }
  end
  local cfg = type(raw) == "table" and raw or {}
  local env_vault = vim.env.RUSTIM_NOTES_VAULT
  -- An explicitly set env override wins even when it points to a missing folder.
  local candidate = (env_vault ~= nil and env_vault ~= "") and env_vault or cfg.vault
  local vault = nil
  if type(candidate) == "string" and candidate ~= "" then
    -- Not `vim.fn.expand`, which hands a backtick string to the shell.
    local expanded = vim.fs.normalize(candidate)
    if expanded ~= "" and not expanded:find("[%z\n]") and vim.fn.isdirectory(expanded) == 1 then
      vault = real_root_of(expanded)
    end
  end
  return { enabled = true, vault = vault }
end

return M
