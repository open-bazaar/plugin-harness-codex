-- Publish native Codex JSON-RPC protocol traffic through bcn.events, independently of
-- turn output consumption, for whoever follows it.
local bcn = require "bcn"
local values = require "values"

local source = {}

local EMPTY = values.EMPTY

local PROVIDER <const> = "codex"
local EVENT_STDERR <const> = "harness.source.stderr"
local EVENT_CLOSED <const> = "harness.source.closed"

local EVENT_NAMES = {
	sent = "harness.source.sent",
	received = "harness.source.received",
}

-- bcn.events.publish encodes context and payload before returning, so these scratch
-- tables are refilled for every packet instead of allocating new ones.
local scratch_ctx = {}
local scratch_payload = { provider = PROVIDER }

local function fill_ctx(base)
	for k in pairs(scratch_ctx) do
		scratch_ctx[k] = nil
	end
	for k, v in pairs(base) do
		scratch_ctx[k] = v
	end
	return scratch_ctx
end

local SourceAudit = {}
SourceAudit.__index = SourceAudit

function source.new(context)
	return setmetatable({
		context = values.copy_shallow(context),
		id = bcn.uuid.v7(),
		sequence = 0,
		turn_id = nil,
		turns = {}, -- provider_turn_id -> host_turn_id
		requests = { sent = {}, received = {} }, -- direction -> id -> context
	}, SourceAudit)
end

function SourceAudit:stderr(data)
	if not bcn.events.subscribed(EVENT_STDERR) then
		return
	end
	local ctx = fill_ctx(self.context)
	ctx.turn_id = self.turn_id
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = nil
	payload.direction = nil
	payload.data = data
	payload.occurred_at_ms = nil
	payload.monotonic_ns = nil
	bcn.events.publish(EVENT_STDERR, ctx, payload)
	payload.data = nil
end

function SourceAudit:publish(data, direction, packet, known_id, known_method, known_params)
	self.sequence = self.sequence + 1
	-- every packet would be one event; when nobody follows them, build none
	if not bcn.events.subscribed(EVENT_NAMES[direction]) then
		return
	end
	local occurred_at_ms = bcn.now()
	local observed = bcn.monotonic_ns()
	local ctx = self.context
	if type(packet) == "table" then
		local params = known_params or (values.is_table(packet.params) and packet.params or EMPTY)
		local result = values.is_table(packet.result) and packet.result or EMPTY
		local thread = values.opt(params.thread) or values.opt(result.thread)
		local turn = values.opt(params.turn) or values.opt(result.turn)
		local provider_session_id = values.opt(params.threadId)
			or (values.is_table(thread) and values.opt(thread.id) or nil)
		local provider_turn_id = values.opt(params.turnId)
			or (values.is_table(turn) and values.opt(turn.id) or nil)

		if provider_session_id ~= nil and self.context.provider_session_id == nil then
			self.context.provider_session_id = provider_session_id
		end

		local pkt_method = known_method
		local pkt_id = known_id
		if known_params == nil then
			pkt_method = values.opt(packet.method)
			pkt_id = values.opt(packet.id)
		end
		if pkt_method == nil and pkt_id ~= nil then
			local pending = self.requests[direction]
			local saved = pending[pkt_id]
			if saved ~= nil then
				pending[pkt_id] = nil
				ctx = saved
			end
		end

		local host_turn_id
		if provider_turn_id ~= nil then
			host_turn_id = self.turns[provider_turn_id]
			if host_turn_id == nil then
				host_turn_id = self.turn_id
			end
		elseif direction == "sent" and values.starts_with(pkt_method, "turn/") then
			host_turn_id = self.turn_id
		else
			host_turn_id = ctx.turn_id
		end

		if provider_turn_id ~= nil and host_turn_id ~= nil then
			self.turns[provider_turn_id] = host_turn_id
		end

		-- a request's context is kept for its reply, so only that case needs its own copy
		if pkt_method ~= nil and pkt_id ~= nil then
			ctx = values.copy_shallow(ctx)
		else
			ctx = fill_ctx(ctx)
		end
		ctx.turn_id = host_turn_id
		ctx.provider_session_id = provider_session_id or ctx.provider_session_id
		ctx.provider_turn_id = provider_turn_id or ctx.provider_turn_id

		if pkt_method ~= nil and pkt_id ~= nil then
			local reply_dir = direction == "sent" and "received" or "sent"
			self.requests[reply_dir][pkt_id] = ctx
		end
	end

	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = self.sequence
	payload.direction = direction
	payload.data = data
	payload.occurred_at_ms = occurred_at_ms
	payload.monotonic_ns = observed
	bcn.events.publish(EVENT_NAMES[direction], ctx, payload, occurred_at_ms)
	payload.data = nil
end

function SourceAudit:closed(returncode)
	bcn.events.publish(EVENT_CLOSED, self.context, {
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
