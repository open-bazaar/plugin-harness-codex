-- Shared value helpers for the Codex harness plugin, handling bcn.json.null cleanly.
local bcn = require "bcn"

local values = {}

-- EMPTY is a shared read-only empty table for defaulting missing objects without
-- allocating. Never write into it.
values.EMPTY = {}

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

-- Lua %s whitespace: \t \n \v \f \r and space.
local function is_space(b)
	return b == 32 or (b >= 9 and b <= 13)
end

function values.strip(s)
	if type(s) ~= "string" then
		return ""
	end
	local i, j = 1, #s
	while i <= j and is_space(s:byte(i)) do
		i = i + 1
	end
	while j >= i and is_space(s:byte(j)) do
		j = j - 1
	end
	if i == 1 and j == #s then
		return s
	end
	return s:sub(i, j)
end

-- split_first is the first whitespace-delimited word of s, or nil.
function values.split_first(s)
	if type(s) ~= "string" then
		return nil
	end
	local i, j = s:find("%S+")
	if i == nil then
		return nil
	end
	if i == 1 and j == #s then
		return s
	end
	return s:sub(i, j)
end

function values.starts_with(s, prefix)
	return type(s) == "string" and s:find(prefix, 1, true) == 1
end

function values.join_path(dir, name)
	local sep = bcn.dirsep or "/"
	local cleaned = tostring(dir or "")
	local n = #cleaned
	local j = n
	while j > 0 do
		local b = cleaned:byte(j)
		if b ~= 47 and b ~= 92 then -- '/' or backslash
			break
		end
		j = j - 1
	end
	if j == 0 then
		return name
	end
	if j < n then
		cleaned = cleaned:sub(1, j)
	end
	return cleaned .. sep .. name
end

function values.norm_path(p)
	if type(p) ~= "string" then
		return ""
	end
	local s = p
	if s:find("\\", 1, true) ~= nil then
		s = s:gsub("\\", "/")
	end
	local n = #s
	local j = n
	while j > 1 and s:byte(j) == 47 do
		j = j - 1
	end
	if j < n then
		s = s:sub(1, j)
	end
	return s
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
