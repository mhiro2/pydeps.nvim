---Tree-sitter based TOML decoder for the uv settings pydeps reads.
local lock_value = require("pydeps.sources.lock_value")

local M = {}

local decode_value

---@param node TSNode
---@param text string
---@return string[]
local function key_path(node, text)
  if node:type() == "dotted_key" then
    local path = {}
    for child in node:iter_children() do
      if child:named() then
        vim.list_extend(path, key_path(child, text))
      end
    end
    return path
  end
  local raw = vim.treesitter.get_node_text(node, text)
  return { node:type() == "quoted_key" and lock_value.parse(raw) or raw }
end

---@param node TSNode
---@return TSNode? key
---@return TSNode? value
local function pair_nodes(node)
  local children = {}
  for child in node:iter_children() do
    if child:named() and child:type() ~= "comment" then
      children[#children + 1] = child
    end
  end
  return children[1], children[2]
end

---Table at `path`, created on the way. A path through an array of tables
---continues in its last element, and a path through a scalar yields nil.
---@param target table
---@param path string[]
---@return table?
local function descend(target, path)
  for _, key in ipairs(path) do
    target[key] = target[key] == nil and {} or target[key]
    target = target[key]
    if type(target) ~= "table" then
      return nil
    end
    if vim.islist(target) and #target > 0 then
      target = target[#target]
    end
  end
  return target
end

---@param target table
---@param node TSNode Node whose `pair` children are assigned
---@param text string
local function assign_pairs(target, node, text)
  for child in node:iter_children() do
    if child:type() == "pair" then
      local key_node, value_node = pair_nodes(child)
      if key_node and value_node then
        local path = key_path(key_node, text)
        local key = table.remove(path)
        local parent = descend(target, path)
        if parent then
          parent[key] = decode_value(value_node, text)
        end
      end
    end
  end
end

---@param node TSNode
---@param text string
---@return any
decode_value = function(node, text)
  local kind = node:type()
  if kind == "inline_table" then
    local result = {}
    assign_pairs(result, node, text)
    return result
  elseif kind == "array" then
    local result = {}
    for child in node:iter_children() do
      if child:named() and child:type() ~= "comment" then
        result[#result + 1] = decode_value(child, text)
      end
    end
    return result
  end
  local raw = vim.treesitter.get_node_text(node, text)
  if kind == "string" then
    return lock_value.parse(raw) or raw
  elseif kind == "boolean" then
    return raw == "true"
  end
  -- Numbers and dates are kept as written; no setting read here needs them.
  return raw
end

---Decode a document into nested tables, keeping what parses when it has errors.
---@param text string
---@return table
function M.decode(text)
  if not require("pydeps.treesitter.toml").is_available() then
    return {}
  end
  local tree = vim.treesitter.get_string_parser(text, "toml"):parse()[1]
  local result = {}
  if not tree then
    return result
  end
  assign_pairs(result, tree:root(), text)
  for node in tree:root():iter_children() do
    local kind = node:type()
    if kind == "table" or kind == "table_array_element" then
      local key_node = pair_nodes(node)
      local path = key_node and key_node:type() ~= "pair" and key_path(key_node, text) or {}
      local key = table.remove(path)
      local parent = key and descend(result, path)
      if parent then
        if kind == "table_array_element" then
          parent[key] = vim.islist(parent[key]) and parent[key] or {}
          table.insert(parent[key], {})
        end
        local target = descend(parent, { key })
        if target then
          assign_pairs(target, node, text)
        end
      end
    end
  end
  return result
end

return M
