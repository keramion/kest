-- Path confinement and local-buffer checks for rustim notes.
local flavor = require("rustim.notes.flavor")
local fsops = require("config.fsops")
local platform = require("config.platform")
local roots = require("rustim.notes.roots")
local text = require("rustim.notes.text")

local uv = vim.uv
local M = {}

local is_clean_posix, canon_real, real_root_of = roots.is_clean_posix, roots.canon, roots.real

local REMOTE_URI_PATTERN = "^%a[%w+.-]+://"
local DIR_MODE = tonumber("755", 8)
local FILE_MODE = tonumber("644", 8)
local EXCLUDED_DIRS = { ".git", ".jj", ".obsidian", ".trash", "node_modules", "target" }
local EXCLUDED_DIR_SET = {}
for _, name in ipairs(EXCLUDED_DIRS) do
  EXCLUDED_DIR_SET[name] = true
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
  if is_clean_posix(p) then
    return p
  end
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

--- True if any component of `rel` is hidden.
---@param rel string
---@return boolean
function M.has_dot_component(rel)
  for part in rel:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then return true end
  end
  return false
end

--- The path that leads from the note `from_rel` to the file `to_rel`, both
--- relative to the root. The file name is always kept, even when a folder on the
--- way is called the same.
---@param from_rel string|nil
---@param to_rel string
---@return string
function M.relative(from_rel, to_rel)
  local from = {}
  if from_rel and from_rel ~= "" then
    for seg in vim.fs.dirname(from_rel):gmatch("[^/]+") do
      if seg ~= "." then from[#from + 1] = seg end
    end
  end
  local to = vim.split(to_rel, "/", { plain = true, trimempty = true })
  local common = 0
  while common < #from and common < #to - 1 and from[common + 1] == to[common + 1] do
    common = common + 1
  end
  local out = {}
  for _ = common + 1, #from do
    out[#out + 1] = ".."
  end
  vim.list_extend(out, to, common + 1)
  return table.concat(out, "/")
end

-- GitHub keeps community documents in a top-level `.github/`, and a rename has
-- to be able to update their links, so that one hidden folder may be written.
local function is_hidden_target(rel)
  return M.has_dot_component((rel:gsub("^%.github/", "")))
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
--- below `root` except a top-level `.github/` (checked both before and after
--- symlink resolution), and `inside`.
---@param root string
---@param rel string
---@return string|nil, string|nil
function M.writable(root, rel)
  if type(rel) == "string" and platform.is_win then
    rel = rel:gsub("\\", "/")
  end
  local clean, err = fsops.validate_name(rel)
  if not clean then return nil, err end
  if is_hidden_target(clean) then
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
  if is_hidden_target(resolved_rel) then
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

--- Show the file at `path` in the current window. `:buffer` is used because only
--- a command makes Neovim handle a swap file left by another editor; `bufload`
--- and the API do not. False if the file was not opened.
---@param path string
---@return boolean
function M.show(path)
  -- bufadd avoids ex command-line expansion of %, #, and backticks in note paths.
  local buf = vim.fn.bufadd(path)
  vim.bo[buf].buflisted = true
  local ok, err = pcall(vim.cmd.buffer, { count = buf })
  if vim.api.nvim_get_current_buf() == buf and vim.api.nvim_buf_is_loaded(buf) then
    return true
  end
  if not vim.api.nvim_buf_is_loaded(buf) then
    vim.bo[buf].buflisted = false
  end
  -- Choosing "abort" at the swap file question is not an error to report.
  if not ok and not tostring(err):find("Keyboard interrupt", 1, true) then
    vim.notify("notes: cannot open " .. path .. ": " .. tostring(err), vim.log.levels.ERROR)
  end
  return false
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

--- Create the missing folders of `dir` below `real_root`. Returns those it made,
--- outermost first, so a caller can take them back; on failure none are left.
---@param real_root string
---@param dir string
---@return string[]|nil, string|nil
function M.ensure_dirs(real_root, dir)
  if dir == real_root then return {}, nil end
  local prefix = real_root:sub(-1) == "/" and real_root or (real_root .. "/")
  if not vim.startswith(dir, prefix) then
    return nil, "path is outside vault"
  end
  local created = {}
  local function refuse(err)
    for i = #created, 1, -1 do
      uv.fs_rmdir(created[i])
    end
    return nil, err
  end
  local cur = real_root
  for seg in dir:sub(#prefix + 1):gmatch("[^/]+") do
    cur = (cur:sub(-1) == "/" and cur or (cur .. "/")) .. seg
    -- Use lstat so a symlink swapped in after writable() is refused instead of followed.
    local lst = uv.fs_lstat(cur)
    if not lst then
      local ok, err, name = uv.fs_mkdir(cur, DIR_MODE)
      if ok then
        created[#created + 1] = cur
      elseif name ~= "EEXIST" then
        return refuse(err)
      else
        lst = uv.fs_lstat(cur)
        if not lst or lst.type ~= "directory" then
          return refuse("parent path is not a directory: " .. cur)
        end
      end
    elseif lst.type ~= "directory" then
      return refuse("parent path is not a directory: " .. cur)
    end
  end
  return created, nil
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

  local made, derr = M.ensure_dirs(real_root, vim.fs.dirname(path))
  if not made then return false, derr end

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

--- True if `rel` lies in a folder that listing skips, so that no other way into
--- the index picks up its files.
---@param rel string
---@return boolean
function M.excluded(rel)
  for dir in rel:gmatch("([^/]+)/") do
    if EXCLUDED_DIR_SET[dir] or dir:sub(1, 2) == "._" then return true end
  end
  return vim.fs.basename(rel):sub(1, 2) == "._"
end

M.excluded_root = roots.excluded

local function split_and_sort(rels)
  local md, other = {}, {}
  for _, rel in ipairs(rels) do
    if not M.excluded(rel) then
      if rel:sub(-3) == ".md" then
        md[#md + 1] = rel
      else
        other[#other + 1] = rel
      end
    end
  end
  table.sort(md)
  table.sort(other)
  return md, other
end

local function split_nul(data)
  local out = {}
  if not data or data == "" then return out end
  local i = 1
  local len = #data
  while i <= len do
    local z = data:find("\0", i, true)
    local stop = z and (z - 1) or len
    if stop >= i then
      local rel = data:sub(i, stop)
      if platform.is_win then rel = rel:gsub("\\", "/") end
      if rel:sub(1, 2) == "./" then rel = rel:sub(3) end
      if rel ~= "" then
        out[#out + 1] = rel
      end
    end
    if not z then break end
    i = z + 1
  end
  return out
end

local function list_with_fs_dir(real_root, cb)
  local rels = {}
  local opts = {
    depth = math.huge,
    follow = false,
    skip = function(dir_name)
      local base = vim.fs.basename(dir_name)
      return not EXCLUDED_DIR_SET[base] and base:sub(1, 2) ~= "._"
    end,
  }
  for name, typ in vim.fs.dir(real_root, opts) do
    local is_file = typ == "file"
    if not is_file and typ == nil then
      local lst = uv.fs_lstat(real_root .. "/" .. name)
      is_file = lst ~= nil and lst.type == "file"
    end
    if is_file and vim.fs.basename(name):sub(1, 2) ~= "._" then
      if platform.is_win then name = name:gsub("\\", "/") end
      rels[#rels + 1] = name
    end
  end
  local md, other = split_and_sort(rels)
  -- Deliver asynchronously on the main loop to match the rg backend.
  vim.schedule(function()
    cb(md, other, false)
  end)
end

--- The rg options under which a search sees the files that listing reports.
---@return string[]
function M.rg_filters()
  local args = { "--no-config", "--no-ignore", "--hidden" }
  for _, dir in ipairs(EXCLUDED_DIRS) do
    args[#args + 1] = "--glob"
    -- Trailing slash skips the folder at any depth without hiding same-named files.
    args[#args + 1] = "!" .. dir .. "/"
  end
  -- Skip macOS AppleDouble sidecar files created on exFAT/non-APFS volumes.
  args[#args + 1] = "--glob"
  args[#args + 1] = "!._*"
  return args
end

local function rg_argv()
  local cmd = vim.list_extend({ "rg" }, M.rg_filters())
  vim.list_extend(cmd, { "--files", "--null", "--" })
  return cmd
end

--- List regular files below `root` without following symlinks, split into sorted
--- `.md` and non-`.md` relative paths. Calls `cb(md_rels, other_rels, partial)`
--- on the main loop. Refuses `/`, `$HOME`, and non-directory roots.
---@param root string
---@param cb fun(md_rels: string[], other_rels: string[], partial: boolean)
function M.list(root, cb)
  local real_root = real_root_of(root)
  local st = real_root and uv.fs_stat(real_root) or nil
  if not real_root or not st or st.type ~= "directory" or M.excluded_root(real_root) then
    vim.schedule(function()
      cb({}, {}, false)
    end)
    return
  end

  if vim.fn.executable("rg") ~= 1 then
    list_with_fs_dir(real_root, cb)
    return
  end

  local ok = pcall(vim.system, rg_argv(), { cwd = real_root, text = false }, function(res)
    -- rg exits 1 when no files match; any other non-zero exit indicates a partial listing.
    local partial = (res.code ~= 0 and res.code ~= 1) or (res.signal ~= nil and res.signal ~= 0)
    local md, other = split_and_sort(split_nul(res.stdout))
    vim.schedule(function()
      cb(md, other, partial)
    end)
  end)
  if not ok then
    list_with_fs_dir(real_root, cb)
  end
end

local function read_obsidian_json(real_root, rel)
  local path = inside_real(real_root, rel)
  if not path then return nil end
  local lines = text.read(path)
  if not lines then return nil end
  local ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok or type(data) ~= "table" or vim.islist(data) then return nil end
  return data
end

local function safe_obsidian_rel(real_root, val, check_md)
  if type(val) ~= "string" then return nil end
  if platform.is_win then val = val:gsub("\\", "/") end
  if is_abs(val) then return nil end
  local clean = fsops.validate_name(val)
  if not clean then return nil end
  if not inside_real(real_root, clean) then return nil end
  -- Obsidian template settings omit ".md", so verify that candidate target too.
  if check_md and clean:sub(-3) ~= ".md" and not inside_real(real_root, clean .. ".md") then
    return nil
  end
  return clean
end

local function safe_obsidian_format(val)
  if type(val) ~= "string" or val == "" then return nil end
  if val:find("[%z\1-\31\127]") then return nil end
  return val
end

--- Read `.obsidian/daily-notes.json`, `templates.json`, and `app.json` as plain data.
--- Bad JSON, non-string values, and paths leaving the root are ignored.
---@param root string
---@return { daily: { folder?: string, format?: string, template?: string }, templates: { folder?: string }, new_file_folder?: string }
function M.obsidian_settings(root)
  local out = { daily = {}, templates = {} }
  local real_root = real_root_of(root)
  if not real_root then return out end

  local daily = read_obsidian_json(real_root, ".obsidian/daily-notes.json")
  if daily then
    out.daily.folder = safe_obsidian_rel(real_root, daily.folder, false)
    out.daily.format = safe_obsidian_format(daily.format)
    out.daily.template = safe_obsidian_rel(real_root, daily.template, true)
  end

  local templates = read_obsidian_json(real_root, ".obsidian/templates.json")
  if templates then
    out.templates.folder = safe_obsidian_rel(real_root, templates.folder, false)
  end

  local app = read_obsidian_json(real_root, ".obsidian/app.json")
  if app then
    if app.newFileLocation == "root" then
      out.new_file_folder = ""
    elseif app.newFileLocation == "folder" then
      if app.newFileFolderPath == "" or app.newFileFolderPath == "/" then
        out.new_file_folder = ""
      else
        out.new_file_folder = safe_obsidian_rel(real_root, app.newFileFolderPath, false)
      end
    end
  end

  return out
end

--- Read notes configuration from `vim.g.rustim_notes` and `RUSTIM_NOTES_VAULT`.
--- A vault setting that cannot be used is reported in `invalid` and `reason`.
---@return { enabled: boolean, vault: string|nil, invalid?: string, reason?: string }
function M.configured()
  local raw = vim.g.rustim_notes
  if raw == false then
    return { enabled = false, vault = nil }
  end
  local cfg = type(raw) == "table" and raw or {}
  local env_vault = vim.env.RUSTIM_NOTES_VAULT
  -- An explicitly set env override wins even when it points to a missing folder.
  local candidate = (env_vault ~= nil and env_vault ~= "") and env_vault or cfg.vault
  if candidate == nil or candidate == "" then
    return { enabled = true }
  end

  local vault, reason
  if type(candidate) ~= "string" then
    reason = "not a path"
  else
    -- Not `vim.fn.expand`, which hands a backtick string to the shell.
    local expanded = vim.fs.normalize(candidate)
    if expanded == "" or expanded:find("[%z\n]") or vim.fn.isdirectory(expanded) ~= 1 then
      reason = "not an existing folder"
    else
      vault = real_root_of(expanded)
      if not vault then
        reason = "cannot be resolved"
      elseif M.excluded_root(vault) then
        -- Dropped here so that no caller has to remember to check the setting.
        vault, reason = nil, "this folder is never used as a vault"
      end
    end
  end
  if vault then
    return { enabled = true, vault = vault }
  end
  return { enabled = true, invalid = tostring(candidate), reason = reason }
end

return M
