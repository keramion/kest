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

  local dup_files = {
    ["a.md"] = "# Intro\n# Details\n[d](#details)",
  }
  local ix_dup = build_ix(dup_files, "gfm")
  local p_dup, e_dup = rename.plan(ix_dup, heading_req("a.md", 1, "Intro"))
  assert(p_dup, e_dup)
  local u_dup = check_plan_edits(dup_files, p_dup)
  T.eq(u_dup["a.md"], "# Intro\n# Intro\n[d](#intro-1)")
  ix_dup:set("a.md", text.lines(u_dup["a.md"]))
  T.eq(resolve.link(ix_dup, "a.md", ix_dup.docs["a.md"].links[1]).line, 1)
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
