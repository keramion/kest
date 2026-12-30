-- Telescope pickers for rustim notes with pure entry-list builders kept separate.
-- Telescope and popup_help are loaded inside picker functions so tests can exercise
-- the data layer without UI plugins installed.
local fsops = require("config.fsops")
local resolve = require("rustim.notes.resolve")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local M = {}

local HELP = {
  switcher = {
    title = "Notes",
    entries = {
      { key = "<CR>", desc = "Open note / create if no match", mode = { "i", "n" } },
      { key = "<A-c>", desc = "Create note from prompt", mode = { "i", "n" } },
    },
  },
  backlinks = {
    title = "Backlinks",
    entries = {
      { key = "<CR>", desc = "Open link location", mode = { "i", "n" } },
    },
  },
  tags = {
    title = "Tags",
    entries = {
      { key = "<CR>", desc = "Show notes with tag", mode = { "i", "n" } },
    },
  },
  tag_notes = {
    title = "Notes with Tag",
    entries = {
      { key = "<CR>", desc = "Open tag location", mode = { "i", "n" } },
    },
  },
  properties = {
    title = "Properties",
    entries = {
      { key = "<CR>", desc = "Show notes with property", mode = { "i", "n" } },
    },
  },
  property_notes = {
    title = "Notes with Property",
    entries = {
      { key = "<CR>", desc = "Open note", mode = { "i", "n" } },
    },
  },
  search = {
    title = "Search Notes",
    entries = {
      { key = "<CR>", desc = "Open match", mode = { "i", "n" } },
    },
  },
}

local function notify(msg, level)
  vim.notify("notes: " .. msg, level or vim.log.levels.WARN)
end

local function sorted_doc_rels(ix)
  local rels = {}
  if not ix or not ix.docs then
    return rels
  end
  for rel in pairs(ix.docs) do
    rels[#rels + 1] = rel
  end
  table.sort(rels)
  return rels
end

local function note_title(rel)
  local base = vim.fs.basename(rel)
  return base:sub(-3) == ".md" and base:sub(1, -4) or base
end

local function copy_list(list)
  local out = {}
  if type(list) == "table" then
    for i, item in ipairs(list) do
      out[i] = item
    end
  end
  return out
end

--- Build sorted note entries from the index without touching disk.
---@param ix table|nil
---@return { rel: string, title: string, aliases: string[] }[]
function M.note_entries(ix)
  local out = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    local doc = ix.docs[rel]
    out[#out + 1] = {
      rel = rel,
      title = note_title(rel),
      aliases = copy_list(doc and doc.props and doc.props.aliases),
    }
  end
  return out
end

--- Validate a typed switcher name and ensure it ends with `.md`.
--- Hidden-path and symlink confinement checks stay owned by `vault.writable`.
---@param input string|nil
---@return string|nil rel, string|nil err
function M.target_rel(input)
  local clean, err = fsops.validate_name(input)
  if not clean then
    return nil, err
  end
  if clean:sub(-3) ~= ".md" then
    clean = clean .. ".md"
  end
  return clean, nil
end

--- Create a new empty note under `root`, refusing overwrites and unsafe paths.
---@param root string
---@param raw_name string|nil
---@return string|nil rel, string|nil err
function M.create_note(root, raw_name)
  local rel, err = M.target_rel(raw_name)
  if not rel then
    return nil, err
  end
  local ok, werr = vault.write_new(root, rel, "")
  if not ok then
    return nil, werr
  end
  return rel, nil
end

--- Return sorted 0-based backlinks to `rel`, delegating resolution to `resolve`.
---@param ix table|nil
---@param rel string|nil
---@return { rel: string, line: integer, col: integer, end_col: integer }[]
function M.backlink_entries(ix, rel)
  return resolve.backlinks(ix, rel)
end

--- Aggregate tags across the index, counting unique notes per Unicode-folded tag.
---@param ix table|nil
---@return { name: string, count: integer }[]
function M.tag_entries(ix)
  local by_key = {}
  local out = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    local seen_in_doc = {}
    for _, tag in ipairs(ix.docs[rel].tags or {}) do
      local key = text.fold(tag.name)
      if not seen_in_doc[key] then
        seen_in_doc[key] = true
        local entry = by_key[key]
        if not entry then
          entry = { name = tag.name, count = 0 }
          by_key[key] = entry
          out[#out + 1] = entry
        end
        entry.count = entry.count + 1
      end
    end
  end
  table.sort(out, function(a, b)
    local af, bf = text.fold(a.name), text.fold(b.name)
    if af ~= bf then
      return af < bf
    end
    return a.name < b.name
  end)
  return out
end

--- List notes containing `tag` (Unicode case-insensitive), with the 0-based span
--- of its first occurrence in each note.
---@param ix table|nil
---@param tag string|nil
---@return { rel: string, line: integer, col: integer, end_col: integer }[]
function M.tag_note_entries(ix, tag)
  local out = {}
  if not ix or type(tag) ~= "string" or tag == "" then
    return out
  end
  local wanted = text.fold(tag)
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    for _, item in ipairs(ix.docs[rel].tags or {}) do
      if text.fold(item.name) == wanted then
        out[#out + 1] = {
          rel = rel,
          line = item.line,
          col = item.col,
          end_col = item.end_col,
        }
        break
      end
    end
  end
  return out
end

--- Aggregate frontmatter property keys across the index.
---@param ix table|nil
---@return { key: string, count: integer }[]
function M.property_entries(ix)
  local counts = {}
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    for key in pairs(ix.docs[rel].props or {}) do
      counts[key] = (counts[key] or 0) + 1
    end
  end
  local out = {}
  for key, count in pairs(counts) do
    out[#out + 1] = { key = key, count = count }
  end
  table.sort(out, function(a, b)
    local af, bf = text.fold(a.key), text.fold(b.key)
    if af ~= bf then
      return af < bf
    end
    return a.key < b.key
  end)
  return out
end

local function format_prop_value(value)
  if type(value) == "table" then
    return table.concat(value, ", ")
  end
  return tostring(value)
end

--- List notes declaring frontmatter property `key` with formatted display values.
---@param ix table|nil
---@param key string|nil
---@return { rel: string, value: string }[]
function M.property_note_entries(ix, key)
  local out = {}
  if not ix or type(key) ~= "string" or key == "" then
    return out
  end
  for _, rel in ipairs(sorted_doc_rels(ix)) do
    local props = ix.docs[rel].props
    if props and props[key] ~= nil then
      out[#out + 1] = {
        rel = rel,
        value = format_prop_value(props[key]),
      }
    end
  end
  return out
end

--- Build options for `telescope.builtin.live_grep`, refusing missing or partial vault roots.
---@param ctx table|nil
---@return { cwd: string, additional_args: string[] }|nil
function M.search_opts(ctx)
  if not ctx or (ctx.ix and ctx.ix.partial) then
    return nil
  end
  local root = ctx.root and vault.inside(ctx.root, ".")
  if not root then
    return nil
  end
  return {
    cwd = root,
    additional_args = vault.rg_filters(),
  }
end

local function load_telescope()
  local ok_p, pickers = pcall(require, "telescope.pickers")
  local ok_f, finders = pcall(require, "telescope.finders")
  local ok_c, conf = pcall(require, "telescope.config")
  local ok_a, actions = pcall(require, "telescope.actions")
  local ok_s, action_state = pcall(require, "telescope.actions.state")
  if not (ok_p and ok_f and ok_c and ok_a and ok_s) then
    notify("Telescope is not available")
    return nil
  end
  return {
    pickers = pickers,
    finders = finders,
    conf = conf.values,
    actions = actions,
    action_state = action_state,
  }
end

local function attach_help(prompt_bufnr, map, spec)
  require("config.popup_help").attach(prompt_bufnr, map, spec)
end

local function open_note(root, rel, line, col)
  local path = vault.inside(root, rel)
  if not path then
    notify("cannot open " .. tostring(rel))
    return false
  end
  -- bufadd avoids ex command-line expansion of %, #, and backticks in note paths.
  local buf = vim.fn.bufadd(path)
  vim.bo[buf].buflisted = true
  vim.fn.bufload(buf)
  vim.api.nvim_set_current_buf(buf)
  if line ~= nil then
    local count = vim.api.nvim_buf_line_count(buf)
    local row = math.max(1, math.min(line + 1, count))
    local line_text = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    local byte_col = col and math.max(0, math.min(col, #line_text)) or 0
    pcall(vim.api.nvim_win_set_cursor, 0, { row, byte_col })
  end
  return true
end

M.open_note = open_note

local function require_context(ctx, need_rel)
  if not ctx or not ctx.ix then
    notify("notes index is not ready")
    return nil
  end
  local root = ctx.root and vault.inside(ctx.root, ".")
  if not root then
    notify("no valid vault root")
    return nil
  end
  if need_rel and (type(ctx.rel) ~= "string" or ctx.rel == "") then
    notify("current buffer is not a note in the vault")
    return nil
  end
  return root
end

local function create_and_open(ctx, root, raw_name, prompt_bufnr, actions)
  local rel, err = M.create_note(root, raw_name)
  if not rel then
    notify("cannot create note: " .. tostring(err))
    return
  end
  actions.close(prompt_bufnr)
  if ctx.ix and ctx.ix.reload then
    ctx.ix:reload(rel)
  end
  if ctx.changed then
    ctx.changed()
  end
  open_note(root, rel)
end

local function pick_located_entries(t, root, title, entries, show_col, help_spec)
  t.pickers.new({}, {
    prompt_title = title .. "  (<C-/> keys)",
    finder = t.finders.new_table({
      results = entries,
      entry_maker = function(item)
        local display = show_col
          and string.format("%s:%d:%d", item.rel, item.line + 1, item.col + 1)
          or string.format("%s:%d", item.rel, item.line + 1)
        return {
          value = item,
          display = display,
          ordinal = display,
          filename = vault.inside(root, item.rel),
          -- Telescope previewers expect 1-based lnum and col; entry data stays 0-based.
          lnum = item.line + 1,
          col = item.col + 1,
        }
      end,
    }),
    sorter = t.conf.generic_sorter({}),
    previewer = t.conf.grep_previewer({}),
    attach_mappings = function(prompt_bufnr, map)
      t.actions.select_default:replace(function()
        local sel = t.action_state.get_selected_entry()
        t.actions.close(prompt_bufnr)
        if sel and sel.value then
          open_note(root, sel.value.rel, sel.value.line, sel.value.col)
        end
      end)
      attach_help(prompt_bufnr, map, help_spec)
      return true
    end,
  }):find()
end

--- Open the note switcher; creates a note via `write_new` when nothing matches or on Alt-c.
---@param ctx table
function M.switcher(ctx)
  local root = require_context(ctx, false)
  if not root then
    return
  end
  local t = load_telescope()
  if not t then
    return
  end

  local entries = M.note_entries(ctx.ix)
  t.pickers.new({}, {
    prompt_title = "Notes  (<C-/> keys)",
    finder = t.finders.new_table({
      results = entries,
      entry_maker = function(item)
        local alias_text = #item.aliases > 0 and table.concat(item.aliases, ", ") or nil
        local display = alias_text and string.format("%s  (%s)", item.rel, alias_text) or item.rel
        local ordinal = alias_text and (item.rel .. " " .. alias_text) or item.rel
        return {
          value = item,
          display = display,
          ordinal = ordinal,
          filename = vault.inside(root, item.rel),
        }
      end,
    }),
    sorter = t.conf.generic_sorter({}),
    previewer = t.conf.file_previewer({}),
    attach_mappings = function(prompt_bufnr, map)
      t.actions.select_default:replace(function()
        local sel = t.action_state.get_selected_entry()
        if sel and sel.value then
          t.actions.close(prompt_bufnr)
          open_note(root, sel.value.rel)
          return
        end
        create_and_open(ctx, root, t.action_state.get_current_line(), prompt_bufnr, t.actions)
      end)
      map({ "i", "n" }, "<A-c>", function()
        create_and_open(ctx, root, t.action_state.get_current_line(), prompt_bufnr, t.actions)
      end)
      attach_help(prompt_bufnr, map, HELP.switcher)
      return true
    end,
  }):find()
end

--- Open a picker of backlinks pointing to the current note.
---@param ctx table
function M.backlinks(ctx)
  local root = require_context(ctx, true)
  if not root then
    return
  end
  local entries = M.backlink_entries(ctx.ix, ctx.rel)
  if #entries == 0 then
    notify("no backlinks for " .. ctx.rel, vim.log.levels.INFO)
    return
  end
  local t = load_telescope()
  if not t then
    return
  end
  pick_located_entries(t, root, "Backlinks: " .. ctx.rel, entries, true, HELP.backlinks)
end

--- Open a picker of tags, then a picker of notes containing the chosen tag.
---@param ctx table
function M.tags(ctx)
  local root = require_context(ctx, false)
  if not root then
    return
  end
  local entries = M.tag_entries(ctx.ix)
  if #entries == 0 then
    notify("no tags found", vim.log.levels.INFO)
    return
  end
  local t = load_telescope()
  if not t then
    return
  end

  t.pickers.new({}, {
    prompt_title = "Tags  (<C-/> keys)",
    finder = t.finders.new_table({
      results = entries,
      entry_maker = function(item)
        return {
          value = item,
          display = string.format("#%s (%d)", item.name, item.count),
          ordinal = item.name,
        }
      end,
    }),
    sorter = t.conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      t.actions.select_default:replace(function()
        local sel = t.action_state.get_selected_entry()
        t.actions.close(prompt_bufnr)
        if not sel or not sel.value then
          return
        end
        local notes = M.tag_note_entries(ctx.ix, sel.value.name)
        if #notes == 0 then
          notify("no notes found for #" .. sel.value.name, vim.log.levels.INFO)
          return
        end
        pick_located_entries(t, root, "Tag #" .. sel.value.name, notes, false, HELP.tag_notes)
      end)
      attach_help(prompt_bufnr, map, HELP.tags)
      return true
    end,
  }):find()
end

--- Open a picker of frontmatter property keys, then notes declaring the chosen key.
---@param ctx table
function M.properties(ctx)
  local root = require_context(ctx, false)
  if not root then
    return
  end
  local entries = M.property_entries(ctx.ix)
  if #entries == 0 then
    notify("no properties found", vim.log.levels.INFO)
    return
  end
  local t = load_telescope()
  if not t then
    return
  end

  t.pickers.new({}, {
    prompt_title = "Properties  (<C-/> keys)",
    finder = t.finders.new_table({
      results = entries,
      entry_maker = function(item)
        return {
          value = item,
          display = string.format("%s (%d)", item.key, item.count),
          ordinal = item.key,
        }
      end,
    }),
    sorter = t.conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      t.actions.select_default:replace(function()
        local sel = t.action_state.get_selected_entry()
        t.actions.close(prompt_bufnr)
        if not sel or not sel.value then
          return
        end
        local notes = M.property_note_entries(ctx.ix, sel.value.key)
        if #notes == 0 then
          notify("no notes found for property " .. sel.value.key, vim.log.levels.INFO)
          return
        end
        t.pickers.new({}, {
          prompt_title = "Property " .. sel.value.key .. "  (<C-/> keys)",
          finder = t.finders.new_table({
            results = notes,
            entry_maker = function(item)
              local display = item.value ~= "" and string.format("%s: %s", item.rel, item.value) or item.rel
              return {
                value = item,
                display = display,
                ordinal = display,
                filename = vault.inside(root, item.rel),
              }
            end,
          }),
          sorter = t.conf.generic_sorter({}),
          previewer = t.conf.file_previewer({}),
          attach_mappings = function(note_bufnr, note_map)
            t.actions.select_default:replace(function()
              local note_sel = t.action_state.get_selected_entry()
              t.actions.close(note_bufnr)
              if note_sel and note_sel.value then
                open_note(root, note_sel.value.rel)
              end
            end)
            attach_help(note_bufnr, note_map, HELP.property_notes)
            return true
          end,
        }):find()
      end)
      attach_help(prompt_bufnr, map, HELP.properties)
      return true
    end,
  }):find()
end

--- Run Telescope `live_grep` scoped to the vault root with `--no-config`.
---@param ctx table
function M.search(ctx)
  if ctx and ctx.ix and ctx.ix.partial then
    notify("needs a vault (open a note inside a vault or set RUSTIM_NOTES_VAULT)")
    return
  end
  local opts = M.search_opts(ctx)
  if not opts then
    notify("no valid vault root")
    return
  end
  local ok, builtin = pcall(require, "telescope.builtin")
  if not ok then
    notify("Telescope is not available")
    return
  end
  opts.prompt_title = "Search Notes  (<C-/> keys)"
  opts.attach_mappings = function(prompt_bufnr, map)
    attach_help(prompt_bufnr, map, HELP.search)
    return true
  end
  builtin.live_grep(opts)
end

return M
