-- Puts the marks of `marks.compute` on screen.
--
-- They are ordinary extmarks, set from scheduled callbacks and only for the lines
-- some window shows. Ephemeral marks from a decoration provider would need no
-- bookkeeping, but Neovim does not draw ephemeral inline virtual text, which the
-- labels and the table padding depend on, and a provider must not set lasting
-- extmarks while the screen is being drawn.
local marks = require("rustim.notes.marks")
local parse = require("rustim.notes.parse")

local api = vim.api
local M = {}

local MAX_LINES = 20000
local NS = api.nvim_create_namespace("rustim.notes.render")
local CONCEAL = { conceallevel = 2, concealcursor = "" }
-- The first byte of `mode()` in the Visual and Select modes.
local SELECTING = { v = true, V = true, ["\22"] = true, s = true, S = true, ["\19"] = true }

local GROUPS = {
  Link = "Underlined",
  Tag = "Special",
  Mark = "Search",
  Task = "Todo",
  Rule = "NonText",
  Quote = "Comment",
  H1 = "Title",
  H2 = "Title",
  H3 = "Title",
  H4 = "Title",
  H5 = "Title",
  H6 = "Title",
  CalloutNote = "DiagnosticInfo",
  CalloutAbstract = "DiagnosticInfo",
  CalloutInfo = "DiagnosticInfo",
  CalloutTodo = "DiagnosticInfo",
  CalloutTip = "DiagnosticHint",
  CalloutSuccess = "DiagnosticOk",
  CalloutQuestion = "DiagnosticWarn",
  CalloutWarning = "DiagnosticWarn",
  CalloutFailure = "DiagnosticError",
  CalloutDanger = "DiagnosticError",
  CalloutBug = "DiagnosticError",
  CalloutExample = "Special",
  CalloutQuote = "Comment",
  CalloutImportant = "DiagnosticHint",
  CalloutCaution = "DiagnosticError",
}

-- Per buffer: profile, enabled, the parse cache, what the current marks were
-- drawn from and whether the size notice was given. `saved[win]` holds what a
-- window had before rendering, or false once that was given back.
local states = {}
local pending = false
local is_set_up = false

local function resolve_buf(buf)
  return (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
end

local function too_big(buf)
  return api.nvim_buf_line_count(buf) > MAX_LINES
end

local function active(buf)
  local state = states[buf]
  if state and state.enabled and not too_big(buf) then
    return state
  end
end

local function set_options(win, values)
  -- `[0]` keeps the value with this buffer, so the next buffer shown in the
  -- window does not inherit it.
  for name, value in pairs(values) do
    if vim.wo[win][0][name] ~= value then
      vim.wo[win][0][name] = value
    end
  end
end

-- What `win` had before rendering. A window new to the buffer copies the options
-- another one has for it, so finding our own values there says nothing about the
-- user's, and the global ones stand in.
local function earlier_options(state, win, applied_before)
  local current = { conceallevel = vim.wo[win][0].conceallevel, concealcursor = vim.wo[win][0].concealcursor }
  if applied_before and state.saved[win] == nil and vim.deep_equal(current, CONCEAL) then
    return { conceallevel = vim.go.conceallevel, concealcursor = vim.go.concealcursor }
  end
  return current
end

-- Brings the options of every window showing `buf` in line with its state.
local function sync(buf)
  local state = states[buf]
  state.big = too_big(buf)
  if state.enabled and state.big and not state.noticed then
    state.noticed = true
    vim.notify(("Notes: rendering is off above %d lines"):format(MAX_LINES), vim.log.levels.INFO)
  end
  local on = active(buf) ~= nil
  local applied_before = next(state.saved) ~= nil
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local saved = state.saved[win]
    if on then
      state.saved[win] = saved or earlier_options(state, win, applied_before)
      set_options(win, CONCEAL)
    else
      if saved == nil and applied_before then
        saved = earlier_options(state, win, applied_before)
      end
      if saved then
        set_options(win, saved)
        -- From now on the options of this window are the user's own.
        state.saved[win] = false
      end
    end
  end
end

-- The rows `{from, to}` of `buf` that show their source. Extmarks belong to the
-- buffer and so to all of its windows; only the current one can decide.
local function raw_rows(buf)
  if api.nvim_get_current_buf() ~= buf then
    return {}
  end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local from, to = row, row + 1
  if SELECTING[api.nvim_get_mode().mode:sub(1, 1)] then
    local other = vim.fn.line("v") - 1
    from, to = math.min(row, other), math.max(row, other) + 1
  end
  return { from, to }
end

-- The row ranges shown by the windows of `buf`, merged so that no row is drawn
-- twice, and the narrowest text width among those windows.
local function visible(buf)
  local count = api.nvim_buf_line_count(buf)
  local ranges, width = {}, nil
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local first = vim.fn.line("w0", win) - 1
    -- Concealing can make more lines fit than `w$` reports now, and closed folds
    -- make `w$` reach further than the window is high.
    local last = math.max(vim.fn.line("w$", win), first + api.nvim_win_get_height(win))
    ranges[#ranges + 1] = { first, math.min(last, count) }
    local info = vim.fn.getwininfo(win)[1]
    local columns = info.width - info.textoff
    width = math.min(width or columns, columns)
  end
  table.sort(ranges, function(a, b)
    return a[1] < b[1]
  end)
  local merged = {}
  for _, range in ipairs(ranges) do
    local previous = merged[#merged]
    if previous and range[1] <= previous[2] then
      previous[2] = math.max(previous[2], range[2])
    else
      merged[#merged + 1] = range
    end
  end
  return merged, width
end

-- Adds an edit that made rows `[first, old_last)` into `[first, new_last)` to
-- the rows changed since the last parse: `old_last` counts in the parsed lines,
-- `new_last` in the buffer as it is now.
local function record(cache, tick, first, old_last, new_last)
  local change = cache.change
  if change then
    local stop = math.max(change.new_last, old_last)
    change.first = math.min(change.first, first)
    change.old_last = change.old_last + stop - change.new_last
    change.new_last = stop + new_last - old_last
  else
    change = { first = first, old_last = old_last, new_last = new_last }
    cache.change = change
  end
  change.tick = tick
end

-- Shifts the sparse per-line marks/scan cache to match an edit replacing rows
-- `[first, old_last)` with `new_count` lines, dropping only the edited slots.
local function shift_lines(entries, old_count, first, old_last, new_count)
  local delta = new_count - (old_last - first)
  if delta ~= 0 then
    table.move(entries, old_last + 1, old_count, first + new_count + 1)
    for i = old_count, old_count + delta + 1, -1 do
      entries[i] = nil
    end
  end
  for i = first + 1, first + new_count do
    entries[i] = nil
  end
end

-- Shifts cached table column widths past an edit replacing `[first, old_last)` with
-- `new_count` lines, keeping only tables untouched and unmerged in `new_L`.
local function shift_widths(widths, first, old_last, new_count, new_L)
  local delta = new_count - (old_last - first)
  local kept = {}
  for tbl_first, w in pairs(widths) do
    local len = w._len
    if len then
      local target_first
      if tbl_first >= old_last then
        target_first = tbl_first + delta
      elseif tbl_first + len <= first then
        target_first = tbl_first
      end
      if target_first then
        local check = new_L[target_first + 1]
        if check and check.table and check.table.first == target_first and (check.table.last - check.table.first) == len then
          kept[target_first] = w
        end
      end
    end
  end
  return kept
end

-- The parse of `buf` as it is now. The recorded edits are only trusted if they
-- account for the current tick and length; a buffer can also change without
-- reporting it, such as under 'inccommand'.
local function parsed(buf, state)
  local tick = api.nvim_buf_get_changedtick(buf)
  local cache = state.cache
  if cache and cache.doc.profile == state.profile then
    local change = cache.change
    if not change and cache.tick == tick then
      return cache.doc, cache.marks
    end
    if change and change.tick == tick then
      local src = cache.doc.src
      local old_count = #src
      if old_count - change.old_last + change.new_last == api.nvim_buf_line_count(buf) then
        local new = api.nvim_buf_get_lines(buf, change.first, change.new_last, false)
        parse.update(cache.doc, change.first, change.old_last, new)
        -- Drop column widths only for tables touched or merged by the edit.
        cache.marks.widths = shift_widths(cache.marks.widths, change.first, change.old_last, #new, cache.doc.L)
        shift_lines(cache.marks.lines, old_count, change.first, change.old_last, #new)
        cache.tick, cache.change = tick, nil
        return cache.doc, cache.marks
      end
    end
  end
  local doc = parse.tracked(api.nvim_buf_get_lines(buf, 0, -1, false), state.profile)
  local mark_cache = { profile = state.profile, lines = {}, widths = {} }
  state.cache = { tick = tick, doc = doc, marks = mark_cache }
  return doc, mark_cache
end

local function compute(buf, state, first, last, width, raw)
  local doc, mark_cache = parsed(buf, state)
  local opts = { nerd = vim.g.have_nerd_font ~= false, width = width }
  if raw[1] and raw[1] < last and raw[2] > first then
    local out = {}
    if first < raw[1] then
      vim.list_extend(out, marks.compute(doc.src, doc.L, first, raw[1], state.profile, opts, mark_cache))
    end
    if raw[2] < last then
      vim.list_extend(out, marks.compute(doc.src, doc.L, raw[2], last, state.profile, opts, mark_cache))
    end
    return out
  end
  return marks.compute(doc.src, doc.L, first, last, state.profile, opts, mark_cache)
end

--- The marks to draw for the rows `first` up to but excluding `last` of the
--- buffer in `win`, as `{row, col, opts}`.
---@param win integer
---@param first integer
---@param last integer
---@return table[]
function M.window_marks(win, first, last)
  local buf = api.nvim_win_get_buf(win)
  local state = active(buf)
  if not state then
    return {}
  end
  local info = vim.fn.getwininfo(win == 0 and api.nvim_get_current_win() or win)[1]
  return compute(buf, state, first, last, info.width - info.textoff, raw_rows(buf))
end

-- Replaces the marks of `buf`, unless everything they depend on is unchanged.
local function draw(buf)
  local state = states[buf]
  if not api.nvim_buf_is_loaded(buf) then
    return
  end
  -- Only a change of the size cap touches the options here, so that a value the
  -- user sets by hand survives the next cursor movement.
  if state.big ~= too_big(buf) then
    sync(buf)
  end
  local from = { on = active(buf) ~= nil }
  if from.on then
    from.tick = api.nvim_buf_get_changedtick(buf)
    from.profile = state.profile.name
    from.ranges, from.width = visible(buf)
    from.raw = raw_rows(buf)
  end
  if vim.deep_equal(state.drawn, from) then
    return
  end
  state.drawn = from
  api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  for _, range in ipairs(from.ranges or {}) do
    for _, mark in ipairs(compute(buf, state, range[1], range[2], from.width, from.raw)) do
      api.nvim_buf_set_extmark(buf, NS, mark[1], mark[2], mark[3])
    end
  end
end

-- One redraw for any number of events. Scheduling also leaves the textlock of
-- buffer callbacks and lets the view settle after the event.
local function schedule()
  if pending then
    return
  end
  pending = true
  vim.schedule(function()
    pending = false
    for buf in pairs(states) do
      draw(buf)
    end
  end)
end

-- Edits through the API, also in buffers that are not current, raise no
-- `TextChanged`.
local function listen(buf)
  local state = states[buf]
  if state.listening then
    return
  end
  local function changed()
    if states[buf] ~= state then
      return true
    end
    schedule()
  end
  state.listening = api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, tick, first, old_last, new_last)
      if state.cache then
        record(state.cache, tick, first, old_last, new_last)
      end
      return changed()
    end,
    -- The tick can move on without new text, as after some undos.
    on_changedtick = function(_, _, tick)
      local cache = state.cache
      if cache then
        local holder = cache.change or cache
        holder.tick = tick
      end
    end,
    -- Reloading and unloading drop the extmarks, so they must be set again even
    -- if nothing else differs. Neither says which lines changed.
    on_reload = function()
      state.drawn, state.cache = nil, nil
      return changed()
    end,
    on_detach = function()
      state.listening, state.drawn, state.cache = false, nil, nil
    end,
  })
end

local function set_highlights()
  for name, link in pairs(GROUPS) do
    api.nvim_set_hl(0, "RustimNotes" .. name, { link = link, default = true })
  end
end

function M.setup()
  if is_set_up then
    return
  end
  is_set_up = true
  set_highlights()

  local group = api.nvim_create_augroup("rustim.notes.render", { clear = true })
  api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
  api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(args)
      local state = states[args.buf]
      if state then
        if state.enabled then
          listen(args.buf)
        end
        sync(args.buf)
        schedule()
      end
    end,
  })
  api.nvim_create_autocmd({
    "BufEnter",
    "CursorMoved",
    "CursorMovedI",
    "ModeChanged",
    "TextChanged",
    "TextChangedI",
    "VimResized",
    "WinClosed",
    "WinEnter",
    "WinResized",
    "WinScrolled",
  }, { group = group, callback = schedule })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      states[args.buf] = nil
    end,
  })
end

-- Applies a change of state at once, so that the caller sees its effect.
local function apply(buf)
  sync(buf)
  draw(buf)
end

--- Start rendering `buf`. A repeated call only updates the profile, so it does
--- not undo a toggle.
function M.attach(buf, profile)
  M.setup()
  buf = resolve_buf(buf)
  local state = states[buf]
  if not state then
    state = { enabled = true, saved = {} }
    states[buf] = state
  elseif state.detached then
    state.enabled, state.detached = true, false
  end
  state.profile = profile
  listen(buf)
  apply(buf)
end

function M.detach(buf)
  buf = resolve_buf(buf)
  local state = states[buf]
  if state then
    -- The state is kept: a window remembers the options of a buffer it no longer
    -- shows, and they are restored when the buffer comes back.
    state.enabled, state.detached, state.cache = false, true, nil
    apply(buf)
  end
end

--- Returns whether rendering is now enabled; false for a buffer never attached.
function M.toggle(buf)
  buf = resolve_buf(buf)
  local state = states[buf]
  if not state or state.detached then
    return false
  end
  state.enabled = not state.enabled
  apply(buf)
  return state.enabled
end

return M
