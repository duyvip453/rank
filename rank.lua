-- DUY_DUY_RANK_V1
-- Repo duyvip453/rank: local rank2.lua -> GitHub rank.lua.
-- Mục lục: REWARDS | QUEST | RETRY | MATERIALS | INDEPENDENT | ACTIONS | STATS | MODE.
-- Logic nhiệm vụ độc lập, không dựng GUI.
local startedAt, areaData = ...
local scriptStartedAt = type(startedAt) == "number" and startedAt or os.clock()
local features = {}

local lib = game:GetService("ReplicatedStorage").Library
local net = require(lib.Client.Network)
local save = require(lib.Client.Save)
local dir = require(lib.Directory)
local ranks = require(lib.Util.RanksUtil)
local job
local sharedQuestFeatures
local function backgroundQuestWork(key,fn,...)
    local queue=sharedQuestFeatures and sharedQuestFeatures.RankBackgroundQueue
    if queue then return queue.Run(key,fn,...)end
    return fn(...)
end

-- [FIXED-RANK-REWARDS] Cache fixed thresholds per rank; only read Save rank progress.
local rankRewardSchedules={}
local function rankRewardStep()
    local data=save.Get()
    if not data then return end
    local id=ranks.RankIDFromNumber(data.Rank)
    local definition=id and dir.Ranks[id]
    if not definition then return end
    local schedule=rankRewardSchedules[id]
    if not schedule then
        schedule={};local stars=0
        for index,reward in ipairs(definition.Rewards)do
            stars+=reward.StarsRequired
            schedule[#schedule+1]={index=index,stars=stars}
        end
        rankRewardSchedules[id]=schedule
    end
    for _,reward in ipairs(schedule)do
        if reward.stars>(data.RankStars or 0)then break end
        if (data.RedeemedRankRewards or {})[tostring(reward.index)]==nil then
            pcall(net.Fire,"Ranks_ClaimReward",reward.index)
            break
        end
    end
end
features.RankAutoClaimReward={
    duy=function(on)
        if job then task.cancel(job);job=nil end
        if not on then return end
        job=task.defer(function()
            while true do
                pcall(backgroundQuestWork,"rankReward",rankRewardStep)
                task.wait(5)
            end
        end)
    end,
}
-- [FIXED-RANK-REWARDS] END

-- ==================== RK-QUEST: KHU VỰC / PHÂN LOẠI ====================
local player = game:GetService("Players").LocalPlayer
local zones = require(lib.Client.ZoneCmds)
local eggs = require(lib.Client.EggCmds)
local questCmds = require(lib.Client.QuestCmds)
local balancing = require(lib.Balancing)
local worlds = require(lib.Util.WorldsUtil)
local targetArea = 279
-- [RK-AREA-DATA] UI injects the standalone data table once.
assert(type(areaData)=="table","Load rank through the current UI.lua with area_data.lua")
local function storedPosition(n,hatch)
    local row=assert(areaData[n],"Missing surveyed zone "..n)
    local point=row.coords[hatch and 2 or 1]or row.coords[1]
    return Vector3.new(point[1],point[2],point[3])
end
local waitPosition = storedPosition(279,false)
local hollowPosition = storedPosition(279,true)
local veilrootPosition = storedPosition(278,true)
local hollowEgg = assert(areaData[279].eggId,"Missing egg at zone279")
local veilrootEgg = assert(areaData[278].eggId,"Missing egg at zone278")
-- Ánh xạ số sao của quest sang độ khó.
local questTiers = { "Easy", "Medium", "Hard", "Extreme" }
local questActions = {}
local questJob
local independentQuestJob
local startIndependentQuests
local activeQuest
local rankQuestWorld
-- Khai báo tính năng Farm dùng để đi tới world và area mục tiêu.
local travelFeatures = { "FarmTeleToBestArea", "FarmTeleToBestWorld" }

-- Nhóm không di chuyển: được xử lý ngay, không chiếm luồng quest chính.
-- Cùng loại nguyên liệu vẫn chạy tuần tự và chờ inventory xác nhận thay đổi.
local independentQuestKinds = {
    usePotion = "Potion", collectPotion = "Potion", upgradePotion = "Potion",
    collectEnchant = "Enchant", upgradeEnchant = "Enchant",
}

-- Thứ tự trong bảng là priority: 1 được ưu tiên cao nhất.
local questPriority = {
    { kind = "usePotion", verbs = { "use" }, keywords = { "potion", "potions" } },
    { kind = "collectPotion", verbs = { "collect" }, keywords = { "potion", "potions" }, interval = 1 },
    { kind = "collectEnchant", verbs = { "collect" }, keywords = { "enchant", "enchants" }, interval = 1 },
    { kind = "upgradeEnchant", verbs = { "upgrade", "update" }, keywords = { "enchant", "enchants" } },
    { kind = "upgradePotion", verbs = { "upgrade", "update" }, keywords = { "potion", "potions" } },
    { kind = "legendary", verbs = { "hatch" }, keywords = { "legendary", "legendarys" } },
    { kind = "eggs", verbs = { "hatch" } }, -- Xét sau Legendary.
    { kind = "makeGolden", verbs = { "make" }, keywords = { "golden" } },
    { kind = "makeRainbow", verbs = { "make" }, keywords = { "rainbow" } },
    { kind = "comet", verbs = { "break" }, keywords = { "comet", "comets" } },
    { kind = "coinJar", verbs = { "break" }, keywords = { "coin jar", "coin jars" } },
    { kind = "pinata", verbs = { "break" }, keywords = { "pinata", "pinatas" } },
    { kind = "luckyBlock", verbs = { "break", "trigger" }, keywords = { "lucky block", "lucky blocks" } },
}

-- So khớp từ khóa nguyên từ trong tiêu đề quest.
local function hasKeyword(text, keywords)
    for _, keyword in ipairs(keywords) do
        if text:find("%f[%a]" .. keyword .. "%f[^%a]") then return true end
    end
    return false
end

-- Nhận diện loại quest theo bảng ưu tiên.
local function classifyQuest(title)
    local normalized = title:lower():gsub("ñ", "n"):gsub("Ñ", "n"):gsub("%s+", " ")
    for priority, rule in ipairs(questPriority) do
        if hasKeyword(normalized, rule.verbs)
            and (not rule.keywords or hasKeyword(normalized, rule.keywords)) then
            return rule.kind, priority, rule.interval
        end
    end
end

-- Tìm area cao nhất đã mở VÀ world chứa area đó; quyền sở hữu không phải vị trí.
local function getBestArea()
    if not save.Get() then return nil end
    local best = 0
    local bestWorld
    for id, zone in pairs(dir.Zones) do
        if zone.ZoneNumber > best and zones.Owns(id) then
            best = zone.ZoneNumber
            bestWorld = zone.WorldNumber
        end
    end
    if best == 0 then return nil end
    return best, bestWorld
end

-- Không bắt đầu quest ở world cũ chỉ vì đã sở hữu area279 ở world khác.
local function rankTravelState()
    local bestArea, bestWorld = getBestArea()
    local canTravel = type(bestWorld) == "number"
    local ready = bestArea ~= nil and bestArea >= targetArea and canTravel
        and worlds.GetWorldNumber() == bestWorld
    return ready, canTravel, bestWorld
end

-- Bật hoặc nhả yêu cầu teleport của Auto Rank Quest.
local function requestTravel(allFeatures, enabled)
    for _, flag in ipairs(travelFeatures) do
        allFeatures[flag].request("rankQuest", enabled, allFeatures)
    end
end

-- Đưa nhân vật tới điểm cần đứng để làm quest.
local function goToPosition(position)
    if require(lib.Variables).IsUsingCannon then return false end
    local character = player.Character
    if not character or not character:FindFirstChild("HumanoidRootPart") then return false end
    if (character:GetPivot().Position - position).Magnitude > 4 then
        character:PivotTo(CFrame.new(position))
        return false
    end
    return true
end

-- Goals là nguồn các ô HUD. UID giữ nguyên khi tiêu đề đổi theo tiến độ.
local function readGoals()
    local data = save.Get()
    local goals = {}
    for _, goal in pairs(data and data.Goals or {}) do
        if questTiers[goal.Stars] and goal.UID
            and type(goal.Progress) == "number" and type(goal.Amount) == "number" and goal.Amount > 0 then
            goals[goal.Stars] = goal
        end
    end
    return goals
end

-- Dựng danh sách quest đã sắp theo priority.
local function rankQuestList(goals)
    local list = {}
    for stars in ipairs(questTiers) do
        local goal = goals[stars]
        if goal then
            local title = questCmds.MakeTitle(goal) or ""
            local kind, priority, interval = classifyQuest(title)
            table.insert(list, {
                stars = stars, uid = goal.UID, title = title,
                kind = kind, priority = priority, interval = interval,
                current = goal.Progress, target = goal.Amount,
            })
        end
    end
    table.sort(list, function(a, b)
        local left, right = a.priority or math.huge, b.priority or math.huge
        if left == right then return a.stars < b.stars end
        return left < right
    end)
    return list
end

-- Chọn quest ưu tiên sau khi đủ số ô theo rank.
local function selectQuest(goals)
    -- Đọc lại rank mỗi lần chọn để tự chuyển từ 3 sang 4 quest khi lên rank 5.
    local data = save.Get()
    local rank = data and tonumber(data.Rank)
    if not rank then return nil, true end
    local requiredCount = rank < 5 and 3 or 4
    local list = rankQuestList(goals)
    if #list == requiredCount then
        for _, quest in ipairs(list) do
            if quest.priority and not independentQuestKinds[quest.kind]
                and quest.current < quest.target then return quest, false end
        end
    end
    return nil, true
end

-- Vòng quest cần di chuyển/hatch/đánh; nhóm thuốc/sách có worker riêng.
-- [RK-RETRY] Lỗi của cả máy/khu: ngừng thử các stack khác trong cùng lượt.
local function requestRetry(message)
    local reason=tostring(message or ""):lower()
    if reason:find("haven't unlocked",1,true) or reason:find("not unlocked",1,true) then return 10 end
    if reason:find("too quickly",1,true) or reason:find("cooldown",1,true)
        or reason:find("too many requests",1,true) then return 3 end
end
local function runQuest(quest, action)
    local repeatCollect = quest.kind == "collectPotion" or quest.kind == "collectEnchant"
    local repeatSummon = quest.kind == "coinJar" or quest.kind == "comet"
        or quest.kind == "pinata" or quest.kind == "luckyBlock"
    local fastRepeat = repeatSummon or quest.kind == "eggs" or quest.kind == "legendary"
    local hatchQuest=quest.kind=="eggs"or quest.kind=="legendary"
    local actionInterval=repeatSummon and 0.5 or (hatchQuest and math.max(0.5,eggs.ComputeDebounce())or (quest.interval or 3))
    local nextAttempt = 0
    local sentAtProgress
    local lastMessage
    local busyAttempts=0

    while true do
        -- Đổi world giữa chừng: nhả quest để vòng ngoài xin teleport lại.
        if rankQuestWorld and worlds.GetWorldNumber() ~= rankQuestWorld then return end
        local goal = readGoals()[quest.stars]
        if goal then
            if goal.UID ~= quest.uid or goal.Progress >= goal.Amount then return end

            if os.clock() >= nextAttempt and (fastRepeat or goal.Progress ~= sentAtProgress) then
                quest.current, quest.target, quest.potionTier = goal.Progress, goal.Amount, goal.PotionTier
                quest.potionId, quest.enchantId, quest.enchantTier = goal.PotionID, goal.EnchantID, goal.EnchantTier
                local ok, waitForProgress, message, retryDelay = pcall(action, quest)
                if not ok then
                    message = tostring(waitForProgress)
                    waitForProgress = true
                end
                if repeatSummon and message then
                    local reason=tostring(message):lower()
                    -- Vật thể hiện có phải được đánh xong trước khi triệu hồi tiếp.
                    -- Không gọi Invoke mỗi frame trong lúc server đã từ chối.
                    local busy=reason:find("already something in this area",1,true)
                    busyAttempts=busy and math.min(3,busyAttempts+1) or 0
                    local delay=busy and math.min(2,0.5+0.5*busyAttempts) or (ok and 1 or 3)
                    retryDelay=math.max(tonumber(retryDelay) or 0,delay)
                elseif repeatSummon then
                    busyAttempts=0
                end
                if repeatCollect and message then
                    local reason = tostring(message):lower()
                    if reason:find("too quickly", 1, true)
                        or reason:find("cooldown", 1, true)
                        or reason:find("too many requests", 1, true)
                        or reason:match("wait%s+[%d.]+%s*second") then
                        local seconds = tonumber(reason:match("([%d.]+)%s*second")) or 0
                        actionInterval = math.max(seconds, math.min(math.max(1, actionInterval * 2), 30))
                        waitForProgress = false
                        message = ("%s (thử lại sau %g giây)"):format(tostring(message), actionInterval)
                    end
                end
                nextAttempt = os.clock() + math.max(actionInterval, retryDelay or 0)
                if message and message ~= lastMessage then
                    warn("[Rank quest] " .. quest.title .. ": " .. tostring(message))
                end
                lastMessage = message
                if waitForProgress and not fastRepeat and not repeatCollect then
                    sentAtProgress = quest.current
                end
            end
        end
        task.wait(0.25)
    end
end

-- Lifecycle Auto Rank: dọn cả hai luồng khi tắt hoặc exec bản mới.
local rankEnvironment = type(getgenv) == "function" and getgenv() or _G
local previousRankRun = rankEnvironment.DuyDuyRankQuest
if type(previousRankRun) == "table" and type(previousRankRun.Stop) == "function" then
    previousRankRun.Stop()
end
local independentState = type(previousRankRun) == "table" and previousRankRun.session
    or { states = {}, pending = {} }
if type(independentState) ~= "table" then independentState = { states = {}, pending = {} } end
independentState.active = false
independentState.states = independentState.states or {}
independentState.pending = independentState.pending or {}
local rankController = { active = true, session = independentState }
local function stopRankQuests()
    independentState.active = false
    if independentQuestJob then pcall(task.cancel, independentQuestJob); independentQuestJob = nil end
    if questJob then pcall(task.cancel, questJob); questJob = nil end
    activeQuest, rankQuestWorld = nil, nil
    if sharedQuestFeatures then requestTravel(sharedQuestFeatures, false) end
end
rankController.Stop = function()
    rankController.active = false
    stopRankQuests()
end
rankEnvironment.DuyDuyRankQuest = rankController

features.RankAutoQuest = {
    duy = function(on, allFeatures)
        if not rankController.active then return end
        stopRankQuests()
        sharedQuestFeatures = allFeatures or sharedQuestFeatures
        if sharedQuestFeatures then requestTravel(sharedQuestFeatures, false) end
        if not on then return end

        assert(type(sharedQuestFeatures)=="table","Auto Rank requires shared travel features")
        independentState.active = true
        independentQuestJob = task.defer(function() startIndependentQuests(independentState) end)
        questJob = task.defer(function()
            while rankController.active do
                local ready, canTravel, bestWorld = rankTravelState()
                if not ready then
                    rankQuestWorld = nil
                    requestTravel(sharedQuestFeatures, canTravel)
                    task.wait(3)
                else
                    rankQuestWorld = bestWorld
                    requestTravel(sharedQuestFeatures, false)
                    local quest, shouldWaitAtArea = selectQuest(readGoals())
                    local action = quest and questActions[quest.kind]
                    if action then
                        activeQuest = quest
                        runQuest(quest, action)
                        activeQuest = nil
                        -- Nhiệm vụ trước đã kết thúc: nhường nhịp ngắn rồi chọn quest mới.
                        task.wait(0.2)
                    else
                        if shouldWaitAtArea then goToPosition(waitPosition) end
                        task.wait(1)
                    end
                end
            end
        end)
    end,
}

-- Inventory / Mỗi lần thao tác lấy lại UID, cấp và số lượng hiện tại.
local function inventory(category)
    local data = save.Get()
    return data and (data[category] or (data.Inventory and data.Inventory[category])) or {}
end

-- Chọn stack mở khóa theo cấp và sức chứa yêu cầu.
local function chooseStack(category, getCapacity)
    local selected, selectedCapacity, selectedTier
    for uid, item in pairs(inventory(category)) do
        if not item._lk then
            local capacity = getCapacity(item)
            local tier = item.tn or 0
            if capacity > 0 and (not selected or tier < selectedTier
                or (tier == selectedTier and capacity > selectedCapacity)) then
                selected, selectedCapacity, selectedTier = uid, capacity, tier
            end
        end
    end
    return selected, selectedCapacity
end

-- Ánh xạ số La Mã trong tiêu đề quest sang cấp số.
local romanTiers = { i = 1, ii = 2, iii = 3, iv = 4, v = 5, vi = 6,
    vii = 7, viii = 8, ix = 9, x = 10, xi = 11 }

-- Đọc cấp vật phẩm cần dùng hoặc nâng từ tiêu đề quest.
local function readRequiredTier(title, prefix)
    local token = title:lower():match(prefix .. "tier%s+([%w]+)")
    if token then return tonumber(token) or romanTiers[token] end
end

-- Dùng potion và nâng cấp. Tham số số lượng của máy là số vật phẩm đầu ra.
function questActions.usePotion(quest)
    local tier = quest.potionTier or readRequiredTier(quest.title, "")
    if quest.title:lower():find("tier", 1, true) and not tier then
        return false, "Không đọc được cấp potion yêu cầu"
    end
    local uid, available = chooseStack("Potion", function(item)
        return (not tier or item.tn == tier) and (item._am or 1) or 0
    end)
    if not uid then return false, "Chưa có potion phù hợp" end
    net.Fire("Potions: Consume", uid, math.min(available, quest.target - quest.current))
    return true
end

-- Gọi máy với UID và số đầu ra cần tạo.
local function invokeMachine(remote, uid, count)
    local success, reason = net.Invoke(remote, uid, count)
    if not success then return true, reason or "Máy từ chối yêu cầu" end
    return true
end

-- ==================== RK-MATERIALS: POTION / ENCHANT ====================
local upgradeMachines = {
    Potion = {
        directory = dir.Potions,
        requiredPerOutput = balancing.CalcPotionsPerTierRequired,
        remote = "UpgradePotionsMachine_Activate",
    },
    Enchant = {
        directory = dir.Enchants,
        requiredPerOutput = balancing.CalcEnchantsPerTierRequired,
        remote = "UpgradeEnchantsMachine_Activate",
    },
}

-- Tính số đầu ra nâng cấp có thể tạo từ từng stack.
local function upgradeStacks(category, inputTier, itemId)
    local machine = upgradeMachines[category]
    local stacks = {}
    for uid, item in pairs(inventory(category)) do
        local entry = machine.directory[item.id]
        local tier = item.tn
        if not item._lk and entry and tier and entry.MaxTier and tier < entry.MaxTier
            and (not inputTier or tier == inputTier) and (not itemId or item.id == itemId) then
            local required = machine.requiredPerOutput(tier)
            if required and required > 0 then
                local capacity = math.floor((item._am or 1) / required)
                if capacity > 0 then table.insert(stacks, { uid = uid, tier = tier, capacity = capacity }) end
            end
        end
    end
    return stacks
end

-- Gom nhiều stack thành một lô đủ số đầu ra.
local function buildUpgradeBatch(stacks, count)
    local batch = {}
    for _, stack in ipairs(stacks) do
        local amount = math.min(stack.capacity, count)
        batch[stack.uid] = amount
        count -= amount
        if count == 0 then return batch end
    end
    return nil
end

-- Upgrade: gom đủ nguyên liệu cho toàn bộ số đầu ra còn thiếu trước khi gọi máy.
local function upgradeExact(quest, category, goalTier, itemId)
    local fromTier = readRequiredTier(quest.title, "from%s+")
    local toTier = goalTier or readRequiredTier(quest.title, "to%s+")
    if not fromTier and not toTier then toTier = readRequiredTier(quest.title, "") end
    if quest.title:lower():find("tier", 1, true) and not (fromTier or toTier) then
        return false, "Không đọc được cấp nâng cấp yêu cầu"
    end
    if toTier and fromTier and fromTier + 1 ~= toTier then
        return false, "Cấp đầu vào và đầu ra không khớp"
    end

    local stacks = upgradeStacks(category, toTier and toTier - 1 or fromTier, itemId)
    local count = quest.target - quest.current
    local remote = upgradeMachines[category].remote
    table.sort(stacks, function(a, b)
        if a.tier == b.tier then return a.capacity > b.capacity end
        return a.tier < b.tier
    end)
    for _, stack in ipairs(stacks) do
        if stack.capacity >= count then
            local success, reason = net.Invoke(remote, stack.uid, count)
            return success, not success and (reason or "Máy từ chối nâng cấp") or nil
        end
    end

    local batch = buildUpgradeBatch(stacks, count)
    if batch then
        local success, reason = net.Invoke(remote .. "Bulk", batch)
        return success, not success and (reason or "Máy từ chối nâng cấp theo lô") or nil
    end
    return false, "Chưa đủ nguyên liệu để nâng cấp đủ số lượng trong một lượt"
end

-- Nâng enchant tới cấp mà quest yêu cầu.
function questActions.upgradeEnchant(quest)
    return upgradeExact(quest, "Enchant", quest.enchantTier, quest.enchantId)
end

-- Nâng potion tới cấp mà quest yêu cầu.
function questActions.upgradePotion(quest)
    return upgradeExact(quest, "Potion", quest.potionTier, quest.potionId)
end

-- Collect: tạo đúng số lượng còn thiếu từ bất kỳ cấp nào có thể nâng.
local function collectByUpgrading(quest, category)
    local count = quest.target - quest.current
    if count <= 0 then return false end
    local stacks = upgradeStacks(category)
    local remote = upgradeMachines[category].remote
    local partialStacks = {}
    local lastError
    for _, stack in ipairs(stacks) do
        if stack.capacity >= count then
            local ok, success, reason = pcall(net.Invoke, remote, stack.uid, count)
            if ok and success then return true, nil, 3 end
            lastError = (ok and reason or success) or "Máy từ chối nâng cấp"
            local delay=requestRetry(lastError)
            if delay then return false,lastError,delay end
        else
            table.insert(partialStacks, stack)
        end
    end

    local batch = buildUpgradeBatch(partialStacks, count)
    if batch then
        local ok, success, reason = pcall(net.Invoke, remote .. "Bulk", batch)
        if ok and success then return true, nil, 3 end
        lastError = (ok and reason or success) or "Máy từ chối nâng cấp theo lô"
        local delay=requestRetry(lastError)
        if delay then return false,lastError,delay end
    end
    return false, lastError or "Chưa đủ nguyên liệu để Collect đúng số lượng"
end

function questActions.collectPotion(quest)
    return collectByUpgrading(quest, "Potion")
end

function questActions.collectEnchant(quest)
    return collectByUpgrading(quest, "Enchant")
end


-- ============================================================================
-- [RANK-INDEPENDENT] Quest dùng/upgrade/collect thuốc-sách không phải chờ quest chính.
-- Snapshot chỉ được tạo lúc gửi yêu cầu; kiểm tra lại để không dùng UID cũ hai lần.
local function materialSnapshot(category)
    local snapshot = {}
    for uid,item in pairs(inventory(category)) do
        snapshot[uid] = {id=item.id,tier=item.tn,amount=item._am or 1,locked=item._lk}
    end
    return snapshot
end
local function materialChanged(category, snapshot)
    local current = inventory(category)
    for uid,entry in pairs(snapshot) do
        local item = current[uid]
        if not item or item.id~=entry.id or item.tn~=entry.tier
            or (item._am or 1)~=entry.amount or item._lk~=entry.locked then return true end
    end
    for uid in pairs(current) do if not snapshot[uid] then return true end end
    return false
end

local function independentQuestStep(session)
    local goals = readGoals()
    local list = rankQuestList(goals)
    local live = {}
    for _,quest in ipairs(list) do
        if independentQuestKinds[quest.kind] and quest.current<quest.target then live[quest.uid]=quest end
    end
    for uid in pairs(session.states) do if not live[uid] then session.states[uid]=nil end end
    local now = os.clock()
    for category,pending in pairs(session.pending) do
        if not live[pending.uid] then
            session.pending[category] = nil
        elseif now>=(pending.nextCheck or 0) then
            pending.nextCheck=now+0.5
            if materialChanged(category,pending.snapshot) then
                session.pending[category] = nil
            elseif now-pending.at>=10 then
                local state = session.states[pending.uid]
                if state then state.sentAtProgress=nil end
                session.pending[category] = nil
            end
        end
    end

    for _,quest in ipairs(list) do
        if not rankController.active or not session.active then return end
        local category = independentQuestKinds[quest.kind]
        local action = category and questActions[quest.kind]
        local goal = category and readGoals()[quest.stars]
        if not action or not goal or goal.UID~=quest.uid or goal.Progress>=goal.Amount then continue end
        local state = session.states[quest.uid]
        if not state or state.kind~=quest.kind then
            state = {kind=quest.kind,nextAt=0}
            session.states[quest.uid] = state
        end
        now = os.clock()
        if session.pending[category] or now<state.nextAt or state.sentAtProgress==goal.Progress then continue end
        quest.current,quest.target,quest.potionTier = goal.Progress,goal.Amount,goal.PotionTier
        quest.potionId,quest.enchantId,quest.enchantTier = goal.PotionID,goal.EnchantID,goal.EnchantTier
        -- Đặt pending trước Invoke để off/on hoặc reload giữa request vẫn giữ khóa nguyên liệu.
        local pending = {uid=quest.uid,snapshot=materialSnapshot(category),at=now}
        session.pending[category] = pending
        state.sentAtProgress = goal.Progress
        local ok, waitForProgress, message, retryDelay = pcall(action,quest)
        if not rankController.active or not session.active then return end
        if not ok then
            message = tostring(waitForProgress)
            waitForProgress = true -- kết quả request chưa rõ: chờ snapshot/timeout thay vì gửi lại ngay.
        end
        if not waitForProgress then
            session.pending[category] = nil
            state.sentAtProgress = nil
        else
            pending.at = os.clock()
        end
        local delay = math.max(3,tonumber(retryDelay) or 0)
        if message then
            local reason = tostring(message):lower()
            delay=math.max(delay,requestRetry(message) or 0)
            if reason:find("too quickly",1,true) or reason:find("cooldown",1,true)
                or reason:find("too many requests",1,true) or reason:match("wait%s+[%d.]+%s*second") then
                state.backoff = math.min(6,math.max(3,(state.backoff or 2)*1.5))
                delay = math.max(delay,state.backoff,tonumber(reason:match("([%d.]+)%s*second")) or 0)
            end
            if message~=state.lastMessage then
                warn("[Rank quest / parallel] "..quest.title..": "..tostring(message))
            end
        else state.backoff=nil end
        state.lastMessage = message
        state.nextAt = os.clock()+delay
    end
end

startIndependentQuests = function(session)
    local lastError
    while rankController.active and session.active do
        local ok, problem = pcall(independentQuestStep,session)
        if not ok and tostring(problem)~=lastError then
            lastError = tostring(problem)
            warn("[Rank quest / parallel] "..lastError)
        elseif ok then lastError=nil end
        task.wait(ok and 0.5 or 2)
    end
end
-- [RANK-INDEPENDENT] END

-- ==================== RK-ACTIONS: HATCH / GOLD / RAINBOW / SUMMON ====================
local function hatch(eggId, position, fastHatch)
    if require(lib.Variables).IsUsingCannon then return false, nil, 0.25 end
    local atEgg = goToPosition(position)
    -- Quest hatch gửi lệnh ngay cả khi client vừa teleport hoặc còn ở xa trứng.
    if not atEgg and not fastHatch then return false, nil, 0.25 end
    if not save.Get() then return false end
    local count = eggs.GetMaxHatch(dir.Eggs[eggId])
    if not count or count < 1 then return false, "Không đọc được số slot mở trứng" end
    local success, reason = eggs.RequestPurchase(eggId, count)
    if not success then return not fastHatch, reason or "Game từ chối mở trứng" end
    return false
end

-- Mở Hollow Egg để làm quest Hatch Eggs.
function questActions.eggs()
    return hatch(hollowEgg, hollowPosition, true)
end

-- Mở Veilroot Egg để tìm pet Legendary cho quest.
function questActions.legendary()
    return hatch(veilrootEgg, veilrootPosition, true)
end

-- Đổi Wisp Griffin theo tỷ lệ 10:1. Mỗi lần gọi máy dùng UID của một stack.
local function petStock(inputType)
    local uid, biggest, total = nil, 0, 0
    for stackUid, item in pairs(inventory("Pet")) do
        if item.id == "Wisp Griffin" and (item.pt or 0) == inputType and not item._lk and not item.sh then
            local capacity = math.floor((item._am or 1) / 10)
            total += capacity
            if capacity > biggest then uid, biggest = stackUid, capacity end
        end
    end
    return uid, biggest, total
end

-- Tạo Wisp Griffin Golden cho quest Make Golden.
function questActions.makeGolden(quest)
    local remaining = quest.target - quest.current
    local uid, batch, capacity = petStock(0)
    if capacity < remaining then return hatch(hollowEgg, hollowPosition) end
    return invokeMachine("GoldMachine_Activate", uid, math.min(batch, remaining))
end

-- Tạo Wisp Griffin Rainbow cho quest Make Rainbow.
function questActions.makeRainbow(quest)
    local remaining = quest.target - quest.current
    local goldenUid, goldenBatch, rainbowCapacity = petStock(1)
    if rainbowCapacity >= remaining then
        quest.goldenToMake = nil
        return invokeMachine("RainbowMachine_Activate", goldenUid, math.min(goldenBatch, remaining))
    end

    local normalUid, normalBatch, goldenCapacity = petStock(0)
    local goldenNeeded = quest.goldenToMake or remaining * 10
    if goldenCapacity < goldenNeeded then return hatch(hollowEgg, hollowPosition) end

    local count = math.min(normalBatch, goldenNeeded)
    local success, reason = net.Invoke("GoldMachine_Activate", normalUid, count)
    if not success then return true, reason or "Máy từ chối đổi Golden" end
    quest.goldenToMake = math.max(1, goldenNeeded - count)
    return false
end

-- Gửi lệnh ngay cả khi nhân vật vừa teleport; server tự xác nhận vị trí.
local function summon(position, itemId, remote)
    goToPosition(position)
    local uid = chooseStack("Misc", function(item)
        return item.id == itemId and (item._am or 1) or 0
    end)
    if not uid then return false, "Không có " .. itemId .. " trong inventory" end
    local success, reason = net.Invoke(remote, uid)
    if not success then return false, reason or "Game từ chối triệu hồi " .. itemId end
    return false
end

function questActions.comet()
    return summon(waitPosition, "Comet", "Comet_Spawn")
end

function questActions.coinJar()
    return summon(waitPosition, "Basic Coin Jar", "CoinJar_Spawn")
end

function questActions.pinata()
    return summon(waitPosition, "Mini Pinata", "MiniPinata_Consume")
end

function questActions.luckyBlock()
    return summon(waitPosition, "Mini Lucky Block", "MiniLuckyBlock_Consume")
end

-- ============================================================================
-- [RK-STATS] Chỉ đọc Save/Directory; số sao tích lũy qua cả lần lên rank.
local enabledRank=false
local modeJob
local startedQuest=false
local telemetry={}
local configuredTarget
local instancing=require(lib.Client.InstancingCmds)
local costCache={}
local rebirthCmds=require(lib.Client.RebirthCmds)
local masteryCmds=require(lib.Client.MasteryCmds)
local xpPotions=require(lib.Client.XPPotionCmds)
local variables=require(lib.Variables)
local autoRebirth=false
local progressionJob
local masteryChoice=""
local progress=independentState.progression or {nextRebirth=0,nextPotion=0}
independentState.progression=progress
local function cost(number)
 if costCache[number]~=nil then return costCache[number] end
 local id=ranks.RankIDFromNumber(number)
 if not id then return nil end
 local total=ranks.GetTotalStarsRequired(id)
 costCache[number]=total
 return total
end
local function beforeRank(number)
 local total=0
 for index=1,number-1 do
  local required=cost(index)
  if not required then return nil end
  total+=required
 end
 return total
end
local function coordinate(data)
 local prefix=beforeRank(data.Rank)
 if not prefix then return nil end
 return prefix+(data.RankStars or 0)
end
local function beginTelemetry()
 telemetry={startedAt=os.clock(),base=nil,earned=0}
 local data=save.Get()
 if data then telemetry.base=coordinate(data) end
end
features.RankStatistics={}
function features.RankStatistics.Configure(target)
 if target==nil then configuredTarget=nil;return end
 assert(type(target)=="number" and target>=1 and target==math.floor(target),"rankTarget must be a positive integer")
 assert(target<=ranks.GetMaximumRank().RankNumber,"rankTarget exceeds the maximum rank")
 configuredTarget=target
end
function features.RankStatistics.Read()
 local data=save.Get()
 if not data then return nil end
 local number=data.Rank
 local maxRank=ranks.GetMaximumRank().RankNumber
 local required=cost(number)
 local current=data.RankStars or 0
 local position=coordinate(data)
 if telemetry.base==nil and position then telemetry.base=position end
 local earned=position and telemetry.base and math.max(0,position-telemetry.base) or 0
 telemetry.earned=earned
 local elapsed=telemetry.startedAt and math.max(0,os.clock()-telemetry.startedAt) or 0
 local rate=elapsed>=5 and earned>0 and earned/elapsed or nil
 local target=configuredTarget or math.min(number+1,maxRank)
 local needed
 if target<=number then needed=0 else
  local prefix=beforeRank(target)
  if prefix and position then needed=math.max(0,prefix-position) end
 end
 local quests={}
 local goals=readGoals()
 for stars=1,4 do
  local goal=goals[stars]
  if goal then
   quests[stars]={title=questCmds.MakeTitle(goal) or "Quest",current=goal.Progress,target=goal.Amount,stars=stars}
  end
 end
 local nextRebirth=rebirthCmds.GetNextRebirth()
 local currentQuest
 local goal=activeQuest and goals[activeQuest.stars]
 if goal and goal.UID==activeQuest.uid then
     currentQuest={title=activeQuest.title,current=goal.Progress,target=goal.Amount,stars=activeQuest.stars}
 end
 local nextRank=math.min(number+1,maxRank)
 local nextPrefix=beforeRank(nextRank)
 local nextNeeded=nextPrefix and position and math.max(0,nextPrefix-position)
 local nextEta=nextNeeded==0 and 0 or (rate and nextNeeded and nextNeeded/rate)
 return {rank=number,enabled=enabledRank,activeQuest=currentQuest,nextEta=nextEta,nextRank=nextRank,rebirths=data.Rebirths or 0,nextRebirth=nextRebirth and nextRebirth.RebirthNumber,
  rebirthArea=nextRebirth and nextRebirth.ZoneNumberRequired,masteryStatus=progress.status,
  selectedMastery=masteryChoice~="" and masteryChoice or nil,
  masteryLevel=masteryChoice~="" and masteryCmds.GetLevel(masteryChoice) or nil,
  current=current,required=required,remaining=required and math.max(0,required-current),
  quests=quests,totalStars=earned,starsPer5=rate and rate*300,
  eta=needed==0 and 0 or (rate and needed and needed/rate),targetRank=target,maxRank=number>=maxRank}
end
-- [RK-MODE] Một nút Auto Rank; rời instance rồi mới bật engine quest gốc.
local function haltQuest()
 if startedQuest then
  features.RankAutoQuest.duy(false,sharedQuestFeatures)
  features.RankAutoClaimReward.duy(false)
  startedQuest=false
 end
end
-- [RK-PROGRESSION] Không tiêu lọ nếu chưa chọn mastery; giữ pending qua reload.
local function ultraCount()
 local data=save.Get()
 local total=0
 for _,item in pairs(data and (data.XPPotion or (data.Inventory and data.Inventory.XPPotion)) or {}) do
  if item.id=="Ultra Mastery" and not item._lk then total+=item._am or 1 end
 end
 return total
end
local rebirthInput,rebirthRelease
local function advanceRebirthScreen()
 -- Nếu dừng giữa lúc nhấn chuột, nhả trước khi gửi lần tiếp.
 if rebirthRelease then
  local released=pcall(rebirthRelease)
  if not released then return end
  rebirthRelease=nil
 end
 if os.clock()<(progress.nextSlide or 0) then return end
 progress.nextSlide=os.clock()+1.5
 progress.slideMethod=(progress.slideMethod or 0)%3+1
 local camera=workspace.CurrentCamera
 if not camera then return end
 local size=camera.ViewportSize
 -- Tránh góc (0,0) thuộc CoreGui; trang thưởng nhận InputBegan ở mọi điểm.
 local position=Vector2.new(math.max(1,size.X-24),math.max(80,size.Y-24))
 local function click(send)
  send(true)
  rebirthRelease=function()send(false)end
  task.wait(0.08)
  rebirthRelease()
  rebirthRelease=nil
 end
 local ok=false
 if progress.slideMethod==1 then ok=pcall(function()
  rebirthInput=rebirthInput or game:GetService("UserInputService"):CreateVirtualInput()
  click(function(down)rebirthInput:SendMouseButton(position,Enum.UserInputType.MouseButton1,down,0)end)
 end) end
 if rebirthRelease then return end
 if progress.slideMethod==2 or (progress.slideMethod==1 and not ok) then ok=pcall(function()
  local manager=game:GetService("VirtualInputManager")
  click(function(down)manager:SendMouseButtonEvent(position.X,position.Y,0,down,game,0)end)
 end) end
 if rebirthRelease then return end
 if not ok then pcall(function()
  local user=game:GetService("VirtualUser")
  user:CaptureController()
  click(function(down)
   if down then user:Button1Down(position,camera.CFrame) else user:Button1Up(position,camera.CFrame) end
  end)
 end) end
end
local function progressionStep()
 local data=save.Get()
 if not data then return end
 local now=os.clock()
 if variables.IsRebirthing then haltQuest();advanceRebirthScreen();return end
 if instancing.GetInstanceID()~=nil then
  if autoRebirth and not enabledRank and now>=(progress.nextLeave or 0) then progress.nextLeave=now+5;instancing.Leave() end
  return
 end
 if progress.rebirthPending then
  if (data.Rebirths or 0)>=progress.rebirthPending.target then progress.rebirthPending=nil
  elseif now<progress.rebirthPending.untilAt then return
  else progress.rebirthPending=nil;progress.nextRebirth=now+10 end
 end
 if autoRebirth and now>=(progress.nextRebirth or 0) then
  local nextRebirth=rebirthCmds.GetNextRebirth()
  local _,zone=zones.GetMaxOwnedZone()
  if nextRebirth and zone and zone.ZoneNumber>=nextRebirth.ZoneNumberRequired then
   haltQuest()
   progress.rebirthPending={target=nextRebirth.RebirthNumber,untilAt=now+20}
   progress.nextRebirth=now+5
   local ok,accepted,message=pcall(rebirthCmds.Rebirth,nextRebirth._id)
   if ok and accepted==false then
    progress.rebirthPending=nil;progress.nextRebirth=now+10
    progress.status=tostring(message or "Rebirth rejected")
   end
   return
  end
 end
 if progress.potionPending then
  local pending=progress.potionPending
  if masteryCmds.GetLevel(pending.target)>=99 or ultraCount()<pending.before then
   progress.potionPending=nil;progress.potionDone=true;progress.status="Ultra Mastery applied: "..pending.target
  elseif now>=pending.untilAt then
   progress.potionPending=nil;progress.potionBlocked=true;progress.status="Potion unconfirmed; check inventory"
  end
  return
 end
 if masteryChoice=="" or progress.potionDone or progress.potionBlocked or (data.Rebirths or 0)<9
  or now<(progress.nextPotion or 0) then return end
 if masteryCmds.GetLevel(masteryChoice)>=99 then progress.status="Selected mastery is already 99";return end
 local count=ultraCount()
 if count<1 then progress.status="Waiting for Ultra Mastery potion";return end
 local target=masteryChoice
 progress.status="Applying Ultra Mastery: "..target
 progress.potionPending={target=target,before=count,untilAt=now+20}
 progress.nextPotion=now+10
 local ok,accepted,message=pcall(xpPotions.Consume,dir.XPPotions["Ultra Mastery"],1,target)
 if ok and accepted==false then
  progress.potionPending=nil;progress.nextPotion=now+15
  progress.status=tostring(message or "Potion rejected")
 end
end
local function ensureProgression()
 if progressionJob then return end
 progressionJob=task.defer(function()
  while enabledRank or autoRebirth do
   local ok,problem=pcall(progressionStep)
   if not ok then warn("[Duy Duy / Progression] "..tostring(problem)) end
   task.wait(2)
  end
  progressionJob=nil
 end)
end
features.AutoRebirth={duy=function(on)
 autoRebirth=on==true
 if autoRebirth then ensureProgression() end
end}
features.RankMastery99={}
function features.RankMastery99.getOptions()
 local options={"Choose mastery..."}
 for id in pairs(dir.Mastery) do options[#options+1]=id end
 table.sort(options,function(a,b)if a==b then return false elseif a=="Choose mastery..." then return true elseif b=="Choose mastery..."then return false else return a<b end end)
 return options
end
function features.RankMastery99.setSelection(value)
 if value=="Choose mastery..." or value=="" then masteryChoice="";if not progress.potionPending then progress.status=nil end;return end
 assert(type(value)=="string" and dir.Mastery[value],"Unknown mastery: "..tostring(value))
 if progress.choice~=value and not progress.potionPending then progress.potionDone=false;progress.status=nil end
 progress.choice=value
 masteryChoice=value
 if enabledRank or autoRebirth then ensureProgression() end
end
features.AutoRank={managesBackground=true,duy=function(on,shared)
 local background=shared or sharedQuestFeatures
 if background and background.RankBackground then background.RankBackground.duy(on==true,background) end
 enabledRank=false
 if modeJob then pcall(task.cancel,modeJob);modeJob=nil end
 haltQuest()
 if not on then return end
 enabledRank=true
 sharedQuestFeatures=shared
 beginTelemetry()
 ensureProgression()
 modeJob=task.defer(function()
  local nextLeave=0
  while enabledRank do
   local ok,problem=pcall(function()
    if progress.rebirthPending or variables.IsRebirthing then
     haltQuest()
    elseif instancing.GetInstanceID()~=nil then
     haltQuest()
     if os.clock()>=nextLeave then nextLeave=os.clock()+5;instancing.Leave() end
    elseif not startedQuest then
     features.RankAutoQuest.duy(true,shared)
     features.RankAutoClaimReward.duy(true)
     startedQuest=true
    end
   end)
   if not ok then warn("[Duy Duy / Rank] "..tostring(problem)) end
   task.wait(0.5)
  end
 end)
end}
function features.IsEnabled()return enabledRank end
function features.Stop()
 autoRebirth=false
 if progressionJob then pcall(task.cancel,progressionJob);progressionJob=nil end
 if rebirthRelease then pcall(rebirthRelease);rebirthRelease=nil end
 features.AutoRank.duy(false,sharedQuestFeatures)
 rankController.Stop()
 features.RankAutoClaimReward.duy(false)
end
-- ==================== COMMON STATISTICS ====================
-- [ST-CORE] BEGIN — chỉ đọc dữ liệu/tính toán, không tạo GUI hoặc worker.
do
local input = {startedAt=scriptStartedAt}
if type(input)~="table" then input={} end
local clock = input.clock or os.clock
local startedAt = input.startedAt or clock()
local statsApi, base = nil, {}
local function statsDependencies()
    if statsApi then return statsApi end
    local lib=assert(game:GetService("ReplicatedStorage"):WaitForChild("Library",10),"Game Library unavailable")
    statsApi={
        save=require(lib.Client.Save), currency=require(lib.Client.CurrencyCmds),
        map=require(lib.Client.MapCmds), pets=require(lib.Client.PetCmds),
        zoneCmds=require(lib.Client.ZoneCmds),worlds=require(lib.Util.WorldsUtil),
        eggs=require(lib.Client.EggCmds), zones=require(lib.Directory.Zones),
    }
    return statsApi
end
local function validNumber(value)
    return type(value)=="number" and value==value and value>-math.huge and value<math.huge
end
local function rate(value, key, now)
    if not validNumber(value) then return nil end
    if base[key]==nil then base[key]=value end
    local elapsed=math.max(0,now-startedAt)
    if elapsed<3600 then return nil end
    return (value-base[key])*3600/elapsed
end
local stats={}
features.Statistics=stats
-- [ST-CORE] END

-- ============================================================================
-- [ST-PETS] Inventory display disabled; keep a cheap compatibility entry point.
function stats.ReadInventory()return nil end
local lastAreaId
for id,definition in pairs(dir.Zones)do
    if definition.ZoneNumber==targetArea then lastAreaId=id;break end
end
function stats.IsAtLastArea()
    local data=save.Get()
    return lastAreaId~=nil and data~=nil and type(data.UnlockedZones)=="table"
        and data.UnlockedZones[lastAreaId]==true
end


-- ============================================================================
-- [ST-INFO1] BEGIN — coin/diamond map thường, khu hiện tại, slot và uptime.
function stats.ReadInfo1()
    -- Constant-time ownership check: skip currency, slot and inventory readers at the final map.
    if stats.IsAtLastArea()then return {completed=true,maxZone=targetArea}end
    local api=statsDependencies()
    local data=api.save.Get()
    if not data then return nil end
    local now=clock()
    local coins,diamonds=api.currency.Get("Coins"),api.currency.Get("Diamonds")
    local zone=api.map.GetCurrentZone()
    if type(zone)=="table" then zone=zone.ZoneNumber or zone._id
    elseif type(zone)=="string" then
        local definition=api.zones[zone]
        zone=definition and definition.ZoneNumber or zone
    end
    local _,maxZone=api.zoneCmds.GetMaxOwnedZone()
    local amounts={coinJar=0,luckyBlock=0,pinata=0,comet=0}
    local keys={["Basic Coin Jar"]="coinJar",["Mini Lucky Block"]="luckyBlock",["Mini Pinata"]="pinata",Comet="comet"}
    for _,item in pairs(data.Inventory and data.Inventory.Misc or data.Misc or {}) do
        local key=keys[item.id]
        if key then amounts[key]+=validNumber(item._am) and math.max(0,math.floor(item._am)) or 1 end
    end
    local equipped=api.pets.GetEquipped()
    local petCount=0
    if type(equipped)=="table" then for _ in pairs(equipped) do petCount+=1 end end
    return {coins=coins,diamonds=diamonds,coinRate=rate(coins,"Coins",now),
        diamondRate=rate(diamonds,"Diamonds",now),zone=zone,
        maxZone=maxZone and maxZone.ZoneNumber,world=api.worlds.GetWorldNumber(),misc=amounts,
        petSlots=api.pets.GetMaxEquipped(),equipped=petCount,eggSlots=api.eggs.GetMaxHatch(),
        elapsed=math.max(0,now-startedAt)}
end
-- [ST-INFO1] END

-- ============================================================================
-- [ST-INFO2] Rank/quest data only. No pet inventory aggregation.
function stats.ReadInfo2()
    return features.RankStatistics.Read()
end
function stats.Start()
    stats.ReadInfo1()
end
-- [ST-INFO2] END
end

return features
