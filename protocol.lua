-- Codex app-server protocol constants, helpers, formatters, and process/timer utilities.

local json = require("bazaar.json")
local process = require("bazaar.process")
local secrets = require("bazaar.secrets")
local task = require("bazaar.task")
local time = require("bazaar.time")
local timers = require("bazaar.timers")

local M = {}

M.CLIENT_INFO = { name = "bazaar-plugin-codex", version = "0.4.0-rc.1" }
M.DEFAULT_STARTUP_TIMEOUT_MS = 60000
M.DEFAULT_SHUTDOWN_TIMEOUT_MS = 5000
M.DEFAULT_VERSION_TIMEOUT_MS = 10000
M.DEFAULT_RPC_TIMEOUT_MS = 30000
M.MAX_STDOUT_BUFFER_CHARS = 16 * 1024 * 1024
M.MAX_STDERR_LINE_CHARS = 64 * 1024
M.STDERR_TAIL_LIMIT = 64

M.METHOD_COMMAND_APPROVAL = "item/commandExecution/requestApproval"
M.METHOD_FILE_APPROVAL = "item/fileChange/requestApproval"
M.METHOD_PERMISSIONS_APPROVAL = "item/permissions/requestApproval"
M.METHOD_USER_INPUT = "item/tool/requestUserInput"
M.METHOD_ELICITATION = "mcpServer/elicitation/request"

M.MCP_SCOPE_LABELS = {
  once = "Allow",
  session = "Allow for this session",
  always = "Allow and don't ask me again",
}

M.SKILL_SCOPE_MAP = {
  repo = "workspace",
  user = "personal",
}

M.MCP_CONNECTION_MAP = {
  connected = "connected",
  starting = "connecting",
  notStarted = "connecting",
  disabled = "disabled",
}

M.MCP_AUTH_MAP = {
  unsupported = "none",
  notLoggedIn = "signed_out",
  bearerToken = "signed_in",
  oAuth = "signed_in",
}

M.SKIPPED_ITEM_TYPES = {
  userMessage = true,
  hookPrompt = true,
  agentMessage = true,
  plan = true,
  reasoning = true,
  enteredReviewMode = true,
  exitedReviewMode = true,
}

M.TOOL_TYPE_NAMES = {
  commandExecution = "command",
  fileChange = "file_change",
  mcpToolCall = "mcp_tool",
  dynamicToolCall = "dynamic_tool",
  collabAgentToolCall = "agent",
  subAgentActivity = "agent",
  webSearch = "web_search",
  imageView = "image_view",
  imageGeneration = "image_generation",
  sleep = "sleep",
  functionCallOutput = "function",
}

M.COMMAND_ACTIONS = {
  read = "read",
  listFiles = "list",
  search = "search",
  unknown = "other",
}

M.IMAGE_EXTENSIONS = {
  [".png"] = true,
  [".jpg"] = true,
  [".jpeg"] = true,
  [".gif"] = true,
  [".webp"] = true,
  [".bmp"] = true,
  [".tif"] = true,
  [".tiff"] = true,
  [".heic"] = true,
  [".heif"] = true,
  [".avif"] = true,
}

M.APPROVAL_CANCELLED = {}

local JSON_NULL = json.null
M.JSON_NULL = JSON_NULL

local ARRAY_MT = getmetatable(json.array())

local ERROR_MT = {
  __tostring = function(self)
    return tostring(self.message or self.name or "Error")
  end,
}

function M.isNull(v)
  return v == nil or (JSON_NULL ~= nil and v == JSON_NULL)
end

function M.nullOr(v, fallback)
  if M.isNull(v) then
    return fallback
  end
  return v
end

function M.newArray(tbl)
  return json.array(tbl or {})
end

function M.isArray(v)
  if type(v) ~= "table" then
    return false
  end
  if ARRAY_MT ~= nil and getmetatable(v) == ARRAY_MT then
    return true
  end
  local count = 0
  local maxIdx = 0
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
    if k > maxIdx then
      maxIdx = k
    end
  end
  return count > 0 and maxIdx == count
end

function M.isPlainObject(v)
  return type(v) == "table" and not M.isArray(v)
end

function M.isFiniteNumber(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function M.isInteger(v)
  return M.isFiniteNumber(v) and math.floor(v) == v
end

function M.isStrictInt(v)
  return type(v) == "number" and math.type(v) == "integer"
end

function M.rawPacket(pkt)
  if type(pkt) ~= "table" then
    return nil
  end
  local out = {}
  for k, v in pairs(pkt) do
    if not M.isNull(v) then
      out[k] = v
    end
  end
  return out
end

function M.truncInt(n)
  local t = n >= 0 and math.floor(n) or math.ceil(n)
  return math.tointeger(t) or t
end

function M.trim(s)
  if M.isNull(s) then
    return ""
  end
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.toFiniteNumber(v)
  if type(v) == "number" then
    return M.isFiniteNumber(v) and v or nil
  end
  if type(v) == "string" then
    local s = M.trim(v)
    if s == "" then
      return nil
    end
    local n = tonumber(s)
    return M.isFiniteNumber(n) and n or nil
  end
  return nil
end

function M.isNonEmpty(v)
  return not M.isNull(v) and v ~= false and v ~= "" and v ~= 0
end

function M.startsWith(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end

function M.endsWith(s, suffix)
  return type(s) == "string" and (#suffix == 0 or s:sub(-#suffix) == suffix)
end

function M.listContains(list, target)
  if type(list) ~= "table" then
    return false
  end
  for _, item in ipairs(list) do
    if item == target then
      return true
    end
  end
  return false
end

function M.sortedKeys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

function M.newAppServerError(message, options)
  local opts = type(options) == "table" and options or {}
  return setmetatable({
    __codexError = true,
    name = opts.name or "AppServerError",
    message = tostring(message or ""),
    failureReason = opts.failureReason or "execution",
    code = M.nullOr(opts.code, nil),
    reconcile = opts.reconcile == true,
    isTimeout = opts.isTimeout == true,
  }, ERROR_MT)
end

function M.newAppServerUnavailable(message, options)
  local opts = type(options) == "table" and options or {}
  return M.newAppServerError(message, {
    name = "AppServerUnavailable",
    failureReason = opts.failureReason or "connection_lost",
    reconcile = opts.reconcile ~= nil and (opts.reconcile == true) or true,
    code = opts.code,
    isTimeout = opts.isTimeout == true,
  })
end

function M.newProtocolError(message, options)
  local opts = type(options) == "table" and options or {}
  return M.newAppServerError(message, {
    name = "ProtocolError",
    failureReason = opts.failureReason or "protocol",
    reconcile = opts.reconcile ~= nil and (opts.reconcile == true) or true,
    code = opts.code,
    isTimeout = opts.isTimeout == true,
  })
end

function M.newTimeoutError(message)
  return M.newAppServerError(message, {
    name = "TimeoutError",
    failureReason = "timeout",
    reconcile = true,
    isTimeout = true,
  })
end

function M.errMessage(err)
  if type(err) == "table" and not M.isNull(err.message) then
    return tostring(err.message)
  end
  if M.isNull(err) then
    return ""
  end
  return tostring(err)
end

function M.raiseErr(err)
  error(err, 0)
end

function M.raiseBoundaryErr(err)
  error(M.errMessage(err), 0)
end

function M.toDelayMs(ms)
  local n = M.toFiniteNumber(ms)
  if n == nil or n <= 0 then
    return 0
  end
  local ceiled = math.ceil(n)
  local maxDelay = M.toFiniteNumber(timers.maxDelayMs) or 2147483647
  if ceiled > maxDelay then
    ceiled = maxDelay
  end
  return M.truncInt(ceiled)
end

function M.nowMs()
  if timers.nowMs then
    return timers.nowMs()
  end
  return time.nowMs()
end

local WaitSlot = {}
WaitSlot.__index = WaitSlot

function WaitSlot:resolve(val)
  if self.done then
    return false
  end
  self.done = true
  self.ok = true
  self.value = val
  task.wakeup(self.token, val)
  return true
end

function WaitSlot:reject(err)
  if self.done then
    return false
  end
  self.done = true
  self.ok = false
  self.value = err
  task.interrupt(self.token, err)
  return true
end

function WaitSlot:wait(timeoutMs, timeoutMessage)
  if self.done then
    if self.ok then
      return self.value
    end
    M.raiseErr(self.value)
  end
  local ms = timeoutMs ~= nil and M.toDelayMs(timeoutMs) or nil
  if ms ~= nil and ms <= 0 then
    ms = nil
  end
  local ok, val = pcall(task.wait, self.token, ms)
  if ok then
    return val
  end
  if self.done then
    if self.ok then
      return self.value
    end
    M.raiseErr(self.value)
  end
  if type(val) == "table" and val.__codexError then
    M.raiseErr(val)
  end
  if ms ~= nil then
    self.done = true
    self.ok = false
    local err = M.newTimeoutError(
      timeoutMessage or ("operation timed out after " .. tostring(ms) .. "ms")
    )
    self.value = err
    M.raiseErr(err)
  end
  M.raiseErr(val)
end

function M.newWaitSlot()
  return setmetatable({
    token = {},
    done = false,
    ok = false,
    value = nil,
  }, WaitSlot)
end

function M.withTimeout(fn, timeoutMs, timeoutMessage, onTimeout)
  local ms = M.toDelayMs(timeoutMs)
  if ms <= 0 then
    return fn()
  end
  local slot = M.newWaitSlot()
  task.fork(function()
    local ok, val = pcall(fn)
    if ok then
      slot:resolve(val)
    else
      slot:reject(val)
    end
  end)
  local ok, val = pcall(slot.wait, slot, ms, timeoutMessage)
  if not ok then
    if type(onTimeout) == "function" then
      pcall(onTimeout, val)
    end
    M.raiseErr(val)
  end
  return val
end

function M.registerSecret(val)
  if type(val) ~= "string" or #M.trim(val) < 4 then
    return
  end
  pcall(function()
    if secrets and secrets.register then
      secrets.register(val)
    end
  end)
end

function M.resolveApiKey(config)
  local raw = ""
  pcall(function()
    if secrets and secrets.get then
      raw = secrets.get("apiKey") or secrets.get("api_key") or ""
    end
  end)
  if M.isNull(raw) or raw == "" then
    if type(config) == "table" then
      raw = M.nullOr(config.apiKey, nil) or M.nullOr(config.api_key, nil) or ""
    else
      raw = ""
    end
  end
  local key = type(raw) == "string" and M.trim(raw) or ""
  if key ~= "" then
    M.registerSecret(key)
  end
  return key
end

function M.resolveStartupTimeoutMs(_config, input)
  if type(input) == "table" and not M.isNull(input.startupTimeoutMs) then
    local fromInput = M.toFiniteNumber(input.startupTimeoutMs)
    if fromInput ~= nil and fromInput > 0 then
      return M.toDelayMs(fromInput)
    end
  end
  return M.DEFAULT_STARTUP_TIMEOUT_MS
end

function M.resolveShutdownTimeoutMs(_config, input)
  if type(input) == "table" and not M.isNull(input.shutdownTimeoutMs) then
    local fromInput = M.toFiniteNumber(input.shutdownTimeoutMs)
    if fromInput ~= nil and fromInput >= 0 then
      return M.toDelayMs(fromInput)
    end
  end
  return M.DEFAULT_SHUTDOWN_TIMEOUT_MS
end

function M.joinPath(dir, name)
  if M.isNull(dir) or dir == "" then
    return name
  end
  local hasBack = dir:find("\\", 1, true) ~= nil
  local hasFwd = dir:find("/", 1, true) ~= nil
  local sep = (hasBack and not hasFwd) and "\\" or "/"
  local last = dir:sub(-1)
  if last == "/" or last == "\\" then
    return dir .. name
  end
  return dir .. sep .. name
end

function M.normalizePath(p)
  if M.isNull(p) then
    return ""
  end
  local s = tostring(p):gsub("\\", "/")
  s = s:gsub("/+$", "")
  return s
end

function M.isImagePath(filePath)
  if M.isNull(filePath) then
    return false
  end
  local s = tostring(filePath):lower()
  local ext = s:match("%.[^%.]+$")
  if not ext then
    return false
  end
  return M.IMAGE_EXTENSIONS[ext] == true
end

function M.runCollect(command, args, env, cwd, timeoutMs)
  local execOpts = {
    command = command,
    args = M.newArray(args),
    env = env or {},
  }
  if not M.isNull(cwd) and cwd ~= "" then
    execOpts.cwd = tostring(cwd)
  end
  local tMs = M.toDelayMs(timeoutMs)
  if tMs > 0 then
    execOpts.timeoutMs = tMs
  end

  local ok, resOrErr = pcall(process.exec, execOpts)
  if not ok then
    return { code = -1, stdout = "", stderr = M.errMessage(resOrErr), timedOut = false }
  end

  local res = type(resOrErr) == "table" and resOrErr or {}
  local stdout = not M.isNull(res.stdout) and tostring(res.stdout) or ""
  local stderr = not M.isNull(res.stderr) and tostring(res.stderr) or ""
  local timedOut = res.timedOut == true
  local code = (not M.isNull(res.code) and type(res.code) == "number") and res.code or -1
  if timedOut then
    code = -1
    if stderr == "" then
      stderr = "timeout"
    end
  elseif code ~= 0 and stderr == "" and not M.isNull(res.error) then
    stderr = tostring(res.error)
  end
  return {
    code = code,
    stdout = stdout,
    stderr = stderr,
    timedOut = timedOut,
  }
end

function M.declineServerRequest(pkt)
  local method = type(pkt) == "table" and M.nullOr(pkt.method, nil) or nil
  local params = (type(pkt) == "table" and M.isPlainObject(pkt.params)) and pkt.params or {}
  if method == M.METHOD_COMMAND_APPROVAL or method == M.METHOD_FILE_APPROVAL then
    return { decision = "decline" }
  end
  if method == M.METHOD_PERMISSIONS_APPROVAL then
    return { permissions = {} }
  end
  if method == M.METHOD_USER_INPUT then
    local answers = {}
    local questions = M.isArray(params.questions) and params.questions or {}
    for _, q in ipairs(questions) do
      if type(q) == "table" and type(q.id) == "string" and M.startsWith(q.id, "mcp_tool_call_approval_") then
        answers[q.id] = { answers = M.newArray({ "__codex_mcp_decline__" }) }
      end
    end
    return { answers = answers }
  end
  if method == M.METHOD_ELICITATION then
    return { action = "decline", content = M.JSON_NULL }
  end
  M.raiseErr(M.newAppServerError("Unsupported Codex server request: " .. tostring(method), {
    code = -32601,
    failureReason = "protocol",
  }))
end

function M.parseApprovalDecision(rawDecision, allowedScopes)
  local s = M.trim(rawDecision):lower()
  if s == "approve" or s == "approved" or s == "approve:once" then
    return { approved = true, scope = "once" }
  end
  if s == "approve:session" then
    return {
      approved = true,
      scope = M.listContains(allowedScopes, "session") and "session" or "once",
    }
  end
  if s == "approve:always" then
    if M.listContains(allowedScopes, "always") then
      return { approved = true, scope = "always" }
    end
    if M.listContains(allowedScopes, "session") then
      return { approved = true, scope = "session" }
    end
    return { approved = true, scope = "once" }
  end
  return { approved = false, scope = nil }
end

function M.formatToolName(item)
  if M.isNonEmpty(item.server) and M.isNonEmpty(item.tool) then
    return tostring(item.server) .. "/" .. tostring(item.tool)
  end
  if M.isNonEmpty(item.tool) then
    return tostring(item.tool)
  end
  if M.isNonEmpty(item.name) then
    return tostring(item.name)
  end
  if type(item.command) == "string" then
    local trimmed = M.trim(item.command)
    if trimmed ~= "" then
      local first = trimmed:match("^(%S+)")
      if first and first ~= "" then
        return first
      end
    end
  end
  return (type(item.type) == "string" and M.TOOL_TYPE_NAMES[item.type]) or "tool"
end

local function requireStringField(obj, field, ctx)
  local v = obj[field]
  if type(v) ~= "string" then
    M.raiseErr(M.newProtocolError(ctx .. "." .. field .. " must be a string"))
  end
  return v
end

local function requireNullableStringField(obj, field, ctx)
  local v = obj[field]
  if v == nil then
    M.raiseErr(M.newProtocolError(ctx .. " missing required field " .. field))
  end
  if M.isNull(v) then
    return M.JSON_NULL
  end
  if type(v) ~= "string" then
    M.raiseErr(M.newProtocolError(ctx .. "." .. field .. " must be a string or null"))
  end
  return v
end

local function requireNullableIntField(obj, field, ctx)
  local v = obj[field]
  if v == nil then
    M.raiseErr(M.newProtocolError(ctx .. " missing required field " .. field))
  end
  if M.isNull(v) then
    return M.JSON_NULL
  end
  if not M.isStrictInt(v) then
    M.raiseErr(M.newProtocolError(ctx .. "." .. field .. " must be an integer or null"))
  end
  return v
end

function M.formatToolDetail(item, name)
  local itemType = item.type
  if itemType == "commandExecution" then
    local command = requireStringField(item, "command", "commandExecution")
    local cwd = requireNullableStringField(item, "cwd", "commandExecution")
    local exitCode = requireNullableIntField(item, "exitCode", "commandExecution")
    local output = requireNullableStringField(item, "aggregatedOutput", "commandExecution")
    if not M.isArray(item.commandActions) then
      M.raiseErr(M.newProtocolError("commandExecution.commandActions must be an array"))
    end
    local actions = M.newArray()
    for _, a in ipairs(item.commandActions) do
      if not M.isPlainObject(a) then
        M.raiseErr(M.newProtocolError("commandExecution.commandActions entry must be an object"))
      end
      if type(a.type) ~= "string" or M.COMMAND_ACTIONS[a.type] == nil then
        M.raiseErr(M.newProtocolError("Unsupported commandExecution action type: " .. tostring(a.type)))
      end
      local actCmd = requireStringField(a, "command", "commandExecution.action")
      local entry = {
        kind = M.COMMAND_ACTIONS[a.type],
        command = actCmd,
      }
      if not M.isNull(a.path) then
        if type(a.path) ~= "string" then
          M.raiseErr(M.newProtocolError("commandExecution.action.path must be a string"))
        end
        entry.path = a.path
      end
      if not M.isNull(a.query) then
        if type(a.query) ~= "string" then
          M.raiseErr(M.newProtocolError("commandExecution.action.query must be a string"))
        end
        entry.query = a.query
      end
      actions[#actions + 1] = entry
    end
    return {
      kind = "command",
      command = command,
      cwd = cwd,
      exitCode = exitCode,
      output = output,
      actions = actions,
    }
  end

  if itemType == "mcpToolCall" then
    local server = requireStringField(item, "server", "mcpToolCall")
    local tool = requireStringField(item, "tool", "mcpToolCall")
    if item.arguments == nil then
      M.raiseErr(M.newProtocolError("mcpToolCall missing required field arguments"))
    end
    if item.result == nil then
      M.raiseErr(M.newProtocolError("mcpToolCall missing required field result"))
    end
    local resultText = nil
    if not M.isNull(item.result) then
      if not M.isPlainObject(item.result) or not M.isArray(item.result.content) then
        M.raiseErr(M.newProtocolError("mcpToolCall.result.content must be an array"))
      end
      local texts = {}
      for _, b in ipairs(item.result.content) do
        if not M.isPlainObject(b) or type(b.type) ~= "string" then
          M.raiseErr(M.newProtocolError("mcpToolCall.result.content block must have string type"))
        end
        if b.type == "text" then
          if type(b.text) ~= "string" then
            M.raiseErr(M.newProtocolError("mcpToolCall.result.content text block missing string text"))
          end
          texts[#texts + 1] = b.text
        end
      end
      if #texts > 0 then
        local joined = table.concat(texts, "\n")
        if joined ~= "" then
          resultText = joined
        end
      end
    end
    return {
      kind = "mcp",
      server = server,
      tool = tool,
      arguments = M.nullOr(item.arguments, M.JSON_NULL),
      result = resultText ~= nil and resultText or M.JSON_NULL,
    }
  end

  if itemType == "fileChange" then
    if not M.isArray(item.changes) then
      M.raiseErr(M.newProtocolError("fileChange.changes must be an array"))
    end
    local changes = M.newArray()
    for _, c in ipairs(item.changes) do
      if not M.isPlainObject(c) or type(c.path) ~= "string" then
        M.raiseErr(M.newProtocolError("fileChange.changes entry missing string path"))
      end
      if not M.isPlainObject(c.kind) or type(c.kind.type) ~= "string" then
        M.raiseErr(M.newProtocolError("fileChange.changes entry missing kind.type"))
      end
      local cKind = c.kind.type
      if cKind ~= "add" and cKind ~= "delete" and cKind ~= "update" then
        M.raiseErr(M.newProtocolError("Unsupported fileChange kind.type: " .. tostring(cKind)))
      end
      changes[#changes + 1] = { path = c.path, kind = cKind }
    end
    return { kind = "change", changes = changes }
  end

  if itemType == "webSearch" then
    local act = item.action
    if M.isPlainObject(act) then
      if act.type == "search" and act.query ~= nil then
        local q = requireNullableStringField(act, "query", "webSearch.action")
        return { kind = "web", action = "search", query = q }
      end
      if act.type == "openPage" and act.url ~= nil then
        local u = requireNullableStringField(act, "url", "webSearch.action")
        return { kind = "web", action = "open", url = u }
      end
      if act.type == "findInPage" and act.url ~= nil and act.pattern ~= nil then
        local u = requireNullableStringField(act, "url", "webSearch.action")
        local pat = requireNullableStringField(act, "pattern", "webSearch.action")
        return {
          kind = "web",
          action = "find",
          url = u,
          query = pat,
        }
      end
    end
    local q = requireNullableStringField(item, "query", "webSearch")
    return {
      kind = "web",
      action = "search",
      query = (q ~= M.JSON_NULL and q ~= "") and q or M.JSON_NULL,
    }
  end

  if itemType == "imageView" then
    local p = requireNullableStringField(item, "path", "imageView")
    return { kind = "file", action = "read", path = p }
  end

  if itemType == "collabAgentToolCall" then
    local prompt = requireNullableStringField(item, "prompt", "collabAgentToolCall")
    return { kind = "agent", description = prompt }
  end

  local output = M.nullOr(item.result, nil)
  if output == nil then
    output = M.nullOr(item.output, nil)
  end
  if output == nil then
    output = M.nullOr(item.contentItems, nil)
  end
  return {
    kind = "other",
    name = name,
    input = M.nullOr(item.arguments, M.JSON_NULL),
    output = output ~= nil and output or M.JSON_NULL,
  }
end

local function requireNonNegInt(obj, field, ctxName)
  local v = obj[field]
  if not M.isStrictInt(v) or v < 0 then
    M.raiseErr(M.newProtocolError(ctxName .. "." .. field .. " must be a non-negative integer"))
  end
  return v
end

local function optionalNonNegInt(obj, field, ctxName)
  local v = obj[field]
  if M.isNull(v) then
    return nil
  end
  if not M.isStrictInt(v) or v < 0 then
    M.raiseErr(M.newProtocolError(ctxName .. "." .. field .. " must be a non-negative integer"))
  end
  return v
end

function M.normalizeTokenUsage(raw, ctxName)
  local label = ctxName or "tokenUsage"
  if not M.isPlainObject(raw) then
    M.raiseErr(M.newProtocolError(label .. " must be an object"))
  end
  local rawInput = requireNonNegInt(raw, "inputTokens", label)
  local cachedInput = requireNonNegInt(raw, "cachedInputTokens", label)
  local outputTokens = requireNonNegInt(raw, "outputTokens", label)
  local totalTokens = requireNonNegInt(raw, "totalTokens", label)
  local out = {
    inputTokens = math.max(0, rawInput - cachedInput),
    cachedInputTokens = cachedInput,
    outputTokens = outputTokens,
    totalTokens = totalTokens,
  }
  local cacheWrite = optionalNonNegInt(raw, "cacheWriteInputTokens", label)
  if cacheWrite ~= nil then
    out.cacheWriteInputTokens = cacheWrite
  end
  local reasoningOut = optionalNonNegInt(raw, "reasoningOutputTokens", label)
  if reasoningOut ~= nil then
    out.reasoningOutputTokens = reasoningOut
  end
  return out
end

function M.mapMcpState(item)
  if not M.isPlainObject(item) then
    M.raiseErr(M.newProtocolError("Codex MCP server entry must be an object"))
  end
  local connection = ""
  local errText = ""
  if M.isNonEmpty(item.toolsError) then
    connection = "failed"
    errText = tostring(item.toolsError)
  else
    local runtimeStatus = M.nullOr(item.runtimeStatus, nil)
    if runtimeStatus == "failed" or runtimeStatus == "cancelled" then
      connection = "failed"
      errText = tostring(runtimeStatus)
    elseif type(runtimeStatus) == "string" and M.MCP_CONNECTION_MAP[runtimeStatus] then
      connection = M.MCP_CONNECTION_MAP[runtimeStatus]
    end
  end

  if item.authStatus == nil then
    M.raiseErr(M.newProtocolError("Codex MCP server entry missing authStatus"))
  end
  local auth = ""
  local authStatus = M.nullOr(item.authStatus, nil)
  if authStatus ~= nil and type(authStatus) ~= "string" then
    M.raiseErr(M.newProtocolError("Codex MCP server entry authStatus must be a string or null"))
  end
  if type(authStatus) == "string" and M.MCP_AUTH_MAP[authStatus] then
    auth = M.MCP_AUTH_MAP[authStatus]
  end

  local status = connection ~= "" and connection or auth
  return connection, auth, status, errText
end

function M.mapMcpStatus(item)
  local _, _, status, errText = M.mapMcpState(item)
  return status, errText
end

function M.buildTurnInputs(input)
  local inputText = (type(input) == "table" and not M.isNull(input.inputText)) and tostring(input.inputText) or ""
  local inputs = M.newArray({ { type = "text", text = inputText } })
  local seenPaths = {}
  local normalized = {}

  local function collectList(list)
    if not M.isArray(list) then
      return
    end
    for _, att in ipairs(list) do
      local p = nil
      local mt = ""
      if type(att) == "string" then
        p = att
      elseif type(att) == "table" then
        p = M.nullOr(att.path, nil)
        local rawMt = M.nullOr(att.mediaType, nil) or M.nullOr(att.media_type, nil)
        mt = rawMt ~= nil and tostring(rawMt) or ""
      end
      if type(p) == "string" and p ~= "" and not seenPaths[p] then
        seenPaths[p] = true
        normalized[#normalized + 1] = { path = p, mediaType = mt }
      end
    end
  end

  if type(input) == "table" then
    collectList(input.attachmentDetails)
    collectList(input.attachments)
  end

  for _, att in ipairs(normalized) do
    local mt = M.trim(att.mediaType):lower()
    local isImg
    if mt ~= "" then
      isImg = M.startsWith(mt, "image/")
    else
      isImg = M.isImagePath(att.path)
    end
    if isImg then
      inputs[#inputs + 1] = { type = "localImage", path = att.path }
    else
      inputs[#inputs + 1] = { type = "text", text = "Attached file: " .. att.path }
    end
  end

  return inputs
end

local function validateQuotaWindow(w)
  if M.isNull(w) then
    return nil, true
  end
  if not M.isPlainObject(w) then
    return nil, false
  end
  if not M.isStrictInt(w.usedPercent) then
    return nil, false
  end
  local durationMinutes = nil
  local durationSeconds = nil
  if not M.isNull(w.windowDurationMins) then
    if not M.isStrictInt(w.windowDurationMins) then
      return nil, false
    end
    durationMinutes = w.windowDurationMins
    durationSeconds = durationMinutes * 60
  end
  local resetsAtMs = nil
  if not M.isNull(w.resetsAt) then
    if not M.isStrictInt(w.resetsAt) then
      return nil, false
    end
    resetsAtMs = w.resetsAt * 1000
  end
  return {
    remainingPercent = math.max(0, 100 - w.usedPercent),
    durationMinutes = durationMinutes,
    durationSeconds = durationSeconds,
    resetsAtMs = resetsAtMs,
  }, true
end

local function validateQuotaBucket(b)
  if not M.isPlainObject(b) then
    return nil, false
  end
  if not M.isNull(b.limitName) and type(b.limitName) ~= "string" then
    return nil, false
  end
  if not M.isNull(b.normalModelSlug) and type(b.normalModelSlug) ~= "string" then
    return nil, false
  end
  local primary, pOk = validateQuotaWindow(b.primary)
  if not pOk then
    return nil, false
  end
  local secondary, sOk = validateQuotaWindow(b.secondary)
  if not sOk then
    return nil, false
  end
  return {
    limitName = M.nullOr(b.limitName, nil),
    normalModelSlug = M.nullOr(b.normalModelSlug, nil),
    primary = primary,
    secondary = secondary,
  }, true
end

function M.parseQuotaSnapshot(rl, observedAtMs)
  if not M.isPlainObject(rl) then
    return nil
  end
  local primaryBucket, primaryOk = validateQuotaBucket(rl.rateLimits)
  if not primaryOk then
    return nil
  end

  local bucketEntries = {}
  if not M.isNull(rl.rateLimitsByLimitId) then
    if not M.isPlainObject(rl.rateLimitsByLimitId) then
      return nil
    end
    local keys = M.sortedKeys(rl.rateLimitsByLimitId)
    for _, k in ipairs(keys) do
      if tostring(k) == "codex" or tostring(k) == "default" then
        local validated, ok = validateQuotaBucket(rl.rateLimitsByLimitId[k])
        if not ok then
          return nil
        end
        bucketEntries[#bucketEntries + 1] = { tostring(k), validated }
      end
    end
    for _, k in ipairs(keys) do
      if tostring(k) ~= "codex" and tostring(k) ~= "default" then
        local validated, ok = validateQuotaBucket(rl.rateLimitsByLimitId[k])
        if not ok then
          return nil
        end
        bucketEntries[#bucketEntries + 1] = { tostring(k), validated }
      end
    end
  end
  if #bucketEntries == 0 then
    bucketEntries = { { "default", primaryBucket } }
  end

  local windows = M.newArray()
  for _, entry in ipairs(bucketEntries) do
    local bucketId, bucket = entry[1], entry[2]
    local displayName = ""
    if M.isNonEmpty(bucket.limitName) then
      displayName = bucket.limitName
    elseif M.isNonEmpty(bucket.normalModelSlug) then
      displayName = bucket.normalModelSlug
    elseif bucketId ~= "default" and bucketId ~= "codex" and bucketId ~= "" then
      displayName = bucketId
    end
    local group = (M.isNonEmpty(bucket.limitName) and bucket.limitName)
      or (M.isNonEmpty(bucket.normalModelSlug) and bucket.normalModelSlug)
      or (M.isNonEmpty(bucketId) and bucketId)
      or "default"
    local slots = {
      { "primary", bucket.primary },
      { "secondary", bucket.secondary },
    }
    for _, slot in ipairs(slots) do
      local slotName, w = slot[1], slot[2]
      if w ~= nil then
        local win = {
          key = bucketId .. ":" .. slotName,
          label = displayName,
          group = group,
          name = displayName,
          remainingPercent = w.remainingPercent,
        }
        if w.durationSeconds ~= nil then
          win.durationSeconds = w.durationSeconds
        end
        if w.durationMinutes ~= nil then
          win.durationMinutes = w.durationMinutes
        end
        if w.resetsAtMs ~= nil then
          win.resetsAtMs = w.resetsAtMs
        end
        windows[#windows + 1] = win
      end
    end
  end

  if #windows > 0 then
    return { observedAtMs = observedAtMs, windows = windows }
  end
  return nil
end

return M
