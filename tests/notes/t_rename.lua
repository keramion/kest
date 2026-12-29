local T = require("helpers")
local index = require("rustim.notes.index")
local rename = require("rustim.notes.rename")
local resolve = require("rustim.notes.resolve")
local text = require("rustim.notes.text")

local function build_ix(files, flavor_name, opts)
  local root = T.vault(files)
  local ix = index.new(root, flavor_name or "obsidian")
  for rel, content in pairs(files) do
    if rel:sub(-3) == ".md" then
      ix:set(rel, text.lines(content))
    else
      ix:add_other(rel)
    end
  end
  if not (opts and opts.not_ready) then
    ix.ready = true
  end
  return ix, root
end

local function apply_edits(content, edits)
  local lines = text.lines(content)
  local sorted = vim.list_slice(edits)
  table.sort(sorted, function(a, b)
    if a.line ~= b.line then
      return a.line > b.line
    end
    return a.col > b.col
  end)
  for _, e in ipairs(sorted) do
    local line = assert(lines[e.line + 1], "missing line " .. tostring(e.line))
    local actual = line:sub(e.col + 1, e.end_col)
    T.eq(actual, e.old, "edit.old must match line slice")
    lines[e.line + 1] = line:sub(1, e.col) .. e.new .. line:sub(e.end_col + 1)
  end
  return table.concat(lines, "\n")
end

local function check_plan_edits(files, plan)
  local out = {}
  for rel, file_edits in pairs(plan.edits) do
    out[rel] = apply_edits(files[rel], file_edits)
  end
  return out
end

local function note_req(from, to)
  return { kind = "note", from = from, to = to }
end

T.test("refuses unless ix.ready", function()
  local ix = build_ix({ ["a.md"] = "# A" }, "obsidian", { not_ready = true })
  local plan, err = rename.plan(ix, note_req("a.md", "b.md"))
  T.eq(plan, nil)
  assert(type(err) == "string" and err ~= "", "expected error message")

  local nil_plan, nil_err = rename.plan(nil, note_req("a.md", "b.md"))
  T.eq(nil_plan, nil)
  assert(type(nil_err) == "string" and nil_err ~= "")
end)

T.test("refuses invalid requests and paths", function()
  local files = {
    ["a.md"] = "# A",
    ["exists.md"] = "# Exists",
    ["plain.txt"] = "text",
  }
  local ix, root = build_ix(files)
  vim.fn.mkdir(root .. "/dir_target.md", "p")
  vim.uv.fs_symlink(root .. "/nowhere.md", root .. "/dangling.md")
  vim.fn.mkdir(root .. "/.obsidian", "p")
  vim.uv.fs_symlink(root .. "/.obsidian", root .. "/link_hidden")
  vim.uv.fs_symlink(root .. "/plain.txt", root .. "/link_txt.md")
  vim.uv.fs_symlink("/tmp", root .. "/link_out")

  local bad = {
    { kind = "other", from = "a.md", to = "b.md" },
    note_req("a.md", ""),
    note_req("a.md", "   "),
    note_req("a.md", "/abs.md"),
    note_req("a.md", "~/home.md"),
    note_req("a.md", "../escape.md"),
    note_req("a.md", "sub/../b.md"),
    note_req("a.md", "./b.md"),
    note_req("a.md", "bad\0name.md"),
    note_req("a.md", "bad\nname.md"),
    note_req("a.md", ".obsidian/x.md"),
    note_req("a.md", "sub/.hidden.md"),
    note_req("a.md", "b.txt"),
    note_req("a.md", "b"),
    note_req("a.md", "exists.md"),
    note_req("a.md", "dir_target.md"),
    note_req("a.md", "dangling.md"),
    note_req("a.md", "link_hidden/x.md"),
    note_req("a.md", "link_txt.md"),
    note_req("a.md", "link_out/x.md"),
    note_req("a.md", "a.md"),
    note_req("a.md", "  a.md  "),
    note_req("missing.md", "b.md"),
    note_req("plain.txt", "b.md"),
    note_req(".obsidian/a.md", "b.md"),
  }

  for i, req in ipairs(bad) do
    local plan, err = rename.plan(ix, req)
    T.eq(plan, nil, "case " .. i .. " should fail: " .. vim.inspect(req))
    assert(type(err) == "string" and err ~= "", "case " .. i .. " needs error message")
  end
end)

T.test("refuses target already present only in index", function()
  local ix = build_ix({ ["a.md"] = "# A" })
  ix:set("ghost.md", { "# Ghost" })
  local plan, err = rename.plan(ix, note_req("a.md", "ghost.md"))
  T.eq(plan, nil)
  assert(type(err) == "string" and err ~= "")
end)

T.test("copies ix.skipped and omits unlinked files", function()
  local files = {
    ["old.md"] = "# Old",
    ["unlinked.md"] = "nothing here `[[old]]`",
  }
  local ix = build_ix(files)
  ix.skipped = 7
  local plan, err = rename.plan(ix, note_req("old.md", "new.md"))
  assert(plan, err)
  T.eq(plan, {
    move = { from = "old.md", to = "new.md" },
    edits = {},
    skipped = 7,
  })
end)

T.test("preserves wiki and embed styles, aliases, anchors, .md, and table escapes", function()
  local files = {
    ["old.md"] = "# Heading\n\npara ^blk1\n",
    ["ref.md"] = table.concat({
      "[[old]]",
      "[[old.md]]",
      "[[old.MD]]",
      "[[old#Heading]]",
      "[[old#^blk1]]",
      "[[old|Display]]",
      "[[old#Heading|Display]]",
      "[[ old # Heading | Display ]]",
      "![[old]]",
      "![[old#Heading]]",
      "![[old|300]]",
      "| [[old\\|Cell]] | [[old#Heading\\|Cell2]] |",
      "[[old]] and [[old|Two]]",
    }, "\n"),
    ["ignore.md"] = table.concat({
      "`[[old]]`",
      "%% [[old]] %%",
      "<!-- [[old]] -->",
      "```md",
      "[[old]]",
      "```",
    }, "\n"),
  }
  local ix = build_ix(files, "obsidian")
  local before = vim.deepcopy(ix.by_name)
  local plan, err = rename.plan(ix, note_req("old.md", "new.md"))
  assert(plan, err)
  T.eq(ix.by_name, before, "plan must not mutate index")
  T.eq(plan.move, { from = "old.md", to = "new.md" })
  T.eq(plan.skipped, 0)
  T.eq(vim.tbl_keys(plan.edits), { "ref.md" })

  local updated = check_plan_edits(files, plan)
  T.eq(updated["ref.md"], table.concat({
    "[[new]]",
    "[[new.md]]",
    "[[new.md]]",
    "[[new#Heading]]",
    "[[new#^blk1]]",
    "[[new|Display]]",
    "[[new#Heading|Display]]",
    "[[ new # Heading | Display ]]",
    "![[new]]",
    "![[new#Heading]]",
    "![[new|300]]",
    "| [[new\\|Cell]] | [[new#Heading\\|Cell2]] |",
    "[[new]] and [[new|Two]]",
  }, "\n"))
end)

T.test("preserves markdown link style, .md, angle brackets, percent-encoding, and titles", function()
  local files = {
    ["dir/my old.md"] = "# Intro",
    ["dir/same.md"] = table.concat({
      "[a](my%20old.md)",
      "[b](my%20old.md#intro)",
      "[c](<my old.md>)",
      "[d](<my old.md#intro>)",
      "[e](<my%20old.md>)",
      '[f](my%20old.md "My Title")',
      "[g](./my%20old.md)",
      "![img](my%20old.md)",
      "[![img](my%20old.md)](my%20old.md)",
    }, "\n"),
    ["other/rel.md"] = table.concat({
      "[up](../dir/my%20old.md)",
      "[root](/dir/my%20old.md#intro)",
    }, "\n"),
  }
  local ix = build_ix(files, "gfm")
  local plan, err = rename.plan(ix, note_req("dir/my old.md", "dir/my new.md"))
  assert(plan, err)

  local updated = check_plan_edits(files, plan)
  T.eq(updated["dir/same.md"], table.concat({
    "[a](my%20new.md)",
    "[b](my%20new.md#intro)",
    "[c](<my new.md>)",
    "[d](<my new.md#intro>)",
    "[e](<my%20new.md>)",
    '[f](my%20new.md "My Title")',
    "[g](./my%20new.md)",
    "![img](my%20new.md)",
    "[![img](my%20new.md)](my%20new.md)",
  }, "\n"))
  T.eq(updated["other/rel.md"], table.concat({
    "[up](../dir/my%20new.md)",
    "[root](/dir/my%20new.md#intro)",
  }, "\n"))
end)

T.test("handles markdown links without .md, UTF-8 percent-encoding, and spaces introduced on rename", function()
  local files = {
    ["old.md"] = "# Old",
    ["ä.md"] = "# Umlaut",
    ["ref.md"] = table.concat({
      "[bare](old)",
      "[plain](old.md)",
      "[utf8](%C3%A4.md)",
    }, "\n"),
  }
  local ix = build_ix(files, "obsidian")

  local plan1, err1 = rename.plan(ix, note_req("old.md", "my new.md"))
  assert(plan1, err1)
  local updated1 = check_plan_edits(files, plan1)
  T.eq(updated1["ref.md"], table.concat({
    "[bare](my%20new)",
    "[plain](my%20new.md)",
    "[utf8](%C3%A4.md)",
  }, "\n"))

  local plan2, err2 = rename.plan(ix, note_req("ä.md", "ö.md"))
  assert(plan2, err2)
  local updated2 = check_plan_edits(files, plan2)
  T.eq(updated2["ref.md"], table.concat({
    "[bare](old)",
    "[plain](old.md)",
    "[utf8](%C3%B6.md)",
  }, "\n"))
end)

T.test("leaves empty-target self anchors untouched while updating explicit self links", function()
  local files = {
    ["a/old.md"] = table.concat({
      "# Heading",
      "[[#Heading]]",
      "[jump](#heading)",
      "[[old]]",
      "[self](old.md)",
      "[root](/a/old.md)",
    }, "\n"),
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, note_req("a/old.md", "b/new.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)
  T.eq(updated["a/old.md"], table.concat({
    "# Heading",
    "[[#Heading]]",
    "[jump](#heading)",
    "[[new]]",
    "[self](new.md)",
    "[root](/b/new.md)",
  }, "\n"))
end)

T.test("wiki uses bare name only when uniquely resolving to target afterwards", function()
  local files = {
    ["a/old.md"] = "# Old",
    ["other/new.md"] = "# Existing",
    ["sub/linker.md"] = table.concat({
      "[[old]]",
      "[[old.md]]",
    }, "\n"),
    ["other/linker.md"] = "[[a/old]]",
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, note_req("a/old.md", "sub/new.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)
  T.eq(updated["sub/linker.md"], table.concat({
    "[[sub/new]]",
    "[[sub/new.md]]",
  }, "\n"))
  T.eq(updated["other/linker.md"], "[[sub/new]]")
end)

T.test("wiki simplifies rel path to bare name when unique after move", function()
  local files = {
    ["a/old.md"] = "# Old",
    ["ref.md"] = "[[a/old]]\n[[a/old.md]]",
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, note_req("a/old.md", "b/unique.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)
  T.eq(updated["ref.md"], "[[unique]]\n[[unique.md]]")
end)

T.test("wiki handles moving same basename across folders with and without collision", function()
  local solo_files = {
    ["a/same.md"] = "# Same",
    ["ref.md"] = "[[a/same]]",
  }
  local solo_ix = build_ix(solo_files, "obsidian")
  local solo_plan, solo_err = rename.plan(solo_ix, note_req("a/same.md", "b/same.md"))
  assert(solo_plan, solo_err)
  T.eq(check_plan_edits(solo_files, solo_plan)["ref.md"], "[[same]]")

  local dup_files = {
    ["a/same.md"] = "# Same",
    ["other/same.md"] = "# Other",
    ["ref.md"] = "[[a/same]]",
  }
  local dup_ix = build_ix(dup_files, "obsidian")
  local dup_plan, dup_err = rename.plan(dup_ix, note_req("a/same.md", "b/same.md"))
  assert(dup_plan, dup_err)
  T.eq(check_plan_edits(dup_files, dup_plan)["ref.md"], "[[b/same]]")
end)

T.test("wiki detects Unicode case collisions and non-md attachment collisions", function()
  local files = {
    ["a/old.md"] = "# Old",
    ["other/ärger.md"] = "# Existing",
    ["sub/bar"] = "attachment",
    ["ref.md"] = "[[old]]",
  }
  local ix = build_ix(files, "obsidian")

  local p1, e1 = rename.plan(ix, note_req("a/old.md", "sub/Ärger.md"))
  assert(p1, e1)
  T.eq(check_plan_edits(files, p1)["ref.md"], "[[sub/Ärger]]")

  -- Bare "bar" is shadowed by sub/bar and rel "sub/bar" matches the attachment,
  -- so keeping .md guarantees the link still resolves to sub/bar.md.
  local p2, e2 = rename.plan(ix, note_req("a/old.md", "sub/bar.md"))
  assert(p2, e2)
  T.eq(check_plan_edits(files, p2)["ref.md"], "[[sub/bar.md]]")
end)

T.test("wiki with .md uses rel path when a non-md file shares the stem", function()
  local files = {
    ["a/old.md"] = "# Old",
    ["other/bar"] = "attachment",
    ["ref.md"] = "[[old]]\n[[old.md]]",
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, note_req("a/old.md", "sub/bar.md"))
  assert(plan, err)
  -- resolve.link strips `.md` on fallback to by_name, so bare "bar.md" collides with other/bar.
  T.eq(check_plan_edits(files, plan)["ref.md"], "[[sub/bar]]\n[[sub/bar.md]]")
end)

T.test("uses live dirty buffer text when indexed file is unsaved", function()
  local files = {
    ["old.md"] = "# Old",
    ["ref.md"] = "no link on disk",
  }
  local ix, root = build_ix(files, "obsidian")
  local buf = vim.fn.bufadd(root .. "/ref.md")
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved [[old|Live]]" })
  ix:set("ref.md", { "unsaved [[old|Live]]" }, { dirty = true })

  local plan, err = rename.plan(ix, note_req("old.md", "new.md"))
  assert(plan, err)
  T.eq(plan.edits["ref.md"], {
    { line = 0, col = 10, end_col = 13, old = "old", new = "new" },
  })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("updated links all resolve to target in post-move index", function()
  local files = {
    ["dir/old.md"] = "# Intro\n\nbody ^b1\n",
    ["other/dup.md"] = "# Dup",
    ["sub/a.md"] = "[[old]] [[old#Intro|Hi]] [md](../dir/old.md#intro) ![[old#^b1]]",
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, note_req("dir/old.md", "target/dup.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)

  ix:remove("dir/old.md")
  ix:set("target/dup.md", text.lines(files["dir/old.md"]))
  ix:set("sub/a.md", text.lines(updated["sub/a.md"]))
  T.eq(#ix.docs["sub/a.md"].links, 4)
  for _, span in ipairs(ix.docs["sub/a.md"].links) do
    local hit = resolve.link(ix, "sub/a.md", span)
    assert(hit and hit.rel == "target/dup.md", "link failed to resolve: " .. vim.inspect(span))
  end
end)
