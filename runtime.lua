-- Implement the public 0.4 Harness contract with session-owned Codex app-server
-- processes.
local bcn = require "bcn"
local approval = require "approval"
local errors = require "errors"
local source_mod = require "source"
local transport = require "transport"
local values = require "values"

local runtime_mod = {}

local EMPTY = values.EMPTY

local PROVIDER <const> = "codex"
local DEFAULT_TURN_TIMEOUT_MS <const> = 600000
local DEFAULT_STARTUP_TIMEOUT_MS <const> = 60000
local DEFAULT_STARTUP_TIMEOUT_SEC <const> = 60
local DEFAULT_SHUTDOWN_TIMEOUT_MS <const> = 5000
local DEFAULT_SHUTDOWN_TIMEOUT_SEC <const> = 5
local DEFAULT_RECONCILE_TIMEOUT_MS <const> = 60000
local DEFAULT_BACKGROUND_TIMEOUT_MS <const> = 60000
local FORCE_CLOSE_WAIT_MS <const> = 500
local INIT_ATTEMPTS <const> = 2
local RECONCILE_ATTEMPTS <const> = 2
local APPROVAL_POLICY <const> = "on-request"

local RATE_LIMIT_WINDOWS = { "primary", "secondary" }

local SANDBOX_POLICIES = {
	["workspace-write"] = "workspace-write",
	["danger-full-access"] = "danger-full-access",
}

local TOOL_TYPE_NAMES = {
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

local COMMAND_ACTIONS = {
	read = "read",
	listFiles = "list",
	search = "search",
	unknown = "other",
}

local IGNORED_ITEMS = {
	userMessage = true,
	hookPrompt = true,
	agentMessage = true,
	plan = true,
	reasoning = true,
	enteredReviewMode = true,
	exitedReviewMode = true,
}

local DELTA_METHODS = {
	["item/agentMessage/delta"] = { kind = "agent_message", index_key = nil },
	["item/plan/delta"] = { kind = "plan", index_key = nil },
	["item/reasoning/summaryTextDelta"] = { kind = "reasoning_summary", index_key = "summaryIndex" },
	["item/reasoning/textDelta"] = { kind = "reasoning_text", index_key = "contentIndex" },
}

local FAILED_ITEM_STATUSES = {
	failed = true,
	declined = true,
	errored = true,
}

local VALID_PATCH_KINDS = {
	add = true,
	delete = true,
	update = true,
}

local function turn_failure(turn_obj, needs_reconciliation)
	if not values.is_table(turn_obj) or not values.is_string(turn_obj.status) then
		error(errors.protocol("Codex turn missing status"), 0)
	end
	if turn_obj.status == "completed" then
		return nil
	end
	local err_obj = values.is_table(turn_obj.error) and turn_obj.error or EMPTY
	local reason, message
	if turn_obj.status == "failed" then
		reason = "execution"
		message = values.opt(err_obj.message) or "provider_failed"
	else
		reason = "protocol"
		message = "Unsupported Codex turn status: " .. tostring(turn_obj.status)
	end
	return {
		reason = reason,
		message = tostring(message),
		needs_reconciliation = (needs_reconciliation == true) and (reason == "protocol"),
		code = values.opt(err_obj.code),
	}
end

local function first_word(s)
	local start = bcn.text.first_non_space(s)
	if start == nil then
		return nil
	end
	local n = #s
	local i = start + 1
	while i <= n do
		local b = s:byte(i)
		if (b < 0x80 or b >= 0xC0) and bcn.text.is_space_at(s, i) then
			return s:sub(start, i - 1)
		end
		i = i + 1
	end
	return start == 1 and s or s:sub(start)
end

local function join_instructions(items)
	if not values.is_table(items) or #items == 0 then
		return ""
	end
	local n = #items
	local out = table.create(n)
	for i = 1, n do
		out[i] = tostring(items[i])
	end
	return table.concat(out, "\n\n")
end

local function map_usage(u)
	if not values.is_table(u) then
		error(errors.protocol("Invalid Codex tokenUsage block"), 0)
	end
	return {
		input_tokens = math.max(0, (u.inputTokens or 0) - (u.cachedInputTokens or 0)),
		cached_input_tokens = u.cachedInputTokens or 0,
		cache_write_input_tokens = values.opt(u.cacheWriteInputTokens),
		output_tokens = u.outputTokens or 0,
		reasoning_output_tokens = values.opt(u.reasoningOutputTokens),
		total_tokens = u.totalTokens or 0,
	}
end

-- ends_with_segment reports whether method's last "/"-separated segment is seg,
-- where tail is "/" .. seg; it allocates nothing.
local function ends_with_segment(method, tail)
	local start = #method - #tail + 1
	return start > 1 and method:find(tail, start, true) ~= nil
end

local function build_tool_detail(item, name)
	local itype = item.type
	if itype == "commandExecution" then
		local raw_actions = item.commandActions
		local actions = table.create(values.is_table(raw_actions) and #raw_actions or 0)
		for _, act in ipairs(values.is_table(raw_actions) and raw_actions or EMPTY) do
			local mapped = COMMAND_ACTIONS[act.type]
			if mapped == nil then
				error(errors.protocol("Unsupported Codex commandAction type: " .. tostring(act.type)), 0)
			end
			actions[#actions + 1] = {
				kind = mapped,
				command = act.command,
				path = values.opt(act.path),
				query = values.opt(act.query),
			}
		end
		return {
			kind = "command",
			command = item.command,
			cwd = item.cwd,
			exit_code = values.opt(item.exitCode),
			output = values.opt(item.aggregatedOutput),
			actions = bcn.json.array(actions),
		}
	elseif itype == "mcpToolCall" then
		local res_text = nil
		local res = item.result
		if values.is_table(res) then
			local texts = {}
			for _, block in ipairs(values.is_table(res.content) and res.content or EMPTY) do
				if values.is_table(block) and block.type == "text" and values.is_string(block.text) then
					texts[#texts + 1] = block.text
				end
			end
			if #texts > 0 then
				res_text = table.concat(texts, "\n")
			end
		end
		return {
			kind = "mcp",
			server = item.server,
			tool = item.tool,
			arguments = bcn.json.strip_nulls(item.arguments),
			result = res_text,
		}
	elseif itype == "fileChange" then
		local raw_changes = item.changes
		local changes = table.create(values.is_table(raw_changes) and #raw_changes or 0)
		for _, ch in ipairs(values.is_table(raw_changes) and raw_changes or EMPTY) do
			changes[#changes + 1] = {
				path = ch.path,
				kind = ch.kind.type,
			}
		end
		return {
			kind = "change",
			changes = bcn.json.array(changes),
		}
	elseif itype == "webSearch" then
		local act = item.action
		if values.is_table(act) then
			if act.type == "search" then
				return { kind = "web", action = "search", query = values.opt(act.query) }
			elseif act.type == "openPage" then
				return { kind = "web", action = "open", url = values.opt(act.url) }
			elseif act.type == "findInPage" then
				return { kind = "web", action = "find", url = values.opt(act.url), query = values.opt(act.pattern) }
			end
		end
		local q = values.opt(item.query)
		if q == "" then
			q = nil
		end
		return { kind = "web", action = "search", query = q }
	elseif itype == "imageView" then
		return { kind = "file", action = "read", path = item.path }
	elseif itype == "collabAgentToolCall" then
		return { kind = "agent", description = item.prompt }
	end
	local output = values.opt(item.result)
	if output == nil then
		output = values.opt(item.output)
	end
	if output == nil then
		output = values.opt(item.contentItems)
	end
	return {
		kind = "other",
		name = name,
		input = bcn.json.strip_nulls(item.arguments),
		output = bcn.json.strip_nulls(output),
	}
end

local TurnStream = {}
TurnStream.__index = TurnStream

local function new_turn_stream(connection, turn, stream_id, timeout_ms, model)
	local stream
	stream = setmetatable({
		connection = connection,
		turn = turn,
		stream_id = stream_id,
		timeout_ms = timeout_ms,
		model = model,
		provider_turn_id = nil,
		finished = false,
		initial_error = nil,
		started_at = {},
		-- reused across every queue wait of this stream's pump
		wait_state = {},
		is_finished = function()
			return stream.finished
		end,
	}, TurnStream)
	return stream
end

function TurnStream:output(payload, packet, params)
	return {
		session_id = self.turn.session_id,
		turn_id = self.turn.id,
		payload = payload,
		provider = PROVIDER,
		provider_event = packet.method,
		provider_session_id = self.connection.session.provider_thread_id,
		provider_turn_id = self.provider_turn_id,
		occurred_at_ms = values.opt(params.completedAtMs)
			or values.opt(params.startedAtMs)
			or values.opt(packet.emittedAtMs),
		raw = bcn.json.strip_nulls(packet),
	}
end

function TurnStream:emit(event)
	bcn.send(self.connection.owner.agent_address, "turn_event", self.stream_id, event)
end

-- read_event is the body of next_event, run under pcall.
function TurnStream:read_event()
	if self.initial_error ~= nil then
		local err = self.initial_error
		self.initial_error = nil
		self.finished = true
		return {
			session_id = self.turn.session_id,
			turn_id = self.turn.id,
			payload = {
				type = "failed",
				event_name = "codex.turn.start.unknown",
				failure = errors.failure(err, true),
			},
			provider = PROVIDER,
			provider_event = "turn/start",
			provider_session_id = self.connection.session.provider_thread_id,
		}
	end
	if self.model ~= nil then
		local model = self.model
		self.model = nil
		return {
			session_id = self.turn.session_id,
			turn_id = self.turn.id,
			payload = { type = "model.updated", model = model },
			provider = PROVIDER,
			provider_event = "turn/start",
			provider_session_id = self.connection.session.provider_thread_id,
			provider_turn_id = self.provider_turn_id,
		}
	end

	while not self.finished do
		local packet = self.connection.server.events:pop_wait(self.is_finished, self.wait_state)
		if packet == nil then
			return nil
		end
		if packet.__transport_error ~= nil then
			error(packet.__transport_error, 0)
		end
		local params = packet.params
		if type(params) ~= "table" then
			params = EMPTY
		end
		if values.opt(params.threadId) == self.connection.session.provider_thread_id then
			local turn_obj = params.turn
			local provider_turn_id = values.opt(params.turnId)
				or (values.is_table(turn_obj) and values.opt(turn_obj.id) or nil)
			local skip = false
			if provider_turn_id ~= nil then
				if self.provider_turn_id ~= nil and provider_turn_id ~= self.provider_turn_id then
					skip = true
				else
					self.provider_turn_id = provider_turn_id
					local turns = self.connection.owner.turns
					local current = turns[self.turn.session_id]
					if current == nil
						or current.host_turn_id ~= self.turn.id
						or current.provider_turn_id ~= provider_turn_id then
						turns[self.turn.session_id] = {
							host_turn_id = self.turn.id,
							provider_turn_id = provider_turn_id,
						}
					end
				end
			end
			if not skip then
				local method = packet.method
				local delta_spec = DELTA_METHODS[method]
				if delta_spec ~= nil then
					if not values.is_string(params.delta) then
						error(errors.protocol(method .. " requires string delta"), 0)
					end
					local idx = delta_spec.index_key ~= nil and values.opt(params[delta_spec.index_key]) or nil
					if not values.is_int(idx) then
						idx = nil
					end
					return self:output({
						type = "content.delta",
						kind = delta_spec.kind,
						text = params.delta,
						index = idx,
					}, packet, params)
				elseif method == "turn/started" then
					return self:output({ type = "started", event_name = "codex.turn.started" }, packet, params)
				elseif method == "turn/completed" then
					self.finished = true
					local t = params.turn
					local terminal = turn_failure(t, true)
					local metadata = {
						status = t.status,
						error = bcn.json.strip_nulls(t.error),
					}
					if terminal == nil then
						return self:output({
							type = "completed",
							event_name = "codex.turn.completed",
							metadata = metadata,
						}, packet, params)
					end
					return self:output({
						type = "failed",
						event_name = "codex.turn.failed",
						failure = terminal,
						metadata = metadata,
					}, packet, params)
				elseif method == "item/started" or method == "item/completed" then
					local item = params.item
					if not values.is_table(item) or not values.is_string(item.type) then
						error(errors.protocol(method .. " requires item object with type"), 0)
					end
					if not IGNORED_ITEMS[item.type] and values.is_string(item.id) and item.id ~= "" then
						local started = (method == "item/started")
						local ts_key = started and "startedAtMs" or "completedAtMs"
						local ts_val = values.opt(params[ts_key])
						if not values.is_int(ts_val) then
							error(errors.protocol("item lifecycle requires " .. ts_key), 0)
						end
						if item.type == "contextCompaction" then
							return self:output({
								type = started
									and "context.compaction.started"
									or "context.compaction.completed",
								compaction_id = item.id,
							}, packet, params)
						end
						local tool_name = values.opt(item.tool)
						local name = tool_name or values.opt(item.name)
						if values.opt(item.server) ~= nil and tool_name ~= nil then
							name = tostring(item.server) .. "/" .. tostring(tool_name)
						end
						if (name == nil or name == "") and values.is_string(item.command) then
							name = first_word(item.command)
						end
						if name == nil or name == "" then
							name = TOOL_TYPE_NAMES[item.type] or "tool"
						end
						local detail = build_tool_detail(item, name)
						local duration_ms = nil
						if started then
							self.started_at[item.id] = ts_val
						else
							local started_at = self.started_at[item.id]
							self.started_at[item.id] = nil
							duration_ms = values.opt(item.durationMs)
							if duration_ms == nil and started_at ~= nil then
								duration_ms = ts_val - started_at
							end
						end
						local call = {
							call_id = item.id,
							name = name,
							duration_ms = duration_ms,
							detail = detail,
						}
						local item_err = values.opt(item.error)
						if started then
							return self:output({ type = "tool.started", call = call }, packet, params)
						elseif FAILED_ITEM_STATUSES[values.opt(item.status)] or item_err ~= nil then
							local err_msg = nil
							if values.is_table(item_err) then
								err_msg = values.opt(item_err.message)
							elseif values.is_string(item_err) then
								err_msg = item_err
							end
							return self:output({
								type = "tool.failed",
								call = call,
								error_message = err_msg,
							}, packet, params)
						else
							return self:output({ type = "tool.completed", call = call }, packet, params)
						end
					end
				elseif method == "item/fileChange/patchUpdated" then
					local raw_changes = params.changes
					if not values.is_table(raw_changes) or not values.is_string(params.itemId) then
						error(errors.protocol("Invalid Codex file change patch"), 0)
					end
					local entries = table.create(#raw_changes)
					for i = 1, #raw_changes do
						local ch = raw_changes[i]
						if not values.is_table(ch)
							or not values.is_string(ch.path) or ch.path == ""
							or not values.is_string(ch.diff)
							or not values.is_table(ch.kind)
							or not VALID_PATCH_KINDS[ch.kind.type] then
							error(errors.protocol("Invalid Codex file change patch"), 0)
						end
						entries[i] = {
							path = ch.path,
							kind = ch.kind.type,
							patch = ch.diff,
						}
					end
					return self:output({
						type = "tool.patch.updated",
						call_id = params.itemId,
						changes = bcn.json.array(entries),
					}, packet, params)
				elseif method == "item/commandExecution/terminalInteraction" then
					if not values.is_string(params.itemId) or not values.is_string(params.stdin) then
						error(errors.protocol("Invalid Codex terminalInteraction"), 0)
					end
					return self:output({
						type = "tool.interaction",
						call_id = params.itemId,
						stdin = params.stdin,
						process_id = values.opt(params.processId),
					}, packet, params)
				elseif method == "thread/tokenUsage/updated" then
					local usage = params.tokenUsage
					if not values.is_table(usage) then
						error(errors.protocol("thread/tokenUsage/updated missing tokenUsage"), 0)
					end
					return self:output({
						type = "usage.updated",
						total = map_usage(usage.total),
						last = map_usage(usage.last),
						model_context_window = values.opt(usage.modelContextWindow),
					}, packet, params)
				elseif method == "model/rerouted" then
					if not values.is_string(params.toModel) then
						error(errors.protocol("model/rerouted missing toModel"), 0)
					end
					return self:output({ type = "model.updated", model = params.toModel }, packet, params)
				elseif method == "error" then
					if not values.is_bool(params.willRetry) then
						error(errors.protocol("params.willRetry must be a bool"), 0)
					end
					local metadata = { will_retry = params.willRetry }
					local err_obj = params.error
					local info = values.is_table(err_obj) and values.opt(err_obj.codexErrorInfo) or nil
					if values.is_table(info) then
						local first_key, count = nil, 0
						for k in pairs(info) do
							count = count + 1
							first_key = k
						end
						if count ~= 1 then
							error(errors.protocol("codexErrorInfo must contain one error type"), 0)
						end
						info = first_key
					end
					if info ~= nil then
						metadata.provider_error_type = info
					end
					return self:output({
						type = "started",
						event_name = "codex.turn.error",
						metadata = metadata,
					}, packet, params)
				elseif values.starts_with(method, "item/") then
					local progress = ends_with_segment(method, "/progress")
					if progress or ends_with_segment(method, "/outputDelta") then
						local text = progress and params.message or params.delta
						if not values.is_string(params.itemId) or not values.is_string(text) then
							error(errors.protocol(method .. " missing itemId or text"), 0)
						end
						return self:output({
							type = "tool.text.delta",
							call_id = params.itemId,
							kind = progress and "progress" or "output",
							text = text,
						}, packet, params)
					end
				end
			end
		end
	end
	return nil
end

function TurnStream:next_event()
	if self.finished then
		return nil
	end
	local ok, event = pcall(self.read_event, self)
	if ok then
		return event
	end
	self.finished = true
	local err = event
	local is_protocol = (type(err) == "table" and err.kind == "AppServerError")
		or (type(err) ~= "table")
	if type(err) ~= "table" or err.kind == nil then
		err = errors.protocol(tostring(err))
	end
	return {
		session_id = self.turn.session_id,
		turn_id = self.turn.id,
		payload = {
			type = "failed",
			event_name = is_protocol and "codex.turn.protocol.unknown" or "codex.turn.transport.unknown",
			failure = errors.failure(err, true),
		},
		provider = PROVIDER,
		provider_session_id = self.connection.session.provider_thread_id,
		provider_turn_id = self.provider_turn_id,
	}
end

function TurnStream:start_pump()
	bcn.fork(function()
		pcall(function()
			while not self.finished do
				local ev = self:next_event()
				if ev == nil then
					break
				end
				self:emit(ev)
			end
		end)
		self.finished = true
		pcall(self.emit, self, nil)
	end)
end

local function finish_stream(stream)
	if stream == nil then
		return
	end
	stream.finished = true
	if stream.connection ~= nil and stream.connection.server ~= nil then
		stream.connection.server.events:wake()
	end
end

function TurnStream:close(timeout_ms)
	local should_interrupt = not self.finished
		and self.provider_turn_id ~= nil
		and self.connection.server ~= nil
		and not self.connection.server.exited
	finish_stream(self)
	if should_interrupt then
		pcall(self.connection.server.request, self.connection.server, "turn/interrupt", {
			threadId = self.connection.session.provider_thread_id,
			turnId = self.provider_turn_id,
		}, timeout_ms ~= nil and timeout_ms or self.timeout_ms)
	end
end

local Connection = {}
Connection.__index = Connection

local function new_connection(owner, request)
	return setmetatable({
		owner = owner,
		request = request,
		session = { id = request.id, provider_thread_id = nil },
		server = nil,
		source = nil,
		model = nil,
		stream = nil,
		watch_targets = {},
		home = nil,
	}, Connection)
end

function Connection:answer(packet)
	local stream = self.stream
	if stream == nil or stream.finished then
		bcn.log.warning("No active turn owns Codex request %s", tostring(packet.id))
		return approval.decline(packet)
	end
	local params = values.is_table(packet.params) and packet.params or EMPTY
	if values.opt(params.threadId) ~= self.session.provider_thread_id then
		bcn.log.warning("Codex request %s refers to a different thread", tostring(packet.id))
		return approval.decline(packet)
	end
	local provider_turn_id = values.opt(params.turnId)
	if provider_turn_id ~= nil and stream.provider_turn_id ~= nil and provider_turn_id ~= stream.provider_turn_id then
		bcn.log.warning("Codex request %s refers to a different turn", tostring(packet.id))
		return approval.decline(packet)
	end
	local ok, res = pcall(approval.interact, packet, self.session.id, stream.turn.id,
		self.owner.agent_address, stream.timeout_ms)
	if not ok then
		bcn.log.error("Could not handle Codex request %s: %s", tostring(packet.id), tostring(res))
		return approval.decline(packet)
	end
	return res
end

function Connection:notify(packet, method, params)
	method = method or packet.method
	if method == "skills/changed" then
		bcn.send(self.owner.agent_address, "harness_expire", self.session.id)
		return
	end
	if method == "fs/changed" then
		params = params or (values.is_table(packet.params) and packet.params or EMPTY)
		local watch_id = values.opt(params.watchId)
		local expected = watch_id ~= nil and self.watch_targets[watch_id] or nil
		if expected == nil then
			return
		end
		local changed = params.changedPaths
		if not values.is_table(changed) then
			return
		end
		for i = 1, #changed do
			local p = changed[i]
			if values.is_string(p) and bcn.path.clean(p) == expected then
				bcn.send(self.owner.agent_address, "harness_expire", self.session.id)
				return
			end
		end
	end
end

function Connection:watch(startup_ms)
	assert(self.home ~= nil, "codexHome not initialized")
	self.watch_targets = {
		workspace = bcn.path.join(self.request.workspace, "AGENTS.md"),
		["codex-home"] = bcn.path.join(self.home, "AGENTS.md"),
	}
	for watch_id, target_path in pairs(self.watch_targets) do
		local result = self.server:request("fs/watch", {
			watchId = watch_id,
			path = target_path,
		}, startup_ms)
		local watched = values.opt(result.path)
		if not values.is_string(watched) or bcn.path.clean(watched) ~= target_path then
			error(errors.protocol("fs/watch returned a different path"), 0)
		end
	end
end

function Connection:open(timeout_ms)
	local env = values.copy_shallow(self.request.environment)
	if self.owner.api_key ~= nil then
		env.OPENAI_API_KEY = self.owner.api_key
	end
	local startup_ms = self.owner.startup_timeout_ms
	for attempt = 1, INIT_ATTEMPTS do
		self.source = source_mod.new({
			agent_id = self.owner.input.agent_id,
			harness = PROVIDER,
			session_id = self.request.id,
			provider_session_id = self.session.provider_thread_id,
		})
		self.server = transport.start(
			self.request.workspace,
			env,
			function(packet)
				return self:answer(packet)
			end,
			function(packet, method, params)
				self:notify(packet, method, params)
			end,
			timeout_ms,
			self.source
		)
		local ok, err = pcall(function()
			local init_res = self.server:initialize(startup_ms)
			local home = values.opt(init_res.codexHome)
			if not values.is_string(home) or home == "" then
				error(errors.protocol("Codex initialize missing codexHome"), 0)
			end
			self.home = home
			self:watch(startup_ms)
		end)
		if ok then
			return
		end
		if self.server ~= nil then
			self.owner:close_connection(self, timeout_ms)
		end
		if not errors.is(err, "TimeoutError") or attempt == INIT_ATTEMPTS then
			error(err, 0)
		end
		bcn.log.warning("Retrying Codex initialization for session %s after a timeout", tostring(self.session.id))
	end
end

local CodexHarness = {}
CodexHarness.__index = CodexHarness

function runtime_mod.new(input, options)
	options = options or EMPTY
	local startup_sec = tonumber(input.startup_timeout) or DEFAULT_STARTUP_TIMEOUT_SEC
	local shutdown_sec = tonumber(input.shutdown_timeout) or DEFAULT_SHUTDOWN_TIMEOUT_SEC
	local model = values.opt(options.model)
	if model == "" then
		model = nil
	end
	local effort = values.opt(options.effort)
	if effort == "" then
		effort = nil
	end
	local api_key = values.opt(options.api_key)
	if api_key == "" then
		api_key = nil
	end
	return setmetatable({
		input = input,
		agent_address = ".agent." .. input.agent_id,
		startup_timeout_ms = values.clamp_timeout_ms(startup_sec * 1000, DEFAULT_STARTUP_TIMEOUT_MS),
		shutdown_timeout_ms = values.clamp_timeout_ms(shutdown_sec * 1000, DEFAULT_SHUTDOWN_TIMEOUT_MS),
		model = model,
		effort = effort,
		api_key = api_key,
		connections = {}, -- session_id -> Connection
		sessions = {}, -- session_id -> SessionInput
		turns = {}, -- session_id -> { host_turn_id, provider_turn_id }
		closing = {}, -- list of closing AppServer instances
	}, CodexHarness)
end

function CodexHarness:close_connection(connection, timeout_ms)
	if connection == nil or connection.server == nil then
		return nil
	end
	local server = connection.server
	server:close(timeout_ms, false)
	self.closing[#self.closing + 1] = server
	return server
end

function CodexHarness:prune_closing()
	local closing = self.closing
	local n = #closing
	if n == 0 then
		return
	end
	local write = 0
	for i = 1, n do
		local server = closing[i]
		if not server.close_done then
			write = write + 1
			closing[write] = server
		end
	end
	for i = write + 1, n do
		closing[i] = nil
	end
end

function CodexHarness:start_session(request, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	self.sessions[request.id] = request
	local previous = self.connections[request.id]
	self.connections[request.id] = nil
	if previous ~= nil then
		self:close_connection(previous, budget)
	end
	self:prune_closing()

	local connection = new_connection(self, request)
	local ok, err = pcall(function()
		connection:open(budget)
		local sandbox = SANDBOX_POLICIES[request.sandbox_policy]
		if sandbox == nil then
			error(errors.protocol("Unsupported sandbox policy: " .. tostring(request.sandbox_policy)), 0)
		end
		local result = connection.server:request("thread/start", {
			cwd = tostring(request.workspace),
			model = self.model ~= nil and self.model or bcn.json.null,
			developerInstructions = join_instructions(request.instructions),
			approvalPolicy = APPROVAL_POLICY,
			sandbox = sandbox,
		}, budget)
		local thread = result.thread
		if not values.is_table(thread) or not values.is_string(thread.id) then
			error(errors.protocol("Codex thread/start missing thread.id"), 0)
		end
		connection.session = {
			id = request.id,
			provider_thread_id = thread.id,
		}
		connection.model = values.opt(result.model)
	end)
	if not ok then
		if connection.server ~= nil then
			self:close_connection(connection, budget)
		end
		return {
			status = "failed",
			failure = errors.failure(err, false),
		}
	end
	self.connections[request.id] = connection
	return {
		status = "confirmed",
		value = connection.session,
	}
end

function CodexHarness:start_turn(session, turn, stream_id, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local connection = self.connections[session.id]
	if connection == nil or connection.server == nil or connection.server.closed or connection.server.exited then
		return { unavailable = true, message = "The session's Codex app-server has exited" }
	end
	if connection.stream ~= nil and not connection.stream.finished then
		error("The Codex session already owns an active turn", 0)
	end
	local stream = new_turn_stream(connection, turn, stream_id, budget, self.model or connection.model)
	connection.stream = stream
	if connection.source ~= nil then
		connection.source.turn_id = turn.id
	end
	self.turns[session.id] = nil

	local atts = turn.attachments
	local inputs = table.create(1 + (values.is_table(atts) and #atts or 0))
	inputs[1] = { type = "text", text = turn.input_text }
	if values.is_table(atts) then
		for i = 1, #atts do
			local att = atts[i]
			local mt = values.opt(att.media_type) or ""
			if values.starts_with(mt, "image/") then
				inputs[#inputs + 1] = { type = "localImage", path = tostring(att.path) }
			else
				inputs[#inputs + 1] = { type = "text", text = "Attached file: " .. tostring(att.path) }
			end
		end
	end
	local sandbox_policy
	if connection.request.sandbox_policy == "danger-full-access" then
		sandbox_policy = { type = "dangerFullAccess" }
	else
		sandbox_policy = {
			type = "workspaceWrite",
			writableRoots = { tostring(connection.request.workspace) },
			networkAccess = true,
		}
	end

	local ok, res = pcall(connection.server.request, connection.server, "turn/start", {
		threadId = session.provider_thread_id,
		input = inputs,
		clientUserMessageId = turn.id,
		cwd = tostring(connection.request.workspace),
		model = self.model ~= nil and self.model or bcn.json.null,
		effort = self.effort ~= nil and self.effort or bcn.json.null,
		approvalPolicy = APPROVAL_POLICY,
		sandboxPolicy = sandbox_policy,
	}, budget)
	if ok then
		local t = res.turn
		if not values.is_table(t) or not values.is_string(t.id) then
			stream.initial_error = errors.protocol("Codex turn/start missing turn.id")
		else
			stream.provider_turn_id = t.id
			self.turns[session.id] = { host_turn_id = turn.id, provider_turn_id = t.id }
		end
	else
		stream.initial_error = res
	end

	stream:start_pump()
	return { ok = true }
end

function CodexHarness:close_turn(session_id, stream_id, timeout_ms)
	local connection = self.connections[session_id]
	if connection == nil or connection.stream == nil then
		return
	end
	if stream_id ~= nil and connection.stream.stream_id ~= stream_id then
		return
	end
	local budget = timeout_ms ~= nil
		and values.clamp_timeout_ms(timeout_ms, connection.stream.timeout_ms)
		or connection.stream.timeout_ms
	connection.stream:close(budget)
end

function CodexHarness:steer_turn(session, turn, input_text, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local connection = self.connections[session.id]
	if connection == nil or connection.stream == nil or connection.stream.finished then
		return false
	end
	local stream = connection.stream
	if stream.turn.id ~= turn.id or stream.provider_turn_id == nil then
		return false
	end
	local ok, result = pcall(connection.server.request, connection.server, "turn/steer", {
		threadId = session.provider_thread_id,
		expectedTurnId = stream.provider_turn_id,
		input = { { type = "text", text = input_text } },
	}, budget)
	if not ok then
		return false
	end
	return values.opt(result.turnId) == stream.provider_turn_id
end

function CodexHarness:reconcile_session(session, turn, stream_id, has_approval, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_RECONCILE_TIMEOUT_MS)
	if values.opt(session.provider_thread_id) == nil then
		return {
			status = "failed",
			failure = {
				reason = "state_mismatch",
				message = "The Codex session has no provider thread to reconcile",
				needs_reconciliation = false,
			},
		}
	end
	local connection = self.connections[session.id]
	self.connections[session.id] = nil
	if connection == nil then
		local req = self.sessions[session.id]
		if req == nil then
			return {
				status = "failed",
				failure = {
					reason = "unavailable",
					message = "No session input owns this Codex session",
					needs_reconciliation = false,
				},
			}
		end
		connection = new_connection(self, req)
		connection.session = session
	end

	for attempt = 1, RECONCILE_ATTEMPTS do
		if connection.server == nil
			or connection.server.closed
			or connection.server.exited
			or connection.server.reader_done then
			if connection.server ~= nil then
				self:close_connection(connection, budget)
			end
			local open_ok, open_err = pcall(connection.open, connection, budget)
			if not open_ok then
				local needs_rec = errors.is(open_err, "AppServerUnavailable") or errors.is(open_err, "TimeoutError")
				return {
					status = "failed",
					failure = errors.failure(open_err, needs_rec),
				}
			end
		end

		local ok, outcome = pcall(function()
			local result = connection.server:request("thread/read", {
				threadId = session.provider_thread_id,
				includeTurns = true,
			}, budget)
			local thread = result.thread
			if not values.is_table(thread) or thread.id ~= session.provider_thread_id then
				error(errors.app_server("Codex returned a different provider thread", "state_mismatch"), 0)
			end
			local previous = connection.stream
			local status_obj = thread.status
			local status = values.is_table(status_obj) and values.opt(status_obj.type) or nil
			local recovered_stream = nil
			if status == "active" then
				local active_turns = {}
				for _, item in ipairs(values.is_table(thread.turns) and thread.turns or EMPTY) do
					if values.is_table(item) and item.status == "inProgress" then
						active_turns[#active_turns + 1] = item
					end
				end
				local expected = self.turns[session.id]
				if turn == nil
					or not has_approval
					or #active_turns ~= 1
					or expected == nil
					or expected.host_turn_id ~= turn.id
					or expected.provider_turn_id ~= active_turns[1].id then
					error(errors.app_server("The active Codex turn cannot be reconciled", "state_mismatch"), 0)
				end
				finish_stream(previous)
				recovered_stream = new_turn_stream(connection, turn, stream_id, budget, nil)
				recovered_stream.provider_turn_id = active_turns[1].id
				connection.stream = recovered_stream
				if connection.source ~= nil then
					connection.source.turn_id = turn.id
					connection.source.turns[active_turns[1].id] = turn.id
				end
				recovered_stream:start_pump()
			elseif status == "idle" or status == "notLoaded" then
				local response = connection.server:request("thread/resume", {
					threadId = session.provider_thread_id,
					cwd = tostring(connection.request.workspace),
					model = self.model ~= nil and self.model or bcn.json.null,
					developerInstructions = join_instructions(connection.request.instructions),
					approvalPolicy = APPROVAL_POLICY,
					sandbox = SANDBOX_POLICIES[connection.request.sandbox_policy],
				}, budget)
				local resumed = response.thread
				if not values.is_table(resumed) or resumed.id ~= session.provider_thread_id then
					error(errors.app_server("Codex resumed a different provider thread", "state_mismatch"), 0)
				end
				connection.model = values.opt(response.model)
				finish_stream(previous)
				connection.stream = nil
			else
				error(errors.protocol("Unsupported Codex thread status: " .. tostring(status)), 0)
			end
			self.connections[session.id] = connection
			return {
				status = "confirmed",
				value = {
					session = connection.session,
					has_stream = recovered_stream ~= nil,
				},
			}
		end)
		if ok then
			return outcome
		end
		if connection.server ~= nil then
			self:close_connection(connection, budget)
		end
		if errors.is(outcome, "AppServerUnavailable") or errors.is(outcome, "TimeoutError") then
			bcn.log.warning("Codex recovery attempt %d failed for session %s: %s",
				attempt, tostring(session.id), errors.message(outcome))
			if attempt == RECONCILE_ATTEMPTS then
				return {
					status = "failed",
					failure = errors.failure(outcome, true),
				}
			end
		else
			local err_obj = outcome
			if type(err_obj) ~= "table" or err_obj.kind == nil then
				err_obj = errors.protocol(tostring(err_obj))
			end
			return {
				status = "failed",
				failure = errors.failure(err_obj, false),
			}
		end
	end
end

function CodexHarness:has_background_job(session, timeout_ms)
	local connection = self.connections[session.id]
	if connection == nil or connection.server == nil then
		return false
	end
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_BACKGROUND_TIMEOUT_MS)
	local ok, result = pcall(connection.server.request, connection.server, "thread/backgroundTerminals/list", {
		threadId = session.provider_thread_id,
	}, budget)
	if not ok then
		bcn.log.warning("Could not query Codex background terminals for session %s: %s",
			tostring(session.id), tostring(result))
		return true
	end
	local data = result.data
	if not values.is_table(data) then
		bcn.log.warning("Invalid Codex background-terminal response for session %s", tostring(session.id))
		return false
	end
	return #data > 0
end

function CodexHarness:stop_session(session, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms)
	self.sessions[session.id] = nil
	self.turns[session.id] = nil
	local connection = self.connections[session.id]
	self.connections[session.id] = nil
	if connection ~= nil then
		finish_stream(connection.stream)
		local server = self:close_connection(connection, budget)
		if server ~= nil and not server:wait_close(budget) then
			bcn.log.warning("Codex session %s cleanup continues in the background", tostring(session.id))
		end
	end
	self:prune_closing()
	return { status = "confirmed", value = session }
end

function CodexHarness:read_quota(timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.startup_timeout_ms)
	local env = self.api_key ~= nil and { OPENAI_API_KEY = self.api_key } or EMPTY
	local server = nil
	local ok, res, observed_at_ms = pcall(function()
		server = transport.start(
			self.input.workspace,
			env,
			approval.decline,
			nil,
			budget,
			nil
		)
		server:initialize(budget)
		local limits = server:request("account/rateLimits/read", EMPTY, budget)
		local observed = bcn.now()
		return limits, observed
	end)
	if server ~= nil then
		pcall(server.close, server, self.shutdown_timeout_ms)
	end
	if not ok or not values.is_table(res) then
		return nil
	end
	observed_at_ms = observed_at_ms or bcn.now()
	local buckets = {}
	local by_id = res.rateLimitsByLimitId
	if values.is_table(by_id) and next(by_id) ~= nil then
		for _, bucket in pairs(by_id) do
			if values.is_table(bucket) then
				buckets[#buckets + 1] = bucket
			end
		end
	else
		local primary = res.rateLimits
		if values.is_table(primary) then
			buckets[1] = primary
		end
	end
	local windows = {}
	for i = 1, #buckets do
		local bucket = buckets[i]
		local bucket_name = values.opt(bucket.limitName) or values.opt(bucket.normalModelSlug)
		for j = 1, #RATE_LIMIT_WINDOWS do
			local win = bucket[RATE_LIMIT_WINDOWS[j]]
			if values.is_table(win) and values.is_int(win.usedPercent) then
				local resets = values.opt(win.resetsAt)
				windows[#windows + 1] = {
					name = bucket_name,
					duration_minutes = values.opt(win.windowDurationMins),
					remaining_pct = math.max(0, 100 - win.usedPercent),
					resets_at_ms = values.is_int(resets) and (resets * 1000) or nil,
				}
			end
		end
	end
	if #windows == 0 then
		return nil
	end
	return {
		observed_at_ms = observed_at_ms,
		windows = bcn.json.array(windows),
	}
end

function CodexHarness:close()
	local connections = self.connections
	self.connections = {}
	self.sessions = {}
	self.turns = {}
	for _, connection in pairs(connections) do
		finish_stream(connection.stream)
		self:close_connection(connection, self.shutdown_timeout_ms)
	end
	self:prune_closing()
	local closing = self.closing
	if #closing == 0 then
		return
	end
	local deadline = bcn.monotonic_ms() + self.shutdown_timeout_ms
	for i = 1, #closing do
		local remaining = deadline - bcn.monotonic_ms()
		if remaining <= 0 or not closing[i]:wait_close(remaining) then
			bcn.log.warning("Forcing Codex cleanup at the node shutdown deadline")
			for j = 1, #closing do
				closing[j]:force_kill()
			end
			for j = 1, #closing do
				closing[j]:wait_close(FORCE_CLOSE_WAIT_MS)
			end
			break
		end
	end
	self.closing = {}
end

return runtime_mod
