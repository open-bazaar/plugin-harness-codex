-- Query Codex metadata (CLI version, models, skills, MCP servers) without creating
-- an agent thread or turn.
local bcn = require "bcn"
local process = require "bcn.process"
local approval = require "approval"
local errors = require "errors"
local transport = require "transport"
local values = require "values"

local inspection = {}

local EMPTY = values.EMPTY

local AUTH = {
	unsupported = "none",
	notLoggedIn = "signed_out",
	bearerToken = "signed_in",
	oAuth = "signed_in",
}

local CONNECTION = {
	connected = "connected",
	starting = "connecting",
	notStarted = "connecting",
	disabled = "disabled",
}

local SKILL_SOURCES = { repo = "workspace", user = "personal" }

local function by_tool_name(a, b)
	return tostring(a.name or "") < tostring(b.name or "")
end

local function mcp_connection(item)
	local tools_error = values.opt(item.toolsError)
	if tools_error ~= nil and tools_error ~= "" then
		return { kind = "failed", reason = tostring(tools_error) }
	end
	local status = values.opt(item.runtimeStatus)
	if status == "failed" or status == "cancelled" then
		return { kind = "failed", reason = status }
	end
	if status ~= nil then
		return CONNECTION[status]
	end
	return nil
end

local function run_version(workspace, timeout_ms)
	local ok, proc = pcall(process.spawn, {
		command = "codex",
		args = { "--version" },
		dir = workspace,
		env = {},
	})
	if not ok then
		return false, nil, errors.message(proc)
	end
	local stdout_parts, stderr_parts = {}, {}
	local out_done, err_done, exit_done = false, false, false
	local exit_code = nil
	local co = coroutine.running()
	local waiting = false
	local function wake()
		if waiting and out_done and err_done and exit_done then
			waiting = false
			bcn.wakeup(co)
		end
	end
	bcn.fork(function()
		pcall(function()
			while true do
				local line = proc:read_line()
				if line == nil then
					break
				end
				stdout_parts[#stdout_parts + 1] = line
			end
		end)
		out_done = true
		wake()
	end)
	bcn.fork(function()
		pcall(function()
			while true do
				local line = proc:read_error_line()
				if line == nil then
					break
				end
				stderr_parts[#stderr_parts + 1] = line
			end
		end)
		err_done = true
		wake()
	end)
	bcn.fork(function()
		local wok, code = pcall(proc.wait, proc)
		exit_code = wok and code or -1
		exit_done = true
		wake()
	end)
	local timed_out = false
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local handle = bcn.timeout(budget, function()
		if waiting then
			timed_out = true
			waiting = false
			pcall(proc.kill, proc)
			bcn.wakeup(co)
		end
	end)
	if not (out_done and err_done and exit_done) then
		waiting = true
		bcn.wait(co)
		waiting = false
	end
	handle.cancel()
	if timed_out then
		pcall(proc.kill, proc)
		return false, nil, "codex --version timed out"
	end
	local stdout = values.strip(table.concat(stdout_parts))
	local stderr = values.strip(table.concat(stderr_parts))
	if exit_code ~= 0 or stdout == "" then
		return false, nil, stderr ~= "" and stderr or ("codex --version exited (" .. tostring(exit_code) .. ")")
	end
	-- the version is the last word; stdout is stripped, so it ends in a non-space
	local i = #stdout
	while i > 0 do
		local b = stdout:byte(i)
		if b == 32 or (b >= 9 and b <= 13) then
			break
		end
		i = i - 1
	end
	local version = i == 0 and stdout or stdout:sub(i + 1)
	return true, version, nil
end

function inspection.inspect(workspace, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local ok_ver, version, ver_err = run_version(workspace, budget)
	if not ok_ver then
		return {
			available = false,
			version = nil,
			models = bcn.json.array({}),
			skills = bcn.json.array({}),
			mcp_servers = bcn.json.array({}),
			error = ver_err,
		}
	end

	local server = nil
	local models = {}
	local skills = {}
	local servers = {}
	local skill_errors = {}

	local ok, err = pcall(function()
		server = transport.start(
			workspace,
			{},
			function(packet)
				bcn.log.warning("No session owns Codex inspection request %s", tostring(packet.id))
				return approval.decline(packet)
			end,
			function(packet)
				if bcn.log.enabled("debug") then
					bcn.log.debug("Codex inspection notification: %s", tostring(packet.method))
				end
			end,
			budget,
			nil
		)
		server:initialize(budget)

		local cursor = nil
		while true do
			local page = server:request("model/list", {
				cursor = cursor ~= nil and cursor or bcn.json.null,
			}, budget)
			for _, item in ipairs(page.data or EMPTY) do
				if not item.hidden then
					local efforts = {}
					for _, opt_item in ipairs(item.supportedReasoningEfforts or EMPTY) do
						efforts[#efforts + 1] = opt_item.reasoningEffort
					end
					models[#models + 1] = {
						id = item.model,
						name = item.displayName,
						efforts = bcn.json.array(efforts),
						default_effort = values.opt(item.defaultReasoningEffort),
						default = item.isDefault == true,
					}
				end
			end
			cursor = values.opt(page.nextCursor)
			if cursor == nil then
				break
			end
		end

		local skills_res = server:request("skills/list", {
			cwds = { tostring(workspace) },
		}, budget)
		for _, entry in ipairs(skills_res.data or EMPTY) do
			for _, skill in ipairs(entry.skills or EMPTY) do
				if skill.enabled ~= false then
					local iface = values.opt(skill.interface)
					local desc = (values.is_table(iface) and values.opt(iface.shortDescription))
						or values.opt(skill.shortDescription)
						or values.opt(skill.description)
						or ""
					skills[#skills + 1] = {
						name = skill.name,
						description = desc,
						source = SKILL_SOURCES[skill.scope] or "system",
					}
				end
			end
			for _, serr in ipairs(entry.errors or EMPTY) do
				if values.is_table(serr) and values.opt(serr.message) ~= nil then
					skill_errors[#skill_errors + 1] = tostring(serr.message)
				end
			end
		end

		cursor = nil
		while true do
			local page = server:request("mcpServerStatus/list", {
				cursor = cursor ~= nil and cursor or bcn.json.null,
			}, budget)
			for _, item in ipairs(page.data or EMPTY) do
				local tools = {}
				if values.is_table(item.tools) then
					for _, tool in pairs(item.tools) do
						if values.is_table(tool) then
							tools[#tools + 1] = {
								name = tool.name,
								description = values.opt(tool.description),
								input_schema = values.strip_nulls(tool.inputSchema),
							}
						end
					end
					table.sort(tools, by_tool_name)
				end
				servers[#servers + 1] = {
					name = item.name,
					connection = mcp_connection(item),
					auth = AUTH[values.opt(item.authStatus)],
					tools = bcn.json.array(tools),
				}
			end
			cursor = values.opt(page.nextCursor)
			if cursor == nil then
				break
			end
		end
	end)

	if server ~= nil then
		server:close(budget)
	end

	local err_text = nil
	if not ok then
		err_text = errors.message(err)
	elseif #skill_errors > 0 then
		err_text = table.concat(skill_errors, "\n")
	end

	return {
		available = true,
		version = version,
		models = bcn.json.array(models),
		skills = bcn.json.array(skills),
		mcp_servers = bcn.json.array(servers),
		error = err_text,
	}
end

return inspection
