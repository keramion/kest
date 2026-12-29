local T = require("helpers")
local uv = vim.uv
local vault = require("rustim.notes.vault")

local function symlink(target, path)
  local ok, err = uv.fs_symlink(target, path)
  assert(ok, "fs_symlink failed: " .. tostring(err))
end

local function make_buf(opts)
  local buf = vim.api.nvim_create_buf(false, false)
  if opts.name ~= nil then
    vim.api.nvim_buf_set_name(buf, opts.name)
  end
  if opts.buftype ~= nil then
    vim.bo[buf].buftype = opts.buftype
  end
  if opts.remote_uri ~= nil then
    vim.b[buf].rustim_remote_uri = opts.remote_uri
  end
  return buf
end

local function with_buf(opts, fn)
  local buf = make_buf(opts)
  local ok, err = pcall(fn, buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  if not ok then error(err, 0) end
end

T.test("inside accepts existing file and vault root", function()
  local root = T.vault({ ["a.md"] = "hello", ["sub/b.md"] = "world" })
  T.eq(vault.inside(root, root .. "/a.md"), root .. "/a.md")
  T.eq(vault.inside(root, "sub/b.md"), root .. "/sub/b.md")
  T.eq(vault.inside(root, root), root)
end)

T.test("inside rejects .. traversal and empty or NUL inputs", function()
  local root = T.vault({ ["a.md"] = "hello", ["sub/b.md"] = "world" })
  T.eq(vault.inside(root, "../x"), nil)
  T.eq(vault.inside(root, ".."), nil)
  T.eq(vault.inside(root, root .. "/../x"), nil)
  T.eq(vault.inside(root, root .. "/sub/../a.md"), nil)
  T.eq(vault.inside(root, root .. "/missing/../a.md"), nil)
  T.eq(vault.inside(root, ""), nil)
  T.eq(vault.inside(root, nil), nil)
  T.eq(vault.inside(nil, "a.md"), nil)
  T.eq(vault.inside(root, root .. "/a\0.md"), nil)
end)

T.test("inside allows filenames containing double dots as non-components", function()
  local root = T.vault({ ["a..b.md"] = "ok", ["..hidden.md"] = "ok" })
  T.eq(vault.inside(root, root .. "/a..b.md"), root .. "/a..b.md")
  T.eq(vault.inside(root, root .. "/..hidden.md"), root .. "/..hidden.md")
end)

T.test("inside rejects outside paths and prefix-sibling directories", function()
  local base = T.vault({ ["vault/a.md"] = "in", ["vault2/b.md"] = "out" })
  local root = base .. "/vault"
  T.eq(vault.inside(root, base .. "/vault2/b.md"), nil)
  T.eq(vault.inside(root, "/etc/hosts"), nil)
end)

T.test("inside rejects symlink pointing out", function()
  local root = T.vault({ ["a.md"] = "in" })
  local outside = T.vault({ ["secret.md"] = "out" })
  symlink(outside .. "/secret.md", root .. "/escape.md")
  symlink(outside, root .. "/escape_dir")
  T.eq(vault.inside(root, root .. "/escape.md"), nil)
  T.eq(vault.inside(root, root .. "/escape_dir"), nil)
  T.eq(vault.inside(root, root .. "/escape_dir/"), nil)
  T.eq(vault.inside(root, root .. "/escape_dir/secret.md"), nil)
  T.eq(vault.inside(root, root .. "/escape_dir/missing/new.md"), nil)
end)

T.test("inside rejects dangling symlinks and symlink loops", function()
  local root = T.vault({ ["a.md"] = "in" })
  local outside = T.vault({})
  symlink(outside .. "/missing.md", root .. "/dangling_out.md")
  symlink(outside .. "/missing_dir", root .. "/dangling_dir")
  symlink(root .. "/missing_in.md", root .. "/dangling_in.md")
  symlink(root .. "/loop_b", root .. "/loop_a")
  symlink(root .. "/loop_a", root .. "/loop_b")
  T.eq(vault.inside(root, root .. "/dangling_out.md"), nil)
  T.eq(vault.inside(root, root .. "/dangling_out.md/"), nil)
  T.eq(vault.inside(root, root .. "/dangling_dir/child/new.md"), nil)
  T.eq(vault.inside(root, root .. "/dangling_in.md"), nil)
  T.eq(vault.inside(root, root .. "/loop_a"), nil)
end)

T.test("inside allows symlink staying inside vault", function()
  local root = T.vault({ ["real/target.md"] = "ok" })
  symlink(root .. "/real/target.md", root .. "/alias.md")
  symlink(root .. "/real", root .. "/dir_alias")
  T.eq(vault.inside(root, root .. "/alias.md"), root .. "/real/target.md")
  T.eq(vault.inside(root, root .. "/dir_alias/target.md"), root .. "/real/target.md")
  T.eq(vault.inside(root, root .. "/dir_alias/new/child.md"), root .. "/real/new/child.md")
end)

T.test("inside handles missing parent chain and symlinked vault root", function()
  local real_root = T.vault({ ["a.md"] = "ok" })
  local link_parent = T.vault({})
  local link_root = link_parent .. "/vault_link"
  symlink(real_root, link_root)
  T.eq(vault.inside(real_root, real_root .. "/new/deep/nested/note.md"),
    real_root .. "/new/deep/nested/note.md")
  T.eq(vault.inside(link_root, link_root .. "/missing/dir/note.md"),
    real_root .. "/missing/dir/note.md")
end)

T.test("inside does not expand env vars or tilde in filenames", function()
  local root = T.vault({ ["$HOME/a.md"] = "literal", ["~/b.md"] = "literal" })
  T.eq(vault.inside(root, root .. "/$HOME/a.md"), root .. "/$HOME/a.md")
  T.eq(vault.inside(root, "$HOME/a.md"), root .. "/$HOME/a.md")
  T.eq(vault.inside(root, root .. "/~/b.md"), root .. "/~/b.md")
end)

T.test("writable allows valid markdown paths including missing parents", function()
  local root = T.vault({ ["a.md"] = "ok" })
  local p, err = vault.writable(root, "a.md")
  T.eq(p, root .. "/a.md")
  T.eq(err, nil)

  local nested, nerr = vault.writable(root, "sub/deep/note.md")
  T.eq(nested, root .. "/sub/deep/note.md")
  T.eq(nerr, nil)
end)

T.test("writable rejects dot components including .obsidian/a.md", function()
  local root = T.vault({ [".obsidian/a.md"] = "cfg", ["sub/.hidden/a.md"] = "x" })
  for _, rel in ipairs({
    ".obsidian/a.md",
    ".obsidian/plugins/p.md",
    ".git/a.md",
    "sub/.hidden/a.md",
    "sub/.a.md",
    ".md",
  }) do
    local p, err = vault.writable(root, rel)
    T.eq(p, nil, "expected nil for " .. rel)
    T.eq(type(err), "string", "expected error message for " .. rel)
  end
end)

T.test("writable allows dot directory in vault root itself", function()
  local base = T.vault({ [".notes/a.md"] = "ok" })
  local p, err = vault.writable(base .. "/.notes", "a.md")
  T.eq(p, base .. "/.notes/a.md")
  T.eq(err, nil)
end)

T.test("writable rejects non-md, traversal, absolute, and symlink escapes", function()
  local root = T.vault({
    ["a.md"] = "ok",
    ["target.txt"] = "txt",
    [".obsidian/config.md"] = "cfg",
  })
  local outside = T.vault({ ["out.md"] = "out" })
  symlink(outside .. "/out.md", root .. "/escape.md")
  symlink(outside .. "/missing.md", root .. "/dangling.md")
  symlink(root .. "/.obsidian", root .. "/obs_alias")
  symlink(root .. "/target.txt", root .. "/sneaky.md")

  for _, rel in ipairs({
    "note.txt",
    "note.md.bak",
    "note.mdx",
    "note.MD",
    "../a.md",
    "sub/../a.md",
    "./a.md",
    root .. "/a.md",
    "~/a.md",
    "escape.md",
    "dangling.md",
    "obs_alias/config.md",
    "sneaky.md",
    "",
    "bad\0.md",
  }) do
    local p, err = vault.writable(root, rel)
    T.eq(p, nil, "expected nil for " .. rel)
    T.eq(type(err), "string", "expected error message for " .. rel)
  end
end)

T.test("local_path returns real path for plain local files", function()
  local root = T.vault({ ["a.md"] = "ok" })
  with_buf({ name = root .. "/a.md" }, function(buf)
    T.eq(vault.local_path(buf), root .. "/a.md")
  end)
  with_buf({ name = root .. "/new/unsaved.md" }, function(buf)
    T.eq(vault.local_path(buf), root .. "/new/unsaved.md")
  end)
end)

T.test("local_path refuses invalid buffers, non-empty buftype, empty name, URIs, and remote vars", function()
  local root = T.vault({ ["a.md"] = "ok" })
  T.eq(vault.local_path(999999), nil)

  for _, bt in ipairs({ "nofile", "acwrite", "nowrite", "help", "prompt", "quickfix" }) do
    with_buf({ name = root .. "/a.md", buftype = bt }, function(buf)
      T.eq(vault.local_path(buf), nil, "expected nil for buftype=" .. bt)
    end)
  end

  with_buf({ name = "" }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)

  for _, uri in ipairs({
    "rustim-ssh://host/srv/a.md",
    "scp://host/a.md",
    "oil:///tmp/a",
    "http://example.com/a.md",
    "zipfile:///tmp/a.zip::b.md",
  }) do
    with_buf({ name = uri }, function(buf)
      T.eq(vault.local_path(buf), nil, "expected nil for uri=" .. uri)
    end)
  end

  with_buf({ name = root .. "/a.md", remote_uri = "rustim-ssh://host/a.md" }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
  with_buf({ name = root .. "/a.md", remote_uri = "" }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
end)

T.test("local_path refuses paths under stdpath run/state rustim-remote", function()
  local run_base = vim.fn.stdpath("run")
  local state_base = vim.fn.stdpath("state")
  local state_remote = state_base .. "/rustim-remote"
  local state_file = state_remote .. "/buf-test.md"
  vim.fn.mkdir(state_remote, "p")
  local fd = assert(uv.fs_open(state_file, "w", 420))
  assert(uv.fs_write(fd, "remote mirror", 0))
  assert(uv.fs_close(fd))

  local root = T.vault({ ["ok.md"] = "ok" })
  symlink(state_file, root .. "/to_remote.md")

  with_buf({ name = state_file }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
  with_buf({ name = state_remote }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
  with_buf({ name = root .. "/to_remote.md" }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
  with_buf({ name = run_base .. "/rustim-remote/buf-1.tmp" }, function(buf)
    T.eq(vault.local_path(buf), nil)
  end)
  with_buf({ name = state_base .. "/rustim-remote-extra/ok.md" }, function(buf)
    T.eq(vault.local_path(buf), assert(uv.fs_realpath(state_base)) .. "/rustim-remote-extra/ok.md")
  end)
end)

local function read_raw(path)
  local fd = assert(uv.fs_open(path, "r", 0))
  local st = assert(uv.fs_fstat(fd))
  local data = st.size > 0 and assert(uv.fs_read(fd, st.size, 0)) or ""
  assert(uv.fs_close(fd))
  return data
end

local function with_cfg(g_val, env_val, fn)
  local old_g = vim.g.rustim_notes
  local old_env = vim.env.RUSTIM_NOTES_VAULT
  vim.g.rustim_notes = g_val
  vim.env.RUSTIM_NOTES_VAULT = env_val
  local ok, err = pcall(fn)
  vim.g.rustim_notes = old_g
  vim.env.RUSTIM_NOTES_VAULT = old_env
  if not ok then error(err, 0) end
end

T.test("root_for returns realpath root and flavor from flavor.detect", function()
  local obs = T.vault({ [".obsidian/app.json"] = "{}", ["notes/a.md"] = "hi" })
  local gfm = T.vault({ [".git/HEAD"] = "ref: refs/heads/main\n", ["docs/b.md"] = "hi" })
  local link_parent = T.vault({})
  local obs_link = link_parent .. "/obs_link"
  symlink(obs, obs_link)

  T.eq(vault.root_for(obs .. "/notes/a.md"), { root = obs, flavor = "obsidian" })
  T.eq(vault.root_for(obs .. "/missing/deep/new.md"), { root = obs, flavor = "obsidian" })
  T.eq(vault.root_for(obs_link .. "/notes/a.md"), { root = obs, flavor = "obsidian" })
  T.eq(vault.root_for(gfm .. "/docs/b.md"), { root = gfm, flavor = "gfm" })
end)

T.test("root_for returns nil without a marker or for invalid input", function()
  local plain = T.vault({ ["a.md"] = "no marker" })
  T.eq(vault.root_for(plain .. "/a.md"), nil)
  T.eq(vault.root_for(""), nil)
  T.eq(vault.root_for(nil), nil)
end)

T.test("write_new creates new file and missing nested folders", function()
  local root = T.vault({})
  local ok, err = vault.write_new(root, "top.md", "hello\n")
  T.eq(ok, true)
  T.eq(err, nil)
  T.eq(read_raw(root .. "/top.md"), "hello\n")

  local nok, nerr = vault.write_new(root, "sub/deep/note.md", "# Title\n")
  T.eq(nok, true)
  T.eq(nerr, nil)
  T.eq(read_raw(root .. "/sub/deep/note.md"), "# Title\n")

  local eok, eerr = vault.write_new(root, "empty.md", "")
  T.eq(eok, true)
  T.eq(eerr, nil)
  T.eq(read_raw(root .. "/empty.md"), "")
end)

T.test("write_new refuses to overwrite existing files or targets of internal symlinks", function()
  local root = T.vault({ ["existing.md"] = "keep me" })
  symlink(root .. "/existing.md", root .. "/alias.md")

  local ok, err = vault.write_new(root, "existing.md", "overwrite")
  T.eq(ok, false)
  T.eq(type(err), "string")
  T.eq(read_raw(root .. "/existing.md"), "keep me")

  local aok, aerr = vault.write_new(root, "alias.md", "overwrite")
  T.eq(aok, false)
  T.eq(type(aerr), "string")
  T.eq(read_raw(root .. "/existing.md"), "keep me")
end)

T.test("write_new refuses symlinked parent pointing outside vault", function()
  local root = T.vault({})
  local outside = T.vault({})
  symlink(outside, root .. "/escape_dir")

  local ok, err = vault.write_new(root, "escape_dir/new.md", "bad")
  T.eq(ok, false)
  T.eq(type(err), "string")
  T.eq(uv.fs_stat(outside .. "/new.md"), nil)

  local nok, nerr = vault.write_new(root, "escape_dir/nested/new.md", "bad")
  T.eq(nok, false)
  T.eq(type(nerr), "string")
  T.eq(uv.fs_stat(outside .. "/nested"), nil)
end)

T.test("write_new refuses invalid targets without creating folders", function()
  local root = T.vault({ [".obsidian/app.json"] = "{}", ["blocker"] = "file" })
  symlink(root .. "/.obsidian", root .. "/obs_alias")

  for _, rel in ipairs({
    ".obsidian/new.md",
    "sub/.hidden/new.md",
    "obs_alias/new.md",
    "sub/note.txt",
    "../outside.md",
    "blocker/child.md",
  }) do
    local ok, err = vault.write_new(root, rel, "x")
    T.eq(ok, false, "expected failure for " .. rel)
    T.eq(type(err), "string", "expected error string for " .. rel)
  end
  T.eq(uv.fs_stat(root .. "/sub"), nil)
  T.eq(uv.fs_stat(root .. "/.obsidian/new.md"), nil)
end)

T.test("write_new creates nested file inside valid internal symlink parent", function()
  local root = T.vault({ ["real/keep.md"] = "ok" })
  symlink(root .. "/real", root .. "/dir_alias")

  local ok, err = vault.write_new(root, "dir_alias/nested/created.md", "inside")
  T.eq(ok, true)
  T.eq(err, nil)
  T.eq(read_raw(root .. "/real/nested/created.md"), "inside")
end)

T.test("configured handles disabled, empty, non-table, table, and invalid vault forms", function()
  local root = T.vault({ ["a.md"] = "ok" })
  local file = root .. "/a.md"
  local missing = root .. "/does-not-exist"

  with_cfg(nil, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg(false, nil, function()
    T.eq(vault.configured(), { enabled = false, vault = nil })
  end)
  with_cfg(false, root, function()
    T.eq(vault.configured(), { enabled = false, vault = nil })
  end)
  with_cfg(true, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg("bad", nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg(42, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg({}, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg({ vault = root }, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = root })
  end)
  with_cfg({ vault = file }, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg({ vault = missing }, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg({ vault = 123 }, nil, function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
end)

T.test("configured lets RUSTIM_NOTES_VAULT win and expands env and tilde", function()
  local table_vault = T.vault({ ["t.md"] = "table" })
  local env_vault = T.vault({ ["e.md"] = "env" })
  local link_parent = T.vault({})
  local env_link = link_parent .. "/env_link"
  symlink(env_vault, env_link)

  with_cfg({ vault = table_vault }, env_vault, function()
    T.eq(vault.configured(), { enabled = true, vault = env_vault })
  end)
  -- An invalid env override must still win instead of falling back to the table.
  with_cfg({ vault = table_vault }, env_vault .. "/missing", function()
    T.eq(vault.configured(), { enabled = true, vault = nil })
  end)
  with_cfg({ vault = table_vault }, "", function()
    T.eq(vault.configured(), { enabled = true, vault = table_vault })
  end)
  with_cfg({ vault = table_vault }, env_link, function()
    T.eq(vault.configured(), { enabled = true, vault = env_vault })
  end)

  local old_extra = vim.env.RUSTIM_NOTES_TEST_DIR
  vim.env.RUSTIM_NOTES_TEST_DIR = env_vault
  local ok1, err1 = pcall(function()
    with_cfg({}, "$RUSTIM_NOTES_TEST_DIR", function()
      T.eq(vault.configured(), { enabled = true, vault = env_vault })
    end)
  end)
  vim.env.RUSTIM_NOTES_TEST_DIR = old_extra
  if not ok1 then error(err1, 0) end

  local fake_home = T.vault({ ["myvault/a.md"] = "ok" })
  local old_home = vim.env.HOME
  vim.env.HOME = fake_home
  local ok2, err2 = pcall(function()
    with_cfg({ vault = "~/myvault" }, nil, function()
      T.eq(vault.configured(), { enabled = true, vault = fake_home .. "/myvault" })
    end)
  end)
  vim.env.HOME = old_home
  if not ok2 then error(err2, 0) end
end)

T.test("a backtick vault setting is never handed to the shell", function()
  local root = T.vault({})
  local marker = root .. "/ran"
  vim.g.rustim_notes = { vault = "`touch " .. marker .. "`" }
  local configured = vault.configured()
  vim.g.rustim_notes = nil
  T.eq(configured.vault, nil)
  T.eq(vim.uv.fs_stat(marker), nil)
end)
