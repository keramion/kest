-- Date formatting and template placeholder expansion for rustim notes.
local M = {}

-- Fixed English names avoid locale-dependent output from os.date("%B") / os.date("%a").
local MONTHS = {
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
}
local MONTHS_SHORT = {
  "Jan", "Feb", "Mar", "Apr", "May", "Jun",
  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
}
-- Lua os.date("*t").wday is 1-based starting on Sunday.
local DAYS = {
  "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
}
local DAYS_SHORT = {
  "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
}

-- Ordered longest-first so multi-character tokens always win over their prefixes.
local TOKENS = {
  { "YYYY", function(t) return string.format("%04d", t.year) end },
  { "MMMM", function(t) return MONTHS[t.month] end },
  { "dddd", function(t) return DAYS[t.wday] end },
  { "MMM",  function(t) return MONTHS_SHORT[t.month] end },
  { "ddd",  function(t) return DAYS_SHORT[t.wday] end },
  { "YY",   function(t) return string.format("%02d", t.year % 100) end },
  { "MM",   function(t) return string.format("%02d", t.month) end },
  { "DD",   function(t) return string.format("%02d", t.day) end },
  { "HH",   function(t) return string.format("%02d", t.hour) end },
  { "mm",   function(t) return string.format("%02d", t.min) end },
  { "ss",   function(t) return string.format("%02d", t.sec) end },
  { "M",    function(t) return tostring(t.month) end },
  { "D",    function(t) return tostring(t.day) end },
  { "H",    function(t) return tostring(t.hour) end },
}

local DEFAULT_DATE_FMT = "YYYY-MM-DD"
local DEFAULT_TIME_FMT = "HH:mm"

local function is_ascii_letter(b)
  return (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
end

--- Format a local timestamp using Obsidian-style date tokens.
--- Supports YYYY YY MMMM MMM MM M DD D dddd ddd HH H mm ss and [literal] spans.
--- Non-letters are copied verbatim; any unrecognized ASCII letter is an error.
---@param fmt string
---@param time? number
---@return string|nil, string|nil
function M.date(fmt, time)
  if type(fmt) ~= "string" then
    return nil, "date format must be a string"
  end
  if time ~= nil and type(time) ~= "number" then
    return nil, "time must be a number"
  end

  local when = time ~= nil and time or os.time()
  local ok, t = pcall(os.date, "*t", when)
  if not ok or type(t) ~= "table" then
    return nil, "invalid time"
  end

  local out = {}
  local i = 1
  local len = #fmt
  while i <= len do
    local b = fmt:byte(i)
    if b == 91 then -- "["
      local close = fmt:find("]", i + 1, true)
      if not close then
        return nil, "unterminated literal '[' in date format"
      end
      out[#out + 1] = fmt:sub(i + 1, close - 1)
      i = close + 1
    else
      local matched = false
      for _, entry in ipairs(TOKENS) do
        local tok = entry[1]
        local tlen = #tok
        if i + tlen - 1 <= len and fmt:sub(i, i + tlen - 1) == tok then
          out[#out + 1] = entry[2](t)
          i = i + tlen
          matched = true
          break
        end
      end
      if not matched then
        if is_ascii_letter(b) then
          return nil, "unknown date format letter: " .. fmt:sub(i, i)
        end
        out[#out + 1] = fmt:sub(i, i)
        i = i + 1
      end
    end
  end

  return table.concat(out)
end

--- Expand {{title}}, {{date}}, {{date:FMT}}, {{time}}, and {{time:FMT}} in a single pass.
--- Unknown placeholders are left untouched; substituted values are never re-scanned.
---@param text string
---@param opts? { title?: string, time?: number }
---@return string|nil, string|nil
function M.expand(text, opts)
  if type(text) ~= "string" then
    return nil, "template text must be a string"
  end
  opts = opts or {}
  -- Capture one timestamp so {{date}} and {{time}} cannot straddle a boundary.
  local when = opts.time ~= nil and opts.time or os.time()
  local title = opts.title ~= nil and tostring(opts.title) or ""
  local first_err

  -- Disallow braces and newlines so an unclosed `{{` cannot scan quadratically or swallow a later placeholder.
  local expanded = text:gsub("{{([^{}\n]-)}}", function(expr)
    if first_err then
      return ""
    end
    if expr == "title" then
      return title
    end
    if expr == "date" then
      local val, err = M.date(DEFAULT_DATE_FMT, when)
      if not val then
        first_err = err
        return ""
      end
      return val
    end
    if expr == "time" then
      local val, err = M.date(DEFAULT_TIME_FMT, when)
      if not val then
        first_err = err
        return ""
      end
      return val
    end
    local fmt = expr:match("^date:(.*)$") or expr:match("^time:(.*)$")
    if fmt ~= nil then
      local val, err = M.date(fmt, when)
      if not val then
        first_err = err
        return ""
      end
      return val
    end
    return "{{" .. expr .. "}}"
  end)

  if first_err then
    return nil, first_err
  end
  return expanded
end

local function unquote_yaml_scalar(val)
  local trimmed = val:match("^%s*(.-)%s*$")
  if #trimmed >= 2 then
    local first, last = trimmed:sub(1, 1), trimmed:sub(-1)
    if first == '"' and last == '"' then
      local inner = trimmed:sub(2, -2)
      inner = inner:gsub('\\"', '"'):gsub("\\\\", "\\")
      return inner
    elseif first == "'" and last == "'" then
      return trimmed:sub(2, -2):gsub("''", "'")
    end
  end
  return trimmed
end

--- Extract `target_folder` and `target_prefix` from leading YAML frontmatter,
--- stripping all `target_*` keys from the returned template text.
--- Drops the frontmatter wrapper if no non-blank lines remain inside it.
---@param text string
---@return { folder?: string, prefix?: string }, string
function M.extract_target(text)
  if type(text) ~= "string" then
    return {}, ""
  end
  local eol = text:find("^%-%-%-\r\n") and "\r\n" or nil
  if not eol and not text:find("^%-%-%-\n") then
    return {}, text
  end
  eol = eol or "\n"
  local start = 4 + #eol
  -- Empty frontmatter (`---\n---\n`) closes immediately; do not scan into the body.
  if text:sub(start, start + 3 + #eol - 1) == "---" .. eol then
    return {}, text
  end
  local close_pos, after_close = text:find(eol .. "---" .. eol, start, true)
  if not close_pos then
    local suffix = eol .. "---"
    if text:sub(-#suffix) == suffix then
      close_pos = #text - #suffix + 1
      after_close = #text
    else
      return {}, text
    end
  end

  local raw_fm = text:sub(start, close_pos - 1)
  local body = text:sub(after_close + 1)
  local meta = {}
  local kept = {}
  local has_content = false

  for line in (raw_fm .. eol):gmatch("(.-)" .. eol) do
    local key, val = line:match("^(target_[%w_]+)%s*:%s*(.*)$")
    if key then
      local parsed = unquote_yaml_scalar(val)
      if parsed ~= "" then
        if key == "target_folder" then
          meta.folder = parsed
        elseif key == "target_prefix" then
          meta.prefix = parsed
        end
      end
    else
      kept[#kept + 1] = line
      if line:match("%S") then
        has_content = true
      end
    end
  end

  if not has_content then
    return meta, body
  end
  return meta, "---" .. eol .. table.concat(kept, eol) .. eol .. "---" .. eol .. body
end

return M
