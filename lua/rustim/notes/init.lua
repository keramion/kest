-- Entry point of the notes plugin: it connects Markdown buffers to the index, the
-- renderer and the notes server, and owns the commands and keys. It is required
-- at startup, so it loads no other notes module until a note or a command asks.
local M = {}

local api = vim.api

local REINDEX_DELAY_MS = 300

-- Per note buffer: flavor name and, inside a folder that may be indexed, root,
-- rel and index.
local buffers = {}
-- Per root: the index and the callers waiting for its first build. There is one
-- index per root because the notes server is reused per root and keeps the index
-- it was started with.
local indexes = {}
-- Per buffer: the newest of the scheduled re-index runs.
local scheduled = {}
-- Per buffer: previous line length during insert mode, to detect forward typing.
local prev_line_len = {}

local function notes(name)
  return require("rustim.notes." .. name)
end

local function notify(msg, level)
  vim.notify("notes: " .. msg, level or vim.log.levels.WARN)
end

-- The hints of open notes depend on the index, which the server cannot watch.
local function index_changed()
  if package.loaded["rustim.notes.lsp"] then
    notes("lsp").republish()
  end
end

local function under(root, path)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if vim.startswith(path, prefix) then
    return path:sub(#prefix + 1)
  end
end

local function build(entry)
  -- Mark unready so commands and diagnostics wait until every file uses the
  -- current flavor and disk state.
  entry.ix.ready = false
  entry.ix:build(function()
    local waiters = entry.waiters
    entry.waiters = {}
    for _, fn in ipairs(waiters) do
      fn()
    end
    index_changed()
  end)
end

local reindex

-- A partial index holds only the opened files of a folder without a vault
-- marker: such a folder is never scanned. If a marker or flavor change appears
-- later in the same session, upgrade/rebuild the cached index in place.
local function index_for(root, flavor, partial)
  local entry = indexes[root]
  if not entry then
    local ix = notes("index").new(root, flavor)
    ix.partial = partial
    entry = { ix = ix, detected_flavor = flavor, waiters = {} }
    indexes[root] = entry
    if not partial then
      build(entry)
    end
    return entry
  end
  local upgrade_partial = entry.ix.partial and not partial
  local change_flavor = not partial and flavor and entry.detected_flavor ~= flavor
  if upgrade_partial or change_flavor then
    entry.ix.partial = false
    entry.ix.flavor = flavor
    entry.detected_flavor = flavor
    local profile = notes("flavor").get(flavor)
    for buf, other in pairs(buffers) do
      if other.root == root then
        if api.nvim_buf_is_valid(buf) then
          other.flavor = flavor
          notes("render").attach(buf, profile)
          if other.rel and (other.ix.dirty[other.rel] or vim.bo[buf].modified) then
            reindex(buf)
          end
        else
          buffers[buf], scheduled[buf], prev_line_len[buf] = nil, nil, nil
        end
      end
    end
    build(entry)
  end
  return entry
end

local function when_ready(entry, fn)
  if entry.ix.ready or entry.ix.partial then
    return fn()
  end
  notify("indexing, one moment", vim.log.levels.INFO)
  entry.waiters[#entry.waiters + 1] = fn
end

-- The root and flavor of the note at `path`, and whether its index stays partial.
-- Nothing for a folder that must never be indexed, such as $HOME.
local function locate(path)
  local vault = notes("vault")
  local found = vault.root_for(path)
  local configured = vault.configured().vault
  local root, flavor, partial
  if found and found.flavor == "obsidian" then
    -- An .obsidian vault always wins, even when above or inside a configured folder.
    root, flavor = found.root, found.flavor
  elseif configured and under(configured, path) then
    -- A nested repo marker (.git/.jj/.github) must not split the configured vault;
    -- use the configured root's own flavor so every note agrees on one flavor.
    local cfg_found = vault.root_for(configured .. "/note.md")
    root = configured
    flavor = cfg_found and cfg_found.root == configured and cfg_found.flavor or "obsidian"
  elseif found then
    root, flavor = found.root, found.flavor
  else
    root, flavor, partial = vim.fs.dirname(path), "gfm", true
  end
  if not vault.excluded_root(root) then
    return root, flavor, partial
  end
end

-- The index follows the buffer, so that headings and blocks which are typed but
-- not yet saved resolve.
reindex = function(buf)
  local state = buffers[buf]
  if not (state and state.rel and api.nvim_buf_is_loaded(buf)) then
    return
  end
  if notes("vault").excluded(state.rel) then
    return
  end
  if api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf)) > notes("index").MAX_BYTES then
    return
  end
  local lines = notes("text").strip_cr(api.nvim_buf_get_lines(buf, 0, -1, false))
  state.ix:set(state.rel, lines, { dirty = vim.bo[buf].modified })
end

local function reindex_soon(buf)
  local run = (scheduled[buf] or 0) + 1
  scheduled[buf] = run
  vim.defer_fn(function()
    if scheduled[buf] == run and buffers[buf] then
      reindex(buf)
      index_changed()
    end
  end, REINDEX_DELAY_MS)
end

-- Drops unsaved text that the index took over from a buffer now going away.
local function forget_unsaved(buf)
  local state = buffers[buf]
  if not (state and state.rel and state.ix.dirty[state.rel]) then
    return
  end
  if state.ix.partial then
    state.ix:remove(state.rel)
  else
    state.ix:reload(state.rel)
  end
  index_changed()
end

local function saved(buf)
  local state = buffers[buf]
  if not (state and state.rel) then
    return
  end
  if state.ix.partial then
    reindex(buf)
  else
    state.ix:reload(state.rel)
  end
  index_changed()
end

local function open_url(target)
  local ok, err = notes("actions").open_url(target)
  if not ok and err ~= "cancelled" then
    notify(err)
  end
end

local GX_KINDS = { wiki = true, embed = true, link = true, image = true, url = true }

-- `gx` in notes and note hover windows: only web and mail addresses leave the
-- editor, after a prompt. Neovim's own `gx` would hand any file name to the
-- system.
local function open_link()
  local buf = api.nvim_get_current_buf()
  local state = buffers[buf]
  local src = vim.w[0].lsp_floating_bufnr
  local hover_state = not state and src and buffers[src] or nil
  local cursor = api.nvim_win_get_cursor(0)
  local row, col = cursor[1] - 1, cursor[2]
  local inline = notes("inline")
  local profile = notes("flavor").get((state or hover_state) and (state or hover_state).flavor)
  local lines = notes("text").strip_cr(api.nvim_buf_get_lines(buf, 0, -1, false))
  local block_line = notes("parse").lines(lines, profile)[row + 1]
  local found = lines[row + 1] and inline.link_at(lines[row + 1], block_line, col, profile, GX_KINDS) or nil
  if not found then
    return notify("no link under the cursor")
  end
  local address = found.kind ~= "wiki" and found.kind ~= "embed" and inline.has_scheme(found.target or "")
  if not address then
    if hover_state then
      return notify("cannot follow relative link from hover")
    end
    return vim.lsp.buf.definition()
  end
  open_url(found.target)
end

local function open_visual_link()
  local lines = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
  api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  local target = table.concat(lines, "\n")
  if target == "" then
    return notify("no link selected")
  end
  open_url(target)
end

local function map_gx(buf)
  vim.keymap.set("n", "gx", open_link, { buffer = buf, desc = "Open link" })
  vim.keymap.set("x", "gx", open_visual_link, { buffer = buf, desc = "Open selected link" })
end

-- Hover previews opened from a note are scratch buffers outside `buffers`, so
-- guard `gx` on the preview buffer itself.
local function guard_hover(win)
  if not api.nvim_win_is_valid(win) then
    return
  end
  local src = vim.w[win].lsp_floating_bufnr
  if not (src and buffers[src]) then
    return
  end
  local buf = api.nvim_win_get_buf(win)
  if vim.b[buf].rustim_notes_hover_guarded then
    return
  end
  vim.b[buf].rustim_notes_hover_guarded = true
  map_gx(buf)
end

-- The index and context a command works on: those of the current note, else of
-- the configured vault, else of the vault around the working directory.
local function current()
  local buf = api.nvim_get_current_buf()
  local state = buffers[buf]
  if state and state.ix then
    return indexes[state.root], {
      ix = state.ix,
      root = state.root,
      rel = state.rel,
      buf = buf,
      changed = index_changed,
    }
  end
  local vault = notes("vault")
  local configured = vault.configured().vault
  local found = vault.root_for(configured and (configured .. "/note.md") or vim.uv.cwd())
  local root = configured or (found and found.root)
  if not root or vault.excluded_root(root) then
    return nil, { buf = buf }
  end
  local flavor = found and found.root == root and found.flavor or "obsidian"
  local entry = index_for(root, flavor)
  return entry, { ix = entry.ix, root = root, buf = buf, changed = index_changed }
end

local function with_index(fn)
  local entry, ctx = current()
  if not entry then
    return notify("no vault here: open a note or set RUSTIM_NOTES_VAULT")
  end
  when_ready(entry, function()
    fn(ctx)
  end)
end

local function new_note(ctx)
  vim.ui.input({ prompt = "New note: " }, function(name)
    if not name or name == "" then
      return
    end
    local pickers = notes("pickers")
    local rel, err = pickers.create_note(ctx.root, name)
    if not rel then
      return notify("cannot create note: " .. tostring(err))
    end
    ctx.ix:reload(rel)
    if ctx.changed then
      ctx.changed()
    end
    pickers.open_note(ctx.root, rel)
  end)
end

local function set_flavor(name)
  local state = buffers[api.nvim_get_current_buf()]
  if not state then
    return notify("this buffer is not a note")
  end
  local flavor = notes("flavor")
  name = name or (state.flavor == "gfm" and "obsidian" or "gfm")
  if not flavor.profiles[name] then
    return notify("unknown flavor: " .. name)
  end
  if state.ix then
    state.ix.flavor = name
  end
  for buf, other in pairs(buffers) do
    if other == state or (state.root and other.root == state.root) then
      other.flavor = name
      notes("render").attach(buf, flavor.get(name))
      -- `Index:build` skips dirty notes, and partial indexes are never scanned,
      -- so re-parse open unsaved and standalone buffers under the new flavor.
      if other.ix and other.rel and (other.ix.partial or other.ix.dirty[other.rel] or vim.bo[buf].modified) then
        reindex(buf)
      end
    end
  end
  -- Files are parsed by flavor, so the whole vault is read again.
  if state.ix then
    if not state.ix.partial then
      build(indexes[state.root])
    else
      index_changed()
    end
  end
  notify("flavor: " .. name, vim.log.levels.INFO)
end

local COMMANDS = {
  switcher = function()
    with_index(notes("pickers").switcher)
  end,
  new = function()
    with_index(new_note)
  end,
  daily = function(offset)
    local _, ctx = current()
    notes("daily").open(ctx, tonumber(offset) or 0)
  end,
  search = function()
    local _, ctx = current()
    notes("pickers").search(ctx)
  end,
  backlinks = function()
    with_index(notes("pickers").backlinks)
  end,
  tags = function()
    with_index(notes("pickers").tags)
  end,
  properties = function()
    with_index(notes("pickers").properties)
  end,
  rename = function()
    with_index(notes("rename").ui)
  end,
  template = function()
    local _, ctx = current()
    notes("daily").insert_template(ctx)
  end,
  new_template = function()
    local _, ctx = current()
    notes("daily").new_from_template(ctx)
  end,
  checkbox = function()
    local buf = api.nvim_get_current_buf()
    local state = buffers[buf]
    local profile = state and notes("flavor").get(state.flavor) or nil
    notes("actions").toggle_task(buf, api.nvim_win_get_cursor(0)[1] - 1, profile)
  end,
  render = function()
    notes("render").toggle(0)
  end,
  flavor = set_flavor,
  refresh = function()
    with_index(function(ctx)
      if not ctx.ix.partial then
        ctx.ix:refresh(index_changed)
      end
    end)
  end,
}

local GLOBAL_KEYS = {
  { "o", "switcher", "Open note" },
  { "n", "new", "New note" },
  { "N", "new_template", "New note from template" },
  { "d", "daily", "Daily note" },
  { "s", "search", "Search notes" },
}

local RENDER_KEY = { "v", "render", "Toggle rendering" }
local REMOTE_KEYS = { RENDER_KEY }

local BUFFER_KEYS = {
  { "b", "backlinks", "Backlinks" },
  { "t", "tags", "Tags" },
  { "r", "rename", "Rename note or heading" },
  { "i", "template", "Insert template" },
  { "x", "checkbox", "Toggle checkbox" },
  RENDER_KEY,
  { "f", "flavor", "Switch Markdown flavor" },
}

local function map_keys(keys, buf)
  for _, key in ipairs(keys) do
    vim.keymap.set("n", "<leader>n" .. key[1], function()
      COMMANDS[key[2]]()
    end, { buffer = buf, desc = key[3] })
  end
end

--- What the plugin knows about the note in `buf`, or nil.
function M.state(buf)
  return buffers[buf]
end

--- Connect the Markdown buffer `buf`. Calling it again follows a new name.
function M.attach(buf)
  if not api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= "markdown" then
    return
  end
  local remote = vim.b[buf].rustim_remote_uri ~= nil or api.nvim_buf_get_name(buf):find("^rustim%-ssh://") ~= nil
  -- Popups such as hover windows are Markdown too, but no notes.
  if vim.bo[buf].buftype ~= "" and not remote then
    for _, win in ipairs(api.nvim_list_wins()) do
      if api.nvim_win_get_buf(win) == buf then
        guard_hover(win)
      end
    end
    return
  end

  local state = { flavor = "gfm" }
  -- A remote or unnamed buffer has no local path and is only rendered.
  local path = not remote and notes("vault").local_path(buf)
  if path then
    local root, flavor, partial = locate(path)
    if root then
      local ix = index_for(root, flavor, partial).ix
      state = { root = root, rel = under(root, path), flavor = ix.flavor, ix = ix }
    end
  end
  buffers[buf] = state

  notes("render").attach(buf, notes("flavor").get(state.flavor))
  if state.ix then
    if state.ix.partial or vim.bo[buf].modified then
      reindex(buf)
    end
    notes("lsp").start(buf, state.ix, state.root)
  elseif package.loaded["rustim.notes.lsp"] then
    notes("lsp").detach(buf)
  end
  map_keys(remote and REMOTE_KEYS or BUFFER_KEYS, buf)
  map_gx(buf)
end

local function complete_command(lead, line)
  local words = vim.split(line, "%s+", { trimempty = true })
  local position = #words + (lead == "" and 1 or 0)
  local choices = {}
  if position == 2 then
    choices = vim.tbl_keys(COMMANDS)
  elseif position == 3 and words[2] == "flavor" then
    choices = { "gfm", "obsidian" }
  end
  table.sort(choices)
  return vim.tbl_filter(function(choice)
    return vim.startswith(choice, lead)
  end, choices)
end

--- Register the hooks, the `:Notes` command and the keys, unless
--- `vim.g.rustim_notes` is false.
function M.setup()
  if vim.g.rustim_notes == false then
    return
  end
  local group = api.nvim_create_augroup("rustim.notes", { clear = true })
  local function on(events, pattern, fn)
    api.nvim_create_autocmd(events, {
      group = group,
      pattern = pattern,
      callback = function(args)
        fn(args.buf)
      end,
    })
  end

  on("FileType", "markdown", M.attach)
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      guard_hover(api.nvim_get_current_win())
    end,
  })
  -- `nvim-autopairs` inserts closing `]`/`)` after `[`/`(`, overwriting the last
  -- typed character before `blink.cmp` sees `TextChangedI`. Re-trigger `blink.cmp`
  -- on forward-typed `[[` or `](` when note completion has an active context.
  local function record_line(buf)
    if buffers[buf] and api.nvim_buf_is_valid(buf) and api.nvim_get_current_buf() == buf then
      local row = api.nvim_win_get_cursor(0)[1] - 1
      local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
      prev_line_len[buf] = { row = row, len = #line }
    end
  end

  local function maybe_complete(buf)
    local state = buffers[buf]
    if not (state and state.ix and api.nvim_buf_is_valid(buf) and api.nvim_get_current_buf() == buf) then
      return
    end
    local cursor = api.nvim_win_get_cursor(0)
    local row, col = cursor[1] - 1, cursor[2]
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local prev = prev_line_len[buf]
    prev_line_len[buf] = { row = row, len = #line }
    if not prev or prev.row ~= row or #line <= prev.len or col < 2 then
      return
    end
    local pair = line:sub(col - 1, col)
    local profile = notes("flavor").get(state.flavor)
    if not ((pair == "[[" and profile.wikilinks) or pair == "](") then
      return
    end
    local blink = package.loaded["blink.cmp"]
    if not (blink and type(blink.show) == "function") then
      return
    end
    if not notes("complete").context(line, col, profile) then
      return
    end
    -- Run after blink.cmp's own TextChangedI listener so a stale buffer-word menu
    -- closes first; restrict to `lsp` so code fences never fall back to buffer words.
    vim.schedule(function()
      if api.nvim_buf_is_valid(buf) and api.nvim_get_current_buf() == buf then
        if not (type(blink.is_menu_visible) == "function" and blink.is_menu_visible()) then
          blink.show({ providers = { "lsp" } })
        end
      end
    end)
  end

  on({ "TextChanged", "TextChangedI" }, nil, function(buf)
    if buffers[buf] then
      reindex_soon(buf)
    end
  end)
  on("InsertEnter", nil, record_line)
  on("CursorMovedI", nil, function(buf)
    local prev = prev_line_len[buf]
    if prev and buffers[buf] and api.nvim_buf_is_valid(buf) and api.nvim_get_current_buf() == buf then
      local row = api.nvim_win_get_cursor(0)[1] - 1
      if row ~= prev.row then
        record_line(buf)
      end
    end
  end)
  on("TextChangedI", nil, maybe_complete)
  on("InsertLeave", nil, function(buf)
    prev_line_len[buf] = nil
  end)
  on("BufWritePost", nil, saved)
  on("BufFilePost", nil, function(buf)
    if buffers[buf] then
      forget_unsaved(buf)
      M.attach(buf)
    end
  end)
  on("BufUnload", nil, function(buf)
    if package.loaded["rustim.notes.lsp"] then
      notes("lsp").forget(buf)
    end
    forget_unsaved(buf)
  end)
  on("BufWipeout", nil, function(buf)
    if package.loaded["rustim.notes.lsp"] then
      notes("lsp").forget(buf)
    end
    buffers[buf], scheduled[buf], prev_line_len[buf] = nil, nil, nil
  end)
  -- Files may have changed outside the editor.
  on("FocusGained", nil, function()
    for _, entry in pairs(indexes) do
      if not entry.ix.partial then
        entry.ix:refresh(index_changed)
      end
    end
  end)

  api.nvim_create_user_command("Notes", function(args)
    local name = args.fargs[1] or "switcher"
    if not COMMANDS[name] then
      return notify("unknown command: " .. name)
    end
    COMMANDS[name](args.fargs[2])
  end, { nargs = "*", complete = complete_command, desc = "Markdown notes" })
  map_keys(GLOBAL_KEYS)

  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then
      M.attach(buf)
    end
  end
end

return M
