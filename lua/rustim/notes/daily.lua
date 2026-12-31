-- Daily note creation/opening and template insertion for rustim notes.
local platform = require("config.platform")
local template = require("rustim.notes.template")
local text = require("rustim.notes.text")
local vault = require("rustim.notes.vault")

local uv = vim.uv
local M = {}

local DEFAULT_FORMAT = "YYYY-MM-DD"
local MAX_TEMPLATES = 20000

local function notify(msg, level)
  vim.notify("notes: " .. msg, level or vim.log.levels.WARN)
end

local function rel_under(real_root, path)
  local prefix = real_root:sub(-1) == "/" and real_root or (real_root .. "/")
  if not vim.startswith(path, prefix) then
    return nil
  end
  return path:sub(#prefix + 1)
end

local function resolve_root(ctx)
  local root = vault.configured().vault or (ctx and ctx.root)
  if type(root) ~= "string" or root == "" then
    return nil, "no vault configured or detected"
  end
  local real_root = vault.inside(root, ".")
  if not real_root then
    return nil, "vault root does not exist: " .. root
  end
  if vault.excluded_root(real_root) then
    return nil, "this folder is never used as a vault: " .. root
  end
  return root, real_root
end

local function target_time(offset)
  if offset == nil or offset == 0 then
    return os.time(), nil
  end
  if type(offset) ~= "number" or offset ~= offset or offset == math.huge or offset == -math.huge then
    return nil, "day offset must be a finite number"
  end
  -- Shift calendar day rather than adding 86400s so DST transitions keep the right date.
  local t = os.date("*t")
  t.day = t.day + math.floor(offset)
  -- Clear today's DST flag so mktime picks the right offset for the target date.
  t.isdst = nil
  local ok, when = pcall(os.time, t)
  if not ok or type(when) ~= "number" then
    return nil, "day offset out of range"
  end
  return when, nil
end

local function title_of_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  return (vim.fs.basename(path):gsub("%.md$", ""))
end

local function read_and_expand(tpath, title, when, trailing_nl)
  local lines, rerr = text.read(tpath)
  if not lines then
    return nil, rerr
  end
  local expanded, eerr = template.expand(table.concat(lines, "\n"), { title = title, time = when })
  if not expanded then
    return nil, eerr
  end
  -- text.read strips the final LF; restore one when writing a new standalone note.
  if trailing_nl and #lines > 0 then
    expanded = expanded .. "\n"
  end
  return expanded, nil
end

-- Looked at before realpath resolution, which would follow the link and hide it.
local function through_link(dir, rel)
  local path = dir
  for part in rel:gmatch("[^/]+") do
    path = path .. "/" .. part
    local st = uv.fs_lstat(path)
    if st and st.type == "link" then
      return true
    end
  end
  return false
end

local function resolve_template_file(root, real_root, rel, require_regular)
  if type(rel) ~= "string" or rel == "" or vault.has_dot_component(rel) then
    return nil, "template path is not allowed"
  end
  local candidates = rel:sub(-3) == ".md" and { rel } or { rel .. ".md", rel }
  for _, cand in ipairs(candidates) do
    local p = not (require_regular and through_link(real_root, cand)) and vault.inside(root, cand)
    if p then
      local r = rel_under(real_root, p)
      -- Recheck after symlink resolution so a link cannot read into .obsidian or non-md files.
      if r and not vault.has_dot_component(r) and r:sub(-3) == ".md" then
        local st = uv.fs_stat(p)
        if st and st.type == "file" then
          return p, nil
        end
      end
    end
  end
  return nil, "template not found: " .. rel
end

--- Open (or create if missing) the daily note for today plus `offset` days.
--- Uses configured().vault or ctx.root, and daily-notes.json from .obsidian/.
---@param ctx? table
---@param offset? integer
---@return string|nil path, string|nil err
function M.open(ctx, offset)
  local root, real_root = resolve_root(ctx)
  if not root then
    notify(real_root)
    return nil, real_root
  end

  local when, terr = target_time(offset)
  if not when then
    notify(terr, vim.log.levels.ERROR)
    return nil, terr
  end

  local cfg = vault.obsidian_settings(root).daily
  local folder = cfg.folder
  if folder and vault.has_dot_component(folder) then
    local err = "daily notes folder cannot contain hidden components: " .. folder
    notify(err, vim.log.levels.ERROR)
    return nil, err
  end

  local fmt = cfg.format or DEFAULT_FORMAT
  local formatted, derr = template.date(fmt, when)
  if not formatted then
    notify("invalid daily note format: " .. tostring(derr), vim.log.levels.ERROR)
    return nil, derr
  end

  local rel = (folder and (folder .. "/") or "") .. formatted .. ".md"
  -- Stricter than vault.writable: a vault setting must not place notes in `.github/`.
  if vault.has_dot_component(rel) then
    local err = "daily note path cannot contain hidden components: " .. rel
    notify(err, vim.log.levels.ERROR)
    return nil, err
  end
  local path, werr = vault.writable(root, rel)
  if not path then
    notify("cannot open daily note: " .. tostring(werr), vim.log.levels.ERROR)
    return nil, werr
  end

  local st = uv.fs_stat(path)
  if st then
    if st.type ~= "file" then
      local err = "daily note path is not a regular file: " .. rel
      notify(err, vim.log.levels.ERROR)
      return nil, err
    end
    vault.show(path)
    return path, nil
  end

  local content = ""
  if cfg.template then
    local tpath, rerr = resolve_template_file(root, real_root, cfg.template, false)
    if not tpath then
      notify(rerr, vim.log.levels.ERROR)
      return nil, rerr
    end
    local expanded, eerr = read_and_expand(tpath, title_of_path(path), when, true)
    if not expanded then
      notify("cannot expand daily note template: " .. tostring(eerr), vim.log.levels.ERROR)
      return nil, eerr
    end
    content = expanded
  end

  local ok, cerr = vault.write_new(root, rel, content)
  if not ok then
    -- Another writer may have created the note after our stat; never overwrite it.
    local after = uv.fs_stat(path)
    if not (after and after.type == "file") then
      notify("cannot create daily note: " .. tostring(cerr), vim.log.levels.ERROR)
      return nil, cerr
    end
  end

  vault.show(path)
  return path, nil
end

local function list_templates(tdir)
  local items = {}
  local opts = {
    depth = math.huge,
    follow = false,
    -- vim.fs.dir expects skip to return true to descend, false to skip.
    skip = function(dir_name)
      return vim.fs.basename(dir_name):sub(1, 1) ~= "."
    end,
  }
  for name, _ in vim.fs.dir(tdir, opts) do
    if #items >= MAX_TEMPLATES then
      break
    end
    local rel = platform.is_win and name:gsub("\\", "/") or name
    if not vault.has_dot_component(rel) and rel:sub(-3) == ".md" then
      -- lstat guarantees symlinks are never listed regardless of dirent support.
      local lst = uv.fs_lstat(tdir .. "/" .. rel)
      if lst and lst.type == "file" then
        items[#items + 1] = rel
      end
    end
  end
  table.sort(items)
  return items
end

local function resolve_templates_dir(root, real_root)
  local folder = vault.obsidian_settings(root).templates.folder
  if not folder or folder == "" then
    return nil, nil, "no templates folder configured in .obsidian/templates.json"
  end
  if vault.has_dot_component(folder) then
    return nil, nil, "templates folder cannot contain hidden components: " .. folder
  end

  local tdir = vault.inside(root, folder)
  local tdir_rel = tdir and rel_under(real_root, tdir) or nil
  if not tdir_rel or vault.has_dot_component(tdir_rel) then
    return nil, nil, "templates folder is not allowed: " .. folder
  end
  local st = uv.fs_stat(tdir)
  if not st or st.type ~= "directory" then
    return nil, nil, "templates folder does not exist: " .. folder
  end
  return tdir, tdir_rel, nil
end

local function normalize_folder(val)
  if type(val) ~= "string" then
    return ""
  end
  if platform.is_win then
    val = val:gsub("\\", "/")
  end
  val = val:match("^%s*(.-)%s*$")
  val = val:gsub("^/+", ""):gsub("/+$", "")
  return val
end

local function validate_note_title(raw)
  if type(raw) ~= "string" then
    return nil, "note title is required"
  end
  local title = raw:match("^%s*(.-)%s*$")
  title = title:gsub("%.md$", "")
  title = title:match("^%s*(.-)%s*$")
  if title == "" then
    return nil, "note title cannot be empty"
  end
  if title:find("[/\\%z\1-\31\127]") then
    return nil, "note title contains invalid characters"
  end
  if title == "." or title == ".." or title:sub(1, 1) == "." then
    return nil, "note title cannot start with '.'"
  end
  return title, nil
end

local function dir_rel_of_path(real_root, path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local real_path = vault.inside(real_root, path) or path
  local rel = rel_under(real_root, real_path)
  if not rel then
    return nil
  end
  local dir = vim.fs.dirname(rel)
  if not dir or dir == "." or dir == "" then
    return ""
  end
  return dir
end

--- Pick a Markdown file from the configured templates folder with vim.ui.select,
--- expand its placeholders, and insert it at the cursor of the target buffer.
---@param ctx? table
function M.insert_template(ctx)
  local root, real_root = resolve_root(ctx)
  if not root then
    notify(real_root)
    return
  end

  local buf = (ctx and ctx.buf) or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].modifiable then
    notify("target buffer is not modifiable")
    return
  end

  local tdir, tdir_rel, terr = resolve_templates_dir(root, real_root)
  if not tdir then
    local level = (terr:find("cannot contain", 1, true) or terr:find("not allowed", 1, true))
      and vim.log.levels.ERROR
      or vim.log.levels.WARN
    notify(terr, level)
    return
  end

  local items = list_templates(tdir)
  if #items == 0 then
    notify("no templates found in " .. tdir_rel)
    return
  end

  local win = (buf == vim.api.nvim_get_current_buf())
    and vim.api.nvim_get_current_win()
    or vim.fn.bufwinid(buf)
  local saved_cursor = (win ~= -1 and vim.api.nvim_win_is_valid(win))
    and vim.api.nvim_win_get_cursor(win)
    or { 1, 0 }
  local title = title_of_path((ctx and ctx.path) or vault.local_path(buf))

  vim.ui.select(items, { prompt = "Insert template:" }, function(choice)
    if choice == nil then
      return
    end
    if type(choice) ~= "string" or choice == "" or vault.has_dot_component(choice) or choice:sub(-3) ~= ".md" then
      notify("invalid template selection", vim.log.levels.ERROR)
      return
    end

    local tpath, rerr = resolve_template_file(root, real_root, tdir_rel .. "/" .. choice, true)
    if not tpath then
      notify(rerr, vim.log.levels.ERROR)
      return
    end

    local expanded, eerr = read_and_expand(tpath, title, os.time(), false)
    if not expanded then
      notify("cannot expand template: " .. tostring(eerr), vim.log.levels.ERROR)
      return
    end

    if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].modifiable then
      notify("target buffer is no longer modifiable")
      return
    end

    local cursor = saved_cursor
    if win ~= -1 and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      cursor = vim.api.nvim_win_get_cursor(win)
    end
    local count = vim.api.nvim_buf_line_count(buf)
    local row = math.max(0, math.min(cursor[1] - 1, count - 1))
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local col = math.max(0, math.min(cursor[2], #line))
    local lines = vim.split(expanded, "\n", { plain = true })
    vim.api.nvim_buf_set_text(buf, row, col, row, col, lines)
  end)
end

--- Pick a template, choose a target folder (defaulting to template frontmatter
--- `target_folder`, `.obsidian/app.json` newFileFolderPath, or current note's
--- folder), prompt for a title, create the new note exclusively, and open it.
---@param ctx? table
---@param opts? { folder?: string }
function M.new_from_template(ctx, opts)
  local root, real_root = resolve_root(ctx)
  if not root then
    notify(real_root)
    return
  end

  local tdir, tdir_rel, terr = resolve_templates_dir(root, real_root)
  if not tdir then
    local level = (terr:find("cannot contain", 1, true) or terr:find("not allowed", 1, true))
      and vim.log.levels.ERROR
      or vim.log.levels.WARN
    notify(terr, level)
    return
  end

  local items = list_templates(tdir)
  if #items == 0 then
    notify("no templates found in " .. tdir_rel)
    return
  end

  local cfg = vault.obsidian_settings(root)
  local current_dir = dir_rel_of_path(real_root, ctx and ctx.path)

  local function create_in(folder_input, meta, cleaned)
    local folder = normalize_folder(folder_input)
    local default_title = meta.prefix or ""
    vim.ui.input({ prompt = "Note title: ", default = default_title }, function(raw_title)
      if raw_title == nil then
        return
      end
      local title, title_err = validate_note_title(raw_title)
      if not title then
        notify(title_err, vim.log.levels.ERROR)
        return
      end

      local rel = (folder ~= "" and (folder .. "/") or "") .. title .. ".md"
      if vault.has_dot_component(rel) then
        notify("target path cannot contain hidden components: " .. rel, vim.log.levels.ERROR)
        return
      end

      local path, werr = vault.writable(root, rel)
      if not path then
        notify("target path is not allowed: " .. tostring(werr or rel), vim.log.levels.ERROR)
        return
      end

      local existing = uv.fs_stat(path)
      if existing then
        notify("note already exists: " .. rel, vim.log.levels.ERROR)
        return
      end

      local expanded, eerr = template.expand(cleaned, { title = title, time = os.time() })
      if not expanded then
        notify("cannot expand template: " .. tostring(eerr), vim.log.levels.ERROR)
        return
      end
      if expanded ~= "" and expanded:sub(-1) ~= "\n" then
        expanded = expanded .. "\n"
      end

      local ok, cerr = vault.write_new(root, rel, expanded)
      if not ok then
        local after = uv.fs_stat(path)
        if after then
          notify("note already exists: " .. rel, vim.log.levels.ERROR)
        else
          notify("cannot create note: " .. tostring(cerr), vim.log.levels.ERROR)
        end
        return
      end

      vault.show(path)
    end)
  end

  vim.ui.select(items, { prompt = "New note from template:" }, function(choice)
    if choice == nil then
      return
    end
    if type(choice) ~= "string" or choice == "" or vault.has_dot_component(choice) or choice:sub(-3) ~= ".md" then
      notify("invalid template selection", vim.log.levels.ERROR)
      return
    end

    local tpath, rerr = resolve_template_file(root, real_root, tdir_rel .. "/" .. choice, true)
    if not tpath then
      notify(rerr, vim.log.levels.ERROR)
      return
    end

    local lines, read_err = text.read(tpath)
    if not lines then
      notify("cannot read template: " .. tostring(read_err), vim.log.levels.ERROR)
      return
    end

    local meta, cleaned = template.extract_target(table.concat(lines, "\n"))
    if opts and opts.folder ~= nil then
      create_in(opts.folder, meta, cleaned)
      return
    end

    local default_folder = meta.folder or cfg.new_file_folder or current_dir or ""
    vim.ui.input({ prompt = "Folder (empty = vault root): ", default = default_folder }, function(folder_choice)
      if folder_choice == nil then
        return
      end
      create_in(folder_choice, meta, cleaned)
    end)
  end)
end

return M
