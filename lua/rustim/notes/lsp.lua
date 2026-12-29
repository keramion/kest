-- In-process LSP server of rustim notes, so that Neovim's own LSP mappings and
-- menus work in notes. Positions are 0-based bytes.
local flavor = require("rustim.notes.flavor")
local parse = require("rustim.notes.parse")
local resolve = require("rustim.notes.resolve")
local vault = require("rustim.notes.vault")

local M = {}

local NAME = "rustim_notes"
local INTERNAL_ERROR = -32603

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

local handlers = {}

handlers["initialize"] = function()
  return {
    capabilities = {
      positionEncoding = "utf-8",
      completionProvider = { triggerCharacters = { "[", "#", "(", "/" } },
      definitionProvider = true,
    },
    serverInfo = { name = NAME },
  }
end

handlers["textDocument/definition"] = function(ix, params)
  local buf = ix and loaded_buffer(params.textDocument.uri)
  if not buf then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local doc = parse.document(lines, flavor.get(ix.flavor))
  local span = link_at(doc, params.position.line, params.position.character)
  local hit = span and resolve.link(ix, rel_of(ix.root, buf), span)
  -- The index can be older than the disk, where `rel` may by now lead elsewhere.
  local path = hit and vault.inside(ix.root, hit.rel)
  if not path then
    return nil
  end
  local position = { line = hit.line or 0, character = 0 }
  return { uri = vim.uri_from_fname(path), range = { start = position, ["end"] = position } }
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
