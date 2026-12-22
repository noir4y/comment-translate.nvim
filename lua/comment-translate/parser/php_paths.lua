local max_paths = 16

local loops =
  { do_statement = true, for_statement = true, foreach_statement = true, while_statement = true }
local sequences = {
  program = true,
  text_interpolation = true,
  compound_statement = true,
  colon_block = true,
  switch_statement = true,
  parenthesized_expression = true,
}
local inert = {
  php_tag = true,
  comment = true,
  variable_name = true,
  integer = true,
  boolean = true,
}
local alternatives = {
  else_if_clause = true,
  else_clause = true,
  case_statement = true,
  default_statement = true,
}

local function before(row, col, other_row, other_col)
  return row < other_row or (row == other_row and col < other_col)
end

-- The PHP grammar can place text directly beside a branch body, or inside
-- it. Split at the next branch label, regardless of the text's immediate parent.
local function collect(root, target, ranges)
  local index, boundaries, scopes, jumps = 1, {}, {}, 0
  local function collect_jump(node, sequence, optional)
    local destinations = {}
    local implicit_level = node:named_child_count() == 0
    for i = #scopes, 1, -1 do
      local scope = scopes[i]
      table.insert(destinations, scope.exits)
      if node:type() == 'continue_statement' and scope.loop and index > scope.start then
        scope.repeated_prefix = true
      end
      if implicit_level then
        break
      end
    end
    table.insert(sequence, { jump = destinations, optional = optional })
    jumps = jumps + 1
  end

  local function visit(node, sequence, opaque)
    local range = ranges[index]
    if not range and #scopes == 0 then
      return
    end
    local kind = node:type()
    if kind == 'text' then
      if opaque then
        return
      end
      local row, col = node:start()
      local er, ec = node:end_()
      while range and before(range[1], range[2], er, ec) do
        if before(range[1], range[2], row, col) or before(er, ec, range[3], range[4]) then
          return
        end
        table.insert(sequence, range)
        sequence.target = sequence.target or (node == target and range)
        index = index + 1
        range = ranges[index]
      end
      return
    end

    local switch = kind == 'switch_block'
    local start, first_jump = index, jumps
    local choice, arm
    if switch or kind == 'if_statement' or loops[kind] then
      choice = { switch = switch, loop = loops[kind], skip = kind ~= 'do_statement' }
      if switch or choice.loop then
        choice.start, choice.exits = start, {}
        table.insert(scopes, choice)
      end
      if not switch then
        arm = {}
        table.insert(choice, arm)
      end
    elseif not sequences[kind] and not alternatives[kind] then
      if inert[kind] then
        return
      end
      if not opaque then
        table.insert(boundaries, { node:range() })
      end
      if kind == 'break_statement' or kind == 'continue_statement' then
        collect_jump(node, sequence, opaque)
        return
      end
      if #scopes == 0 or node:named_child_count() == 0 then
        return
      end
      opaque = true
    end
    for child in node:iter_children() do
      local label = child:type()
      if choice and alternatives[label] then
        arm = {}
        table.insert(choice, arm)
        if label == 'else_clause' or label == 'default_statement' then
          choice.skip = false
        end
      end
      if child:named() then
        visit(child, arm or sequence, opaque)
      end
    end
    if choice and choice.exits then
      table.remove(scopes)
    end
    if choice and (start ~= index or jumps ~= first_jump) then
      for i, branch in ipairs(choice) do
        if branch.target then
          choice.target = i
          sequence.target = branch.target
        end
      end
      if choice.loop and start ~= index then
        local loop = { node:range() }
        table.insert(boundaries, loop)
        boundaries.loops = boundaries.loops or {}
        table.insert(boundaries.loops, loop)
      end
      table.insert(sequence, choice)
    end
  end
  local sequence = {}
  visit(root, sequence)
  if index > #ranges and sequence.target then
    return sequence, boundaries
  end
end

local function append(paths, incoming)
  for _, path in ipairs(incoming) do
    local seen = false
    for _, other in ipairs(paths) do
      if #path == #other and vim.deep_equal(path, other) then
        seen = true
        break
      end
    end
    if not seen then
      if #paths == max_paths then
        return false
      end
      table.insert(paths, vim.list_extend({}, path))
    end
  end
  return true
end

local function expand(sequence, paths, in_target_loop)
  for _, item in ipairs(sequence) do
    if #paths == 0 then
      break
    end
    if item.jump then
      for _, destination in ipairs(item.jump) do
        if not append(destination, paths) then
          return
        end
      end
      if not item.optional then
        return {}
      end
    elseif item.switch == nil then
      for _, path in ipairs(paths) do
        table.insert(path, item)
      end
    else
      if item.target and item.repeated_prefix then
        return
      end
      local target_arm = not in_target_loop and item.target
      local options, skip = item.exits or {}, item.skip
      local falling = {}
      for i, arm in ipairs(item) do
        if #arm == 0 then
          skip = true
        elseif item.switch or not target_arm or i == target_arm then
          -- A switch can enter here or fall through from any earlier arm.
          -- Once we reach the target arm, later entries cannot include it.
          if (not target_arm or i <= target_arm) and not append(falling, paths) then
            return
          end
          falling = expand(arm, falling, in_target_loop or (item.loop and item.target))
          if not falling then
            return
          end
          if (not target_arm or i >= target_arm) and not append(options, falling) then
            return
          end
          if not item.switch then
            falling = {}
          end
        end
      end
      if skip and not target_arm and not append(options, paths) then
        return
      end
      paths = options
    end
  end
  return paths
end

return function(target, ranges)
  local root = target
  while root:parent() do
    root = root:parent()
  end
  local ordered = vim.list_extend({}, ranges)
  table.sort(ordered, function(a, b)
    return before(a[1], a[2], b[1], b[2])
  end)
  local sequence, boundaries = collect(root, target, ordered)
  if not sequence then
    return
  end
  local paths = expand(sequence, { {} })
  if not paths then
    return
  end
  local prior = {}
  for i = #paths, 1, -1 do
    if not vim.tbl_contains(paths[i], sequence.target) then
      local path = table.remove(paths, i)
      if #path > 0 and boundaries.loops then
        table.insert(prior, path)
      end
    end
  end
  if #paths == 0 then
    return
  end
  if #paths == 1 and #paths[1] == #ranges then
    paths = {}
  end
  return paths, boundaries, prior
end
