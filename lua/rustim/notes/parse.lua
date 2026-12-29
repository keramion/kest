-- The only block-level Markdown syntax of the notes plugin. Columns are 0-based
-- bytes.
local inline = require("rustim.notes.inline")

local M = {}

local function entry(ctx, kind, text_col)
  return { ctx = ctx, kind = kind, quote = 0, text_col = text_col }
end

local function content_col(line)
  return (line:find("[^ \t]") or #line + 1) - 1
end

-- From four columns on a line is indented code, which counts as plain text, so
-- headings and fences may be indented by three spaces at most.
local function block_start(line)
  return line:match("^ ? ? ?()")
end

local function heading_level(line)
  local hashes, after = line:match("^(#+)(.?)", block_start(line))
  if hashes and #hashes <= 6 and (after == "" or after == " ") then
    return #hashes
  end
end

local function opening_fence(line)
  local at = block_start(line)
  local run = line:match("^```+", at) or line:match("^~~~+", at)
  if not run then
    return nil
  end
  local info = line:sub(at + #run)
  -- A backtick in the info string means this is inline code such as ```a```.
  if run:sub(1, 1) == "`" and info:find("`", 1, true) then
    return nil
  end
  return { char = run:sub(1, 1), length = #run }, info:match("[^ \t]+")
end

local function closes_fence(line, fence)
  local run = line:match("^(" .. fence.char .. "+)[ \t]*$", block_start(line))
  return run ~= nil and #run >= fence.length
end

-- Index of the line that ends the frontmatter. Without one, a leading `---` is
-- only a rule and must not swallow the note.
local function frontmatter_end(src)
  if not (src[1] and src[1]:find("^%-%-%-[ \t]*$")) then
    return nil
  end
  for i = 2, #src do
    if src[i]:find("^%-%-%-[ \t]*$") or src[i]:find("^%.%.%.[ \t]*$") then
      return i
    end
  end
end

-- True if `line` leaves a `%%` comment open. inline.scan owns what counts as a
-- delimiter (code spans, escapes, addresses): an appended closer yields a
-- comment reaching the end only if some `%%` was still waiting for one.
local function opens_percent(line, profile)
  if not (profile.comments and line:find("%%", 1, true)) then
    return false
  end
  local probe = line .. " %%"
  if #probe > inline.MAX_LINE then
    return select(2, line:gsub("%%%%", "")) % 2 == 1
  end
  for _, span in ipairs(inline.scan(probe, profile)) do
    if span.kind == "comment" and span.e == #probe then
      return true
    end
  end
  return false
end

-- The delimiter that ends a comment block left open by `line`, or nil.
-- An HTML comment must start its line, since `<!--` in prose is usually a
-- mention of it. `%%` also opens after text: its closer looks like its opener,
-- so missing one opener would invert every later block.
local function opens_comment(line, profile)
  local from = content_col(line) + 1
  while line:sub(from, from + 3) == "<!--" do
    -- Searching from the dashes of the opener accepts `<!-->` as closed.
    local _, close = line:find("-->", from + 2, true)
    if not close then
      return "-->"
    end
    line = line:sub(close + 1)
    from = content_col(line) + 1
  end
  if opens_percent(line, profile) then
    return "%%"
  end
end

--- Classify every line of a note; `result[i]` describes `src[i]`.
---@param src string[]
---@param profile table
---@return table[]
function M.lines(src, profile)
  local out = {}
  local front_end = frontmatter_end(src)
  local fence, closer

  for i, line in ipairs(src) do
    if front_end and i <= front_end then
      out[i] = entry("front", "front", 0)
    elseif fence then
      if closes_fence(line, fence) then
        out[i] = entry("fence", "fence", content_col(line))
        fence = nil
      else
        out[i] = entry("code", "code", 0)
      end
    elseif closer then
      out[i] = entry("comment", "comment", 0)
      local _, last = line:find(closer, 1, true)
      if last then
        closer = opens_comment(line:sub(last + 1), profile)
      end
    else
      local opened, lang = opening_fence(line)
      if opened then
        fence = opened
        out[i] = entry("fence", "fence", content_col(line))
        out[i].lang = lang
      else
        closer = opens_comment(line, profile)
        local col = content_col(line)
        local level = heading_level(line)
        -- A line with text ahead of the opener is still mostly visible.
        local starts_comment = closer and (line:find(closer == "%%" and "%%" or "<!--", col + 1, true) == col + 1)
        if starts_comment then
          out[i] = entry("comment", "comment", col)
        elseif level then
          out[i] = entry("text", "heading", col)
          out[i].level = level
        else
          out[i] = entry("text", col == #line and "blank" or "para", col)
        end
      end
    end
  end

  return out
end

return M
