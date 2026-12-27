-- In a Studio server playtest, run this as a Script beside the Nuntiare
-- ModuleScript. FireImmediate keeps all three modes synchronous in any place.
local Nuntiare = require(script.Parent.Nuntiare)
local modes = { "Roblox", "Queued", "Snapshot" }
local rounds = 15
local fires = 1000

local function measure(mode, listeners)
	local sig = Nuntiare.new(mode)
	local sum = 0
	local function add(v)
		sum += v
	end
	if listeners == 0 then
		sig:Connect(function(depth)
			if depth < 3 then sig:FireImmediate(depth + 1) end
		end)
		sig:Connect(add)
	else
		for _ = 1, listeners do sig:Connect(add) end
	end
	task.wait()
	local start = os.clock()
	if listeners == 0 then
		for _ = 1, fires do sig:FireImmediate(1) end
	else
		for i = 1, fires do sig:FireImmediate(i) end
	end
	local ms = (os.clock() - start) * 1000
	local expected = if listeners == 0 then 6 * fires else listeners * fires * (fires + 1) / 2
	assert(sum == expected, `{mode} expected {expected}, got {sum}`)
	sig:Destroy()
	return ms
end

print("Nuntiare Studio medians (ms per 1000 outer calls),Roblox,Queued,Snapshot")
for _, listeners in { 1, 8, 64, 0 } do
	local samples = { {}, {}, {} }
	for round = 1, rounds + 2 do
		for offset = 0, 2 do
			local index = (round - 1 + offset) % 3 + 1
			local ms = measure(modes[index], listeners)
			if round > 2 then table.insert(samples[index], ms) end
		end
	end
	local row = { if listeners == 0 then "same_signal_3" else `fire_{listeners}_1arg` }
	for _, times in samples do
		table.sort(times)
		table.insert(row, string.format("%.3f", times[math.ceil(rounds / 2)]))
	end
	print(table.concat(row, ","))
end
