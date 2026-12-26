local M = {}

local function expected_request(text)
  local escaped =
    text:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
  return 'data-urlencode = "q=' .. escaped .. '"'
end

local function mismatch(values, expected)
  for i, value in ipairs(values) do
    local index = #expected == 1 and 1 or i
    if value ~= expected[index] then
      return true
    end
  end
  return false
end

local function bodies(expected)
  if type(expected) ~= 'table' then
    expected = expected and { expected } or {}
  end
  return expected, vim.tbl_map(expected_request, expected)
end

function M.check(cell)
  local expected, http = bodies(cell.expected)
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
    if mismatch(requests, http) then
      table.insert(reasons, 'http_body')
    end
  end
  return { expected = count, attempts = #attempts, http = #requests, failures = reasons }
end

function M.changes(old, new)
  local changes = {}
  local attempts, requests = bodies(new.expected)
  if #old.attempts ~= #new.attempts then
    table.insert(changes, 'attempt_count')
  end
  if #old.requests ~= #new.requests then
    table.insert(changes, 'http_count')
  end
  local function compare(field, a, b, expected)
    local corrected = false
    for i, value in ipairs(b) do
      local changed = i <= #a and value ~= a[i]
      local added = #expected > 1 and i > #a and i <= #expected
      if (changed or added) and value ~= expected[i] then
        table.insert(changes, field .. '_body')
        return
      end
      corrected = corrected or changed
    end
    if corrected then
      local partial = #expected > 1 and mismatch(b, expected)
      table.insert(changes, field .. (partial and '_corrected' or '_body'))
    end
  end
  compare('attempt', old.attempts, new.attempts, attempts)
  compare('http', old.requests, new.requests, requests)
  return changes
end

return M
