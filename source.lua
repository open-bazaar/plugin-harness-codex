-- Publish native Codex JSON-RPC protocol traffic independently of turn output
-- consumption. Translated 1-to-1 from 0.3's source.py.
local bcn = require "bcn"
local values = require "values"

local source = {}

local SourceAudit = {}
SourceAudit.__index = SourceAudit

function source.new(context)
	return setmetatable({
		context = values.copy_shallow(context),
		id = bcn.uuid.v7(),
		sequence = 0,
		turn_id = nil,
		turns = {}, -- provider_turn_id -> host_turn_id
		requests = {}, -- direction\0id -> context
	}, SourceAudit)
end

local function req_key(direction, id)
	return direction .. "\0" .. tostring(id)
end

function SourceAudit:stderr(data)
	local ctx = values.copy_shallow(self.context)
	ctx.turn_id = self.turn_id
	bcn.audit.publish("harness.source.stderr", ctx, {
		provider = "codex",
		source_id = self.id,
		data = data,
	})
end

function SourceAudit:publish(data, direction, packet)
	local occurred_at_ms = bcn.now()
	local observed = bcn.monotonic_ns()
	self.sequence = self.sequence + 1
	local ctx = self.context
	if type(packet) == "table" then
		local params = values.is_table(packet.params) and packet.params or {}
		local result = values.is_table(packet.result) and packet.result or {}
		local thread = values.opt(params.thread) or values.opt(result.thread)
		local turn = values.opt(params.turn) or values.opt(result.turn)
		local provider_session_id = values.opt(params.threadId)
			or (values.is_table(thread) and values.opt(thread.id) or nil)
		local provider_turn_id = values.opt(params.turnId)
			or (values.is_table(turn) and values.opt(turn.id) or nil)

		if provider_session_id ~= nil and self.context.provider_session_id == nil then
			self.context = values.copy_shallow(self.context)
			self.context.provider_session_id = provider_session_id
			ctx = self.context
		end

		local pkt_method = values.opt(packet.method)
		local pkt_id = values.opt(packet.id)
		if pkt_method == nil and pkt_id ~= nil then
			local key = req_key(direction, pkt_id)
			local saved = self.requests[key]
			if saved ~= nil then
				self.requests[key] = nil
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

		ctx = values.copy_shallow(ctx)
		ctx.turn_id = host_turn_id
		ctx.provider_session_id = provider_session_id or ctx.provider_session_id
		ctx.provider_turn_id = provider_turn_id or ctx.provider_turn_id

		if pkt_method ~= nil and pkt_id ~= nil then
			local reply_dir = direction == "sent" and "received" or "sent"
			self.requests[req_key(reply_dir, pkt_id)] = ctx
		end
	end

	bcn.audit.publish("harness.source." .. direction, ctx, {
		provider = "codex",
		source_id = self.id,
		sequence = self.sequence,
		direction = direction,
		data = data,
		occurred_at_ms = occurred_at_ms,
		monotonic_ns = observed,
	}, occurred_at_ms)
end

function SourceAudit:closed(returncode)
	bcn.audit.publish("harness.source.closed", self.context, {
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
