-- In-process LSP server of rustim notes, so that Neovim's own LSP mappings and
-- menus work in notes. Positions are 0-based bytes.
local flavor = require("rustim.notes.flavor")
local index = require("rustim.notes.index")
local inline = require("rustim.notes.inline")
local parse = require("rustim.notes.parse")
local resolve = require("rustim.notes.resolve")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local M = {}

local NAME = "rustim_notes"
local INTERNAL_ERROR = -32603
local HOVER_LINES = 20

-- The buffer a request is about. `vim.uri_to_bufnr` would create missing ones.
local function loaded_buffer(uri)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.uri_from_bufnr(buf) == uri then
      return buf
    end
  end
end

local function rel_of(root, buf)
  local path = vault.local_path(buf)
  local resolved = path and vault.inside(root, path)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if resolved and vim.startswith(resolved, prefix) then
    return resolved:sub(#prefix + 1)
  end
end

-- Links can nest, as an image inside a link does; the innermost one is meant.
local function link_at(doc, row, col)
  local found
  for _, span in ipairs(doc.links) do
    if span.line == row and col >= span.s and col < span.e and (not found or span.e - span.s < found.e - found.s) then
      found = span
    end
  end
  return found
end

-- Bare URLs are not part of a document, which keeps only what can lead to a file.
local function url_at(lines, profile, row, col)
  local l = parse.lines(lines, profile)[row + 1]
  if not l or l.ctx ~= "text" or col >= (l.hidden_from or math.huge) then
    return nil
  end
  for _, span in ipairs(inline.scan(lines[row + 1], profile)) do
    if span.kind == "url" and col >= span.s and col < span.e then
      return span.target
    end
  end
end

-- What the request points at: the buffer, and where the link under the cursor
-- leads or else which address is there.
local function at_cursor(ix, params)
  local buf = ix and loaded_buffer(params.textDocument.uri)
  if not buf then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local profile = flavor.get(ix.flavor)
  local row, col = params.position.line, params.position.character
  local span = link_at(parse.document(lines, profile), row, col)
  local at = { buf = buf }
  if not span then
    at.url = url_at(lines, profile, row, col)
    return at
  end
  at.hit = resolve.link(ix, rel_of(ix.root, buf), span)
  -- A wiki target such as `Note: draft` is a name, so only Markdown links can
  -- hold an address.
  if not at.hit and (span.kind == "link" or span.kind == "image") and span.target:find("^%a[%w+.%-]*:") then
    at.url = span.target
  end
  return at
end

-- The lines of the note at `path` from line `first` on, as the editor has them.
local function preview(path, first)
  local buf = loaded_buffer(vim.uri_from_fname(path))
  local lines
  if buf then
    lines = vim.api.nvim_buf_get_lines(buf, first, first + HOVER_LINES, false)
  else
    local all = text.read(path, index.MAX_BYTES)
    lines = all and vim.list_slice(all, first + 1, first + HOVER_LINES)
  end
  return lines and table.concat(lines, "\n")
end

local handlers = {}

handlers["initialize"] = function()
  return {
    capabilities = {
      positionEncoding = "utf-8",
      completionProvider = { triggerCharacters = { "[", "#", "(", "/" } },
      definitionProvider = true,
      hoverProvider = true,
      referencesProvider = true,
    },
    serverInfo = { name = NAME },
  }
end

handlers["textDocument/definition"] = function(ix, params)
  local at = at_cursor(ix, params)
  local hit = at and at.hit
  -- The index can be older than the disk, where `rel` may by now lead elsewhere.
  local path = hit and vault.inside(ix.root, hit.rel)
  if not path then
    return nil
  end
  local position = { line = hit.line or 0, character = 0 }
  return { uri = vim.uri_from_fname(path), range = { start = position, ["end"] = position } }
end

handlers["textDocument/hover"] = function(ix, params)
  local at = at_cursor(ix, params)
  if not at then
    return nil
  end
  -- Plain text, because rendered Markdown can conceal parts of an address.
  if at.url then
    return { contents = { kind = "plaintext", value = at.url } }
  end
  -- Only notes are text; an attachment has nothing to show.
  local hit = at.hit
  local path = hit and ix.docs[hit.rel] and vault.inside(ix.root, hit.rel)
  local value = path and preview(path, hit.line or 0)
  if not value or value == "" then
    return nil
  end
  return { contents = { kind = "markdown", value = value } }
end

handlers["textDocument/references"] = function(ix, params)
  local at = at_cursor(ix, params)
  if not at then
    return nil
  end
  local rel = at.hit and at.hit.rel or rel_of(ix.root, at.buf)
  local out, uris = {}, {}
  for _, link in ipairs(resolve.backlinks(ix, rel)) do
    if uris[link.rel] == nil then
      local path = vault.inside(ix.root, link.rel)
      uris[link.rel] = path and vim.uri_from_fname(path) or false
    end
    if uris[link.rel] then
      out[#out + 1] = {
        uri = uris[link.rel],
        range = {
          start = { line = link.line, character = link.col },
          ["end"] = { line = link.line, character = link.end_col },
        },
      }
    end
  end
  return out
end

local function server(ix)
  return function(dispatchers)
    local closing, last_id = false, 0

    local function close()
      if not closing then
        closing = true
        dispatchers.on_exit(0, 0)
      end
    end

    return {
      request = function(method, params, callback, notify_reply_cb)
        last_id = last_id + 1
        local id = last_id
        -- The client records a request only after this function has returned,
        -- so an immediate reply would leave it pending for good.
        vim.schedule(function()
          local handler = handlers[method]
          local ok, result = true, nil
          -- Methods without a handler get an empty result rather than an error,
          -- which the user would see for every advertised trigger character.
          if handler then
            ok, result = pcall(handler, ix, params)
          end
          if notify_reply_cb then
            notify_reply_cb(id)
          end
          if ok then
            callback(nil, result)
          else
            callback({ code = INTERNAL_ERROR, message = tostring(result) })
          end
        end)
        return true, id
      end,
      notify = function(method)
        if method == "exit" then
          close()
        end
        return true
      end,
      is_closing = function()
        return closing
      end,
      terminate = close,
    }
  end
end

--- Attach the notes server to `buf`, starting it for `root` if needed.
---@param buf integer
---@param ix table|nil without an index nothing resolves
---@param root string|nil
---@return integer|nil client_id
function M.start(buf, ix, root)
  return vim.lsp.start({ name = NAME, cmd = server(ix), root_dir = root }, { bufnr = buf })
end

return M
