local flows = { 'CursorHold', 'CursorHoldI', 'manual', 'command' }

local function id(value)
  assert(value:match('^[%w_%- ]+$'))
  return (value:gsub(' ', '-'))
end

return function(run, suites)
  local cells = {}
  for suite, fixture in pairs(suites) do
    local count = 0
    fixture.cases(function(case)
      for _, profile in ipairs(case.profiles or { 'native' }) do
        for _, flow in ipairs(case.flows or flows) do
          local key = table.concat({ id(suite), id(case.id), id(profile), id(flow) }, '/')
          assert(not cells[key])
          local expected = case.expect
          if type(expected) == 'function' then
            expected = expected(profile, flow)
          end
          if type(expected) == 'table' then
            assert(vim.islist(expected) and #expected > 0)
            for _, body in ipairs(expected) do
              assert(type(body) == 'string')
            end
          else
            assert(expected == false or type(expected) == 'string')
          end
          local result = run(case, profile, flow)
          result.expected = expected
          cells[key] = result
          count = count + 1
        end
      end
    end)
    assert(count > 0 and count == fixture.size)
  end
  return cells
end
