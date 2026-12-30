-- Speed budgets of the notes plugin, on a generated vault:
--   nvim --headless --clean -u NONE -i NONE -l tests/notes/bench.lua
-- Exits non-zero when a budget is missed. It is not part of run.sh, because the
-- times depend on the machine.
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
vim.opt.rtp:prepend(vim.fn.fnamemodify(here, ":h:h"))
vim.cmd("filetype plugin indent off")

local complete = require("rustim.notes.complete")
local index = require("rustim.notes.index")
local render = require("rustim.notes.render")
local resolve = require("rustim.notes.resolve")
local flavor = require("rustim.notes.flavor")

local uv, api = vim.uv, vim.api
local NOTES, FOLDERS, LONG = 5000, 50, 5000

local missed = 0
local function report(name, ms, budget)
  local ok = not budget or ms < budget
  missed = missed + (ok and 0 or 1)
  io.write(("%-52s %9.2f ms  %s\n"):format(name, ms, budget and ("budget %g  %s"):format(budget, ok and "ok" or "MISS") or ""))
end

local function timed(fn, rounds)
  local worst = 0
  for i = 1, rounds or 1 do
    local start = uv.hrtime()
    fn(i)
    worst = math.max(worst, (uv.hrtime() - start) / 1e6)
  end
  return worst
end

local function note(i)
  local function link(k)
    return ("[[n%d]]"):format((i * k) % NOTES)
  end
  local lines = { "---", "tags: [bench, t" .. i % 20 .. "]", "aliases: [Note " .. i .. "]", "---", "# Note " .. i, "" }
  for section = 1, 4 do
    vim.list_extend(lines, {
      "## Section " .. section,
      "Text with **bold**, `code`, #topic/" .. i % 7 .. " and " .. link(section) .. " or " .. link(section + 11) .. ".",
      "- [ ] a task with [a link](https://example.com) ^block" .. section,
      "> [!note] Callout",
      "> quoted",
      "",
    })
  end
  return lines
end

local root = assert(uv.fs_mkdtemp((uv.os_getenv("TMPDIR") or "/tmp") .. "/notes-bench-XXXXXX"))
root = assert(uv.fs_realpath(root))
assert(uv.fs_mkdir(root .. "/.obsidian", 448))
for folder = 0, FOLDERS - 1 do
  assert(uv.fs_mkdir(("%s/d%d"):format(root, folder), 448))
end
for i = 0, NOTES - 1 do
  local f = assert(io.open(("%s/d%d/n%d.md"):format(root, i % FOLDERS, i), "w"))
  f:write(table.concat(note(i), "\n"), "\n")
  f:close()
end

-- The gap between two ticks of a 1 ms timer is how long the editor did not answer.
local ix = index.new(root, "obsidian")
local longest, last, done = 0, nil, false
local timer = assert(uv.new_timer())
timer:start(0, 1, function()
  local now = uv.hrtime()
  if last and not done then
    longest = math.max(longest, (now - last) / 1e6)
  end
  last = now
end)
local cold = timed(function()
  ix:build(function()
    done = true
  end)
  assert(vim.wait(60000, function()
    return done
  end, 5), "index was not built")
end)
timer:stop()
timer:close()
assert(vim.tbl_count(ix.docs) == NOTES, "not every note was indexed")
report(("cold index of %d notes"):format(NOTES), cold, 1500)
report("longest block while indexing", longest, 8)

report("update after saving one note", timed(function(i)
  ix:reload(("d%d/n%d.md"):format(i % FOLDERS, i))
end, 20), 5)

report("refresh with nothing changed (runs on focus)", timed(function()
  local finished = false
  ix:refresh(function()
    finished = true
  end)
  assert(vim.wait(60000, function()
    return finished
  end, 1))
end))

report("backlinks of one note", timed(function()
  resolve.backlinks(ix, "d1/n1.md")
end, 3))

local long = {}
for i = 1, math.floor(LONG / 30) + 1 do
  vim.list_extend(long, note(i), 5)
end
local buf = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_slice(long, 1, LONG))
api.nvim_set_current_buf(buf)
render.attach(buf, flavor.get("obsidian"))
render.window_marks(0, 0, 40)

report(("marks for a screen, %d lines, after a cursor move"):format(LONG), timed(function(i)
  render.window_marks(0, i * 40, i * 40 + 40)
end, 20), 2)

report(("marks for a screen, %d lines, after an edit"):format(LONG), timed(function(i)
  api.nvim_buf_set_lines(buf, i, i + 1, false, { "edited " .. i })
  render.window_marks(0, 0, 40)
end, 10), 2)

local comp_ix = index.new(root, "obsidian")
for i = 1, NOTES do
  comp_ix:set(("d%d/Note %d.md"):format(i % FOLDERS, (i * 7919) % NOTES), {})
end
report(("complete [[ with %d notes"):format(NOTES), timed(function()
  local items = complete.items(comp_ix, "a.md", "[[", 0, 2)
  assert(#items == NOTES, "unexpected item count " .. #items)
end, 1), 8)

local tbl_lines = { "| a | b |", "|---|---|" }
for i = 3, LONG do
  tbl_lines[i] = "| **x" .. i .. "** | [[n]] |"
end
local tbuf = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(tbuf, 0, -1, false, tbl_lines)
api.nvim_set_current_buf(tbuf)
render.attach(tbuf, flavor.get("obsidian"))
render.window_marks(0, 0, 40)
report(("redraw inside a %d-row table"):format(LONG), timed(function(i)
  api.nvim_win_set_cursor(0, { 10 + i, 0 })
  render.window_marks(0, 0, 40)
end, 10), 2)

local para_chunk = "word **bold** `code` [[note]] #tag [link](https://example.com) "
for _, kb in ipairs({ 16, 64 }) do
  local para = para_chunk:rep(math.floor((kb * 1024) / #para_chunk))
  local pbuf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(pbuf, 0, -1, false, { para, "second line", "third line" })
  api.nvim_set_current_buf(pbuf)
  render.attach(pbuf, flavor.get("obsidian"))
  -- Move off the paragraph so the first draw scans and caches it.
  api.nvim_win_set_cursor(0, { 2, 0 })
  render.window_marks(0, 0, 3)
  report(("redraw with one %d KiB paragraph"):format(kb), timed(function(i)
    api.nvim_win_set_cursor(0, { (i % 2) + 2, 0 })
    render.window_marks(0, 0, 3)
  end, 10), 2)
end

vim.fn.delete(root, "rf")
io.write(missed == 0 and "all budgets met\n" or (missed .. " budget(s) missed\n"))
os.exit(missed == 0 and 0 or 1)
