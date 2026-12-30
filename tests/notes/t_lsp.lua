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

local function request(client, buf, method, row, col)
  local results = assert(vim.lsp.buf_request_sync(buf, method, {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    position = { line = row, character = col },
    context = { includeDeclaration = true },
  }, 2000))
  local reply = assert(results[client.id], "no reply")
  assert(not reply.err and not reply.error, vim.inspect(reply))
  return reply.result
end

local function hover(client, buf, row, col)
  local result = request(client, buf, "textDocument/hover", row, col)
  return result and result.contents
end

local function references(client, buf, row, col)
  return request(client, buf, "textDocument/references", row, col)
end

local function reference(root, rel, line, col, end_col)
  return {
    uri = vim.uri_from_fname(root .. "/" .. rel),
    range = { start = { line = line, character = col }, ["end"] = { line = line, character = end_col } },
  }
end

local function numbered(count)
  local lines = {}
  for i = 1, count do
    lines[i] = "line " .. i
  end
  return lines
end

T.test("initialize announces hover and references", function()
  with_client({ ["a.md"] = "x" }, nil, function(client)
    T.eq(client.server_capabilities.hoverProvider, true)
    T.eq(client.server_capabilities.referencesProvider, true)
  end)
end)

T.test("hover shows the first 20 lines of the target", function()
  local files = { ["a.md"] = "see [[b]]", ["b.md"] = table.concat(numbered(25), "\n") }
  with_client(files, nil, function(client, buf)
    T.eq(hover(client, buf, 0, 6), { kind = "markdown", value = table.concat(numbered(20), "\n") })
    T.eq(client.requests, {})
  end)
end)

T.test("hover on an anchor starts at the anchored line", function()
  local files = { ["a.md"] = "[[b#Two]]", ["b.md"] = "# One\n\n## Two\ntext\n" }
  with_client(files, nil, function(client, buf)
    T.eq(hover(client, buf, 0, 2).value, "## Two\ntext")
  end)
end)

T.test("hover prefers the unsaved text of a loaded target", function()
  with_client({ ["a.md"] = "[[b]]", ["b.md"] = "saved" }, nil, function(client, buf, root)
    local target = vim.fn.bufadd(root .. "/b.md")
    vim.fn.bufload(target)
    vim.api.nvim_buf_set_lines(target, 0, -1, false, { "unsaved" })
    T.eq(hover(client, buf, 0, 2).value, "unsaved")
    vim.api.nvim_buf_delete(target, { force = true })
  end)
end)

T.test("hover shows the full URL of links and bare URLs", function()
  local url = "https://example.org/a/b?q=1#frag"
  local files = { ["a.md"] = "[x](" .. url .. ")\nsee <" .. url .. "> or " .. url }
  with_client(files, "gfm", function(client, buf)
    local expected = { kind = "plaintext", value = url }
    T.eq(hover(client, buf, 0, 1), expected)
    T.eq(hover(client, buf, 1, 4), expected)
    T.eq(hover(client, buf, 1, #url + 12), expected)
  end)
end)

T.test("hover ignores URLs in code and comments", function()
  local files = { ["a.md"] = "```\nhttps://a.example\n```\n%% https://b.example\n%%\nx %% https://c.example\n%%" }
  with_client(files, "obsidian", function(client, buf)
    T.eq(hover(client, buf, 1, 2), nil)
    T.eq(hover(client, buf, 3, 5), nil)
    T.eq(hover(client, buf, 5, 7), nil)
  end)
end)

T.test("hover on plain text, a missing note or an attachment shows nothing", function()
  local files = { ["a.md"] = "plain [[nope]] [[p.png]]", ["p.png"] = "x" }
  with_client(files, nil, function(client, buf)
    T.eq(hover(client, buf, 0, 1), nil)
    T.eq(hover(client, buf, 0, 8), nil)
    T.eq(hover(client, buf, 0, 17), nil)
    T.eq(client.requests, {})
  end)
end)

T.test("references lists the backlinks of the link target under the cursor", function()
  local files = { ["a.md"] = "see [[b]]", ["b.md"] = "x", ["c.md"] = "\néé [[b|it]]" }
  with_client(files, nil, function(client, buf, root)
    T.eq(references(client, buf, 0, 6), { reference(root, "a.md", 0, 4, 9), reference(root, "c.md", 1, 5, 13) })
    T.eq(client.requests, {})
  end)
end)

T.test("references on plain text lists the backlinks of this note", function()
  local files = { ["a.md"] = "plain [[b]]", ["b.md"] = "[[a]]" }
  with_client(files, nil, function(client, buf, root)
    T.eq(references(client, buf, 0, 1), { reference(root, "b.md", 0, 0, 5) })
  end)
end)

T.test("without an index hover and references find nothing", function()
  local root = T.vault({ ["a.md"] = "[[b]]" })
  local buf = open(root .. "/a.md")
  local client = attach(buf, nil, root)
  T.eq(hover(client, buf, 0, 2), nil)
  T.eq(references(client, buf, 0, 2), nil)
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("a method without a handler gets an empty reply", function()
  with_client({ ["a.md"] = "x" }, nil, function(client, buf)
    -- Asked of the client directly, which also sends what was not advertised.
    local reply = assert(client:request_sync("textDocument/signatureHelp", {
      textDocument = { uri = vim.uri_from_bufnr(buf) },
      position = { line = 0, character = 0 },
    }, 2000, buf))
    T.eq({ reply.err, reply.result }, {})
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

local function symbols(client, buf)
  return request(client, buf, "textDocument/documentSymbol", 0, 0)
end

-- Name, the lines of its range and its children, which is all a tree is about.
local function outline(list)
  return vim.tbl_map(function(s)
    return { s.name, s.range.start.line, s.range["end"].line, outline(s.children or {}) }
  end, list)
end

T.test("document symbols nest headings by level", function()
  local note = "# One\ntext\n### Deep\n## Two\n```\n# code\n```\n# Üü\n##\nend"
  with_client({ ["a.md"] = note }, nil, function(client, buf)
    T.eq(client.server_capabilities.documentSymbolProvider, true)
    local result = symbols(client, buf)
    T.eq(outline(result), {
      { "One", 0, 6, { { "Deep", 2, 2, {} }, { "Two", 3, 6, {} } } },
      { "Üü", 7, 9, { { "##", 8, 9, {} } } },
    })
    T.eq(result[2].selectionRange, { start = { line = 7, character = 0 }, ["end"] = { line = 7, character = 6 } })
    T.eq(result[2].range["end"], { line = 9, character = 3 })
  end)
end)

T.test("document symbols without headings are empty, also without an index", function()
  local root = T.vault({ ["a.md"] = "plain" })
  local buf = open(root .. "/a.md")
  local client = attach(buf, nil, root)
  T.eq(symbols(client, buf), {})
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# H" })
  T.eq(outline(symbols(client, buf)), { { "H", 0, 0, {} } })
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local function hints(buf)
  local out = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    out[#out + 1] = { d.lnum, d.col, d.end_col, d.severity, d.message }
  end
  table.sort(out, function(a, b)
    return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
  end)
  return out
end

local function wait_hints(buf, expected)
  vim.wait(2000, function()
    return vim.deep_equal(hints(buf), expected)
  end, 10)
  T.eq(hints(buf), expected)
end

local HINT = vim.diagnostic.severity.HINT

T.test("broken links get a hint on open, links with a scheme do not", function()
  local note = "é [[nope]] [[b]] [[b#gone]]\n![[no.png]] [x](gone.md) [w](https://a.example) [m](mailto:a@b.example)\n"
    .. "`[[code]]` [[Note: draft]]"
  with_client({ ["a.md"] = note, ["b.md"] = "x" }, nil, function(_, buf)
    wait_hints(buf, {
      { 0, 3, 11, HINT, "Unresolved link" },
      { 1, 0, 11, HINT, "Unresolved link" },
      { 1, 12, 24, HINT, "Unresolved link" },
      { 2, 11, 26, HINT, "Unresolved link" },
    })
  end)
end)

T.test("an ambiguous link gets a hint that lists the other targets", function()
  local files = { ["a.md"] = "[[n]]", ["r/n.md"] = "x", ["s/nn/n.md"] = "x", ["t/uuu/n.md"] = "x" }
  with_client(files, nil, function(_, buf)
    wait_hints(buf, { { 0, 0, 5, HINT, "Ambiguous link, also matches: s/nn/n.md, t/uuu/n.md" } })
  end)
end)

T.test("a change republishes, and a hint goes once the note is indexed", function()
  with_client({ ["a.md"] = "plain" }, nil, function(_, buf, _, ix)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "[[later]]" })
    wait_hints(buf, { { 0, 0, 9, HINT, "Unresolved link" } })
    ix:set("later.md", { "x" })
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "more" })
    wait_hints(buf, {})
  end)
end)

T.test("no hints until the index is ready, then they appear without an edit", function()
  local root = T.vault({ ["a.md"] = "[[nope]]" })
  local ix = build(root, "obsidian")
  ix.ready = false
  local buf = open(root .. "/a.md")
  local client = attach(buf, ix, root)
  vim.wait(500)
  T.eq(hints(buf), {})
  ix.ready = true
  wait_hints(buf, { { 0, 0, 8, HINT, "Unresolved link" } })
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("hover cuts long lines at a character boundary", function()
  local long = "x" .. string.rep("é", 300)
  local files = { ["a.md"] = "[[b]]", ["b.md"] = long .. "\n" .. string.rep("y", 500) .. "\nshort" }
  with_client(files, nil, function(client, buf, root)
    local expected = "x" .. string.rep("é", 249) .. "\n" .. string.rep("y", 500) .. "\nshort"
    T.eq(hover(client, buf, 0, 2).value, expected)
    local target = vim.fn.bufadd(root .. "/b.md")
    vim.fn.bufload(target)
    T.eq(hover(client, buf, 0, 2).value, expected)
    vim.api.nvim_buf_delete(target, { force = true })
  end)
end)

T.test("completion replies with the items for the unsaved line", function()
  with_client({ ["a.md"] = "plain", ["sub/beta.md"] = "x" }, nil, function(client, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "", "é [[be" })
    local items = request(client, buf, "textDocument/completion", 1, 7)
    T.eq(#items, 1)
    T.eq(items[1].label, "beta")
    T.eq(items[1].textEdit, {
      range = { start = { line = 1, character = 5 }, ["end"] = { line = 1, character = 7 } },
      newText = "beta]]",
    })
    T.eq(request(client, buf, "textDocument/completion", 0, 0), {})
    T.eq(client.requests, {})
  end)
end)

T.test("completion stays quiet in fenced code but works in frontmatter", function()
  with_client({ ["a.md"] = "plain", ["sub/beta.md"] = "x" }, nil, function(client, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "---", 'up: "[[be', "---", "```", "[[be" })
    T.eq(#request(client, buf, "textDocument/completion", 1, 9), 1)
    T.eq(request(client, buf, "textDocument/completion", 4, 4), {})
  end)
end)

local function create(client, buf, rel)
  return assert(client:request_sync("workspace/executeCommand", {
    command = "rustim_notes.createNote",
    arguments = { rel },
  }, 2000, buf))
end

T.test("without an index completion is empty and nothing can be created", function()
  local root = T.vault({ ["a.md"] = "[[b" })
  local buf = open(root .. "/a.md")
  local client = attach(buf, nil, root)
  T.eq(request(client, buf, "textDocument/completion", 0, 3), {})
  assert(create(client, buf, "b.md").err, "created without an index")
  T.eq(vim.uv.fs_stat(root .. "/b.md"), nil)
  stop(client)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local function actions(client, buf, row, col, end_row, end_col)
  local results = assert(vim.lsp.buf_request_sync(buf, "textDocument/codeAction", {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    range = {
      start = { line = row, character = col },
      ["end"] = { line = end_row or row, character = end_col or col },
    },
    context = { diagnostics = {} },
  }, 2000))
  local reply = assert(results[client.id], "no reply")
  assert(not reply.err and not reply.error, vim.inspect(reply))
  return reply.result
end

local function titles(list)
  return vim.tbl_map(function(a)
    return a.title
  end, list)
end

T.test("the action creates the note, indexes it and drops the hints", function()
  with_client({ ["a.md"] = "é [[new]] [[new|again]]" }, nil, function(client, buf, root, ix)
    T.eq(client.server_capabilities.codeActionProvider, { codeActionKinds = { "quickfix" } })
    T.eq(client.server_capabilities.executeCommandProvider, { commands = { "rustim_notes.createNote" } })
    wait_hints(buf, {
      { 0, 3, 10, HINT, "Unresolved link" },
      { 0, 11, 24, HINT, "Unresolved link" },
    })
    local list = actions(client, buf, 0, 5)
    T.eq(titles(list), { "Create note new.md" })
    T.eq(list[1].kind, "quickfix")
    T.eq(list[1].diagnostics[1].range.start, { line = 0, character = 3 })
    -- The same way `vim.lsp.buf.code_action` runs it.
    client:exec_cmd(list[1].command, { bufnr = buf })
    wait_hints(buf, {})
    assert(vim.uv.fs_stat(root .. "/new.md"), "not created")
    assert(ix.docs["new.md"], "not indexed")
    T.eq(actions(client, buf, 0, 5), {})
    T.eq(client.requests, {})
  end)
end)

T.test("the action republishes every open note", function()
  local files = { ["a.md"] = "[[new]]", ["b.md"] = "[[new]]" }
  with_client(files, nil, function(client, buf, root)
    local other = open(root .. "/b.md")
    vim.lsp.buf_attach_client(other, client.id)
    local broken = { { 0, 0, 7, HINT, "Unresolved link" } }
    wait_hints(buf, broken)
    wait_hints(other, broken)
    T.eq(create(client, buf, "new.md").err, nil)
    wait_hints(buf, {})
    wait_hints(other, {})
    vim.api.nvim_buf_delete(other, { force = true })
  end)
end)

T.test("the new note is where the link points, folders included", function()
  local files = { ["a.md"] = "x", ["sub/c.md"] = "[[deep/w]] [m](my%20n.md) [u](../up.md) ![[v1.2]]" }
  with_client(files, nil, function(client, _, root)
    local buf = open(root .. "/sub/c.md")
    vim.lsp.buf_attach_client(buf, client.id)
    local list = actions(client, buf, 0, 0, 0, 60)
    T.eq(titles(list), {
      "Create note deep/w.md",
      "Create note sub/my n.md",
      "Create note up.md",
      "Create note v1.2.md",
    })
    for _, action in ipairs(list) do
      T.eq(create(client, buf, action.command.arguments[1]).err, nil)
    end
    wait_hints(buf, {})
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

T.test("no action for links that a new note could not satisfy", function()
  local note = "[[p.png]] [a](../out.md) [b](.hidden/n.md) [[.obsidian/n]] [[node_modules/n]]\n"
    .. "[w](https://a.example) `[[code]]` plain [[../out]] [c](pic.jpg)"
  with_client({ ["a.md"] = note }, nil, function(client, buf)
    T.eq(actions(client, buf, 0, 0, 1, 60), {})
  end)
  -- GitHub links name the file exactly.
  with_client({ ["a.md"] = "[x](gone)" }, "gfm", function(client, buf)
    T.eq(actions(client, buf, 0, 1), {})
  end)
end)

T.test("creating is refused outside the root and in hidden or skipped folders", function()
  local outside = T.vault({ ["keep.md"] = "kept" })
  with_client({ ["a.md"] = "x" }, nil, function(client, buf, root)
    assert(vim.uv.fs_symlink(outside, root .. "/link"))
    local refused = {
      "../escape.md", outside .. "/abs.md", "link/n.md", ".obsidian/n.md",
      "node_modules/n.md", "n.txt", "a.md",
    }
    for _, rel in ipairs(refused) do
      assert(create(client, buf, rel).err, "not refused: " .. rel)
    end
    T.eq(vim.uv.fs_stat(vim.fs.dirname(root) .. "/escape.md"), nil)
    T.eq(vim.uv.fs_stat(outside .. "/abs.md"), nil)
    T.eq(vim.uv.fs_stat(outside .. "/n.md"), nil)
    T.eq(vim.uv.fs_stat(root .. "/.obsidian"), nil)
    T.eq(vim.uv.fs_stat(root .. "/node_modules"), nil)
    T.eq(vim.fn.readfile(root .. "/a.md"), { "x" })
  end)
end)

T.test("codeAction rejects percent-encoded NUL links without error", function()
  with_client({ ["a.md"] = "[z](%00.md)" }, nil, function(client, buf)
    T.eq(actions(client, buf, 0, 0, 0, 11), {})
  end)
end)

T.test("completion returns an empty list for an out-of-range line", function()
  with_client({ ["a.md"] = "[[b", ["b.md"] = "x" }, nil, function(client, buf)
    T.eq(request(client, buf, "textDocument/completion", 99, 0), {})
  end)
end)

T.test("completion works inside frontmatter containing %% or fences", function()
  local files = { ["a.md"] = "---\n%%\n[[be\n---\n", ["beta.md"] = "x" }
  with_client(files, nil, function(client, buf)
    T.eq(#request(client, buf, "textDocument/completion", 2, 4), 1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "---", "```", "[[be", "---" })
    T.eq(#request(client, buf, "textDocument/completion", 2, 4), 1)
  end)
end)

-- The server is driven directly, because a real client sends nothing after terminate.
T.test("the server spawns no timers after terminate", function()
  local root = T.vault({ ["a.md"] = "[[nope]]" })
  local ix = index.new(root, "obsidian")
  local buf = open(root .. "/a.md")
  local orig_start, orig_new_timer = vim.lsp.start, vim.uv.new_timer
  local captured, timers = nil, {}
  vim.lsp.start = function(cfg)
    captured = cfg
    return 1
  end
  local ok, err = pcall(function()
    lsp.start(buf, ix, root)
    vim.uv.new_timer = function()
      local timer = orig_new_timer()
      timers[#timers + 1] = timer
      return timer
    end
    local srv = captured.cmd({ notification = function() end, on_exit = function() end })
    srv.terminate()
    srv.notify("textDocument/didOpen", { textDocument = { uri = vim.uri_from_bufnr(buf) } })
    vim.wait(450)
    local alive = 0
    for _, timer in ipairs(timers) do
      if not timer:is_closing() then
        alive = alive + 1
      end
    end
    T.eq(alive, 0, "timer remained active after terminate")
  end)
  vim.lsp.start, vim.uv.new_timer = orig_start, orig_new_timer
  for _, timer in ipairs(timers) do
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(ok, err)
end)

T.test("starting for another root detaches the earlier rustim_notes client", function()
  local va = T.vault({ ["a.md"] = "# A\n" })
  local vb = T.vault({ ["b.md"] = "# B\n" })
  local ix_a = build(va, "obsidian")
  local ix_b = build(vb, "obsidian")
  local buf = open(va .. "/a.md")
  local client_a = attach(buf, ix_a, va)
  local client_b = attach(buf, ix_b, vb)
  local clients = vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" })
  local ok, err = pcall(function()
    T.eq(#clients, 1)
    T.eq(clients[1].root_dir, vb)
    lsp.detach(buf)
    T.eq(#vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }), 0)
  end)
  if not client_a:is_stopped() then
    stop(client_a)
  end
  if not client_b:is_stopped() then
    stop(client_b)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(ok, err)
end)

T.test("completion and documentSymbol reuse cached parse for unchanged changedtick", function()
  local parse = require("rustim.notes.parse")
  local root = T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "# Title\n\n[[\n" })
  local ix = build(root, "obsidian")
  local buf = open(root .. "/a.md")
  local client = attach(buf, ix, root)
  local orig_lines, orig_doc = parse.lines, parse.document
  local line_calls, doc_calls = 0, 0
  parse.lines = function(...)
    line_calls = line_calls + 1
    return orig_lines(...)
  end
  parse.document = function(...)
    doc_calls = doc_calls + 1
    return orig_doc(...)
  end
  local ok, err = pcall(function()
    request(client, buf, "textDocument/completion", 2, 2)
    request(client, buf, "textDocument/completion", 2, 2)
    T.eq(line_calls, 1)
    request(client, buf, "textDocument/documentSymbol", 0, 0)
    request(client, buf, "textDocument/documentSymbol", 0, 0)
    T.eq(doc_calls, 1)
  end)
  parse.lines, parse.document = orig_lines, orig_doc
  if not client:is_stopped() then
    stop(client)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(ok, err)
end)
