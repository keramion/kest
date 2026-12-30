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

T.test("heading rename leaves an anchor that decodes to NUL alone", function()
  local ix = build_ix({ ["a.md"] = "# h", ["b.md"] = "[x](a.md#%00)" }, "gfm")
  local plan = assert(rename.plan(ix, { kind = "heading", rel = "a.md", line = 0, new = "new" }))
  T.eq(plan.edits["b.md"], nil)
end)

T.test("heading rename copes with a target that now decodes to NUL on disk", function()
  local ix, root = build_ix({ ["a.md"] = "# h", ["b.md"] = "[x](a.md#h)" }, "gfm")
  -- Same length, so the stale backlink still points at a link.
  vim.fn.writefile({ "[x](%00x#h)" }, root .. "/b.md")
  local plan = assert(rename.plan(ix, { kind = "heading", rel = "a.md", line = 0, new = "new" }))
  T.eq(plan.edits["b.md"], nil)
end)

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

  -- An extensionless target means the note, so the attachment does not shadow it.
  local p2, e2 = rename.plan(ix, note_req("a/old.md", "sub/bar.md"))
  assert(p2, e2)
  T.eq(check_plan_edits(files, p2)["ref.md"], "[[bar]]")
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
  -- A spelled-out "bar.md" also finds other/bar, so only that link needs the path.
  T.eq(check_plan_edits(files, plan)["ref.md"], "[[bar]]\n[[sub/bar.md]]")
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
  local plan, err = rename.plan(ix, note_req("dir/old.md", "dest/dup.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)

  ix:remove("dir/old.md")
  ix:set("dest/dup.md", text.lines(files["dir/old.md"]))
  ix:set("sub/a.md", text.lines(updated["sub/a.md"]))
  T.eq(#ix.docs["sub/a.md"].links, 4)
  for _, span in ipairs(ix.docs["sub/a.md"].links) do
    local hit = resolve.link(ix, "sub/a.md", span)
    assert(hit and hit.rel == "dest/dup.md", "link failed to resolve: " .. vim.inspect(span))
  end
end)

local function heading_req(rel, line, new)
  return { kind = "heading", rel = rel, line = line, new = new }
end

T.test("move to a subfolder keeps its own relative md links and images working", function()
  local files = {
    ["a.md"] = table.concat({
      "# A",
      "[other](other.md)",
      "[sec](other.md#intro)",
      "[sib](sub/sib.md)",
      "[dot](./sub/sib.md)",
      "[dotup](./other.md)",
      "![img](assets/pic.png)",
      "![spaced](<assets/my pic.png>)",
      "![pct](assets/my%20pic.png)",
      '[![img](assets/pic.png)](other.md "Title")',
      "[root](/other.md)",
      "[web](https://example.com)",
      "[jump](#a)",
      "[self](a.md)",
      "[broken](missing.md)",
    }, "\n"),
    ["other.md"] = "# Intro\n\n[back](a.md)",
    ["sub/sib.md"] = "# Sib",
    ["assets/pic.png"] = "png",
    ["assets/my pic.png"] = "png2",
  }
  local ix = build_ix(files, "gfm")
  local plan, err = rename.plan(ix, note_req("a.md", "sub/a.md"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)

  T.eq(updated["sub/a.md"], nil)
  T.eq(updated["other.md"], "# Intro\n\n[back](sub/a.md)")
  T.eq(updated["a.md"], table.concat({
    "# A",
    "[other](../other.md)",
    "[sec](../other.md#intro)",
    "[sib](sib.md)",
    "[dot](./sib.md)",
    "[dotup](../other.md)",
    "![img](../assets/pic.png)",
    "![spaced](<../assets/my pic.png>)",
    "![pct](../assets/my%20pic.png)",
    '[![img](../assets/pic.png)](../other.md "Title")',
    "[root](/other.md)",
    "[web](https://example.com)",
    "[jump](#a)",
    "[self](a.md)",
    "[broken](missing.md)",
  }, "\n"))

  ix:remove("a.md")
  ix:set("sub/a.md", text.lines(updated["a.md"]))
  local expected = {
    ["other"] = "other.md",
    ["sec"] = "other.md",
    ["sib"] = "sub/sib.md",
    ["dot"] = "sub/sib.md",
    ["dotup"] = "other.md",
    ["img"] = "assets/pic.png",
    ["spaced"] = "assets/my pic.png",
    ["pct"] = "assets/my pic.png",
    ["root"] = "other.md",
    ["jump"] = "sub/a.md",
    ["self"] = "sub/a.md",
  }
  for _, span in ipairs(ix.docs["sub/a.md"].links) do
    local line_text = text.lines(updated["a.md"])[span.line + 1]
    local label = line_text:sub(span.inner_s + 1, span.inner_e)
    local target = expected[label]
    if target then
      local hit = resolve.link(ix, "sub/a.md", span)
      assert(hit and hit.rel == target, "link " .. label .. " broke: " .. vim.inspect(hit))
    end
  end
end)

T.test("move across folders handles moving up, sibling folders, and obsidian fallback links", function()
  local files = {
    ["dir/a.md"] = "[same](other.md)\n[up](../root.md)\n[wiki](wiki_only)",
    ["dir/other.md"] = "# Other",
    ["root.md"] = "# Root",
    ["nested/wiki_only.md"] = "# Wiki",
  }
  local ix = build_ix(files, "obsidian")

  local up_plan, up_err = rename.plan(ix, note_req("dir/a.md", "a.md"))
  assert(up_plan, up_err)
  T.eq(check_plan_edits(files, up_plan)["dir/a.md"], "[same](dir/other.md)\n[up](root.md)\n[wiki](wiki_only)")

  local sib_plan, sib_err = rename.plan(ix, note_req("dir/a.md", "alt/a.md"))
  assert(sib_plan, sib_err)
  T.eq(check_plan_edits(files, sib_plan)["dir/a.md"], "[same](../dir/other.md)\n[up](../root.md)\n[wiki](wiki_only)")

  local same_plan, same_err = rename.plan(ix, note_req("dir/a.md", "dir/b.md"))
  assert(same_plan, same_err)
  T.eq(same_plan.edits, {})
end)

T.test("heading rename refuses invalid requests", function()
  local not_ready = build_ix({ ["a.md"] = "# Old" }, "obsidian", { not_ready = true })
  local p0, e0 = rename.plan(not_ready, heading_req("a.md", 0, "New"))
  T.eq(p0, nil)
  assert(type(e0) == "string" and e0 ~= "")

  local ix = build_ix({ ["a.md"] = "# Old\n\nbody" }, "obsidian")
  local bad = {
    heading_req("missing.md", 0, "New"),
    heading_req(".obsidian/a.md", 0, "New"),
    heading_req("a.md", -1, "New"),
    heading_req("a.md", 1.5, "New"),
    heading_req("a.md", 2, "New"),
    heading_req("a.md", 0, ""),
    heading_req("a.md", 0, "   "),
    heading_req("a.md", 0, "Old"),
    heading_req("a.md", 0, "  Old  "),
    heading_req("a.md", 0, "Line1\nLine2"),
    heading_req("a.md", 0, "Line1\rLine2"),
    heading_req("a.md", 0, "Bad\0Name"),
  }
  for i, req in ipairs(bad) do
    local plan, err = rename.plan(ix, req)
    T.eq(plan, nil, "case " .. i .. " should fail: " .. vim.inspect(req))
    assert(type(err) == "string" and err ~= "", "case " .. i .. " needs error message")
  end
end)

T.test("heading rename updates heading line and wiki anchors across files and same file", function()
  local files = {
    ["a.md"] = table.concat({
      "## Old",
      "[[#Old]]",
      "[[#Old|Jump]]",
      "[[#Other]]",
      "## Other",
    }, "\n"),
    ["b.md"] = table.concat({
      "[[a#Old]]",
      "[[a#Old|Display]]",
      "[[ a # Old | Display ]]",
      "![[a#Old]]",
      "| [[a#Old\\|Cell]] |",
      "[[a]]",
      "[[a#^old]]",
      "[[a#Other]]",
      "[fb](a#Old)",
      "`[[a#Old]]`",
    }, "\n"),
  }
  local ix = build_ix(files, "obsidian")
  ix.skipped = 3
  local plan, err = rename.plan(ix, heading_req("a.md", 0, "New Title"))
  assert(plan, err)
  T.eq(plan.move, nil)
  T.eq(plan.skipped, 3)

  local updated = check_plan_edits(files, plan)
  T.eq(updated["a.md"], table.concat({
    "## New Title",
    "[[#New Title]]",
    "[[#New Title|Jump]]",
    "[[#Other]]",
    "## Other",
  }, "\n"))
  T.eq(updated["b.md"], table.concat({
    "[[a#New Title]]",
    "[[a#New Title|Display]]",
    "[[ a # New Title | Display ]]",
    "![[a#New Title]]",
    "| [[a#New Title\\|Cell]] |",
    "[[a]]",
    "[[a#^old]]",
    "[[a#Other]]",
    "[fb](a#New%20Title)",
    "`[[a#Old]]`",
  }, "\n"))

  ix:set("a.md", text.lines(updated["a.md"]))
  ix:set("b.md", text.lines(updated["b.md"]))
  -- Check that the percent-encoded fallback link resolves back to the renamed heading.
  local fb = ix.docs["b.md"].links[9]
  T.eq(fb.kind, "link")
  local hit = resolve.link(ix, "b.md", fb)
  T.eq(hit.rel, "a.md")
  T.eq(hit.line, 0)
end)

T.test("heading rename preserves indent, quote, closing hashes, trailing space, and block id", function()
  local files = {
    ["a.md"] = table.concat({
      "  ## Indented",
      "> ### Quoted",
      "## Closed ##",
      "## Spaced   ",
      "## Block ^blk1",
    }, "\n"),
    ["b.md"] = "[[a#Block]] [[a#^blk1]]",
  }
  local ix = build_ix(files, "obsidian")

  T.eq(check_plan_edits(files, assert(rename.plan(ix, heading_req("a.md", 0, "One"))))["a.md"]:match("^[^\n]+"), "  ## One")
  T.eq(check_plan_edits(files, assert(rename.plan(ix, heading_req("a.md", 1, "Two"))))["a.md"]:match("\n([^\n]+)"), "> ### Two")
  T.eq(check_plan_edits(files, assert(rename.plan(ix, heading_req("a.md", 2, "Three"))))["a.md"], table.concat({
    "  ## Indented",
    "> ### Quoted",
    "## Three ##",
    "## Spaced   ",
    "## Block ^blk1",
  }, "\n"))
  T.eq(check_plan_edits(files, assert(rename.plan(ix, heading_req("a.md", 3, "Four"))))["a.md"], table.concat({
    "  ## Indented",
    "> ### Quoted",
    "## Closed ##",
    "## Four   ",
    "## Block ^blk1",
  }, "\n"))

  local blk_plan = assert(rename.plan(ix, heading_req("a.md", 4, "Five")))
  local blk_updated = check_plan_edits(files, blk_plan)
  T.eq(blk_updated["a.md"]:match("[^\n]+$"), "## Five ^blk1")
  T.eq(blk_updated["b.md"], "[[a#Five]] [[a#^blk1]]")
end)

T.test("heading rename drops wiki-forbidden chars matching completion", function()
  local complete = require("rustim.notes.complete")
  local files = {
    ["a.md"] = "## Old\n\n[[#Old]]",
    ["b.md"] = "[[a#Old]]",
  }
  local ix = build_ix(files, "obsidian")
  local plan, err = rename.plan(ix, heading_req("a.md", 0, "Item [1] | #2 ^a b"))
  assert(plan, err)
  local updated = check_plan_edits(files, plan)
  T.eq(updated["a.md"], "## Item [1] | #2 ^a b\n\n[[#Item 1 2 a b]]")
  T.eq(updated["b.md"], "[[a#Item 1 2 a b]]")

  ix:set("a.md", text.lines(updated["a.md"]))
  ix:set("b.md", text.lines(updated["b.md"]))
  local items = complete.items(ix, "b.md", "[[a#", 0, 4)
  T.eq(items[1].textEdit.newText, "Item 1 2 a b]]")
  local hit = resolve.link(ix, "b.md", ix.docs["b.md"].links[1])
  T.eq(hit.rel, "a.md")
  T.eq(hit.line, 0)
end)

T.test("heading rename in gfm updates slug anchors including percent-encoded UTF-8", function()
  local files = {
    ["a.md"] = "## Old Title\n\n[self](#old-title)\n\n## Über",
    ["b.md"] = table.concat({
      "[x](a.md#old-title)",
      "[y](a.md#Old-Title)",
      '[z](<a.md#old-title> "T")',
      "[![img](pic.png)](a.md#old-title)",
      "[root](/a.md#old-title)",
      "[plain](a.md)",
      "[u](a.md#über)",
      "[p](a.md#%C3%BCber)",
    }, "\n"),
    ["pic.png"] = "png",
  }
  local ix = build_ix(files, "gfm")
  local p1, e1 = rename.plan(ix, heading_req("a.md", 0, "New Title"))
  assert(p1, e1)
  local u1 = check_plan_edits(files, p1)
  T.eq(u1["a.md"], "## New Title\n\n[self](#new-title)\n\n## Über")
  T.eq(u1["b.md"], table.concat({
    "[x](a.md#new-title)",
    "[y](a.md#new-title)",
    '[z](<a.md#new-title> "T")',
    "[![img](pic.png)](a.md#new-title)",
    "[root](/a.md#new-title)",
    "[plain](a.md)",
    "[u](a.md#über)",
    "[p](a.md#%C3%BCber)",
  }, "\n"))

  local p2, e2 = rename.plan(ix, heading_req("a.md", 4, "Ärger"))
  assert(p2, e2)
  local u2 = check_plan_edits(files, p2)
  T.eq(u2["a.md"], "## Old Title\n\n[self](#old-title)\n\n## Ärger")
  T.eq(u2["b.md"], table.concat({
    "[x](a.md#old-title)",
    "[y](a.md#Old-Title)",
    '[z](<a.md#old-title> "T")',
    "[![img](pic.png)](a.md#old-title)",
    "[root](/a.md#old-title)",
    "[plain](a.md)",
    "[u](a.md#ärger)",
    "[p](a.md#%C3%A4rger)",
  }, "\n"))
end)

T.test("heading rename handles duplicate headings in gfm", function()
  local files = {
    ["a.md"] = table.concat({
      "# Intro",
      "# Intro",
      "# Intro",
      "[h0](#intro) [h1](#intro-1) [h2](#intro-2)",
    }, "\n"),
    ["b.md"] = "[h0](a.md#intro) [h1](a.md#intro-1) [h2](a.md#intro-2)",
  }

  local ix0 = build_ix(files, "gfm")
  local p0, e0 = rename.plan(ix0, heading_req("a.md", 0, "Overview"))
  assert(p0, e0)
  local u0 = check_plan_edits(files, p0)
  T.eq(u0["a.md"], table.concat({
    "# Overview",
    "# Intro",
    "# Intro",
    "[h0](#overview) [h1](#intro) [h2](#intro-1)",
  }, "\n"))
  T.eq(u0["b.md"], "[h0](a.md#overview) [h1](a.md#intro) [h2](a.md#intro-1)")
  ix0:set("a.md", text.lines(u0["a.md"]))
  ix0:set("b.md", text.lines(u0["b.md"]))
  for i, line in ipairs({ 0, 1, 2 }) do
    T.eq(resolve.link(ix0, "a.md", ix0.docs["a.md"].links[i]).line, line)
    T.eq(resolve.link(ix0, "b.md", ix0.docs["b.md"].links[i]).line, line)
  end

  local ix1 = build_ix(files, "gfm")
  local p1, e1 = rename.plan(ix1, heading_req("a.md", 1, "Details"))
  assert(p1, e1)
  local u1 = check_plan_edits(files, p1)
  T.eq(u1["a.md"], table.concat({
    "# Intro",
    "# Details",
    "# Intro",
    "[h0](#intro) [h1](#details) [h2](#intro-1)",
  }, "\n"))
  T.eq(u1["b.md"], "[h0](a.md#intro) [h1](a.md#details) [h2](a.md#intro-1)")
  ix1:set("a.md", text.lines(u1["a.md"]))
  ix1:set("b.md", text.lines(u1["b.md"]))
  for i, line in ipairs({ 0, 1, 2 }) do
    T.eq(resolve.link(ix1, "a.md", ix1.docs["a.md"].links[i]).line, line)
    T.eq(resolve.link(ix1, "b.md", ix1.docs["b.md"].links[i]).line, line)
  end
end)

T.test("heading rename handles duplicate headings in obsidian", function()
  local files = {
    ["a.md"] = "# Intro\n# Intro\n[[#Intro]]\n[s0](#intro) [s1](#intro-1)",
    ["b.md"] = "[[a#Intro]] [s0](a.md#intro) [s1](a.md#intro-1)",
  }

  local ix0 = build_ix(files, "obsidian")
  local p0, e0 = rename.plan(ix0, heading_req("a.md", 0, "Overview"))
  assert(p0, e0)
  local u0 = check_plan_edits(files, p0)
  T.eq(u0["a.md"], "# Overview\n# Intro\n[[#Overview]]\n[s0](#overview) [s1](#intro)")
  T.eq(u0["b.md"], "[[a#Overview]] [s0](a.md#overview) [s1](a.md#intro)")

  local ix1 = build_ix(files, "obsidian")
  local p1, e1 = rename.plan(ix1, heading_req("a.md", 1, "Details"))
  assert(p1, e1)
  local u1 = check_plan_edits(files, p1)
  T.eq(u1["a.md"], "# Intro\n# Details\n[[#Intro]]\n[s0](#intro) [s1](#details)")
  T.eq(u1["b.md"], "[[a#Intro]] [s0](a.md#intro) [s1](a.md#details)")
end)

T.test("heading rename uses dirty buffers and avoids overlapping self-link in heading", function()
  local files = {
    ["a.md"] = "# Old\n\ndisk",
    ["b.md"] = "disk",
  }
  local ix, root = build_ix(files, "obsidian")
  local bufa = vim.fn.bufadd(root .. "/a.md")
  vim.fn.bufload(bufa)
  vim.api.nvim_buf_set_lines(bufa, 0, -1, false, { "## [[#Old]]", "[[#Old]]" })
  ix:set("a.md", { "## [[#Old]]", "[[#Old]]" }, { dirty = true })

  local bufb = vim.fn.bufadd(root .. "/b.md")
  vim.fn.bufload(bufb)
  vim.api.nvim_buf_set_lines(bufb, 0, -1, false, { "[[a#Old]]" })
  ix:set("b.md", { "[[a#Old]]" }, { dirty = true })

  local plan, err = rename.plan(ix, heading_req("a.md", 0, "New"))
  assert(plan, err)
  T.eq(apply_edits("## [[#Old]]\n[[#Old]]", plan.edits["a.md"]), "## New\n[[#New]]")
  T.eq(apply_edits("[[a#Old]]", plan.edits["b.md"]), "[[a#New]]")

  vim.api.nvim_buf_delete(bufa, { force = true })
  vim.api.nvim_buf_delete(bufb, { force = true })
end)

local function read_file(path)
  local fd = assert(vim.uv.fs_open(path, "r", 0))
  local st = assert(vim.uv.fs_fstat(fd))
  local data = st.size > 0 and assert(vim.uv.fs_read(fd, st.size, 0)) or ""
  assert(vim.uv.fs_close(fd))
  return data
end

local function file_mode(path)
  local st = assert(vim.uv.fs_lstat(path))
  return bit.band(st.mode, 511)
end

local function has_failed_for(res, rel)
  for _, item in ipairs(res.failed) do
    if item[1] == rel and type(item[2]) == "string" and item[2] ~= "" then
      return true
    end
  end
  return false
end

local function list_tmp_files(dir)
  local found = {}
  for name in vim.fs.dir(dir, { depth = math.huge }) do
    if name:sub(-11) == ".rustim-tmp" then
      found[#found + 1] = name
    end
  end
  return found
end

T.test("describe summarizes move, sorted edits, and skipped count", function()
  T.eq(rename.describe(nil), {})
  T.eq(rename.describe({ edits = {}, skipped = 0 }), {})
  T.eq(rename.describe({
    move = { from = "old.md", to = "sub/new.md" },
    edits = {
      ["z.md"] = {
        { line = 0, col = 0, end_col = 3, old = "old", new = "new" },
        { line = 1, col = 0, end_col = 3, old = "old", new = "new" },
      },
      ["a.md"] = {
        { line = 0, col = 0, end_col = 3, old = "old", new = "new" },
      },
      ["empty.md"] = {},
    },
    skipped = 2,
  }), {
    "move old.md -> sub/new.md",
    "a.md:1  old -> new",
    "z.md:1  old -> new",
    "z.md:2  old -> new",
    "warning: 2 files skipped during indexing (not updated)",
  })

  local one_skip = rename.describe({ edits = {}, skipped = 1 })
  T.eq(one_skip, {
    "warning: 1 file skipped during indexing (not updated)",
  })
end)

T.test("apply refuses everything when an affected buffer is modified", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["ref.md"] = "See [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  local buf_ref = vim.fn.bufadd(root .. "/ref.md")
  vim.fn.bufload(buf_ref)
  vim.api.nvim_buf_set_lines(buf_ref, 0, -1, false, { "Unsaved [[old]]!" })
  T.eq(vim.bo[buf_ref].modified, true)

  local res = rename.apply(ix, plan)
  T.eq(res.done, {})
  assert(has_failed_for(res, "ref.md"), "expected failure for modified ref.md: " .. vim.inspect(res))
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil, "old.md must remain")
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil, "new.md must not be created")
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")

  vim.api.nvim_buf_delete(buf_ref, { force = true })

  -- Also refuse when the moved file itself has a modified loaded buffer.
  local buf_old = vim.fn.bufadd(root .. "/old.md")
  vim.fn.bufload(buf_old)
  vim.api.nvim_buf_set_lines(buf_old, 0, -1, false, { "# Unsaved" })
  local res2 = rename.apply(ix, plan)
  T.eq(res2.done, {})
  assert(has_failed_for(res2, "old.md"), "expected failure for modified old.md: " .. vim.inspect(res2))
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil)
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")

  vim.api.nvim_buf_delete(buf_old, { force = true })
end)

T.test("apply refuses everything when a file changed on disk since planning", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["ref1.md"] = "See [[old]].\n",
    ["ref2.md"] = "Also [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  -- Mutate ref2.md after planning so old text no longer matches.
  local fd = assert(vim.uv.fs_open(root .. "/ref2.md", "w", 420))
  assert(vim.uv.fs_write(fd, "Changed [[other]].\n", 0))
  assert(vim.uv.fs_close(fd))

  local res = rename.apply(ix, plan)
  T.eq(res.done, {})
  assert(has_failed_for(res, "ref2.md"), "expected failure for changed ref2.md: " .. vim.inspect(res))
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil, "old.md must not be moved")
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil, "new.md must not exist")
  T.eq(read_file(root .. "/ref1.md"), "See [[old]].\n", "ref1.md must stay untouched")
  T.eq(read_file(root .. "/ref2.md"), "Changed [[other]].\n")
end)

T.test("apply refuses everything when destination already exists", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["ref.md"] = "See [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  -- Regular file created after plan.
  local fd = assert(vim.uv.fs_open(root .. "/new.md", "w", 420))
  assert(vim.uv.fs_write(fd, "existing\n", 0))
  assert(vim.uv.fs_close(fd))

  local res = rename.apply(ix, plan)
  T.eq(res.done, {})
  assert(has_failed_for(res, "new.md"), "expected failure for existing destination: " .. vim.inspect(res))
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(read_file(root .. "/new.md"), "existing\n")
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")

  -- Dangling symlink at destination.
  assert(vim.uv.fs_unlink(root .. "/new.md"))
  assert(vim.uv.fs_symlink(root .. "/missing.md", root .. "/new.md"))
  local res2 = rename.apply(ix, plan)
  T.eq(res2.done, {})
  assert(#res2.failed > 0, "expected failure for dangling symlink at destination")
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")
end)

T.test("apply refuses symlinks as source, edited target, or destination parent", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["real_ref.md"] = "See [[old]].\n",
    ["ref.md"] = "See [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  -- Replace ref.md with a symlink to real_ref.md after planning.
  assert(vim.uv.fs_unlink(root .. "/ref.md"))
  assert(vim.uv.fs_symlink(root .. "/real_ref.md", root .. "/ref.md"))

  local res = rename.apply(ix, plan)
  T.eq(res.done, {})
  assert(has_failed_for(res, "ref.md"), "expected symlink refusal for ref.md: " .. vim.inspect(res))
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil)
  T.eq(read_file(root .. "/real_ref.md"), "See [[old]].\n")

  -- Replace old.md with a symlink.
  assert(vim.uv.fs_unlink(root .. "/ref.md"))
  assert(vim.uv.fs_rename(root .. "/real_ref.md", root .. "/ref.md"))
  local files2 = { ["old.md"] = "# Old\n", ["real_old.md"] = "# Old\n" }
  local ix2, root2 = build_ix(files2, "obsidian")
  local plan2 = assert(rename.plan(ix2, note_req("old.md", "new.md")))
  assert(vim.uv.fs_unlink(root2 .. "/old.md"))
  assert(vim.uv.fs_symlink(root2 .. "/real_old.md", root2 .. "/old.md"))
  local res2 = rename.apply(ix2, plan2)
  T.eq(res2.done, {})
  assert(has_failed_for(res2, "old.md"), "expected symlink refusal for old.md: " .. vim.inspect(res2))
  assert(vim.uv.fs_lstat(root2 .. "/real_old.md") ~= nil)

  -- Symlink destination parent directory.
  local ix3, root3 = build_ix({ ["old.md"] = "# Old\n" }, "obsidian")
  vim.fn.mkdir(root3 .. "/real_dir", "p")
  assert(vim.uv.fs_symlink(root3 .. "/real_dir", root3 .. "/sym_dir"))
  local res3 = rename.apply(ix3, {
    move = { from = "old.md", to = "sym_dir/new.md" },
    edits = {},
    skipped = 0,
  })
  T.eq(res3.done, {})
  assert(#res3.failed > 0, "expected symlink parent refusal")
  assert(vim.uv.fs_lstat(root3 .. "/old.md") ~= nil)
end)

T.test("apply copies where hard links fail and aborts edits when the move fails", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["ref.md"] = "See [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  local uv = vim.uv
  local orig_link = uv.fs_link
  local orig_copy = uv.fs_copyfile
  local copy_called, excl_seen = false, false

  -- First verify move failure aborts all edits.
  uv.fs_link = function() return nil, "EPERM: operation not permitted", "EPERM" end
  uv.fs_copyfile = function() return nil, "ENOSPC: no space left on device", "ENOSPC" end
  local fail_ok, fail_res = pcall(rename.apply, ix, plan)
  uv.fs_link = orig_link
  uv.fs_copyfile = orig_copy
  assert(fail_ok, fail_res)
  T.eq(fail_res.done, {})
  assert(has_failed_for(fail_res, "old.md"), "expected move failure: " .. vim.inspect(fail_res))
  assert(uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(uv.fs_lstat(root .. "/new.md"), nil)
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")

  -- A filesystem without hard links reports EPERM; the exclusive copy takes over.
  uv.fs_link = function() return nil, "EPERM: operation not permitted", "EPERM" end
  uv.fs_copyfile = function(src, dst, flags)
    copy_called = true
    excl_seen = type(flags) == "table" and flags.excl == true
    return orig_copy(src, dst, flags)
  end
  local exdev_ok, exdev_res = pcall(rename.apply, ix, plan)
  uv.fs_link = orig_link
  uv.fs_copyfile = orig_copy
  assert(exdev_ok, exdev_res)
  T.eq(copy_called, true)
  T.eq(excl_seen, true)
  T.eq(exdev_res.failed, {})
  T.eq(uv.fs_lstat(root .. "/old.md"), nil)
  T.eq(read_file(root .. "/new.md"), "# Old\n")
  T.eq(read_file(root .. "/ref.md"), "See [[new]].\n")
end)

T.test("apply rolls back the move when the source cannot be unlinked", function()
  local uv = vim.uv
  for _, case in ipairs({ "hard link", "copy fallback" }) do
    local files = {
      ["a.md"] = "# A\n\nbody\n",
      ["other.md"] = "See [[a]].\n",
    }
    local ix, root = build_ix(files, "obsidian")
    local plan = assert(rename.plan(ix, note_req("a.md", "sub/b.md")))
    assert(plan.edits["other.md"], "plan must rewrite other.md")

    local orig_link, orig_unlink = uv.fs_link, uv.fs_unlink
    local linked, dest_existed = nil, false
    uv.fs_link = function(src, dst)
      if case == "copy fallback" then
        linked = false
        return nil, "EXDEV", "EXDEV"
      end
      local ok, err, name = orig_link(src, dst)
      linked = ok == true
      return ok, err, name
    end
    uv.fs_unlink = function(path)
      if path == root .. "/a.md" then
        dest_existed = uv.fs_lstat(root .. "/sub/b.md") ~= nil
        return nil, "EACCES: permission denied", "EACCES"
      end
      return orig_unlink(path)
    end
    local ok, res = pcall(rename.apply, ix, plan)
    uv.fs_link, uv.fs_unlink = orig_link, orig_unlink
    assert(ok, res)

    T.eq(linked, case == "hard link", case .. ": wrong move path")
    assert(dest_existed, case .. ": destination must exist before the source is unlinked")
    T.eq(res.done, {}, case)
    assert(#res.failed > 0, case .. ": expected a failure")
    assert(has_failed_for(res, "a.md"), case .. ": expected move failure: " .. vim.inspect(res))
    T.eq(read_file(root .. "/a.md"), files["a.md"], case)
    T.eq(uv.fs_lstat(root .. "/sub/b.md"), nil, case .. ": destination must be removed")
    T.eq(uv.fs_lstat(root .. "/sub"), nil, case .. ": created folder must be removed")
    T.eq(read_file(root .. "/other.md"), files["other.md"], case)
  end
end)

T.test("apply rewrites via sibling .rustim-tmp files and preserves modes and line endings", function()
  local files = {
    ["old.md"] = "\xef\xbb\xbf# Old\r\n[[old]]\r\n",
    ["ref.md"] = "See [[old]].\r\nno trailing",
    ["exec.md"] = "Exec [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  assert(vim.uv.fs_chmod(root .. "/old.md", tonumber("600", 8)))
  assert(vim.uv.fs_chmod(root .. "/ref.md", tonumber("664", 8)))
  assert(vim.uv.fs_chmod(root .. "/exec.md", tonumber("755", 8)))

  local expected_ref_mode = file_mode(root .. "/ref.md")
  local expected_exec_mode = file_mode(root .. "/exec.md")
  local expected_old_mode = file_mode(root .. "/old.md")

  local plan = assert(rename.plan(ix, note_req("old.md", "sub/new.md")))

  local uv = vim.uv
  local orig_rename = uv.fs_rename
  local seen_renames = {}
  uv.fs_rename = function(src, dst)
    seen_renames[#seen_renames + 1] = { src = src, dst = dst }
    return orig_rename(src, dst)
  end
  local ok, res = pcall(rename.apply, ix, plan)
  uv.fs_rename = orig_rename
  assert(ok, res)
  T.eq(res.failed, {})
  T.eq(#seen_renames, 3)
  for _, op in ipairs(seen_renames) do
    T.eq(vim.fs.dirname(op.src), vim.fs.dirname(op.dst), "temp file must be sibling")
    T.eq(op.src:sub(-11), ".rustim-tmp", "temp file must end with .rustim-tmp: " .. op.src)
  end
  T.eq(list_tmp_files(root), {}, "no temp files should remain")

  T.eq(file_mode(root .. "/sub/new.md"), expected_old_mode)
  T.eq(file_mode(root .. "/ref.md"), expected_ref_mode)
  T.eq(file_mode(root .. "/exec.md"), expected_exec_mode)
  T.eq(read_file(root .. "/sub/new.md"), "\xef\xbb\xbf# Old\r\n[[new]]\r\n")
  T.eq(read_file(root .. "/ref.md"), "See [[new]].\r\nno trailing")
  T.eq(read_file(root .. "/exec.md"), "Exec [[new]].\n")
end)

T.test("apply points open buffer at new path, :w succeeds, old stays absent, checktimes others, updates index", function()
  local files = {
    ["old.md"] = "# Old\n\n[[old]]\n",
    ["ref.md"] = "Link [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/old.md"))
  local buf_old = vim.api.nvim_get_current_buf()
  local buf_ref = vim.fn.bufadd(root .. "/ref.md")
  vim.fn.bufload(buf_ref)

  local plan = assert(rename.plan(ix, note_req("old.md", "sub/new.md")))
  local res = rename.apply(ix, plan)
  T.eq(res.failed, {})
  T.eq(vim.uv.fs_lstat(root .. "/old.md"), nil)
  assert(vim.uv.fs_lstat(root .. "/sub/new.md") ~= nil)

  -- Open buffer moved to new path and reloaded updated content.
  T.eq(vim.api.nvim_buf_get_name(buf_old), root .. "/sub/new.md")
  T.eq(vim.bo[buf_old].modified, false)
  T.eq(vim.api.nvim_buf_get_lines(buf_old, 0, -1, false), { "# Old", "", "[[new]]" })

  -- :w writes to the new path and does not recreate the old path.
  vim.api.nvim_buf_set_lines(buf_old, 0, -1, false, { "# Old", "", "[[new]] edited" })
  vim.cmd("silent write")
  T.eq(vim.uv.fs_lstat(root .. "/old.md"), nil, "old path must stay absent after :w")
  T.eq(read_file(root .. "/sub/new.md"), "# Old\n\n[[new]] edited\n")

  -- Other open unmodified buffer refreshed via checktime.
  T.eq(vim.api.nvim_buf_get_lines(buf_ref, 0, -1, false), { "Link [[new]]." })

  -- Index updated.
  T.eq(ix.docs["old.md"], nil)
  assert(ix.docs["sub/new.md"] ~= nil)
  T.eq(ix.docs["ref.md"].links[1].target, "new")

  -- Renaming back to the original path succeeds despite Neovim's unlisted ghost buffer.
  local back_plan = assert(rename.plan(ix, note_req("sub/new.md", "old.md")))
  local back_res = rename.apply(ix, back_plan)
  T.eq(back_res.failed, {})
  T.eq(vim.api.nvim_buf_get_name(buf_old), root .. "/old.md")
  T.eq(vim.uv.fs_lstat(root .. "/sub/new.md"), nil)
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)

  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf_old, { force = true })
  vim.api.nvim_buf_delete(buf_ref, { force = true })
end)

T.test("apply reports per-file write failures without stopping remaining files", function()
  local files = {
    ["old.md"] = "# Old\n",
    ["a_ref.md"] = "A [[old]].\n",
    ["b_ref.md"] = "B [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, note_req("old.md", "new.md")))

  local uv = vim.uv
  local orig_rename = uv.fs_rename
  uv.fs_rename = function(src, dst)
    if dst == root .. "/a_ref.md" then
      return nil, "EACCES: permission denied", "EACCES"
    end
    return orig_rename(src, dst)
  end
  local ok, res = pcall(rename.apply, ix, plan)
  uv.fs_rename = orig_rename
  assert(ok, res)

  assert(has_failed_for(res, "a_ref.md"), "expected failure for a_ref.md: " .. vim.inspect(res))
  T.eq(res.done, { "b_ref.md", "new.md" })
  T.eq(read_file(root .. "/a_ref.md"), "A [[old]].\n")
  T.eq(read_file(root .. "/b_ref.md"), "B [[new]].\n")
  T.eq(list_tmp_files(root), {}, "failed temp file must be cleaned up")
end)

T.test("apply executes heading rename plans and updates index", function()
  local files = {
    ["a.md"] = "## Old\n\n[[#Old]]\n",
    ["b.md"] = "[[a#Old]]\n",
  }
  local ix, root = build_ix(files, "obsidian")
  local plan = assert(rename.plan(ix, heading_req("a.md", 0, "New Heading")))
  local res = rename.apply(ix, plan)
  T.eq(res.failed, {})
  T.eq(res.done, { "a.md", "b.md" })
  T.eq(read_file(root .. "/a.md"), "## New Heading\n\n[[#New Heading]]\n")
  T.eq(read_file(root .. "/b.md"), "[[a#New Heading]]\n")
  T.eq(ix.docs["a.md"].headings[1].text, "New Heading")
  T.eq(ix.docs["b.md"].links[1].anchor, "New Heading")
end)

local function make_ctx(ix, root, rel, buf)
  local flavor = require("rustim.notes.flavor")
  return {
    buf = buf,
    path = root .. "/" .. rel,
    root = root,
    flavor = ix.flavor,
    profile = flavor.get(ix.flavor),
    ix = ix,
    rel = rel,
  }
end

local function with_ui_input(handler, fn)
  local orig_input = vim.ui.input
  local orig_notify = vim.notify
  local notices = {}
  vim.ui.input = handler
  vim.notify = function(msg, level)
    notices[#notices + 1] = { msg = msg, level = level }
  end
  local ok, err = pcall(fn, notices)
  vim.ui.input = orig_input
  vim.notify = orig_notify
  assert(ok, err)
end

-- `ui` plans only after the index has been refreshed, which takes a few turns of
-- the event loop.
local real_ui = rename.ui
rename.ui = function(ctx)
  real_ui(ctx)
  assert(vim.wait(5000, function()
    return not (ctx and ctx.ix and ctx.ix.job)
  end), "refresh did not finish")
end

local function find_scratch_win()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].buftype == "nofile" then
      return win, buf
    end
  end
  return nil, nil
end

T.test("ui declines note rename without changing disk, buffer, or quickfix list", function()
  local files = {
    ["old.md"] = "# Old\n\nBody text.\n",
    ["ref.md"] = "See [[old]].\n",
  }
  local ix, root = build_ix(files, "obsidian")
  ix.skipped = 2
  vim.fn.setqflist({}, "r")
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/old.md"))
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(win, { 3, 0 })
  local ctx = make_ctx(ix, root, "old.md", buf)

  local prompts = {}
  local saw_scratch = false
  local scratch_lines, scratch_modifiable, scratch_buftype

  with_ui_input(function(opts, on_confirm)
    prompts[#prompts + 1] = opts
    if #prompts == 1 then
      on_confirm("new.md")
    else
      local swin, sbuf = find_scratch_win()
      if swin then
        saw_scratch = true
        scratch_buftype = vim.bo[sbuf].buftype
        scratch_modifiable = vim.bo[sbuf].modifiable
        scratch_lines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
      end
      T.eq(vim.fn.getqflist(), {}, "ui must never populate the quickfix list")
      on_confirm("n")
    end
  end, function()
    rename.ui(ctx)
  end)

  T.eq(#prompts, 2)
  T.eq(saw_scratch, true, "expected scratch buffer window during confirm")
  T.eq(scratch_buftype, "nofile")
  T.eq(scratch_modifiable, false)
  T.eq(scratch_lines, {
    "move old.md -> new.md",
    "ref.md:1  old -> new",
    "warning: 2 files skipped during indexing (not updated)",
  })
  T.eq(find_scratch_win(), nil, "scratch window should close after declining")
  assert(prompts[2].prompt:find("y/N", 1, true), "confirm prompt must show y/N")
  assert(prompts[2].prompt:find("cannot be undone with u", 1, true), "confirm prompt must warn about undo")
  assert(prompts[2].prompt:find("2 files skipped", 1, true), "confirm prompt must show skipped count")

  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil)
  T.eq(read_file(root .. "/ref.md"), "See [[old]].\n")
  T.eq(vim.api.nvim_buf_get_name(buf), root .. "/old.md")
  T.eq(vim.fn.getqflist(), {})

  -- Cancelling (nil) at either prompt also changes nothing.
  local cancel_calls = 0
  with_ui_input(function(_, on_confirm)
    cancel_calls = cancel_calls + 1
    on_confirm(nil)
  end, function()
    rename.ui(ctx)
  end)
  T.eq(cancel_calls, 1)
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil)

  local esc_confirm_calls = 0
  with_ui_input(function(_, on_confirm)
    esc_confirm_calls = esc_confirm_calls + 1
    on_confirm(esc_confirm_calls == 1 and "new.md" or nil)
  end, function()
    rename.ui(ctx)
  end)
  T.eq(esc_confirm_calls, 2)
  T.eq(find_scratch_win(), nil)
  assert(vim.uv.fs_lstat(root .. "/old.md") ~= nil)
  T.eq(vim.uv.fs_lstat(root .. "/new.md"), nil)

  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("ui names unsaved notes instead of asking to confirm", function()
  local ix, root = build_ix({ ["old.md"] = "Body text.\n", ["ref.md"] = "See [[old]].\n" }, "obsidian")
  local ref = vim.fn.bufadd(root .. "/ref.md")
  vim.fn.bufload(ref)
  vim.api.nvim_buf_set_lines(ref, -1, -1, false, { "unsaved" })
  local buf = vim.fn.bufadd(root .. "/old.md")
  vim.fn.bufload(buf)

  local prompts = 0
  with_ui_input(function(_, on_confirm)
    prompts = prompts + 1
    on_confirm("new.md")
  end, function(notices)
    rename.ui({ ix = ix, rel = "old.md", buf = buf })
    T.eq(prompts, 1)
    T.eq(notices[#notices].msg, "notes: save these notes first: ref.md")
  end)
  assert(vim.uv.fs_lstat(root .. "/old.md"), "the note was moved")
  vim.api.nvim_buf_delete(ref, { force = true })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("ui targets link under cursor, heading line, and current note", function()
  local files = {
    ["main.md"] = table.concat({
      "## Intro",
      "See [[other|Alias]] here.",
      "Plain text.",
      "",
    }, "\n"),
    ["other.md"] = "# Other\n",
    ["ref.md"] = "[[main#Intro]]\n",
  }
  local ix, root = build_ix(files, "obsidian")
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/main.md"))
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local ctx = make_ctx(ix, root, "main.md", buf)

  -- Cursor on link -> renames that note.
  vim.api.nvim_win_set_cursor(win, { 2, 7 })
  local link_prompts = {}
  with_ui_input(function(opts, on_confirm)
    link_prompts[#link_prompts + 1] = opts
    on_confirm(#link_prompts == 1 and "renamed" or "y")
  end, function()
    rename.ui(ctx)
  end)
  T.eq(link_prompts[1].default, "other.md")
  T.eq(vim.uv.fs_lstat(root .. "/other.md"), nil)
  assert(vim.uv.fs_lstat(root .. "/renamed.md") ~= nil)
  T.eq(read_file(root .. "/main.md"), "## Intro\nSee [[renamed|Alias]] here.\nPlain text.\n")

  -- Cursor on heading line -> renames heading.
  vim.api.nvim_win_set_cursor(win, { 1, 3 })
  local heading_prompts = {}
  with_ui_input(function(opts, on_confirm)
    heading_prompts[#heading_prompts + 1] = opts
    on_confirm(#heading_prompts == 1 and "Overview" or "y")
  end, function()
    rename.ui(ctx)
  end)
  T.eq(heading_prompts[1].default, "Intro")
  T.eq(read_file(root .. "/main.md"), "## Overview\nSee [[renamed|Alias]] here.\nPlain text.\n")
  T.eq(read_file(root .. "/ref.md"), "[[main#Overview]]\n")

  -- Cursor on plain text -> renames current note.
  vim.api.nvim_win_set_cursor(win, { 3, 2 })
  local note_prompts = {}
  with_ui_input(function(opts, on_confirm)
    note_prompts[#note_prompts + 1] = opts
    on_confirm(#note_prompts == 1 and "moved.md" or "y")
  end, function()
    rename.ui(ctx)
  end)
  T.eq(note_prompts[1].default, "main.md")
  T.eq(vim.uv.fs_lstat(root .. "/main.md"), nil)
  assert(vim.uv.fs_lstat(root .. "/moved.md") ~= nil)
  T.eq(read_file(root .. "/ref.md"), "[[moved#Overview]]\n")
  T.eq(vim.api.nvim_buf_get_name(buf), root .. "/moved.md")

  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("ui prefers link inside heading line and innermost nested markdown link", function()
  local files = {
    ["main.md"] = table.concat({
      "## See [[other]]",
      "[![alt](img.md)](dest.md)",
      "",
    }, "\n"),
    ["other.md"] = "# Other\n",
    ["img.md"] = "# Img\n",
    ["dest.md"] = "# Dest\n",
  }
  local ix, root = build_ix(files, "obsidian")
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/main.md"))
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local ctx = make_ctx(ix, root, "main.md", buf)

  local function first_default(row1, col0)
    vim.api.nvim_win_set_cursor(win, { row1, col0 })
    local seen
    with_ui_input(function(opts, on_confirm)
      seen = opts.default
      on_confirm(nil)
    end, function()
      rename.ui(ctx)
    end)
    return seen
  end

  T.eq(first_default(1, 9), "other.md")
  T.eq(first_default(1, 3), "See other")
  T.eq(first_default(2, 9), "img.md")
  T.eq(first_default(2, 18), "dest.md")

  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("ui reports singular and zero skipped counts and refuses invalid contexts or broken links", function()
  local files = {
    ["a.md"] = "[[missing]]\nPlain\n",
  }
  local ix, root = build_ix(files, "obsidian")
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/a.md"))
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local ctx = make_ctx(ix, root, "a.md", buf)

  -- Invalid context / non-ready index.
  local calls = 0
  with_ui_input(function()
    calls = calls + 1
  end, function(notices)
    rename.ui(nil)
    ix.ready = false
    rename.ui(ctx)
    ix.ready = true
    assert(#notices >= 2)
  end)
  T.eq(calls, 0)

  -- Broken link under cursor does not fall through to renaming current note.
  vim.api.nvim_win_set_cursor(win, { 1, 3 })
  with_ui_input(function()
    calls = calls + 1
  end, function(notices)
    rename.ui(ctx)
    assert(#notices >= 1)
  end)
  T.eq(calls, 0)

  -- Zero and singular skipped counts.
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
  for _, case in ipairs({ { 0, "0 files skipped" }, { 1, "1 file skipped" } }) do
    ix.skipped = case[1]
    local confirm_prompt
    with_ui_input(function(opts, on_confirm)
      if not confirm_prompt and opts.prompt:find("Apply rename", 1, true) then
        confirm_prompt = opts.prompt
        on_confirm("n")
      else
        on_confirm("b.md")
      end
    end, function()
      rename.ui(ctx)
    end)
    assert(confirm_prompt and confirm_prompt:find(case[2], 1, true),
      "expected '" .. case[2] .. "' in: " .. tostring(confirm_prompt))
  end

  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local function build(files, flavor)
  local root = T.vault(files)
  local ix = index.new(root, flavor or "obsidian")
  for rel, content in pairs(files) do
    ix:set(rel, text.lines(content))
  end
  ix.ready = true
  return ix, root
end

local function slurp(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

-- A refused plan is an acceptable answer wherever the rename cannot be done safely.
local function rename_note(ix, from, to)
  local plan = rename.plan(ix, { kind = "note", from = from, to = to })
  if not plan then
    return nil
  end
  return rename.apply(ix, plan)
end

local function resolved_links(ix, rel)
  local out = {}
  for i, span in ipairs(ix.docs[rel].links) do
    local hit = resolve.link(ix, rel, span)
    out[i] = hit and hit.rel or "(unresolved)"
  end
  return out
end

-- An open, never saved buffer at the destination must not strand the source buffer: its next :w would recreate the old note.
T.test("rename onto the name of an open unwritten buffer leaves no buffer on the old path", function()
  local ix, root = build({ ["a.md"] = "# A\n" })
  local source = vim.fn.bufadd(root .. "/a.md")
  vim.fn.bufload(source)
  local ghost = vim.fn.bufadd(root .. "/b.md")
  vim.fn.bufload(ghost)

  local result = rename_note(ix, "a.md", "b.md")
  local moved = slurp(root .. "/a.md") == nil
  local name = vim.api.nvim_buf_is_valid(source) and vim.api.nvim_buf_get_name(source) or ""
  for _, buf in ipairs({ source, ghost }) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
  assert(not (moved and name == root .. "/a.md"),
    "file moved but its buffer still points at a.md: " .. vim.inspect(result and result.failed))
end)

-- The file changed on disk after indexing; the old link position is now code and must not be rewritten.
T.test("rename with a stale index does not rewrite a fenced code block", function()
  local ix, root = build({ ["a.md"] = "# A\n", ["doc.md"] = "intro\n[[a]]\n" })
  local changed = "```\n[[a]]\n```\n"
  local fd = assert(io.open(root .. "/doc.md", "wb"))
  fd:write(changed)
  fd:close()
  rename_note(ix, "a.md", "b.md")
  T.eq(slurp(root .. "/doc.md"), changed)
end)

-- `#` starts an anchor inside [[...]], so the rewritten link must still name the renamed note or the rename be refused.
T.test("rename to a name containing # does not break wikilinks", function()
  local ix = build({ ["a.md"] = "# A\n", ["doc.md"] = "[[a]]\n" })
  local result = rename_note(ix, "a.md", "C# tips.md")
  if result then
    T.eq(resolved_links(ix, "doc.md"), { "C# tips.md" })
  end
end)

-- A link written as an alias still resolves after the rename, and its visible words are the user's prose.
T.test("rename keeps the visible text of a link written as an alias", function()
  local ix, root = build({
    ["a.md"] = "---\naliases: [Nickname]\n---\n",
    ["doc.md"] = "Ask [[Nickname]] today.\n",
  })
  rename_note(ix, "a.md", "b.md")
  local after = slurp(root .. "/doc.md")
  assert(after == "Ask [[Nickname]] today.\n" or after == "Ask [[b|Nickname]] today.\n",
    "visible text changed: " .. vim.inspect(after))
end)

-- Obsidian keeps every link on the same file: moving a note must not make its own [[b]] mean another b.
T.test("moving a note keeps its bare wikilinks on the same target", function()
  local ix = build({
    ["x/a.md"] = "[[b]]\n",
    ["x/b.md"] = "# X\n",
    ["y/b.md"] = "# Y\n",
  })
  local result = rename_note(ix, "x/a.md", "y/a.md")
  assert(result, "plan refused")
  T.eq(resolved_links(ix, "y/a.md"), { "x/b.md" })
end)

-- A first path segment with a colon reads as a URL scheme, so the new destination needs `./` or encoding.
T.test("rename to a name containing a colon keeps Markdown links local", function()
  local ix = build({ ["a.md"] = "# A\n", ["doc.md"] = "[x](a.md)\n" }, "gfm")
  local result = rename_note(ix, "a.md", "re:plan.md")
  if result then
    T.eq(resolved_links(ix, "doc.md"), { "re:plan.md" })
  end
end)

-- Listing skips `target/`, so moving a note there drops it from the index and breaks every link to it.
T.test("rename into a folder that is never indexed is refused", function()
  local ix = build({ ["a.md"] = "# A\n", ["doc.md"] = "[[a]]\n" })
  local plan = rename.plan(ix, { kind = "note", from = "a.md", to = "target/a.md" })
  T.eq(plan, nil)
end)

local function write_file(path, content, flags)
  local fd = assert(io.open(path, flags or "wb"))
  fd:write(content)
  fd:close()
end

T.test("a new name already in use does not capture existing links", function()
  local ix = build({ ["sub/y.md"] = "old y\n", ["sub/a.md"] = "[[y]]\n", ["x.md"] = "x\n" })
  local result = assert(rename_note(ix, "x.md", "y.md"), "plan refused")
  T.eq(result.failed, {})
  T.eq(resolved_links(ix, "sub/a.md"), { "sub/y.md" })
end)

T.test("a link resolved through an alias keeps its meaning and its visible text", function()
  local ix, root = build({
    ["people/bob.md"] = "---\naliases: [Robert]\n---\n",
    ["doc.md"] = "Ask [[Robert]].\n\n| [[Robert]] |\n| --- |\n",
    ["x.md"] = "x\n",
  })
  local result = assert(rename_note(ix, "x.md", "Robert.md"), "plan refused")
  T.eq(result.failed, {})
  T.eq(slurp(root .. "/doc.md"), "Ask [[bob|Robert]].\n\n| [[bob\\|Robert]] |\n| --- |\n")
  T.eq(resolved_links(ix, "doc.md"), { "people/bob.md", "people/bob.md" })
end)

T.test("refuses a rename that would capture a link in a note it cannot write", function()
  local ix = build({ ["sub/y.md"] = "old\n", ["sub/.private.md"] = "[[y]]\n", ["x.md"] = "x\n" })
  local plan, err = rename.plan(ix, note_req("x.md", "y.md"))
  T.eq(plan, nil)
  assert(err:find("sub/.private.md", 1, true), err)
end)

T.test("linking notes that cannot be written are listed and left alone", function()
  local ix, root = build({
    ["a.md"] = "# A\n",
    [".private/n.md"] = "[[a]]\n",
    ["doc.md"] = "[[a]]\n",
  })
  local plan = assert(rename.plan(ix, note_req("a.md", "b.md")))
  T.eq(rename.describe(plan), {
    "move a.md -> b.md",
    "doc.md:1  a -> b",
    "not updated: .private/n.md:1  a -> b",
  })
  local res = rename.apply(ix, plan)
  T.eq(res.failed, {})
  T.eq(slurp(root .. "/.private/n.md"), "[[a]]\n")
  T.eq(slurp(root .. "/doc.md"), "[[b]]\n")
end)

T.test("links in .github notes are updated", function()
  local ix, root = build({ [".github/C.md"] = "[g](../guide.md)\n", ["guide.md"] = "# G\n" }, "gfm")
  local result = assert(rename_note(ix, "guide.md", "handbook.md"))
  T.eq(result.failed, {})
  T.eq(slurp(root .. "/.github/C.md"), "[g](../handbook.md)\n")
end)

T.test("apply leaves a file whose content changed around the edit", function()
  local ix, root = build({ ["b.md"] = "b\n", ["a.md"] = "text\n[[b]]\n" })
  local plan = assert(rename.plan(ix, note_req("b.md", "c.md")))
  -- The link stays at the same position but is code now.
  write_file(root .. "/a.md", "```\n[[b]]\n```\n")
  local res = rename.apply(ix, plan)
  assert(has_failed_for(res, "a.md"), vim.inspect(res))
  T.eq(slurp(root .. "/a.md"), "```\n[[b]]\n```\n")
end)

T.test("apply re-checks each file just before writing it", function()
  local ix, root = build({ ["b.md"] = "b\n", ["a.md"] = "[[b]]\n" })
  local plan = assert(rename.plan(ix, note_req("b.md", "c.md")))
  local link = vim.uv.fs_link
  vim.uv.fs_link = function(...)
    write_file(root .. "/a.md", "external edit\n", "ab")
    return link(...)
  end
  local ok, res = pcall(rename.apply, ix, plan)
  vim.uv.fs_link = link
  assert(ok, res)
  assert(has_failed_for(res, "a.md"), vim.inspect(res))
  T.eq(slurp(root .. "/a.md"), "[[b]]\nexternal edit\n")
  T.eq(list_tmp_files(root), {})
end)

T.test("a vanished linking file is dropped instead of blocking the plan", function()
  local ix, root = build({ ["b.md"] = "b\n", ["gone.md"] = "[[b]]\n", ["a.md"] = "[[b]]\n" })
  assert(vim.uv.fs_unlink(root .. "/gone.md"))
  local plan = assert(rename.plan(ix, note_req("b.md", "c.md")))
  T.eq(vim.tbl_keys(plan.edits), { "a.md" })
  T.eq(ix.docs["gone.md"], nil)
end)

T.test("heading rename refuses an anchor that another heading has", function()
  local obsidian = build({ ["n.md"] = "## Setup\n\n## Install\n" })
  for _, new in ipairs({ "Setup", "setup" }) do
    local plan, err = rename.plan(obsidian, heading_req("n.md", 2, new))
    T.eq(plan, nil, new)
    assert(err:find("anchor", 1, true), err)
  end
  assert(rename.plan(obsidian, heading_req("n.md", 2, "Set|up")))
  local gfm = build({ ["n.md"] = "## Set up\n\n## Install\n" }, "gfm")
  T.eq(rename.plan(gfm, heading_req("n.md", 2, "Set up!")), nil)
end)

T.test("a partial index says that renaming needs a vault", function()
  local ix = build({ ["a.md"] = "# Old\n" }, "gfm")
  ix.ready, ix.partial = false, true
  local plan, err = rename.plan(ix, note_req("a.md", "b.md"))
  T.eq(plan, nil)
  assert(err:find("vault", 1, true) and err:find(".obsidian", 1, true), err)
  with_ui_input(function()
    error("must not prompt")
  end, function(notices)
    rename.ui({ ix = ix, rel = "a.md", buf = vim.api.nvim_get_current_buf() })
    assert(notices[1].msg:find(".obsidian", 1, true), notices[1].msg)
  end)
end)

local function open_note(root, rel)
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/" .. rel))
  return vim.api.nvim_get_current_buf()
end

T.test("ui sees files written by other programs and reports the change", function()
  local ix, root = build({ ["b.md"] = "b\n" })
  write_file(root .. "/synced.md", "[[b]]\n")
  local buf = open_note(root, "b.md")
  local changed, prompts = 0, 0
  local ctx = make_ctx(ix, root, "b.md", buf)
  ctx.changed = function()
    changed = changed + 1
  end
  with_ui_input(function(_, on_confirm)
    prompts = prompts + 1
    on_confirm(prompts == 1 and "c.md" or "y")
  end, function()
    rename.ui(ctx)
  end)
  T.eq(slurp(root .. "/synced.md"), "[[c]]\n")
  T.eq(changed, 1)
  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("ui lets a long preview be scrolled before it asks", function()
  local ix, root = build({ ["b.md"] = "b\n", ["a.md"] = string.rep("[[b]]\n", 80) })
  local buf = open_note(root, "b.md")
  local origin = vim.api.nvim_get_current_win()
  local ctx = make_ctx(ix, root, "b.md", buf)

  local function run(key)
    local prompts = 0
    with_ui_input(function(_, on_confirm)
      prompts = prompts + 1
      on_confirm(prompts == 1 and "c.md" or "y")
    end, function()
      rename.ui(ctx)
      T.eq(prompts, 1, "must not ask before the preview was read")
      local win = vim.api.nvim_get_current_win()
      assert(win ~= origin and vim.bo.buftype == "nofile", "preview must have the focus")
      T.eq(vim.api.nvim_buf_line_count(0), 81)
      vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
    end)
    T.eq(find_scratch_win(), nil)
    T.eq(vim.api.nvim_get_current_win(), origin)
    return prompts
  end

  T.eq(run("q"), 1)
  assert(slurp(root .. "/b.md"), "cancelling must not rename")
  T.eq(run("<CR>"), 2)
  assert(slurp(root .. "/c.md"), "confirmed rename missing")
  vim.cmd("enew!")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("heading rename handles escaped hash in markdown link destination", function()
  local ix, root = build({ ["a.md"] = "# Old\n", ["b.md"] = "[x](a.md\\#old)\n" }, "gfm")
  local plan, err = rename.plan(ix, { kind = "heading", rel = "a.md", line = 0, new = "New" })
  assert(plan, tostring(err))
  local res = rename.apply(ix, plan)
  T.eq(#res.failed, 0)
  assert(slurp(root .. "/b.md"):find("#new", 1, true), slurp(root .. "/b.md"))
end)

T.test("describe warns on partial listing and unindexed entries", function()
  local plan = { move = { from = "a.md", to = "b.md" }, edits = {}, skipped = 0, partial_listing = true, unindexed = 2 }
  local text_out = table.concat(rename.describe(plan), "\n")
  assert(text_out:find("incomplete", 1, true), text_out)
  assert(text_out:find("2 files or folders", 1, true), text_out)
end)

T.test("case-only rename works on case-insensitive filesystems", function()
  local ix, root = build({ ["note.md"] = "hello\n" })
  local uv = vim.uv
  if not uv.fs_lstat(root .. "/NOTE.md") then
    return
  end
  local plan, err = rename.plan(ix, { kind = "note", from = "note.md", to = "Note.md" })
  assert(plan, tostring(err))
  local res = rename.apply(ix, plan)
  T.eq(#res.failed, 0)
  local entries = vim.fn.readdir(root)
  assert(vim.tbl_contains(entries, "Note.md"), vim.inspect(entries))
end)
