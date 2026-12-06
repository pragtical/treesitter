local test = require "core.test"

local function dirname(path)
  return path:match("^(.*)[/\\][^/\\]+$") or "."
end

local function join_path(...)
  return table.concat({...}, PATHSEP)
end

local function repo_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  return dirname(dirname(source))
end

package.path = join_path(repo_root(), "?.lua") .. ";" ..
  join_path(repo_root(), "?", "init.lua") .. ";" ..
  package.path

local ts = require "plugins.treesitter.tree_sitter"

local function parser_path()
  return join_path(
    repo_root(),
    "..",
    "tree-sitter",
    "install",
    "libraries",
    "tree-sitter-lua",
    "libtree-sitter-lua." .. ARCH .. (PLATFORM == "Windows" and ".dll" or ".so")
  )
end

local function node_text(lines, node)
  local start_pt = node:start_point()
  local end_pt = node:end_point()
  local start_row, start_col = start_pt:row() + 1, start_pt:column() + 1
  local end_row, end_col = end_pt:row() + 1, end_pt:column() + 1

  if start_row == end_row then
    return lines[start_row]:sub(start_col, end_col - 1)
  end

  local parts = { lines[start_row]:sub(start_col) }
  for row = start_row + 1, end_row - 1 do
    parts[#parts + 1] = lines[row]
  end
  parts[#parts + 1] = lines[end_row]:sub(1, end_col - 1)
  return table.concat(parts)
end

local function parse_lines(parser, old_tree, lines)
  return parser:parse(old_tree, function(_, point)
    return lines[point:row() + 1]
  end)
end

test.describe("treesitter ffi", function()
  test.it("loads a runtime and creates parsers", function()
    test.type(ts.runtime, "string")
    test.not_equal(ts.runtime, "")
    local parser = test.not_nil(ts.Parser.new())
    test.equal(parser:has_timeout(), ts.has_timeout)
  end)

  test.it("loads a language, parses, edits, queries and filters predicates", function()
    test.skip_if(not ts.has_timeout, "runtime does not support parse timeouts: " .. ts.runtime)

    local path = parser_path()
    test.skip_if(not system.get_file_info(path), "tree-sitter-lua parser is not installed at " .. path)

    local lang = ts.Language.load(path, "lua")
    local parser = ts.Parser.new()
    test.ok(parser:set_language(lang))
    parser:set_timeout_micros(0)

    local lines = {
      "local x = 1\n",
      "local y = 2\n",
    }
    local tree = test.not_nil(parse_lines(parser, nil, lines))

    lines[2] = "local z = 2\n"
    tree:edit(
      #lines[1] + #"local ",
      #lines[1] + #"local y",
      #lines[1] + #"local z",
      ts.Point.new(1, #"local "),
      ts.Point.new(1, #"local y"),
      ts.Point.new(1, #"local z")
    )
    tree = test.not_nil(parse_lines(parser, tree, lines))

    local query = ts.Query.new(lang, '((identifier) @variable (#eq? @variable "z"))')
    local cursor = ts.Query.Cursor.new(query, tree:root_node())
    local runner = ts.Query.Runner.new({
      ["eq?"] = function(nodes, expected)
        for _, node in ipairs(nodes:nodes()) do
          if node_text(lines, node) ~= expected then return false end
        end
        return true
      end,
    })

    local captures = {}
    for capture in runner:iter_captures(cursor) do
      captures[#captures + 1] = {
        name = capture:name(),
        text = node_text(lines, capture:node()),
      }
    end

    test.same(captures, {
      { name = "variable", text = "z" },
    })
  end)

  test.it("preserves absolute language and query paths", function()
    local languages = require "plugins.treesitter.languages"
    local path = parser_path()
    local query_path = join_path(
      repo_root(),
      "..",
      "tree-sitter",
      "subprojects",
      "tree-sitter-lua",
      "queries",
      "highlights.scm"
    )

    languages.addDef {
      name = "treesitter_test_lua_paths",
      files = { "%.treesitter-test-lua$" },
      path = "/usr/lib",
      soFile = path,
      queryFiles = {
        highlights = query_path,
      },
    }

    local def = languages.defs.treesitter_test_lua_paths
    test.equal(def.soFile, path)
    test.equal(def.queryFiles.highlights, query_path)
  end)

  test.it("loads optional injections queries", function()
    local languages = require "plugins.treesitter.languages"
    local base = "/tmp/treesitter-query-test"
    local highlights_path = join_path(base, "highlights.scm")
    local injections_path = join_path(base, "injections.scm")
    system.mkdir(base)

    local f = assert(io.open(highlights_path, "wb"))
    f:write("((identifier) @variable)\n")
    f:close()

    f = assert(io.open(injections_path, "wb"))
    f:write([[((comment) @injection.content
  (#set! injection.language "comment"))
]])
    f:close()

    languages.addDef {
      name = "treesitter_test_injections",
      files = { "%.treesitter-test-injections$" },
      path = base,
      soFile = parser_path(),
      queryFiles = {
        highlights = "highlights.scm",
        injections = "injections.scm",
      },
    }

    local def = languages.defs.treesitter_test_injections
    test.equal(def.queryFiles.injections, injections_path)
    test.ok(languages.getQuery(def, "injections"):find("injection.language", 1, true))
  end)

  test.it("ignores scratch documents without absolute filenames", function()
    local highlights = require "plugins.treesitter.highlights"
    local doc = {
      filename = "COMMIT_EDITMSG",
      abs_filename = nil,
      lines = { "commit subject\n" },
    }

    highlights.init(doc)

    test.equal(doc.treesit, nil)
  end)

  local function make_doc(lines, abs_filename)
    return setmetatable({
      filename = abs_filename:match("[^/\\]+$"),
      abs_filename = abs_filename,
      lines = lines,
    }, { __index = {
      get_text = function(self, l1, c1, l2, c2)
        if l1 == l2 then return self.lines[l1]:sub(c1, c2 - 1) end
        local parts = { self.lines[l1]:sub(c1) }
        for i = l1 + 1, l2 - 1 do parts[#parts + 1] = self.lines[i] end
        parts[#parts + 1] = (self.lines[l2] or ""):sub(1, c2 - 1)
        return table.concat(parts)
      end,
      lenLines = function(self, s, e)
        if e < s then return 0 end
        local n = 0
        for i = s, e do n = n + #self.lines[i] end
        return n
      end,
    } })
  end

  local function drive_parse(root, source)
    local co = coroutine.create(function()
      return root:parse(source, function() return false end)
    end)
    while coroutine.status(co) ~= "dead" do
      local ok, err = coroutine.resume(co)
      test.ok(ok, err)
    end
  end

  test.it("parses injected languages into their own sub-trees", function()
    test.skip_if(not ts.has_timeout, "runtime does not support parse timeouts: " .. ts.runtime)
    test.skip_if(not USERDIR, "USERDIR is not available")

    local md_dir = join_path(USERDIR, "plugins", "treesitter_markdown")
    local css_dir = join_path(USERDIR, "plugins", "treesitter_css")
    local so = PLATFORM == "Windows" and ".dll" or ".so"
    test.skip_if(
      not system.get_file_info(join_path(md_dir, "parser" .. so))
        or not system.get_file_info(join_path(css_dir, "parser" .. so)),
      "treesitter_markdown/treesitter_css parsers are not installed"
    )

    local languages = require "plugins.treesitter.languages"
    local highlights = require "plugins.treesitter.highlights"

    if not languages.defs.markdown then
      languages.addDef {
        name = "markdown",
        files = { "%.md$" },
        path = md_dir,
        soFile = "parser{SOEXT}",
        queryFiles = {
          highlights = "queries/highlights.scm",
          injections = "queries/injections.scm",
        },
      }
    end
    if not languages.defs.css then
      languages.addDef {
        name = "css",
        files = { "%.css$" },
        path = css_dir,
        soFile = "parser{SOEXT}",
        queryFiles = { highlights = "queries/highlights.scm" },
      }
    end

    local lines = {
      "# title\n",
      "\n",
      "```css\n",
      "a { color: red; }\n",
      "```\n",
    }
    local doc = make_doc(lines, "/tmp/treesitter-injection-test.md")
    highlights.init(doc)
    test.ok(doc.treesit, "markdown document was not recognized")

    drive_parse(doc.ts.root, table.concat(lines))

    local css = doc.ts.root.children.css
    test.not_nil(css)
    test.ok(#css.trees >= 1, "css injection produced no sub-tree")

    -- The css content lives on row 3 (0-based); collect captures the injected
    -- css tree contributes there, proving the injection is highlighted.
    local css_captures = {}
    doc.ts.root:forEachHighlightTree(3, function(langTree, tree)
      if langTree.def.name ~= "css" then return end
      local cursor = ts.Query.Cursor.new(langTree.query, tree:root_node())
      cursor:set_point_range(ts.Point.new(3, 0), ts.Point.new(3, #lines[4] - 1))
      for capture in langTree.runner:iter_captures(cursor) do
        css_captures[#css_captures + 1] = capture:name()
      end
    end)

    test.ok(#css_captures > 0, "injected css tree produced no captures on its row")
  end)

  test.it("reads the interpreter from a shebang line", function()
    local languages = require "plugins.treesitter.languages"
    local cases = {
      { "#!/bin/sh\n", "sh" },
      { "#!/usr/bin/env bash\n", "bash" },
      { "#! /usr/bin/python3.12\n", "python" },
      { "#!/usr/bin/env -S node --no-warnings\n", "node" },
      { "#!/usr/bin/env LANG=C php8.3\n", "php" },
      { "#!/usr/bin/env\n", nil },
      { "#!\n", nil },
      { "echo hi\n", nil },
    }
    for _, case in ipairs(cases) do
      test.equal(languages.shebangInterpreter(case[1]), case[2], case[1])
    end
  end)

  test.it("finds language definitions from a shebang line", function()
    local languages = require "plugins.treesitter.languages"
    local fake_parser = "/tmp/treesitter-shebang-test/parser.so"
    for name, pattern in pairs({
      bash = "%.sh$",
      javascript = "%.js$",
    }) do
      if not languages.defs[name] then
        languages.addDef {
          name = name,
          files = { pattern },
          path = "/tmp/treesitter-shebang-test",
          soFile = fake_parser,
        }
      end
    end
    if not languages.defs.treesitter_test_queries_only then
      languages.addDef {
        name = "treesitter_test_queries_only",
        files = {},
        path = "/tmp/treesitter-shebang-test",
      }
    end

    local function lang_of(line)
      local def = languages.findDefByShebang(line)
      return def and def.name or nil
    end

    test.equal(lang_of("#!/usr/bin/env bash\n"), "bash")
    -- sh resolves through resolveLang, dash and node through the
    -- interpreter table.
    test.equal(lang_of("#!/bin/sh\n"), "bash")
    test.equal(lang_of("#!/bin/dash\n"), "bash")
    test.equal(lang_of("#!/usr/bin/env node\n"), "javascript")
    test.equal(lang_of("#!/usr/bin/env cobol\n"), nil)
    test.equal(lang_of("#!/usr/bin/env treesitter_test_queries_only\n"), nil)
  end)

  test.it("initializes extensionless scripts from their shebang", function()
    test.skip_if(not ts.has_timeout, "runtime does not support parse timeouts: " .. ts.runtime)
    test.skip_if(not USERDIR, "USERDIR is not available")

    local lua_dir = join_path(USERDIR, "plugins", "treesitter_lua")
    local so = PLATFORM == "Windows" and ".dll" or ".so"
    test.skip_if(
      not system.get_file_info(join_path(lua_dir, "parser" .. so)),
      "treesitter_lua parser is not installed"
    )

    local languages = require "plugins.treesitter.languages"
    local highlights = require "plugins.treesitter.highlights"

    if not languages.defs.lua then
      languages.addDef {
        name = "lua",
        files = { "%.lua$" },
        path = lua_dir,
        soFile = "parser{SOEXT}",
        queryFiles = { highlights = "queries/highlights.scm" },
      }
    end

    local lines = {
      "#!/usr/bin/env luajit\n",
      "local x = 1\n",
    }
    local doc = make_doc(lines, "/tmp/treesitter-shebang-script")
    highlights.init(doc)
    test.ok(doc.treesit, "shebang script was not recognized")
    test.equal(doc.ts.root.def.name, "lua")

    drive_parse(doc.ts.root, table.concat(lines))
    test.equal(doc.ts.root.trees[1]:root_node():type(), "chunk")

    -- The file name still wins over the shebang line.
    local named = make_doc({ "#!/usr/bin/env bash\n" }, "/tmp/treesitter-shebang.lua")
    highlights.init(named)
    test.equal(named.ts.root.def.name, "lua")
  end)
end)
