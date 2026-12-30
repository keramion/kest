local T = require("helpers")

local function with_ui_stubs(answer, fn)
  local orig_input, orig_open = vim.ui.input, vim.ui.open
  local state = { prompts = {}, opened = {} }
  vim.ui.input = function(opts, on_confirm)
    state.prompts[#state.prompts + 1] = opts and opts.prompt or ""
    if on_confirm then
      on_confirm(answer)
    end
  end
  vim.ui.open = function(target)
    state.opened[#state.opened + 1] = target
  end
  local ok, err = pcall(fn, state)
  vim.ui.input, vim.ui.open = orig_input, orig_open
  if not ok then
    error(err, 0)
  end
end

local function make_buf(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local function get_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

T.test("open_url allows http, https, and uppercase schemes after confirmation", function()
  local actions = require("rustim.notes.actions")
  for _, url in ipairs({
    "http://example.com",
    "https://example.com/a?b=1#top",
    "HTTP://EXAMPLE.COM/Path",
    "HTTPS://example.com",
  }) do
    with_ui_stubs("y", function(state)
      local ok, err = actions.open_url(url)
      T.eq(ok, true, url)
      T.eq(err, nil, url)
      T.eq(#state.prompts, 1, url)
      T.eq(state.prompts[1]:find(url, 1, true) ~= nil, true, "prompt shows full URL: " .. url)
      T.eq(state.opened, { url }, url)
    end)
  end
end)

T.test("open_url handles mailto and drops query string from ?", function()
  local actions = require("rustim.notes.actions")
  with_ui_stubs("yes", function(state)
    local ok, err = actions.open_url("mailto:user@example.com")
    T.eq(ok, true)
    T.eq(err, nil)
    T.eq(state.prompts[1]:find("mailto:user@example.com", 1, true) ~= nil, true)
    T.eq(state.opened, { "mailto:user@example.com" })
  end)

  with_ui_stubs("y", function(state)
    local ok, err = actions.open_url("mailto:user@example.com?subject=hi&body=injected")
    T.eq(ok, true)
    T.eq(err, nil)
    T.eq(state.prompts[1]:find("mailto:user@example.com", 1, true) ~= nil, true)
    T.eq(state.prompts[1]:find("?", 1, true), nil)
    T.eq(state.opened, { "mailto:user@example.com" })
  end)

  with_ui_stubs("y", function(state)
    local ok, err = actions.open_url("MAILTO:User@Example.com?cc=other@example.com")
    T.eq(ok, true)
    T.eq(err, nil)
    T.eq(state.opened, { "MAILTO:User@Example.com" })
  end)

  with_ui_stubs("y", function(state)
    local ok, err = actions.open_url("mailto:user@example.com?")
    T.eq(ok, true)
    T.eq(err, nil)
    T.eq(state.opened, { "mailto:user@example.com" })
  end)
end)

T.test("open_url refuses disallowed schemes, empty bodies, and non-strings", function()
  local actions = require("rustim.notes.actions")
  for _, bad in ipairs({
    "file:///etc/passwd",
    "javascript:alert(1)",
    "data:text/html,<script>alert(1)</script>",
    "ftp://example.com",
    "example.com",
    "http://",
    "http:example.com",
    "mailto:",
    "mailto:?subject=hi",
    "",
  }) do
    with_ui_stubs("y", function(state)
      local ok, err = actions.open_url(bad)
      T.eq(ok, false, bad)
      T.eq(type(err), "string", bad)
      T.eq(#state.prompts, 0, "must not prompt for " .. bad)
      T.eq(#state.opened, 0, "must not open " .. bad)
    end)
  end

  with_ui_stubs("y", function(state)
    local ok, err = actions.open_url(nil)
    T.eq(ok, false)
    T.eq(type(err), "string")
    T.eq(#state.prompts, 0)
    T.eq(#state.opened, 0)
  end)
end)

T.test("open_url refuses control characters and spaces", function()
  local actions = require("rustim.notes.actions")
  for _, bad in ipairs({
    "http://example.com\nfoo",
    "http://example.com\rfoo",
    "http://example.com\tfoo",
    "http://example.com\0foo",
    "http://example.com\27foo",
    "http://example.com\127foo",
    "http://example.com/has space",
    " https://example.com",
    "https://example.com ",
    "mailto:user@example.com?subject=a\nb",
    "mailto:user@example.com?subject=a b",
  }) do
    with_ui_stubs("y", function(state)
      local ok, err = actions.open_url(bad)
      T.eq(ok, false, vim.inspect(bad))
      T.eq(type(err), "string", vim.inspect(bad))
      T.eq(#state.prompts, 0, "must not prompt for " .. vim.inspect(bad))
      T.eq(#state.opened, 0, "must not open " .. vim.inspect(bad))
    end)
  end
end)

T.test("open_url opens only when fsops.is_yes accepts the answer", function()
  local actions = require("rustim.notes.actions")
  for _, no in ipairs({ "n", "no", "", "maybe", nil }) do
    with_ui_stubs(no, function(state)
      local ok, err = actions.open_url("https://example.com")
      T.eq(ok, false, vim.inspect(no))
      T.eq(type(err), "string", vim.inspect(no))
      T.eq(#state.prompts, 1, vim.inspect(no))
      T.eq(#state.opened, 0, vim.inspect(no))
    end)
  end

  with_ui_stubs(" Y ", function(state)
    local ok, err = actions.open_url("https://example.com")
    T.eq(ok, true)
    T.eq(err, nil)
    T.eq(#state.prompts, 1)
    T.eq(state.opened, { "https://example.com" })
  end)
end)

T.test("toggle_task flips [ ] and [x] across list markers and keeps quote prefixes", function()
  local actions = require("rustim.notes.actions")
  local buf = make_buf({
    "- [ ] unchecked",
    "- [x] checked",
    "- [X] upper",
    "* [ ] star",
    "+ [x] plus",
    "1. [ ] ordered",
    "2) [x] paren",
    "  - [ ] indented",
    "> - [ ] quoted",
    "> > * [x] nested quote",
    "- [ ]",
    "- [x]",
  })

  for row = 0, 11 do
    actions.toggle_task(buf, row)
  end

  T.eq(get_lines(buf), {
    "- [x] unchecked",
    "- [ ] checked",
    "- [ ] upper",
    "* [x] star",
    "+ [ ] plus",
    "1. [x] ordered",
    "2) [ ] paren",
    "  - [x] indented",
    "> - [x] quoted",
    "> > * [ ] nested quote",
    "- [x]",
    "- [ ]",
  })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("toggle_task adds [ ] to list items without a box", function()
  local actions = require("rustim.notes.actions")
  local buf = make_buf({
    "- item",
    "  * nested",
    "1. ordered",
    "> - quoted item",
    "> > + deep quote",
    "-",
    "- ",
  })

  for row = 0, 6 do
    actions.toggle_task(buf, row)
  end

  T.eq(get_lines(buf), {
    "- [ ] item",
    "  * [ ] nested",
    "1. [ ] ordered",
    "> - [ ] quoted item",
    "> > + [ ] deep quote",
    "- [ ]",
    "- [ ]",
  })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("toggle_task leaves non-list lines, non-text blocks, and custom task states unchanged", function()
  local actions = require("rustim.notes.actions")
  local original = {
    "---",
    "- [ ] frontmatter",
    "---",
    "plain text",
    "# heading",
    "",
    "> quoted text",
    "- - -",
    "- [-] cancelled",
    "```md",
    "- [ ] in fence",
    "```",
  }
  local buf = make_buf(original)

  for row = 0, #original - 1 do
    actions.toggle_task(buf, row)
  end

  T.eq(get_lines(buf), original)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("toggle_task respects obsidian comment blocks", function()
  local actions = require("rustim.notes.actions")
  local root = T.vault({
    [".obsidian/daily-notes.json"] = "{}",
    ["note.md"] = "%%\n- [ ] hidden\n%%\n- [ ] visible\n",
  })
  local path = root .. "/note.md"
  local buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "%%", "- [ ] hidden", "%%", "- [ ] visible" })

  actions.toggle_task(buf, 1)
  actions.toggle_task(buf, 3)

  T.eq(get_lines(buf), { "%%", "- [ ] hidden", "%%", "- [x] visible" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("toggle_task ignores invalid buffers and out-of-range rows", function()
  local actions = require("rustim.notes.actions")
  local buf = make_buf({ "- [ ] one" })
  actions.toggle_task(buf, -1)
  actions.toggle_task(buf, 1)
  actions.toggle_task(999999, 0)
  T.eq(get_lines(buf), { "- [ ] one" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

-- C1 controls can rewrite the terminal line that asks for confirmation.
T.test("open_url refuses C1 control characters", function()
  local actions = require("rustim.notes.actions")
  local input, open = vim.ui.input, vim.ui.open
  vim.ui.input = function(_, cb) cb("n") end
  vim.ui.open = function() end
  local ok, _, err = pcall(actions.open_url, "https://example.com/\194\155" .. "2K")
  vim.ui.input, vim.ui.open = input, open
  assert(ok)
  assert(err and err:find("control"), "not refused as a control character: " .. tostring(err))
end)

-- A buffer with mixed line endings keeps "\r"; toggling must not add a second box.
T.test("toggle_task checks an empty task on a CRLF line", function()
  local actions = require("rustim.notes.actions")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "- [ ]\r" })
  actions.toggle_task(buf, 0)
  local line = vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]
  vim.api.nvim_buf_delete(buf, { force = true })
  T.eq(line, "- [x]\r")
end)

-- Bidirectional controls reorder what the prompt shows, disguising the address.
T.test("open_url refuses Unicode bidirectional controls", function()
  local actions = require("rustim.notes.actions")
  local codes = { 0x200E, 0x200F, 0x2066, 0x2067, 0x2068, 0x2069 }
  for code = 0x202A, 0x202E do
    codes[#codes + 1] = code
  end
  for _, code in ipairs(codes) do
    local mark = vim.fn.nr2char(code, true)
    for _, url in ipairs({
      "https://example.invalid/" .. mark .. "moc.efas",
      "mailto:user@example.com?subject=" .. mark,
    }) do
      with_ui_stubs("y", function(state)
        local ok, err = actions.open_url(url)
        T.eq(ok, false, ("U+%04X"):format(code))
        T.eq(type(err), "string")
        T.eq(#state.prompts, 0)
        T.eq(#state.opened, 0)
      end)
    end
  end
  -- A dash shares the lead bytes and stays allowed.
  with_ui_stubs("y", function()
    T.eq(actions.open_url("https://example.com/a\226\128\147b"), true)
  end)
end)

T.test("open_url refuses U+061C, U+2028, U+2029, and U+FEFF", function()
  local actions = require("rustim.notes.actions")
  for _, item in ipairs({
    { "U+061C", "\216\156" },
    { "U+2028", "\226\128\168" },
    { "U+2029", "\226\128\169" },
    { "U+FEFF", "\239\187\191" },
  }) do
    with_ui_stubs("y", function(state)
      local ok = actions.open_url("https://example.com/" .. item[2] .. "evil")
      T.eq(ok, false, item[1])
      T.eq(#state.opened, 0, item[1])
    end)
  end
end)

T.test("open_url rejects percent-encoded control bytes and spaces in mailto addresses", function()
  local actions = require("rustim.notes.actions")
  for _, url in ipairs({
    "mailto:a@b.com%0Abcc:c@d.com",
    "mailto:a@b.com%0D%0ASubject:x",
    "mailto:a@b.com%00x",
    "mailto:a@b.com%7fx",
    "mailto:a@b.com%c2%9bx",
    "mailto:a@b.com%20x",
  }) do
    with_ui_stubs("y", function(state)
      local ok, err = actions.open_url(url)
      T.eq(ok, false, url)
      T.eq(type(err), "string", url)
      T.eq(#state.prompts, 0, url)
      T.eq(#state.opened, 0, url)
    end)
  end
  for _, item in ipairs({
    { "mailto:u%2Btag@e.com", "mailto:u%2Btag@e.com" },
    { "mailto:j%C3%BCrgen@e.com", "mailto:j%C3%BCrgen@e.com" },
    { "https://e.com/?t=a%0Ab", "https://e.com/?t=a%0Ab" },
    { "mailto:a@b.com?subject=a%0Ab", "mailto:a@b.com" },
  }) do
    with_ui_stubs("y", function(state)
      local ok = actions.open_url(item[1])
      T.eq(ok, true, item[1])
      T.eq(#state.prompts, 1, item[1])
      T.eq(state.opened, { item[2] }, item[1])
    end)
  end
end)

-- The flavor chosen for a buffer can differ from the one its folder implies.
T.test("toggle_task uses the given profile", function()
  local actions = require("rustim.notes.actions")
  local flavor = require("rustim.notes.flavor")
  local buf = make_buf({ "%%", "- [ ] task" })
  actions.toggle_task(buf, 1, flavor.profiles.obsidian)
  T.eq(get_lines(buf), { "%%", "- [ ] task" })
  actions.toggle_task(buf, 1, flavor.profiles.gfm)
  T.eq(get_lines(buf), { "%%", "- [x] task" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)
