local T = require("helpers")
local index = require("rustim.notes.index")
local pickers = require("rustim.notes.pickers")
local text = require("rustim.notes.text")

local function no_telescope_loaded()
  for name in pairs(package.loaded) do
    if vim.startswith(name, "telescope") then
      error("unexpected telescope module loaded: " .. name, 2)
    end
  end
end

T.test("loading pickers does not require telescope", function()
  no_telescope_loaded()
end)

T.test("note_entries handles nil and empty index", function()
  T.eq(pickers.note_entries(nil), {})
  local ix = index.new("/vault", "obsidian")
  T.eq(pickers.note_entries(ix), {})
  no_telescope_loaded()
end)

T.test("note_entries returns sorted markdown notes with titles and copied aliases", function()
  local ix = index.new("/vault", "obsidian")
  ix:set("zeta.md", { "---", "aliases: [Z, Last]", "---", "# Zeta" })
  ix:set("sub/alpha.md", { "# Alpha" })
  ix:set("middle.md", { "---", "alias: Mid", "---", "body" })
  ix:add_other("img/pic.png")

  local entries = pickers.note_entries(ix)
  T.eq(entries, {
    { rel = "middle.md", title = "middle", aliases = { "Mid" } },
    { rel = "sub/alpha.md", title = "alpha", aliases = {} },
    { rel = "zeta.md", title = "zeta", aliases = { "Z", "Last" } },
  })

  entries[1].aliases[1] = "Changed"
  T.eq(ix.docs["middle.md"].props.aliases, { "Mid" })
end)

T.test("target_rel normalizes valid note names and appends .md", function()
  T.eq(pickers.target_rel("note"), "note.md")
  T.eq(pickers.target_rel("  sub//nested/note/  "), "sub/nested/note.md")
  T.eq(pickers.target_rel("already.md"), "already.md")
  T.eq(pickers.target_rel("with.ext"), "with.ext.md")
end)

T.test("target_rel rejects invalid names", function()
  local bad = { "", "   ", "../evil", "a/./b", "/abs", "~/home", "bad\nname", "bad\0name" }
  for _, name in ipairs(bad) do
    local rel, err = pickers.target_rel(name)
    T.eq(rel, nil, "expected rejection for " .. vim.inspect(name))
    assert(type(err) == "string" and err ~= "", "expected error message for " .. vim.inspect(name))
  end
  local rel = pickers.target_rel(nil)
  T.eq(rel, nil)
end)

T.test("create_note writes new notes via write_new and refuses overwrites or hidden paths", function()
  local root = T.vault({ ["existing.md"] = "keep me" })
  local rel, err = pickers.create_note(root, "sub/fresh")
  T.eq(err, nil)
  T.eq(rel, "sub/fresh.md")
  T.eq(text.read(root .. "/sub/fresh.md"), {})

  local r2, e2 = pickers.create_note(root, "existing")
  T.eq(r2, nil)
  assert(e2 ~= nil)
  T.eq(text.read(root .. "/existing.md"), { "keep me" })

  local r3, e3 = pickers.create_note(root, ".obsidian/secret")
  T.eq(r3, nil)
  assert(e3 ~= nil)

  local r4, e4 = pickers.create_note(root, "../escape")
  T.eq(r4, nil)
  assert(e4 ~= nil)
end)

T.test("backlink_entries returns sorted 0-based links and handles nil input", function()
  T.eq(pickers.backlink_entries(nil, "a.md"), {})
  local ix = index.new("/vault", "obsidian")
  ix:set("target.md", { "---", "aliases: [Alias]", "---", "# Target" })
  ix:set("b.md", { "See [[target]] and [m](target.md)" })
  ix:set("a.md", { "Embed ![[Alias]]" })
  T.eq(pickers.backlink_entries(ix, nil), {})
  T.eq(pickers.backlink_entries(ix, ""), {})
  T.eq(pickers.backlink_entries(ix, "target.md"), {
    { rel = "a.md", line = 0, col = 6, end_col = 16 },
    { rel = "b.md", line = 0, col = 4, end_col = 14 },
    { rel = "b.md", line = 0, col = 19, end_col = 33 },
  })
end)

T.test("tag_entries folds Unicode case, counts unique notes, and matches tag_note_entries", function()
  T.eq(pickers.tag_entries(nil), {})
  T.eq(pickers.tag_note_entries(nil, "todo"), {})

  local ix = index.new("/vault", "obsidian")
  ix:set("a.md", {
    "---",
    "tags: [Project/Alpha, Übersicht]",
    "---",
    "body #project/alpha and #todo #todo",
    "```md",
    "#ignored",
    "```",
  })
  ix:set("b.md", { "note #übersicht and #TODO" })
  ix:set("c.md", { "plain note" })

  local tags = pickers.tag_entries(ix)
  T.eq(tags, {
    { name = "Project/Alpha", count = 1 },
    { name = "todo", count = 2 },
    { name = "Übersicht", count = 2 },
  })

  for _, entry in ipairs(tags) do
    T.eq(#pickers.tag_note_entries(ix, entry.name), entry.count,
      "count mismatch for tag " .. entry.name)
  end

  -- `ü` is 2 UTF-8 bytes, so `#TODO` starts at byte column 21.
  T.eq(pickers.tag_note_entries(ix, "TODO"), {
    { rel = "a.md", line = 3, col = 24, end_col = 29 },
    { rel = "b.md", line = 0, col = 21, end_col = 26 },
  })
  T.eq(pickers.tag_note_entries(ix, "missing"), {})
  T.eq(pickers.tag_note_entries(ix, ""), {})
  T.eq(pickers.tag_note_entries(ix, nil), {})
end)

T.test("tag_entries respects gfm flavor via index", function()
  local ix = index.new("/vault", "gfm")
  ix:set("readme.md", { "Issue #123 and #notatag" })
  T.eq(pickers.tag_entries(ix), {})
  T.eq(pickers.tag_note_entries(ix, "notatag"), {})
end)

T.test("property_entries aggregates frontmatter keys and matches property_note_entries", function()
  T.eq(pickers.property_entries(nil), {})
  T.eq(pickers.property_note_entries(nil, "status"), {})

  local ix = index.new("/vault", "obsidian")
  ix:set("a.md", {
    "---",
    "Status: open",
    "tags: [one, two]",
    "empty:",
    "---",
    "body",
  })
  ix:set("b.md", {
    "---",
    "Status: done",
    "aliases: [Bee]",
    "---",
    "body",
  })
  ix:set("c.md", { "no frontmatter" })

  local props = pickers.property_entries(ix)
  T.eq(props, {
    { key = "aliases", count = 1 },
    { key = "empty", count = 1 },
    { key = "Status", count = 2 },
    { key = "tags", count = 1 },
  })

  for _, entry in ipairs(props) do
    T.eq(#pickers.property_note_entries(ix, entry.key), entry.count,
      "count mismatch for property " .. entry.key)
  end

  T.eq(pickers.property_note_entries(ix, "Status"), {
    { rel = "a.md", value = "open" },
    { rel = "b.md", value = "done" },
  })
  T.eq(pickers.property_note_entries(ix, "tags"), {
    { rel = "a.md", value = "one, two" },
  })
  T.eq(pickers.property_note_entries(ix, "empty"), {
    { rel = "a.md", value = "" },
  })
  T.eq(pickers.property_note_entries(ix, "missing"), {})
  T.eq(pickers.property_note_entries(ix, ""), {})
  T.eq(pickers.property_note_entries(ix, nil), {})
end)

T.test("search_opts enforces vault root and sees what the listing sees", function()
  local root = T.vault({
    [".gitignore"] = "a.md\n",
    ["a.md"] = "needle",
    [".github/b.md"] = "needle",
    [".obsidian/c.md"] = "needle",
  })
  local opts = pickers.search_opts({ root = root })
  T.eq(opts.cwd, root)
  T.eq(opts.additional_args[1], "--no-config")
  if vim.fn.executable("rg") == 1 then
    local cmd = vim.list_extend({ "rg", "--files-with-matches" }, opts.additional_args)
    vim.list_extend(cmd, { "needle", "." })
    local out = vim.split(vim.system(cmd, { cwd = opts.cwd, text = true }):wait().stdout, "\n", { trimempty = true })
    table.sort(out)
    T.eq(out, { "./.github/b.md", "./a.md" })
  end
  T.eq(pickers.search_opts(nil), nil)
  T.eq(pickers.search_opts({}), nil)
  T.eq(pickers.search_opts({ root = root .. "/does-not-exist" }), nil)
  no_telescope_loaded()
end)

T.test("search_opts refuses a partial index so standalone folders are never searched", function()
  local root = T.vault({ ["a.md"] = "# A\n", ["other.md"] = "secret\n" })
  local ix = index.new(root, "gfm")
  ix.partial = true
  T.eq(pickers.search_opts({ ix = ix, root = root }), nil)

  local seen = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    seen[#seen + 1] = msg
  end
  local ok, err = pcall(pickers.search, { ix = ix, root = root })
  vim.notify = orig_notify
  assert(ok, err)
  assert(#seen > 0, "expected refusal notification for partial index")
  no_telescope_loaded()
end)

T.test("all contract picker functions are exported", function()
  for _, name in ipairs({ "switcher", "backlinks", "tags", "properties", "search" }) do
    assert(type(pickers[name]) == "function", "missing function: " .. name)
  end
  no_telescope_loaded()
end)
