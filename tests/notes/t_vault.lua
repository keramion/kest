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
