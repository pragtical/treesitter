local core = require 'core'
local command = require 'core.command'
local common = require 'core.common'
local config = require 'plugins.treesitter.config'
local util = require 'plugins.treesitter.util'
local ts = require 'plugins.treesitter.tree_sitter'

local M = {
	defs = {},
	langCache = {},
	queryCache = {
		highlights = {},
		injections = {},
	},
}

local soExt = PLATFORM == 'Windows' and '.dll' or '.so'

local function isAbsolutePath(path)
	return path:find('^[/\\]') or path:find('^%a:[/\\]')
end

local function resolvePath(base, path)
	if isAbsolutePath(path) then return path end
	return util.joinPath { base, path }
end

function M.addDef(defOptions)
	local def = {}

	assert(defOptions.name, 'Name is required for language definition')
	assert(not M.defs[defOptions.name], 'Duplicate language name')
	assert(defOptions.path, 'Path is required for language definition')

	def.name = defOptions.name
	def.files = defOptions.files

	local path = common.home_expand(defOptions.path)

	if defOptions.files and #defOptions.files > 0 then
		def.soFile = resolvePath(
			path,
			defOptions.soFile and
				defOptions.soFile:gsub('{SOEXT}', soExt) or
				'parser' .. soExt
		)
	end

	local queryFiles = defOptions.queryFiles or {}
	def.queryFiles = {}
	if queryFiles.highlights ~= false then
		def.queryFiles.highlights = resolvePath(
			path,
			queryFiles.highlights or 'queries/highlights.scm'
		)
	end
	if queryFiles.injections then
		def.queryFiles.injections = resolvePath(path, queryFiles.injections)
	end

	M.defs[#M.defs + 1] = def
	M.defs[def.name] = def
end

function M.findDef(filename)
	if not filename then return nil end

	local bestScore = 0
	local bestDef

	for i = #M.defs, 1, -1 do
		local def = M.defs[i]
		if not def.files then goto continue end

		for _, pattern in ipairs(def.files) do
			local s, e = filename:find(pattern)
			if not s then goto continue end

			local score = e - s
			if score > bestScore then
				bestScore = score
				bestDef = def
			end

			::continue::
		end

		::continue::
	end

	return bestDef
end

function M.getLang(def)
	local lang = M.langCache[def.name]
	if lang then
		return lang
	end

	local ok, result = pcall(ts.Language.load, def.soFile, def.name)
	if not ok then
		core.error('Error loading language ' .. def.name  .. ':\n' .. result)
		return nil
	end

	M.langCache[def.name] = result
	core.log('Loaded language ' .. def.name)

	return result
end

function M.getQuery(def, queryType)
	if not def.queryFiles[queryType] then return nil end

	local query = M.queryCache[queryType][def.name]
	if query then
		return query
	end

	local f = io.open(def.queryFiles[queryType])
	if not f then
		core.error('Error loading ' .. def.name .. ' ' .. queryType .. ' query')
		return nil
	end

	local builder = { '; TREESITTER: BEGIN ' .. def.name .. '\n' }

	while true do
		local head = f:read '*l'
		if not head or not head:match '%s*;' then
			break
		end

		local names = head:match '%s*;+%s*inherits%s*:%s*([%l_,]*)'
		if names then
			for name in names:gmatch '[%l_]+' do
				local inheritDef = M.defs[name]
				if not inheritDef then
					core.warn(
						'Could not find language %s to inherit queries from. \z
						Syntax highlighting may be incomplete.',
						name
					)
					goto continue
				end

				builder[#builder + 1] = '; TREESITTER: INHERIT ' .. name .. '\n'
				builder[#builder + 1] = M.getQuery(M.defs[name], queryType)

				::continue::
			end
		end
	end

	f:seek('set', 0)
	builder[#builder + 1] = f:read '*a'
	f:close()

	builder[#builder + 1] = '; TREESITTER: END ' .. def.name .. '\n'

	query = table.concat(builder)
	M.queryCache[queryType][def.name] = query
	core.log('Loaded ' .. def.name .. ' ' .. queryType .. ' query')

	return query
end

-- Common Tree-sitter injection language names that are neither a registered
-- definition name nor a file extension. Keys are already normalized (lower
-- case, dashes as underscores).
local langAliases = {
	shell = 'bash',
	console = 'bash',
	sh = 'bash',
	js = 'javascript',
	ts = 'typescript',
	py = 'python',
	rb = 'ruby',
	rs = 'rust',
	yml = 'yaml',
	golang = 'go',
	cs = 'c_sharp',
	objective_c = 'objc',
}

function M.resolveLang(name)
	name = name and name:gsub('%s+', ''):lower():gsub('%-', '_')
	if not name or not name:match('^[%w_]+$') then return nil end

	if M.defs[name] then return name end

	local alias = langAliases[name]
	if alias and M.defs[alias] then return alias end

	-- Fall back to treating the injection name as a file extension, so a fence
	-- like ```sh resolves to whichever language registers "%.sh$" (bash).
	local def = M.findDef('.' .. name)
	return def and def.name or nil
end

-- Interpreters named on a #! line that resolveLang cannot map, because they
-- are neither a language name, an alias, nor a registered file extension.
local interpreterLangs = {
	ash = 'bash',
	dash = 'bash',
	ksh = 'bash',
	mksh = 'bash',
	node = 'javascript',
	nodejs = 'javascript',
	bun = 'typescript',
	deno = 'typescript',
	['ts-node'] = 'typescript',
	-- tsx is also the TSX grammar, but as an interpreter it runs TypeScript.
	tsx = 'typescript',
	luajit = 'lua',
	pypy = 'python',
}

local function programName(commandPath)
	return commandPath:match('([^/\\]+)$') or commandPath
end

-- Returns the interpreter a #! line runs, without directory or version, so
-- `#!/usr/bin/env -S python3.12 -u` gives "python".
function M.shebangInterpreter(line)
	local commandLine = line and line:match('^#!%s*(.-)%s*$')
	if not commandLine or commandLine == '' then return nil end

	local words = {}
	for word in commandLine:gmatch('%S+') do words[#words + 1] = word end

	local program = programName(words[1])
	if program == 'env' then
		program = nil
		for i = 2, #words do
			-- Skip env's options and NAME=value assignments.
			if not words[i]:find('^%-') and not words[i]:find('=') then
				program = programName(words[i])
				break
			end
		end
	end
	if not program then return nil end

	return (program:gsub('[%d.%-]+$', ''))
end

function M.findDefByShebang(line)
	local interpreter = M.shebangInterpreter(line)
	if not interpreter then return nil end

	local name = interpreterLangs[interpreter] or M.resolveLang(interpreter)
	local def = name and M.defs[name]

	-- Definitions without file patterns have no parser of their own; they
	-- only lend queries to other languages through `inherits`.
	if not def or not def.soFile then return nil end
	return def
end

local queryRecents = {}

command.add(nil, {
	['treesitter:view-highlights-query'] = function()
		core.command_view:enter('View highlights query for language', {
			submit = function(name)
				local def = M.defs[name]
				if not def then
					core.error('No such langauge %s', name)
					return
				end

				local doc = core.open_doc('highlights.scm')
				core.root_view:open_doc(doc)
				doc:insert(1, 1, M.getQuery(def, 'highlights'))
				doc.new_file = false
				doc:clean()
			end,

			suggest = function(name)
				local names = {}
				for _, def in ipairs(M.defs) do
					names[#names + 1] = def.name
				end

				return common.fuzzy_match_with_recents(names, queryRecents, name)
			end,
		})
	end,
})

return M
