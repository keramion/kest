local T = require("helpers")
local flavor = require("rustim.notes.flavor")
local render = require("rustim.notes.render")

local api = vim.api
local obsidian = flavor.get("obsidian")

local function options()
  local win = api.nvim_get_current_win()
  return { vim.wo[win][0].conceallevel, vim.wo[win][0].concealcursor }
end

local ORIGINAL = { vim.go.conceallevel, vim.go.concealcursor }
local ON = { 2, "" }

local function buffer(lines)
  local buf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_current_buf(buf)
  return buf
end

local function wipe(...)
  for _, buf in ipairs({ ... }) do
    render.detach(buf)
    api.nvim_buf_delete(buf, { force = true })
  end
end

local function unique_rows(list, row_of)
  local seen, out = {}, {}
  for _, mark in ipairs(list) do
    local row = mark[row_of]
    if not seen[row] then
      seen[row] = true
      out[#out + 1] = row
    end
  end
  table.sort(out)
  return out
end

local function rows(first, last)
  return unique_rows(render.window_marks(0, first or 0, last or api.nvim_buf_line_count(0)), 1)
end

local function extmarks(buf)
  local ns = api.nvim_get_namespaces()["rustim.notes.render"]
  return api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
end

local BOLD = { "**a**", "**b**", "**c**", "**d**" }

T.test("options restored for a non-note buffer in the same window", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  T.eq(options(), ON)
  local other = buffer({ "plain" })
  T.eq(options(), ORIGINAL)
  api.nvim_set_current_buf(note)
  T.eq(options(), ON)
  wipe(note, other)
end)

T.test("options applied when an attached buffer enters a window", function()
  local note = buffer(BOLD)
  local other = buffer({ "plain" })
  render.attach(note, obsidian)
  T.eq(options(), ORIGINAL)
  vim.cmd("split")
  api.nvim_set_current_buf(note)
  T.eq(options(), ON)
  vim.cmd("close")
  T.eq(options(), ORIGINAL)
  wipe(note, other)
end)

T.test("detach restores the options, also for a later visit", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  local other = buffer({ "plain" })
  render.detach(note)
  api.nvim_set_current_buf(note)
  T.eq(options(), ORIGINAL)
  T.eq({ rows(), extmarks(note) }, { {}, {} })
  wipe(note, other)
end)

T.test("toggle switches marks and options off and on", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  T.eq(unique_rows(extmarks(note), 2), { 1, 2, 3 })
  T.eq(render.toggle(note), false)
  T.eq({ options(), extmarks(note) }, { ORIGINAL, {} })
  render.attach(note, obsidian)
  T.eq(extmarks(note), {}, "attaching again must not undo the toggle")
  T.eq(render.toggle(note), true)
  T.eq({ options(), unique_rows(extmarks(note), 2) }, { ON, { 1, 2, 3 } })
  wipe(note)
end)

T.test("size cap turns rendering off with one notice", function()
  local notify, notices = vim.notify, 0
  vim.notify = function()
    notices = notices + 1
  end
  local ok, err = pcall(function()
    local lines = {}
    for i = 1, 20001 do
      lines[i] = "**a**"
    end
    local note = buffer(lines)
    render.attach(note, obsidian)
    render.attach(note, obsidian)
    T.eq({ options(), rows(0, 10), extmarks(note), notices }, { ORIGINAL, {}, {}, 1 })
    api.nvim_buf_set_lines(note, 0, 1, false, {})
    vim.wait(100)
    T.eq({ options(), rows(0, 3), notices }, { ON, { 1, 2 }, 1 })
    api.nvim_buf_set_lines(note, 0, 0, false, { "x" })
    vim.wait(100)
    T.eq({ options(), rows(0, 3), extmarks(note), notices }, { ORIGINAL, {}, {}, 1 })
    wipe(note)
  end)
  vim.notify = notify
  assert(ok, err)
end)

T.test("window marks skip the cursor line", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  api.nvim_win_set_cursor(0, { 3, 0 })
  T.eq(rows(), { 0, 1, 3 })
  T.eq(rows(1, 3), { 1 })
  wipe(note)
end)

T.test("window marks skip visually selected lines", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  for _, keys in ipairs({ "ggjVj", "ggjjvk", "ggj\22j" }) do
    vim.cmd("normal! " .. keys)
    T.eq(rows(), { 0, 3 }, vim.inspect(keys))
    vim.cmd("normal! \27")
  end
  wipe(note)
end)

T.test("only visible lines get extmarks, and only when something changed", function()
  local lines = {}
  for i = 1, 500 do
    lines[i] = "**a**"
  end
  local note = buffer(lines)
  render.attach(note, obsidian)
  local before = extmarks(note)
  local marked = unique_rows(before, 2)
  assert(#marked > 0 and marked[#marked] <= api.nvim_win_get_height(0), vim.inspect(marked))
  api.nvim_exec_autocmds("WinScrolled", {})
  vim.wait(50)
  T.eq(extmarks(note), before, "an unchanged view must not be drawn again")
  wipe(note)
end)

-- Runs `fn` against a child process with its own screen, so that what is checked
-- is what Neovim really draws.
local function on_screen(lines, fn)
  local argv = { vim.v.progpath, "--embed", "--headless", "--clean", "-u", "NONE", "-i", "NONE" }
  local child = vim.fn.jobstart(argv, { rpc = true })
  local function lua(code, ...)
    return vim.rpcrequest(child, "nvim_exec_lua", code, { ... })
  end
  -- `count` screen rows from `from` on, without trailing blanks.
  local function screen(count, from)
    vim.wait(50)
    return lua(
      [[
        local count, from = ...
        vim.cmd("redraw")
        local out = {}
        for row = from, from + count - 1 do
          local chars = {}
          for col = 1, 30 do
            chars[#chars + 1] = vim.fn.screenstring(row, col)
          end
          out[#out + 1] = (table.concat(chars):gsub(" +$", ""))
        end
        return out
      ]],
      count,
      from or 1
    )
  end
  local function keys(k)
    vim.rpcrequest(child, "nvim_input", k)
    vim.wait(100)
  end
  local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
  local ok, err = pcall(function()
    lua(
      [[
        local root, lines = ...
        vim.opt.rtp:prepend(root)
        vim.g.have_nerd_font = false
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        require("rustim.notes.render").attach(0, require("rustim.notes.flavor").get("obsidian"))
      ]],
      root,
      lines
    )
    fn(screen, keys, lua)
    T.eq(lua([[return vim.v.errmsg]]), "")
  end)
  vim.fn.jobstop(child)
  assert(ok, err)
end

T.test("screen keeps the raw line at the cursor and selection", function()
  local rule = ("-"):rep(30)
  on_screen({ "**a**", "**b**", "**c**", "- - -", "**d**" }, function(screen, keys)
    T.eq(screen(5), { "**a**", "b", "c", rule, "d" })
    keys("j")
    T.eq(screen(5), { "a", "**b**", "c", rule, "d" })
    keys("Vjj")
    T.eq(screen(5), { "a", "**b**", "**c**", "- - -", "d" })
    keys("<Esc>gg")
    T.eq(screen(5), { "**a**", "b", "c", rule, "d" })
  end)
end)

T.test("screen shows callout and embed labels and pads tables", function()
  local lines = { "", "> [!note] Title", "![[N]]", "| a | bb |", "|---|----|", "| ccc | d |" }
  on_screen(lines, function(screen)
    T.eq(screen(5, 2), { "| ! Note Title", "embed: N", "| a   | bb |", "|-----|----|", "| ccc | d  |" })
  end)
end)

T.test("screen follows edits and toggle leaves no extmarks", function()
  on_screen({ "", "**b**", "**c**" }, function(screen, _, lua)
    T.eq(screen(2, 2), { "b", "c" })
    lua([[vim.api.nvim_buf_set_lines(0, 1, 2, false, { "```" })]])
    T.eq(screen(2, 2), { "```", "**c**" }, "a new fence must change later rows")
    lua([[vim.api.nvim_buf_set_lines(0, 1, 2, false, { "**b**" })]])
    T.eq(screen(2, 2), { "b", "c" })
    lua([[require("rustim.notes.render").toggle(0)]])
    T.eq(screen(2, 2), { "**b**", "**c**" })
    T.eq(lua([[return #vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {})]]), 0)
  end)
end)

T.test("screen has marks after scrolling", function()
  local lines = {}
  for i = 1, 200 do
    lines[i] = "**" .. i .. "**"
  end
  on_screen(lines, function(screen, keys, lua)
    keys("100Gzt")
    T.eq(screen(3), { "**100**", "101", "102" })
    -- Scrolls the view while the cursor stays on its line.
    keys("10j")
    keys("5<C-e>")
    T.eq(screen(3), { "105", "106", "107" })
    keys("G")
    local top = 200 - lua([[return vim.api.nvim_win_get_height(0)]]) + 1
    T.eq(screen(1), { tostring(top) })
  end)
end)

T.test("two windows share marks and keep only the current cursor line raw", function()
  on_screen({ "**a**", "**b**", "**c**" }, function(screen, keys, lua)
    lua([[vim.cmd("split")]])
    local lower = lua([[return vim.fn.win_screenpos(vim.fn.winnr("j"))[1] ]])
    keys("j")
    T.eq(screen(3), { "a", "**b**", "c" })
    T.eq(screen(3, lower), { "a", "**b**", "c" })
    keys("<C-w>j")
    keys("G")
    T.eq(screen(3), { "a", "b", "**c**" })
    T.eq(screen(3, lower), { "a", "b", "**c**" })
  end)
end)

T.test("highlight groups are defaults and survive a colorscheme change", function()
  local note = buffer(BOLD)
  render.attach(note, obsidian)
  api.nvim_set_hl(0, "RustimNotesTag", { link = "Error" })
  api.nvim_exec_autocmds("ColorScheme", {})
  T.eq(api.nvim_get_hl(0, { name = "RustimNotesTag" }).link, "Error")
  vim.cmd("highlight clear")
  api.nvim_exec_autocmds("ColorScheme", {})
  for _, name in ipairs({ "Link", "Tag", "Mark", "Task", "Rule", "Quote", "H1", "H6", "CalloutNote", "CalloutCaution" }) do
    assert(api.nvim_get_hl(0, { name = "RustimNotes" .. name }).link, name)
  end
  wipe(note)
end)

T.test("crossing the size cap keeps the user's options once rendering is off", function()
  local lines = {}
  for i = 1, 20000 do
    lines[i] = "x"
  end
  for _, off in ipairs({ render.detach, render.toggle }) do
    local note = buffer(lines)
    vim.wo[0][0].conceallevel = 0
    render.attach(note, obsidian)
    off(note)
    vim.wo[0][0].conceallevel = 3
    api.nvim_buf_set_lines(note, 0, 0, false, { "y" })
    vim.wait(100)
    local got = vim.wo[0][0].conceallevel
    wipe(note)
    T.eq(got, 3)
  end
end)

T.test("detach restores each window's own earlier conceallevel", function()
  local go = vim.go.conceallevel
  local note = buffer(BOLD)
  local ok, err = pcall(function()
    vim.go.conceallevel = 0
    local first = api.nvim_get_current_win()
    vim.wo[first][0].conceallevel = 0
    render.attach(note, obsidian)
    vim.go.conceallevel = 3
    vim.cmd("tabnew")
    local second = api.nvim_get_current_win()
    api.nvim_set_current_buf(note)
    render.detach(note)
    T.eq({ vim.wo[first][0].conceallevel, vim.wo[second][0].conceallevel }, { 0, 3 })
  end)
  vim.cmd("tabonly")
  vim.go.conceallevel = go
  api.nvim_buf_delete(note, { force = true })
  assert(ok, err)
end)
