local T = require("helpers")
local notes = require("rustim.notes")

local uv = vim.uv

local function open(path)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].filetype = "markdown"
  return buf
end

local function wipe(buf)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    client:stop(true)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- Setup is global, so every test starts from a fresh one and leaves none behind.
local function with_setup(fn)
  vim.g.mapleader = " "
  notes.setup()
  local ok, err = pcall(fn)
  vim.api.nvim_del_augroup_by_name("rustim.notes")
  pcall(vim.api.nvim_del_user_command, "Notes")
  for _, key in ipairs({ "o", "n", "d", "s" }) do
    pcall(vim.keymap.del, "n", " n" .. key)
  end
  assert(ok, err)
end

local function built(buf)
  local state = assert(notes.state(buf), "buffer is not attached")
  assert(vim.wait(2000, function()
    return state.ix.ready
  end), "index was not built")
  return state
end

T.test("setup loads no other notes module before a note is opened", function()
  -- Notes left open by other tests would be attached by setup, as they should.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].filetype == "markdown" then
      wipe(buf)
    end
  end
  local loaded = {}
  for name, module in pairs(package.loaded) do
    if name:find("^rustim%.notes%.") then
      loaded[name] = module
      package.loaded[name] = nil
    end
  end
  local ok, err = pcall(with_setup, function()
    for name in pairs(package.loaded) do
      assert(not name:find("^rustim%.notes%."), "loaded at startup: " .. name)
    end
  end)
  for name, module in pairs(loaded) do
    package.loaded[name] = module
  end
  assert(ok, err)
end)

T.test("setup does nothing when notes are turned off", function()
  vim.g.rustim_notes = false
  notes.setup()
  vim.g.rustim_notes = nil
  T.eq(vim.fn.exists(":Notes"), 0)
end)

T.test("a note in a vault gets rendering, the server, keys and an index that follows edits", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "# A\n", ["sub/b.md"] = "# B\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    local state = built(buf)
    T.eq({ state.root, state.rel, state.flavor }, { root, "a.md", "obsidian" })
    T.eq(#vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }), 1)
    T.eq(vim.fn.maparg(" nx", "n", false, true).buffer, 1)
    assert(state.ix.docs["sub/b.md"], "vault was not indexed")

    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Unsaved", "- item" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert(vim.wait(2000, function()
      return state.ix.dirty["a.md"] == true
    end), "edit was not indexed")
    T.eq(state.ix.docs["a.md"].headings[1].text, "Unsaved")

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("Notes checkbox")
    T.eq(vim.api.nvim_buf_get_lines(buf, 1, 2, false), { "- [ ] item" })

    wipe(buf)
    T.eq(state.ix.docs["a.md"].headings[1].text, "A", "discarded text stayed in the index")
  end)
end)

T.test("a folder without a vault marker is not scanned", function()
  local root = uv.fs_realpath(T.vault({ ["a.md"] = "# A\n", ["b.md"] = "# B\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    local state = notes.state(buf)
    T.eq(state.ix.partial, true)
    T.eq(vim.tbl_keys(state.ix.docs), { "a.md" })
    wipe(buf)
  end)
end)

T.test("a note directly in HOME is rendered but never indexed", function()
  local root = uv.fs_realpath(T.vault({ ["a.md"] = "# A\n" }))
  local old = vim.env.HOME
  vim.env.HOME = root
  local ok, err = pcall(with_setup, function()
    local buf = open(root .. "/a.md")
    T.eq(notes.state(buf), { flavor = "gfm" })
    T.eq(#vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }), 0)
    wipe(buf)
  end)
  vim.env.HOME = old
  assert(ok, err)
end)

T.test("a remote buffer is only rendered", function()
  with_setup(function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, "rustim-ssh://host/srv/a.md")
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].filetype = "markdown"
    T.eq(notes.state(buf), { flavor = "gfm" })
    T.eq(#vim.lsp.get_clients({ bufnr = buf }), 0)
    wipe(buf)
  end)
end)

T.test("gx asks before opening an address and never opens a file", function()
  local root = uv.fs_realpath(T.vault({ [".git/HEAD"] = "", ["a.md"] = "[x](https://example.com) [y](run.sh)\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)
    local input, ui_open, definition = vim.ui.input, vim.ui.open, vim.lsp.buf.definition
    local asked, opened, jumped = {}, {}, 0
    vim.ui.input = function(opts, cb)
      asked[#asked + 1] = opts.prompt
      cb("n")
    end
    vim.ui.open = function(target)
      opened[#opened + 1] = target
    end
    vim.lsp.buf.definition = function()
      jumped = jumped + 1
    end
    local gx = vim.fn.maparg("gx", "n", false, true).callback
    local ok, err = pcall(function()
      vim.api.nvim_win_set_cursor(0, { 1, 1 })
      gx()
      vim.api.nvim_win_set_cursor(0, { 1, 28 })
      gx()
    end)
    vim.ui.input, vim.ui.open, vim.lsp.buf.definition = input, ui_open, definition
    assert(ok, err)
    T.eq(#asked, 1)
    assert(asked[1]:find("https://example.com", 1, true))
    T.eq(opened, {})
    T.eq(jumped, 1)
    wipe(buf)
  end)
end)

T.test(":Notes completes its subcommands and flavors", function()
  with_setup(function()
    T.eq(vim.fn.getcompletion("Notes ta", "cmdline"), { "tags" })
    T.eq(vim.fn.getcompletion("Notes flavor ", "cmdline"), { "gfm", "obsidian" })
  end)
end)
