describe('request comparisons', function()
  local report = dofile('tests/replay/report.lua')
  local blocked = { expected = false, attempts = {}, requests = {} }
  local extra = { expected = false, attempts = { 'private' }, requests = {} }
  local attribute = 'php_attributes/actual-line-comment-at-insertion-EOL/separate/CursorHoldI'
  local neighbor = 'php_attributes/unquoted-onclick-neighbor/native/manual'

  if vim.env.COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS == '1' then
    local function matrix(cwd, plugin)
      local runtime = vim.env.COMMENT_TRANSLATE_TEST_RTP
      return vim
        .system({
          vim.v.progpath,
          '--headless',
          '--noplugin',
          '-i',
          'NONE',
          '-u',
          'NONE',
          '-l',
          '-',
          plugin,
        }, {
          cwd = cwd,
          env = {
            NVIM_LOG_FILE = '/dev/null',
            PLENARY_DIR = vim.fn.fnamemodify(vim.env.PLENARY_DIR, ':p'),
            COMMENT_TRANSLATE_TEST_RTP = vim.fn.fnamemodify(runtime, ':p'),
          },
          stdin = "assert(loadfile('tests/replay/matrix.lua'))(arg[1])",
        })
        :wait()
    end

    it('checks public workflows and PHP hover against the current target rules', function()
      local child = matrix()
      assert.equals(0, child.code, 'Workflow replay incomplete')
      local cases = vim.json.decode(child.stdout)
      local targets = dofile('tests/replay/current.lua')(cases)
      local sizes = vim.json.decode(table.concat(vim.fn.readfile('tests/replay/sizes.json'), '\n'))
      assert.equals(sizes.php_attributes, vim.tbl_count(targets))
      assert.equals(sizes.php_attributes + sizes.workflows, vim.tbl_count(cases))
      for key, cell in pairs(cases) do
        if targets[key] == 'attribute' then
          assert.equals(0, cell.attempts, key)
          assert.equals(0, cell.http, key)
        else
          assert.same({}, cell.failures, key)
        end
      end
    end)

    it('rejects a comparison missing a required suite from the manifest', function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir .. '/tests/replay', 'p')
      local files = vim.fn.glob('tests/replay/*.lua', false, true)
      vim.list_extend(files, { 'tests/minimal_init.lua', 'tests/parser_requirements.lua' })
      for _, path in ipairs(files) do
        assert(vim.uv.fs_copyfile(path, dir .. '/' .. path))
      end
      local path = 'tests/replay/sizes.json'
      local sizes = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
      local function run()
        assert.equals(0, vim.fn.writefile({ vim.json.encode(sizes) }, dir .. '/' .. path))
        return matrix(dir, vim.fn.getcwd()).code
      end
      local complete = run()
      sizes.php_attributes = nil
      local missing = run()
      vim.fn.delete(dir, 'rf')
      assert.equals(0, complete)
      assert.are_not.equal(0, missing)
    end)
  end

  it('separates historical differences from excluded requests and neighboring comments', function()
    local silent = { expected = 'private', attempts = {}, requests = {} }
    local sent = {
      expected = 'private',
      attempts = { 'private' },
      requests = { 'data-urlencode = "q=private"' },
    }
    local result = report({
      base = { [attribute] = silent, [neighbor] = silent },
      candidate = { [attribute] = sent, [neighbor] = sent },
    })
    assert.equals('pass', result.status)
    local current = dofile('tests/replay/current.lua')
    local targets, before = current(result.cases.base)
    assert.same({ [attribute] = 'attribute', [neighbor] = 'neighbor' }, targets)
    assert.is_truthy(before:find('Historical differences for excluded attributes 1', 1, true))
    assert.is_truthy(before:find('Neighboring comment failures 1', 1, true))
    assert.is_truthy(before:find('Current violations 0', 1, true))
    local _, after = current(result.cases.candidate)
    assert.is_truthy(after:find('Current violations 1', 1, true))
    assert.is_truthy(after:find('current violation ' .. attribute, 1, true))
    assert.is_nil(after:find(neighbor, 1, true))
    assert.is_nil((vim.json.encode(targets) .. before .. after):find('private', 1, true))
  end)

  it('matches failures by key even when totals stay equal', function()
    local result = report({
      base = { a = extra, b = blocked, c = extra },
      before = { a = blocked, b = extra, c = extra },
      candidate = { a = blocked, b = blocked, c = blocked },
    })
    local diff = result.comparisons.base_to_before
    assert.same({ 'a' }, diff.resolved)
    assert.same({ 'b' }, diff.new)
    assert.same({ 'c' }, diff.continuing)
    assert.same({ 'a', 'c' }, result.comparisons.base_to_candidate.resolved)
    assert.same({ 'b', 'c' }, result.comparisons.before_to_candidate.resolved)
    assert.equals('pass', result.status)
  end)

  it('fails an unexpected attempt without an HTTP request', function()
    local result, summary = report({ base = { a = blocked }, candidate = { a = extra } })
    assert.equals('fail', result.status)
    assert.same({ 'attempt_count' }, result.cases.candidate.a.failures)
    assert.is_truthy(summary:find('unexpected_attempt', 1, true))
    assert.same({}, result.comparisons.base_to_candidate.review)
  end)

  it('finds a newly reordered batch even when more cases pass', function()
    local batch = {
      expected = { 'first', 'second' },
      attempts = { 'first', 'second' },
      requests = { 'data-urlencode = "q=first"', 'data-urlencode = "q=second"' },
    }
    for _, field in ipairs({ 'attempts', 'requests' }) do
      local reordered = vim.deepcopy(batch)
      local values = reordered[field]
      values[1], values[2] = values[2], values[1]
      local result, summary = report({
        base = { a = extra, b = extra, batch = batch },
        candidate = { a = blocked, b = blocked, batch = reordered },
      })
      local diff = result.comparisons.base_to_candidate
      assert.equals('fail', result.status)
      assert.same({ 'a', 'b' }, diff.resolved)
      assert.same({ 'batch' }, diff.new)
      local reason = field == 'attempts' and 'attempt_body' or 'http_body'
      assert.same({ reason }, result.cases.candidate.batch.failures)
      assert.same({ reason }, diff.changes.batch)
      assert.is_nil((vim.json.encode(result) .. summary):find('second', 1, true))
    end
  end)

  it('counts missing and extra batch members at each boundary', function()
    local expected = { 'one', 'two' }
    local partial = {
      expected = expected,
      attempts = { 'one' },
      requests = { 'data-urlencode = "q=one"', 'data-urlencode = "q=two"', 'extra' },
    }
    local result = report({ base = { a = partial }, candidate = { a = partial } })
    assert.equals(2, result.cases.candidate.a.expected)
    assert.same({ 'attempt_count', 'http_count', 'http_body' }, result.cases.candidate.a.failures)
  end)

  local function batch(...)
    local attempts = { ... }
    return {
      expected = { 'one', 'two' },
      attempts = attempts,
      requests = vim.tbl_map(function(body)
        return 'data-urlencode = "q=' .. body .. '"'
      end, attempts),
    }
  end

  it('distinguishes a partial correction from a different incorrect batch member', function()
    local result = report({
      base = { a = batch('wrong', 'same') },
      before = { a = batch('one', 'same') },
      candidate = { a = batch('one', 'changed') },
    })
    local diffs = result.comparisons
    assert.same({ 'attempt_corrected', 'http_corrected' }, diffs.base_to_before.changes.a)
    for _, diff in ipairs({ diffs.base_to_candidate, diffs.before_to_candidate }) do
      assert.same({ 'attempt_body', 'http_body' }, diff.changes.a)
    end
  end)

  it('checks added batch members with and without a correction to the first body', function()
    local prefix = batch('wrong')
    local unsent = batch('one', 'wrong')
    table.remove(unsent.requests)
    local result = report({
      base = { unsent = prefix, sent = prefix, valid = prefix },
      candidate = { unsent = unsent, sent = batch('wrong', 'wrong'), valid = batch('wrong', 'two') },
    })
    local changes = result.comparisons.base_to_candidate.changes
    assert.same({ 'http_count', 'attempt_body' }, result.cases.candidate.unsent.failures)
    assert.same({ 'attempt_count', 'attempt_body', 'http_body' }, changes.unsent)
    assert.same({ 'attempt_count', 'http_count', 'attempt_body', 'http_body' }, changes.sent)
    assert.same({ 'attempt_count', 'http_count' }, changes.valid)
  end)

  it('keeps only count failures after correcting a duplicated single request', function()
    local duplicate = {
      expected = 'ok',
      attempts = { 'ok', 'ok' },
      requests = { 'data-urlencode = "q=ok"', 'data-urlencode = "q=ok"' },
    }
    for i = 1, 2 do
      local wrong = vim.deepcopy(duplicate)
      wrong.attempts[i] = 'wrong'
      wrong.requests[i] = 'data-urlencode = "q=wrong"'
      local result = report({ base = { a = wrong }, candidate = { a = duplicate } })
      assert.same(
        { 'attempt_count', 'http_count', 'attempt_body', 'http_body' },
        result.cases.base.a.failures
      )
      assert.same({ 'attempt_count', 'http_count' }, result.cases.candidate.a.failures)
    end
  end)

  it('checks every fake HTTP body independently of the translation attempts', function()
    local good = { expected = 'ok', attempts = { 'ok' }, requests = { 'data-urlencode = "q=ok"' } }
    local bad = vim.deepcopy(good)
    table.insert(bad.requests, 'private')
    local result = report({ base = { a = good }, candidate = { a = bad } })
    assert.equals('fail', result.status)
    assert.same({ 'http_count', 'http_body' }, result.cases.candidate.a.failures)
    assert.same({ 'http_count' }, result.comparisons.base_to_candidate.changes.a)
  end)

  it('flags newly allowed requests even when they fix the only failure', function()
    local result = report({
      base = { a = { expected = 'text', attempts = { 'text' }, requests = {} } },
      candidate = {
        a = {
          expected = 'text',
          attempts = { 'text' },
          requests = { 'data-urlencode = "q=text"' },
        },
      },
    })
    assert.equals('pass', result.status)
    assert.same({ 'http_count' }, result.cases.base.a.failures)
    assert.same({ 'a' }, result.comparisons.base_to_candidate.review)
  end)

  it('detects changes between two incorrect bodies without printing them', function()
    local function wrong(value)
      return { expected = 'private', attempts = { value }, requests = { value } }
    end
    local result, summary = report({
      base = { a = wrong('private1') },
      candidate = { a = wrong('private2') },
    })
    local failures = { 'attempt_body', 'http_body' }
    assert.same(failures, result.cases.candidate.a.failures)
    assert.same(failures, result.comparisons.base_to_candidate.changes.a)
    assert.is_nil((vim.json.encode(result) .. summary):find('private', 1, true))
  end)

  it('rejects missing cases and empty runs', function()
    assert.has_error(function()
      report({ base = { a = blocked }, candidate = { b = blocked } })
    end)
    assert.has_error(function()
      report({ base = {}, candidate = {} })
    end)
  end)

  it('rejects duplicate keys and skipped fixtures', function()
    local suites = dofile('tests/replay/suites.lua')
    local function register(cases)
      suites(function()
        return {}
      end, { test = { size = 2, cases = cases } })
    end
    local function matrix(second)
      return function(check)
        check({ id = 'first', expect = false, flows = { 'manual' } })
        if second then
          check({ id = second, expect = false, flows = { 'manual' } })
        end
      end
    end
    register(matrix('second'))
    assert.has_error(function()
      register(matrix('first'))
    end)
    assert.has_error(function()
      register(matrix())
    end)
    assert.has_error(function()
      register(function(check)
        check({ id = 'invalid', expect = { 'first', false }, flows = { 'manual', 'command' } })
      end)
    end)
  end)

  it('reports incomplete when the selected commit has no fixtures', function()
    local dir = vim.fn.tempname()
    local env = { PATH = vim.env.PATH, HOME = dir, GIT_CONFIG_NOSYSTEM = '1' }
    local function git(...)
      local result = vim.system({ 'git', ... }, { env = env, clear_env = true }):wait()
      assert.equals(0, result.code)
    end
    git('init', '-q', dir)
    git(
      '-C',
      dir,
      '-c',
      'user.name=test',
      '-c',
      'user.email=test@localhost',
      'commit',
      '-q',
      '--allow-empty',
      '-m',
      'empty'
    )
    local result = vim
      .system({ 'tests/replay/compare', 'HEAD', 'HEAD', 'HEAD' }, {
        env = { GIT_DIR = dir .. '/.git', NVIM = vim.v.progpath },
      })
      :wait()
    vim.fn.delete(dir, 'rf')
    assert.equals(2, result.code)
    local summary = vim.json.decode(result.stdout)
    assert.equals('incomplete', summary.status)
    assert.equals('fixtures', summary.stage)
  end)
end)
