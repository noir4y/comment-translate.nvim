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
  local index, boundaries = 1, {}
  local function visit(node, sequence)
    local range = ranges[index]
    if not range then
      return
    end
    local kind = node:type()
    if kind == 'text' then
      local row, col = node:start()
      local er, ec = node:end_()
      while range and before(range[1], range[2], er, ec) do
        if before(range[1], range[2], row, col) or before(er, ec, range[3], range[4]) then
          return
        end
        table.insert(sequence, range)
        sequence.target = sequence.target or node == target
        index = index + 1
        range = ranges[index]
      end
      return
    end

    local switch = kind == 'switch_block'
    local start = index
    local choice, arm
    if switch or kind == 'if_statement' or loops[kind] then
      choice = { switch = switch, skip = kind ~= 'do_statement' }
      if not switch then
        arm = {}
        table.insert(choice, arm)
      end
    elseif not sequences[kind] and not alternatives[kind] then
      if not inert[kind] then
        table.insert(boundaries, { node:range() })
      end
      return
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
        visit(child, arm or sequence)
      end
    end
    if choice and start ~= index then
      for i, branch in ipairs(choice) do
        if branch.target then
          choice.target = i
          sequence.target = true
        end
      end
      if loops[kind] then
        table.insert(boundaries, { node:range() })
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

local function combine(prefixes, suffixes)
  if #prefixes * #suffixes > max_paths then
    return
  end
  local paths = {}
  for _, prefix in ipairs(prefixes) do
    for _, suffix in ipairs(suffixes) do
      local path = vim.list_extend({}, prefix)
      table.insert(paths, vim.list_extend(path, suffix))
    end
  end
  return paths
end

local function expand(sequence)
  local paths = { {} }
  for _, item in ipairs(sequence) do
    if item.switch == nil then
      for _, path in ipairs(paths) do
        table.insert(path, item)
      end
    else
      local options, skip = {}, item.skip
      local falling = {}
      for i, arm in ipairs(item) do
        if #arm == 0 then
          skip = true
        elseif item.switch or not item.target or i == item.target then
          -- A switch can enter here or fall through from any earlier arm.
          -- Once we reach the target arm, later entries cannot include it.
          if not item.target or i <= item.target then
            table.insert(falling, {})
          end
          local branch = expand(arm)
          falling = branch and combine(falling, branch)
          if not falling then
            return
          end
          if not item.target or i >= item.target then
            vim.list_extend(options, falling)
            if #options > max_paths then
              return
            end
          end
          if not item.switch then
            falling = {}
          end
        end
      end
      if skip and not item.target then
        table.insert(options, {})
      end
      paths = combine(paths, options)
      if not paths or #paths == 0 then
        return
      end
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
  local paths = expand(sequence)
  if paths and #paths == 1 and #paths[1] == #ranges then
    return {}, boundaries
  end
  return paths, boundaries
end
