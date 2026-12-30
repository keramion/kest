-- The single way file content becomes lines in rustim notes.
local M = {}

local uv = vim.uv

local UTF8_BOM = "\239\187\191"
local DEFAULT_MAX_BYTES = 2 * 1024 * 1024
local READ_CHUNK = 65536

-- Non-blocking open prevents a FIFO swapped in after fs_stat from hanging the editor.
local OPEN_FLAGS = "r"
if uv.constants and uv.constants.O_RDONLY and uv.constants.O_NONBLOCK then
  OPEN_FLAGS = bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK)
end

--- Split raw file bytes into lines, dropping a leading UTF-8 BOM and one trailing CR per line.
--- A final LF ends the last line instead of producing a phantom empty element.
---@param data string
---@return string[]
function M.lines(data)
  if data:sub(1, 3) == UTF8_BOM then
    data = data:sub(4)
  end
  if data == "" then
    return {}
  end

  local out = {}
  local i = 1
  local len = #data
  while i <= len do
    local nl = data:find("\n", i, true)
    local line_end = nl and (nl - 1) or len
    if line_end >= i and data:byte(line_end) == 13 then
      line_end = line_end - 1
    end
    out[#out + 1] = data:sub(i, line_end)
    if not nl then
      break
    end
    i = nl + 1
  end
  return out
end

--- Drop one trailing CR per line, as `lines` does for file content. Buffer lines
--- keep it when a CRLF file is edited with `fileformat=unix`.
---@param lines string[]
---@return string[]
function M.strip_cr(lines)
  local out = {}
  for i = 1, #lines do
    local line = lines[i]
    out[i] = line:byte(-1) == 13 and line:sub(1, -2) or line
  end
  return out
end

--- Read a regular file up to max_bytes (default 2 MiB) and return its bytes and
--- mode. A symlink is refused, so callers that allow one must resolve it first.
---@param path string
---@param max_bytes? integer
---@return string|nil data, integer|string mode_or_err
function M.read_raw(path, max_bytes)
  local limit = max_bytes or DEFAULT_MAX_BYTES

  local st, stat_err = uv.fs_lstat(path)
  if not st then
    return nil, stat_err
  end
  if st.type ~= "file" then
    return nil, "not a regular file: " .. path
  end
  if st.size > limit then
    return nil, "file exceeds maximum size: " .. path
  end

  local fd, open_err = uv.fs_open(path, OPEN_FLAGS, 0)
  if not fd then
    return nil, open_err
  end

  -- Re-check the opened descriptor in case the path changed between lstat and open.
  local fst, fstat_err = uv.fs_fstat(fd)
  if not fst then
    uv.fs_close(fd)
    return nil, fstat_err
  end
  -- A symlink swapped in after the lstat leads to another file. This also holds
  -- where the open itself cannot refuse links.
  if fst.type ~= "file" or fst.dev ~= st.dev or fst.ino ~= st.ino then
    uv.fs_close(fd)
    return nil, "not a regular file: " .. path
  end
  if fst.size > limit then
    uv.fs_close(fd)
    return nil, "file exceeds maximum size: " .. path
  end

  local total = 0
  local chunks = {}
  while true do
    -- Reading one byte past remaining detects a file that grows past limit mid-read.
    local ask = math.min((limit - total) + 1, READ_CHUNK)
    local chunk, read_err = uv.fs_read(fd, ask, total)
    if not chunk then
      uv.fs_close(fd)
      return nil, read_err
    end
    if #chunk == 0 then
      break
    end
    total = total + #chunk
    if total > limit then
      uv.fs_close(fd)
      return nil, "file exceeds maximum size: " .. path
    end
    chunks[#chunks + 1] = chunk
  end

  uv.fs_close(fd)
  return table.concat(chunks), fst.mode
end

--- `read_raw` split into lines.
---@param path string
---@param max_bytes? integer
---@return string[]|nil, string|nil
function M.read(path, max_bytes)
  local data, err = M.read_raw(path, max_bytes)
  if not data then
    return nil, err
  end
  return M.lines(data)
end

--- Case-fold Unicode text; string.lower only handles ASCII.
---@param s string
---@return string
function M.fold(s)
  -- vim.fn.tolower rejects embedded NUL bytes; fold each NUL-free run separately.
  if s:find("%z") then
    return (s:gsub("[^%z]+", vim.fn.tolower))
  end
  return vim.fn.tolower(s)
end

return M
