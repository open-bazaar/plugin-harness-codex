-- Native Codex JSON-lines protocol audit stream (0.3 contrib-codex/source.py parity).

local audit = require("bazaar.audit")
local crypto = require("bazaar.crypto")
local time = require("bazaar.time")
local P = require("./protocol")

local SourceAudit = {}
SourceAudit.__index = SourceAudit

local function newUuid7()
  local ms = math.floor(time.nowMs())
  local rnd = crypto.randomBytes(10)
  local b1 = (ms >> 40) & 0xff
  local b2 = (ms >> 32) & 0xff
  local b3 = (ms >> 24) & 0xff
  local b4 = (ms >> 16) & 0xff
  local b5 = (ms >> 8) & 0xff
  local b6 = ms & 0xff
  local r1, r2, r3, r4, r5, r6, r7, r8, r9, r10 = string.byte(rnd, 1, 10)
  local b7 = 0x70 | (r1 & 0x0f)
  local b8 = r2
  local b9 = 0x80 | (r3 & 0x3f)
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    b1, b2, b3, b4, b5, b6, b7, b8, b9, r4, r5, r6, r7, r8, r9, r10
  )
end

local function cloneContext(base)
  local out = {}
  if type(base) == "table" then
    for k, v in pairs(base) do
      if not P.isNull(v) then
        out[k] = v
      end
    end
  end
  return out
end

local function requestKey(direction, id)
  return direction .. ":" .. type(id) .. ":" .. tostring(id)
end

function SourceAudit.new(options)
  local opts = type(options) == "table" and options or {}
  local ctx = {
    harness = "codex",
  }
  if P.isNonEmpty(opts.sessionId) then
    ctx.session_id = tostring(opts.sessionId)
  end
  if P.isNonEmpty(opts.providerSessionId) then
    ctx.provider_session_id = tostring(opts.providerSessionId)
  end
  return setmetatable({
    id = newUuid7(),
    context = ctx,
    sequence = 0,
    turnId = nil,
    turns = {},
    requests = {},
    closed = false,
  }, SourceAudit)
end

function SourceAudit:stderr(data)
  if self.closed then
    return
  end
  local ctx = cloneContext(self.context)
  ctx.turn_id = self.turnId
  pcall(audit.emit, "harness.source.stderr", {
    provider = "codex",
    source_id = self.id,
    data = data,
  }, {
    context = ctx,
  })
end

function SourceAudit:publish(data, direction, packet)
  if self.closed then
    return
  end
  local occurredAtMs = time.nowMs()
  local observedNs = time.monotonicNs()
  self.sequence = self.sequence + 1
  local context = self.context

  if type(packet) == "table" then
    local params = P.isPlainObject(packet.params) and packet.params or {}
    local result = P.isPlainObject(packet.result) and packet.result or {}
    local thread = (P.isPlainObject(params.thread) and params.thread)
      or (P.isPlainObject(result.thread) and result.thread)
      or nil
    local turn = (P.isPlainObject(params.turn) and params.turn)
      or (P.isPlainObject(result.turn) and result.turn)
      or nil

    local providerSessionId = P.nullOr(params.threadId, nil)
    if providerSessionId == nil and thread ~= nil then
      providerSessionId = P.nullOr(thread.id, nil)
    end
    if providerSessionId ~= nil then
      providerSessionId = tostring(providerSessionId)
    end

    local providerTurnId = P.nullOr(params.turnId, nil)
    if providerTurnId == nil and turn ~= nil then
      providerTurnId = P.nullOr(turn.id, nil)
    end
    if providerTurnId ~= nil then
      providerTurnId = tostring(providerTurnId)
    end

    if providerSessionId ~= nil and self.context.provider_session_id == nil then
      self.context = cloneContext(self.context)
      self.context.provider_session_id = providerSessionId
      context = self.context
    end

    local pktMethod = P.nullOr(packet.method, nil)
    local pktId = P.nullOr(packet.id, nil)
    if pktMethod == nil and pktId ~= nil then
      local key = requestKey(direction, pktId)
      if self.requests[key] ~= nil then
        context = self.requests[key]
        self.requests[key] = nil
      end
    end

    local hostTurnId
    if providerTurnId ~= nil then
      hostTurnId = self.turns[providerTurnId]
      if hostTurnId == nil then
        hostTurnId = self.turnId
      end
    elseif direction == "sent" and type(pktMethod) == "string" and P.startsWith(pktMethod, "turn/") then
      hostTurnId = self.turnId
    else
      hostTurnId = context.turn_id
    end

    if providerTurnId ~= nil and hostTurnId ~= nil then
      self.turns[providerTurnId] = hostTurnId
    end

    context = cloneContext(context)
    context.turn_id = hostTurnId
    context.provider_session_id = providerSessionId or context.provider_session_id
    context.provider_turn_id = providerTurnId or context.provider_turn_id

    if pktMethod ~= nil and pktId ~= nil then
      local replyDir = direction == "sent" and "received" or "sent"
      self.requests[requestKey(replyDir, pktId)] = context
    end
  end

  local payload = {
    provider = "codex",
    source_id = self.id,
    sequence = self.sequence,
    direction = direction,
    data = data,
    occurred_at_ms = occurredAtMs,
    monotonic_ns = observedNs,
  }
  pcall(audit.emit, "harness.source." .. direction, payload, {
    occurredAtMs = occurredAtMs,
    monotonicNs = observedNs,
    context = context,
  })
end

function SourceAudit:close(returncode)
  if self.closed then
    return
  end
  self.closed = true
  local payload = {
    source_id = self.id,
    sequence = self.sequence,
    returncode = returncode ~= nil and returncode or P.JSON_NULL,
  }
  pcall(audit.emit, "harness.source.closed", payload, {
    context = cloneContext(self.context),
  })
end

return SourceAudit
