local context = require("reviewbuddy.context")

local M = {}

---@param selection table
---@param opts? { target_cwd?: string }
---@return string
local function file_path(selection, opts)
  local full_path
  if selection.absolute_path and selection.absolute_path ~= "" then
    full_path = selection.absolute_path
  elseif selection.path and vim.startswith(selection.path, "/") then
    full_path = selection.path
  elseif selection.repo_root and selection.repo_root ~= "" and selection.path and selection.path ~= "" then
    full_path = selection.repo_root:gsub("/+$", "") .. "/" .. selection.path
  else
    full_path = selection.path or ""
  end

  local target_cwd = opts and opts.target_cwd
  if
    type(target_cwd) == "string"
    and target_cwd ~= ""
    and target_cwd:gsub("/+$", "") ~= ""
    and vim.startswith(full_path, "/")
  then
    local rel = context.relative_path(full_path, target_cwd)
    if rel and rel ~= "." then
      return rel
    end
  end
  return full_path
end

---@param selection table
---@return string
local function line_range(selection)
  if selection.end_line and selection.end_line ~= selection.start_line then
    return selection.start_line .. "-" .. selection.end_line
  end
  return tostring(selection.start_line)
end

---@param selection table
---@param opts? { target_cwd?: string }
---@return string
local function location(selection, opts)
  return file_path(selection, opts) .. ":" .. line_range(selection)
end

---@param text string
---@return string
local function markdown_fence(text)
  local longest = 0
  for run in (text or ""):gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return string.rep("`", math.max(3, longest + 1))
end

---@param selection table
---@return string
local function fence_language(selection)
  local filetype = selection.filetype or "unknown"
  return filetype ~= "unknown" and filetype:match("^[%w_+%-]+$") and filetype or ""
end

---@param selection table
---@param comment string
---@param opts? { target_cwd?: string }
---@return string
local function project_review_prompt(selection, comment, opts)
  local text = selection.text or ""
  local fence = markdown_fence(text)
  local language = fence_language(selection)
  local path = file_path(selection, opts)
  local parts = {
    "Code context from Neovim",
    selection.selection_kind == "file" and ("File: " .. path) or ("File: " .. path .. ":" .. line_range(selection)),
  }
  if selection.selection_kind == "file" then
    vim.list_extend(parts, {
      "",
      "Comment:",
      comment,
    })
    return table.concat(parts, "\n")
  end
  vim.list_extend(parts, {
    "",
    "Selected code:",
    fence .. language,
    text,
    fence,
    "",
    "Comment:",
    comment,
  })
  return table.concat(parts, "\n")
end

---@param selection table
---@param comment string
---@return string
local function image_review_prompt(selection, comment)
  return table.concat({
    "Device screenshot from Neovim",
    "Platform: " .. (selection.platform or "unknown"),
    "Device: " .. (selection.device or "unknown"),
    "Image file: " .. selection.absolute_path,
    "Open and inspect this PNG with your image/file tool.",
    "",
    "Comment:",
    comment,
  }, "\n")
end

---@param selection table
---@param comment string
---@param opts? { target_cwd?: string }
---@return string
local function changed_review_prompt(selection, comment, opts)
  local change = selection.change
  local text = selection.text or ""
  local fence = markdown_fence(text)
  local language = fence_language(selection)
  local side = change.side or "current"
  local file_header = "File: " .. location(selection, opts)
  if change.deleted then
    file_header = file_header .. " (deleted; before-side lines)"
  elseif side == "before" then
    file_header = file_header .. " (before-side lines)"
  end
  local code_header = side == "before" and "Selected before code:" or "Selected current code:"
  local parts = {
    "Review comment from Neovim",
    file_header,
    "Branch: " .. (selection.branch or "unknown"),
    "Revision: " .. (selection.revision or "unknown"),
    "",
    code_header,
    fence .. language,
    text,
    fence,
    "",
    "Relevant before/current change:",
  }
  if change.patch then
    local patch_fence = markdown_fence(change.patch)
    vim.list_extend(parts, {
      patch_fence .. "diff",
      change.patch,
      patch_fence,
    })
  else
    local fallback_note = side == "before" and "No changed hunk overlaps the selected before lines."
      or "No changed hunk overlaps the selected current lines."
    parts[#parts + 1] = change.note or fallback_note
  end
  vim.list_extend(parts, {
    "",
    "Comment:",
    comment,
  })
  return table.concat(parts, "\n")
end

---@param selection table
---@param comment string
---@param opts? { target_cwd?: string }
---@return string
function M.review_prompt(selection, comment, opts)
  if selection.change then
    return changed_review_prompt(selection, comment, opts)
  end
  if selection.context_kind == "project" then
    return project_review_prompt(selection, comment, opts)
  end
  if selection.context_kind == "image" then
    return image_review_prompt(selection, comment)
  end
  local text = selection.text or ""
  local fence = markdown_fence(text)
  local language = fence_language(selection)
  return table.concat({
    "Review comment from Neovim",
    "File: " .. location(selection, opts),
    "Branch: " .. (selection.branch or "unknown"),
    "Revision: " .. (selection.revision or "unknown"),
    "",
    "Selected code:",
    fence .. language,
    text,
    fence,
    "",
    "Comment:",
    comment,
  }, "\n")
end

---@param items table[]
---@param opts? { target_cwd?: string }
---@return string
function M.queue_prompt(items, opts)
  local parts = { string.format("Queued review comments from Neovim (%d)", #items) }
  for index, item in ipairs(items) do
    parts[#parts + 1] = ""
    parts[#parts + 1] = "## Review " .. index
    parts[#parts + 1] = M.review_prompt(item.selection, item.comment, opts)
  end
  return table.concat(parts, "\n")
end

---@param agent table
---@param prompt string
---@param callback fun(ok: boolean, err: string|nil)
local function send_prompt(agent, prompt, callback)
  local target = agent.agent_id or agent.pane_id or agent.name
  if not target then
    callback(false, "Herdr agent has no target ID")
    return
  end
  vim.system({ "herdr", "agent", "prompt", target, prompt }, { text = true }, function(result)
    vim.schedule(function()
      if result.code == 0 then
        callback(true, nil)
        return
      end
      local message = vim.trim(result.stderr ~= "" and result.stderr or result.stdout)
      callback(false, message ~= "" and message or "Herdr rejected the review comment")
    end)
  end)
end

---@param agent table
---@param selection table
---@param comment string
---@param callback fun(ok: boolean, err: string|nil)
function M.send_review(agent, selection, comment, callback)
  send_prompt(agent, M.review_prompt(selection, comment, { target_cwd = agent.foreground_cwd or agent.cwd }), callback)
end

---@param agent table
---@param items table[]
---@param callback fun(ok: boolean, err: string|nil)
function M.send_queue(agent, items, callback)
  send_prompt(agent, M.queue_prompt(items, { target_cwd = agent.foreground_cwd or agent.cwd }), callback)
end

return M
