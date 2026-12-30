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

T.test("relative keeps the file name even when a folder is called the same", function()
  T.eq(vault.relative("a/b.md", "a/c.md"), "c.md")
  T.eq(vault.relative("a/b.md", "d.md"), "../d.md")
  T.eq(vault.relative("b.md", "a/c.md"), "a/c.md")
  T.eq(vault.relative(nil, "a/c.md"), "a/c.md")
  T.eq(vault.relative("x.md/n.md", "x.md"), "../x.md")
end)

T.test("has_dot_component finds a hidden part at any depth", function()
  T.eq(vault.has_dot_component(".a/b.md"), true)
  T.eq(vault.has_dot_component("a/.b.md"), true)
  T.eq(vault.has_dot_component("a.b/c.md"), false)
end)

T.test("write_new removes the folders it made when a deeper one fails", function()
  local root = T.vault({})
  local ok = vault.write_new(root, "new/" .. string.rep("n", 300) .. "/a.md", "x")
  T.eq(ok, false)
  T.eq(uv.fs_lstat(root .. "/new"), nil)
end)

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
    T.eq(vault.configured(), { enabled = true, invalid = file, reason = "not an existing folder" })
  end)
  with_cfg({ vault = missing }, nil, function()
    T.eq(vault.configured(), { enabled = true, invalid = missing, reason = "not an existing folder" })
  end)
  with_cfg({ vault = 123 }, nil, function()
    T.eq(vault.configured(), { enabled = true, invalid = "123", reason = "not a path" })
  end)
  with_cfg({ vault = "/" }, nil, function()
    T.eq(vault.configured(), { enabled = true, invalid = "/", reason = "this folder is never used as a vault" })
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
    T.eq(vault.configured(),
      { enabled = true, invalid = env_vault .. "/missing", reason = "not an existing folder" })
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

local function run_list(root)
  local done = false
  local md, other, partial, in_fast
  vault.list(root, function(m, o, p)
    md, other, partial = m, o, p
    in_fast = vim.in_fast_event()
    done = true
  end)
  local ok = vim.wait(5000, function() return done end, 10)
  assert(ok, "vault.list callback did not fire within 5s")
  return md, other, partial, in_fast
end

local function with_path(new_path, fn)
  local old_path = vim.env.PATH
  vim.env.PATH = new_path
  local ok, err = pcall(fn)
  vim.env.PATH = old_path
  if not ok then error(err, 0) end
end

local function with_home(new_home, fn)
  local old_home = vim.env.HOME
  vim.env.HOME = new_home
  local ok, err = pcall(fn)
  vim.env.HOME = old_home
  if not ok then error(err, 0) end
end

T.test("excluded matches AppleDouble files and directories at any depth", function()
  T.eq(vault.excluded("._Note.md"), true)
  T.eq(vault.excluded("sub/._Other.md"), true)
  T.eq(vault.excluded("._dir/a.md"), true)
  for _, rel in ipairs({ "Note.md", "sub/Note.md", ".hidden.md", "_Note.md", "a._b.md" }) do
    T.eq(vault.excluded(rel), false, "expected false for " .. rel)
  end
end)

T.test("list leaves out AppleDouble files and directories with rg and vim.fs.dir", function()
  local root = T.vault({
    ["Note.md"] = "# Note",
    ["._Note.md"] = "x",
    ["sub/._Other.md"] = "x",
    ["._dir/a.md"] = "x",
  })
  local empty_bin = T.vault({})
  -- split_and_sort filters again, so the listing alone does not prove the glob is there.
  T.eq(vim.list_contains(vault.rg_filters(), "!._*"), true, "rg glob")

  local md, other, partial = run_list(root)
  T.eq(md, { "Note.md" }, "rg md")
  T.eq(other, {}, "rg other")
  T.eq(partial, false, "rg partial")

  with_path(empty_bin, function()
    local fmd, fother, fpartial = run_list(root)
    T.eq(fmd, { "Note.md" }, "fallback md")
    T.eq(fother, {}, "fallback other")
    T.eq(fpartial, false, "fallback partial")
  end)
end)

T.test("list matches between rg and vim.fs.dir for hidden, ignored, symlinked, and excluded files", function()
  local root = T.vault({
    ["a.md"] = "a",
    ["sub/b.md"] = "b",
    ["my note.md"] = "space",
    ["-dash.md"] = "dash",
    ["café.md"] = "utf8",
    ["notes.txt"] = "txt",
    ["img/pic.png"] = "png",
    ["other/target"] = "file named target",
    ["other/node_modules"] = "file named node_modules",
    [".hidden.md"] = "hidden",
    [".dir/c.md"] = "in hidden dir",
    [".gitignore"] = "ignored.md\nsub/ign_dir/\n",
    ["ignored.md"] = "ignored",
    ["sub/.ignore"] = "ign2.md\n",
    ["sub/ign2.md"] = "ignored2",
    ["sub/ign_dir/kept.md"] = "ignored dir kept",
    [".git/HEAD"] = "ref: refs/heads/main\n",
    [".git/x.md"] = "x",
    ["sub/.git/y.md"] = "y",
    [".jj/repo/a"] = "jj",
    [".obsidian/app.json"] = "{}",
    [".obsidian/daily-notes.json"] = "{}",
    [".trash/old.md"] = "trash",
    ["node_modules/pkg/index.js"] = "js",
    ["sub/node_modules/p.md"] = "nm",
    ["target/debug/out"] = "bin",
    ["sub/target/s.md"] = "tgt",
  })
  local outside = T.vault({
    ["ext.md"] = "ext",
    ["extdir/in.md"] = "in",
  })
  local empty_bin = T.vault({})
  symlink(outside .. "/ext.md", root .. "/link_out.md")
  symlink(root .. "/a.md", root .. "/link_in.md")
  symlink(outside .. "/extdir", root .. "/link_dir")
  symlink(root .. "/sub", root .. "/link_in_dir")
  symlink(root .. "/does_not_exist", root .. "/dangling.md")

  local expected_md = {
    "-dash.md",
    ".dir/c.md",
    ".hidden.md",
    "a.md",
    "café.md",
    "ignored.md",
    "my note.md",
    "sub/b.md",
    "sub/ign2.md",
    "sub/ign_dir/kept.md",
  }
  local expected_other = {
    ".gitignore",
    "img/pic.png",
    "notes.txt",
    "other/node_modules",
    "other/target",
    "sub/.ignore",
  }

  local rg_md, rg_other, rg_partial, rg_fast = run_list(root)
  T.eq(rg_md, expected_md, "rg md")
  T.eq(rg_other, expected_other, "rg other")
  T.eq(rg_partial, false, "rg partial")
  T.eq(rg_fast, false, "rg callback on main loop")

  with_path(empty_bin, function()
    local fs_md, fs_other, fs_partial, fs_fast = run_list(root)
    T.eq(fs_md, rg_md, "fallback md matches rg")
    T.eq(fs_other, rg_other, "fallback other matches rg")
    T.eq(fs_partial, false, "fallback partial")
    T.eq(fs_fast, false, "fallback callback on main loop")
  end)
end)

T.test("list returns empty non-partial result for empty vault and excluded-only vault", function()
  local empty = T.vault({})
  local only_excluded = T.vault({
    [".git/HEAD"] = "ref",
    [".obsidian/app.json"] = "{}",
    ["target/debug/bin"] = "x",
  })
  local empty_bin = T.vault({})

  for _, root in ipairs({ empty, only_excluded }) do
    local md, other, partial, fast = run_list(root)
    T.eq(md, {})
    T.eq(other, {})
    T.eq(partial, false)
    T.eq(fast, false)

    with_path(empty_bin, function()
      local fmd, fother, fpartial, ffast = run_list(root)
      T.eq(fmd, {})
      T.eq(fother, {})
      T.eq(fpartial, false)
      T.eq(ffast, false)
    end)
  end
end)

T.test("list does not exclude a vault root named target", function()
  local base = T.vault({ ["target/a.md"] = "in", ["target/sub/target/b.md"] = "excluded" })
  local root = base .. "/target"
  local empty_bin = T.vault({})

  local md, other, partial = run_list(root)
  T.eq(md, { "a.md" })
  T.eq(other, {})
  T.eq(partial, false)

  with_path(empty_bin, function()
    local fmd, fother, fpartial = run_list(root)
    T.eq(fmd, { "a.md" })
    T.eq(fother, {})
    T.eq(fpartial, false)
  end)
end)

T.test("list refuses /, HOME, missing paths, and files", function()
  local root = T.vault({ ["a.md"] = "ok" })
  local fake_home = T.vault({ ["secret.md"] = "nope" })

  for _, target in ipairs({ "/", root .. "/missing", root .. "/a.md" }) do
    local md, other, partial, fast = run_list(target)
    T.eq(md, {})
    T.eq(other, {})
    T.eq(partial, false)
    T.eq(fast, false)
  end

  with_home(fake_home, function()
    local md, other, partial, fast = run_list(fake_home)
    T.eq(md, {})
    T.eq(other, {})
    T.eq(partial, false)
    T.eq(fast, false)
  end)
end)

T.test("list reports partial=true with printed files when rg exits with code 2", function()
  if uv.geteuid and uv.geteuid() == 0 then return end
  local root = T.vault({ ["ok.md"] = "ok", ["note.txt"] = "txt" })
  local locked = root .. "/locked"
  vim.fn.mkdir(locked, "p")
  assert(uv.fs_chmod(locked, 0))

  local ok, err = pcall(function()
    local md, other, partial, fast = run_list(root)
    T.eq(md, { "ok.md" })
    T.eq(other, { "note.txt" })
    T.eq(partial, true)
    T.eq(fast, false)
  end)
  uv.fs_chmod(locked, 493)
  if not ok then error(err, 0) end
end)

T.test("list ignores unreadable directories inside excluded folders without partial=true", function()
  if uv.geteuid and uv.geteuid() == 0 then return end
  local root = T.vault({ ["ok.md"] = "ok" })
  local locked = root .. "/target/locked"
  vim.fn.mkdir(locked, "p")
  assert(uv.fs_chmod(locked, 0))

  local ok, err = pcall(function()
    local md, other, partial = run_list(root)
    T.eq(md, { "ok.md" })
    T.eq(other, {})
    T.eq(partial, false)
  end)
  uv.fs_chmod(locked, 493)
  if not ok then error(err, 0) end
end)

T.test("obsidian_settings reads valid daily-notes.json and templates.json including UTF-8 BOM", function()
  local bom = "\239\187\191"
  local root = T.vault({
    [".obsidian/daily-notes.json"] = bom .. [[{"folder":"Daily Notes","format":"YYYY/MM/DD","template":"Templates/Daily","autorun":true}]],
    [".obsidian/templates.json"] = [[{"folder":"Templates/Sub/","dateFormat":"YYYY-MM-DD"}]],
  })
  T.eq(vault.obsidian_settings(root), {
    daily = {
      folder = "Daily Notes",
      format = "YYYY/MM/DD",
      template = "Templates/Daily",
    },
    templates = {
      folder = "Templates/Sub",
    },
  })
end)

T.test("obsidian_settings returns empty sections when files are missing or invalid JSON", function()
  local missing = T.vault({})
  T.eq(vault.obsidian_settings(missing), { daily = {}, templates = {} })

  local bad = T.vault({
    [".obsidian/daily-notes.json"] = "{not valid json",
    [".obsidian/templates.json"] = "[1, 2, 3]",
  })
  T.eq(vault.obsidian_settings(bad), { daily = {}, templates = {} })

  local scalar = T.vault({
    [".obsidian/daily-notes.json"] = [["just a string"]],
    [".obsidian/templates.json"] = "null",
  })
  T.eq(vault.obsidian_settings(scalar), { daily = {}, templates = {} })
end)

T.test("obsidian_settings ignores non-string, empty, and control-char values", function()
  local root = T.vault({
    [".obsidian/daily-notes.json"] = [[{"folder":123,"format":"YYYY-MM-DD","template":true}]],
    [".obsidian/templates.json"] = [[{"folder":["Templates"]}]],
  })
  T.eq(vault.obsidian_settings(root), {
    daily = { format = "YYYY-MM-DD" },
    templates = {},
  })

  local blanks = T.vault({
    [".obsidian/daily-notes.json"] = [[{"folder":"","format":"","template":"   "}]],
    [".obsidian/templates.json"] = [[{"folder":"bad\u0000dir"}]],
  })
  T.eq(vault.obsidian_settings(blanks), { daily = {}, templates = {} })
end)

T.test("obsidian_settings ignores hostile folder and template paths that leave the root", function()
  local outside = T.vault({ ["secret.md"] = "out" })

  for _, bad_path in ipairs({
    "../../x",
    "sub/../../x",
    "sub/../daily",
    "/etc",
    "~/notes",
    ".",
    "./daily",
    "escape_dir",
    "escape_dir/sub",
    "escape_tpl.md",
  }) do
    local cfg_root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({
        folder = bad_path,
        format = "YYYY-MM-DD",
        template = bad_path,
      }),
      [".obsidian/templates.json"] = vim.json.encode({
        folder = bad_path,
      }),
    })
    symlink(outside, cfg_root .. "/escape_dir")
    symlink(outside .. "/secret.md", cfg_root .. "/escape_tpl.md")

    T.eq(vault.obsidian_settings(cfg_root), {
      daily = { format = "YYYY-MM-DD" },
      templates = {},
    }, "expected hostile path ignored: " .. bad_path)
  end

  local tpl_root = T.vault({
    [".obsidian/daily-notes.json"] = vim.json.encode({
      format = "YYYY-MM-DD",
      template = "escape_tpl",
    }),
  })
  symlink(outside .. "/secret.md", tpl_root .. "/escape_tpl.md")
  T.eq(vault.obsidian_settings(tpl_root), {
    daily = { format = "YYYY-MM-DD" },
    templates = {},
  }, "expected extensionless template resolving to escaping .md symlink ignored")
end)

T.test("obsidian_settings ignores symlinked JSON files pointing outside the vault", function()
  local outside = T.vault({
    ["daily-notes.json"] = [[{"folder":"Daily","format":"YYYY-MM-DD","template":"Tpl"}]],
    ["templates.json"] = [[{"folder":"Templates"}]],
  })
  local root = T.vault({ [".obsidian/app.json"] = "{}" })
  symlink(outside .. "/daily-notes.json", root .. "/.obsidian/daily-notes.json")
  symlink(outside .. "/templates.json", root .. "/.obsidian/templates.json")

  T.eq(vault.obsidian_settings(root), { daily = {}, templates = {} })
end)

-- A vault at a parent of $HOME would index everything in $HOME.
T.test("a folder containing $HOME is never indexed", function()
  local root = T.vault({ ["base/user/a.md"] = "" })
  local old = vim.env.HOME
  vim.env.HOME = root .. "/base/user"
  local ok, excluded = pcall(vault.excluded_root, root .. "/base")
  vim.env.HOME = old
  T.eq({ ok, excluded }, { true, true })
end)

-- "$" is a legal folder name; expanding it looks for the root somewhere else.
T.test("a vault folder named $HOME is detected literally", function()
  local root = T.vault({ ["$HOME/.obsidian/app.json"] = "{}", ["$HOME/a.md"] = "" })
  T.eq(vault.root_for(root .. "/$HOME/a.md"), { root = root .. "/$HOME", flavor = "obsidian" })
end)

T.test("configured treats a vault that must never be indexed as not configured", function()
  local base = T.vault({ ["user/a.md"] = "", ["links/keep"] = "" })
  local home = base .. "/user"
  symlink(home, base .. "/links/home")
  symlink("/", base .. "/links/fsroot")

  with_home(home, function()
    for _, target in ipairs({ home, base, "/", base .. "/links/home", base .. "/links/fsroot" }) do
      local refused = { enabled = true, invalid = target, reason = "this folder is never used as a vault" }
      with_cfg({ vault = target }, nil, function()
        T.eq(vault.configured(), refused, target)
      end)
      with_cfg(nil, target, function()
        T.eq(vault.configured(), refused, "env " .. target)
      end)
    end
  end)
end)

T.test("writable allows markdown below a top-level .github folder only", function()
  local root = T.vault({ [".github/a.md"] = "x", [".obsidian/c.md"] = "cfg" })
  T.eq(vault.writable(root, ".github/a.md"), root .. "/.github/a.md")
  T.eq(vault.writable(root, ".github/ISSUE_TEMPLATE/bug.md"), root .. "/.github/ISSUE_TEMPLATE/bug.md")

  symlink(root .. "/.obsidian/c.md", root .. "/.github/sneaky.md")
  for _, rel in ipairs({
    "sub/.github/a.md",
    ".github/.hidden/a.md",
    ".github/.a.md",
    ".github/workflow.yml",
    ".github.md",
    ".githubx/a.md",
    ".github/sneaky.md",
  }) do
    T.eq(vault.writable(root, rel), nil, "expected nil for " .. rel)
  end
end)

-- Renaming inside a repository nested in a vault must see the vault's own links.
T.test("root_for keeps a repository nested in a vault under the vault root", function()
  local root = T.vault({ [".obsidian/app.json"] = "{}", ["project/.git/HEAD"] = "x", ["project/b.md"] = "b" })
  T.eq(vault.root_for(root .. "/project/b.md"), { root = root, flavor = "obsidian" })
end)

T.test("list reports a listing cut short by a signal as partial", function()
  local root = T.vault({ ["a.md"] = "a" })
  local system, executable = vim.system, vim.fn.executable
  vim.fn.executable = function() return 1 end
  vim.system = function(_, _, on_exit)
    vim.schedule(function() on_exit({ code = 0, signal = 9, stdout = "a.md\0" }) end)
  end
  local done, partial = false, nil
  local ok, err = pcall(function()
    vault.list(root, function(_, _, p)
      done, partial = true, p
    end)
    vim.wait(5000, function() return done end)
  end)
  vim.system, vim.fn.executable = system, executable
  assert(ok, err)
  T.eq(partial, true)
end)

T.test("show asks about a swap file and leaves the file closed on quit", function()
  local root = T.vault({ ["n.md"] = "disk\n", ["swp/keep"] = "" })
  local path, dir = root .. "/n.md", root .. "/swp"
  local other = vim.system({
    vim.v.progpath, "--headless", "--clean", "-u", "NONE", "-i", "NONE",
    "--cmd", "set directory=" .. dir, "-c", "edit " .. path, "-c", "sleep 20",
  })
  local directory, updatecount = vim.o.directory, vim.o.updatecount
  local before = vim.api.nvim_get_current_buf()
  local asked, choice, opened = 0, "q", nil
  local au
  local ok, err = pcall(function()
    assert(vim.wait(10000, function() return #vim.fn.readdir(dir) > 1 end, 20), "no swap file")
    vim.o.updatecount, vim.o.directory = 200, dir
    au = vim.api.nvim_create_autocmd("SwapExists", { callback = function()
      asked = asked + 1
      vim.v.swapchoice = choice
    end })
    opened = vault.show(path)
    T.eq({ asked, opened }, { 1, false })
    T.eq(vim.api.nvim_get_current_buf(), before)
    choice = "o"
    T.eq(vault.show(path), true)
    T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "disk" })
  end)
  if au then vim.api.nvim_del_autocmd(au) end
  if vim.api.nvim_get_current_buf() ~= before then
    vim.api.nvim_buf_delete(0, { force = true })
  end
  vim.o.directory, vim.o.updatecount = directory, updatecount
  other:kill("sigkill")
  other:wait()
  assert(ok, err)
end)
