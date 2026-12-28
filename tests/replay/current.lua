local sizes = vim.json.decode(table.concat(vim.fn.readfile('tests/replay/sizes.json'), '\n'))
local fixtures = dofile('tests/replay/suites.lua')(function(case)
  assert(case.location == 'attribute' or case.location == 'neighbor')
  return { location = case.location }
end, {
  php_attributes = {
    size = sizes.php_attributes,
    cases = dofile('tests/replay/php_attributes.lua'),
  },
})

return function(cases)
  local targets = vim.empty_dict()
  local historical, neighbors, violations = 0, 0, 0
  local details = {}
  for key, cell in pairs(cases) do
    if key:match('^php_attributes/') then
      local target = fixtures[key].location
      targets[key] = target
      if target == 'neighbor' then
        if #cell.failures > 0 then
          neighbors = neighbors + 1
          table.insert(details, '  neighboring comment failure ' .. key)
        end
      elseif cell.attempts > 0 or cell.http > 0 then
        violations = violations + 1
        table.insert(details, '  current violation ' .. key)
      elseif cell.expected > 0 then
        historical = historical + 1
        table.insert(details, '  historical difference ' .. key)
      end
    end
  end

  local lines = {
    'Candidate under current PHP hover rules',
    'Historical differences for excluded attributes ' .. historical,
    'Neighboring comment failures ' .. neighbors,
    'Current violations ' .. violations,
    'Unchanged differences alone do not block CI. CI blocks new or worsened failures,',
    'incomplete comparisons and any attempt or request for an excluded attribute.',
    'REVIEW marks increased requests.',
  }
  table.sort(details)
  vim.list_extend(lines, details)
  table.insert(lines, 'Results against the selected fixtures')
  return targets, table.concat(lines, '\n')
end
