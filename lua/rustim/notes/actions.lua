-- Safe URL opening and task-checkbox toggling for rustim notes.
local flavor = require("rustim.notes.flavor")
local fsops = require("config.fsops")
local parse = require("rustim.notes.parse")
local vault = require("rustim.notes.vault")

local M = {}

local function has_control(s)
  -- UTF-8 C1 controls (U+0080..U+009F = 0xC2 0x80..0x9F) can drive terminal escape sequences.
  return s:find("[%z\1-\32\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

local function sanitize_url(url)
  if type(url) ~= "string" or url == "" then
    return nil, "invalid URL"
  end
  -- Check before stripping mailto parameters so control bytes in a query are still rejected.
  if has_control(url) then
    return nil, "URL contains control characters or spaces"
  end

  -- Bidirectional controls (U+061C, U+200E, U+200F, U+202A..U+202E, U+2066..U+2069),
  -- line/paragraph separators (U+2028, U+2029), and BOM/ZWNBSP (U+FEFF) reorder or
  -- split text on screen, so the prompt would misrepresent the target address.
  if url:find("\216\156", 1, true)
    or url:find("\226\128[\142\143\168\169\170-\174]")
    or url:find("\226\129[\166-\169]")
    or url:find("\239\187\191", 1, true)
  then
    return nil, "URL contains bidirectional or formatting control characters"
  end

  local scheme = url:match("^(%a[%w+.%-]*):")
  if not scheme then
    return nil, "missing URL scheme"
  end
  local lower = scheme:lower()

  if lower == "http" or lower == "https" then
    if url:sub(#scheme + 1, #scheme + 3) ~= "://" or #url <= #scheme + 3 then
      return nil, "invalid " .. lower .. " URL"
    end
    return url, nil
  end

  if lower == "mailto" then
    local q = url:find("?", 1, true)
    local clean = q and url:sub(1, q - 1) or url
    if #clean <= #scheme + 1 then
      return nil, "empty mailto address"
    end
    if has_control(vim.uri_decode(clean)) then
      return nil, "mailto address contains encoded control characters or spaces"
    end
    return clean, nil
  end

  return nil, "unsupported URL scheme: " .. lower
end

--- Validate `url` (http, https, or mailto without control characters or spaces),
--- ask for confirmation showing the full target, and open it via `vim.ui.open`.
---@param url string
---@return boolean ok, string|nil err
function M.open_url(url)
  local target, err = sanitize_url(url)
  if not target then
    return false, err
  end

  local answered, opened, open_err = false, false, nil
  vim.ui.input({ prompt = "Open URL: " .. target .. " [y/N] " }, function(answer)
    answered = true
    if not fsops.is_yes(answer) then
      open_err = "cancelled"
      return
    end
    local _, uerr = vim.ui.open(target)
    if uerr then
      open_err = tostring(uerr)
      return
    end
    opened = true
  end)

  -- Async UIs invoke the callback later; report pending open as ok until cancelled.
  if not answered then
    return true, nil
  end
  return opened, open_err
end

local function buffer_profile(buf)
  local path = vault.local_path(buf)
  local rf = path and vault.root_for(path) or nil
  return flavor.get(rf and rf.flavor or nil)
end

--- Toggle a task checkbox on 0-based `row` of `buf`: `[ ]` <-> `[x]` (`[X]` -> `[ ]`),
--- or insert `[ ]` on a list item without a checkbox. Preserves quote prefixes and
--- leaves non-item lines, non-text blocks, and custom task states unchanged.
---@param buf integer
---@param row integer 0-based line index
---@param profile? table flavor profile; detected from the buffer's folder when nil
function M.toggle_task(buf, row, profile)
  if buf == nil then
    buf = 0
  end
  if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].modifiable then
    return
  end
  if type(row) ~= "number" or row < 0 or row % 1 ~= 0 then
    return
  end

  local raw = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if not raw[row + 1] then
    return
  end

  local src = require("rustim.notes.text").strip_cr(raw)
  local line = src[row + 1]

  -- Parse the whole buffer so frontmatter, fences, and multi-line comments match the note.
  local entry = parse.lines(src, profile or buffer_profile(buf))[row + 1]
  if not entry or entry.ctx ~= "text" or entry.kind ~= "item" then
    return
  end

  if entry.task then
    local next_state
    if entry.task == " " then
      next_state = "x"
    elseif entry.task == "x" or entry.task == "X" then
      next_state = " "
    else
      return
    end
    local col = entry.text_col + 1
    vim.api.nvim_buf_set_text(buf, row, col, row, col + #entry.task, { next_state })
    return
  end

  local col = entry.text_col
  local insert
  if col >= #line then
    local prev = col > 0 and line:sub(col, col) or ""
    insert = (prev == " " or prev == "\t") and "[ ]" or " [ ]"
  else
    insert = "[ ] "
  end
  vim.api.nvim_buf_set_text(buf, row, col, row, col, { insert })
end

return M
