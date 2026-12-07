local Kind = vim.lsp.protocol.CompletionItemKind

local SCHEMA_TTL_MS = 5 * 60 * 1000

local WORDS_QUERY = [[
SELECT context, word
FROM system.completions
WHERE context NOT IN ('database', 'table', 'column', 'policy') AND match(word, '^\\w+$')
FORMAT TSVRaw
]]

local SCHEMA_QUERY = [[
SELECT database = currentDatabase(), database, table, name, type
FROM system.columns
WHERE lower(database) != 'information_schema' AND NOT startsWith(table, '.inner')
ORDER BY database, table, position
FORMAT TSVRaw
]]

local function set(words)
  local result = {}
  for word in words:gmatch("%S+") do
    result[word] = true
  end
  return result
end

local NOT_AN_ALIAS = set([[
  all and anti any array as asc asof by cross desc except final format from full global group having inner
  intersect into join left limit offset on or order paste prewhere qualify right sample select semi set settings
  union using values where window with
]])
local EVERYDAY_KEYWORDS = vim.tbl_extend(
  "force",
  NOT_AN_ALIAS,
  set([[
    alter between case create delete distinct drop else end engine exists explain if in insert interval is like
    ilike not null partition show table then totals truncate when
  ]])
)
local TABLE_POSITION =set("from join into table")
local STATEMENT_START = set([[
  alter create delete desc describe drop exists explain insert optimize rename select set show system truncate
  update with
]])
local FROM_INSIDE_CALL = set("extract trim substring")
local CLAUSES = set("select from where prewhere group order having limit settings format on using set values with")

---@type table<string, string[]>?
local words
local words_waiting
local schemas = {}

local function run(cmd, on_lines)
  local ok, err = pcall(vim.system, cmd, { text = true, timeout = 30000 }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        local message = vim.split(vim.trim(result.stderr or ""), "\n")[1]
        vim.notify("ClickHouse completion: " .. message, vim.log.levels.WARN)
      end
      on_lines(result.code == 0 and vim.split(result.stdout, "\n", { trimempty = true }) or {})
    end)
  end)
  if not ok then
    vim.notify("ClickHouse completion: " .. err, vim.log.levels.WARN)
    on_lines({})
  end
end

local function with_words(callback)
  if words then
    return callback()
  end
  if words_waiting then
    table.insert(words_waiting, callback)
    return
  end
  words_waiting = { callback }
  run({ "clickhouse", "local", "--query", WORDS_QUERY }, function(lines)
    words = {}
    for _, line in ipairs(lines) do
      local context, word = line:match("^([^\t]+)\t(.+)$")
      if context then
        words[context] = words[context] or {}
        table.insert(words[context], word)
      end
    end
    for _, waiting in ipairs(words_waiting) do
      waiting()
    end
    words_waiting = nil
  end)
end

local function connection()
  local db = vim.b.db or vim.g.db
  return type(db) == "string" and db ~= "" and db or nil
end

local function parse_schema(lines)
  local databases = {}
  local current
  for _, line in ipairs(lines) do
    local is_current, database, tbl, name, type_ = line:match("^(%d)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
    if database then
      current = is_current == "1" and database or current
      databases[database] = databases[database] or {}
      databases[database][tbl] = databases[database][tbl] or {}
      table.insert(databases[database][tbl], { name = name, type = type_ })
    end
  end
  return databases, current
end

local function get_schema()
  local url = connection()
  if not url then
    return { databases = {}, loaded = true }
  end
  local schema = schemas[url]
  if not schema then
    schema = { databases = {}, loaded = false }
    schemas[url] = schema
  end
  local now = vim.uv.now()
  if not schema.requested_at or now - schema.requested_at > SCHEMA_TTL_MS then
    schema.requested_at = now
    local cmd = vim.fn["db#adapter#dispatch"](url, "interactive")
    run(vim.list_extend(cmd, { "--query", SCHEMA_QUERY }), function(lines)
      if #lines > 0 then
        schema.databases, schema.current = parse_schema(lines)
      end
      schema.loaded = true
    end)
  end
  return schema
end

local SKIPPED = {
  { open = "--", close = "\n" },
  { open = "/*", close = "*/" },
  { open = "{#", close = "#}" },
  { open = "'", close = "'" },
}

---@return string code text without strings and comments
---@return boolean open whether the text ends inside a string or comment
local function strip(text)
  local out = {}
  local pos = 1
  while true do
    local start, skipped
    for _, candidate in ipairs(SKIPPED) do
      local found = text:find(candidate.open, pos, true)
      if found and (not start or found < start) then
        start, skipped = found, candidate
      end
    end
    if not start then
      table.insert(out, text:sub(pos))
      return table.concat(out), false
    end
    table.insert(out, text:sub(pos, start - 1))
    local from = start + #skipped.open
    local close = text:find(skipped.close, from, true)
    while close and skipped.open == "'" and #text:sub(from, close - 1):match("\\*$") % 2 == 1 do
      close = text:find("'", close + 1, true)
    end
    if not close then
      return table.concat(out), true
    end
    table.insert(out, skipped.open == "'" and "''" or " ")
    pos = close + #skipped.close
  end
end

local function paragraph_starts(text)
  local starts = {}
  for blank, word in text:gmatch("\n[ \t]*()\n%s*(%a+)") do
    if STATEMENT_START[word:lower()] then
      table.insert(starts, blank)
    end
  end
  return starts
end

local function statement_at_cursor(ctx)
  local row, col = ctx.cursor[1], ctx.cursor[2]
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local head = vim.list_slice(lines, 1, row - 1)
  table.insert(head, lines[row]:sub(1, col))
  local tail = vim.list_slice(lines, row + 1)
  table.insert(tail, 1, lines[row]:sub(col + 1))

  local before, open = strip(table.concat(head, "\n"))
  if open then
    return nil
  end
  before = before:match("[^;]*$"):gsub('[`"]', "")
  local starts = paragraph_starts(before)
  before = before:sub(starts[#starts] or 1)
  local after = strip(table.concat(tail, "\n")):match("^[^;]*"):gsub('[`"]', "")
  after = after:sub(1, paragraph_starts(after)[1])
  return before, after
end

local function referenced_tables(statement, schema)
  local refs, by_name = {}, {}
  local function add(database, tbl, rest)
    local columns = schema.databases[database] and schema.databases[database][tbl]
    if not columns then
      return
    end
    if not refs[columns] then
      refs[columns] = tbl
    end
    by_name[tbl] = columns
    local alias = rest:match("^%s+[aA][sS]%s+([%a_][%w_]*)") or rest:match("^%s+([%a_][%w_]*)")
    if alias and not NOT_AN_ALIAS[alias:lower()] then
      by_name[alias] = columns
    end
  end
  for path, stop in statement:gmatch("([%a_][%w_%.]*)()") do
    local rest = statement:sub(stop, stop + 200)
    local database, tbl = path:match("^([%w_]+)%.([%w_]+)$")
    if database then
      add(database, tbl, rest)
    elseif schema.current then
      add(schema.current, path, rest)
    end
  end
  return refs, by_name
end

local function enclosing_call(before)
  local depth = 0
  for i = #before, 1, -1 do
    local char = before:sub(i, i)
    if char == ")" then
      depth = depth + 1
    elseif char == "(" then
      if depth == 0 then
        return before:sub(1, i - 1):match("([%w_]*)%s*$"), before:sub(i + 1)
      end
      depth = depth - 1
    end
  end
end

local function last_clause(before)
  local clause, rest
  for word, stop in before:gmatch("%f[%w_.]([%a_][%w_]*)()") do
    if CLAUSES[word] then
      clause, rest = word, before:sub(stop)
    end
  end
  return clause, rest
end

local function position(before)
  before = before:lower()
  local call = enclosing_call(before)
  local previous = before:match("%f[%w_.]([%a_][%w_]*)%s+$")
  local clause, rest = last_clause(before)
  local is_ddl = before:match("^%s*create%s") or before:match("^%s*alter%s")
  local is_array_join = (rest or ""):match("array%s+join%s")

  if
    before:match("::%s*$")
    or before:match("{%s*[%w_]+%s*:%s*$")
    or call == "nullable"
    or call == "lowcardinality"
    or (call == "cast" and previous == "as")
  then
    return "type"
  elseif previous == "format" then
    return "format"
  elseif before:match("%f[%w_]engine%s*=%s*$") then
    return "engine"
  elseif
    (clause == "settings" or (clause == "set" and before:match("^%s*set%s")))
    and (rest:match("^%s+$") or rest:match(",%s*$"))
  then
    return is_ddl and "table_setting" or "setting"
  elseif previous == "setting" and is_ddl then
    return "table_setting"
  elseif before:match("^%s*desc%s+$") or before:match("^%s*describe%s+$") then
    return "table"
  elseif FROM_INSIDE_CALL[call] or is_array_join then
    return "expression"
  elseif TABLE_POSITION[previous] or (clause == "from" and rest:match(",%s*$")) then
    return "table"
  end
  return is_ddl and "ddl" or "expression"
end

local function quoted(name)
  return name:match("^[%a_][%w_]*$") and name or "`" .. name:gsub("`", "\\`") .. "`"
end

local Items = {}
Items.__index = Items

function Items:add(label, kind, detail, opts)
  table.insert(
    self,
    vim.tbl_extend("force", {
      label = label,
      insertText = label,
      kind = kind,
      sortText = ("%03d%s"):format(#label, label),
      labelDetails = { description = detail },
    }, opts or {})
  )
end

function Items:words(context, kind, score_offset)
  for _, word in ipairs(words[context] or {}) do
    self:add(word, kind, context, { score_offset = score_offset })
  end
end

function Items:keywords(uppercase)
  for _, word in ipairs(words.keyword or {}) do
    local lower = word:lower()
    local score_offset = EVERYDAY_KEYWORDS[lower] and 4 or 0
    self:add(uppercase and word or lower, Kind.Keyword, "keyword", { score_offset = score_offset })
  end
end

function Items:columns(columns, tbl, seen)
  for _, column in ipairs(columns) do
    if not seen[column.name] then
      seen[column.name] = true
      local detail = tbl and (tbl .. " " .. column.type) or column.type
      self:add(column.name, Kind.Field, detail, { insertText = quoted(column.name), score_offset = 4 })
    end
  end
end

function Items:tables(database, tables, qualify)
  for tbl in pairs(tables) do
    local prefix = qualify and database .. "." or ""
    self:add(prefix .. tbl, Kind.Class, "table", {
      filterText = tbl,
      insertText = (qualify and quoted(database) .. "." or "") .. quoted(tbl),
      score_offset = database == "system" and 0 or 4,
    })
  end
end

local function build_items(before, statement, typed, schema)
  local items = setmetatable({}, Items)
  local refs, by_name = referenced_tables(statement, schema)

  local path = before:match("([%w_%.]+)%.$")
  if path then
    local database, tbl = path:match("^([%w_]+)%.([%w_]+)$")
    local columns = by_name[path] or (database and schema.databases[database] and schema.databases[database][tbl])
    if columns then
      items:columns(columns, nil, {})
    elseif schema.databases[path] then
      items:tables(path, schema.databases[path], false)
    end
    return items
  end

  local where = position(before)
  if where == "format" then
    items:words("format", Kind.EnumMember)
  elseif where == "type" then
    items:words("data type", Kind.TypeParameter)
  elseif where == "engine" then
    items:words("table engine", Kind.Struct)
  elseif where == "setting" then
    items:words("setting", Kind.Property)
  elseif where == "table_setting" then
    items:words("merge tree setting", Kind.Property)
  elseif where == "table" then
    for database, tables in pairs(schema.databases) do
      items:add(database, Kind.Module, "database", { insertText = quoted(database), score_offset = 2 })
      items:tables(database, tables, database ~= schema.current)
    end
    for cte in statement:gmatch("([%a_][%w_]*)%s+[aA][sS]%s*%(") do
      items:add(cte, Kind.Variable, "cte", { score_offset = 5 })
    end
    items:words("table function", Kind.Function)
  else
    local seen = {}
    for columns, tbl in pairs(refs) do
      items:columns(columns, tbl, seen)
    end
    if not next(refs) and schema.current then
      for tbl, columns in pairs(schema.databases[schema.current]) do
        items:columns(columns, tbl, seen)
      end
    end
    for name in pairs(by_name) do
      items:add(name, Kind.Variable, "alias", { score_offset = 2 })
    end
    if where == "ddl" then
      items:words("data type", Kind.TypeParameter, 2)
    end
    items:keywords(typed:match("^%u") ~= nil)
    items:words("function", Kind.Function)
    items:words("aggregate function combinator pair", Kind.Function, -3)
  end
  return items
end

local M = {}
M.__index = M

function M.new()
  return setmetatable({}, M)
end

function M.is_clickhouse()
  local db = connection()
  if db then
    return vim.startswith(db, "clickhouse:")
  end
  return vim.bo.filetype == "jinja.sql"
end

function M:enabled()
  return M.is_clickhouse() and vim.fn.executable("clickhouse") == 1
end

function M:get_trigger_characters()
  return { ".", ":" }
end

function M:get_completions(ctx, callback)
  local cancelled = false
  local schema = get_schema()
  with_words(function()
    if cancelled then
      return
    end
    local items = {}
    local before, after = statement_at_cursor(ctx)
    if before then
      local typed = before:match("[%w_]*$")
      before = before:sub(1, #before - #typed)
      local is_plain_colon = typed == "" and before:match(":$") and position(before) ~= "type"
      if not is_plain_colon then
        items = build_items(before, before .. " " .. after, typed, schema)
      end
    end
    local incomplete = not schema.loaded
    callback({ items = items, is_incomplete_forward = incomplete, is_incomplete_backward = incomplete })
  end)
  return function()
    cancelled = true
  end
end

return M
