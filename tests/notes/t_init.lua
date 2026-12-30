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

T.test("FocusGained picks up a note written outside the editor", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "# A\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    local state = built(buf)
    local rel = "outside.md"
    vim.fn.writefile({ "# Outside" }, root .. "/" .. rel)
    T.eq(state.ix.docs[rel], nil)

    vim.api.nvim_exec_autocmds("FocusGained", {})
    assert(vim.wait(2000, function()
      return state.ix.docs[rel] ~= nil
    end), "new note was not indexed")
    T.eq(state.ix.docs[rel].headings[1].text, "Outside")
    wipe(buf)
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

T.test("visual gx asks before opening web URLs and refuses other schemes", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "smb://example.invalid/share\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)
    local map_x = vim.fn.maparg("gx", "x", false, true)
    T.eq(map_x.buffer, 1, "no buffer-local visual gx mapping")

    local input, ui_open, notify_fn = vim.ui.input, vim.ui.open, vim.notify
    local asked, opened, seen, answer = {}, {}, {}, "n"
    vim.ui.input = function(opts, cb)
      asked[#asked + 1] = opts.prompt
      cb(answer)
    end
    vim.ui.open = function(target)
      opened[#opened + 1] = target
    end
    vim.notify = function(msg)
      seen[#seen + 1] = msg
    end
    local ok, err = pcall(function()
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal viWgx")
      T.eq(opened, {})
      T.eq(#asked, 0)
      assert(table.concat(seen, "\n"):find("unsupported URL scheme", 1, true), "expected scheme refusal")

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "run.sh" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal viWgx")
      T.eq(opened, {})
      T.eq(#asked, 0)

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "https://example.invalid/page" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal viWgx")
      T.eq(opened, {})
      T.eq(#asked, 1)
      assert(asked[1]:find("https://example.invalid/page", 1, true))

      answer = "y"
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal viWgx")
      T.eq(opened, { "https://example.invalid/page" })
    end)
    vim.ui.input, vim.ui.open, vim.notify = input, ui_open, notify_fn
    wipe(buf)
    assert(ok, err)
  end)
end)

T.test("gx is guarded inside a real hover window opened with K", function()
  local files = {
    [".obsidian/app.json"] = "{}",
    ["a.md"] = "[[b]]\n[u](https://example.invalid/url)\n",
    ["b.md"] = "[bad](smb://example.invalid/share)\nsmb://example.invalid/raw\n[ok](https://example.invalid/ok)\n",
  }
  local root = uv.fs_realpath(T.vault(files))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)
    assert(vim.wait(2000, function()
      local clients = vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" })
      return #clients == 1 and clients[1].initialized == true
    end), "lsp client not initialized")

    local input, ui_open, notify_fn = vim.ui.input, vim.ui.open, vim.notify
    local ts_start = vim.treesitter.start
    local asked, opened, seen = {}, {}, {}
    vim.ui.input = function(opts, cb)
      asked[#asked + 1] = opts.prompt
      cb("n")
    end
    vim.ui.open = function(target)
      opened[#opened + 1] = target
    end
    vim.notify = function(msg)
      seen[#seen + 1] = msg
    end
    -- Clean headless runs have no markdown parser installed; keep syntax_on enabled
    -- so open_floating_preview takes the full markdown hover path.
    vim.treesitter.start = function() end

    local ok, err = pcall(function()
      -- Markdown hover opened from a wikilink.
      vim.api.nvim_win_set_cursor(0, { 1, 2 })
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        local w = vim.b[buf].lsp_floating_preview
        return w ~= nil and vim.api.nvim_win_is_valid(w)
      end), "markdown hover did not open")
      -- Pressing K again enters the hover window, as the user does.
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        return vim.api.nvim_get_current_buf() ~= buf
      end), "did not enter hover window")
      local hwin = vim.api.nvim_get_current_win()
      T.eq(vim.fn.maparg("gx", "n", false, true).buffer, 1, "hover missing buffer-local normal gx")
      T.eq(vim.fn.maparg("gx", "x", false, true).buffer, 1, "hover missing buffer-local visual gx")

      vim.api.nvim_win_set_cursor(hwin, { 1, 1 })
      vim.cmd("normal gx")
      T.eq(opened, {})
      assert(table.concat(seen, "\n"):find("unsupported URL scheme", 1, true), "expected scheme refusal in hover")

      seen = {}
      vim.api.nvim_win_set_cursor(hwin, { 2, 0 })
      vim.cmd("normal gx")
      T.eq(opened, {})

      seen = {}
      vim.api.nvim_win_set_cursor(hwin, { 2, 0 })
      vim.cmd("normal viWgx")
      T.eq(opened, {})
      assert(table.concat(seen, "\n"):find("unsupported URL scheme", 1, true), "expected visual scheme refusal in hover")

      vim.api.nvim_win_set_cursor(hwin, { 3, 1 })
      vim.cmd("normal gx")
      T.eq(opened, {})
      assert(#asked >= 1 and asked[#asked]:find("https://example.invalid/ok", 1, true), "expected prompt for https link")

      vim.api.nvim_win_close(hwin, true)
      asked, seen = {}, {}

      -- Plaintext hover opened from a URL link.
      vim.api.nvim_win_set_cursor(0, { 2, 1 })
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        local w = vim.b[buf].lsp_floating_preview
        return w ~= nil and vim.api.nvim_win_is_valid(w)
      end), "url hover did not open")
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        return vim.api.nvim_get_current_buf() ~= buf
      end), "did not enter url hover window")
      local uwin = vim.api.nvim_get_current_win()
      T.eq(vim.fn.maparg("gx", "n", false, true).buffer, 1, "url hover missing buffer-local normal gx")
      T.eq(vim.fn.maparg("gx", "x", false, true).buffer, 1, "url hover missing buffer-local visual gx")

      vim.api.nvim_win_set_cursor(uwin, { 1, 0 })
      vim.cmd("normal gx")
      T.eq(opened, {})
      assert(#asked == 1 and asked[1]:find("https://example.invalid/url", 1, true), "expected prompt in url hover")
      vim.api.nvim_win_close(uwin, true)
    end)

    vim.ui.input, vim.ui.open, vim.notify = input, ui_open, notify_fn
    vim.treesitter.start = ts_start
    wipe(buf)
    assert(ok, err)
  end)
end)

T.test("gx refuses a relative link inside a hover window", function()
  local files = {
    [".obsidian/app.json"] = "{}",
    ["a.md"] = "[[b]]\n",
    ["b.md"] = "[rel](c.md)\n",
    ["c.md"] = "# C\n",
  }
  local root = uv.fs_realpath(T.vault(files))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)
    assert(vim.wait(2000, function()
      local clients = vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" })
      return #clients == 1 and clients[1].initialized == true
    end), "lsp client not initialized")

    local ui_open, notify_fn, definition = vim.ui.open, vim.notify, vim.lsp.buf.definition
    local ts_start = vim.treesitter.start
    local opened, seen, jumped = {}, {}, 0
    vim.ui.open = function(target)
      opened[#opened + 1] = target
    end
    vim.notify = function(msg)
      seen[#seen + 1] = msg
    end
    vim.lsp.buf.definition = function()
      jumped = jumped + 1
    end
    -- Clean headless runs have no markdown parser installed.
    vim.treesitter.start = function() end

    local ok, err = pcall(function()
      vim.api.nvim_win_set_cursor(0, { 1, 2 })
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        local w = vim.b[buf].lsp_floating_preview
        return w ~= nil and vim.api.nvim_win_is_valid(w)
      end), "hover did not open")
      vim.lsp.buf.hover()
      assert(vim.wait(2000, function()
        return vim.api.nvim_get_current_buf() ~= buf
      end), "did not enter hover window")
      local hwin = vim.api.nvim_get_current_win()
      T.eq(vim.api.nvim_buf_get_lines(0, 0, 1, false), { "[rel](c.md)" })

      vim.api.nvim_win_set_cursor(hwin, { 1, 1 })
      vim.cmd("normal gx")
      assert(table.concat(seen, "\n"):find("cannot follow relative link from hover", 1, true), "expected relative link refusal")
      T.eq(jumped, 0)
      T.eq(opened, {})
      vim.api.nvim_win_close(hwin, true)
    end)

    vim.ui.open, vim.notify, vim.lsp.buf.definition = ui_open, notify_fn, definition
    vim.treesitter.start = ts_start
    wipe(buf)
    assert(ok, err)
  end)
end)

T.test("saveas into another vault detaches the earlier rustim_notes client", function()
  local va = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "# A\n" }))
  local vb = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}" }))
  with_setup(function()
    local buf = open(va .. "/a.md")
    built(buf)
    assert(vim.wait(1000, function()
      return #vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }) == 1
    end))
    vim.cmd("silent saveas " .. vim.fn.fnameescape(vb .. "/b.md"))
    assert(vim.wait(1000, function()
      local clients = vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" })
      return #clients == 1 and clients[1].root_dir == vb
    end))
    local clients = vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" })
    T.eq(#clients, 1)
    T.eq(clients[1].root_dir, vb)
    wipe(buf)
  end)
end)

T.test("saveas into HOME detaches the earlier rustim_notes client", function()
  local va = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "hello\n" }))
  local home = uv.fs_realpath(T.vault({}))
  local old_home = vim.env.HOME
  vim.env.HOME = home
  local ok, err = pcall(with_setup, function()
    local buf = open(va .. "/a.md")
    built(buf)
    assert(vim.wait(1000, function()
      return #vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }) == 1
    end))
    vim.cmd("silent saveas " .. vim.fn.fnameescape(home .. "/private.md"))
    vim.wait(300)
    T.eq(#vim.lsp.get_clients({ bufnr = buf, name = "rustim_notes" }), 0)
    T.eq(notes.state(buf).ix, nil)
    wipe(buf)
  end)
  vim.env.HOME = old_home
  assert(ok, err)
end)

T.test(":Notes flavor re-parses a standalone note immediately", function()
  local root = uv.fs_realpath(T.vault({ ["a.md"] = "[[other]] #tag\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    local st = notes.state(buf)
    T.eq(st.flavor, "gfm")
    vim.cmd("Notes flavor obsidian")
    local doc = st.ix.docs[st.rel]
    T.eq(st.flavor, "obsidian")
    T.eq(st.ix.flavor, "obsidian")
    assert(#doc.links > 0, "expected wikilink parsed under obsidian flavor")
    assert(#doc.tags > 0, "expected tag parsed under obsidian flavor")
    wipe(buf)
  end)
end)

T.test(":Notes flavor re-parses unsaved vault notes and waits for rebuild", function()
  local root = uv.fs_realpath(T.vault({ [".git/HEAD"] = "", ["a.md"] = "[[b]]\n", ["b.md"] = "b\n" }))
  with_setup(function()
    vim.cmd.edit(vim.fn.fnameescape(root .. "/a.md"))
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "draft" })
    vim.bo[buf].filetype = "markdown"
    local st = built(buf)
    local ix = st.ix
    T.eq(ix.flavor, "gfm")
    T.eq(ix.dirty["a.md"], true)

    vim.cmd("Notes flavor obsidian")
    T.eq(ix.ready, false, "ix.ready must be false while rebuilding after flavor switch")

    local waited_ready = nil
    local pickers = require("rustim.notes.pickers")
    local orig_tags = pickers.tags
    pickers.tags = function(ctx)
      waited_ready = ctx.ix.ready
    end
    local ok, err = pcall(function()
      vim.cmd("Notes tags")
      assert(vim.wait(10000, function()
        return ix.ready and ix.job == nil and waited_ready ~= nil
      end), "rebuild or queued command did not finish")
    end)
    pickers.tags = orig_tags
    assert(ok, err)

    T.eq(waited_ready, true)
    assert(#ix.docs["a.md"].links > 0, "unsaved note was not re-parsed under obsidian flavor")
    local rename = require("rustim.notes.rename")
    local plan = assert(rename.plan(ix, { kind = "note", from = "b.md", to = "c.md" }))
    assert(plan.edits["a.md"] ~= nil, "rename missed link in unsaved note after flavor switch")
    local res = rename.apply(ix, plan)
    assert(#res.failed > 0, "rename must refuse to touch unsaved note")
    wipe(buf)
  end)
end)

T.test("SSH buffers get only the render key and guarded gx", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "# A\n" }))
  local old_vault = vim.env.RUSTIM_NOTES_VAULT
  vim.env.RUSTIM_NOTES_VAULT = root
  local ok_outer, err_outer = pcall(with_setup, function()
    local seen, prompts, opened = {}, {}, nil
    local orig_notify, orig_input, orig_open = vim.notify, vim.ui.input, vim.ui.open
    vim.notify = function(msg)
      seen[#seen + 1] = msg
    end
    vim.ui.input = function(o, cb)
      prompts[#prompts + 1] = o.prompt
      cb("n")
    end
    vim.ui.open = function(p)
      opened = p
    end

    local function said(part)
      return vim.wait(2000, function()
        return table.concat(seen, "\n"):find(part, 1, true) ~= nil
      end)
    end

    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, "rustim-ssh://host/srv/a.md")
    vim.bo[buf].buftype = "acwrite"
    vim.api.nvim_set_current_buf(buf)
    vim.bo[buf].filetype = "markdown"

    local ok, err = pcall(function()
      T.eq(vim.fn.maparg(" nv", "n", false, true).buffer, 1, "missing render toggle key")
      T.eq(vim.fn.maparg("gx", "n", false, true).buffer, 1, "missing normal gx")
      T.eq(vim.fn.maparg("gx", "x", false, true).buffer, 1, "missing visual gx")
      for _, key in ipairs({ "b", "t", "r", "i", "x", "f" }) do
        T.eq(vim.fn.maparg(" n" .. key, "n", false, true).buffer, nil, "unexpected key on SSH buffer: " .. key)
      end

      vim.cmd("Notes backlinks")
      assert(said("current buffer is not a note in the vault"))
      vim.cmd("Notes rename")
      assert(said("current buffer is not an indexed note"))

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "[x](smb://example.invalid/share)" })
      vim.api.nvim_win_set_cursor(0, { 1, 1 })
      vim.cmd("normal gx")
      T.eq(opened, nil)
      assert(said("unsupported URL scheme"))

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "[x](https://example.invalid/)" })
      vim.api.nvim_win_set_cursor(0, { 1, 1 })
      vim.cmd("normal gx")
      T.eq(opened, nil)
      assert(table.concat(prompts, "\n"):find("Open URL: https://example.invalid/", 1, true))
    end)

    vim.notify, vim.ui.input, vim.ui.open = orig_notify, orig_input, orig_open
    wipe(buf)
    assert(ok, err)
  end)
  vim.env.RUSTIM_NOTES_VAULT = old_vault
  assert(ok_outer, err_outer)
end)

T.test("checkbox passes the buffer flavor profile and rename/new pass changed", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "- item\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)

    local actions = require("rustim.notes.actions")
    local orig_toggle = actions.toggle_task
    local seen_profiles = {}
    actions.toggle_task = function(_, _, profile)
      seen_profiles[#seen_profiles + 1] = profile and profile.name or nil
    end

    local lsp = require("rustim.notes.lsp")
    local orig_republish = lsp.republish
    local republished = 0
    lsp.republish = function()
      republished = republished + 1
    end

    local rename = require("rustim.notes.rename")
    local orig_rename_ui = rename.ui
    local rename_ctx = nil
    rename.ui = function(ctx)
      rename_ctx = ctx
    end

    local pickers = require("rustim.notes.pickers")
    local orig_create, orig_open_note = pickers.create_note, pickers.open_note
    pickers.create_note = function()
      return "new.md", nil
    end
    pickers.open_note = function()
      return true
    end
    local orig_input = vim.ui.input
    vim.ui.input = function(_, cb)
      cb("new")
    end

    local ok, err = pcall(function()
      vim.cmd("Notes checkbox")
      vim.cmd("Notes flavor gfm")
      local st = notes.state(buf)
      assert(vim.wait(2000, function()
        return st.ix.ready
      end))
      vim.cmd("Notes checkbox")
      T.eq(seen_profiles, { "obsidian", "gfm" })

      vim.cmd("Notes rename")
      assert(rename_ctx and type(rename_ctx.changed) == "function", "rename ctx missing changed callback")
      local before = republished
      rename_ctx.changed()
      assert(republished > before, "rename ctx.changed did not republish")

      before = republished
      vim.cmd("Notes new")
      assert(republished > before, "new note did not republish")
    end)

    actions.toggle_task = orig_toggle
    lsp.republish = orig_republish
    rename.ui = orig_rename_ui
    pickers.create_note, pickers.open_note = orig_create, orig_open_note
    vim.ui.input = orig_input
    wipe(buf)
    assert(ok, err)
  end)
end)

T.test("which-key group Notes is registered only when rustim_notes is not false", function()
  local specs = dofile("lua/plugins/ui.lua")
  local wk
  for _, spec in ipairs(specs) do
    if spec[1] == "folke/which-key.nvim" then
      wk = spec
      break
    end
  end
  assert(wk, "which-key spec not found in lua/plugins/ui.lua")

  local function has_notes_group(opts)
    for _, item in ipairs(opts.spec) do
      if item[1] == "<leader>n" or item.group == "Notes" then
        return true
      end
    end
    return false
  end

  local old = vim.g.rustim_notes
  local ok, err = pcall(function()
    vim.g.rustim_notes = false
    T.eq(has_notes_group(wk.opts()), false)

    vim.g.rustim_notes = nil
    T.eq(has_notes_group(wk.opts()), true)

    vim.g.rustim_notes = { vault = "/tmp" }
    T.eq(has_notes_group(wk.opts()), true)
  end)
  vim.g.rustim_notes = old
  assert(ok, err)
end)

T.test("index_for upgrades partial index and flavor changes on reopen", function()
  local root = uv.fs_realpath(T.vault({ ["a.md"] = "[[b]]\n", ["b.md"] = "# B\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    T.eq(notes.state(buf).ix.partial, true)
    vim.fn.mkdir(root .. "/.obsidian", "p")
    vim.cmd("bwipeout!")
    buf = open(root .. "/a.md")
    local st = built(buf)
    T.eq(st.ix.partial, false)
    T.eq(st.flavor, "obsidian")
    assert(st.ix.docs["b.md"], "vault should be indexed after upgrade")
  end)
end)

T.test("gx ignores URLs inside fenced code blocks", function()
  local root = uv.fs_realpath(T.vault({ [".git/HEAD"] = "", ["a.md"] = "```\nhttps://example.com\n```\n" }))
  with_setup(function()
    local buf = open(root .. "/a.md")
    built(buf)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    local prompted
    local old_input = vim.ui.input
    vim.ui.input = function(opts, cb)
      prompted = opts.prompt
      cb("n")
    end
    local ok, err = pcall(function()
      vim.cmd("normal gx")
    end)
    vim.ui.input = old_input
    assert(ok, err)
    T.eq(prompted, nil)
  end)
end)

T.test("configured vault is not split by nested repository marker", function()
  local root = uv.fs_realpath(T.vault({ ["a.md"] = "[[n]]\n", ["sub/.git/HEAD"] = "", ["sub/n.md"] = "# N\n" }))
  local old = vim.g.rustim_notes
  local old_env = vim.env.RUSTIM_NOTES_VAULT
  vim.env.RUSTIM_NOTES_VAULT = nil
  vim.g.rustim_notes = { vault = root }
  local ok, err = pcall(with_setup, function()
    local buf = open(root .. "/sub/n.md")
    local st = built(buf)
    T.eq(st.root, root)
    assert(st.ix.docs["a.md"], "outer note must stay in configured vault index")
  end)
  vim.g.rustim_notes = old
  vim.env.RUSTIM_NOTES_VAULT = old_env
  assert(ok, err)
end)

T.test("TextChangedI triggers blink.cmp on forward-typed [[ and ](", function()
  local root = uv.fs_realpath(T.vault({ [".obsidian/app.json"] = "{}", ["a.md"] = "\n" }))
  local old_blink = package.loaded["blink.cmp"]
  local calls, visible = {}, false
  package.loaded["blink.cmp"] = {
    is_menu_visible = function()
      return visible
    end,
    show = function(opts)
      calls[#calls + 1] = opts
    end,
  }
  local ok, err = pcall(with_setup, function()
    local buf = open(root .. "/a.md")
    built(buf)

    local function step(line, col)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { line })
      vim.api.nvim_win_set_cursor(0, { 1, col })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
      visible = false
      vim.wait(50)
    end

    -- Obsidian: typing [[ with autopairs turning [ -> [] then [[ -> [[]] triggers once.
    step("[]", 1)
    T.eq(#calls, 0)
    step("[[]]", 2)
    T.eq(#calls, 1)
    T.eq(calls[1], { providers = { "lsp" } })

    -- Backspacing from [[a]] to [[]] does not re-trigger.
    step("[[a]]", 3)
    calls = {}
    step("[[]]", 2)
    T.eq(#calls, 0)

    -- A stale menu visible during TextChangedI that closes before the scheduled check still triggers.
    step("[x]", 3)
    T.eq(#calls, 0)
    visible = true
    step("[x]()", 4)
    T.eq(#calls, 1)
    T.eq(calls[1], { providers = { "lsp" } })

    -- First key after InsertEnter (e.g. `A(` after existing `[x]`) triggers too.
    calls = {}
    vim.api.nvim_exec_autocmds("InsertLeave", { buffer = buf })
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "[x]" })
    vim.api.nvim_win_set_cursor(0, { 1, 3 })
    vim.api.nvim_exec_autocmds("InsertEnter", { buffer = buf })
    step("[x]()", 4)
    T.eq(#calls, 1)

    -- GFM: [[ does not trigger, ]( still does.
    vim.cmd("Notes flavor gfm")
    calls = {}
    step("[]", 1)
    step("[[]]", 2)
    T.eq(#calls, 0)
    step("[x]", 3)
    step("[x]()", 4)
    T.eq(#calls, 1)
  end)
  package.loaded["blink.cmp"] = old_blink
  assert(ok, err)
end)
