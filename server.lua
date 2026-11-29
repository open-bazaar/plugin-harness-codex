-- Codex app-server stdio JSON-RPC client and process lifecycle manager.

local json = require("bazaar.json")
local log = require("bazaar.log")
local process = require("bazaar.process")
local task = require("bazaar.task")
local P = require("./protocol")
local SourceAudit = require("./source")

local CodexAppServer = {}
CodexAppServer.__index = CodexAppServer

local function noop() end

function CodexAppServer.new(options)
  local opts = type(options) == "table" and options or {}
  local source = nil
  if opts.auditSource == true then
    source = SourceAudit.new({
      sessionId = opts.localId,
      providerSessionId = opts.providerSessionId,
    })
  end
  local self = setmetatable({
    localId = opts.localId,
    proc = opts.proc,
    emit = opts.emit or noop,
    workspace = opts.workspace or "",
    sandboxPolicy = opts.sandboxPolicy or "workspace-write",
    configuredModel = P.nullOr(opts.configuredModel, nil),
    configuredEffort = P.nullOr(opts.configuredEffort, nil),
    startupTimeoutMs = opts.startupTimeoutMs or P.DEFAULT_STARTUP_TIMEOUT_MS,
    shutdownTimeoutMs = opts.shutdownTimeoutMs or P.DEFAULT_SHUTDOWN_TIMEOUT_MS,
    autoDeclineRequests = opts.autoDeclineRequests == true,
    emitSessionLifecycle = opts.emitSessionLifecycle == true,
    source = source,

    codexHome = nil,
    watchTargets = {},
    threadId = nil,
    providerTurnId = nil,
    activeTurnId = nil,
    cancelRequested = false,
    turnTerminalEmitted = false,
    finishedProviderTurns = {},
    finishedProviderTurnOrder = {},
    lastTurnPair = nil,
    model = "",
    seq = 0,
    stderrTail = {},
    stderrDone = false,
    stderrWaiters = {},
    stdoutDone = false,
    stdoutWaiters = {},
    exitCode = nil,
    writing = false,
    writeWaiters = {},

    closed = false,
    closing = false,
    exited = false,
    expiredEmitted = false,
    transportError = nil,
    closeToken = nil,
    closeDone = false,

    pendingRpc = {},
    pendingApprovals = {},
    activeServerRequests = {},
    activeServerRequestCancel = {},
    cancelledRequests = {},
    handledRequests = {},
    toolStartedAt = {},
    turnWaiter = nil,
  }, CodexAppServer)
  return self
end

function CodexAppServer:lastStderrLine()
  for i = #self.stderrTail, 1, -1 do
    local line = self.stderrTail[i]
    if line and line ~= "" then
      return line
    end
  end
  return ""
end

function CodexAppServer:pushStderrLine(raw)
  local line = P.endsWith(raw, "\r") and raw:sub(1, -2) or raw
  self.stderrTail[#self.stderrTail + 1] = line
  if #self.stderrTail > P.STDERR_TAIL_LIMIT then
    table.remove(self.stderrTail, 1)
  end
  if P.trim(line) ~= "" then
    log.debug("codex stderr", { text = line:sub(1, 500) })
  end
  if self.source ~= nil then
    self.source:stderr(raw .. "\n")
  end
end

function CodexAppServer:_waitReaderDone(kind, timeoutMs)
  if kind == "stdout" then
    if self.stdoutDone then
      return true
    end
    local slot = P.newWaitSlot()
    self.stdoutWaiters[#self.stdoutWaiters + 1] = slot
    local ok = pcall(slot.wait, slot, timeoutMs)
    return ok or self.stdoutDone
  end
  if self.stderrDone then
    return true
  end
  local slot = P.newWaitSlot()
  self.stderrWaiters[#self.stderrWaiters + 1] = slot
  local ok = pcall(slot.wait, slot, timeoutMs)
  return ok or self.stderrDone
end

function CodexAppServer:startReaders()
  local proc = self.proc

  task.fork(function()
    while true do
      local ok, line = pcall(proc.readStderrLine, proc)
      if not ok or line == nil then
        break
      end
      if #line > P.MAX_STDERR_LINE_CHARS then
        line = line:sub(1, P.MAX_STDERR_LINE_CHARS)
      end
      self:pushStderrLine(line)
    end
    self.stderrDone = true
    local waiters = self.stderrWaiters
    self.stderrWaiters = {}
    for _, slot in ipairs(waiters) do
      slot:resolve(true)
    end
  end)

  task.fork(function()
    while true do
      local ok, line = pcall(proc.readLine, proc, P.MAX_STDOUT_BUFFER_CHARS)
      if not ok then
        if not self.closing and not self.transportError then
          local msg = P.errMessage(line)
          if msg:find("limit", 1, true) or msg:find("exceeds", 1, true) then
            self:failTransport(
              P.newProtocolError("Codex app-server stdout buffer exceeded 16 MiB limit"),
              { terminate = true }
            )
          else
            self:failTransport(
              P.newAppServerUnavailable("Codex app-server stdout read failed: " .. msg),
              { terminate = true }
            )
          end
        end
        break
      end
      if line == nil then
        break
      end
      if not self.transportError then
        self:processLine(line)
      end
      if self.transportError then
        break
      end
    end

    self.stdoutDone = true
    local waiters = self.stdoutWaiters
    self.stdoutWaiters = {}
    for _, slot in ipairs(waiters) do
      slot:resolve(true)
    end

    local waitOk, exitInfo = pcall(proc.wait, proc)
    if waitOk and type(exitInfo) == "table" and P.isInteger(exitInfo.code) then
      self.exitCode = exitInfo.code
    end
    self:_waitReaderDone("stderr", 500)
    if waitOk then
      self:onExit(exitInfo)
    else
      self:onExit({ code = -1, error = P.errMessage(exitInfo) })
    end
  end)
end

function CodexAppServer:processLine(rawLine)
  local line = P.endsWith(rawLine, "\r") and rawLine:sub(1, -2) or rawLine
  local ok, pkt = pcall(json.decode, line)
  if not ok then
    if self.source ~= nil then
      self.source:publish(line, "received", nil)
    end
    self:failTransport(
      P.newProtocolError("Malformed JSONL from codex app-server: " .. line:sub(1, 200)),
      { terminate = true }
    )
    return
  end
  if not P.isPlainObject(pkt) then
    if self.source ~= nil then
      self.source:publish(line, "received", nil)
    end
    self:failTransport(
      P.newProtocolError("Invalid JSON-RPC packet from codex app-server: " .. line:sub(1, 200)),
      { terminate = true }
    )
    return
  end
  if not P.isNull(pkt.id) and not P.isStrictInt(pkt.id) and type(pkt.id) ~= "string" then
    if self.source ~= nil then
      self.source:publish(line, "received", nil)
    end
    self:failTransport(
      P.newProtocolError("Invalid JSON-RPC packet id type from codex app-server"),
      { terminate = true }
    )
    return
  end
  if not P.isNull(pkt.method) and type(pkt.method) ~= "string" then
    if self.source ~= nil then
      self.source:publish(line, "received", nil)
    end
    self:failTransport(
      P.newProtocolError("Invalid JSON-RPC packet method type from codex app-server"),
      { terminate = true }
    )
    return
  end
  if not P.isNull(pkt.params) and not P.isPlainObject(pkt.params) then
    if self.source ~= nil then
      self.source:publish(line, "received", nil)
    end
    self:failTransport(
      P.newProtocolError("Invalid JSON-RPC packet params type from codex app-server"),
      { terminate = true }
    )
    return
  end
  if self.source ~= nil then
    self.source:publish(line, "received", pkt)
  end
  self:handlePacket(pkt)
end

function CodexAppServer:emitSessionExpired(metadata)
  if not self.emitSessionLifecycle or self.expiredEmitted or self.closing then
    return
  end
  self.expiredEmitted = true
  local ev = {
    type = "session_expired",
    sessionId = self.localId,
  }
  if type(metadata) == "table" then
    ev.metadata = metadata
  end
  self.emit(ev)
end

function CodexAppServer:_rejectAllWaiters(err, options)
  local opts = type(options) == "table" and options or {}

  local writers = self.writeWaiters
  self.writeWaiters = {}
  for _, w in ipairs(writers) do
    w.cancelled = true
    if w.cancelState ~= nil then
      w.cancelState.cancelled = true
    end
    task.interrupt(w.token, err)
  end

  local reqCancels = self.activeServerRequestCancel
  self.activeServerRequestCancel = {}
  for _, cs in pairs(reqCancels) do
    cs.cancelled = true
    if cs.waiter ~= nil then
      cs.waiter.cancelled = true
      task.interrupt(cs.waiter.token, err)
    end
  end

  local rpcs = self.pendingRpc
  self.pendingRpc = {}
  for _, slot in pairs(rpcs) do
    slot:reject(err)
  end

  local approvals = self.pendingApprovals
  self.pendingApprovals = {}
  for _, slot in pairs(approvals) do
    slot:resolve(P.APPROVAL_CANCELLED)
  end

  if self.turnWaiter ~= nil or (self.activeTurnId ~= nil and not self.turnTerminalEmitted) then
    local waiter = self.turnWaiter
    local turnId = self.activeTurnId or ""
    local prevProviderTurnId = self.providerTurnId
    local alreadyEmitted = self.turnTerminalEmitted
    self.turnWaiter = nil
    self.activeTurnId = nil
    self.providerTurnId = nil
    self.turnTerminalEmitted = true
    self.toolStartedAt = {}

    if opts.emitTurnFailed and not alreadyEmitted then
      local failureReason = (type(err) == "table" and err.failureReason) or "connection_lost"
      local reconcile = true
      if type(err) == "table" and err.reconcile ~= nil then
        reconcile = err.reconcile == true
      end
      local isProtocol = failureReason == "protocol"
      local metadata = {
        provider = "codex",
        event_name = isProtocol and "codex.turn.protocol.unknown" or "codex.turn.transport.unknown",
      }
      if P.isNonEmpty(self.threadId) then
        metadata.provider_session_id = self.threadId
      end
      if P.isNonEmpty(prevProviderTurnId) then
        metadata.provider_turn_id = prevProviderTurnId
      end
      if #self.stderrTail > 0 then
        local tail = P.newArray()
        local startIdx = math.max(1, #self.stderrTail - 15)
        for i = startIdx, #self.stderrTail do
          tail[#tail + 1] = self.stderrTail[i]
        end
        metadata.stderrTail = tail
      end
      local event = {
        type = "turn_failed",
        sessionId = self.localId,
        turnId = turnId,
        error = P.errMessage(err),
        failureReason = failureReason,
        reconcile = reconcile,
        metadata = metadata,
      }
      if P.isNonEmpty(self.threadId) then
        event.providerSessionId = self.threadId
        event.providerThreadId = self.threadId
      end
      self.emit(event)
    end
    if waiter then
      waiter:reject(err)
    end
  end
end

function CodexAppServer:failTransport(err, options)
  if self.transportError then
    return
  end
  local opts = type(options) == "table" and options or {}
  self.transportError = err
  self.closed = true
  self:_rejectAllWaiters(err, { emitTurnFailed = not self.closing })
  if not self.closing then
    self:emitSessionExpired({ reason = "process_exited", preserveThread = true })
  end
  if opts.terminate and not self.exited then
    local sigOk = pcall(self.proc.signal, self.proc, "SIGTERM")
    if not sigOk then
      pcall(self.proc.kill, self.proc)
    end
  end
end

function CodexAppServer:onExit(info)
  self.exited = true
  self.closed = true

  local code = (type(info) == "table" and not P.isNull(info.code)) and info.code or -1
  if self.exitCode == nil and P.isInteger(code) then
    self.exitCode = code
  end
  local sigPart = (type(info) == "table" and P.isNonEmpty(info.signal))
    and (", signal=" .. tostring(info.signal))
    or ""
  local lastErr = self:lastStderrLine()
  local msg = "Codex app-server exited (code=" .. tostring(code) .. sigPart .. ")"
  if lastErr ~= "" then
    msg = msg .. ": " .. lastErr
  elseif type(info) == "table" and P.isNonEmpty(info.error) then
    msg = msg .. ": " .. tostring(info.error)
  end
  local exitErr = P.newAppServerUnavailable(msg, { code = code })
  self:failTransport(exitErr, { terminate = false })
end

function CodexAppServer:_releaseWriteLock()
  while #self.writeWaiters > 0 do
    local nextWaiter = table.remove(self.writeWaiters, 1)
    if not nextWaiter.cancelled and not (nextWaiter.cancelState and nextWaiter.cancelState.cancelled) then
      nextWaiter.handedOff = true
      if task.wakeup(nextWaiter.token) then
        return
      end
    end
  end
  self.writing = false
end

function CodexAppServer:send(packet, opts)
  local sendOpts = type(opts) == "table" and opts or {}
  local cancelState = sendOpts.cancelState
  local deadlineMs = sendOpts.deadlineMs
  local timeoutMsg = sendOpts.timeoutMessage or "codex stdin write timed out"

  local function checkCancelled()
    if cancelState and cancelState.cancelled then
      P.raiseErr(P.newTimeoutError(timeoutMsg))
    end
    if deadlineMs ~= nil and P.nowMs() >= deadlineMs then
      if cancelState then
        cancelState.cancelled = true
      end
      P.raiseErr(P.newTimeoutError(timeoutMsg))
    end
  end

  checkCancelled()
  if self.transportError then
    P.raiseErr(self.transportError)
  end
  if self.closed or self.exited then
    P.raiseErr(P.newAppServerUnavailable("Codex app-server is no longer running"))
  end

  local data = json.encode(packet)
  local line = data .. "\n"

  if self.writing then
    local remainingMs = nil
    if deadlineMs ~= nil then
      remainingMs = P.toDelayMs(deadlineMs - P.nowMs())
      if remainingMs <= 0 then
        if cancelState then
          cancelState.cancelled = true
        end
        P.raiseErr(P.newTimeoutError(timeoutMsg))
      end
    end
    local waiter = {
      token = {},
      cancelled = false,
      handedOff = false,
      cancelState = cancelState,
    }
    if cancelState then
      cancelState.waiter = waiter
    end
    self.writeWaiters[#self.writeWaiters + 1] = waiter
    local waitOk, waitErr = pcall(task.wait, waiter.token, remainingMs)
    if cancelState and cancelState.waiter == waiter then
      cancelState.waiter = nil
    end
    if not waitOk then
      waiter.cancelled = true
      if waiter.handedOff then
        self:_releaseWriteLock()
      end
      if type(waitErr) == "table" and waitErr.__codexError then
        P.raiseErr(waitErr)
      end
      P.raiseErr(P.newTimeoutError(timeoutMsg))
    end
  else
    self.writing = true
  end

  local ok, err = pcall(function()
    checkCancelled()
    if self.transportError then
      P.raiseErr(self.transportError)
    end
    if self.closed or self.exited then
      P.raiseErr(P.newAppServerUnavailable("Codex app-server is no longer running"))
    end
    if self.source ~= nil then
      self.source:publish(data, "sent", packet)
    end
    local writeOk, writeErr = pcall(self.proc.writeStdin, self.proc, line)
    if not writeOk then
      local lastErr = self:lastStderrLine()
      local detail = lastErr ~= "" and lastErr or P.errMessage(writeErr)
      P.raiseErr(P.newAppServerUnavailable("Codex app-server stdin write failed: " .. detail))
    end
  end)

  self:_releaseWriteLock()

  if not ok then
    P.raiseErr(err)
  end
end

function CodexAppServer:sendWithTimeout(packet, timeoutMs, timeoutMessage, cancelState)
  local msg = timeoutMessage or "codex stdin write timed out"
  local tNum = P.toFiniteNumber(timeoutMs)
  if timeoutMs ~= nil and tNum ~= nil and tNum <= 0 then
    P.raiseErr(P.newTimeoutError(msg))
  end
  local waitMs = (tNum ~= nil and tNum > 0) and P.toDelayMs(tNum) or nil
  local deadlineMs = waitMs ~= nil and (P.nowMs() + waitMs) or nil
  local cs = cancelState or { cancelled = false, waiter = nil }

  if waitMs == nil then
    return self:send(packet, {
      cancelState = cs,
      timeoutMessage = msg,
    })
  end

  local slot = P.newWaitSlot()
  task.fork(function()
    local sendOk, sendErr = pcall(self.send, self, packet, {
      cancelState = cs,
      deadlineMs = deadlineMs,
      timeoutMessage = msg,
    })
    if sendOk then
      slot:resolve(true)
    else
      slot:reject(sendErr)
    end
  end)

  local ok, val = pcall(slot.wait, slot, waitMs, msg)
  if not ok then
    cs.cancelled = true
    if cs.waiter ~= nil then
      cs.waiter.cancelled = true
      task.interrupt(cs.waiter.token, val)
    end
    P.raiseErr(val)
  end
  return val
end

function CodexAppServer:request(method, params, timeoutMs)
  if self.transportError then
    P.raiseErr(self.transportError)
  end
  if self.closed or self.exited then
    P.raiseErr(P.newAppServerUnavailable("Codex app-server is no longer running"))
  end
  if params == nil then
    params = {}
  end
  if timeoutMs == nil then
    timeoutMs = P.DEFAULT_RPC_TIMEOUT_MS
  end

  local timeoutMsg = "codex RPC " .. tostring(method) .. " timed out"
  local tNum = P.toFiniteNumber(timeoutMs)
  if tNum ~= nil and tNum <= 0 then
    P.raiseErr(P.newTimeoutError(timeoutMsg))
  end
  local waitMs = (tNum ~= nil and tNum > 0) and P.toDelayMs(tNum) or nil
  local deadlineMs = waitMs ~= nil and (P.nowMs() + waitMs) or nil

  self.seq = self.seq + 1
  local id = self.seq
  local slot = P.newWaitSlot()
  self.pendingRpc[id] = slot

  local cancelState = { cancelled = false, waiter = nil }
  local packet = { id = id, method = method, params = params }

  task.fork(function()
    local sendOk, sendErr = pcall(self.send, self, packet, {
      cancelState = cancelState,
      deadlineMs = deadlineMs,
      timeoutMessage = timeoutMsg,
    })
    if not sendOk then
      if self.pendingRpc[id] == slot then
        self.pendingRpc[id] = nil
      end
      slot:reject(sendErr)
    end
  end)

  local ok, val = pcall(slot.wait, slot, waitMs, timeoutMsg)
  if self.pendingRpc[id] == slot then
    self.pendingRpc[id] = nil
  end
  if not ok then
    cancelState.cancelled = true
    if cancelState.waiter ~= nil then
      cancelState.waiter.cancelled = true
      task.interrupt(cancelState.waiter.token, val)
    end
    P.raiseErr(val)
  end
  return val
end

function CodexAppServer:initialize(timeoutMs)
  local tMs = timeoutMs or self.startupTimeoutMs
  local started = P.nowMs()
  local result = self:request(
    "initialize",
    {
      clientInfo = P.CLIENT_INFO,
      capabilities = { experimentalApi = true },
    },
    tMs
  )
  local remaining = P.toDelayMs((started + tMs) - P.nowMs())
  if remaining <= 0 then
    P.raiseErr(P.newTimeoutError("codex initialized write timed out"))
  end
  self:sendWithTimeout({ method = "initialized" }, remaining, "codex initialized write timed out")
  return result
end

function CodexAppServer:startWatches(timeoutMs)
  local tMs = timeoutMs or self.startupTimeoutMs
  if self.workspace == "" then
    P.raiseErr(P.newProtocolError("Codex session requires workspace for fs/watch"))
  end
  if not P.isNonEmpty(self.codexHome) then
    P.raiseErr(P.newProtocolError("Codex session requires codexHome for fs/watch"))
  end
  local targets = {
    { "workspace", P.joinPath(self.workspace, "AGENTS.md") },
    { "codex-home", P.joinPath(self.codexHome, "AGENTS.md") },
  }
  self.watchTargets = {}

  for _, pair in ipairs(targets) do
    local watchId, targetPath = pair[1], pair[2]
    local res = self:request("fs/watch", { watchId = watchId, path = targetPath }, tMs)
    if not P.isPlainObject(res) or type(res.path) ~= "string" or res.path == "" then
      P.raiseErr(P.newProtocolError("fs/watch response missing path"))
    end
    if P.normalizePath(res.path) ~= P.normalizePath(targetPath) then
      P.raiseErr(P.newProtocolError(
        "fs/watch returned a different path (expected " .. targetPath .. ", got " .. res.path .. ")"
      ))
    end
    self.watchTargets[watchId] = targetPath
  end
end

function CodexAppServer:emitPacketEvent(ev, pkt, providerTurnOverride)
  if P.isNonEmpty(self.threadId) then
    ev.providerSessionId = self.threadId
    ev.providerThreadId = self.threadId
  end
  local meta = type(ev.metadata) == "table" and ev.metadata or {}
  ev.metadata = meta
  meta.provider = "codex"
  if P.isNonEmpty(self.threadId) then
    meta.provider_session_id = self.threadId
  end
  local pTurnId = providerTurnOverride ~= nil and providerTurnOverride or self.providerTurnId
  if P.isNonEmpty(pTurnId) then
    meta.provider_turn_id = pTurnId
  end
  if type(pkt) == "table" then
    if type(pkt.method) == "string" and pkt.method ~= "" then
      meta.provider_event = pkt.method
    end
    local params = P.isPlainObject(pkt.params) and pkt.params or {}
    local occurredAtMs = P.nullOr(params.completedAtMs, nil)
    if occurredAtMs == nil then
      occurredAtMs = P.nullOr(params.startedAtMs, nil)
    end
    if occurredAtMs == nil then
      occurredAtMs = P.nullOr(pkt.emittedAtMs, nil)
    end
    if P.isStrictInt(occurredAtMs) then
      meta.occurred_at_ms = occurredAtMs
    end
    meta.raw = P.rawPacket(pkt)
  end
  self.emit(ev)
end

function CodexAppServer:handlePacket(pkt)
  -- 1. Response to an outgoing client RPC request.
  if P.isNull(pkt.method) and P.isStrictInt(pkt.id) and self.pendingRpc[pkt.id] ~= nil then
    local slot = self.pendingRpc[pkt.id]
    self.pendingRpc[pkt.id] = nil
    if pkt.error ~= nil then
      local errObj = P.isPlainObject(pkt.error) and pkt.error or {}
      local message
      if type(pkt.error) == "string" then
        message = pkt.error
      elseif P.isNonEmpty(errObj.message) then
        message = tostring(errObj.message)
      else
        local encOk, encoded = pcall(json.encode, pkt.error)
        message = (encOk and encoded and encoded ~= "") and encoded or "Codex request failed"
      end
      slot:reject(P.newAppServerError(message, {
        code = P.nullOr(errObj.code, nil),
        failureReason = "execution",
      }))
    else
      if not P.isPlainObject(pkt.result) then
        slot:reject(P.newProtocolError("Codex RPC result must be an object"))
      else
        slot:resolve(pkt.result)
      end
    end
    return
  end

  if self.closed then
    return
  end

  -- 2. Server-initiated JSON-RPC request.
  if P.isNonEmpty(pkt.method) and not P.isNull(pkt.id) then
    local params = P.isPlainObject(pkt.params) and pkt.params or {}
    local turnPart = not P.isNull(params.turnId) and tostring(params.turnId) or ""
    local dedupKey = turnPart .. "::" .. type(pkt.id) .. ":" .. tostring(pkt.id)
    local reqKey = tostring(pkt.id)
    if self.handledRequests[dedupKey] or self.activeServerRequests[reqKey] then
      log.warn("Ignoring duplicate Codex server request", {
        id = pkt.id,
        method = pkt.method,
      })
      return
    end
    self.handledRequests[dedupKey] = true
    self.activeServerRequests[reqKey] = true
    task.fork(function()
      self:answerServerRequest(pkt)
    end)
    return
  end

  -- 3. Server notification.
  if P.isNonEmpty(pkt.method) then
    local params = P.isPlainObject(pkt.params) and pkt.params or {}
    local ok, err = pcall(function()
      if pkt.method == "serverRequest/resolved" then
        self:handleServerRequestResolved(params)
        return
      end
      self:handleNotification(pkt.method, params, pkt)
    end)
    if not ok then
      local protoErr = (type(err) == "table" and err.__codexError)
        and err
        or P.newProtocolError(P.errMessage(err))
      self:failTransport(protoErr, { terminate = true })
    end
  end
end

function CodexAppServer:handleServerRequestResolved(params)
  if P.isNull(params.requestId) then
    P.raiseErr(P.newProtocolError("serverRequest/resolved missing requestId"))
  end
  local reqKey = tostring(params.requestId)
  if self.activeServerRequests[reqKey] then
    self.cancelledRequests[reqKey] = true
  end
  local cs = self.activeServerRequestCancel[reqKey]
  if cs ~= nil then
    self.activeServerRequestCancel[reqKey] = nil
    cs.cancelled = true
    if cs.waiter ~= nil then
      cs.waiter.cancelled = true
      task.interrupt(cs.waiter.token, P.newAppServerUnavailable("Codex server request resolved"))
    end
  end
  local slot = self.pendingApprovals[reqKey]
  if slot then
    self.pendingApprovals[reqKey] = nil
    slot:resolve(P.APPROVAL_CANCELLED)
    self.emit({
      type = "approval_cancelled",
      sessionId = self.localId,
      turnId = self.activeTurnId or "",
      requestId = reqKey,
    })
  end
end

function CodexAppServer:answerServerRequest(pkt)
  local rawId = pkt.id
  local reqKey = tostring(rawId)
  local ok, resultOrErr = pcall(function()
    return self:_dispatchServerRequest(pkt)
  end)

  local wasCancelled = self.cancelledRequests[reqKey] == true
  self.activeServerRequests[reqKey] = nil
  self.cancelledRequests[reqKey] = nil
  self.pendingApprovals[reqKey] = nil

  local response = nil
  if ok then
    if resultOrErr == P.APPROVAL_CANCELLED or wasCancelled or self.closed then
      return
    end
    response = { id = rawId, result = resultOrErr }
  else
    if wasCancelled or self.closed then
      return
    end
    local code = (type(resultOrErr) == "table" and P.isStrictInt(resultOrErr.code))
      and resultOrErr.code
      or -32603
    local msg = P.errMessage(resultOrErr)
    if msg == "" then
      msg = "Internal error"
    end
    log.warn("Rejecting Codex server request", {
      id = rawId,
      method = pkt.method,
      code = code,
      error = msg,
    })
    response = {
      id = rawId,
      error = {
        code = code,
        message = msg,
      },
    }
  end

  local cancelState = { cancelled = false, waiter = nil }
  self.activeServerRequestCancel[reqKey] = cancelState
  local sendOk, sendErr = pcall(function()
    self:sendWithTimeout(
      response,
      self.startupTimeoutMs,
      "codex response write timed out for request " .. reqKey,
      cancelState
    )
  end)
  if self.activeServerRequestCancel[reqKey] == cancelState then
    self.activeServerRequestCancel[reqKey] = nil
  end
  if not sendOk then
    log.warn("Could not send response to Codex server request", {
      id = rawId,
      error = P.errMessage(sendErr),
    })
  end
end

function CodexAppServer:_dispatchServerRequest(pkt)
  if self.autoDeclineRequests then
    return P.declineServerRequest(pkt)
  end

  local method = pkt.method
  local params = P.isPlainObject(pkt.params) and pkt.params or {}

  -- Unsupported methods must immediately return JSON-RPC -32601 without prompting.
  if
    method ~= P.METHOD_COMMAND_APPROVAL
    and method ~= P.METHOD_FILE_APPROVAL
    and method ~= P.METHOD_PERMISSIONS_APPROVAL
    and method ~= P.METHOD_USER_INPUT
    and method ~= P.METHOD_ELICITATION
  then
    return P.declineServerRequest(pkt)
  end

  -- Validate active turn, threadId, and turnId before prompting.
  if not P.isNonEmpty(self.activeTurnId) or self.turnTerminalEmitted then
    log.warn("No active turn owns Codex request", { id = pkt.id, method = method })
    return P.declineServerRequest(pkt)
  end
  if P.nullOr(params.threadId, nil) ~= self.threadId then
    log.warn("Codex request refers to a different thread", { id = pkt.id, method = method })
    return P.declineServerRequest(pkt)
  end
  local reqTurnId = params.turnId
  if not P.isNull(reqTurnId) and self.providerTurnId ~= nil and tostring(reqTurnId) ~= self.providerTurnId then
    log.warn("Codex request refers to a different turn", { id = pkt.id, method = method })
    return P.declineServerRequest(pkt)
  end

  local scopes = P.newArray({ "once" })
  local action = ""
  local title = ""
  local description = ""
  local amendment = nil

  if method == P.METHOD_COMMAND_APPROVAL or method == P.METHOD_FILE_APPROVAL then
    action = method == P.METHOD_COMMAND_APPROVAL and "command_execution" or "file_change"
    title = method == P.METHOD_COMMAND_APPROVAL and "Approve Command Execution" or "Approve File Change"
    local decisions = P.isArray(params.availableDecisions) and params.availableDecisions or {}
    if method == P.METHOD_FILE_APPROVAL or P.listContains(decisions, "acceptForSession") then
      scopes[#scopes + 1] = "session"
    end
    for _, d in ipairs(decisions) do
      if P.isPlainObject(d) then
        if not P.isNull(d.acceptWithExecpolicyAmendment) then
          amendment = d
          break
        end
        if
          type(d.applyNetworkPolicyAmendment) == "table"
          and type(d.applyNetworkPolicyAmendment.network_policy_amendment) == "table"
          and d.applyNetworkPolicyAmendment.network_policy_amendment.action == "allow"
        then
          amendment = d
          break
        end
      end
    end
    if amendment ~= nil then
      scopes[#scopes + 1] = "always"
    end
    description = tostring(
      (P.isNonEmpty(params.command) and params.command)
        or (P.isNonEmpty(params.reason) and params.reason)
        or json.encode(params):sub(1, 1000)
    )
  elseif method == P.METHOD_PERMISSIONS_APPROVAL then
    action = "permissions"
    title = "Approve Permissions"
    scopes[#scopes + 1] = "session"
    local permsPayload = not P.isNull(params.permissions) and params.permissions or params
    description = tostring(
      (P.isNonEmpty(params.reason) and params.reason)
        or json.encode(permsPayload):sub(1, 1000)
    )
  elseif method == P.METHOD_USER_INPUT then
    local questions = P.isArray(params.questions) and params.questions or {}
    local allMcpApproval = #questions > 0
    if allMcpApproval then
      for _, q in ipairs(questions) do
        if type(q) ~= "table" or type(q.id) ~= "string" or not P.startsWith(q.id, "mcp_tool_call_approval_") then
          allMcpApproval = false
          break
        end
      end
    end
    if not allMcpApproval then
      log.warn("Unsupported Codex user-input request", { id = pkt.id })
      return P.declineServerRequest(pkt)
    end
    action = "mcp_tool_approval"
    title = "Approve MCP Tool Call"
    local firstOpts = P.isArray(questions[1].options) and questions[1].options or {}
    local labels = {}
    for _, o in ipairs(firstOpts) do
      if type(o) == "table" and type(o.label) == "string" then
        labels[o.label] = true
      end
    end
    for _, s in ipairs({ "session", "always" }) do
      if labels[P.MCP_SCOPE_LABELS[s]] then
        scopes[#scopes + 1] = s
      end
    end
    description = tostring(
      (P.isNonEmpty(questions[1].question) and questions[1].question)
        or (P.isNonEmpty(questions[1].header) and questions[1].header)
        or json.encode(params):sub(1, 1000)
    )
  elseif method == P.METHOD_ELICITATION then
    local metadata = P.isPlainObject(params._meta) and params._meta or {}
    if metadata.codex_approval_kind ~= "mcp_tool_call" then
      log.warn("Unsupported Codex elicitation request", { id = pkt.id })
      return P.declineServerRequest(pkt)
    end
    action = "mcp_tool_approval"
    title = "Approve MCP Tool Call"
    local persist = P.isArray(metadata.persist) and metadata.persist or {}
    for _, s in ipairs({ "session", "always" }) do
      if P.listContains(persist, s) then
        scopes[#scopes + 1] = s
      end
    end
    description = tostring(
      (P.isNonEmpty(params.message) and params.message)
        or json.encode(params):sub(1, 1000)
    )
  end

  local requestId = tostring(pkt.id)
  local approvalSlot = P.newWaitSlot()
  self.pendingApprovals[requestId] = approvalSlot
  local approvalMeta = {}
  if not P.isNull(params.startedAtMs) then
    if not P.isStrictInt(params.startedAtMs) then
      P.raiseErr(P.newProtocolError("approval request startedAtMs must be an integer"))
    end
    approvalMeta.created_at_ms = params.startedAtMs
  end
  self:emitPacketEvent({
    type = "approval_requested",
    sessionId = self.localId,
    turnId = self.activeTurnId or "",
    requestId = requestId,
    action = action,
    title = title,
    description = description,
    allowedScopes = scopes,
    details = params,
    metadata = approvalMeta,
  }, pkt)

  local rawDecision = approvalSlot:wait()
  if rawDecision == P.APPROVAL_CANCELLED or self.cancelledRequests[requestId] then
    return P.APPROVAL_CANCELLED
  end

  local parsed = P.parseApprovalDecision(rawDecision, scopes)
  if not parsed.approved then
    return P.declineServerRequest(pkt)
  end

  if method == P.METHOD_COMMAND_APPROVAL or method == P.METHOD_FILE_APPROVAL then
    local decision = "accept"
    if parsed.scope == "session" then
      decision = "acceptForSession"
    elseif parsed.scope == "always" and amendment ~= nil then
      decision = amendment
    end
    return { decision = decision }
  end

  if method == P.METHOD_PERMISSIONS_APPROVAL then
    return {
      permissions = not P.isNull(params.permissions) and params.permissions or {},
      scope = parsed.scope == "session" and "session" or "turn",
    }
  end

  if method == P.METHOD_USER_INPUT then
    local label = P.MCP_SCOPE_LABELS[parsed.scope] or P.MCP_SCOPE_LABELS.once
    local answers = {}
    for _, q in ipairs(params.questions) do
      answers[q.id] = { answers = P.newArray({ label }) }
    end
    return { answers = answers }
  end

  if method == P.METHOD_ELICITATION then
    local response = { action = "accept", content = P.JSON_NULL }
    if parsed.scope ~= "once" then
      response._meta = { persist = parsed.scope }
    end
    return response
  end

  return P.declineServerRequest(pkt)
end

function CodexAppServer:handleNotification(method, params, pkt)
  -- Session-level notifications (no threadId).
  if method == "skills/changed" then
    self:emitSessionExpired()
    return
  end
  if method == "fs/changed" then
    if type(params.watchId) ~= "string" then
      P.raiseErr(P.newProtocolError("fs/changed missing string watchId"))
    end
    if not P.isArray(params.changedPaths) then
      P.raiseErr(P.newProtocolError("fs/changed missing changedPaths array"))
    end
    local expected = self.watchTargets[params.watchId]
    local normExpected = expected ~= nil and P.normalizePath(expected) or nil
    for _, p in ipairs(params.changedPaths) do
      if type(p) ~= "string" then
        P.raiseErr(P.newProtocolError("fs/changed changedPaths entry must be a string"))
      end
      if normExpected ~= nil and P.normalizePath(p) == normExpected then
        self:emitSessionExpired()
        break
      end
    end
    return
  end

  -- Filter notifications strictly to this session's threadId and active providerTurnId.
  if not P.isNonEmpty(self.threadId) or P.nullOr(params.threadId, nil) ~= self.threadId then
    return
  end
  local incomingTurnId = params.turnId
  if P.isNull(incomingTurnId) and P.isPlainObject(params.turn) then
    incomingTurnId = params.turn.id
  end
  if not P.isNull(incomingTurnId) then
    local tid = tostring(incomingTurnId)
    if self.finishedProviderTurns[tid] then
      return
    end
    if self.providerTurnId ~= nil and tid ~= self.providerTurnId then
      return
    end
    if self.providerTurnId == nil and self.activeTurnId ~= nil and not self.turnTerminalEmitted then
      self.providerTurnId = tid
      self.lastTurnPair = { turnId = self.activeTurnId, providerTurnId = tid }
      if self.source ~= nil then
        self.source.turns[tid] = self.activeTurnId
      end
    end
  end

  local turnId = self.activeTurnId or ""

  if method == "turn/started" then
    self:emitPacketEvent({
      type = "turn_started",
      sessionId = self.localId,
      turnId = turnId,
      metadata = {
        eventName = "codex.turn.started",
        event_name = "codex.turn.started",
        providerTurnId = self.providerTurnId ~= nil and self.providerTurnId or P.JSON_NULL,
      },
    }, pkt)
    return
  end

  if method == "item/agentMessage/delta" then
    if type(params.delta) ~= "string" then
      P.raiseErr(P.newProtocolError("item/agentMessage/delta missing string delta"))
    end
    self:emitPacketEvent({
      type = "content_delta",
      sessionId = self.localId,
      turnId = turnId,
      text = params.delta,
      metadata = { kind = "agent_message" },
    }, pkt)
    return
  end

  if method == "item/plan/delta" then
    if type(params.delta) ~= "string" then
      P.raiseErr(P.newProtocolError("item/plan/delta missing string delta"))
    end
    self:emitPacketEvent({
      type = "content_delta",
      sessionId = self.localId,
      turnId = turnId,
      text = params.delta,
      metadata = { kind = "plan" },
    }, pkt)
    return
  end

  if method == "item/reasoning/summaryTextDelta" then
    if type(params.delta) ~= "string" then
      P.raiseErr(P.newProtocolError("item/reasoning/summaryTextDelta missing string delta"))
    end
    local metadata = { kind = "reasoning_summary" }
    if P.isStrictInt(params.summaryIndex) then
      metadata.index = params.summaryIndex
    end
    self:emitPacketEvent({
      type = "thought_delta",
      sessionId = self.localId,
      turnId = turnId,
      text = params.delta,
      metadata = metadata,
    }, pkt)
    return
  end

  if method == "item/reasoning/textDelta" then
    if type(params.delta) ~= "string" then
      P.raiseErr(P.newProtocolError("item/reasoning/textDelta missing string delta"))
    end
    local metadata = { kind = "reasoning_text" }
    if P.isStrictInt(params.contentIndex) then
      metadata.index = params.contentIndex
    end
    self:emitPacketEvent({
      type = "thought_delta",
      sessionId = self.localId,
      turnId = turnId,
      text = params.delta,
      metadata = metadata,
    }, pkt)
    return
  end

  if method == "item/started" or method == "item/completed" then
    local item = params.item
    if not P.isPlainObject(item) then
      P.raiseErr(P.newProtocolError(method .. " missing object params.item"))
    end
    if type(item.type) ~= "string" or item.type == "" then
      P.raiseErr(P.newProtocolError(method .. " missing string item.type"))
    end
    if P.SKIPPED_ITEM_TYPES[item.type] then
      return
    end
    if type(item.id) ~= "string" or item.id == "" then
      return
    end
    local tsField = method == "item/started" and "startedAtMs" or "completedAtMs"
    if not P.isStrictInt(params[tsField]) then
      P.raiseErr(P.newProtocolError("item lifecycle requires " .. tsField))
    end
    if item.type == "contextCompaction" then
      self:emitPacketEvent({
        type = method == "item/started" and "compaction_started" or "compaction_completed",
        sessionId = self.localId,
        turnId = turnId,
        metadata = { compactionId = item.id },
      }, pkt)
      return
    end

    local toolName = P.formatToolName(item)
    local detail = P.formatToolDetail(item, toolName)
    if method == "item/started" then
      self.toolStartedAt[item.id] = params.startedAtMs
      self:emitPacketEvent({
        type = "tool_started",
        sessionId = self.localId,
        turnId = turnId,
        toolName = toolName,
        toolCallId = item.id,
        details = detail,
        metadata = { itemType = item.type, detail = detail },
      }, pkt)
      return
    end

    local startedAt = self.toolStartedAt[item.id]
    self.toolStartedAt[item.id] = nil
    local durationMs = P.nullOr(item.durationMs, nil)
    if durationMs ~= nil then
      if not P.isStrictInt(durationMs) then
        P.raiseErr(P.newProtocolError("item/completed item.durationMs must be an integer"))
      end
    elseif startedAt ~= nil then
      durationMs = params.completedAtMs - startedAt
    end

    local itemError = P.nullOr(item.error, nil)
    local failed =
      item.status == "failed"
      or item.status == "declined"
      or item.status == "errored"
      or itemError ~= nil
    local errorMessage = nil
    if failed then
      if type(itemError) == "string" then
        errorMessage = itemError
      elseif P.isPlainObject(itemError) and type(itemError.message) == "string" then
        errorMessage = itemError.message
      end
    end

    local ev = {
      type = failed and "tool_failed" or "tool_completed",
      sessionId = self.localId,
      turnId = turnId,
      toolName = toolName,
      toolCallId = item.id,
      details = detail,
      metadata = {
        itemType = item.type,
        status = P.isNonEmpty(item.status) and item.status or (failed and "failed" or "completed"),
        failed = failed,
        durationMs = durationMs ~= nil and durationMs or P.JSON_NULL,
        detail = detail,
      },
    }
    if errorMessage ~= nil and errorMessage ~= "" then
      ev.error = errorMessage
    end
    self:emitPacketEvent(ev, pkt)
    return
  end

  if method == "item/fileChange/patchUpdated" then
    if type(params.itemId) ~= "string" or params.itemId == "" then
      P.raiseErr(P.newProtocolError("item/fileChange/patchUpdated missing string itemId"))
    end
    if not P.isArray(params.changes) then
      P.raiseErr(P.newProtocolError("Invalid Codex file change patch"))
    end
    local changes = P.newArray()
    for _, c in ipairs(params.changes) do
      local kindType = (type(c) == "table" and type(c.kind) == "table") and c.kind.type or nil
      if
        not P.isPlainObject(c)
        or type(c.path) ~= "string"
        or c.path == ""
        or type(c.diff) ~= "string"
        or (kindType ~= "add" and kindType ~= "delete" and kindType ~= "update")
      then
        P.raiseErr(P.newProtocolError("Invalid Codex file change patch"))
      end
      changes[#changes + 1] = { path = c.path, kind = kindType, patch = c.diff }
    end
    self:emitPacketEvent({
      type = "tool_patch_updated",
      sessionId = self.localId,
      turnId = turnId,
      toolCallId = params.itemId,
      metadata = { changes = changes },
    }, pkt)
    return
  end

  if method == "item/commandExecution/terminalInteraction" then
    if type(params.itemId) ~= "string" or params.itemId == "" then
      P.raiseErr(P.newProtocolError("item/commandExecution/terminalInteraction missing string itemId"))
    end
    if type(params.stdin) ~= "string" then
      P.raiseErr(P.newProtocolError("item/commandExecution/terminalInteraction missing string stdin"))
    end
    if not P.isNull(params.processId) and type(params.processId) ~= "string" then
      P.raiseErr(P.newProtocolError("item/commandExecution/terminalInteraction processId must be a string or null"))
    end
    self:emitPacketEvent({
      type = "tool_interaction",
      sessionId = self.localId,
      turnId = turnId,
      toolCallId = params.itemId,
      text = params.stdin,
      metadata = { processId = P.nullOr(params.processId, P.JSON_NULL) },
    }, pkt)
    return
  end

  if method == "model/rerouted" then
    if type(params.toModel) ~= "string" or params.toModel == "" then
      P.raiseErr(P.newProtocolError("model/rerouted missing string toModel"))
    end
    self.model = params.toModel
    self:emitPacketEvent({
      type = "model_updated",
      sessionId = self.localId,
      turnId = turnId,
      model = self.model,
    }, pkt)
    return
  end

  if method == "thread/tokenUsage/updated" then
    local usage = params.tokenUsage
    if not P.isPlainObject(usage) then
      P.raiseErr(P.newProtocolError("thread/tokenUsage/updated missing object params.tokenUsage"))
    end
    local total = P.normalizeTokenUsage(usage.total, "tokenUsage.total")
    local last = P.normalizeTokenUsage(usage.last, "tokenUsage.last")
    local payload = {
      total = total,
      last = last,
      cumulative = true,
    }
    if not P.isNull(usage.modelContextWindow) then
      if not P.isStrictInt(usage.modelContextWindow) or usage.modelContextWindow < 0 then
        P.raiseErr(P.newProtocolError("tokenUsage.modelContextWindow must be a non-negative integer"))
      end
      payload.modelContextWindow = usage.modelContextWindow
    end
    local ev = {
      type = "usage_updated",
      sessionId = self.localId,
      turnId = turnId,
      usage = payload,
    }
    if self.model ~= "" then
      ev.model = self.model
    end
    self:emitPacketEvent(ev, pkt)
    return
  end

  if method == "error" then
    if type(params.willRetry) ~= "boolean" then
      P.raiseErr(P.newProtocolError("Codex error notification params.willRetry must be a boolean"))
    end
    if not P.isPlainObject(params.error) then
      P.raiseErr(P.newProtocolError("Codex error notification missing object params.error"))
    end
    local metadata = {
      event_name = "codex.turn.error",
      will_retry = params.willRetry,
    }
    local info = P.nullOr(params.error.codexErrorInfo, nil)
    if P.isPlainObject(info) then
      local keyCount = 0
      local singleKey = nil
      for k in pairs(info) do
        keyCount = keyCount + 1
        singleKey = k
      end
      if keyCount ~= 1 then
        P.raiseErr(P.newProtocolError("Codex codexErrorInfo must contain one error type"))
      end
      info = singleKey
    end
    if info ~= nil then
      metadata.provider_error_type = info
    end
    local errMsg = not P.isNull(params.error.message) and tostring(params.error.message) or ""
    self:emitPacketEvent({
      type = "turn_error",
      sessionId = self.localId,
      turnId = turnId,
      error = errMsg,
      metadata = metadata,
    }, pkt)
    return
  end

  if method == "turn/completed" then
    if not P.isPlainObject(params.turn) then
      P.raiseErr(P.newProtocolError("turn/completed missing object params.turn"))
    end
    local turn = params.turn
    if type(turn.status) ~= "string" then
      P.raiseErr(P.newProtocolError("turn/completed missing string turn.status"))
    end
    local status = turn.status
    local turnErr = P.nullOr(turn.error, nil)
    local completedProviderTurnId = (not P.isNull(turn.id) and tostring(turn.id))
      or self.providerTurnId
      or nil
    if completedProviderTurnId ~= nil and not self.finishedProviderTurns[completedProviderTurnId] then
      self.finishedProviderTurns[completedProviderTurnId] = true
      self.finishedProviderTurnOrder[#self.finishedProviderTurnOrder + 1] = completedProviderTurnId
      if #self.finishedProviderTurnOrder > 256 then
        local evicted = table.remove(self.finishedProviderTurnOrder, 1)
        if evicted ~= nil then
          self.finishedProviderTurns[evicted] = nil
        end
      end
    end
    local wasCancelled = self.cancelRequested == true
    local waiter = self.turnWaiter
    self.turnWaiter = nil
    self.activeTurnId = nil
    self.providerTurnId = nil
    self.cancelRequested = false
    self.turnTerminalEmitted = true
    self.toolStartedAt = {}

    -- Cancel any lingering approval waiters for this completed turn.
    local approvals = self.pendingApprovals
    self.pendingApprovals = {}
    for _, slot in pairs(approvals) do
      slot:resolve(P.APPROVAL_CANCELLED)
    end

    local metadata = {
      status = status,
      error = turnErr ~= nil and turnErr or P.JSON_NULL,
    }

    if status == "completed" then
      metadata.event_name = "codex.turn.completed"
      self:emitPacketEvent({
        type = "turn_completed",
        sessionId = self.localId,
        turnId = turnId,
        metadata = metadata,
      }, pkt, completedProviderTurnId)
      if waiter then
        waiter:resolve({ status = "completed" })
      end
    elseif status == "interrupted" and wasCancelled then
      metadata.event_name = "codex.turn.cancelled"
      self:emitPacketEvent({
        type = "turn_cancelled",
        sessionId = self.localId,
        turnId = turnId,
        metadata = metadata,
      }, pkt, completedProviderTurnId)
      if waiter then
        waiter:resolve({ status = "cancelled" })
      end
    elseif status == "failed" then
      metadata.event_name = "codex.turn.failed"
      local msg = tostring(
        (type(turnErr) == "table" and P.isNonEmpty(turnErr.message) and turnErr.message)
          or "provider_failed"
      )
      local errCode = nil
      if type(turnErr) == "table" then
        if not P.isNull(turnErr.code) then
          errCode = tostring(turnErr.code)
        elseif type(turnErr.codexErrorInfo) == "string" and turnErr.codexErrorInfo ~= "" then
          errCode = turnErr.codexErrorInfo
        elseif P.isPlainObject(turnErr.codexErrorInfo) then
          for k in pairs(turnErr.codexErrorInfo) do
            errCode = tostring(k)
            break
          end
        end
      end
      local failEv = {
        type = "turn_failed",
        sessionId = self.localId,
        turnId = turnId,
        error = msg,
        failureReason = "execution",
        reconcile = false,
        metadata = metadata,
      }
      if P.isNonEmpty(errCode) then
        failEv.code = errCode
      end
      self:emitPacketEvent(failEv, pkt, completedProviderTurnId)
      if waiter then
        waiter:resolve({
          status = "failed",
          failureReason = "execution",
          error = msg,
          reconcile = false,
        })
      end
    else
      metadata.event_name = "codex.turn.failed"
      local msg = "Unsupported Codex turn status: " .. status
      self:emitPacketEvent({
        type = "turn_failed",
        sessionId = self.localId,
        turnId = turnId,
        error = msg,
        failureReason = "protocol",
        reconcile = true,
        metadata = metadata,
      }, pkt, completedProviderTurnId)
      if waiter then
        waiter:resolve({
          status = "failed",
          failureReason = "protocol",
          error = msg,
          reconcile = true,
        })
      end
    end
    return
  end

  if P.startsWith(method, "item/") then
    local suffix = method:match("/([^/]+)$") or ""
    if suffix == "progress" or suffix == "outputDelta" then
      if type(params.itemId) ~= "string" or params.itemId == "" then
        P.raiseErr(P.newProtocolError(method .. " missing string itemId"))
      end
      local text = suffix == "progress" and params.message or params.delta
      if type(text) ~= "string" then
        P.raiseErr(P.newProtocolError(method .. " missing string text"))
      end
      self:emitPacketEvent({
        type = "tool_output_delta",
        sessionId = self.localId,
        turnId = turnId,
        toolCallId = params.itemId,
        text = text,
        metadata = { kind = suffix == "progress" and "progress" or "output" },
      }, pkt)
    end
  end
end

function CodexAppServer:close(timeoutMs)
  if self.closeToken ~= nil then
    if not self.closeDone then
      task.multi_wait(self.closeToken)
    end
    return
  end
  self.closing = true
  self.closed = true
  self.closeToken = {}
  self.closeDone = false
  local ok, err = pcall(function()
    self:_performClose(timeoutMs ~= nil and timeoutMs or self.shutdownTimeoutMs)
  end)
  self.closeDone = true
  task.multi_wakeup(self.closeToken)
  if not ok then
    P.raiseErr(err)
  end
end

function CodexAppServer:_performClose(timeoutMs)
  local parsedBudget = P.toFiniteNumber(timeoutMs)
  local budgetMs = (parsedBudget ~= nil and parsedBudget >= 0)
    and parsedBudget
    or P.DEFAULT_SHUTDOWN_TIMEOUT_MS
  local started = P.nowMs()
  local deadline = started + budgetMs

  self:_rejectAllWaiters(P.newAppServerUnavailable("Codex app-server was closed"), {
    emitTurnFailed = false,
  })

  if type(self.proc.snapshotChildren) == "function" then
    pcall(self.proc.snapshotChildren, self.proc)
  end

  pcall(self.proc.closeStdin, self.proc)

  local exitTok = {}
  local procExited = self.exited
  if not procExited then
    task.fork(function()
      local wOk, exitInfo = pcall(self.proc.wait, self.proc)
      if wOk and type(exitInfo) == "table" and P.isInteger(exitInfo.code) then
        self.exitCode = exitInfo.code
      end
      procExited = true
      task.wakeup(exitTok)
    end)
  end

  local function waitUntil(stageDeadlineMs)
    if procExited or self.exited then
      return true
    end
    local remaining = P.toDelayMs(stageDeadlineMs - P.nowMs())
    if remaining <= 0 then
      return false
    end
    pcall(task.wait, exitTok, remaining)
    return procExited or self.exited
  end

  local stages = {
    { fraction = 0.6, action = nil },
    { fraction = 0.8, action = "SIGTERM" },
    { fraction = 0.9, action = "SIGKILL" },
  }

  for _, stage in ipairs(stages) do
    if procExited or self.exited then
      break
    end
    if stage.action == "SIGTERM" then
      pcall(self.proc.signal, self.proc, "SIGTERM")
    elseif stage.action == "SIGKILL" then
      pcall(self.proc.kill, self.proc)
    end
    if waitUntil(started + budgetMs * stage.fraction) then
      break
    end
  end

  if not (procExited or self.exited) then
    pcall(self.proc.kill, self.proc)
    local remaining = P.toDelayMs(deadline - P.nowMs())
    if remaining > 0 then
      if not waitUntil(deadline) then
        log.warn("Codex cleanup reached shutdown budget", { sessionId = self.localId })
      end
    else
      waitUntil(P.nowMs() + 200)
    end
  else
    local wOk, exitInfo = pcall(self.proc.wait, self.proc)
    if wOk and type(exitInfo) == "table" and P.isInteger(exitInfo.code) then
      self.exitCode = exitInfo.code
    end
  end
  if procExited then
    self.exited = true
  end

  -- Drain trailing stdout/stderr reader frames before declaring source close sequence.
  self:_waitReaderDone("stdout", 2000)
  self:_waitReaderDone("stderr", 500)

  if self.source ~= nil then
    self.source:close(self.exitCode)
  end
end

local function spawnAppServer(options)
  local opts = type(options) == "table" and options or {}
  local spawnOpts = {
    command = "codex",
    args = P.newArray({ "app-server", "--listen", "stdio://" }),
    env = opts.env or {},
  }
  if not P.isNull(opts.workspace) and opts.workspace ~= "" then
    spawnOpts.cwd = tostring(opts.workspace)
  end
  local proc = process.spawn(spawnOpts)
  local srvOpts = {}
  for k, v in pairs(opts) do
    srvOpts[k] = v
  end
  srvOpts.proc = proc
  local srv = CodexAppServer.new(srvOpts)
  srv:startReaders()
  return srv
end

return {
  CodexAppServer = CodexAppServer,
  spawnAppServer = spawnAppServer,
}
