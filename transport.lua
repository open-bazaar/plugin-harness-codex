-- Own a Codex JSON-lines app-server process and route requests independently of
-- turn output consumption.
local bcn = require "bcn"
local process = require "bcn.process"
local errors = require "errors"
local values = require "values"

local transport = {}

local EMPTY = values.EMPTY

-- chomp drops one trailing "\n" or "\r\n"; host read_line keeps the newline.
local function chomp(line)
	local n = #line
	local e = n
	if e > 0 and line:byte(e) == 10 then
		e = e - 1
		if e > 0 and line:byte(e) == 13 then
			e = e - 1
		end
	end
	if e == n then
		return line
	end
	return line:sub(1, e)
end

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
		args = { "app-server", "--listen", "stdio://" },
		dir = workspace,
		env = environment or {},
	})
	if not ok then
		error(errors.os_error(tostring(proc)), 0)
	end
	local self = setmetatable({
		proc = proc,
		handler = handler,
		notify = notify,
		timeout_ms = values.clamp_timeout_ms(timeout_ms, 60000),
		source = source,
		pending = {}, -- int id -> waiter
		requests = {}, -- id -> { cancelled = bool }
		handled = {}, -- turnId (or "") -> { [id] = true }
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
		for _, co in ipairs(waiters) do
			bcn.wakeup(co)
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
	local version = (bcn.instance and bcn.instance.version) or "0.4.0-rc.1"
	local result = self:request("initialize", {
		clientInfo = {
			name = "bazaar_contrib_codex",
			version = version,
		},
		capabilities = { experimentalApi = true },
	}, timeout_ms)
	self:write({ method = "initialized" })
	return result
end

function AppServer:write(packet)
	if self.error ~= nil then
		error(self.error, 0)
	end
	if self.closed or self.exited then
		error(errors.unavailable("Codex app-server is no longer running"), 0)
	end
	return self.write_queue(function()
		if self.error ~= nil then
			error(self.error, 0)
		end
		if self.closed or self.exited then
			error(errors.unavailable("Codex app-server is no longer running"), 0)
		end
		local data = bcn.json.encode(packet)
		local ok, err = pcall(self.proc.write, self.proc, data .. "\n")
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
			msg = msg .. ": " .. tostring(err)
		end
		error(errors.unavailable(msg, self.exit_code), 0)
	end)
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
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		waiter.waiting = true
		local handle = bcn.timeout(budget, function()
			if not waiter.done then
				waiter.done = true
				waiter.ok = false
				waiter.err = errors.timeout("Codex request timed out: " .. tostring(method))
				if waiter.waiting then
					waiter.waiting = false
					bcn.wakeup(waiter.co)
				end
			end
		end)
		if waiter.waiting and not waiter.done then
			bcn.wait(waiter.co)
		end
		waiter.waiting = false
		handle.cancel()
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

function AppServer:answer(packet, state)
	local ok, response = pcall(function()
		local handled_ok, res = pcall(self.handler, packet)
		if handled_ok then
			return { id = packet.id, result = res }
		end
		bcn.log.error("Rejecting Codex request %s: %s", tostring(packet.id), tostring(res))
		local code = -32603
		if type(res) == "table" and res.kind == "AppServerError" and res.code ~= nil then
			code = res.code
		end
		return {
			id = packet.id,
			error = {
				code = code,
				message = errors.message(res),
			},
		}
	end)
	if state.cancelled or self.closed then
		if self.requests[packet.id] == state then
			self.requests[packet.id] = nil
		end
		return
	end
	if ok and response ~= nil then
		local write_ok, write_err = pcall(self.write, self, response)
		if not write_ok then
			bcn.log.error("Could not send the response to Codex request %s: %s",
				tostring(packet.id), tostring(write_err))
		end
	end
	if self.requests[packet.id] == state then
		self.requests[packet.id] = nil
	end
end

local function validate_packet(raw)
	if not values.is_table(raw) then
		error(errors.protocol("Codex JSON-RPC packet must be an object"), 0)
	end
	local id = values.opt(raw.id)
	if id ~= nil and not values.is_int(id) and not values.is_string(id) then
		error(errors.protocol("Codex packet id must be an integer or string"), 0)
	end
	local method = values.opt(raw.method)
	if method ~= nil and not values.is_string(method) then
		error(errors.protocol("Codex packet method must be a string"), 0)
	end
	local params = values.opt(raw.params)
	if params == nil then
		params = EMPTY
	elseif not values.is_table(params) then
		error(errors.protocol("Codex packet params must be an object"), 0)
	end
	return {
		id = id,
		method = method,
		params = params,
		result = values.opt(raw.result),
		has_error = raw.error ~= nil and raw.error ~= bcn.json.null,
		error = values.opt(raw.error),
		raw = raw,
	}
end

function AppServer:read_loop()
	local ok, err = pcall(function()
		while true do
			local line = self.proc:read_line()
			if line == nil then
				break
			end
			local data = chomp(line)
			local dec_ok, decoded = pcall(bcn.json.decode, data)
			if not dec_ok then
				if self.source ~= nil then
					self.source:publish(data, "received", nil)
				end
				error(errors.protocol("Invalid Codex JSON: " .. tostring(decoded)), 0)
			end
			local val_ok, packet = pcall(validate_packet, decoded)
			if not val_ok then
				if self.source ~= nil then
					self.source:publish(data, "received", nil)
				end
				error(packet, 0)
			end
			if self.source ~= nil then
				self.source:publish(data, "received", packet)
			end
			if packet.method ~= nil then
				if not self.closed then
					local duplicate = false
					if packet.id ~= nil then
						local tid = values.opt(packet.params.turnId) or ""
						local handled = self.handled[tid]
						if handled == nil then
							handled = {}
							self.handled[tid] = handled
						end
						if handled[packet.id] or self.requests[packet.id] ~= nil then
							bcn.log.warning("Ignoring duplicate Codex request %s", tostring(packet.id))
							duplicate = true
						else
							handled[packet.id] = true
						end
					end
					if not duplicate then
						if self.notify ~= nil then
							self.notify(packet)
						end
						self.events:push(packet)
						if packet.id ~= nil and not self.closed then
							local state = { cancelled = false }
							self.requests[packet.id] = state
							bcn.fork(function()
								self:answer(packet, state)
							end)
						elseif packet.method == "serverRequest/resolved" then
							local req_id = values.opt(packet.params.requestId)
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
			elseif values.is_int(packet.id) then
				local waiter = self.pending[packet.id]
				if waiter ~= nil and not waiter.done then
					waiter.done = true
					if packet.has_error then
						local err_tbl = values.is_table(packet.error) and packet.error or EMPTY
						local msg = tostring(values.opt(err_tbl.message) or "Codex request failed")
						waiter.ok = false
						waiter.err = errors.app_server(msg, "execution", values.opt(err_tbl.code))
					else
						waiter.ok = true
						waiter.value = packet.result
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
			local trimmed = chomp(line)
			self.stderr_last = trimmed
			bcn.log.debug("Codex app-server stderr: %s", trimmed)
			if self.source ~= nil then
				self.source:stderr(line)
			end
		end
	end)
	self.errors_done = true
	self:wake_io_waiters()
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
		for _, w in ipairs(waiters) do
			if w.waiting then
				w.waiting = false
				bcn.wakeup(w.co)
			end
		end
	end
	local msg = "Codex app-server exited (" .. tostring(code) .. ")"
	local tail = self:last_stderr()
	if tail ~= nil and tail ~= "" then
		msg = msg .. ": " .. tail
	end
	self:fail(errors.unavailable(msg, code))
end

function AppServer:wait_exit(timeout_ms)
	if self.exited then
		return true
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 0)
	if budget <= 0 then
		return self.exited
	end
	local state = { co = coroutine.running(), waiting = true }
	self.exit_waiters[#self.exit_waiters + 1] = state
	local handle = bcn.timeout(budget, function()
		if state.waiting then
			state.waiting = false
			bcn.wakeup(state.co)
		end
	end)
	if state.waiting and not self.exited then
		bcn.wait(state.co)
	end
	state.waiting = false
	handle.cancel()
	return self.exited
end

function AppServer:force_kill()
	self.closed = true
	pcall(self.proc.close_stdin, self.proc)
	if not self.exited then
		pcall(self.proc.kill, self.proc)
	end
end

function AppServer:close(timeout_ms)
	self.closed = true
	if not self.close_started then
		self.close_started = true
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		bcn.fork(function()
			pcall(function()
				for _, state in pairs(self.requests) do
					state.cancelled = true
				end
				self.requests = {}
				pcall(self.proc.close_stdin, self.proc)
				local started = bcn.monotonic_ms()
				local graceful = math.floor(budget * 0.6)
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
					self:wait_exit(500)
				end
			end)
			self:fail(errors.unavailable("Codex app-server was closed"))
			if self.source ~= nil and not self.source_closed then
				self.source_closed = true
				pcall(self.source.closed, self.source, self.exit_code)
			end
			self.close_done = true
			local waiters = self.close_waiters
			self.close_waiters = {}
			for _, w in ipairs(waiters) do
				if w.waiting then
					w.waiting = false
					bcn.wakeup(w.co)
				end
			end
		end)
	end
	return {
		done = function()
			return self.close_done
		end,
		force = function()
			self:force_kill()
		end,
		wait = function(wait_ms)
			if self.close_done then
				return true
			end
			local state = { co = coroutine.running(), waiting = true }
			self.close_waiters[#self.close_waiters + 1] = state
			local handle = nil
			if wait_ms ~= nil then
				local budget = values.clamp_timeout_ms(wait_ms, 0)
				handle = bcn.timeout(budget, function()
					if state.waiting then
						state.waiting = false
						bcn.wakeup(state.co)
					end
				end)
			end
			if state.waiting and not self.close_done then
				bcn.wait(state.co)
			end
			state.waiting = false
			if handle ~= nil then
				handle.cancel()
			end
			return self.close_done
		end,
	}
end

function AppServer:aclose(timeout_ms)
	local task = self:close(timeout_ms)
	task.wait(timeout_ms)
end

return transport
