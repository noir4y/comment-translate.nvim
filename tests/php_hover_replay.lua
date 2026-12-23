local revisions = {
  faulty = '81e62fbd884546d93758bd668045f520200e4f6c',
  corrected = 'c91bcf01000cebe63e6b76195f2e06ff293b2f31',
}

describe('PHP hover replay', function()
  local mode = vim.env.COMMENT_TRANSLATE_REPLAY
  assert(vim.env.COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS == '1', 'Requires strict parser setup')
  local revision = assert(revisions[mode], 'Run make test-php-hover-replay')
  local archive = vim.system({ 'git', 'archive', revision, 'lua' }):wait()
  assert(
    archive.code == 0,
    'Cannot read ' .. revision .. '. Run git fetch origin refs/pull/32/head'
  )
  local runtime = vim.fn.tempname()
  assert(vim.fn.mkdir(runtime) == 1)
  local tar = vim.system({ 'tar', '-xf', '-', '-C', runtime }, { stdin = archive.stdout }):wait()
  assert(tar.code == 0, 'Could not extract ' .. revision)
  vim.opt.rtp:remove('.')
  vim.opt.rtp:prepend(runtime)

  local missing = {}
  local unexpected_attempt = { label = 'unexpected attempt' }
  local blocked = mode == 'faulty' and unexpected_attempt
    or { count = 0, label = '0 attempts, 0 requests' }
  local preceding = { count = 1, label = '1 attempt, 1 request, exact body' }
  for _, profile in ipairs({ 'native', 'separate' }) do
    for _, flow in ipairs({ 'CursorHold', 'CursorHoldI', 'manual', 'command' }) do
      local suffix = ' / ' .. profile .. ' / ' .. flow
      missing['implicit close blocked' .. suffix] = blocked
      missing['implicit close preceding' .. suffix] = preceding
    end
  end

  local spec = assert(loadfile('tests/parser_php_requests_spec.lua'))
  spec(function(id, test)
    local expected = assert(missing[id], 'Unknown or duplicate case')
    it(revision:sub(1, 7) .. ' / ' .. id .. ' / ' .. expected.label, function()
      local ok, attempts, requests = pcall(test)
      if expected == unexpected_attempt then
        assert.is_true(not ok and attempts == unexpected_attempt, 'Expected the known failure')
      else
        assert.is_true(
          ok and attempts == expected.count and requests == expected.count,
          'Request check failed'
        )
      end
      missing[id] = nil
    end)
  end, unexpected_attempt)

  it('ran every case', function()
    assert.is_nil(next(missing))
  end)
end)
