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

local function outcome(cell)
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

local function changed(a, b)
  for i = 1, math.min(#a, #b) do
    if a[i] ~= b[i] then
      return true
    end
  end
  return false
end

local function delta(keys, a, b, left, right)
  local result =
    { new = {}, continuing = {}, resolved = {}, review = {}, changes = vim.empty_dict() }
  for _, key in ipairs(keys) do
    local old, new = a[key], b[key]
    local previous, current = left[key], right[key]
    if #current.failures > 0 then
      table.insert(#previous.failures > 0 and result.continuing or result.new, key)
    elseif #previous.failures > 0 then
      table.insert(result.resolved, key)
    end
    if current.http > previous.http then
      table.insert(result.review, key)
    end
    local changes = {}
    if previous.attempts ~= current.attempts then
      table.insert(changes, 'attempt_count')
    end
    if previous.http ~= current.http then
      table.insert(changes, 'http_count')
    end
    if changed(old.attempts, new.attempts) then
      table.insert(changes, 'attempt_body')
    end
    if changed(old.requests, new.requests) then
      table.insert(changes, 'http_body')
    end
    if #changes > 0 then
      result.changes[key] = changes
    end
  end
  return result
end

local function describe(cell)
  local reasons = #cell.failures > 0 and table.concat(cell.failures, ',') or 'pass'
  reasons = reasons:gsub(
    'attempt_count',
    cell.attempts > cell.expected and 'unexpected_attempt' or 'missing_attempt'
  )
  return ('%d/%d %s'):format(cell.attempts, cell.http, reasons)
end

return function(runs)
  local report = { cases = {}, comparisons = {}, status = 'pass' }
  local lines = {}
  local roles = runs.before and { 'base', 'before', 'candidate' } or { 'base', 'candidate' }
  local keys = vim.tbl_keys(runs.base)
  assert(#keys > 0)
  table.sort(keys)
  for _, role in ipairs(roles) do
    local cases, failures = {}, 0
    assert(vim.tbl_count(runs[role]) == #keys)
    for _, key in ipairs(keys) do
      local cell = runs[role][key]
      assert(vim.deep_equal(cell.expected, runs.base[key].expected))
      cases[key] = outcome(cell)
      if #cases[key].failures > 0 then
        failures = failures + 1
      end
    end
    report.cases[role] = cases
    table.insert(lines, ('%s failed %d/%d'):format(role, failures, #keys))
    if role == 'candidate' and failures > 0 then
      report.status = 'fail'
    end
  end
  table.insert(lines, 'Counts are translation attempts / fake HTTP requests.')
  for i, a in ipairs(roles) do
    for j = i + 1, #roles do
      local b = roles[j]
      local name = a .. '_to_' .. b
      local left, right = report.cases[a], report.cases[b]
      local diff = delta(keys, runs[a], runs[b], left, right)
      report.comparisons[name] = diff
      table.insert(
        lines,
        ('%s  new %d  continuing %d  resolved %d  review %d'):format(
          name,
          #diff.new,
          #diff.continuing,
          #diff.resolved,
          #diff.review
        )
      )
      for _, kind in ipairs({ 'new', 'continuing', 'resolved' }) do
        for _, key in ipairs(diff[kind]) do
          local changes = diff.changes[key] and ' changed=' .. table.concat(diff.changes[key], ',')
            or ''
          local review = right[key].http > left[key].http and ' REVIEW' or ''
          table.insert(
            lines,
            ('  %s %s %s -> %s%s%s'):format(
              kind,
              key,
              describe(left[key]),
              describe(right[key]),
              changes,
              review
            )
          )
        end
      end
    end
  end
  return report, table.concat(lines, '\n')
end
