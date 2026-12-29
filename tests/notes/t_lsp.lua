local T = require("helpers")
local index = require("rustim.notes.index")
local lsp = require("rustim.notes.lsp")

local function open(path)
  vim.cmd("silent edit! " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end

local function build(root, flavor)
  local ix = index.new(root, flavor or "obsidian")
  local done = false
  ix:build(function()
    done = true
  end)
  assert(vim.wait(2000, function()
    return done
  end), "index not built")
  return ix
end

local function attach(buf, ix, root)
  local id = assert(lsp.start(buf, ix, root))
  local client = assert(vim.lsp.get_client_by_id(id))
  assert(vim.wait(2000, function()
    return client.initialized == true and vim.lsp.buf_is_attached(buf, id)
  end), "client not attached")
  return client
end

local function stop(client)
  client:stop()
  assert(vim.wait(2000, function()
    return client:is_stopped() and vim.lsp.get_client_by_id(client.id) == nil
  end), "client did not stop")
end

local function definition(client, buf, row, col)
  local results = assert(vim.lsp.buf_request_sync(buf, "textDocument/definition", {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    position = { line = row, character = col },
  }, 2000))
  local reply = assert(results[client.id], "no reply")
  assert(not reply.err and not reply.error, vim.inspect(reply))
  return reply.result
end

local function location(root, rel, line)
  local pos = { line = line, character = 0 }
  return { uri = vim.uri_from_fname(root .. "/" .. rel), range = { start = pos, ["end"] = pos } }
end

-- One vault, one client, so every case also proves the client stays usable.
local function with_client(files, flavor, fn)
  local root = T.vault(files)
  local ix = build(root, flavor)
  local buf = open(root .. "/a.md")
  local client = attach(buf, ix, root)
  local ok, err = pcall(fn, client, buf, root, ix)
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(ok, err)
end

T.test("initialize announces utf-8, trigger characters and definition", function()
  with_client({ ["a.md"] = "x" }, nil, function(client)
    T.eq(client.name, "rustim_notes")
    T.eq(client.offset_encoding, "utf-8")
    T.eq(client.server_capabilities.completionProvider.triggerCharacters, { "[", "#", "(", "/" })
    T.eq(client.server_capabilities.definitionProvider, true)
  end)
end)

T.test("definition on a wiki link, and no request is left pending", function()
  with_client({ ["a.md"] = "see [[b]] now", ["sub/b.md"] = "x" }, nil, function(client, buf, root)
    T.eq(definition(client, buf, 0, 6), location(root, "sub/b.md", 0))
    T.eq(client.requests, {})
  end)
end)

T.test("definition jumps to the heading and counts columns in bytes", function()
  local files = { ["a.md"] = "éé [[b#Two]]", ["b.md"] = "# One\n\n## Two\n" }
  with_client(files, nil, function(client, buf, root)
    T.eq(definition(client, buf, 0, 5), location(root, "b.md", 2))
    T.eq(definition(client, buf, 0, 4), nil)
  end)
end)

T.test("definition reads the unsaved buffer lines", function()
  with_client({ ["a.md"] = "nothing", ["b.md"] = "x" }, nil, function(client, buf, root)
    T.eq(definition(client, buf, 0, 2), nil)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "", "[[b]]" })
    T.eq(definition(client, buf, 1, 0), location(root, "b.md", 0))
    T.eq(definition(client, buf, 1, 5), nil)
    T.eq(client.requests, {})
  end)
end)

T.test("links in code and links leaving the vault go nowhere", function()
  local files = { ["a.md"] = "`[[b]]`\n[x](../b.md)\n[y](https://example.org/b.md)", ["b.md"] = "x" }
  with_client(files, "gfm", function(client, buf)
    T.eq(definition(client, buf, 0, 3), nil)
    T.eq(definition(client, buf, 1, 1), nil)
    T.eq(definition(client, buf, 2, 1), nil)
  end)
end)

T.test("an image inside a link resolves to the innermost target", function()
  local files = { ["a.md"] = "[![i](p.png)](b.md)", ["b.md"] = "x", ["p.png"] = "x" }
  with_client(files, "gfm", function(client, buf, root)
    T.eq(definition(client, buf, 0, 3), location(root, "p.png", 0))
    T.eq(definition(client, buf, 0, 15), location(root, "b.md", 0))
  end)
end)

T.test("a method without a handler gets an empty reply", function()
  with_client({ ["a.md"] = "x" }, nil, function(client, buf)
    local results = assert(vim.lsp.buf_request_sync(buf, "textDocument/completion", {
      textDocument = { uri = vim.uri_from_bufnr(buf) },
      position = { line = 0, character = 0 },
    }, 2000))
    T.eq(results[client.id].result, nil)
    T.eq(client.requests, {})
  end)
end)

T.test("without an index the client starts and finds nothing", function()
  local root = T.vault({ ["a.md"] = "[[b]]" })
  local buf = open(root .. "/a.md")
  local client = attach(buf, nil, root)
  T.eq(definition(client, buf, 0, 2), nil)
  T.eq(client.requests, {})
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
end)
