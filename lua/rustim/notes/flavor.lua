-- Flavor profiles and GitHub-style heading anchors for rustim notes.
local text = require("rustim.notes.text")

local M = {}

local BYTE_SPACE = 32
local BYTE_HYPHEN = 45
local BYTE_0 = 48
local BYTE_9 = 57
local BYTE_UNDERSCORE = 95
local BYTE_A = 97
local BYTE_Z = 122

M.profiles = {
  obsidian = {
    name = "obsidian",
    wikilinks = true,
    tags = true,
    mark = true,
    comments = true,
    block_ids = true,
    emoji = false,
    hard_breaks = true,
    callouts = "all",
  },
  gfm = {
    name = "gfm",
    wikilinks = false,
    tags = false,
    mark = false,
    comments = false,
    block_ids = false,
    emoji = true,
    hard_breaks = false,
    callouts = "github",
  },
}

--- Return the named flavor profile, defaulting to gfm for unknown names.
---@param name string|nil
---@return table
function M.get(name)
  return M.profiles[name] or M.profiles.gfm
end

--- Convert heading text into a GitHub anchor slug.
---@param s string
---@return string
function M.slug(s)
  local folded = text.fold(s)
  local pos = vim.str_utf_pos(folded)
  local out = {}
  local len = #folded

  for i = 1, #pos do
    local start_idx = pos[i]
    local end_idx = pos[i + 1] and (pos[i + 1] - 1) or len
    local ch = folded:sub(start_idx, end_idx)
    local b = ch:byte(1)

    if b < 128 then
      if (b >= BYTE_A and b <= BYTE_Z)
        or (b >= BYTE_0 and b <= BYTE_9)
        or b == BYTE_HYPHEN
        or b == BYTE_UNDERSCORE
      then
        out[#out + 1] = ch
      elseif b == BYTE_SPACE then
        -- Spaces stay one-for-one so removed punctuation between spaces yields "--".
        out[#out + 1] = "-"
      end
    else
      -- charclass 0 is blank and 1 is punctuation; other Unicode characters are kept.
      local cls = vim.fn.charclass(ch)
      if cls ~= 0 and cls ~= 1 then
        out[#out + 1] = ch
      end
    end
  end

  return table.concat(out)
end

return M
