local T = require("helpers")
local flavor = require("rustim.notes.flavor")

T.test("profiles match contract flags", function()
  T.eq(flavor.profiles.obsidian, {
    name = "obsidian",
    wikilinks = true,
    tags = true,
    mark = true,
    comments = true,
    block_ids = true,
    emoji = false,
    hard_breaks = true,
    callouts = "all",
  })
  T.eq(flavor.profiles.gfm, {
    name = "gfm",
    wikilinks = false,
    tags = false,
    mark = false,
    comments = false,
    block_ids = false,
    emoji = true,
    hard_breaks = false,
    callouts = "github",
  })
end)

T.test("get returns known profiles and falls back to gfm", function()
  T.eq(flavor.get("obsidian"), flavor.profiles.obsidian)
  T.eq(flavor.get("gfm"), flavor.profiles.gfm)
  T.eq(flavor.get("unknown"), flavor.profiles.gfm)
  T.eq(flavor.get(""), flavor.profiles.gfm)
  T.eq(flavor.get(nil), flavor.profiles.gfm)
  T.eq(flavor.get("OBSIDIAN"), flavor.profiles.gfm)
end)

T.test("slug folds, drops ASCII punctuation, and turns spaces into hyphens", function()
  T.eq(flavor.slug("A, b!"), "a-b")
  T.eq(flavor.slug("a_b-c 123"), "a_b-c-123")
  T.eq(flavor.slug(""), "")
  T.eq(flavor.slug("a\tb"), "ab")
  T.eq(flavor.slug("  a  b  "), "--a--b--")
end)

T.test("slug handles non-ASCII letters, punctuation, and blanks", function()
  T.eq(flavor.slug("Über Ärger"), "über-ärger")
  T.eq(flavor.slug("a — b"), "a--b")
  T.eq(flavor.slug("a’b"), "ab")
  T.eq(flavor.slug("a\u{00a0}b"), "ab")
  T.eq(flavor.slug("中文 标题"), "中文-标题")
end)

-- Emoji headings are common in READMEs; GitHub drops the emoji from the anchor.
T.test("slug removes emoji as GitHub does", function()
  T.eq(flavor.slug("🚀 Getting Started"), "-getting-started")
end)

local function mkdir(path)
  vim.fn.mkdir(path, "p")
end

local function detect_pair(path)
  local name, root = flavor.detect(path)
  return { name, root }
end

local function with_home(dir, fn)
  local prev = vim.env.HOME
  vim.env.HOME = dir
  local ok, err = pcall(fn)
  vim.env.HOME = prev
  if not ok then error(err, 0) end
end

T.test("detect finds .obsidian, .git, .jj, and .github markers", function()
  local obs = T.vault({ ["sub/note.md"] = "x" })
  mkdir(obs .. "/.obsidian")
  T.eq(detect_pair(obs .. "/sub/note.md"), { "obsidian", obs })
  T.eq(detect_pair(obs), { "obsidian", obs })

  local git_dir = T.vault({ ["src/doc.md"] = "x" })
  mkdir(git_dir .. "/.git")
  T.eq(detect_pair(git_dir .. "/src/doc.md"), { "gfm", git_dir })

  -- Worktrees and submodules store .git as a regular file rather than a folder.
  local git_file = T.vault({ [".git"] = "gitdir: ../real/.git\n", ["README.md"] = "x" })
  T.eq(detect_pair(git_file .. "/README.md"), { "gfm", git_file })

  local jj = T.vault({ ["docs/a.md"] = "x" })
  mkdir(jj .. "/.jj")
  T.eq(detect_pair(jj .. "/docs/a.md"), { "gfm", jj })

  local gh = T.vault({ ["notes/a.md"] = "x" })
  mkdir(gh .. "/.github")
  T.eq(detect_pair(gh .. "/notes/a.md"), { "gfm", gh })
end)

T.test("detect prefers .obsidian when combined with a gfm marker in the same folder", function()
  local dir = T.vault({ ["note.md"] = "x" })
  mkdir(dir .. "/.obsidian")
  mkdir(dir .. "/.git")
  mkdir(dir .. "/.jj")
  mkdir(dir .. "/.github")
  T.eq(detect_pair(dir .. "/note.md"), { "obsidian", dir })
end)

T.test("detect lets an enclosing vault win over a nearer repository marker", function()
  local repo = T.vault({
    ["README.md"] = "repo",
    ["vault/sub/note.md"] = "vault",
  })
  mkdir(repo .. "/.git")
  mkdir(repo .. "/vault/.obsidian")
  T.eq(detect_pair(repo .. "/README.md"), { "gfm", repo })
  T.eq(detect_pair(repo .. "/vault/sub/note.md"), { "obsidian", repo .. "/vault" })

  local outer = T.vault({
    ["index.md"] = "outer",
    ["code/README.md"] = "inner",
  })
  mkdir(outer .. "/.obsidian")
  mkdir(outer .. "/code/.git")
  T.eq(detect_pair(outer .. "/index.md"), { "obsidian", outer })
  -- Treating the repository as its own root would leave the vault's links out of a rename.
  T.eq(detect_pair(outer .. "/code/README.md"), { "obsidian", outer })
end)

T.test("detect counts .obsidian, .jj, and .github only as folders", function()
  local dir = T.vault({ [".obsidian"] = "", [".jj"] = "", [".github"] = "", ["a.md"] = "x" })
  T.eq(detect_pair(dir .. "/a.md"), { "gfm", nil })

  local outer = T.vault({ [".obsidian"] = "", ["repo/.git"] = "gitdir: x\n", ["repo/a.md"] = "x" })
  T.eq(detect_pair(outer .. "/repo/a.md"), { "gfm", outer .. "/repo" })
end)

T.test("detect ignores a vault marker in a folder above HOME", function()
  local base = T.vault({ ["user/x"] = "", ["other/repo/a.md"] = "x", ["other/plain/a.md"] = "x" })
  mkdir(base .. "/.obsidian")
  mkdir(base .. "/other/repo/.git")
  with_home(base .. "/user", function()
    T.eq(detect_pair(base .. "/other/repo/a.md"), { "gfm", base .. "/other/repo" })
    T.eq(detect_pair(base .. "/other/plain/a.md"), { "gfm", nil })
  end)
end)

T.test("detect never accepts HOME even when a marker sits in it", function()
  local home = T.vault({
    ["note.md"] = "x",
    ["sub/note.md"] = "x",
    ["vault/note.md"] = "x",
  })
  mkdir(home .. "/.obsidian")
  mkdir(home .. "/.git")
  mkdir(home .. "/vault/.obsidian")

  with_home(home, function()
    T.eq(detect_pair(home .. "/note.md"), { "gfm", nil })
    T.eq(detect_pair(home .. "/sub/note.md"), { "gfm", nil })
    T.eq(detect_pair(home), { "gfm", nil })
    -- Folders beneath HOME remain valid vaults.
    T.eq(detect_pair(home .. "/vault/note.md"), { "obsidian", home .. "/vault" })
  end)

  -- Symlinked HOME must still match the canonical realpath during comparison.
  local parent = T.vault({})
  local link_home = parent .. "/home-link"
  assert(vim.uv.fs_symlink(home, link_home))
  with_home(link_home, function()
    T.eq(detect_pair(home .. "/sub/note.md"), { "gfm", nil })
    T.eq(detect_pair(link_home .. "/sub/note.md"), { "gfm", nil })
  end)
end)

T.test("detect returns realpath through symlinks and handles missing or empty inputs", function()
  local bare = T.vault({ ["a/b/c.md"] = "x" })
  T.eq(detect_pair(bare .. "/a/b/c.md"), { "gfm", nil })
  T.eq(detect_pair("/"), { "gfm", nil })
  T.eq(detect_pair(""), { "gfm", nil })
  T.eq(detect_pair(nil), { "gfm", nil })

  local obs = T.vault({ ["note.md"] = "x" })
  mkdir(obs .. "/.obsidian")
  -- Unsaved note in a folder that does not exist yet still resolves its ancestor vault.
  T.eq(detect_pair(obs .. "/missing/dir/new.md"), { "obsidian", obs })

  local link_parent = T.vault({})
  local link_vault = link_parent .. "/vault-link"
  assert(vim.uv.fs_symlink(obs, link_vault))
  T.eq(detect_pair(link_vault .. "/note.md"), { "obsidian", obs })
end)
