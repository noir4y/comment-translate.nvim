local tmp = vim.fn.tempname()
local stage = 'revisions'
local config = { revisions = {}, nvim = tostring(vim.version()), cache = false, service = 'google' }
vim.env.GIT_ALLOW_PROTOCOL = ''
vim.env.GIT_NO_LAZY_FETCH = '1'

local function command(argv, stdin)
  local result = vim.system(argv, { stdin = stdin }):wait()
  assert(result.code == 0)
  return result.stdout
end

local function git(...)
  return vim.trim(command({ 'git', '--no-optional-locks', ... }))
end

local function export(dir, sha, ...)
  vim.fn.mkdir(dir, 'p', 448)
  local archive = command({ 'git', 'archive', sha, ... })
  command({ 'tar', 'xf', '-', '-C', dir }, archive)
end

local function runtime()
  local requirements = dofile(tmp .. '/tests/parser_requirements.lua')
  local root = vim.fn.fnamemodify(vim.env.TEST_DEPS_DIR or '/tmp/comment-translate-test-deps', ':p')
  local tooling = root .. 'nvim-treesitter-' .. requirements.tooling_revision
  local rtp = root .. 'runtime'
  config.tooling = requirements.tooling_revision
  assert(git('-C', tooling, 'rev-parse', 'HEAD') == config.tooling)
  assert(git('-C', tooling, 'status', '--porcelain') == '')
  local function pinned(path, source)
    local target = assert(vim.uv.fs_realpath(tooling .. source))
    assert(vim.uv.fs_realpath(rtp .. path) == target)
  end
  pinned('/queries', '/queries')
  pinned('/query_predicates.lua', '/lua/nvim-treesitter/query_predicates.lua')
  local lock = vim.json.decode(table.concat(vim.fn.readfile(tooling .. '/lockfile.json'), '\n'))
  config.parsers = {}
  for _, lang in ipairs(requirements.languages) do
    local revision = vim.fn.readfile(rtp .. '/parser-info/' .. lang .. '.revision')[1]
    assert(revision == lock[lang].revision)
    config.parsers[lang] = revision
  end
  local plenary = vim.fn.fnamemodify(vim.env.PLENARY_DIR or '/tmp/plenary.nvim', ':p')
  assert(vim.fn.filereadable(plenary .. 'lua/plenary/busted.lua') == 1)
  vim.env.PLENARY_DIR = plenary
  vim.env.COMMENT_TRANSLATE_TEST_RTP = rtp
  vim.env.COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS = '1'
end

local function replay(role)
  stage = role
  local plugin = tmp .. '/' .. role
  export(plugin, config.revisions[role], 'lua')
  local channel = vim.fn.jobstart(
    { vim.v.progpath, '--embed', '--headless', '--noplugin', '-u', 'NONE', '-i', 'NONE' },
    { cwd = tmp, rpc = true }
  )
  assert(channel > 0)
  local pid = vim.fn.jobpid(channel)
  local timeout = vim.uv.new_timer()
  timeout:start(60000, 0, function()
    vim.uv.kill(pid, 9)
  end)
  local script = [[return assert(loadfile('tests/replay/matrix.lua'))(...)]]
  local ok, result = pcall(vim.rpcrequest, channel, 'nvim_exec_lua', script, { plugin })
  timeout:close()
  vim.fn.jobstop(channel)
  assert(ok and type(result) == 'table' and next(result))
  return result
end

local function compare()
  local sha = config.revisions
  assert(#arg == 3 or (#arg == 5 and arg[4] == '--pre-fix'))
  local function resolve(ref)
    return git('rev-parse', '--verify', '--end-of-options', ref .. '^{commit}')
  end
  sha.tests, sha.target, sha.candidate = resolve(arg[1]), resolve(arg[2]), resolve(arg[3])
  if arg[5] then
    sha.before = resolve(arg[5])
  end
  sha.base = git('merge-base', sha.target, sha.candidate)
  stage = 'fixtures'
  export(tmp, sha.tests, 'tests/replay', 'tests/minimal_init.lua', 'tests/parser_requirements.lua')
  local report = assert(loadfile(tmp .. '/tests/replay/report.lua'))(tmp)
  stage = 'dependencies'
  runtime()
  local runs = {}
  for _, role in ipairs({ 'base', 'before', 'candidate' }) do
    if sha[role] then
      runs[role] = replay(role)
    end
  end
  stage = 'comparison'
  local result, summary = report(runs)
  local current
  result.targets, current = dofile('tests/replay/current.lua')(result.cases.candidate)
  return result, current .. '\n' .. summary
end

local ok, report, summary = pcall(compare)
vim.fn.delete(tmp, 'rf')
if not ok then
  report = { status = 'incomplete', stage = stage }
  summary = 'Could not complete ' .. stage
end
report.config = config
io.stdout:write(vim.json.encode(report), '\n')
for _, role in ipairs({ 'tests', 'target', 'base', 'before', 'candidate' }) do
  if config.revisions[role] then
    io.stderr:write(role, ' ', config.revisions[role], '\n')
  end
end
io.stderr:write('Neovim ', config.nvim, '  tooling ', config.tooling or 'unresolved', '\n')
io.stderr:write(summary, '\n', report.status, '\n')
os.exit(({ pass = 0, fail = 1, incomplete = 2 })[report.status])
