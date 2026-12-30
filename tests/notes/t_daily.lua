local T = require("helpers")
local text = require("rustim.notes.text")

local uv = vim.uv

local function read_raw(path)
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local st = uv.fs_fstat(fd)
  local data = st and st.size > 0 and uv.fs_read(fd, st.size, 0) or ""
  uv.fs_close(fd)
  return data
end

local function list_all(root)
  local out = {}
  for name, typ in vim.fs.dir(root, { depth = math.huge, follow = false }) do
    if typ == "file" then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

local function expected_date(offset)
  local t = os.date("*t")
  t.day = t.day + (offset or 0)
  return os.date("%Y-%m-%d", os.time(t))
end

local function with_clean_env(fn)
  local orig_cfg = vim.g.rustim_notes
  local orig_env = vim.env.RUSTIM_NOTES_VAULT
  local orig_notify = vim.notify
  local orig_select = vim.ui.select
  local orig_input = vim.ui.input
  local notes = {}

  vim.g.rustim_notes = nil
  vim.env.RUSTIM_NOTES_VAULT = nil
  vim.notify = function(msg, level)
    notes[#notes + 1] = { msg = tostring(msg), level = level }
  end

  local ok, err = pcall(fn, notes)
  vim.g.rustim_notes = orig_cfg
  vim.env.RUSTIM_NOTES_VAULT = orig_env
  vim.notify = orig_notify
  vim.ui.select = orig_select
  vim.ui.input = orig_input
  if not ok then
    error(err, 0)
  end
end

local function make_buf(lines, name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if name then
    vim.api.nvim_buf_set_name(buf, name)
  end
  vim.api.nvim_set_current_buf(buf)
  return buf
end

local function symlink(target, link_path)
  local ok, err = uv.fs_symlink(target, link_path)
  assert(ok, "symlink failed: " .. tostring(err))
end

T.test("open creates daily notes with default root and YYYY-MM-DD format", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({})
    local ctx = { root = root }

    for _, offset in ipairs({ 0, -1, 1 }) do
      daily.open(ctx, offset)
      local fname = expected_date(offset) .. ".md"
      local path = root .. "/" .. fname
      local st = uv.fs_stat(path)
      T.eq(st ~= nil and st.type == "file", true, "created " .. fname)
      T.eq(uv.fs_realpath(vim.api.nvim_buf_get_name(0)), path, "opened " .. fname)
    end
    T.eq(#notes, 0, "no warnings on valid open")
  end)
end)

T.test("open prefers configured vault over ctx.root", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function()
    local cfg_root = T.vault({})
    local ctx_root = T.vault({})
    vim.g.rustim_notes = { vault = cfg_root }

    daily.open({ root = ctx_root }, 0)
    local fname = expected_date(0) .. ".md"
    T.eq(uv.fs_stat(cfg_root .. "/" .. fname) ~= nil, true, "created in configured vault")
    T.eq(uv.fs_stat(ctx_root .. "/" .. fname), nil, "not created in ctx.root")
  end)
end)

T.test("open uses obsidian daily-notes folder, format, and template", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({
        folder = "journal",
        format = "YYYY/MM/YYYY-MM-DD",
        template = "templates/daily",
      }),
      ["templates/daily.md"] = "# {{title}}\nDate: {{date}}\nBody\n",
    })

    daily.open({ root = root }, 0)
    local t = os.date("*t")
    local day_str = os.date("%Y-%m-%d", os.time(t))
    local ym = os.date("%Y/%m", os.time(t))
    local rel = "journal/" .. ym .. "/" .. day_str .. ".md"
    local path = root .. "/" .. rel

    T.eq(#notes, 0, "no errors")
    T.eq(uv.fs_realpath(vim.api.nvim_buf_get_name(0)), path)
    T.eq(text.read(path), { "# " .. day_str, "Date: " .. day_str, "Body" })
  end)
end)

T.test("open accepts template with explicit .md suffix", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({
        template = "templates/daily.md",
      }),
      ["templates/daily.md"] = "Title={{title}}\n",
    })

    daily.open({ root = root }, 0)
    local day_str = expected_date(0)
    T.eq(#notes, 0)
    T.eq(text.read(root .. "/" .. day_str .. ".md"), { "Title=" .. day_str })
  end)
end)

T.test("open reopens existing daily note without overwriting", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local day_str = expected_date(0)
    local rel = "daily/" .. day_str .. ".md"
    local root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({
        folder = "daily",
        template = "templates/daily",
      }),
      ["templates/daily.md"] = "NEW TEMPLATE CONTENT\n",
      [rel] = "KEEP MY NOTES\n",
    })

    daily.open({ root = root }, 0)
    local path = root .. "/" .. rel
    T.eq(uv.fs_realpath(vim.api.nvim_buf_get_name(0)), path)
    T.eq(text.read(path), { "KEEP MY NOTES" })
    T.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "KEEP MY NOTES" })
    T.eq(#notes, 0)

    -- Even if the template breaks later, reopening the existing note still works.
    local fd = assert(uv.fs_open(root .. "/templates/daily.md", "w", 420))
    assert(uv.fs_write(fd, "{{date:Do}}", 0))
    assert(uv.fs_close(fd))
    daily.open({ root = root }, 0)
    T.eq(text.read(path), { "KEEP MY NOTES" })
  end)
end)

T.test("open with bad format notifies and creates nothing", function()
  local daily = require("rustim.notes.daily")
  for _, fmt in ipairs({ "Do", "[unclosed", "YYYY-MM-DD Z" }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/daily-notes.json"] = vim.json.encode({ format = fmt }),
      })

      daily.open({ root = root }, 0)
      T.eq(#notes > 0, true, "notified for bad format: " .. fmt)
      T.eq(list_all(root), { ".obsidian/daily-notes.json" }, "no file created for: " .. fmt)
    end)
  end
end)

T.test("open resists hostile folder, format, and template settings", function()
  local daily = require("rustim.notes.daily")

  -- Hostile folders targeting hidden dirs must notify and create nothing.
  for _, folder in ipairs({ ".obsidian", ".hidden", "sub/.secret" }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/daily-notes.json"] = vim.json.encode({ folder = folder }),
      })
      daily.open({ root = root }, 0)
      T.eq(#notes > 0, true, "notified for folder: " .. folder)
      T.eq(list_all(root), { ".obsidian/daily-notes.json" }, "nothing written for: " .. folder)
    end)
  end

  -- Hostile format literals trying path traversal, absolute path, empty name, or hidden target.
  for _, fmt in ipairs({ "[../../escape]", "[/tmp/rustim_daily_abs]", "[.obsidian/pwn]", "[.hidden]", "[]" }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/daily-notes.json"] = vim.json.encode({ format = fmt }),
      })
      daily.open({ root = root }, 0)
      T.eq(#notes > 0, true, "notified for format: " .. fmt)
      T.eq(list_all(root), { ".obsidian/daily-notes.json" }, "nothing written for: " .. fmt)
    end)
  end
  T.eq(uv.fs_stat("/tmp/rustim_daily_abs.md"), nil)

  -- Backticks in format must never be handed to a shell.
  with_clean_env(function()
    local root = T.vault({})
    local marker = root .. "/ran"
    local root2 = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({ format = "[`touch " .. marker .. "`]" }),
    })
    daily.open({ root = root2 }, 0)
    T.eq(uv.fs_stat(marker), nil)
  end)

  -- Template pointing outside vault is ignored by obsidian_settings and never read.
  with_clean_env(function()
    local outside = T.vault({ ["secret.md"] = "TOP SECRET\n" })
    local root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({
        template = "../" .. vim.fs.basename(outside) .. "/secret",
      }),
    })
    daily.open({ root = root }, 0)
    local path = root .. "/" .. expected_date(0) .. ".md"
    local raw = read_raw(path) or ""
    T.eq(raw:find("TOP SECRET", 1, true), nil)
  end)

  -- Template inside .obsidian must never be read.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/secret.md"] = "OBSIDIAN SECRET\n",
      [".obsidian/daily-notes.json"] = vim.json.encode({
        template = ".obsidian/secret.md",
      }),
    })
    daily.open({ root = root }, 0)
    T.eq(#notes > 0, true, "notified for .obsidian template")
    T.eq(list_all(root), { ".obsidian/daily-notes.json", ".obsidian/secret.md" })
  end)

  -- Template symlink pointing into .obsidian must never be read.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/secret.md"] = "OBSIDIAN SECRET\n",
      ["templates/.keep"] = "",
      [".obsidian/daily-notes.json"] = vim.json.encode({
        template = "templates/evil",
      }),
    })
    symlink(root .. "/.obsidian/secret.md", root .. "/templates/evil.md")
    daily.open({ root = root }, 0)
    T.eq(#notes > 0, true, "notified for symlink into .obsidian")
    T.eq(uv.fs_stat(root .. "/" .. expected_date(0) .. ".md"), nil)
  end)

  -- Template with invalid date expression notifies and creates nothing.
  with_clean_env(function(notes)
    local root = T.vault({
      ["templates/bad.md"] = "broken {{date:Do}}\n",
      [".obsidian/daily-notes.json"] = vim.json.encode({
        template = "templates/bad",
      }),
    })
    daily.open({ root = root }, 0)
    T.eq(#notes > 0, true, "notified for invalid template expression")
    T.eq(uv.fs_stat(root .. "/" .. expected_date(0) .. ".md"), nil)
  end)
end)

T.test("insert_template picks a template, expands it, and inserts at cursor", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local outside = T.vault({ ["leak.md"] = "OUTSIDE\n" })
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      [".obsidian/hidden.md"] = "HIDDEN\n",
      ["templates/alpha.md"] = "A\n",
      ["templates/sub/meeting.md"] = "# {{title}}\nOn {{date}}\nEnd",
      ["templates/.dot.md"] = "DOT\n",
      ["templates/.secret/nested.md"] = "SECRET DIR\n",
      ["templates/note.txt"] = "NOT MD\n",
    })
    symlink(outside .. "/leak.md", root .. "/templates/link_out.md")
    symlink(root .. "/.obsidian/hidden.md", root .. "/templates/link_obs.md")

    local buf = make_buf({ "before after" }, root .. "/Project Plan.md")
    vim.api.nvim_win_set_cursor(0, { 1, 7 })

    local seen_items
    vim.ui.select = function(items, _, on_choice)
      seen_items = items
      on_choice("sub/meeting.md")
    end

    daily.insert_template({ buf = buf, root = root, path = root .. "/Project Plan.md" })
    T.eq(#notes, 0, "no errors on insert_template")
    T.eq(seen_items, { "alpha.md", "sub/meeting.md" })
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
      "before # Project Plan",
      "On " .. expected_date(0),
      "Endafter",
    })
  end)
end)

T.test("insert_template handles cancel, missing folder, hostile folder, and bad template", function()
  local daily = require("rustim.notes.daily")

  -- Cancel leaves buffer unchanged.
  with_clean_env(function()
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      ["templates/a.md"] = "TEMPLATE",
    })
    local buf = make_buf({ "original" }, root .. "/note.md")
    vim.ui.select = function(_, _, on_choice)
      on_choice(nil)
    end
    daily.insert_template({ buf = buf, root = root })
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "original" })
  end)

  -- Missing templates folder setting notifies and skips select.
  with_clean_env(function(notes)
    local root = T.vault({})
    local buf = make_buf({ "original" }, root .. "/note.md")
    local called = false
    vim.ui.select = function() called = true end
    daily.insert_template({ buf = buf, root = root })
    T.eq(called, false)
    T.eq(#notes > 0, true)
  end)

  -- Hostile templates folder (.obsidian or ..) notifies and skips select.
  for _, folder in ipairs({ ".obsidian", "../escape" }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/templates.json"] = vim.json.encode({ folder = folder }),
        [".obsidian/secret.md"] = "NOPE",
      })
      local buf = make_buf({ "original" }, root .. "/note.md")
      local called = false
      vim.ui.select = function() called = true end
      daily.insert_template({ buf = buf, root = root })
      T.eq(called, false, "select not called for " .. folder)
      T.eq(#notes > 0, true, "notified for " .. folder)
    end)
  end

  -- Invalid template expression notifies and leaves buffer unchanged.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      ["templates/bad.md"] = "{{date:Do}}",
    })
    local buf = make_buf({ "original" }, root .. "/note.md")
    vim.ui.select = function(_, _, on_choice)
      on_choice("bad.md")
    end
    daily.insert_template({ buf = buf, root = root })
    T.eq(#notes > 0, true)
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "original" })
  end)

  -- Non-modifiable buffer notifies and skips select.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      ["templates/a.md"] = "TEXT",
    })
    local buf = make_buf({ "locked" }, root .. "/note.md")
    vim.bo[buf].modifiable = false
    local called = false
    vim.ui.select = function() called = true end
    daily.insert_template({ buf = buf, root = root })
    T.eq(called, false)
    T.eq(#notes > 0, true)
  end)

  -- Symlinked templates folder pointing into .obsidian is refused.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "obs_link" }),
      [".obsidian/secret.md"] = "NOPE",
    })
    symlink(root .. "/.obsidian", root .. "/obs_link")
    local buf = make_buf({ "original" }, root .. "/note.md")
    local called = false
    vim.ui.select = function() called = true end
    daily.insert_template({ buf = buf, root = root })
    T.eq(called, false)
    T.eq(#notes > 0, true)
  end)

  -- Traversal returned from vim.ui.select callback is refused.
  with_clean_env(function(notes)
    local outside = T.vault({ ["secret.md"] = "OUTSIDE SECRET" })
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      ["templates/a.md"] = "SAFE",
    })
    local buf = make_buf({ "original" }, root .. "/note.md")
    vim.ui.select = function(_, _, on_choice)
      on_choice("../../" .. vim.fs.basename(outside) .. "/secret.md")
    end
    daily.insert_template({ buf = buf, root = root })
    T.eq(#notes > 0, true)
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "original" })
  end)

  -- Backticks in template content are inserted literally, never executed.
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "templates" }),
      ["templates/cmd.md"] = "run `touch " .. "MARKER_PLACEHOLDER`",
    })
    local marker = root .. "/ran"
    local fd = assert(uv.fs_open(root .. "/templates/cmd.md", "w", 420))
    assert(uv.fs_write(fd, "run `touch " .. marker .. "`", 0))
    assert(uv.fs_close(fd))
    local buf = make_buf({ "" }, root .. "/note.md")
    vim.ui.select = function(_, _, on_choice)
      on_choice("cmd.md")
    end
    daily.insert_template({ buf = buf, root = root })
    T.eq(#notes, 0)
    T.eq(uv.fs_stat(marker), nil)
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "run `touch " .. marker .. "`" })
  end)
end)

T.test("open and insert_template explain when no vault is configured or detected", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local buf = make_buf({ "hello" })
    daily.open({}, 0)
    T.eq(#notes > 0, true, "open notified without vault")
    local count_after_open = #notes

    local called = false
    vim.ui.select = function() called = true end
    daily.insert_template({ buf = buf })
    T.eq(called, false)
    T.eq(#notes > count_after_open, true, "insert_template notified without vault")
    T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "hello" })
  end)
end)

-- A day offset is calendar arithmetic; carrying today's DST flag to a winter date turns 00:30 into the day before.
T.test("daily offset across a DST change opens the right date", function()
  local daily = require("rustim.notes.daily")
  local root = T.vault({})
  local old_tz, old_date = vim.env.TZ, os.date
  vim.env.TZ = "Europe/Berlin"
  os.date = function(fmt, time)
    if fmt == "*t" and time == nil then
      return { year = 2026, month = 7, day = 15, hour = 0, min = 30, sec = 0, isdst = true }
    end
    return old_date(fmt, time)
  end
  local ok, path = pcall(daily.open, { root = root }, 150)
  os.date = old_date
  vim.env.TZ = old_tz
  assert(ok, path)
  T.eq(vim.fs.basename(path), "2026-12-12.md")
end)

T.test("daily and template never use a configured vault that is HOME", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local home = T.vault({
      [".obsidian/templates.json"] = vim.json.encode({ folder = "tpl" }),
      ["tpl/note.md"] = "from-home\n",
    })
    local other = T.vault({})
    local old_home = vim.env.HOME
    vim.env.HOME = home
    vim.env.RUSTIM_NOTES_VAULT = home
    local listed = false
    vim.ui.select = function() listed = true end
    local ok, err = pcall(function()
      local path = daily.open({ root = other }, 0)
      T.eq(path, other .. "/" .. expected_date(0) .. ".md", "falls back to the detected vault")
      daily.insert_template({ root = other, buf = make_buf({ "" }) })

      -- Without a fallback, and with HOME itself as the detected root, both refuse.
      local count = #notes
      T.eq(daily.open({}, 1), nil)
      T.eq(daily.open({ root = home }, 1), nil)
      daily.insert_template({ root = home, buf = make_buf({ "" }) })
      T.eq(#notes, count + 3, "each refusal is reported")
    end)
    vim.env.HOME = old_home
    assert(ok, err)
    T.eq(listed, false, "no template from HOME was offered")
    T.eq(list_all(home), { ".obsidian/templates.json", "tpl/note.md" })
  end)
end)

-- .github is writable for renames, but a vault setting must not steer daily notes into it.
T.test("open refuses a date format that leads into a hidden folder", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/daily-notes.json"] = vim.json.encode({ format = "[.github/pwn]" }),
    })
    T.eq(daily.open({ root = root }, 0), nil)
    T.eq(#notes > 0, true)
    T.eq(list_all(root), { ".obsidian/daily-notes.json" })
  end)
end)

T.test("insert_template refuses a template that became a symlink after listing", function()
  local root = T.vault({
    [".obsidian/templates.json"] = '{"folder":"tpl"}',
    ["other.md"] = "OTHER\n",
    ["tpl/t.md"] = "REGULAR\n",
  })
  local select, notify = vim.ui.select, vim.notify
  vim.ui.select = function(_, _, cb)
    assert(os.remove(root .. "/tpl/t.md"))
    assert(vim.uv.fs_symlink("../other.md", root .. "/tpl/t.md"))
    cb("t.md")
  end
  vim.notify = function() end
  local buf = vim.api.nvim_create_buf(true, false)
  local ok, err = pcall(require("rustim.notes.daily").insert_template, { root = root, buf = buf })
  vim.ui.select, vim.notify = select, notify
  assert(ok, err)
  T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

local TEMPLATES_JSON = vim.json.encode({ folder = "tpl" })

-- Answers the select, then each input in order: true accepts the default, a missing answer cancels.
local function answer(choice, inputs)
  local defaults = {}
  vim.ui.select = function(_, _, cb) cb(choice) end
  vim.ui.input = function(opts, cb)
    defaults[#defaults + 1] = opts.default
    local reply = inputs[#defaults]
    if reply == true then reply = opts.default end
    cb(reply)
  end
  return defaults
end

T.test("new_from_template uses target_folder and target_prefix from the template", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = TEMPLATES_JSON,
      ["tpl/t.md"] = '---\ntarget_folder: Projects\ntarget_prefix: "Meeting "\ntags: [m]\n---\n# {{title}}\nOn {{date}}\n',
    })
    local defaults = answer("t.md", { true, "Meeting Kickoff" })
    daily.new_from_template({ root = root })

    local path = root .. "/Projects/Meeting Kickoff.md"
    T.eq(#notes, 0, "no errors")
    T.eq(defaults, { "Projects", "Meeting " })
    T.eq(uv.fs_realpath(vim.api.nvim_buf_get_name(0)), path)
    T.eq(text.read(path), { "---", "tags: [m]", "---", "# Meeting Kickoff", "On " .. expected_date(0) })
  end)
end)

T.test("new_from_template lets the folder prompt override target_folder", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local source = "---\ntarget_folder: Projects\n---\n# {{title}}\n"
    local root = T.vault({
      [".obsidian/templates.json"] = TEMPLATES_JSON,
      ["tpl/t.md"] = source,
    })
    answer("t.md", { "Archive/2026", "Note" })
    daily.new_from_template({ root = root })
    T.eq(#notes, 0)
    T.eq(list_all(root), { ".obsidian/templates.json", "Archive/2026/Note.md", "tpl/t.md" })
    T.eq(read_raw(root .. "/tpl/t.md"), source, "template unchanged")
  end)
end)

T.test("new_from_template falls back to app.json, then to the current note's folder", function()
  local daily = require("rustim.notes.daily")
  local app_folder = vim.json.encode({ newFileLocation = "folder", newFileFolderPath = "Inbox" })
  local app_root = vim.json.encode({ newFileLocation = "root" })
  for _, case in ipairs({
    { app = app_folder, folder = "Inbox", rel = "Inbox/Note.md" },
    { app = app_root, folder = "", rel = "Note.md" },
    { app = "{}", folder = "Area/Sub", rel = "Area/Sub/Note.md" },
  }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/templates.json"] = TEMPLATES_JSON,
        [".obsidian/app.json"] = case.app,
        ["tpl/t.md"] = "# {{title}}\n",
        ["Area/Sub/current.md"] = "x\n",
      })
      local defaults = answer("t.md", { true, "Note" })
      daily.new_from_template({ root = root, path = root .. "/Area/Sub/current.md" })
      T.eq(#notes, 0)
      T.eq(defaults, { case.folder, "" })
      T.eq(text.read(root .. "/" .. case.rel), { "# Note" })
    end)
  end
end)

T.test("new_from_template never overwrites an existing note", function()
  local daily = require("rustim.notes.daily")
  with_clean_env(function(notes)
    local root = T.vault({
      [".obsidian/templates.json"] = TEMPLATES_JSON,
      ["tpl/t.md"] = "---\ntarget_folder: Projects\n---\nNEW\n",
      ["Projects/Note.md"] = "KEEP\n",
    })
    answer("t.md", { true, "Note" })
    daily.new_from_template({ root = root })
    T.eq(#notes > 0, true, "notified")
    T.eq(read_raw(root .. "/Projects/Note.md"), "KEEP\n")
  end)
end)

T.test("new_from_template refuses folders that leave the vault or are hidden", function()
  local daily = require("rustim.notes.daily")
  for _, folder in ipairs({ "../escape", ".obsidian", "link_out", "link_obs" }) do
    for _, via in ipairs({ "template", "prompt" }) do
      with_clean_env(function(notes)
        local label = folder .. " via " .. via
        local outside = T.vault({})
        local root = T.vault({
          [".obsidian/templates.json"] = TEMPLATES_JSON,
          ["tpl/t.md"] = "---\ntarget_folder: " .. (via == "template" and folder or "Safe") .. "\n---\nPWN\n",
        })
        symlink(outside, root .. "/link_out")
        symlink(root .. "/.obsidian", root .. "/link_obs")
        answer("t.md", { via == "template" and true or folder, "pwn" })
        daily.new_from_template({ root = root })
        T.eq(#notes > 0, true, "notified for " .. label)
        T.eq(list_all(root), { ".obsidian/templates.json", "tpl/t.md" }, label)
        T.eq(list_all(outside), {}, label)
        T.eq(uv.fs_stat(vim.fs.dirname(root) .. "/escape"), nil, label)
      end)
    end
  end
end)

T.test("new_from_template creates nothing when a prompt is cancelled", function()
  local daily = require("rustim.notes.daily")
  for _, case in ipairs({
    { name = "select", choice = nil, inputs = {}, prompts = 0 },
    { name = "folder", choice = "t.md", inputs = {}, prompts = 1 },
    { name = "title", choice = "t.md", inputs = { true }, prompts = 2 },
  }) do
    with_clean_env(function(notes)
      local root = T.vault({
        [".obsidian/templates.json"] = TEMPLATES_JSON,
        ["tpl/t.md"] = "---\ntarget_folder: New\n---\nx\n",
      })
      local defaults = answer(case.choice, case.inputs)
      daily.new_from_template({ root = root })
      T.eq(#defaults, case.prompts, case.name)
      T.eq(#notes, 0, case.name)
      T.eq(list_all(root), { ".obsidian/templates.json", "tpl/t.md" }, case.name)
      T.eq(uv.fs_stat(root .. "/New"), nil, "no folder left after cancel at " .. case.name)
    end)
  end
end)
