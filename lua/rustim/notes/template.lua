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

return M
