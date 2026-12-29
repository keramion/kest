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
-- A minified blob on one line would otherwise fill the hover window.
local HOVER_LINE_BYTES = 500
local DIAGNOSTIC_DELAY_MS = 200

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
  if not at.hit and (span.kind == "link" or span.kind == "image") and inline.has_scheme(span.target) then
    at.url = span.target
  end
  return at
end

local function cut(line)
  if #line <= HOVER_LINE_BYTES then
    return line
  end
  -- The first byte to go may continue a character, which then goes as a whole.
  return line:sub(1, HOVER_LINE_BYTES + vim.str_utf_start(line, HOVER_LINE_BYTES + 1))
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
  return lines and table.concat(vim.tbl_map(cut, lines), "\n")
end

-- Each heading spans up to the next one of its own or a higher rank, and holds
-- the headings in between.
local function symbols(lines, profile)
  local roots, open = {}, {}

  local function close(level, last)
    while open[#open] and open[#open].level >= level do
      local symbol = table.remove(open).symbol
      symbol.range["end"] = { line = last, character = #lines[last + 1] }
    end
  end

  for _, heading in ipairs(parse.document(lines, profile).headings) do
    close(heading.level, heading.line - 1)
    local start = { line = heading.line, character = 0 }
    local symbol = {
      -- The protocol refuses empty names.
      name = heading.text ~= "" and heading.text or string.rep("#", heading.level),
      kind = vim.lsp.protocol.SymbolKind.String,
      range = { start = start },
      selectionRange = { start = start, ["end"] = { line = heading.line, character = #lines[heading.line + 1] } },
      children = {},
    }
    local parent = open[#open]
    table.insert(parent and parent.symbol.children or roots, symbol)
    open[#open + 1] = { level = heading.level, symbol = symbol }
  end
  close(1, #lines - 1)
  return roots
end

-- Hints for the links that lead nowhere or to more than one file.
local function diagnostics(ix, buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local from = rel_of(ix.root, buf)
  local out = {}
  -- Without a place in the vault, relative links cannot be judged.
  if not from then
    return out
  end
  for _, span in ipairs(parse.document(lines, flavor.get(ix.flavor)).links) do
    local hit = resolve.link(ix, from, span)
    local address = (span.kind == "link" or span.kind == "image") and inline.has_scheme(span.target)
    local message
    if not hit then
      message = not address and "Unresolved link" or nil
    elseif hit.others[1] then
      message = "Ambiguous link, also matches: " .. table.concat(hit.others, ", ")
    end
    if message then
      out[#out + 1] = {
        range = {
          start = { line = span.line, character = span.s },
          ["end"] = { line = span.line, character = span.e },
        },
        severity = vim.lsp.protocol.DiagnosticSeverity.Hint,
        source = NAME,
        message = message,
      }
    end
  end
  return out
end

local handlers = {}

handlers["initialize"] = function()
  return {
    capabilities = {
      positionEncoding = "utf-8",
      -- The buffer is read directly; changes are only asked for as a signal, and
      -- incremental ones spare sending the whole note each time.
      textDocumentSync = { openClose = true, change = vim.lsp.protocol.TextDocumentSyncKind.Incremental },
      completionProvider = { triggerCharacters = { "[", "#", "(", "/" } },
      definitionProvider = true,
      documentSymbolProvider = true,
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

handlers["textDocument/documentSymbol"] = function(ix, params)
  local buf = loaded_buffer(params.textDocument.uri)
  if not buf then
    return nil
  end
  -- Headings need no index, only the flavor if there is one.
  return symbols(vim.api.nvim_buf_get_lines(buf, 0, -1, false), flavor.get(ix and ix.flavor))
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
    -- The pending publication of each open document.
    local timers = {}

    local function cancel(uri)
      local timer = timers[uri]
      if timer then
        timers[uri] = nil
        timer:stop()
        timer:close()
      end
    end

    local function publish_after(uri, delay)
      cancel(uri)
      local timer = assert(vim.uv.new_timer())
      timers[uri] = timer
      timer:start(
        delay,
        0,
        vim.schedule_wrap(function()
          -- An already queued callback cannot be withdrawn by stopping its timer.
          if timers[uri] ~= timer then
            return
          end
          cancel(uri)
          -- Nothing announces that the index is done, so look again later.
          if not ix.ready then
            return publish_after(uri, DIAGNOSTIC_DELAY_MS)
          end
          local buf = loaded_buffer(uri)
          if buf then
            dispatchers.notification(
              "textDocument/publishDiagnostics",
              { uri = uri, diagnostics = diagnostics(ix, buf) }
            )
          end
        end)
      )
    end

    local function close()
      if not closing then
        closing = true
        for uri in pairs(timers) do
          cancel(uri)
        end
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
      notify = function(method, params)
        if method == "exit" then
          close()
        elseif method == "textDocument/didClose" then
          cancel(params.textDocument.uri)
        elseif ix and method == "textDocument/didOpen" then
          publish_after(params.textDocument.uri, 0)
        elseif ix and method == "textDocument/didChange" then
          publish_after(params.textDocument.uri, DIAGNOSTIC_DELAY_MS)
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
