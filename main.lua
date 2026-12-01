-- OpenAI Codex CLI as an agent's harness: 0.3's lifespan, HARNESS offer, and
-- BuilderConfig.inspect translated to bcn 0.4's harness contract commands.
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

local function guard(fn)
	return function(...)
		return (function(ok, ...)
			if not ok then
				error(errors.message((...)), 0)
			end
			return ...
		end)(pcall(fn, ...))
	end
end

local quit = bcn.quit
bcn.quit = function()
	if harness ~= nil then
		pcall(harness.aclose, harness)
		harness = nil
	end
	quit()
end

bcn.start {
	start = guard(function(input, options)
		if harness ~= nil then
			pcall(harness.aclose, harness)
		end
		harness = runtime_mod.new(input, options)
		return { quota = true }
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
