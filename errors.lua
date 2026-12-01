-- Structured Codex error types and HarnessFailure classification, matching 0.3's
-- transport.py AppServerError / AppServerUnavailable / failure().
local errors = {}

local error_mt = {
	__tostring = function(e)
		return e.message or e.kind or "Codex error"
	end,
}

local function make(kind, message, reason, code)
	return setmetatable({
		kind = kind,
		message = tostring(message or kind),
		reason = reason,
		code = code,
	}, error_mt)
end

function errors.app_server(message, reason, code)
	return make("AppServerError", message, reason or "execution", code)
end

function errors.unavailable(message, code)
	return make("AppServerUnavailable", message, "connection_lost", code)
end

function errors.timeout(message)
	return make("TimeoutError", message or "Codex request timed out", "timeout", nil)
end

function errors.protocol(message)
	return make("AppServerError", message or "Codex protocol error", "protocol", nil)
end

function errors.os_error(message, code)
	return make("OSError", message or "Codex OS error", "unavailable", code)
end

function errors.is(err, kind)
	return type(err) == "table" and err.kind == kind
end

function errors.message(err)
	if type(err) == "table" and type(err.message) == "string" and err.message ~= "" then
		return err.message
	end
	local s = tostring(err)
	return s ~= "" and s or "Codex error"
end

function errors.failure(err, needs_reconciliation)
	local reason = "internal"
	local code = nil
	local message = errors.message(err)
	if type(err) == "table" then
		if err.kind == "AppServerUnavailable" then
			reason = "connection_lost"
			code = err.code
		elseif err.kind == "AppServerError" then
			reason = err.reason or "execution"
			code = err.code
		elseif err.kind == "TimeoutError" then
			reason = "timeout"
		elseif err.kind == "OSError" then
			reason = "unavailable"
			code = err.code
		elseif type(err.reason) == "string" then
			reason = err.reason
			code = err.code
		end
	elseif type(err) == "string" then
		if err:find("not found", 1, true) or err:find("executable file not found", 1, true)
			or err:find("no such file", 1, true) or err:find("permission denied", 1, true) then
			reason = "unavailable"
		end
	end
	return {
		reason = reason,
		message = message,
		needs_reconciliation = (needs_reconciliation == true) and (reason ~= "execution"),
		code = code,
	}
end

return errors
