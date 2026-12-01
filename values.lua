-- Shared value helpers for the Codex harness plugin, handling bcn.json.null cleanly.
local bcn = require "bcn"

local values = {}

function values.is_null(v)
	return v == nil or v == bcn.json.null
end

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

function values.strip(s)
	if type(s) ~= "string" then
		return ""
	end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function values.split_first(s)
	if type(s) ~= "string" then
		return nil
	end
	return s:match("^%s*(%S+)")
end

function values.starts_with(s, prefix)
	return type(s) == "string" and s:sub(1, #prefix) == prefix
end

function values.join_path(dir, name)
	local sep = bcn.dirsep or "/"
	local cleaned = tostring(dir or ""):gsub("[/\\]+$", "")
	if cleaned == "" then
		return name
	end
	return cleaned .. sep .. name
end

function values.norm_path(p)
	if type(p) ~= "string" then
		return ""
	end
	local s = p:gsub("\\", "/")
	while #s > 1 and s:sub(-1) == "/" do
		s = s:sub(1, -2)
	end
	return s
end

function values.copy_shallow(t)
	local out = {}
	for k, v in pairs(t or {}) do
		out[k] = v
	end
	return out
end

-- strip_nulls removes nil / bcn.json.null entries recursively, mirroring Pydantic's
-- model_dump(mode="json", exclude_none=True).
function values.strip_nulls(v)
	if v == nil or v == bcn.json.null then
		return nil
	end
	if type(v) ~= "table" then
		return v
	end
	-- Check whether v is a JSON array (sequential integer keys 1..#v or empty array).
	local max_i, count, is_seq = 0, 0, true
	for k in pairs(v) do
		count = count + 1
		if type(k) == "number" and math.type(k) == "integer" and k >= 1 then
			if k > max_i then
				max_i = k
			end
		else
			is_seq = false
		end
	end
	if is_seq and count > 0 and max_i == count then
		local arr = {}
		for i = 1, count do
			local item = values.strip_nulls(v[i])
			if item ~= nil then
				arr[#arr + 1] = item
			end
		end
		return bcn.json.array(arr)
	end
	if count == 0 and getmetatable(v) ~= nil then
		return bcn.json.array({})
	end
	local out = {}
	for k, val in pairs(v) do
		local cleaned = values.strip_nulls(val)
		if cleaned ~= nil then
			out[k] = cleaned
		end
	end
	return out
end

function values.clamp_timeout_ms(timeout_ms, default_ms)
	local ms = tonumber(timeout_ms)
	if ms == nil or ms ~= ms or ms == math.huge then
		ms = default_ms or 600000
	end
	if ms < 0 then
		ms = 0
	end
	local max_ms = bcn.timer_max_delay_ms or 3600000
	if ms > max_ms then
		ms = max_ms
	end
	return math.floor(ms)
end

return values
