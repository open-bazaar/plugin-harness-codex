-- Official Codex CLI (app-server stdio JSON-RPC) harness plugin for Bazaar Compute 0.4.

local log = require("bazaar.log")
local time = require("bazaar.time")
local P = require("./protocol")
local S = require("./server")

local sessions = {}
local sessionSpecs = {}
local reconcilingSessions = {}
local lastKnownWorkspace = ""

local function inspect(ctx, config)
  local env = {}
  local apiKey = P.resolveApiKey(config)
  if apiKey ~= "" then
    env.OPENAI_API_KEY = apiKey
  end

  local workspace = tostring((type(ctx) == "table" and P.isNonEmpty(ctx.workspace) and ctx.workspace) or lastKnownWorkspace or "")
  local startupTimeoutMs = P.resolveStartupTimeoutMs(config)
  local shutdownTimeoutMs = P.resolveShutdownTimeoutMs(config)

  local ver = P.runCollect(
    "codex",
    { "--version" },
    env,
    workspace,
    math.min(startupTimeoutMs, P.DEFAULT_VERSION_TIMEOUT_MS)
  )
  local verOut = P.trim(ver.stdout)
  if ver.code ~= 0 or verOut == "" then
    local verErr = P.trim(ver.stderr)
    return {
      available = false,
      error = verErr ~= "" and verErr or ("codex --version exited (" .. tostring(ver.code) .. ")"),
    }
  end
  local version = verOut:match("(%S+)$") or "unknown"

  local models = P.newArray()
  local skills = P.newArray()
  local mcpServers = P.newArray()
  local skillErrors = {}
  local srv = nil

  local ok, err = pcall(function()
    srv = S.spawnAppServer({
      localId = "codex-inspect",
      workspace = workspace,
      env = env,
      startupTimeoutMs = startupTimeoutMs,
      shutdownTimeoutMs = shutdownTimeoutMs,
      autoDeclineRequests = true,
      emitSessionLifecycle = false,
    })
    srv:initialize(startupTimeoutMs)

    -- 1. Paginated model/list
    local seenModelCursors = {}
    local cursor = nil
    while true do
      local page = srv:request(
        "model/list",
        { cursor = cursor ~= nil and cursor or P.JSON_NULL },
        startupTimeoutMs
      )
      if not P.isPlainObject(page) or not P.isArray(page.data) then
        P.raiseErr(P.newProtocolError("Codex model/list response missing data array"))
      end
      for _, item in ipairs(page.data) do
        if not P.isPlainObject(item) then
          P.raiseErr(P.newProtocolError("Codex model/list entry must be an object"))
        end
        if not P.isNull(item.hidden) and type(item.hidden) ~= "boolean" then
          P.raiseErr(P.newProtocolError("Codex model/list entry hidden must be a boolean"))
        end
        if item.hidden ~= true then
          if type(item.model) ~= "string" or item.model == "" then
            P.raiseErr(P.newProtocolError("Codex model/list entry missing string model"))
          end
          if type(item.displayName) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex model/list entry missing string displayName"))
          end
          if not P.isArray(item.supportedReasoningEfforts) then
            P.raiseErr(P.newProtocolError("Codex model/list entry missing supportedReasoningEfforts array"))
          end
          local efforts = P.newArray()
          for _, opt in ipairs(item.supportedReasoningEfforts) do
            if not P.isPlainObject(opt) or type(opt.reasoningEffort) ~= "string" or opt.reasoningEffort == "" then
              P.raiseErr(P.newProtocolError("Codex model/list effort option missing string reasoningEffort"))
            end
            efforts[#efforts + 1] = opt.reasoningEffort
          end
          if item.defaultReasoningEffort == nil or (not P.isNull(item.defaultReasoningEffort) and type(item.defaultReasoningEffort) ~= "string") then
            P.raiseErr(P.newProtocolError("Codex model/list entry missing defaultReasoningEffort"))
          end
          if type(item.isDefault) ~= "boolean" then
            P.raiseErr(P.newProtocolError("Codex model/list entry missing boolean isDefault"))
          end
          local entry = {
            id = item.model,
            name = item.displayName,
            efforts = efforts,
            default = item.isDefault,
          }
          if P.isNonEmpty(item.defaultReasoningEffort) then
            entry.defaultEffort = item.defaultReasoningEffort
          end
          models[#models + 1] = entry
        end
      end
      local nextCursor = P.nullOr(page.nextCursor, nil)
      if nextCursor == nil or seenModelCursors[nextCursor] then
        break
      end
      seenModelCursors[nextCursor] = true
      cursor = nextCursor
    end

    -- 2. skills/list
    local skillsParams = workspace ~= "" and { cwds = P.newArray({ workspace }) } or {}
    local skillsRes = srv:request("skills/list", skillsParams, startupTimeoutMs)
    if not P.isPlainObject(skillsRes) or not P.isArray(skillsRes.data) then
      P.raiseErr(P.newProtocolError("Codex skills/list response missing data array"))
    end
    for _, entry in ipairs(skillsRes.data) do
      if not P.isPlainObject(entry) then
        P.raiseErr(P.newProtocolError("Codex skills/list data entry must be an object"))
      end
      if not P.isArray(entry.skills) then
        P.raiseErr(P.newProtocolError("Codex skills/list entry missing skills array"))
      end
      for _, skill in ipairs(entry.skills) do
        if not P.isPlainObject(skill) then
          P.raiseErr(P.newProtocolError("Codex skills/list skill entry must be an object"))
        end
        if not P.isNull(skill.enabled) and type(skill.enabled) ~= "boolean" then
          P.raiseErr(P.newProtocolError("Codex skills/list skill.enabled must be a boolean"))
        end
        if skill.enabled ~= false then
          if type(skill.name) ~= "string" or skill.name == "" then
            P.raiseErr(P.newProtocolError("Codex skills/list skill missing string name"))
          end
          if type(skill.scope) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex skills/list skill missing string scope"))
          end
          local scope = P.SKILL_SCOPE_MAP[skill.scope] or "system"
          local ifaceShort = nil
          if P.isPlainObject(skill.interface) then
            ifaceShort = P.nullOr(skill.interface.shortDescription, nil)
          end
          local description = (P.isNonEmpty(ifaceShort) and ifaceShort)
            or (P.isNonEmpty(skill.shortDescription) and skill.shortDescription)
            or skill.description
          if type(description) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex skills/list skill missing string description"))
          end
          skills[#skills + 1] = {
            name = skill.name,
            scope = scope,
            description = description,
          }
        end
      end
      if not P.isNull(entry.errors) then
        if not P.isArray(entry.errors) then
          P.raiseErr(P.newProtocolError("Codex skills/list entry.errors must be an array"))
        end
        for _, errItem in ipairs(entry.errors) do
          if not P.isPlainObject(errItem) or type(errItem.message) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex skills/list error entry missing string message"))
          end
          skillErrors[#skillErrors + 1] = errItem.message
        end
      end
    end

    -- 3. Paginated mcpServerStatus/list
    local seenMcpCursors = {}
    cursor = nil
    while true do
      local page = srv:request(
        "mcpServerStatus/list",
        { cursor = cursor ~= nil and cursor or P.JSON_NULL },
        startupTimeoutMs
      )
      if not P.isPlainObject(page) or not P.isArray(page.data) then
        P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list response missing data array"))
      end
      for _, item in ipairs(page.data) do
        if not P.isPlainObject(item) then
          P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list entry must be an object"))
        end
        if type(item.name) ~= "string" or item.name == "" then
          P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list entry missing string name"))
        end
        local connection, auth, status, errText = P.mapMcpState(item)
        if not P.isPlainObject(item.tools) then
          P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list entry tools must be an object"))
        end
        local tools = P.newArray()
        for _, k in ipairs(P.sortedKeys(item.tools)) do
          local t = item.tools[k]
          if not P.isPlainObject(t) or type(t.name) ~= "string" or t.name == "" then
            P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list tool entry missing string name"))
          end
          if not P.isNull(t.description) and type(t.description) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list tool description must be a string or null"))
          end
          if not P.isPlainObject(t.inputSchema) then
            P.raiseErr(P.newProtocolError("Codex mcpServerStatus/list tool entry missing object inputSchema"))
          end
          local toolEntry = {
            name = t.name,
            parameters = t.inputSchema,
          }
          if P.isNonEmpty(t.description) then
            toolEntry.description = t.description
          end
          tools[#tools + 1] = toolEntry
        end
        local serverEntry = {
          name = item.name,
          tools = tools,
        }
        if connection ~= "" then
          serverEntry.connection = connection
        end
        if auth ~= "" then
          serverEntry.auth = auth
        end
        if status ~= "" then
          serverEntry.status = status
        end
        if errText ~= "" then
          serverEntry.error = errText
        end
        mcpServers[#mcpServers + 1] = serverEntry
      end
      local nextCursor = P.nullOr(page.nextCursor, nil)
      if nextCursor == nil or seenMcpCursors[nextCursor] then
        break
      end
      seenMcpCursors[nextCursor] = true
      cursor = nextCursor
    end
  end)

  if srv then
    pcall(function()
      srv:close(shutdownTimeoutMs)
    end)
  end

  if ok then
    local out = {
      available = true,
      version = version,
      models = models,
      skills = skills,
      mcpServers = mcpServers,
    }
    if #skillErrors > 0 then
      out.error = table.concat(skillErrors, "\n")
    end
    return out
  end

  local msg = P.errMessage(err)
  return {
    available = true,
    version = version,
    models = models,
    skills = skills,
    mcpServers = mcpServers,
    error = msg ~= "" and msg or "Codex inspection failed",
  }
end

local function readQuota(ctx, config)
  local env = {}
  local apiKey = P.resolveApiKey(config)
  if apiKey ~= "" then
    env.OPENAI_API_KEY = apiKey
  end

  local workspace = tostring((type(ctx) == "table" and P.isNonEmpty(ctx.workspace) and ctx.workspace) or lastKnownWorkspace or "")
  local startupTimeoutMs = P.resolveStartupTimeoutMs(config)
  local shutdownTimeoutMs = P.resolveShutdownTimeoutMs(config)

  local srv = nil
  local ok, result = pcall(function()
    srv = S.spawnAppServer({
      localId = "codex-quota-probe",
      workspace = workspace,
      env = env,
      startupTimeoutMs = startupTimeoutMs,
      shutdownTimeoutMs = shutdownTimeoutMs,
      autoDeclineRequests = true,
      emitSessionLifecycle = false,
    })
    srv:initialize(startupTimeoutMs)
    local rl = srv:request("account/rateLimits/read", {}, startupTimeoutMs)
    local observedAtMs = time.nowMs()
    return P.parseQuotaSnapshot(rl, observedAtMs)
  end)

  if srv then
    pcall(function()
      srv:close(shutdownTimeoutMs)
    end)
  end

  if not ok then
    return nil
  end
  return result
end

-- Shared 0.3 Connection.open parity (contrib-codex/runtime.py:621-664):
-- Spawns a Codex app-server with SourceAudit, runs initialize + strict fs/watch on
-- workspace and codexHome, and retries once with a fresh process on timeout.
local function openInitializedServer(spec, opts)
  local o = type(opts) == "table" and opts or {}
  local isClosed = o.isClosed
  local onSpawned = o.onSpawned
  local closeTimeoutMs = o.closeTimeoutMs ~= nil and o.closeTimeoutMs or spec.shutdownTimeoutMs
  local initTimeoutMs = spec.startupTimeoutMs

  for attempt = 1, 2 do
    if isClosed and isClosed() then
      P.raiseErr(P.newAppServerUnavailable("Codex session was closed during initialization"))
    end
    local srv = S.spawnAppServer({
      localId = spec.localId,
      workspace = spec.workspace,
      env = spec.env,
      emit = spec.emit,
      sandboxPolicy = spec.sandboxPolicy,
      configuredModel = spec.configuredModel,
      configuredEffort = spec.configuredEffort,
      startupTimeoutMs = initTimeoutMs,
      shutdownTimeoutMs = spec.shutdownTimeoutMs,
      autoDeclineRequests = false,
      emitSessionLifecycle = true,
      auditSource = true,
      providerSessionId = spec.threadId,
    })
    if onSpawned then
      onSpawned(srv)
    end

    local initOk, initErr = pcall(function()
      local initRes = srv:initialize(initTimeoutMs)
      if not P.isPlainObject(initRes) or type(initRes.codexHome) ~= "string" or initRes.codexHome == "" then
        P.raiseErr(P.newProtocolError("Codex initialize response missing codexHome"))
      end
      srv.codexHome = initRes.codexHome
      srv:startWatches(initTimeoutMs)
    end)
    if initOk then
      if isClosed and isClosed() then
        pcall(function()
          srv:close(closeTimeoutMs)
        end)
        if onSpawned then
          onSpawned(nil)
        end
        P.raiseErr(P.newAppServerUnavailable("Codex session was closed during initialization"))
      end
      if P.isNonEmpty(spec.threadId) then
        srv.threadId = spec.threadId
      end
      return srv
    end

    pcall(function()
      srv:close(closeTimeoutMs)
    end)
    if onSpawned then
      onSpawned(nil)
    end

    if isClosed and isClosed() then
      P.raiseErr(P.newAppServerUnavailable("Codex session was closed during initialization"))
    end

    local isTimeout = type(initErr) == "table" and initErr.isTimeout == true
    if not isTimeout or attempt == 2 then
      P.raiseErr(initErr)
    end
    log.warn("Retrying Codex initialization after timeout", {
      sessionId = spec.localId,
      attempt = attempt,
    })
  end
end

local function openSession(_ctx, config, input, emit)
  local cfg = type(config) == "table" and config or {}
  local inp = type(input) == "table" and input or {}
  local env = {}
  if type(inp.env) == "table" then
    for k, v in pairs(inp.env) do
      if not P.isNull(v) then
        env[k] = v
      end
    end
  end
  if P.isNonEmpty(env.BCN_SESSION_TOKEN) then
    P.registerSecret(tostring(env.BCN_SESSION_TOKEN))
  end
  local apiKey = P.resolveApiKey(cfg)
  if apiKey ~= "" then
    env.OPENAI_API_KEY = apiKey
  end

  local localId = P.isNonEmpty(inp.sessionId)
    and tostring(inp.sessionId)
    or ("codex-" .. tostring(time.nowMs()))
  local workspace = not P.isNull(inp.workspace) and tostring(inp.workspace) or ""
  if workspace ~= "" then
    lastKnownWorkspace = workspace
  end

  local sandboxPolicy = inp.sandboxPolicy == "danger-full-access"
    and "danger-full-access"
    or "workspace-write"
  local configuredModel = P.isNonEmpty(cfg.model) and tostring(cfg.model) or nil
  local configuredEffort = P.isNonEmpty(cfg.effort) and tostring(cfg.effort) or nil
  local startupTimeoutMs = P.resolveStartupTimeoutMs(cfg, inp)
  local shutdownTimeoutMs = P.resolveShutdownTimeoutMs(cfg, inp)

  local developerInstructions = ""
  if P.isArray(inp.instructions) then
    local parts = {}
    for _, s in ipairs(inp.instructions) do
      if not P.isNull(s) then
        parts[#parts + 1] = tostring(s)
      end
    end
    developerInstructions = table.concat(parts, "\n\n")
  elseif not P.isNull(inp.instructions) then
    developerInstructions = tostring(inp.instructions)
  end

  -- Close any superseded session or in-flight reconciliation with the same localId.
  local prevRec = reconcilingSessions[localId]
  if prevRec then
    prevRec.closed = true
    reconcilingSessions[localId] = nil
    local recSrv = prevRec.srv
    prevRec.srv = nil
    if recSrv then
      pcall(function()
        recSrv:close(shutdownTimeoutMs)
      end)
    end
  end
  local previous = sessions[localId]
  if previous then
    sessions[localId] = nil
    pcall(function()
      previous:close(shutdownTimeoutMs)
    end)
  end

  local spec = {
    localId = localId,
    workspace = workspace,
    env = env,
    emit = emit,
    sandboxPolicy = sandboxPolicy,
    configuredModel = configuredModel,
    configuredEffort = configuredEffort,
    startupTimeoutMs = startupTimeoutMs,
    shutdownTimeoutMs = shutdownTimeoutMs,
    developerInstructions = developerInstructions,
    threadId = nil,
    lastTurnPair = nil,
  }

  local openOk, srvOrErr = pcall(openInitializedServer, spec, {
    closeTimeoutMs = shutdownTimeoutMs,
  })
  if not openOk then
    P.raiseBoundaryErr(srvOrErr)
  end
  local srv = srvOrErr

  local ok, resultOrErr = pcall(function()
    local threadParams = {
      cwd = workspace,
      model = configuredModel ~= nil and configuredModel or P.JSON_NULL,
      developerInstructions = developerInstructions,
      approvalPolicy = "on-request",
      sandbox = sandboxPolicy,
    }

    local threadRes
    if P.isNonEmpty(inp.resumeSessionId) then
      local expectedThreadId = tostring(inp.resumeSessionId)
      local resumeParams = { threadId = expectedThreadId }
      for k, v in pairs(threadParams) do
        resumeParams[k] = v
      end
      threadRes = srv:request("thread/resume", resumeParams, startupTimeoutMs)
      if not P.isPlainObject(threadRes) or not P.isPlainObject(threadRes.thread) or type(threadRes.thread.id) ~= "string" or threadRes.thread.id == "" then
        P.raiseErr(P.newProtocolError("Codex thread/resume response missing thread.id"))
      end
      if threadRes.thread.id ~= expectedThreadId then
        P.raiseErr(P.newAppServerError(
          "Codex resumed a different provider thread (expected "
            .. expectedThreadId
            .. ", got "
            .. threadRes.thread.id
            .. ")",
          { failureReason = "state_mismatch", reconcile = false }
        ))
      end
      if type(threadRes.model) ~= "string" then
        P.raiseErr(P.newProtocolError("Codex thread/resume response missing string model"))
      end
      srv.threadId = threadRes.thread.id
      srv.model = threadRes.model
    else
      threadRes = srv:request("thread/start", threadParams, startupTimeoutMs)
      if not P.isPlainObject(threadRes) or not P.isPlainObject(threadRes.thread) or type(threadRes.thread.id) ~= "string" or threadRes.thread.id == "" then
        P.raiseErr(P.newProtocolError("Codex thread/start response missing thread.id"))
      end
      if type(threadRes.model) ~= "string" then
        P.raiseErr(P.newProtocolError("Codex thread/start response missing string model"))
      end
      srv.threadId = threadRes.thread.id
      srv.model = threadRes.model
    end

    spec.threadId = srv.threadId
    sessions[localId] = srv
    sessionSpecs[localId] = spec
    if emit then
      emit({
        type = "session_started",
        sessionId = localId,
        providerSessionId = srv.threadId,
        providerThreadId = srv.threadId,
        model = srv.model,
        metadata = {
          provider = "codex",
          providerThreadId = srv.threadId,
          provider_session_id = srv.threadId,
        },
      })
    end
    return {
      sessionId = localId,
      providerSessionId = srv.threadId,
      providerThreadId = srv.threadId,
      model = srv.model,
    }
  end)

  if not ok then
    pcall(function()
      srv:close(shutdownTimeoutMs)
    end)
    P.raiseBoundaryErr(resultOrErr)
  end
  return resultOrErr
end

local function settleTurnWaiter(srv, message)
  if srv and srv.turnWaiter ~= nil then
    local w = srv.turnWaiter
    srv.turnWaiter = nil
    w:reject(P.newAppServerUnavailable(message))
  end
end

-- 0.3 parity (contrib-codex/runtime.py:958-1128): reconcileSession verifies/reopens the
-- Codex app-server connection (reusing the two-attempt initialize+fs/watch spawn retry)
-- via thread/read, re-attaching a matching active turn or calling thread/resume on
-- idle/notLoaded threads.
local function reconcileSession(sessionId, input)
  if reconcilingSessions[sessionId] ~= nil then
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "Codex session reconciliation is already in progress",
      reconcile = true,
    }
  end
  local inp = type(input) == "table" and input or {}
  local reqTurnId = P.isNonEmpty(inp.turnId) and tostring(inp.turnId) or nil
  local spec = sessionSpecs[sessionId]
  local srv = sessions[sessionId]
  local existingSrv = srv
  sessions[sessionId] = nil

  local threadId = (srv and P.isNonEmpty(srv.threadId) and srv.threadId)
    or (spec and P.isNonEmpty(spec.threadId) and spec.threadId)
    or nil
  if not P.isNonEmpty(threadId) then
    if srv then
      pcall(function()
        srv:close(spec and spec.shutdownTimeoutMs or nil)
      end)
    end
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "state_mismatch",
      error = "The Codex session has no provider thread to reconcile",
      reconcile = false,
    }
  end
  if not spec then
    if srv then
      pcall(function()
        srv:close()
      end)
    end
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "No session input owns this Codex session",
      reconcile = false,
    }
  end
  local lastTurnPair = (srv and srv.lastTurnPair) or spec.lastTurnPair
  local timeoutMs = spec.startupTimeoutMs
  local rawTimeout = P.toFiniteNumber(inp.timeoutMs)
  if rawTimeout ~= nil and rawTimeout > 0 then
    timeoutMs = P.toDelayMs(rawTimeout)
  end

  local rec = {
    spec = spec,
    srv = srv,
    closed = false,
  }
  reconcilingSessions[sessionId] = rec

  local function isClosed()
    return rec.closed or reconcilingSessions[sessionId] ~= rec or sessionSpecs[sessionId] ~= spec
  end

  local function closeServer(s)
    if s then
      if rec.srv == s then
        rec.srv = nil
      end
      pcall(function()
        s:close(spec.shutdownTimeoutMs)
      end)
    end
  end

  local function finish(res)
    if reconcilingSessions[sessionId] == rec then
      reconcilingSessions[sessionId] = nil
    end
    return res
  end

  local function closedFailure()
    closeServer(srv)
    srv = nil
    return finish({
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "Codex session was closed during reconciliation",
      reconcile = false,
    })
  end

  for attempt = 1, 2 do
    if isClosed() then
      return closedFailure()
    end
    if not srv or srv.closed or srv.exited or srv.stdoutDone or srv.transportError ~= nil then
      if srv then
        closeServer(srv)
        srv = nil
      end
      local openOk, openedOrErr = pcall(openInitializedServer, spec, {
        isClosed = isClosed,
        onSpawned = function(s)
          rec.srv = s
        end,
        closeTimeoutMs = spec.shutdownTimeoutMs,
      })
      if not openOk then
        if isClosed() then
          return closedFailure()
        end
        local reason = (type(openedOrErr) == "table" and openedOrErr.failureReason) or "unavailable"
        local isTransient = type(openedOrErr) == "table"
          and (openedOrErr.name == "AppServerUnavailable" or openedOrErr.isTimeout == true)
        return finish({
          status = "failed",
          sessionId = tostring(sessionId or ""),
          failureReason = reason,
          error = P.errMessage(openedOrErr),
          reconcile = isTransient,
        })
      end
      srv = openedOrErr
      rec.srv = srv
      if isClosed() then
        return closedFailure()
      end
    end

    local ok, outcomeOrErr = pcall(function()
      local readRes = srv:request(
        "thread/read",
        {
          threadId = threadId,
          includeTurns = true,
        },
        timeoutMs
      )
      if isClosed() then
        P.raiseErr(P.newAppServerUnavailable("Codex session was closed during reconciliation"))
      end
      if not P.isPlainObject(readRes) or not P.isPlainObject(readRes.thread) or type(readRes.thread.id) ~= "string" then
        P.raiseErr(P.newProtocolError("Codex thread/read response missing thread.id", {
          reconcile = false,
        }))
      end
      local thread = readRes.thread
      if thread.id ~= threadId then
        P.raiseErr(P.newAppServerError("Codex returned a different provider thread", {
          failureReason = "state_mismatch",
          reconcile = false,
        }))
      end

      if not P.isPlainObject(thread.status) or type(thread.status.type) ~= "string" then
        P.raiseErr(P.newProtocolError("Codex thread/read response missing thread.status.type", {
          reconcile = false,
        }))
      end
      local statusType = thread.status.type
      local recoveredTurn = false

      if statusType == "active" then
        if not P.isArray(thread.turns) then
          P.raiseErr(P.newProtocolError("Codex thread/read active thread missing turns array", {
            reconcile = false,
          }))
        end
        local activeTurns = {}
        for _, t in ipairs(thread.turns) do
          if not P.isPlainObject(t) or type(t.status) ~= "string" then
            P.raiseErr(P.newProtocolError("Codex thread/read turn entry missing string status", {
              reconcile = false,
            }))
          end
          if t.status == "inProgress" then
            if type(t.id) ~= "string" or t.id == "" then
              P.raiseErr(P.newProtocolError("Codex thread/read active turn missing string id", {
                reconcile = false,
              }))
            end
            activeTurns[#activeTurns + 1] = t
          end
        end
        local activeProviderTurnId = (#activeTurns == 1) and activeTurns[1].id or nil
        if
          reqTurnId == nil
          or activeProviderTurnId == nil
          or lastTurnPair == nil
          or lastTurnPair.turnId ~= reqTurnId
          or lastTurnPair.providerTurnId ~= activeProviderTurnId
        then
          P.raiseErr(P.newAppServerError("The active Codex turn cannot be reconciled", {
            failureReason = "state_mismatch",
            reconcile = false,
          }))
        end
        -- If turn/completed already arrived on this live connection while thread/read was
        -- in flight, reconcile as settled instead of reattaching a finished turn as active.
        if
          (srv == existingSrv)
          and srv.finishedProviderTurns ~= nil
          and srv.finishedProviderTurns[activeProviderTurnId]
        then
          settleTurnWaiter(srv, "Codex turn already settled before reconciliation")
          srv.threadId = threadId
          srv.activeTurnId = nil
          srv.providerTurnId = nil
          srv.cancelRequested = false
          srv.turnTerminalEmitted = true
          recoveredTurn = false
        else
          -- Preserve an existing startTurn waiter and pending cancellation state when
          -- reattaching to the same live server & active turn; explicitly settle any
          -- mismatched waiter so it can never hang indefinitely.
          local sameLiveTurn = (srv == existingSrv)
            and (srv.activeTurnId == reqTurnId)
            and (srv.providerTurnId == activeProviderTurnId or srv.providerTurnId == nil)
          local preserveWaiter = sameLiveTurn and (srv.turnWaiter ~= nil)
          if not preserveWaiter then
            settleTurnWaiter(srv, "Codex turn waiter superseded during reconciliation")
          end
          srv.threadId = threadId
          srv.activeTurnId = reqTurnId
          srv.providerTurnId = activeProviderTurnId
          srv.lastTurnPair = lastTurnPair
          if srv.source ~= nil then
            srv.source.turnId = reqTurnId
            srv.source.turns[activeProviderTurnId] = reqTurnId
          end
          if not sameLiveTurn then
            srv.cancelRequested = false
          end
          srv.turnTerminalEmitted = false
          recoveredTurn = true
        end
      elseif statusType == "idle" or statusType == "notLoaded" then
        local resumeRes = srv:request(
          "thread/resume",
          {
            threadId = threadId,
            cwd = spec.workspace,
            model = spec.configuredModel ~= nil and spec.configuredModel or P.JSON_NULL,
            developerInstructions = spec.developerInstructions,
            approvalPolicy = "on-request",
            sandbox = spec.sandboxPolicy,
          },
          timeoutMs
        )
        if isClosed() then
          P.raiseErr(P.newAppServerUnavailable("Codex session was closed during reconciliation"))
        end
        if not P.isPlainObject(resumeRes) or not P.isPlainObject(resumeRes.thread) or type(resumeRes.thread.id) ~= "string" then
          P.raiseErr(P.newProtocolError("Codex thread/resume response missing thread.id", {
            reconcile = false,
          }))
        end
        if resumeRes.thread.id ~= threadId then
          P.raiseErr(P.newAppServerError("Codex resumed a different provider thread", {
            failureReason = "state_mismatch",
            reconcile = false,
          }))
        end
        if type(resumeRes.model) ~= "string" then
          P.raiseErr(P.newProtocolError("Codex thread/resume response missing string model", {
            reconcile = false,
          }))
        end
        settleTurnWaiter(srv, "Codex turn already settled before reconciliation")
        srv.threadId = threadId
        srv.model = resumeRes.model
        srv.activeTurnId = nil
        srv.providerTurnId = nil
        srv.cancelRequested = false
        srv.turnTerminalEmitted = true
      else
        P.raiseErr(P.newProtocolError("Unsupported Codex thread status: " .. tostring(statusType), {
          reconcile = false,
        }))
      end

      if isClosed() then
        P.raiseErr(P.newAppServerUnavailable("Codex session was closed during reconciliation"))
      end
      sessions[sessionId] = srv
      spec.threadId = threadId
      spec.lastTurnPair = srv.lastTurnPair
      return {
        status = "confirmed",
        sessionId = sessionId,
        providerSessionId = threadId,
        providerThreadId = threadId,
        recoveredTurn = recoveredTurn,
      }
    end)

    if ok then
      return finish(outcomeOrErr)
    end

    if isClosed() then
      return closedFailure()
    end

    closeServer(srv)
    srv = nil

    local isTransient = type(outcomeOrErr) == "table"
      and (outcomeOrErr.name == "AppServerUnavailable" or outcomeOrErr.isTimeout == true)
    if isTransient and attempt == 1 then
      log.warn("Codex recovery attempt 1 failed; retrying", {
        sessionId = sessionId,
        error = P.errMessage(outcomeOrErr),
      })
    else
      local reason = (type(outcomeOrErr) == "table" and outcomeOrErr.failureReason) or "protocol"
      return finish({
        status = "failed",
        sessionId = tostring(sessionId or ""),
        failureReason = reason,
        error = P.errMessage(outcomeOrErr),
        reconcile = isTransient,
      })
    end
  end

  return finish({
    status = "failed",
    sessionId = tostring(sessionId or ""),
    failureReason = "connection_lost",
    error = "Codex reconciliation did not complete",
    reconcile = true,
  })
end

local function startTurn(sessionId, input)
  local srv = sessions[sessionId]
  if not srv or srv.closed or srv.exited then
    return {
      status = "failed",
      failureReason = "connection_lost",
      error = "codex: session " .. tostring(sessionId) .. " is not open",
      reconcile = true,
    }
  end
  if srv.activeTurnId ~= nil or srv.turnWaiter ~= nil then
    return {
      status = "failed",
      failureReason = "state_mismatch",
      error = "codex: session " .. tostring(sessionId) .. " already owns an active turn",
      reconcile = false,
    }
  end

  local inp = type(input) == "table" and input or {}
  local turnId = not P.isNull(inp.turnId) and tostring(inp.turnId) or ""
  srv.activeTurnId = turnId
  srv.providerTurnId = nil
  srv.cancelRequested = false
  srv.turnTerminalEmitted = false
  srv.toolStartedAt = {}
  if srv.source ~= nil then
    srv.source.turnId = turnId
  end

  local turnSlot = P.newWaitSlot()
  srv.turnWaiter = turnSlot

  local initialModel = P.isNonEmpty(srv.configuredModel) and srv.configuredModel or srv.model
  if P.isNonEmpty(initialModel) then
    srv.emit({
      type = "model_updated",
      sessionId = srv.localId,
      turnId = turnId,
      providerSessionId = srv.threadId,
      providerThreadId = srv.threadId,
      model = initialModel,
      metadata = {
        provider = "codex",
        provider_event = "turn/start",
        provider_session_id = srv.threadId,
      },
    })
  end

  local turnSandboxPolicy
  if srv.sandboxPolicy == "danger-full-access" then
    turnSandboxPolicy = { type = "dangerFullAccess" }
  else
    turnSandboxPolicy = {
      type = "workspaceWrite",
      writableRoots = srv.workspace ~= "" and P.newArray({ srv.workspace }) or P.newArray(),
      networkAccess = true,
    }
  end

  local ok, resultOrErr = pcall(function()
    local res = srv:request(
      "turn/start",
      {
        threadId = srv.threadId,
        input = P.buildTurnInputs(inp),
        clientUserMessageId = turnId,
        cwd = srv.workspace,
        model = srv.configuredModel ~= nil and srv.configuredModel or P.JSON_NULL,
        effort = srv.configuredEffort ~= nil and srv.configuredEffort or P.JSON_NULL,
        approvalPolicy = "on-request",
        sandboxPolicy = turnSandboxPolicy,
      },
      srv.startupTimeoutMs
    )

    if not P.isPlainObject(res) or not P.isPlainObject(res.turn) or type(res.turn.id) ~= "string" or res.turn.id == "" then
      P.raiseErr(P.newProtocolError("Codex turn/start response missing turn.id"))
    end
    if not srv.turnTerminalEmitted then
      srv.providerTurnId = res.turn.id
      srv.lastTurnPair = { turnId = turnId, providerTurnId = srv.providerTurnId }
      if srv.source ~= nil then
        srv.source.turns[srv.providerTurnId] = turnId
      end
      if sessionSpecs[sessionId] then
        sessionSpecs[sessionId].lastTurnPair = srv.lastTurnPair
      end
    end

    return turnSlot:wait()
  end)

  if sessionSpecs[sessionId] and srv.lastTurnPair ~= nil then
    sessionSpecs[sessionId].lastTurnPair = srv.lastTurnPair
  end

  local failureResult = nil
  if not ok then
    local reason = (type(resultOrErr) == "table" and resultOrErr.failureReason) or "execution"
    local reconcile
    if type(resultOrErr) == "table" and resultOrErr.reconcile ~= nil then
      reconcile = resultOrErr.reconcile == true
    else
      reconcile = reason ~= "execution"
    end
    local msg = P.errMessage(resultOrErr)
    if not srv.turnTerminalEmitted then
      srv.turnTerminalEmitted = true
      srv.emit({
        type = "turn_failed",
        sessionId = srv.localId,
        turnId = turnId,
        providerSessionId = srv.threadId,
        providerThreadId = srv.threadId,
        error = msg,
        failureReason = reason,
        reconcile = reconcile,
        metadata = {
          event_name = "codex.turn.start.unknown",
          provider = "codex",
          provider_event = "turn/start",
          provider_session_id = srv.threadId,
        },
      })
    end
    failureResult = {
      status = "failed",
      failureReason = reason,
      error = msg,
      reconcile = reconcile,
    }
  end

  -- Always clean up turn state and any lingering approval waiters.
  srv.turnWaiter = nil
  srv.activeTurnId = nil
  srv.providerTurnId = nil
  srv.cancelRequested = false
  srv.toolStartedAt = {}
  local approvals = srv.pendingApprovals
  srv.pendingApprovals = {}
  for _, slot in pairs(approvals) do
    slot:resolve(P.APPROVAL_CANCELLED)
  end

  if failureResult ~= nil then
    return failureResult
  end
  return resultOrErr
end

local function steerTurn(sessionId, turnId, inputText)
  local srv = sessions[sessionId]
  if not srv or srv.closed or srv.exited then
    return false
  end
  if not P.isNonEmpty(srv.activeTurnId) or not P.isNonEmpty(srv.providerTurnId) or srv.cancelRequested then
    return false
  end
  if not P.isNull(turnId) and tostring(turnId) ~= "" and tostring(turnId) ~= srv.activeTurnId then
    return false
  end

  local expectedTurnId = srv.providerTurnId
  local ok, resultOrErr = pcall(function()
    return srv:request(
      "turn/steer",
      {
        threadId = srv.threadId,
        expectedTurnId = expectedTurnId,
        input = P.newArray({ { type = "text", text = not P.isNull(inputText) and tostring(inputText) or "" } }),
      },
      15000
    )
  end)
  if not ok then
    return false
  end

  local returnedTurnId = type(resultOrErr) == "table" and P.nullOr(resultOrErr.turnId, nil) or nil
  if returnedTurnId ~= expectedTurnId then
    return false
  end
  return true
end

local function cancelTurn(sessionId, turnId)
  local srv = sessions[sessionId]
  if not srv or srv.closed or srv.exited then
    return
  end
  if not P.isNull(turnId) and tostring(turnId) ~= "" and P.isNonEmpty(srv.activeTurnId) and tostring(turnId) ~= srv.activeTurnId then
    return
  end
  srv.cancelRequested = true
  if not P.isNonEmpty(srv.providerTurnId) then
    return
  end
  local ok, err = pcall(function()
    srv:request(
      "turn/interrupt",
      {
        threadId = srv.threadId,
        turnId = srv.providerTurnId,
      },
      10000
    )
  end)
  if not ok then
    log.debug("codex turn/interrupt failed", {
      sessionId = sessionId,
      error = P.errMessage(err),
    })
  end
end

local function respondApproval(sessionId, requestId, decision, _reason)
  local srv = sessions[sessionId]
  if not srv or P.isNull(requestId) then
    return
  end
  local key = tostring(requestId)
  local slot = srv.pendingApprovals[key]
  if slot then
    srv.pendingApprovals[key] = nil
    slot:resolve(decision)
  end
end

local function hasBackgroundJob(sessionId)
  local srv = sessions[sessionId]
  if not srv or srv.closed or srv.exited then
    return false
  end
  local ok, resultOrErr = pcall(function()
    return srv:request(
      "thread/backgroundTerminals/list",
      { threadId = srv.threadId },
      math.min(srv.startupTimeoutMs, 15000)
    )
  end)
  if not ok then
    log.warn("Could not query Codex background terminals; assuming active", {
      sessionId = sessionId,
      error = P.errMessage(resultOrErr),
    })
    return true
  end
  if type(resultOrErr) ~= "table" or not P.isArray(resultOrErr.data) then
    log.warn("Invalid Codex background-terminal response; assuming active", {
      sessionId = sessionId,
    })
    return true
  end
  return #resultOrErr.data > 0
end

local function closeSession(sessionId)
  sessionSpecs[sessionId] = nil
  local rec = reconcilingSessions[sessionId]
  if rec then
    rec.closed = true
    reconcilingSessions[sessionId] = nil
    local recSrv = rec.srv
    rec.srv = nil
    if recSrv then
      pcall(function()
        recSrv:close()
      end)
    end
  end
  local srv = sessions[sessionId]
  if not srv then
    return
  end
  sessions[sessionId] = nil
  srv:close()
end

return {
  inspect = inspect,
  readQuota = readQuota,
  openSession = openSession,
  reconcileSession = reconcileSession,
  startTurn = startTurn,
  steerTurn = steerTurn,
  cancelTurn = cancelTurn,
  respondApproval = respondApproval,
  hasBackgroundJob = hasBackgroundJob,
  closeSession = closeSession,
}
