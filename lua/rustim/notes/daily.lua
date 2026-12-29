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

local function has_dot_component(rel)
  for part in rel:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then
      return true
    end
  end
  return false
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

local function resolve_template_file(root, real_root, rel, require_regular)
  if type(rel) ~= "string" or rel == "" or has_dot_component(rel) then
    return nil, "template path is not allowed"
  end
  local candidates = rel:sub(-3) == ".md" and { rel } or { rel .. ".md", rel }
  for _, cand in ipairs(candidates) do
    local p = vault.inside(root, cand)
    if p then
      local r = rel_under(real_root, p)
      -- Recheck after symlink resolution so a link cannot read into .obsidian or non-md files.
      if r and not has_dot_component(r) and r:sub(-3) == ".md" then
        local st = require_regular and uv.fs_lstat(p) or uv.fs_stat(p)
        if st and st.type == "file" then
          return p, nil
        end
      end
    end
  end
  return nil, "template not found: " .. rel
end

local function open_buffer(path)
  -- bufadd avoids ex command-line expansion of %, #, and backticks in note paths.
  local buf = vim.fn.bufadd(path)
  vim.bo[buf].buflisted = true
  vim.fn.bufload(buf)
  vim.api.nvim_set_current_buf(buf)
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
  if folder and has_dot_component(folder) then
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
  if has_dot_component(rel) then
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
    open_buffer(path)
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

  open_buffer(path)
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
    if not has_dot_component(rel) and rel:sub(-3) == ".md" then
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

  local folder = vault.obsidian_settings(root).templates.folder
  if not folder or folder == "" then
    notify("no templates folder configured in .obsidian/templates.json")
    return
  end
  if has_dot_component(folder) then
    notify("templates folder cannot contain hidden components: " .. folder, vim.log.levels.ERROR)
    return
  end

  local tdir = vault.inside(root, folder)
  local tdir_rel = tdir and rel_under(real_root, tdir) or nil
  if not tdir_rel or has_dot_component(tdir_rel) then
    notify("templates folder is not allowed: " .. folder, vim.log.levels.ERROR)
    return
  end
  local st = uv.fs_stat(tdir)
  if not st or st.type ~= "directory" then
    notify("templates folder does not exist: " .. folder)
    return
  end

  local items = list_templates(tdir)
  if #items == 0 then
    notify("no templates found in " .. folder)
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
    if type(choice) ~= "string" or choice == "" or has_dot_component(choice) or choice:sub(-3) ~= ".md" then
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

return M
