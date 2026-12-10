-- OpenAI Codex CLI as an agent's harness.
local bcn = require "bcn"
local errors = require "errors"
local inspection = require "inspection"
local runtime_mod = require "runtime"

local harness

local function current()
	if harness == nil then
		error("Codex harness is not started", 0)
	end
	return harness
end

local function unwrap(ok, ...)
	if not ok then
		error(errors.message((...)), 0)
	end
	return ...
end

local function guard(fn)
	return function(...)
		return unwrap(pcall(fn, ...))
	end
end

local quit = bcn.quit
bcn.quit = function()
	local current_harness = harness
	harness = nil
	if current_harness ~= nil then
		pcall(current_harness.close, current_harness)
	end
	quit()
end

bcn.start {
	start = guard(function(input, options)
		local previous = harness
		harness = nil
		if previous ~= nil then
			pcall(previous.close, previous)
		end
		harness = runtime_mod.new(input, options)
		if harness.api_key ~= nil then
			return { quota = false }
		end
		return { quota = true, quota_key = "default" }
	end),
	start_session = guard(function(request, timeout_ms)
		return current():start_session(request, timeout_ms)
	end),
	reconcile_session = guard(function(session, turn, stream_id, has_approval, timeout_ms)
		return current():reconcile_session(session, turn, stream_id, has_approval, timeout_ms)
	end),
	start_turn = guard(function(session, turn, stream_id, timeout_ms)
		return current():start_turn(session, turn, stream_id, timeout_ms)
	end),
	close_turn = guard(function(session_id, stream_id, timeout_ms)
		return current():close_turn(session_id, stream_id, timeout_ms)
	end),
	steer_turn = guard(function(session, turn, input_text, timeout_ms)
		return current():steer_turn(session, turn, input_text, timeout_ms)
	end),
	has_background_job = guard(function(session, timeout_ms)
		return current():has_background_job(session, timeout_ms)
	end),
	stop_session = guard(function(session, timeout_ms)
		return current():stop_session(session, timeout_ms)
	end),
	read_quota = guard(function(timeout_ms)
		return current():read_quota(timeout_ms)
	end),
	inspect = guard(function(workspace, timeout_ms)
		local target = workspace or (harness ~= nil and harness.input.workspace) or bcn.instance.workspace
		return inspection.inspect(target, timeout_ms)
	end),
}
