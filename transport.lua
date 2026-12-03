-- Own a Codex JSON-lines app-server process and route requests independently of
-- turn output consumption.
local bcn = require "bcn"
local process = require "bcn.process"
local errors = require "errors"
local values = require "values"

local transport = {}

local EMPTY = values.EMPTY

local DEFAULT_TIMEOUT_MS <const> = 60000
local FORCE_CLOSE_WAIT_MS <const> = 500
local CLIENT_NAME <const> = "bazaar_contrib_codex"
local JSONRPC_INTERNAL_ERROR <const> = -32603

local APP_SERVER_ARGS = { "app-server", "--listen", "stdio://" }

-- EventQueue buffers incoming notifications/requests and terminal errors for TurnStream.
local EventQueue = {}
EventQueue.__index = EventQueue

local function new_event_queue()
	return setmetatable({
		head = 1,
		tail = 0,
		waiter = nil,
	}, EventQueue)
end

function EventQueue:push(item)
	local tail = self.tail + 1
	self.tail = tail
	self[tail] = item
	local w = self.waiter
	if w ~= nil and w.waiting then
		w.waiting = false
		self.waiter = nil
		bcn.wakeup(w.co)
	end
end

function EventQueue:wake()
	local w = self.waiter
	if w ~= nil and w.waiting then
		w.waiting = false
		self.waiter = nil
		bcn.wakeup(w.co)
	end
end

-- pop_wait returns the next item, or nil once stop_fn() is true. state is an
-- optional reusable { co, waiting } owned by the single waiting coroutine.
function EventQueue:pop_wait(stop_fn, state)
	while true do
		if stop_fn ~= nil and stop_fn() then
			return nil
		end
		if self.head <= self.tail then
			local head = self.head
			local item = self[head]
			self[head] = nil
			if head == self.tail then
				self.head, self.tail = 1, 0
			else
				self.head = head + 1
			end
			return item
		end
		if state == nil then
			state = {}
		end
		state.co = coroutine.running()
		state.waiting = true
		self.waiter = state
		if state.waiting and self.head > self.tail and not (stop_fn ~= nil and stop_fn()) then
			bcn.wait(state.co)
		end
		if self.waiter == state then
			self.waiter = nil
		end
		state.waiting = false
	end
end

local AppServer = {}
AppServer.__index = AppServer

function transport.start(workspace, environment, handler, notify, timeout_ms, source)
	local ok, proc = pcall(process.spawn, {
		command = "codex",
		args = APP_SERVER_ARGS,
		dir = workspace,
		env = environment or EMPTY,
		trim_newline = true,
	})
	if not ok then
		error(errors.os_error(errors.message(proc), errors.io_code(proc)), 0)
	end
	local self = setmetatable({
		proc = proc,
		handler = handler,
		notify = notify,
		timeout_ms = values.clamp_timeout_ms(timeout_ms, DEFAULT_TIMEOUT_MS),
		source = source,
		pending = {}, -- int id -> waiter
		requests = {}, -- id -> { cancelled = bool }
		handled = {}, -- flat key (turnId\0type(id)\0id) -> true
		stderr_last = nil,
		events = new_event_queue(),
		sequence = 0,
		write_queue = bcn.newqueue(),
		exit_code = nil,
		exited = false,
		exit_waiters = {},
		reader_done = false,
		errors_done = false,
		io_waiters = {},
		error = nil,
		closed = false,
		stdin_closed = false,
		close_started = false,
		close_done = false,
		close_waiters = {},
		source_closed = false,
	}, AppServer)

	bcn.fork(function()
		self:read_loop()
	end)
	bcn.fork(function()
		self:read_errors_loop()
	end)
	bcn.fork(function()
		self:watch_loop()
	end)
	return self
end

function AppServer:wake_io_waiters()
	if self.reader_done and self.errors_done and #self.io_waiters > 0 then
		local waiters = self.io_waiters
		self.io_waiters = {}
		for i = 1, #waiters do
			bcn.wakeup(waiters[i])
		end
	end
end

function AppServer:last_stderr()
	return self.stderr_last
end

function AppServer:fail(err)
	if self.error ~= nil then
		return
	end
	self.error = err
	for _, waiter in pairs(self.pending) do
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = err
			if waiter.waiting then
				waiter.waiting = false
				bcn.wakeup(waiter.co)
			end
		end
	end
	self.events:push({ __transport_error = err })
end

function AppServer:initialize(timeout_ms)
	local result = self:request("initialize", {
		clientInfo = {
			name = CLIENT_NAME,
			version = bcn.instance.version,
		},
		capabilities = { experimentalApi = true },
	}, timeout_ms)
	self:write({ method = "initialized" })
	return result
end

local function write_locked(self, packet)
	if self.error ~= nil then
		error(self.error, 0)
	end
	if self.closed or self.exited then
		error(errors.unavailable("Codex app-server is no longer running"), 0)
	end
	local data = bcn.json.encode(packet)
	local ok, err = pcall(self.proc.write_line, self.proc, data)
	if ok then
		if self.source ~= nil then
			self.source:publish(data, "sent", packet)
		end
		return
	end
	local msg = "Codex app-server exited (" .. tostring(self.exit_code) .. ")"
	local tail = self:last_stderr()
	if tail ~= nil and tail ~= "" then
		msg = msg .. ": " .. tail
	elseif err ~= nil then
		msg = msg .. ": " .. errors.message(err)
	end
	error(errors.unavailable(msg, self.exit_code or errors.io_code(err)), 0)
end

function AppServer:write(packet)
	if self.error ~= nil then
		error(self.error, 0)
	end
	if self.closed or self.exited then
		error(errors.unavailable("Codex app-server is no longer running"), 0)
	end
	return self.write_queue(write_locked, self, packet)
end

function AppServer:request(method, params, timeout_ms)
	self.sequence = self.sequence + 1
	local id = self.sequence
	local waiter = {
		co = coroutine.running(),
		waiting = false,
		done = false,
		ok = false,
		value = nil,
		err = nil,
	}
	self.pending[id] = waiter
	local write_ok, write_err = pcall(self.write, self, { id = id, method = method, params = params })
	if not write_ok then
		self.pending[id] = nil
		error(write_err, 0)
	end
	if not waiter.done then
		local budget = timeout_ms ~= nil and timeout_ms or self.timeout_ms
		waiter.waiting = true
		bcn.sleep(budget, waiter.co)
		waiter.waiting = false
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = errors.timeout("Codex request timed out: " .. tostring(method))
		end
	end
	self.pending[id] = nil
	if not waiter.ok then
		error(waiter.err, 0)
	end
	if not values.is_table(waiter.value) then
		error(errors.protocol("Codex response result must be an object"), 0)
	end
	return waiter.value
end

function AppServer:answer(packet, id, state)
	local ok, response = pcall(function()
		local handled_ok, res = pcall(self.handler, packet)
		if handled_ok then
			return { id = id, result = res }
		end
		bcn.log.error("Rejecting Codex request %s: %s", tostring(id), tostring(res))
		local code = JSONRPC_INTERNAL_ERROR
		if type(res) == "table" and res.kind == "AppServerError" and res.code ~= nil then
			code = res.code
		end
		return {
			id = id,
			error = {
				code = code,
				message = errors.message(res),
			},
		}
	end)
	if state.cancelled or self.closed then
		if self.requests[id] == state then
			self.requests[id] = nil
		end
		return
	end
	if ok and response ~= nil then
		local write_ok, write_err = pcall(self.write, self, response)
		if not write_ok then
			bcn.log.error("Could not send the response to Codex request %s: %s",
				tostring(id), tostring(write_err))
		end
	end
	if self.requests[id] == state then
		self.requests[id] = nil
	end
end

local function validate_packet(raw)
	if not values.is_table(raw) then
		return nil, nil, nil, "Codex JSON-RPC packet must be an object"
	end
	local id = values.opt(raw.id)
	if id ~= nil and not values.is_int(id) and not values.is_string(id) then
		return nil, nil, nil, "Codex packet id must be an integer or string"
	end
	local method = values.opt(raw.method)
	if method ~= nil and not values.is_string(method) then
		return nil, nil, nil, "Codex packet method must be a string"
	end
	local params = values.opt(raw.params)
	if params == nil then
		params = EMPTY
	elseif not values.is_table(params) then
		return nil, nil, nil, "Codex packet params must be an object"
	end
	return id, method, params, nil
end

function AppServer:read_loop()
	local ok, err = pcall(function()
		while true do
			local data = self.proc:read_line()
			if data == nil then
				break
			end
			local dec_ok, decoded = pcall(bcn.json.decode, data)
			if not dec_ok then
				if self.source ~= nil then
					self.source:publish(data, "received", nil)
				end
				error(errors.protocol("Invalid Codex JSON: " .. tostring(decoded)), 0)
			end
			local id, method, params, val_err = validate_packet(decoded)
			if val_err ~= nil then
				if self.source ~= nil then
					self.source:publish(data, "received", nil)
				end
				error(errors.protocol(val_err), 0)
			end
			if self.source ~= nil then
				self.source:publish(data, "received", decoded, id, method, params)
			end
			if method ~= nil then
				if not self.closed then
					local duplicate = false
					if id ~= nil then
						local tid = values.opt(params.turnId)
						local key = (tid ~= nil and tostring(tid) or "") .. "\0" .. type(id) .. "\0" .. tostring(id)
						if self.handled[key] or self.requests[id] ~= nil then
							bcn.log.warning("Ignoring duplicate Codex request %s", tostring(id))
							duplicate = true
						else
							self.handled[key] = true
						end
					end
					if not duplicate then
						if self.notify ~= nil then
							self.notify(decoded, method, params)
						end
						self.events:push(decoded)
						if id ~= nil and not self.closed then
							local state = { cancelled = false }
							self.requests[id] = state
							bcn.fork(function()
								self:answer(decoded, id, state)
							end)
						elseif method == "serverRequest/resolved" then
							local req_id = values.opt(params.requestId)
							if req_id == nil then
								error(errors.protocol("serverRequest/resolved missing requestId"), 0)
							end
							local state = self.requests[req_id]
							if state ~= nil then
								state.cancelled = true
								self.requests[req_id] = nil
							end
						end
					end
				end
			elseif values.is_int(id) then
				local waiter = self.pending[id]
				if waiter ~= nil and not waiter.done then
					waiter.done = true
					local err_val = values.opt(decoded.error)
					if err_val ~= nil then
						local err_tbl = values.is_table(err_val) and err_val or EMPTY
						local msg = tostring(values.opt(err_tbl.message) or "Codex request failed")
						waiter.ok = false
						waiter.err = errors.app_server(msg, "execution", values.opt(err_tbl.code))
					else
						waiter.ok = true
						waiter.value = values.opt(decoded.result)
					end
					if waiter.waiting then
						waiter.waiting = false
						bcn.wakeup(waiter.co)
					end
				end
			end
		end
	end)
	if not ok then
		local fail_err = err
		if type(fail_err) ~= "table" or fail_err.kind == nil then
			fail_err = errors.protocol(tostring(fail_err))
		end
		self:fail(fail_err)
		if not self.exited then
			pcall(self.proc.kill, self.proc)
		end
	end
	self.reader_done = true
	self:wake_io_waiters()
end

function AppServer:read_errors_loop()
	pcall(function()
		while true do
			local line = self.proc:read_error_line()
			if line == nil then
				break
			end
			self.stderr_last = line
			if bcn.log.enabled("debug") then
				bcn.log.debug("Codex app-server stderr: %s", line)
			end
			if self.source ~= nil then
				self.source:stderr(line)
			end
		end
	end)
	self.errors_done = true
	self:wake_io_waiters()
end

function AppServer:close_source(code)
	if self.source ~= nil and not self.source_closed then
		self.source_closed = true
		pcall(self.source.closed, self.source, code)
	end
end

function AppServer:watch_loop()
	local ok, code = pcall(self.proc.wait, self.proc)
	if not ok then
		code = -1
	end
	while not (self.reader_done and self.errors_done) do
		local co = coroutine.running()
		self.io_waiters[#self.io_waiters + 1] = co
		bcn.wait(co)
	end
	self.exit_code = code
	self.exited = true
	if #self.exit_waiters > 0 then
		local waiters = self.exit_waiters
		self.exit_waiters = {}
		for i = 1, #waiters do
			local w = waiters[i]
			if w.waiting then
				w.waiting = false
				bcn.wakeup(w.co)
			end
		end
	end
	self:close_source(code)
	local msg = "Codex app-server exited (" .. tostring(code) .. ")"
	local tail = self:last_stderr()
	if tail ~= nil and tail ~= "" then
		msg = msg .. ": " .. tail
	end
	self:fail(errors.unavailable(msg, code))
end

function AppServer:wait_exit(timeout_ms)
	if self.exited or timeout_ms <= 0 then
		return self.exited
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.exit_waiters[#self.exit_waiters + 1] = state
	if not self.exited then
		bcn.sleep(timeout_ms, co)
	end
	state.waiting = false
	return self.exited
end

function AppServer:close_stdin()
	if not self.stdin_closed then
		self.stdin_closed = true
		pcall(self.proc.close_stdin, self.proc)
	end
end

function AppServer:force_kill()
	self.closed = true
	self:close_stdin()
	if not self.exited then
		pcall(self.proc.kill, self.proc)
	end
end

function AppServer:wait_close(wait_ms)
	if self.close_done then
		return true
	end
	if wait_ms ~= nil and wait_ms <= 0 then
		return false
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.close_waiters[#self.close_waiters + 1] = state
	if not self.close_done then
		if wait_ms ~= nil then
			bcn.sleep(wait_ms, co)
		else
			bcn.wait(co)
		end
	end
	state.waiting = false
	return self.close_done
end

function AppServer:close(timeout_ms, wait)
	self.closed = true
	for _, state in pairs(self.requests) do
		state.cancelled = true
	end
	self.requests = {}
	local budget = timeout_ms ~= nil and timeout_ms or self.timeout_ms
	if not self.close_started then
		self.close_started = true
		bcn.fork(function()
			pcall(function()
				self:close_stdin()
				local started = bcn.monotonic_ms()
				local graceful = (budget * 3) // 5
				if not self:wait_exit(graceful) then
					if not self.exited then
						pcall(self.proc.kill, self.proc)
					end
					local remaining = budget - (bcn.monotonic_ms() - started)
					if remaining > 0 then
						self:wait_exit(remaining)
					end
				end
				if not self.exited then
					pcall(self.proc.kill, self.proc)
					self:wait_exit(FORCE_CLOSE_WAIT_MS)
				end
			end)
			self:fail(errors.unavailable("Codex app-server was closed"))
			self:close_source(self.exit_code)
			self.close_done = true
			local waiters = self.close_waiters
			self.close_waiters = {}
			for i = 1, #waiters do
				local w = waiters[i]
				if w.waiting then
					w.waiting = false
					bcn.wakeup(w.co)
				end
			end
		end)
	end
	if wait ~= false then
		return self:wait_close(budget)
	end
	return self.close_done
end

return transport
