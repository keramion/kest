-- The only inline Markdown syntax of the notes plugin. Columns are 0-based
-- bytes and every end is exclusive.
local M = {}

-- A note can hold a minified blob on one line; parsing it would stall the editor.
M.MAX_LINE = 4096

local BACKSLASH = 92

--- True if an odd number of backslashes precedes byte `col`: pairs of
--- backslashes escape each other and leave the byte active.
function M.is_escaped(line, col)
  local i = col
  while i > 0 and line:byte(i) == BACKSLASH do
    i = i - 1
  end
  return (col - i) % 2 == 1
end

--- True if byte `col` lies in a code span of `spans`. Delimiters count, so that
--- no other construct can start or end on them.
function M.in_code(spans, col)
  for _, span in ipairs(spans) do
    if span.kind == "code" and col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

-- A closing run must be exactly as long as the opening one. Backslashes are
-- literal inside code, so they are deliberately not considered here.
local function closing_run(line, from, length)
  while true do
    local first, last = line:find("`+", from)
    if not first then
      return nil
    end
    if last - first + 1 == length then
      return first, last
    end
    from = last + 1
  end
end

-- One space on each side is padding that lets content start or end with a
-- backtick. Content made only of spaces is kept as written.
local function trim_padding(line, inner_s, inner_e)
  local content = line:sub(inner_s + 1, inner_e)
  if content:find("^ .* $") and content:find("[^ ]") then
    return inner_s + 1, inner_e - 1
  end
  return inner_s, inner_e
end

local function code_spans(line)
  local spans = {}
  local from = 1
  while true do
    local first, last = line:find("`+", from)
    if not first then
      return spans
    end
    from = last + 1
    -- An escape makes only the first backtick literal; the rest can still open.
    if M.is_escaped(line, first - 1) then
      first = first + 1
    end
    local length = last - first + 1
    if length > 0 then
      local close_first, close_last = closing_run(line, from, length)
      if close_first then
        local inner_s, inner_e = trim_padding(line, last, close_first - 1)
        spans[#spans + 1] = {
          kind = "code",
          s = first - 1,
          e = close_last,
          inner_s = inner_s,
          inner_e = inner_e,
        }
        from = close_last + 1
      end
    end
  end
end

local BANG = 33

-- `content` is what stands between the double brackets, starting at byte `col`.
local function wiki_span(content, col)
  local pipe = content:find("|", 1, true)
  local link = content
  if pipe then
    -- Table cells need `\|` to keep the pipe from ending the cell, so that
    -- backslash belongs to the separator and not to the target.
    local escaped = M.is_escaped(content, pipe - 1)
    link = content:sub(1, pipe - (escaped and 2 or 1))
  end

  local hash = link:find("#", 1, true)
  -- Obsidian ignores spaces around names, so `[[ N ]]` must find the note `N`.
  local target = vim.trim(hash and link:sub(1, hash - 1) or link)
  local anchor = hash and vim.trim(link:sub(hash + 1))
  if anchor == "" then
    anchor = nil
  end
  if target == "" and not anchor then
    return nil
  end

  local alias = pipe and content:sub(pipe + 1)
  if alias == "" then
    alias = nil
  end

  return {
    kind = "wiki",
    s = col - 2,
    e = col + #content + 2,
    inner_s = alias and col + pipe or col,
    inner_e = alias and col + #content or col + #link,
    target = target,
    anchor = anchor,
    alias = alias,
  }
end

local function add_wiki_spans(line, codes, spans)
  -- Excluding brackets from the content makes the innermost pair win.
  for open, content in line:gmatch("()%[%[([^%[%]]+)%]%]") do
    local s = open - 1
    local close = s + 2 + #content
    local active = not (M.is_escaped(line, s) or M.is_escaped(line, close))
    if active and not (M.in_code(codes, s) or M.in_code(codes, close)) then
      local span = wiki_span(content, s + 2)
      if span then
        local bang = s - 1
        if bang >= 0 and line:byte(bang + 1) == BANG and not M.is_escaped(line, bang) and not M.in_code(codes, bang) then
          span.kind, span.s = "embed", bang
        end
        spans[#spans + 1] = span
      end
    end
  end
end

local function in_any(spans, col)
  for _, span in ipairs(spans) do
    if col >= span.s and col < span.e then
      return true
    end
  end
  return false
end

local function skip_blanks(line, i)
  return line:match("^[ \t]*()", i)
end

-- Returns the raw destination starting at 1-based `i` and the index after it.
local function destination(line, i)
  if line:sub(i, i) == "<" then
    local j = i + 1
    while j <= #line do
      local c = line:sub(j, j)
      if c == ">" then
        return line:sub(i + 1, j - 1), j + 1
      elseif c == "<" then
        return nil
      end
      j = j + (c == "\\" and 2 or 1)
    end
    return nil
  end

  local depth, j = 0, i
  while j <= #line do
    local c = line:sub(j, j)
    if c:find("^[%s%c]") or (c == ")" and depth == 0) then
      break
    end
    if c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    end
    j = j + (line:find("^\\%p", j) and 2 or 1)
  end
  if depth ~= 0 then
    return nil
  end
  return line:sub(i, j - 1), j
end

-- Parses `(destination "title")` with its `(` at 1-based `open`. Returns the
-- destination and the 0-based end of the closing parenthesis.
local function link_tail(line, open, codes)
  local dest, i = destination(line, skip_blanks(line, open + 1))
  if not dest then
    return nil
  end

  local after = skip_blanks(line, i)
  -- A title must be set apart from the destination by a blank.
  if after > i and line:sub(after, after) == '"' then
    local j = after + 1
    while j <= #line and line:sub(j, j) ~= '"' do
      j = j + (line:sub(j, j) == "\\" and 2 or 1)
    end
    if j > #line then
      return nil
    end
    after = skip_blanks(line, j + 1)
  end

  if line:sub(after, after) ~= ")" or M.in_code(codes, after - 1) then
    return nil
  end
  return dest, after
end

local function split_destination(dest)
  dest = dest:gsub("\\(%p)", "%1")
  local hash = dest:find("#", 1, true)
  -- In a URL the fragment is part of the address, not a heading of a note.
  if not hash or dest:find("^%a[%w+.%-]*:") then
    return dest ~= "" and dest or nil
  end
  local target, anchor = dest:sub(1, hash - 1), dest:sub(hash + 1)
  if anchor == "" then
    anchor = nil
  end
  if target == "" and not anchor then
    return nil
  end
  return target, anchor
end

-- Brackets are matched with a stack, which lets link text hold balanced pairs.
-- `wikis` is passed separately so that their brackets are never read twice.
local function add_links(line, codes, wikis, spans)
  local openers = {}
  local from = 1
  while true do
    local at = line:find("[%[%]]", from)
    if not at then
      return
    end
    from = at + 1
    local col = at - 1
    if not (M.is_escaped(line, col) or M.in_code(codes, col) or in_any(wikis, col)) then
      if line:sub(at, at) == "[" then
        local image = col > 0
          and line:byte(col) == BANG
          and not M.is_escaped(line, col - 1)
          and not M.in_code(codes, col - 1)
        openers[#openers + 1] = { col = col, image = image }
      else
        local opener = table.remove(openers)
        if opener and not opener.dead and line:sub(at + 1, at + 1) == "(" then
          local dest, close = link_tail(line, at + 1, codes)
          local target, anchor
          if dest then
            target, anchor = split_destination(dest)
          end
          if target then
            spans[#spans + 1] = {
              kind = opener.image and "image" or "link",
              s = opener.image and opener.col - 1 or opener.col,
              e = close,
              inner_s = opener.col + 1,
              inner_e = col,
              target = target,
              anchor = anchor,
            }
            from = close + 1
            -- Links do not nest: the innermost wins. Images may sit in a link.
            if not opener.image then
              for _, outer in ipairs(openers) do
                outer.dead = not outer.image
              end
            end
          end
        end
      end
    end
  end
end

local function count(text, char)
  return select(2, text:gsub("%" .. char, ""))
end

-- Punctuation after a URL usually belongs to the sentence around it, and so
-- does a `)` that the URL never opened.
local function trim_url(url)
  local unmatched = count(url, ")") - count(url, "(")
  local length = #url
  while length > 0 do
    local c = url:sub(length, length)
    if c == ")" and unmatched > 0 then
      unmatched = unmatched - 1
    elseif not c:find("^[.,;:!?*_~]") then
      break
    end
    length = length - 1
  end
  return url:sub(1, length)
end

-- `taken` holds the constructs a URL belongs to when it starts inside one.
local function add_urls(line, codes, taken, spans)
  for at in line:gmatch("()[Hh][Tt][Tt][Pp]") do
    local s = at - 1
    local scheme = line:match("^%a+://", at)
    local word_before = s > 0 and line:sub(s, s):find("%w")
    local web = scheme and (scheme:lower() == "http://" or scheme:lower() == "https://")
    if web and not word_before and not (M.in_code(codes, s) or in_any(taken, s)) then
      local url = line:match('^[^%s%c<>"`]+', at)
      local angle = s > 0
        and line:byte(s) == 60 -- "<"
        and line:sub(at + #url, at + #url) == ">"
        and not M.is_escaped(line, s - 1)
      if not angle then
        url = trim_url(url)
      end
      if #url > #scheme then
        spans[#spans + 1] = {
          kind = "url",
          s = angle and s - 1 or s,
          e = s + #url + (angle and 1 or 0),
          inner_s = s,
          inner_e = s + #url,
          target = url,
        }
      end
    end
  end
end

--- Spans of `line`, sorted by `s`. Code spans are part of every flavor; the
--- other kinds depend on `profile`.
function M.scan(line, profile)
  if #line > M.MAX_LINE then
    return {}
  end
  local codes = code_spans(line)
  local wikis = {}
  if profile.wikilinks then
    add_wiki_spans(line, codes, wikis)
  end
  local links = {}
  add_links(line, codes, wikis, links)

  local spans = vim.list_extend(vim.list_slice(codes), wikis)
  vim.list_extend(spans, links)
  add_urls(line, codes, vim.list_extend(links, wikis), spans)
  table.sort(spans, function(a, b)
    return a.s < b.s
  end)
  return spans
end

return M
