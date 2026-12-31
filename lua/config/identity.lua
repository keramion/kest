-- kest identity: version (from the shared VERSION file), terminal title,
-- and :KestVersion / :KestIntro user commands.
-- Pure Lua (no plugins), so it works before lazy.nvim loads and in headless tests.
local M = {}

local platform = require("config.platform")

--- Resolve the kest config/repo root containing VERSION.
---@return string
function M.config_root()
  local src = debug.getinfo(1, "S").source
  if type(src) == "string" and src:sub(1, 1) == "@" then
    local root = vim.fn.fnamemodify(src:sub(2), ":p:h:h:h")
    if root ~= "" then return root end
  end
  return vim.fn.stdpath("config")
end

--- Read kest's version from the shared VERSION file (same format as bin/kest).
--- Never invokes git (security model: repo git config can run code).
---@param root? string override root directory (for tests)
---@return string
function M.version(root)
  local path = (root or M.config_root()) .. "/VERSION"
  local f = io.open(path, "r")
  if not f then return "unknown" end
  local line = f:read("*l") or ""
  f:close()
  line = line:gsub("\r$", "")
  if line == "" or line:find("[^A-Za-z0-9._+-]") then
    return "unknown"
  end
  if line:sub(1, 1) ~= "v" then
    return "v" .. line
  end
  return line
end

--- Base Neovim engine version string (e.g. "v0.13.0").
---@return string
function M.nvim_version()
  local v = vim.version()
  local s = string.format("v%d.%d.%d", v.major, v.minor, v.patch)
  if v.prerelease and v.prerelease ~= "" then
    s = s .. "-" .. v.prerelease
    if v.build and v.build ~= "" then
      s = s .. "+" .. v.build
    end
  end
  return s
end

--- Lines shown by :KestVersion (mirrors `kest --version` header).
---@return string[]
function M.version_lines()
  local os_name = platform.is_mac and "macOS" or (platform.is_win and "Windows" or "Linux")
  local lines = {
    "kest " .. M.version(),
    "Based on NVIM " .. M.nvim_version(),
  }
  if type(jit) == "table" and jit.version then
    lines[#lines + 1] = jit.version
  end
  lines[#lines + 1] = "Platform: " .. os_name
  lines[#lines + 1] = "Config: " .. M.config_root() .. " (NVIM_APPNAME=" .. (vim.env.NVIM_APPNAME or "nvim") .. ")"
  return lines
end

--- Terminal/window title for `titlestring`.
--- Never exposes remote `user@host` in the title bar.
---@param bufnr? integer
---@return string
function M.title(bufnr)
  bufnr = bufnr or 0
  if not vim.api.nvim_buf_is_valid(bufnr) then return "kest" end
  if vim.b[bufnr].kest_startscreen or vim.bo[bufnr].filetype == "kest_start" then
    return "kest"
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then return "kest" end

  local sep = platform.border() == "single" and " - " or " — "
  local mod = vim.bo[bufnr].modified and " [+]" or ""

  -- Terminal buffers (`term://cwd//pid:cmd`): never expose command args or SSH user@host.
  if vim.bo[bufnr].buftype == "terminal" or name:match("^term://") ~= nil then
    local label = vim.b[bufnr].kest_remote_shell and "[remote] shell" or "terminal"
    return label .. sep .. "kest"
  end

  -- Remote buffers (kest-ssh://, scp://, or mirror buffer with kest_remote_uri):
  -- show `[remote] <basename>` only, never user@host or remote path.
  local is_remote = vim.b[bufnr].kest_remote_uri ~= nil
    or name:match("^kest%-ssh://") ~= nil
    or name:match("^scp://") ~= nil
  if is_remote then
    local src = type(vim.b[bufnr].kest_remote_uri) == "string" and vim.b[bufnr].kest_remote_uri or name
    local base = src:gsub("/+$", ""):match("([^/]+)$") or "file"
    return "[remote] " .. base .. mod .. sep .. "kest"
  end

  local base = vim.fn.fnamemodify(name, ":t")
  if base == "" then return "kest" end
  return base .. mod .. sep .. "kest"
end

function M.setup()
  vim.api.nvim_create_user_command("KestVersion", function()
    local chunks = {}
    local lines = M.version_lines()
    for i, line in ipairs(lines) do
      chunks[#chunks + 1] = { line .. (i < #lines and "\n" or ""), i == 1 and "Title" or "Normal" }
    end
    vim.api.nvim_echo(chunks, true, {})
  end, { desc = "Show kest and base Neovim version" })

  vim.api.nvim_create_user_command("KestIntro", function()
    require("config.startscreen").open({ force = true })
  end, { desc = "Open the kest start screen" })
end

return M
