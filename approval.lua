-- Translate Codex server approval requests through the public approval contract.
local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local approval = {}

local EMPTY = values.EMPTY

local COMMAND <const> = "item/commandExecution/requestApproval"
local FILE <const> = "item/fileChange/requestApproval"
local ELICITATION <const> = "mcpServer/elicitation/request"
local PERMISSIONS <const> = "item/permissions/requestApproval"
local USER_INPUT <const> = "item/tool/requestUserInput"
local MCP_APPROVAL_PREFIX <const> = "mcp_tool_call_approval_"
local MCP_DECLINE_SENTINEL <const> = "__codex_mcp_decline__"
local JSONRPC_METHOD_NOT_FOUND <const> = -32601

local EXTRA_SCOPES = { "session", "always" }

local LABELS = {
	once = "Allow",
	session = "Allow for this session",
	always = "Allow and don't ask me again",
}

local function contains(list, target)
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

function approval.decline(packet)
	local method = values.opt(packet.method)
	local params = values.is_table(packet.params) and packet.params or EMPTY
	if method == COMMAND or method == FILE then
		return { decision = "decline" }
	elseif method == PERMISSIONS then
		return { permissions = {} }
	elseif method == USER_INPUT then
		local answers = {}
		local questions = params.questions
		if values.is_table(questions) then
			for _, question in ipairs(questions) do
				if values.is_table(question) and values.starts_with(question.id, MCP_APPROVAL_PREFIX) then
					answers[question.id] = { answers = { MCP_DECLINE_SENTINEL } }
				end
			end
		end
		return { answers = answers }
	elseif method == ELICITATION then
		return { action = "decline", content = bcn.json.null }
	end
	error(errors.app_server("Unsupported Codex server request: " .. tostring(method), "execution", JSONRPC_METHOD_NOT_FOUND), 0)
end

function approval.interact(packet, session_id, turn_id, agent_address, timeout_ms)
	local method = values.opt(packet.method)
	local params = values.is_table(packet.params) and packet.params or EMPTY
	local scopes = { "once" }
	local amendment = nil
	local action = nil

	if method == COMMAND or method == FILE then
		action = method == COMMAND and "command_execution" or "file_change"
		local decisions = params.availableDecisions
		if not values.is_table(decisions) then
			decisions = EMPTY
		end
		if method == FILE or contains(decisions, "acceptForSession") then
			scopes[#scopes + 1] = "session"
		end
		for _, decision in ipairs(decisions) do
			if values.is_table(decision) then
				if values.opt(decision.acceptWithExecpolicyAmendment) ~= nil then
					amendment = decision
				elseif values.is_table(decision.applyNetworkPolicyAmendment)
					and values.is_table(decision.applyNetworkPolicyAmendment.network_policy_amendment)
					and decision.applyNetworkPolicyAmendment.network_policy_amendment.action == "allow" then
					amendment = decision
				end
				if amendment ~= nil then
					break
				end
			end
		end
		if amendment ~= nil then
			scopes[#scopes + 1] = "always"
		end
	elseif method == PERMISSIONS then
		action = "permissions"
		scopes[#scopes + 1] = "session"
	elseif method == USER_INPUT then
		local questions = params.questions
		local valid = values.is_table(questions) and #questions > 0
		if valid then
			for _, question in ipairs(questions) do
				if not (values.is_table(question) and values.starts_with(question.id, MCP_APPROVAL_PREFIX)) then
					valid = false
					break
				end
			end
		end
		if not valid then
			bcn.log.warning("Unsupported Codex user-input request: %s", tostring(packet.id))
			return approval.decline(packet)
		end
		action = "mcp_tool_approval"
		local labels = {}
		local options = questions[1].options
		if values.is_table(options) then
			for _, opt_item in ipairs(options) do
				if values.is_table(opt_item) and values.is_string(opt_item.label) then
					labels[opt_item.label] = true
				end
			end
		end
		for _, scope in ipairs(EXTRA_SCOPES) do
			if labels[LABELS[scope]] then
				scopes[#scopes + 1] = scope
			end
		end
	elseif method == ELICITATION then
		local metadata = params._meta
		if not values.is_table(metadata) or metadata.codex_approval_kind ~= "mcp_tool_call" then
			bcn.log.warning("Unsupported Codex elicitation request: %s", tostring(packet.id))
			return approval.decline(packet)
		end
		action = "mcp_tool_approval"
		local persist = metadata.persist
		if values.is_table(persist) then
			for _, scope in ipairs(EXTRA_SCOPES) do
				if contains(persist, scope) then
					scopes[#scopes + 1] = scope
				end
			end
		end
	else
		bcn.log.warning("Unsupported Codex server request: %s", tostring(packet.method))
		return approval.decline(packet)
	end

	local request = {
		request_id = tostring(packet.id),
		session_id = session_id,
		turn_id = turn_id,
		action = action,
		details = bcn.json.strip_nulls(params) or {},
		allowed_scopes = bcn.json.array(scopes),
		created_at_ms = values.opt(params.startedAtMs),
	}
	local result = bcn.call(agent_address, "request_approval", request, timeout_ms)
	if not values.is_table(result) or result.decision ~= "approved" then
		return approval.decline(packet)
	end
	local scope = result.scope or "once"

	if method == COMMAND or method == FILE then
		local decision = "accept"
		if scope == "session" then
			decision = "acceptForSession"
		elseif scope == "always" then
			decision = amendment
		end
		return { decision = decision }
	elseif method == PERMISSIONS then
		return {
			permissions = params.permissions,
			scope = scope == "session" and "session" or "turn",
		}
	elseif method == USER_INPUT then
		local answers = {}
		local label = LABELS[scope] or LABELS.once
		for _, question in ipairs(params.questions) do
			answers[question.id] = { answers = { label } }
		end
		return { answers = answers }
	elseif method == ELICITATION then
		local response = {
			action = "accept",
			content = bcn.json.null,
		}
		if scope ~= "once" then
			response._meta = { persist = scope }
		end
		return response
	end
	return approval.decline(packet)
end

return approval
