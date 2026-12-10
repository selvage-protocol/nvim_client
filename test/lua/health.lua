-- The two floors this plugin states, and that nothing starts without them.
--
-- The README requires Neovim 0.12 and Node 22.18, and the companion is launched as TypeScript
-- (`companion/main.ts`), so both are a floor rather than advice: `plugin/selvage.lua` says so as
-- the plugin is set up, `selvage.companion` refuses to start a job below either one, and
-- `selvage.health` reports what the machine has. What is pinned here is the refusal outcome:
-- nothing starts below a floor, and the health report says so.
--
--   nvim --headless -l test/lua/health.lua      (or scripts/test-lua.sh)

vim.opt.runtimepath:prepend(vim.fn.getcwd())

local harness = dofile(vim.fn.getcwd() .. '/test/lua/harness.lua')
local check = harness.check

local versions = require('selvage.versions')

-- -- the plugin says so as it is set up --------------------------------------------------
--
-- Below the Neovim floor nothing in this plugin works, and the plugin is where a person finds
-- that out: the sentence has to be said without the front-end loading. The version this suite
-- runs on is above the floor, so the refusal is handed in rather than waited for.

local notified = {}
local notify = vim.notify
vim.notify = function(message, level)
  notified[#notified + 1] = { message = message, level = level }
end
local below = 'this plugin needs Neovim 99.0 or newer; this is 0.12.5.'
package.loaded['selvage.versions'] = {
  neovim_refusal = function()
    return below
  end,
}
vim.g.loaded_selvage = nil
vim.cmd('runtime! plugin/selvage.lua')
vim.notify = notify
package.loaded['selvage.versions'] = versions

check(
  'the plugin says at setup why this editor cannot run it',
  notified[1] ~= nil and notified[1].message,
  'selvage: ' .. below
)
check('  at the error level', notified[1] ~= nil and notified[1].level, vim.log.levels.ERROR)

-- -- comparing a version at a floor ---------------------------------------------------------

check(
  'the refusal names what is needed and what was found',
  versions.refusal('Node', '22.18', 'v20.11.0'),
  'this plugin needs Node 22.18 or newer; this is v20.11.0.'
)
check(
  'the missing-node sentence states the floor the code holds',
  versions.no_node(),
  ('node is not on PATH; the companion needs Node %s or newer.'):format(versions.node)
)

-- -- the spawn that reads Node's version ------------------------------------------------
--
-- Bounded, because a `node` that never answers must not hold the editor, and never a traceback:
-- a path that does not run is a sentence the caller can show.

local system = vim.system

--- What a `vim.system` call answers with.
local function answers(stdout, code)
  return {
    wait = function()
      return { code = code, stdout = stdout, stderr = '' }
    end,
  }
end

vim.system = function()
  return answers('v22.18.0\n', 0)
end

local text, why = versions.read_version('/usr/bin/node')
check('  and nothing failed', why, nil)

vim.system = function()
  return answers('node: not found\nbut 22.18.0 is here\n', 0)
end
text, why = versions.read_version('/usr/bin/node')
check('an answer with more than one line is read up to the first', text, 'node: not found')
check(
  '  and no version the later lines carry is believed',
  versions.node_refusal('/usr/bin/node'),
  'this plugin needs Node 22.18 or newer; this is node: not found.'
)

vim.system = function()
  return answers('', 0)
end
text, why = versions.read_version('/usr/bin/node')
check('a Node that answered nothing is not a version', text, nil)
check('  and says so', why ~= nil and why:find('answered nothing', 1, true) ~= nil, true)

vim.system = function()
  return answers('', 124)
end
text, why = versions.read_version('/usr/bin/node')
check('a Node that had to be killed is not a version', text, nil)
check('  and says so', why ~= nil and why:find('did not answer (exit 124)', 1, true) ~= nil, true)

vim.system = function()
  return { wait = function() end }
end
local probed, text, why = pcall(versions.read_version, '/usr/bin/node')
check('a Node that will not stop is not a version', text, nil)
check('  and nothing was raised', probed, true)
check('  and it says so', why ~= nil and why:find('would not stop', 1, true) ~= nil, true)

vim.system = function()
  error('ENOENT: no such file or directory')
end
text, why = versions.read_version('/nowhere/node')
check('a Node that cannot be run is not a version', text, nil)
check('  and says so', why ~= nil and why:find('could not be run', 1, true) ~= nil, true)

vim.system = function()
  return answers('v22.17.9\n', 0)
end
check(
  'a Node below the floor is refused',
  versions.node_refusal('/usr/bin/node'),
  'this plugin needs Node 22.18 or newer; this is v22.17.9.'
)
vim.system = function()
  return answers('v22.18.0\n', 0)
end
check('a Node at the floor is not refused', versions.node_refusal('/usr/bin/node'), nil)
vim.system = function()
  return answers('v23.1.0\n', 0)
end
check('a Node above the floor is not refused', versions.node_refusal('/usr/bin/node'), nil)
vim.system = function()
  return answers('node: something else entirely\n', 0)
end
check(
  'an answer with no version in it is refused rather than believed',
  versions.node_refusal('/usr/bin/node'),
  'this plugin needs Node 22.18 or newer; this is node: something else entirely.'
)

-- -- no job is started below a floor ----------------------------------------------------

local exepath = vim.fn.exepath
local filereadable = vim.fn.filereadable
local jobstart = vim.fn.jobstart
local version = vim.version
local started = {}

vim.fn.exepath = function()
  return '/usr/bin/node'
end
vim.fn.filereadable = function()
  return 1
end
vim.fn.jobstart = function(argv)
  started[#started + 1] = argv
  return 1
end

local companion = require('selvage.companion')
local handlers = { on_message = function() end, on_exit = function() end }

vim.system = function()
  return answers('v22.17.9\n', 0)
end
local process, refusal = companion.start(handlers)
check('a companion below the Node floor is not started', process, nil)
check(
  '  and is refused with the version that was found',
  refusal,
  'this plugin needs Node 22.18 or newer; this is v22.17.9.'
)
check('  and no job was started', #started, 0)

vim.system = function()
  return answers('', 124)
end
process, refusal = companion.start(handlers)
check('a Node that does not answer is not started either', process, nil)
check(
  '  and the reason is the one the probe gave',
  refusal ~= nil and refusal:find('did not answer', 1, true) ~= nil,
  true
)
check('  and no job was started for it', #started, 0)

vim.system = function()
  return answers('v22.18.0\n', 0)
end
vim.fn.exepath = function()
  return ''
end
process, refusal = companion.start(handlers)
check('a machine with no Node is not started on', process, nil)
check('  and is refused in the words the health check uses too', refusal, versions.no_node())
check('  and no job was started without one', #started, 0)

vim.fn.exepath = function()
  return '/usr/bin/node'
end
vim.version = function()
  return { major = 0, minor = 11, patch = 4 }
end
process, refusal = companion.start(handlers)
check('a companion under an editor below the floor is not started', process, nil)
check(
  '  and is refused with both versions',
  refusal,
  'this plugin needs Neovim 0.12 or newer; this is 0.11.4.'
)
check('  and no job was started under it', #started, 0)
vim.version = version

vim.system = function()
  return answers('v22.18.0\n', 0)
end
process, refusal = companion.start(handlers)
check('a companion that may run is started', process ~= nil, true)
check('  with nothing refused', refusal, nil)
check('  and one job started', #started, 1)
check('  and it is the Node that was read', started[1] ~= nil and started[1][1], '/usr/bin/node')

vim.fn.exepath = exepath
vim.fn.filereadable = filereadable
vim.fn.jobstart = jobstart
vim.system = system


-- The `:checkhealth` report wiring and its manifest reading: it starts under the plugin's
-- name, counts the companion's dependencies installed when the manifest's packages are beside
-- it, and names a missing one when a half-finished `npm ci` left `node_modules` short. The
-- floors the report reads are pinned above; this is the report itself.
local reported = {}
local health_report = vim.health
local isdirectory = vim.fn.isdirectory
vim.health = {
  start = function(name)
    reported[#reported + 1] = 'start ' .. name
  end,
  ok = function(message)
    reported[#reported + 1] = 'ok ' .. message
  end,
  warn = function(message)
    reported[#reported + 1] = 'warn ' .. message
  end,
  error = function(message)
    reported[#reported + 1] = 'error ' .. message
  end,
}
local function reported_has(fragment)
  for _, line in ipairs(reported) do
    if line:find(fragment, 1, true) then
      return true
    end
  end
  return false
end
vim.system = function()
  return answers('v22.18.0\n', 0)
end
vim.fn.exepath = function()
  return '/usr/bin/node'
end
vim.fn.isdirectory = function()
  return 1
end
require('selvage.health').check()
check('the report starts under the plugin\'s name', reported[1], 'start selvage')
check(
  '  and counts the companion\'s dependencies installed',
  reported_has("ok the companion's dependencies are installed."),
  true
)
vim.fn.isdirectory = function(path)
  return path:find('node_modules/yjs', 1, true) ~= nil and 0 or 1
end
require('selvage.health').check()
check(
  '  and names a package a half-finished `npm ci` left out',
  reported_has('run `npm ci` in ') and reported_has('(yjs)'),
  true
)
vim.health = health_report
vim.fn.isdirectory = isdirectory
vim.system = system
vim.fn.exepath = exepath

harness.finish()
