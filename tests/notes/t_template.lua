local T = require("helpers")
local template = require("rustim.notes.template")

-- Thursday, 2026-03-05 07:04:09 local time (single-digit M, D, H, m, s).
local SAMPLE = os.time({ year = 2026, month = 3, day = 5, hour = 7, min = 4, sec = 9 })
-- Saturday, 2024-11-23 19:45:58 local time (double-digit values).
local SAMPLE2 = os.time({ year = 2024, month = 11, day = 23, hour = 19, min = 45, sec = 58 })

T.test("date formats each token for single-digit local time", function()
  local cases = {
    { "YYYY", "2026" },
    { "YY", "26" },
    { "MMMM", "March" },
    { "MMM", "Mar" },
    { "MM", "03" },
    { "M", "3" },
    { "DD", "05" },
    { "D", "5" },
    { "dddd", "Thursday" },
    { "ddd", "Thu" },
    { "HH", "07" },
    { "H", "7" },
    { "mm", "04" },
    { "ss", "09" },
  }
  for _, case in ipairs(cases) do
    local out, err = template.date(case[1], SAMPLE)
    T.eq(err, nil, case[1])
    T.eq(out, case[2], case[1])
  end
end)

T.test("date formats combined patterns and double-digit values", function()
  local out, err = template.date("YYYY-MM-DD HH:mm:ss", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "2026-03-05 07:04:09")

  out, err = template.date("dddd, MMM D, YYYY H:mm:ss", SAMPLE2)
  T.eq(err, nil)
  T.eq(out, "Saturday, Nov 23, 2024 19:45:58")

  out, err = template.date("YY/M/D", SAMPLE2)
  T.eq(err, nil)
  T.eq(out, "24/11/23")

  out, err = template.date("YYYYMMDD", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "20260305")
end)

T.test("date uses fixed English month and weekday names", function()
  local months = {
    { "January", "Jan" }, { "February", "Feb" }, { "March", "Mar" },
    { "April", "Apr" }, { "May", "May" }, { "June", "Jun" },
    { "July", "Jul" }, { "August", "Aug" }, { "September", "Sep" },
    { "October", "Oct" }, { "November", "Nov" }, { "December", "Dec" },
  }
  for m, names in ipairs(months) do
    local t = os.time({ year = 2026, month = m, day = 15, hour = 12, min = 0, sec = 0 })
    local full, ferr = template.date("MMMM", t)
    local short, serr = template.date("MMM", t)
    T.eq(ferr, nil)
    T.eq(serr, nil)
    T.eq(full, names[1], "month " .. m)
    T.eq(short, names[2], "short month " .. m)
  end

  -- 2026-03-01 is Sunday; iterate through Saturday 2026-03-07.
  local days = {
    { "Sunday", "Sun" }, { "Monday", "Mon" }, { "Tuesday", "Tue" },
    { "Wednesday", "Wed" }, { "Thursday", "Thu" }, { "Friday", "Fri" },
    { "Saturday", "Sat" },
  }
  for i, names in ipairs(days) do
    local t = os.time({ year = 2026, month = 3, day = i, hour = 12, min = 0, sec = 0 })
    local full, ferr = template.date("dddd", t)
    local short, serr = template.date("ddd", t)
    T.eq(ferr, nil)
    T.eq(serr, nil)
    T.eq(full, names[1], "day " .. i)
    T.eq(short, names[2], "short day " .. i)
  end
end)

T.test("date copies bracketed literals and non-letters verbatim", function()
  local out, err = template.date("[Week] DD", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "Week 05")

  out, err = template.date("[YYYY-MM-DD] YYYY-MM-DD []!", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "YYYY-MM-DD 2026-03-05 !")

  out, err = template.date("YYYY/MM/DD — HH:mm (2026)", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "2026/03/05 — 07:04 (2026)")

  out, err = template.date("", SAMPLE)
  T.eq(err, nil)
  T.eq(out, "")
end)

T.test("date rejects unknown ASCII letters and names the offending letter", function()
  local bad = {
    { "Do", "o" },
    { "m", "m" },
    { "s", "s" },
    { "d", "d" },
    { "dd", "d" },
    { "Y", "Y" },
    { "YYY", "Y" },
    { "YYYY-MM-DD Z", "Z" },
    { "a", "a" },
  }
  for _, case in ipairs(bad) do
    local out, err = template.date(case[1], SAMPLE)
    T.eq(out, nil, case[1])
    T.eq(type(err), "string", case[1])
    T.eq(err:find(case[2], 1, true) ~= nil, true,
      "error for " .. case[1] .. " should mention " .. case[2] .. ", got: " .. tostring(err))
  end
end)

T.test("date rejects unterminated literal bracket", function()
  local out, err = template.date("[Week", SAMPLE)
  T.eq(out, nil)
  T.eq(type(err), "string")
end)

T.test("expand substitutes title, date, time, and formatted variants once", function()
  local text = "# {{title}}\nDate: {{date}}\nTime: {{time}}\nCustom: {{date:dddd, [Week] DD}}\nAt: {{time:HH:mm:ss}}\nKeep: {{unknown}}\n"
  local out, err = template.expand(text, { title = "Daily Note 100% {{date}}", time = SAMPLE })
  T.eq(err, nil)
  T.eq(out, table.concat({
    "# Daily Note 100% {{date}}",
    "Date: 2026-03-05",
    "Time: 07:04",
    "Custom: Thursday, Week 05",
    "At: 07:04:09",
    "Keep: {{unknown}}",
    "",
  }, "\n"))
end)

T.test("expand propagates date format errors", function()
  local out, err = template.expand("{{date:Do}}", { title = "x", time = SAMPLE })
  T.eq(out, nil)
  T.eq(type(err), "string")
  T.eq(err:find("o", 1, true) ~= nil, true)
end)

-- A template from a shared vault must not freeze the editor.
T.test("unclosed braces in a template expand in linear time", function()
  local input = string.rep("{{", 20000)
  local start = vim.uv.hrtime()
  local out = template.expand(input, { title = "t", time = 0 })
  local seconds = (vim.uv.hrtime() - start) / 1e9
  T.eq(out, input)
  assert(seconds < 0.3, "took " .. seconds .. " s")
end)

T.test("extract_target reads folder and prefix and strips only target_* keys", function()
  local cases = {
    { "Projects/Work", "Meeting", "Projects/Work", "Meeting" },
    { "'It''s/Work'", "'Meeting '", "It's/Work", "Meeting " },
    { '"Projects/My Work"', '"Say \\"hi\\" "', "Projects/My Work", 'Say "hi" ' },
  }
  for _, case in ipairs(cases) do
    local meta, cleaned = template.extract_target(table.concat({
      "---",
      "# keep this comment",
      "tags: [a, b]",
      "target_folder: " .. case[1],
      "target_prefix: " .. case[2],
      "target_other: dropped",
      "status: open",
      "---",
      "# {{title}}",
      "",
    }, "\n"))
    T.eq(meta, { folder = case[3], prefix = case[4] }, case[1])
    T.eq(cleaned, "---\n# keep this comment\ntags: [a, b]\nstatus: open\n---\n# {{title}}\n", case[1])
  end
end)

T.test("extract_target drops a frontmatter wrapper left without content", function()
  local meta, cleaned = template.extract_target("---\ntarget_folder: Inbox\n\ntarget_prefix: Log\n  \n---\n# Body\n")
  T.eq(meta, { folder = "Inbox", prefix = "Log" })
  T.eq(cleaned, "# Body\n")

  -- text.read strips the final LF, so the closing marker may end the text.
  meta, cleaned = template.extract_target("---\ntarget_folder: Inbox\n---")
  T.eq(meta, { folder = "Inbox" })
  T.eq(cleaned, "")
end)

T.test("extract_target keeps CRLF line endings", function()
  local meta, cleaned = template.extract_target(
    "---\r\ntarget_folder: Inbox\r\ntags: [a]\r\ntarget_prefix: 'Log '\r\n---\r\n# Body\r\n")
  T.eq(meta, { folder = "Inbox", prefix = "Log " })
  T.eq(cleaned, "---\r\ntags: [a]\r\n---\r\n# Body\r\n")

  meta, cleaned = template.extract_target("---\r\ntarget_folder: Inbox\r\n---\r\n# Body\r\n")
  T.eq(meta, { folder = "Inbox" })
  T.eq(cleaned, "# Body\r\n")
end)

T.test("extract_target leaves empty or missing frontmatter untouched", function()
  for _, input in ipairs({
    "",
    "# Body\ntarget_folder: Inbox\n",
    "# Body\n---\ntarget_folder: Inbox\n---\n",
    "---\ntarget_folder: Inbox\nnever closed\n",
    "---\n---\ntarget_folder: Inbox\n---\n",
  }) do
    local meta, cleaned = template.extract_target(input)
    T.eq(meta, {}, input)
    T.eq(cleaned, input)
  end
end)
