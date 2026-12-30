-- In-process LSP server of rustim notes, so that Neovim's own LSP mappings and
-- menus work in notes. Positions are 0-based bytes.
local complete = require("rustim.notes.complete")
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
local CREATE_NOTE = "rustim_notes.createNote"
-- The attachments Obsidian knows. Any other dot is part of a note's name, as in
-- "Release 1.2".
local ATTACHMENTS = {}
for ext in
  ("avif bmp gif jpeg jpg png svg webp flac m4a mp3 ogg wav 3gp mkv mov mp4 ogv webm pdf canvas base"):gmatch("%S+")
do
  ATTACHMENTS[ext] = true
end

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

-- Cache parsed buffer lines and documents keyed by `(buf, changedtick, flavor)`.
local buf_cache = {}

--- Drop cached parse state for `buf` when it unloads or is wiped out.
---@param buf integer
function M.forget(buf)
  buf_cache[buf] = nil
end

local function buf_lines_and_parsed(buf, profile)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local entry = buf_cache[buf]
  if entry and entry.tick == tick and entry.profile == profile then
    return entry
  end
  local lines = require("rustim.notes.text").strip_cr(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  entry = { tick = tick, profile = profile, lines = lines }
  buf_cache[buf] = entry
  return entry
end

local function buf_block_lines(buf, profile)
  local entry = buf_lines_and_parsed(buf, profile)
  if not entry.block_lines then
    entry.block_lines = parse.lines(entry.lines, profile)
  end
  return entry.lines, entry.block_lines
end

local function buf_document(buf, profile)
  local entry = buf_lines_and_parsed(buf, profile)
  if not entry.doc then
    entry.doc = parse.document(entry.lines, profile)
  end
  return entry.lines, entry.doc
end

local ALL_LINK_KINDS = { wiki = true, embed = true, link = true, image = true, url = true }

-- What the request points at: the buffer, and where the link under the cursor
-- leads or else which address is there.
local function at_cursor(ix, params)
  local buf = ix and loaded_buffer(params.textDocument.uri)
  if not buf then
    return nil
  end
  local profile = flavor.get(ix.flavor)
  local row, col = params.position.line, params.position.character
  local lines, block_lines = buf_block_lines(buf, profile)
  local line = lines[row + 1]
  local span = line and inline.link_at(line, block_lines[row + 1], col, profile, ALL_LINK_KINDS) or nil
  local at = { buf = buf }
  if not span then
    return at
  end
  if span.kind == "url" then
    at.url = span.target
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
local function symbols(buf, profile)
  local lines, doc = buf_document(buf, profile)
  local roots, open = {}, {}

  local function close(level, last)
    while open[#open] and open[#open].level >= level do
      local symbol = table.remove(open).symbol
      symbol.range["end"] = { line = last, character = #lines[last + 1] }
    end
  end

  for _, heading in ipairs(doc.headings) do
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

-- Hints for the links that lead nowhere or to more than one file. Also returns
-- the former with their spans, for which a note could be created.
local function diagnostics(ix, buf)
  local from = rel_of(ix.root, buf)
  local out, broken = {}, {}
  -- Without a place in the vault, relative links cannot be judged.
  if not from then
    return out, broken
  end
  local _, doc = buf_document(buf, flavor.get(ix.flavor))
  for _, span in ipairs(doc.links) do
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
      if not hit then
        broken[#broken + 1] = { diagnostic = out[#out], span = span }
      end
    end
  end
  return out, broken, from
end

-- A note can be created only where it will be indexed afterwards: writable, not
-- in a skipped folder and not reached through a symlink.
local function creatable(root, rel)
  if type(rel) ~= "string" or vault.excluded(rel) then
    return false
  end
  local path = vault.writable(root, rel)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  -- Folded, because resolved paths are lowercase on Windows.
  return path ~= nil and text.fold(path) == text.fold(prefix .. rel)
end

-- The note that would make the broken link `span` in `from` work, if any.
local function missing_note(ix, from, span)
  local rel = span.target
  if span.kind == "link" or span.kind == "image" then
    local decoded = vim.uri_decode(rel)
    -- No file name holds NUL, and Vim functions fail on a string that does.
    if decoded:find("%z") then
      return nil
    end
    rel = resolve.md_path(from, decoded)
    if not rel or rel == "" then
      return nil
    end
  end
  local ext = rel:match("%.([^./]+)$")
  if ext ~= "md" then
    if ext and ATTACHMENTS[ext:lower()] then
      return nil
    end
    rel = rel .. ".md"
  end
  -- The path above is only a guess. Resolution decides whether the link would
  -- reach that file, so ask it with an index that holds nothing else.
  local probe = index.new(ix.root, ix.flavor)
  probe:set(rel, {})
  local hit = resolve.link(probe, from, span)
  if hit and hit.rel == rel and creatable(ix.root, rel) then
    return rel
  end
end

-- Whether the diagnostic range touches the requested one, which is empty when
-- it is just the cursor.
local function overlaps(range, wanted)
  local function before(a, b)
    return a.line < b.line or (a.line == b.line and a.character < b.character)
  end
  local first, last = wanted.start, wanted["end"]
  return before(first, range["end"]) and (before(range.start, last) or not before(first, range.start))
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
      codeActionProvider = { codeActionKinds = { "quickfix" } },
      executeCommandProvider = { commands = { CREATE_NOTE } },
    },
    serverInfo = { name = NAME },
  }
end

handlers["textDocument/completion"] = function(ix, params)
  local buf = ix and loaded_buffer(params.textDocument.uri)
  if not buf then
    return {}
  end
  local row, col = params.position.line, params.position.character
  local lines, block_lines = buf_block_lines(buf, flavor.get(ix.flavor))
  -- `complete.items` sees one line, which cannot tell that it is inside a block.
  -- Frontmatter stays in: its properties hold links and tags.
  local block = block_lines[row + 1]
  -- A request can name a line that the buffer no longer has.
  if not block or (block.ctx ~= "text" and block.ctx ~= "front") then
    return {}
  end
  return complete.items(ix, rel_of(ix.root, buf), lines[row + 1], row, col)
end

handlers["textDocument/codeAction"] = function(ix, params)
  local out, seen = {}, {}
  local buf = ix and ix.ready and loaded_buffer(params.textDocument.uri)
  if not buf then
    return out
  end
  -- Judged afresh, because the client's diagnostics can lag behind the buffer.
  local _, broken, from = diagnostics(ix, buf)
  for _, link in ipairs(broken) do
    local rel = overlaps(link.diagnostic.range, params.range) and missing_note(ix, from, link.span)
    if rel and not seen[rel] then
      seen[rel] = true
      local title = "Create note " .. rel
      out[#out + 1] = {
        title = title,
        kind = "quickfix",
        diagnostics = { link.diagnostic },
        command = { title = title, command = CREATE_NOTE, arguments = { rel } },
      }
    end
  end
  return out
end

handlers["workspace/executeCommand"] = function(ix, params, republish)
  if params.command ~= CREATE_NOTE then
    error("unknown command: " .. tostring(params.command), 0)
  end
  if not ix then
    error("there is no notes index", 0)
  end
  local rel = params.arguments and params.arguments[1]
  -- Arguments come from the caller, so they are checked again here.
  if not creatable(ix.root, rel) then
    error("cannot create a note at " .. tostring(rel), 0)
  end
  local ok, err = vault.write_new(ix.root, rel, "")
  if not ok then
    error("cannot create " .. rel .. ": " .. tostring(err), 0)
  end
  ix:reload(rel)
  republish()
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
  return symbols(buf, flavor.get(ix and ix.flavor))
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

-- The re-publishing function of every running server.
local running = {}

--- Publish the hints of all open notes again, after the index has changed.
function M.republish()
  for republish in pairs(running) do
    republish()
  end
end

local function server(ix)
  return function(dispatchers)
    local closing, last_id = false, 0
    -- The pending publication of each open document.
    local timers = {}
    local opened = {}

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
      -- Requests already queued and late notifications still arrive after the
      -- server has closed, when nothing would stop a new timer.
      if closing then
        return
      end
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
          -- A partial index cannot tell that a link leads nowhere.
          if ix.partial then
            return
          end
          -- `init.lua` calls `republish()` when a build finishes; keep this fallback
          -- for direct callers of `lsp.start` that do not announce readiness.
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

    -- A new file can mend links in any open note, not only in the one at hand.
    local function republish()
      for uri in pairs(opened) do
        publish_after(uri, 0)
      end
    end

    if ix then
      running[republish] = true
    end

    local function close()
      if not closing then
        closing = true
        running[republish] = nil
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
            ok, result = pcall(handler, ix, params, republish)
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
          opened[params.textDocument.uri] = nil
          cancel(params.textDocument.uri)
        elseif ix and method == "textDocument/didOpen" then
          opened[params.textDocument.uri] = true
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

--- Detach `rustim_notes` clients from `buf`, keeping the one for `keep_root` if given.
---@param buf integer
---@param keep_root string|nil
function M.detach(buf, keep_root)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf, name = NAME })) do
    if keep_root == nil or client.root_dir ~= keep_root then
      vim.lsp.buf_detach_client(buf, client.id)
    end
  end
end

--- Attach the notes server to `buf`, starting it for `root` if needed.
---@param buf integer
---@param ix table|nil without an index nothing resolves
---@param root string|nil
---@return integer|nil client_id
function M.start(buf, ix, root)
  M.detach(buf, root)
  return vim.lsp.start({ name = NAME, cmd = server(ix), root_dir = root }, { bufnr = buf })
end

return M
