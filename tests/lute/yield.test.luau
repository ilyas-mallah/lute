local lutetask = require("@lute/task")
local fs = require("@std/fs")
local io = require("@std/io")
local path = require("@std/path")
local system = require("@std/system")
local task = require("@std/task")
local test = require("@std/test")

-- A sort comparator is called from C, so nothing in it can yield
local function callWithoutYielding(call: () -> ()): boolean
	local ok = pcall(table.sort, { 2, 1 }, function()
		call()
		return false
	end)
	return ok
end

test.suite("LuteYieldSuite", function(suite)
	suite:case("refusedYieldDoesNotResumeThreadLater", function(assert)
		local calls: { [string]: () -> () } = {
			wait = function()
				task.wait(0.01)
			end,
			deferself = function()
				lutetask.deferSelf()
			end,
			exists = function()
				fs.exists(".")
			end,
			write = function()
				io.write("written by a call that raised\n")
			end,
			require = function()
				require("../src/require/without_config/task_wait_requirer")
			end,
		}

		local resumed = {}
		for name, call in calls do
			local thread = coroutine.create(function()
				assert.eq(callWithoutYielding(call), false)
				coroutine.yield()
				table.insert(resumed, name)
			end)
			assert.that(coroutine.resume(thread))
		end

		task.wait(0.5)
		assert.eq(table.concat(resumed, " "), "")
	end)

	suite:case("refusedCloseLeavesFileOpen", function(assert)
		local file = path.join(system.tmpdir(), "refused_close.txt")
		local handle = fs.open(file, "w+")

		local closed = callWithoutYielding(function()
			fs.close(handle)
		end)
		assert.eq(closed, false)

		fs.write(handle, "still open")
		fs.close(handle)
		fs.remove(file)
	end)
end)
