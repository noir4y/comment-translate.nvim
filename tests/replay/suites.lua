local suites = { php_attributes = 108, php_boundaries = 280 }
local flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command' }

local function id(value)
  assert(value:match('^[%w_%- ]+$'))
  return (value:gsub(' ', '-'))
end

return function(run)
  local cells = {}
  for suite, size in pairs(suites) do
    local count = 0
    dofile('tests/replay/' .. suite .. '.lua')(function(case)
      for _, profile in ipairs(case.profiles or { 'native' }) do
        for _, flow in ipairs(case.flows or flows) do
          local key = table.concat({ id(suite), id(case.id), id(profile), id(flow) }, '/')
          assert(not cells[key])
          local expected = case.expect
          if type(expected) == 'function' then
            expected = expected(profile, flow)
          end
          assert(expected == false or type(expected) == 'string')
          local result = run(case, profile, flow)
          result.expected = expected
          cells[key] = result
          count = count + 1
        end
      end
    end)
    assert(count == size)
  end
  return cells
end
