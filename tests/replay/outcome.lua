local function expected_request(text)
  local escaped =
    text:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
  return 'data-urlencode = "q=' .. escaped .. '"'
end

local function mismatch(values, expected)
  for i, value in ipairs(values) do
    if value ~= expected[i] then
      return true
    end
  end
  return false
end

return function(cell)
  local expected = cell.expected
  if type(expected) ~= 'table' then
    expected = expected and { expected } or {}
  end
  local count = #expected
  local attempts, requests = cell.attempts, cell.requests
  local reasons = {}
  if #attempts ~= count then
    table.insert(reasons, 'attempt_count')
  end
  if #requests ~= count then
    table.insert(reasons, 'http_count')
  end
  if count > 0 then
    if mismatch(attempts, expected) then
      table.insert(reasons, 'attempt_body')
    end
    if mismatch(requests, vim.tbl_map(expected_request, expected)) then
      table.insert(reasons, 'http_body')
    end
  end
  return { expected = count, attempts = #attempts, http = #requests, failures = reasons }
end
