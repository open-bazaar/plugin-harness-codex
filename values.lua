-- Shared value helpers for the Codex harness plugin, handling bcn.json.null cleanly.
local bcn = require "bcn"

local values = {}

local DEFAULT_TIMEOUT_MS <const> = 600000

-- EMPTY is a shared read-only empty table for defaulting missing objects without
-- allocating. Never write into it.
values.EMPTY = {}

function values.opt(v)
	if v == nil or v == bcn.json.null then
		return nil
	end
	return v
end

function values.is_string(v)
	return type(v) == "string"
end

function values.is_bool(v)
	return type(v) == "boolean"
end

function values.is_table(v)
	return type(v) == "table"
end

function values.is_int(v)
	return type(v) == "number" and math.type(v) == "integer"
end

function values.starts_with(s, prefix)
	if type(s) ~= "string" then
		return false
	end
	local n = #prefix
	if n == 0 then
		return true
	end
	return #s >= n and s:byte(1) == prefix:byte(1) and s:sub(1, n) == prefix
end

function values.copy_shallow(t)
	local out = {}
	if t ~= nil then
		for k, v in pairs(t) do
			out[k] = v
		end
	end
	return out
end

function values.clamp_timeout_ms(timeout_ms, default_ms)
	local ms = tonumber(timeout_ms)
	if ms == nil or ms ~= ms or ms == math.huge then
		ms = default_ms or DEFAULT_TIMEOUT_MS
	end
	if ms < 0 then
		ms = 0
	end
	local max_ms = bcn.timer_max_delay_ms
	if ms > max_ms then
		ms = max_ms
	end
	return math.floor(ms)
end

return values
