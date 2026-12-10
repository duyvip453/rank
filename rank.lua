-- DUY_DUY_SETTINGS_V1
-- Repo duyvip453/rank: local setting2.lua -> GitHub setting.lua.
-- Mục lục: CFG-ID | BACKGROUND-QUEUE | SCENE-ACCESS | FARM | AUTOMATIC | MAIL | WEBHOOK | OPT | LIFE.
-- Defaults / SetRankMode / Configure / Stop đặt cuối; anti-AFK luôn bật khi Configure.
-- Mỗi factory tự quản worker/cache; Configure nối các tính năng ở cuối file.
local areaData = ... -- Pure data supplied once by UI.lua / area_data.lua.
assert(type(areaData)=="table","Load settings with area_data.lua")
-- [CFG-ID] Đọc ID/tên/tier từ launcher.
local resolveItemList=(function()
-- Chuẩn hóa danh sách launcher theo ID/tên trong Directory; không chạy worker.
local roman = {I=1, II=2, III=3, IV=4, V=5, VI=6, VII=7, VIII=8, IX=9, X=10, XI=11, XII=12}
local folders = {Pet="Pets", Consumable="Consumables", Enchant="Enchants", Misc="MiscItems", Currency="Currency",
    Potion="Potions", Fruit="Fruits", Flag="ZoneFlags", Egg="Eggs", Charm="Charms",
    Hoverboard="Hoverboards", Booth="Booths", Ultimate="Ultimates"}
local function trim(value) return tostring(value or ""):match("^%s*(.-)%s*$") end
return function(directory, class, values)
    assert(type(values) == "table", "Danh sách " .. tostring(class) .. " phải là bảng")
    local definitions
    for _, folder in ipairs({folders[class] or class, class .. "s", class}) do
        -- Directory của game có __index ném lỗi khi tên không tồn tại.
        local ok, found = pcall(function() return directory[folder] end)
        if ok and type(found) == "table" then definitions = found; break end
    end
    assert(type(definitions) == "table", "Không có Directory cho Class: " .. tostring(class))
    local function lookup(name)
        if type(rawget(definitions, name)) == "table" then return name end
        local found
        for id, definition in pairs(definitions) do
            if type(definition) == "table" and (definition.Name == name or definition.name == name) then
                assert(not found or found == id, "Tên trùng, hãy dùng ID: " .. name)
                found = id
            end
        end
        return found
    end
    local entries, labels, byName = {}, {}, {}
    for index, value in ipairs(values) do
        local structured = type(value) == "table"
        assert(structured or type(value) == "string", "Mục danh sách phải là chuỗi hoặc {id=..., tier=...}")
        local text = trim(structured and (value.id or value.name) or value)
        assert(text ~= "", "Tên/ID trống tại dòng " .. index)
        local id, tier = lookup(text), nil
        if not id then
            local base, suffix = text:match("^(.-)%s+%[Cấp (%d+)%]$")
            if not base then base, suffix = text:match("^(.-)%s+(%d+)$") end
            if not base then base, suffix = text:match("^(.-)%s+([IVX]+)$") end
            local parsed = suffix and (tonumber(suffix) or roman[suffix])
            if parsed and lookup(base) then id, tier = lookup(base), parsed end
        end
        assert(id, "Không tìm thấy " .. class .. " ID/tên: " .. text)
        if structured and value.tier ~= nil then
            local explicit = tonumber(value.tier) or roman[tostring(value.tier)]
            assert(not tier or tier == explicit, "Cấp mâu thuẫn: " .. text)
            tier = explicit
            assert(tier, "Cấp không hợp lệ: " .. text)
        end
        assert(not tier or (tier >= 1 and tier % 1 == 0 and tier < math.huge), "Cấp phải là số nguyên dương")
        assert(class ~= "Pet" or not tier, "Pet không dùng tier I/II/III")
        local name = structured and (id .. (tier and (" [Cấp " .. tier .. "]") or "")) or text
        if not byName[name] then
            local entry = {name=name, id=id, tier=tier, family=structured and value.family or nil}
            entries[#entries+1], labels[#labels+1], byName[name] = entry, name, entry
        end
    end
    return entries, labels, byName
end

end)()
local moduleFactories={}
local backgroundQueue

-- [OPT-PACING] Ngân sách dùng chung cho việc dọn; không áp vào farm/RPC.
-- Check/Walk chỉ dùng trong worker có thể yield, không gọi từ callback native đồng bộ.
local optimizePacing=(function()
    local touch=game:GetService("UserInputService").TouchEnabled
    local interval,budget,limit=touch and .05 or .03,touch and .0006 or .001,touch and 12 or 24
    local started,steps=0,0
    local metrics={mobile=touch,interval=interval,budget=budget,stepLimit=limit,yields=0}
    local api={timeout=touch and 300 or 180}
    function api.Check(alive,force)
        while true do
            if alive and not alive()then return false end
            local now=os.clock()
            if started==0 or now-started>=interval then started,steps=now,0 end
            if not force and steps<limit and now-started<budget then
                steps+=1
                return true
            end
            force=false
            metrics.yields+=1
            task.wait(math.max(.01,started+interval-now))
            -- Worker khác có thể dùng hết budget trước khi lượt này thức dậy.
            -- Luôn xét lại cả bước/thời gian; không cấp quyền chỉ vì đã đợi.
        end
    end
    function api.Walk(root,visit,alive)
        local stack={{root}}
        while #stack>0 do
            if not api.Check(alive)then return false end
            local children=stack[#stack]
            local object=table.remove(children)
            if #children==0 then table.remove(stack)end
            if object and object.Parent and visit(object)~=false then
                local descendants=object:GetChildren()
                if #descendants>0 then stack[#stack+1]=descendants end
            end
        end
        return true
    end
    function api.Metrics()return table.clone(metrics)end
    return api
end)()

-- [BACKGROUND-QUEUE] Một tác vụ phụ mỗi lượt; không dùng cho farm/hatch/quest.
-- Caller chờ bằng coroutine, không polling mỗi frame. Queue chỉ giữ một lượt/worker.
moduleFactories.backgroundQueue=function()
    local queue,worker,current={},nil,nil
    local active=true
    local metrics={done=0,failed=0,cancelled=0,peak=0}
    local api={}
    local function resume(ticket,results)
        local caller=ticket.caller
        ticket.fn,ticket.args,ticket.caller=nil,nil,nil
        if caller and coroutine.status(caller)~="dead" then
            task.defer(caller,table.unpack(results,1,results.n))
        end
    end
    local function pump()
        while active and #queue>0 do
            current=table.remove(queue,1)
            if coroutine.status(current.caller)=="dead" then
                metrics.cancelled+=1
                current.fn,current.args,current.caller=nil,nil,nil
            else
                metrics.running=current.key
                local results=table.pack(pcall(current.fn,table.unpack(current.args,1,current.args.n)))
                metrics.done+=1
                if not results[1]then metrics.failed+=1 end
                resume(current,results)
                metrics.running=nil
                current=nil
                task.wait(0.15)
            end
            current=nil
        end
        worker=nil
    end
    function api.Run(key,fn,...)
        assert(active,"Background queue stopped")
        -- Cho phép helper trong một lượt gọi helper khác mà không tự chờ chính nó.
        if coroutine.running()==worker then return fn(...)end
        -- Dọn lượt có caller đã bị toggle/reload hủy, không giữ closure/kho cũ.
        for i=#queue,1,-1 do
            if coroutine.status(queue[i].caller)=="dead"then
                local stale=table.remove(queue,i)
                stale.fn,stale.args,stale.caller=nil,nil,nil
                metrics.cancelled+=1
            end
        end
        assert(#queue<32,"Background queue is full")
        queue[#queue+1]={key=key,fn=fn,args=table.pack(...),caller=coroutine.running()}
        metrics.peak=math.max(metrics.peak,#queue)
        if not worker then worker=task.defer(pump)end
        local results=table.pack(coroutine.yield())
        if not results[1]then error(results[2],0)end
        return table.unpack(results,2,results.n)
    end
    function api.Metrics()
        local result=table.clone(metrics)
        result.pending=#queue;result.active=active
        return result
    end
    function api.Stop()
        if not active then return end
        active=false
        if worker then pcall(task.cancel,worker);worker=nil end
        if current then resume(current,table.pack(false,"Background queue stopped"));current=nil end
        for _,ticket in ipairs(queue)do resume(ticket,table.pack(false,"Background queue stopped"))end
        table.clear(queue);metrics.running=nil
    end
    return api
end
local function backgroundWork(key,fn,...)
    if backgroundQueue then return backgroundQueue.Run(key,fn,...)end
    return fn(...)
end

-- [RANK-SCENE-ACCESS] Live references shared by native and our workers.
-- Keep native Save/frontend data; relocate only folders whose callers were verified.
local sceneAccess
moduleFactories.sceneAccess=function()
    local rs=game:GetService("ReplicatedStorage")
    local frontend=require(rs.Library.Client.BreakableFrontend)
    local records,cache={},{}
    local active,enabled=true,false
    local wanted=false
    local rootConnection,workspaceConnection,refreshJob,watchedRoot
    local vault,folderEnvironment,previousFolderGetter,folderGetter
    local optionalConstructors
    local metrics={moves=0,forwarded=0,restores=0,status="idle"}
    local access={}
    local function live(object)return object~=nil and object.Parent~=nil end
    local function things()return workspace:FindFirstChild("__THINGS")end
    local function stopWatching()
        if rootConnection then rootConnection:Disconnect();rootConnection=nil end
        if workspaceConnection then workspaceConnection:Disconnect();workspaceConnection=nil end
        if refreshJob then pcall(task.cancel,refreshJob);refreshJob=nil end
        watchedRoot=nil
    end
    local function watchFolders()
        local function refreshSoon()
            if refreshJob or not active or not wanted then return end
            refreshJob=task.defer(function()
                refreshJob=nil
                if active and wanted then access.SetEnabled(true)end
            end)
        end
        if not workspaceConnection then
            workspaceConnection=workspace.ChildAdded:Connect(function(root)
                if root.Name=="__THINGS"then refreshSoon()end
            end)
        end
        local root=things()
        if root~=watchedRoot then
            if rootConnection then rootConnection:Disconnect();rootConnection=nil end
            watchedRoot=root
            if root then rootConnection=root.ChildAdded:Connect(function(branch)
                if branch.Name=="Breakables"or branch.Name=="Orbs"or branch.Name=="Lootboxes"
                    or branch.Name=="Pets"or branch.Name=="PetsHidden"then refreshSoon()end
            end)end
        end
    end
    function access.GetBranch(name)
        local record=records[name]
        if record and live(record.root)then return record.root end
        local cached=cache[name]
        if live(cached)then return cached end
        local root=things()
        local branch=root and root:FindFirstChild(name)
        if not branch then
            local stored=rs:FindFirstChild("__THINGS")
            branch=stored and stored:FindFirstChild(name)
            if not branch and name=="Breakables"then
                local trash=rs:FindFirstChild("trash")
                branch=trash and trash:FindFirstChild(name)
            end
        end
        cache[name]=branch
        return branch
    end
    function access.GetBreakables()return access.GetBranch("Breakables")end
    function access.RememberBranch(name,branch)
        if active and branch and branch.Name==name then cache[name]=branch end
    end
    local function restoreGetter()
        if folderEnvironment and folderEnvironment.GetBreakableFolder==folderGetter then
            folderEnvironment.GetBreakableFolder=previousFolderGetter
        end
        folderEnvironment,previousFolderGetter,folderGetter=nil,nil,nil
    end
    local function installGetter()
        if folderGetter then return true end
        if type(getfenv)~="function"then return false,"getfenv unavailable"end
        local ok,environment=pcall(getfenv,frontend.Get)
        local original=ok and type(environment)=="table"and environment.GetBreakableFolder
        if type(original)~="function"then return false,"native folder getter unavailable"end
        folderEnvironment,previousFolderGetter=environment,original
        folderGetter=function(...)
            local found=active and access.GetBreakables()
            if found then return found end
            return original(...)
        end
        local assigned=pcall(function()environment.GetBreakableFolder=folderGetter end)
        return assigned and environment.GetBreakableFolder==folderGetter
    end
    local function restoreBranches()
        for name,record in pairs(records)do
            record.forward:Disconnect()
            if live(record.root)and live(record.parent)then
                for _,child in ipairs(record.proxy:GetChildren())do child.Parent=record.root end
                if record.root.Parent==vault then record.root.Parent=record.parent end
            elseif record.root.Parent==vault then
                record.root:Destroy()
            end
            -- Never discard objects which arrived at a proxy after its original was destroyed.
            if #record.proxy:GetChildren()==0 then record.proxy:Destroy()end
            cache[name]=live(record.root)and record.root or nil
            records[name]=nil;metrics.restores+=1
        end
        if vault and #vault:GetChildren()==0 then vault:Destroy();vault=nil end
    end
    local function park(name)
        if records[name]and live(records[name].root)then return true end
        local root=things()
        local branch=access.GetBranch(name)
        -- Leave another script's relocated folders untouched.
        if not root or not branch or branch.Parent~=root then return false end
        if not vault then
            vault=Instance.new("Folder");vault.Name="DuyDuyRankRuntime";vault.Parent=rs
        end
        local proxy=Instance.new(branch.ClassName);proxy.Name=branch.Name
        local record={root=branch,parent=root,proxy=proxy}
        records[name]=record;cache[name]=branch
        record.forward=proxy.ChildAdded:Connect(function(child)
            -- Finish the engine's original parenting transaction before forwarding.
            task.defer(function()
                if active and enabled and child.Parent==proxy and live(branch)then
                    child.Parent=branch
                    if child.Parent==branch then metrics.forwarded+=1 end
                end
            end)
        end)
        -- No yield between removal and publishing the compatibility path.
        local ok,problem=pcall(function()branch.Parent=vault;proxy.Parent=root end)
        if not ok then
            record.forward:Disconnect();records[name]=nil
            if live(branch)and branch.Parent==vault and live(root)then branch.Parent=root end
            proxy:Destroy()
            metrics.status="move_failed: "..tostring(problem)
            return false
        end
        metrics.moves+=1
        return true
    end
    local function holdsFolder(fn,branch)
        if type(fn)~="function"or not debug or type(debug.getupvalues)~="function"then return false end
        local ok,values=pcall(debug.getupvalues,fn)
        if ok then for _,value in pairs(values)do if value==branch then return true end end end
        return false
    end
    local function findFolderReader(seeds,branch)
        if not debug or type(debug.getupvalues)~="function"then return nil end
        local queue,seen={},{}
        for _,fn in ipairs(seeds)do if type(fn)=="function"then queue[#queue+1]={fn,0}end end
        local index=1
        while index<=#queue and index<=64 do
            local row=queue[index];index+=1
            local fn,depth=row[1],row[2]
            if not seen[fn]then
                seen[fn]=true
                local ok,values=pcall(debug.getupvalues,fn)
                if ok then for _,value in pairs(values)do
                    if value==branch then return fn end
                    if depth<2 and type(value)=="function"and not seen[value]then
                        queue[#queue+1]={value,depth+1}
                    end
                end end
            end
        end
    end
    local function parkOptional()
        optionalConstructors=optionalConstructors or {}
        local client=rs.Library.Client
            -- Require BEFORE moving their folders; new() keeps the exact folder as upvalue.
            for _,name in ipairs({"Orbs","Lootboxes","Pets","PetsHidden"})do
                local branch=access.GetBranch(name)
                if not optionalConstructors[name]and branch and branch.Parent==things()then
                    local ok,module=pcall(function()
                        if name=="Orbs"then return require(client.OrbCmds.Orb)end
                        if name=="Lootboxes"then return require(client.LootboxCmds.LootboxAnimation)end
                        return require(client.CustomPet)
                    end)
                    if ok and type(module)=="table"then
                        optionalConstructors[name]=name=="PetsHidden"and findFolderReader(
                            {module.new,module.BuildModel,module.RefreshVisibility,module.SetVisible},branch)or module.new
                    end
                end
            end
        for name,constructor in pairs(optionalConstructors)do
            local branch=access.GetBranch(name)
            if branch and holdsFolder(constructor,branch)then park(name)end
        end
    end
    function access.SetEnabled(on)
        if not active then return false end
        on=on==true
        wanted=on
        if not on then
            stopWatching()
            enabled=false;restoreBranches();restoreGetter()
            optionalConstructors=nil;metrics.status="idle"
            return true
        end
        watchFolders()
        if enabled and not(records.Breakables and live(records.Breakables.root)
            and records.Breakables.parent==things()and live(records.Breakables.parent))then
            enabled=false;restoreBranches();restoreGetter()
        end
        if not enabled then
            local root=things()
            local branch=access.GetBreakables()
            if not root or not branch or branch.Parent~=root then
                metrics.status="waiting_for_native_folder";return false
            end
            local ok,why=installGetter()
            if not ok then restoreGetter();metrics.status=why or "getter_install_failed";return false end
            enabled=true
            if not park("Breakables")then
                enabled=false;restoreBranches();restoreGetter();return false
            end
        end
        parkOptional()
        metrics.status="dynamic_folders_outside_workspace"
        return true
    end
    function access.IsEnabled()return enabled end
    function access.Metrics()
        local result=table.clone(metrics)
        result.enabled=enabled;result.branches={}
        for name,record in pairs(records)do
            result.branches[name]=live(record.root)and record.root:GetFullName()or "unloaded"
        end
        return result
    end
    function access.Stop()
        if not active then return end
        access.SetEnabled(false);active=false;table.clear(cache)
    end
    return access
end
-- [RANK-SCENE-ACCESS] END

-- ==================== FARM ====================
moduleFactories.farm=function()
local features = {}
local player = game:GetService("Players").LocalPlayer
local playerPet = require(game:GetService("ReplicatedStorage").Library.Client.PlayerPet)
local originalSpeedMultiplier = playerPet.CalculateSpeedMultiplier
local client = game:GetService("ReplicatedStorage").Library.Client
local tele = require(client.TeleportMapCmds)
local instancing = require(client.InstancingCmds)
local worlds = require(client.Parent.Util.WorldsUtil)

local dir = require(client.Parent.Directory)
local net = require(client.Network)
local map = require(client.MapCmds)
local zones = require(client.ZoneCmds)
local orb = require(client.OrbCmds.Orb)
local orbDist = orb.CollectDistance
local jobs = {}
local workerMetrics = {}

-- [FARM-WORKERS] Wall time gồm chờ Network/hàng đợi, không phải CPU riêng.
local function run(key, on, delay, step)
    if jobs[key] then
        task.cancel(jobs[key])
        jobs[key] = nil
    end
    if on then
        jobs[key] = task.defer(function()
            local failures,lastError,nextReport=0,nil,0
            while true do
                if (key=="buy" or key=="petSlot" or key=="eggSlot") and instancing.GetInstanceID()~=nil then
                    task.wait(delay)
                    continue
                end
                local started=os.clock()
                local ok, more
                if key=="petSlot"or key=="eggSlot"then
                    ok,more=pcall(backgroundWork,key,step)
                else ok,more=pcall(step)end
                local elapsed=os.clock()-started
                local metric=workerMetrics[key]
                if not metric then metric={calls=0,seconds=0,maxSeconds=0,failures=0};workerMetrics[key]=metric end
                metric.calls+=1;metric.seconds+=elapsed
                metric.maxSeconds=math.max(metric.maxSeconds,elapsed)
                if not ok then metric.failures+=1 end
                if ok and more == false then break end
                if ok then
                    failures=0;lastError=nil
                    task.wait(type(more)=="number" and more or delay)
                else
                    failures+=1
                    local message=tostring(more)
                    if message~=lastError or os.clock()>=nextReport then
                        warn("[Farm / "..key.."] Retry: "..message)
                        lastError=message;nextReport=os.clock()+30
                    end
                    task.wait(math.min(10,failures))
                end
            end
            jobs[key] = nil
        end)
    end
end

-- Nhân tốc độ di chuyển của pet thuộc người chơi hiện tại.
local function boostedSpeedMultiplier(pet)
    local multiplier = originalSpeedMultiplier(pet)
    return pet.owner == player and multiplier * 100 or multiplier
end
-- Cày / Tốc độ thú cưng vô hạn
features.FarmInfinityPetSpeed = {
    duy = function(enabled)
        playerPet.CalculateSpeedMultiplier = enabled and boostedSpeedMultiplier or originalSpeedMultiplier
    end,
}

-- [FARM-TARGETS] Cache theo zone; giữ đích sống, chỉ phân lại pet rảnh.
local petCmds = require(client.PetCmds)
local breakableFrontend = require(client.BreakableFrontend)
local zoneParentType = require(client.Parent.Types.Breakables).ParentType.Zone
local fastFarmState
local targetPool:any={models={},pending={},connections={},records={},nextScan=0}
local farmMetrics={scans=0,bulkSends=0,taps=0}
local function resetTargetPool()
    for _,connection in ipairs(targetPool.connections) do connection:Disconnect() end
    targetPool={models={},pending={},connections={},records={},nextScan=0}
end
local function removeTarget(model)
    targetPool.models[model]=nil;targetPool.pending[model]=nil;targetPool.records[model]=nil
end
local function includeTarget(model)
    local parentType,parentId=model:GetAttribute("ParentType"),model:GetAttribute("ParentID")
    if parentType==nil or parentId==nil then targetPool.pending[model]=true
    elseif parentType==zoneParentType and parentId==targetPool.zone and not targetPool.models[model] then
        targetPool.models[model]=true
    end
end

local function refreshTargetPool(zone)
    local folder
    if sceneAccess then folder=sceneAccess.GetBreakables()
    else
        local things=workspace:FindFirstChild("__THINGS")
        folder=things and things:FindFirstChild("Breakables")
    end
    if not folder then
        if targetPool.folder then resetTargetPool() end
        return nil
    end
    if targetPool.folder~=folder or targetPool.zone~=zone then
        resetTargetPool();targetPool.folder=folder;targetPool.zone=zone
        targetPool.connections={folder.ChildAdded:Connect(includeTarget),folder.ChildRemoved:Connect(removeTarget)}
    end
    if os.clock()>=targetPool.nextScan then
        targetPool.nextScan=os.clock()+15;farmMetrics.scans+=1
        table.clear(targetPool.models);table.clear(targetPool.pending);table.clear(targetPool.records)
        for _,model in ipairs(folder:GetChildren()) do includeTarget(model) end
    end
    for model in pairs(targetPool.pending) do
        local parentType,parentId=model:GetAttribute("ParentType"),model:GetAttribute("ParentID")
        if model.Parent~=folder or (parentType~=nil and parentId~=nil) then
            targetPool.pending[model]=nil
            if model.Parent==folder then includeTarget(model) end
        end
    end
    return folder
end
local function readTarget(model,folder,zone)
    if model.Parent~=folder then removeTarget(model);return nil end
    if model:GetAttribute("ParentType")~=zoneParentType or model:GetAttribute("ParentID")~=zone then return nil end
    local uid=model:GetAttribute("BreakableUID")
    local data=uid and breakableFrontend.Get(uid)
    if not data or data.health<=0 or data.disableDamage then return nil end
    local owner=data.modifier and data.modifier.Owner
    if owner and owner~=player.Name then return nil end
    return uid,data
end
-- Xếp breaker trong vòng farm hiện tại theo chest và lượng máu.
local function fastFarmTargets(zone,skipSort,buffer)
    local targets=buffer or {}
    table.clear(targets)
    local folder=refreshTargetPool(zone)
    if not folder then return targets end
    for model in pairs(targetPool.models) do
        local uid,data=readTarget(model,folder,zone)
        if not uid then continue end
        local entry=targetPool.records[model]
        if not entry then entry={};targetPool.records[model]=entry end
        entry.uid,entry.health,entry.chest=uid,data.health,data.class=="Chest"
        targets[#targets+1]=entry
    end
    if not skipSort then table.sort(targets, function(a, b)
        if a.chest ~= b.chest then return a.chest end
        if a.health ~= b.health then return a.health < b.health end
        return tostring(a.uid) < tostring(b.uid)
    end) end
    return targets
end
-- Thu hồi pet còn nhắm vào breaker do Fast Farm gán.
local function clearFastFarmTargets(pets, assigned)
    for _, pet in pairs(pets) do
        local uid = pet.euid and assigned[pet.euid]
        if uid and pet:GetTargetType() == "Breakable" and pet:GetTargetValue() == uid then
            pet:ClearTarget()
        end
    end
    table.clear(assigned)
end

-- Gửi cả đội pet theo lô và ưu tiên giữ mục tiêu còn sống.
-- [FARM-ASSIGN] Heap theo số pet đang đánh; hòa thì giữ thứ tự chest/máu/UID.
-- Tái dùng targets làm heap, không tạo bảng cho từng pet.
local function lighterTarget(a,b,counts)
    local left,right=counts[a.uid]or 0,counts[b.uid]or 0
    if left~=right then return left<right end
    return a.assignmentOrder<b.assignmentOrder
end
local function siftTarget(heap,index,counts)
    local size=#heap
    while index*2<=size do
        local child=index*2
        if child<size and lighterTarget(heap[child+1],heap[child],counts)then child+=1 end
        if not lighterTarget(heap[child],heap[index],counts)then break end
        heap[index],heap[child]=heap[child],heap[index]
        index=child
    end
end
local function assignIdlePets(targets,idle,counts,assigned)
    if #idle==0 then return end
    for index,target in ipairs(targets)do target.assignmentOrder=index end
    for index=math.floor(#targets/2),1,-1 do siftTarget(targets,index,counts)end
    for _,id in ipairs(idle)do
        local best=targets[1].uid
        assigned[id]=best
        counts[best]=(counts[best]or 0)+1
        siftTarget(targets,1,counts)
    end
end
local function fastFarmStep(state)
    local zone = map.IsInDottedBox() and map.GetCurrentZone() or nil
    local pets = playerPet.GetByPlayer(player) or {}
    if zone ~= state.zone then
        clearFastFarmTargets(pets, state.assigned)
        for _,buffer in ipairs({state.spareAssigned,state.lastSent,state.eligible,state.counts,state.idle,state.targets})do table.clear(buffer)end
        state.zone = zone
    end
    if not zone then
        if targetPool.folder then resetTargetPool() end
        return
    end

    local now = os.clock()
    if now >= state.nextEquip then
        petCmds.EquipBest()
        state.nextEquip = now + 15
    end

    local targets = fastFarmTargets(zone,true,state.targets)
    if #targets == 0 then
        clearFastFarmTargets(pets, state.assigned)
        return
    end

    local assigned, eligible, counts, idle = state.spareAssigned,state.eligible,state.counts,state.idle
    table.clear(assigned);table.clear(eligible);table.clear(counts);table.clear(idle)
    for _, target in ipairs(targets) do eligible[target.uid] = true end
    for _, pet in pairs(pets) do
        local id = pet.euid
        if id == nil then continue end
        local uid = state.assigned[id]
        if uid and eligible[uid] then
            assigned[id] = uid
            counts[uid] = (counts[uid] or 0) + 1
        else
            table.insert(idle, id)
        end
    end
    -- Chỉ sắp khi pet cần đích mới; giữ nguyên các đích còn sống.
    if #idle>0 then table.sort(targets,function(a,b)
        if a.chest~=b.chest then return a.chest end
        if a.health~=b.health then return a.health<b.health end
        return tostring(a.uid)<tostring(b.uid)
    end) end
    assignIdlePets(targets,idle,counts,assigned)

    if not next(assigned) then
        table.clear(state.assigned)
        return
    end
    local changed, mismatch = false, false
    for id, uid in pairs(assigned) do
        if state.lastSent[id] ~= uid then
            changed = true
            break
        end
    end
    for id in pairs(state.lastSent) do if assigned[id]==nil then changed=true;break end end
    for _,pet in pairs(pets) do
        local uid=pet.euid and assigned[pet.euid]
        if uid and (pet:GetTargetType()~="Breakable" or pet:GetTargetValue()~=uid) then mismatch=true;break end
    end
    if (changed or mismatch) and now >= state.nextSend then
        local payload=table.clone(assigned) -- Không tái dùng payload đã giao Network.
        net.Fire("Breakables_JoinPetBulk", payload)
        state.lastSent=payload
        farmMetrics.bulkSends+=1
        state.nextSend = now + 0.35
    end
    state.spareAssigned,state.assigned = state.assigned,assigned
end

-- Bật Fast Farm từ toggle có sẵn trong tab farm.
features.FarmFastFarm = {
    duy = function(on)
        if on then
            if fastFarmState then return end
            local state = {assigned={},spareAssigned={},lastSent={},eligible={},counts={},idle={},targets={},nextEquip=0,nextSend=0}
            fastFarmState = state
            run("fastFarm", true, 0.3, function() fastFarmStep(state) end)
        elseif fastFarmState then
            run("fastFarm", false)
            local state = fastFarmState
            fastFarmState = nil
            clearFastFarmTargets(playerPet.GetByPlayer(player) or {}, state.assigned)
            resetTargetPool()
        end
    end,
}


-- Flag cũ vẫn hợp lệ cho launcher; không khởi tạo worker hoặc gửi hit người chơi.
features.FarmAutoTap = {
    disabled=true,
    duy=function()end,
}
features.FarmFastFarm.metrics=function()
    local result=table.clone(farmMetrics)
    result.workers={}
    for key,metric in pairs(workerMetrics)do result.workers[key]=table.clone(metric)end
    return result
end


-- Thử mua area kế tiếp mỗi 5 giây.
features.FarmAutoBuyNextArea = {
    duy = function(on)
        run("buy", on, 5, function()
            -- Game lấy khu cao nhất đã mở rồi cộng 1.
            local _, nextZone = zones.GetNextZone()
            if nextZone then
                net.Invoke("Zones_RequestPurchase", nextZone._id)
            end
        end)
    end,
}

-- Mở rộng bán kính nhặt orb khi bật toggle.
features.FarmAutoCollectOrb = {
    duy = function(on)
        -- Dùng luồng nhặt có sẵn của game với bán kính lớn hơn.
        orb.CollectDistance = on and 150 or orbDist
    end,
}

-- Mỗi tính năng có thể yêu cầu dịch chuyển mà không tắt toggle của người dùng.
local function teleportFeature(setEnabled)
    local owners = {}
    local sharedFeatures
    -- Giữ vòng teleport chạy khi còn ít nhất một tính năng yêu cầu.
    local function request(owner, on, shared)
        local previousShared = sharedFeatures
        sharedFeatures = shared or sharedFeatures
        local wasEnabled = next(owners) ~= nil
        owners[owner] = on and true or nil
        local enabled = next(owners) ~= nil
        if enabled ~= wasEnabled or (enabled and sharedFeatures ~= previousShared) then
            setEnabled(enabled, sharedFeatures)
        end
    end
    return {
        duy = function(on, shared) request("farm", on, shared) end,
        request = request,
    }
end

-- [RANK-AREA] Surveyed coordinates/prices; no Workspace model search.
local currency=require(client.CurrencyCmds)
local eggCmds=require(client.EggCmds)
local eggCost=require(client.Parent.Balancing.CalcEggPricePlayer)
local variables=require(client.Parent.Variables)
local save=require(client.Save)
local zoneByNumber={}
for id,definition in pairs(dir.Zones)do
    if areaData[definition.ZoneNumber]then zoneByNumber[definition.ZoneNumber]={id=id,dir=definition}end
end
local environment=getgenv()
local session=type(environment.DuyDuyRankAreaProgress)=="table"and environment.DuyDuyRankAreaProgress or {done={}}
session.done=session.done or {}
session.skipped=session.skipped or {}
environment.DuyDuyRankAreaProgress=session
local navigation={buy=false,area=false,status="idle",nextSend=0}
-- [RANK-SUPPORT] One attempt per gate request, 1.5s later; no active-buff checks.
local supportJobs,toyJobs={},{}
local function stackUID(data,category,id)
    local inventory=data and data.Inventory
    local items=(inventory and inventory[category])or(data and data[category])or {}
    for uid,item in pairs(items)do
        if item.id==id and not item._lk and (item._am or 1)>0 then return uid end
    end
end
local function coinPotionUID(data)
    local items=data and data.Inventory and data.Inventory.Potion or data and data.Potion or {}
    local best,tier
    for uid,item in pairs(items)do
        if item.id=="Coins"and not item._lk and (item._am or 1)>0
            and (not tier or (item.tn or 0)>tier)then best,tier=uid,item.tn or 0 end
    end
    return best
end
local function cancelSupport()
    for ticket in pairs(supportJobs)do pcall(task.cancel,ticket.thread)end
    table.clear(supportJobs)
end
local function scheduleMapSupport()
    local ticket={}
    supportJobs[ticket]=true
    ticket.thread=task.delay(1.5,function()
        if not navigation.buy then supportJobs[ticket]=nil;return end
        local data=save.Get()
        local sprinkler=stackUID(data,"Misc","Breakable Sprinkler")
        local flagId="Coins Flag"
        local flag=stackUID(data,"Misc",flagId)
        if not flag then flagId="Fortune Flag";flag=stackUID(data,"Misc",flagId)end
        local potion=coinPotionUID(data)
        local function attempt(method,...)
            local args=table.pack(...)
            local child={}
            supportJobs[child]=true
            child.thread=task.defer(function()
                if navigation.buy then pcall(method,table.unpack(args,1,args.n))end
                supportJobs[child]=nil
            end)
        end
        if sprinkler then attempt(net.Invoke,"Sprinklers: Consume","Breakable Sprinkler",sprinkler,1)end
        if flag then attempt(net.Invoke,"FlexibleFlags_Consume",flagId,flag,1)end
        if potion then attempt(net.Fire,"Potions: Consume",potion,1)end
        supportJobs[ticket]=nil
    end)
end
features.RankFarmSupport={
    StartToys=function()
        for _,remote in ipairs({"SqueakyToy_Consume","ToyBone_Consume","ToyBall_Consume"})do
            local ticket={}
            toyJobs[ticket]=true
            ticket.thread=task.defer(function()
                pcall(net.Invoke,remote,1)
                toyJobs[ticket]=nil
            end)
        end
    end,
    Stop=function()
        cancelSupport()
        for ticket in pairs(toyJobs)do pcall(task.cancel,ticket.thread)end
        table.clear(toyJobs)
    end,
}
-- [RANK-SUPPORT] END

local function validNumber(n)return type(n)=="number"and n==n and math.abs(n)<math.huge end
local function petAmount(data)
    local inventory=data and data.Inventory and data.Inventory.Pet
    if type(inventory)~="table"then return nil end
    local amount=0
    for _,item in pairs(inventory)do amount+=item._am or 1 end
    return amount
end
local function getTargetArea(world)
    local best
    for n,z in pairs(zoneByNumber)do
        if z.dir.WorldNumber==world and zones.Owns(z.id)and(not best or n>best)then best=n end
    end
    return best
end
local function flightBusy()
    return variables.IsUsingCannon or variables.IsRebirthing or variables.IsTeleportingWorld2
        or variables.IsTeleportingWorld3 or variables.IsTeleportingWorld4
end
local function goToArea(n,hatch)
    local z=zoneByNumber[n]
    if not z or worlds.GetWorldNumber()~=z.dir.WorldNumber or instancing.GetInstanceID()~=nil
        or flightBusy()then return false end
    local character=player.Character
    local root=character and character:FindFirstChild("HumanoidRootPart")
    if not root then return false end
    if navigation.arrival then
        local arrival=navigation.arrival
        if os.clock()>arrival.untilAt then
            navigation.arrival=nil
            navigation.status="teleport_timeout"
            navigation.nextNative=os.clock()+5
            return false
        end
        if map.GetCurrentZone()~=arrival.id or root.AssemblyLinearVelocity.Magnitude>=8 then
            arrival.stableAt=nil;return false
        end
        arrival.stableAt=arrival.stableAt or os.clock()
        if os.clock()-arrival.stableAt<0.4 then return false end
        navigation.arrival=nil
    end
    local row=areaData[n]
    local point=hatch and (row.coords[2]or row.coords[1])or row.coords[1]
    local position=Vector3.new(point[1],point[2],point[3])
    local key=n..(hatch and ":hatch"or ":farm")
    if navigation.positionKey~=key then navigation.positionKey=key;navigation.positionAt=os.clock()end
    local close=(root.Position-position).Magnitude<=4
    if not close then
        character:PivotTo(CFrame.new(position))
        root.AssemblyLinearVelocity=Vector3.zero
        if hatch or os.clock()-navigation.positionAt<1 then return false end
    end
    if close and (hatch or (map.GetCurrentZone()==z.id and map.IsInDottedBox()))then return true end
    -- Coordinates exist but the destination is not loaded: ask the game once, wait for landing.
    if os.clock()-(navigation.positionAt or os.clock())<1 then return false end
    if os.clock()<(navigation.nextNative or 0)then return false end
    if map.GetCurrentZone()==z.id then
        -- Native TeleportZones rejects "already here"; retry the recorded point after backoff.
        navigation.nextNative=os.clock()+3
        character:PivotTo(CFrame.new(position));return false
    end
    navigation.nextNative=os.clock()+10
    navigation.arrival={id=z.id,untilAt=os.clock()+30}
    local ok,accepted,message=pcall(tele.TeleportZones,z.id)
    if not navigation.buy and not navigation.area then return false end
    if not ok or accepted==false then
        navigation.arrival=nil
        navigation.status=tostring(ok and message or accepted)
    end
    return false
end
local function hatchReceived(pending,data)
    local amount=petAmount(data)
    return (validNumber(amount)and validNumber(pending.pets)and amount-pending.pets>=pending.count)
        or (validNumber(data.EggsHatched)and validNumber(pending.hatched)
            and data.EggsHatched-pending.hatched>=pending.count)
end
local function progressStep()
    if not navigation.buy or instancing.GetInstanceID()~=nil or flightBusy()then return 0.5 end
    local data=save.Get()
    local world=worlds.GetWorldNumber()
    if not data or not world then return 1 end
    local rebirth=data.Rebirths or 0
    if session.rebirth~=rebirth then
        session.rebirth=rebirth;cancelSupport();session.done={};session.skipped={};session.pending=nil;session.purchase=nil
        navigation.arrival=nil;navigation.nextNative=nil
    end
    if session.pending then
        local pending=session.pending
        if hatchReceived(pending,data)then
            session.done[pending.zone]=true;session.pending=nil;navigation.hatchZone=nil
        elseif os.clock()-pending.at>30 then
            goToArea(pending.zone,false)
            navigation.status="hatch_unconfirmed_zone_"..pending.zone
            if not pending.warned then
                pending.warned=true
                warn("[Rank / Open map] Zone "..pending.zone..": hatch chưa được xác nhận; tiếp tục farm, không mua lặp.")
            end
            return 2 -- Never buy the same batch again when its result is unknown.
        else navigation.status="waiting_pet_receipt";return 0.25 end
    end
    if session.purchase then
        local pending=session.purchase
        if zones.Owns(pending.id)then
            session.purchase=nil;navigation.nextSend=0
            return 0.25
        elseif os.clock()<pending.untilAt then return 0.5
        else session.purchase=nil;navigation.nextSend=os.clock()+3 end
    end
    -- Pet receipt, not visual completion, releases farm/gate progression.
    local n=getTargetArea(world)
    if not n then return 1 end
    -- World travel owns movement if a higher world is already available.
    for other,z in pairs(zoneByNumber)do
        if z.dir.WorldNumber>world and zones.Owns(z.id)then return 1 end
    end
    -- End of progression: rank quests own positions from here.
    if n>=279 then navigation.status="rank_quests";return 3 end
    local row=areaData[n]
    navigation.zone=n
    if navigation.hatchZone~=n or row.noEgg or session.done[n]or session.skipped[n]then
        navigation.hatchZone=nil
        if not goToArea(n,false)then navigation.status="moving_to_farm";return 0.25 end
    end
    if not row.noEgg and not session.done[n]and not session.skipped[n]then
        local egg=dir.Eggs[row.eggId]
        assert(egg,"Unknown surveyed egg "..tostring(row.eggId))
        if not eggCmds.IsEggAvailable(row.eggId)then
            -- The survey account owned later zones; a nearby egg may unlock one zone later.
            session.skipped[n]="egg_not_available";navigation.hatchZone=nil
            navigation.status="egg_not_available_yet";return 0.5
        end
        local count=eggCmds.GetMaxHatch(egg)
        assert(validNumber(count)and count>=1,"Cannot read maximum hatch")
        local unitPrice=row.eggPrice
        -- Use current client modifiers if Golden/Charged/mastery pricing changed after the survey.
        local ok,currentPrice=pcall(eggCost,egg)
        if ok and validNumber(currentPrice)and currentPrice>0 then unitPrice=currentPrice end
        assert(validNumber(unitPrice)and unitPrice>0,"Invalid surveyed egg price")
        if currency.Get(row.eggCurrency)<unitPrice*count then
            navigation.hatchZone=nil
            goToArea(n,false)
            navigation.status="farming_for_max_hatch";return 0.5
        end
        navigation.hatchZone=n
        if not goToArea(n,true)then navigation.status="moving_to_egg";return 0.25 end
        if not eggCmds.IsUnlocked(row.eggId)then
            if os.clock()<(navigation.nextUnlock or 0)then return 0.5 end
            if not navigation.buy or flightBusy()then return 0.5 end
            navigation.nextUnlock=os.clock()+5
            local ok,accepted,message=pcall(eggCmds.RequestUnlock,row.eggId)
            navigation.status=ok and accepted and "waiting_egg_unlock"or tostring(message or accepted or "unlock_rejected")
            return 0.5
        end
        if os.clock()<(session.hatchReadyAt or 0)then return 0.25 end
        -- Off/rebirth/world may change while a dependency yields.
        if not navigation.buy or worlds.GetWorldNumber()~=world or (save.Get().Rebirths or 0)~=rebirth then return 0.5 end
        local pending={zone=n,count=count,pets=petAmount(data),hatched=data.EggsHatched,at=os.clock()}
        session.pending=pending
        session.hatchReadyAt=os.clock()+math.max(0,eggCmds.ComputeDebounce())
        local callOK,accepted,message=pcall(eggCmds.RequestPurchase,row.eggId,count)
        if callOK and accepted==false then
            session.pending=nil;navigation.hatchZone=nil;navigation.status=tostring(message or "hatch_rejected")
            -- Failure backoff, then return to farm on the next step.
            session.hatchReadyAt=os.clock()+3
        elseif not callOK or accepted~=true then
            navigation.status="waiting_unknown_hatch_result"
        end
        return 0.25
    end
    -- row.price belongs to the DESTINATION zone, not the one currently being farmed.
    local nextZone=zoneByNumber[n+1]
    if not nextZone or nextZone.dir.WorldNumber~=world then
        navigation.status="waiting_world_or_rebirth";return 1
    end
    local nextRow=areaData[n+1]
    if os.clock()<navigation.nextSend then return 0.5 end
    if currency.Get(nextRow.currency)<nextRow.price then navigation.status="farming_for_gate";return 0.5 end
    if not navigation.buy or worlds.GetWorldNumber()~=world or zones.Owns(nextZone.id)then return 0.5 end
    session.purchase={id=nextZone.id,untilAt=os.clock()+12}
    navigation.nextSend=os.clock()+3
    scheduleMapSupport()
    local ok,accepted,message=pcall(net.Invoke,"Zones_RequestPurchase",nextZone.id)
    if ok and accepted==false then
        session.purchase=nil;navigation.nextSend=os.clock()+5
        navigation.status=tostring(message or "gate_rejected")
    else navigation.status="waiting_zone_unlock"end
    return 0.5
end

features.FarmTeleToBestArea = teleportFeature(function(on)
    navigation.area=on==true
    run("area",on,0.5,function()
        if navigation.buy then return end
        local world=worlds.GetWorldNumber()
        local n=world and getTargetArea(world)
        if n then goToArea(n,false)end
    end)
end)

features.FarmTeleToBestWorld = teleportFeature(function(on)
    run("world",on,2,function()
        if flightBusy()or instancing.GetInstanceID()~=nil then return end
        local world=worlds.GetWorldNumber()
        if not world then return end
        if navigation.worldPending then
            if navigation.worldPending.world==world then navigation.worldPending=nil
            elseif os.clock()<navigation.worldPending.untilAt then return 1
            else navigation.worldPending=nil end
        end
        for id=4,world+1,-1 do
            if tele.CanTeleportToWorldRaw(id)then
                navigation.worldPending={world=id,untilAt=os.clock()+30}
                navigation.arrival=nil
                net.Invoke("World"..id.."Teleport")
                return 1
            end
        end
    end)
end)

features.FarmAutoBuyNextArea = {
    duy=function(on)
        navigation.buy=on==true
        if not navigation.buy then navigation.arrival=nil;navigation.hatchZone=nil;cancelSupport()end
        run("buy",on,0.25,progressStep)
    end,
    status=function()return navigation.status,navigation.zone end,
}
-- [RANK-AREA] END

-- Chỉ mua slot kế tiếp được rank cho phép; không quét remote ID 1..99 mãi.
local function updSlot(key, on, remote)
    local slotSave=require(client.Save)
    local slotRanks=require(client.RankCmds)
    local slotBundles=require(client.Parent.Util.EggSlotBundles)
    local slotBalance=require(client.Parent.Balancing)
    local slotCurrency=require(client.CurrencyCmds)
    local lastId,nextRetry=nil,0
    run(key, on, 0.5, function()
        local data=slotSave.Get()
        if not data then return 3 end
        local id,cost
        if key=="petSlot" then
            local purchased=data.PetSlotsPurchased
            if type(purchased)~="number" then return 3 end
            id=purchased+1
            if id>slotRanks.GetMaxPurchasableEquipSlots() then return 5 end
            cost=slotBalance.CalcPetSlotPrice(id)
        else
            local purchased=data.EggSlotsPurchased
            if type(purchased)~="number" then return 3 end
            for _,bundle in pairs(slotBundles.All()) do
                if bundle.Start==purchased+1 then
                    id=bundle.End;cost=0
                    for number=bundle.Start,bundle.End do cost+=slotBalance.CalcEggSlotPrice(number) end
                    break
                end
            end
            if not id or id>slotRanks.GetMaxPurchasableEggSlots() then return 5 end
        end
        if not slotCurrency.CanAfford("Diamonds",cost) then return 3 end
        if id==lastId and os.clock()<nextRetry then return end
        -- Chờ Save xác nhận; timeout trước khi thử lại kết quả chưa rõ.
        lastId,nextRetry=id,os.clock()+10
        net.Invoke(remote,id)
    end)
end

features.FarmAutoPetSlot = {
    duy = function(on)
        updSlot("petSlot", on, "EquipSlotsMachine_RequestPurchase")
    end,
}

features.FarmAutoEggSlot = {
    duy = function(on)
        updSlot("eggSlot", on, "EggHatchSlotsMachine_RequestPurchase")
    end,
}

return features

end

-- ==================== AUTOMATIC ====================
moduleFactories.automatic=function()
local features = {}

local lib = game:GetService("ReplicatedStorage").Library
local net = require(lib.Client.Network)
local save = require(lib.Client.Save)
local dir = require(lib.Directory)
local job
-- Khai báo ID quà theo thứ tự Auto Open xử lý.
local giftOrder = {
    "Gift Bag","Large Gift Bag","Mini Chest","Enchant Bundle","Large Enchant Bundle","Potion Bundle","Large Potion Bundle","Toy Bundle",
    "Flag Bundle",
    "Fruit Bundle",
    "Rainbow Mini Chest",
    "",
    "",
    
}

-- Điền ID tên enchant tại đây, mỗi dòng một ID đúng như trong game.
local enchantOrder = {
    "Tap Power","Criticals","Treasure Hunter","Strong Pets","Lucky Eggs","Coins","Diamonds","Magnet","Walkspeed","Chest Breaker","Large Taps","Tap Teamwork","Swift Taps","Explosive","Shiny Supercharge","Shiny Hunter","Angelic",
    "Demonic","Corruption","Fruity","Boss Chest Mimic",
    "Chest Mimic",
    "Lucky Block",
    "Fireworks",
    "Party Time",
    "Magic Orb",
    "Fortune",
    "Huge Hunter",
    "Super Lightning",
    "Happy Pets",
    "Massive Comet",
    "Boss Lucky Block",
    "Super Magnet",
    "Super Treasure Hunter",
    "Lucky Block Breaker",
    
}

local resolveCatalog
local enchantRules = {}
local giftByName = {}
local selectedGifts = {}
local openingGifts = false
local giftJob

-- [FIXED-GIFTS] Fixed IDs; no Workspace or inventory quantity polling.
local FREE_GIFT_INTERVAL=5
local GIFT_OPEN_INTERVAL=2
local freeGiftIDs={}
for _,gift in pairs(dir.FreeGifts)do freeGiftIDs[#freeGiftIDs+1]=gift.Id end
table.sort(freeGiftIDs,function(a,b)return tostring(a)<tostring(b)end)
local selectedGiftIDs={}
features.AutoClaimFreeGift={
    duy=function(on)
        if job then task.cancel(job);job=nil end
        if not on then return end
        job=task.defer(function()
            local cursor=1
            while true do
                if #freeGiftIDs>0 then
                    pcall(backgroundWork,"freeGift",net.Invoke,"Redeem Free Gift",freeGiftIDs[cursor])
                    cursor=cursor%#freeGiftIDs+1
                end
                task.wait(FREE_GIFT_INTERVAL)
            end
        end)
    end,
}
local function openSelectedGifts()
    local cursor=1
    while openingGifts do
        local count=#selectedGiftIDs
        if count>0 then
            if cursor>count then cursor=1 end
            pcall(backgroundWork,"openGift",net.Invoke,"GiftBag_Open",selectedGiftIDs[cursor],1)
            cursor=cursor%count+1
        end
        task.wait(GIFT_OPEN_INTERVAL)
    end
end
-- [FIXED-GIFTS] END

features.AutoOpenGifts = {
    configureCatalog = function(values, resolve)
        local entries, labels, byName = resolve(dir, "Misc", values)
        for _, entry in ipairs(entries) do
            assert(not entry.tier, "GiftBag_Open nhận ID quà, không chọn được tier; dùng đúng ID quà riêng")
        end
        giftOrder, giftByName = labels, byName
    end,
    getOptions = function() return table.clone(giftOrder) end,
    setSelection = function(values)
        selectedGifts = {};selectedGiftIDs={}
        for _,name in ipairs(values or {})do
            local id=giftByName[name]and giftByName[name].id or name
            if id~=""and not selectedGifts[id]then
                selectedGifts[id]=true;selectedGiftIDs[#selectedGiftIDs+1]=id
            end
        end
    end,
    duy = function(on)
        openingGifts=on==true
        if giftJob then pcall(task.cancel,giftJob);giftJob=nil end
        if openingGifts then giftJob=task.defer(openSelectedGifts)end
    end,
}

-- [AUTO-ENCHANT] Giữ thứ tự và số bản sao; lắp xong nghỉ trước khi quét lại.
local enchantItems = require(lib.Items.EnchantItem)
local enchantCmds = require(lib.Client.EnchantCmds)
-- Giữ danh sách sách theo thứ tự Add.
local enchantWanted = {}
local enchantRevision = 0
local appliedEnchantRevision
local enchantJob

-- Đọc UID đang trang bị ở một slot enchant.
local function equippedAt(data, slot)
    local equipped = data.EquippedEnchants or {}
    return equipped[tostring(slot)] or equipped[slot]
end

-- Liệt kê slot enchant đã mở theo thứ tự equip.
local function enchantSlots(data)
    local slots = {}
    for slot = 1, enchantCmds.GetMaxEquippedEnchants() do slots[#slots + 1] = slot end
    for slot = 7, 6 + (data.MaxPaidEnchantsEquipped or 0) do slots[#slots + 1] = slot end
    return slots
end

-- Xếp các stack enchant trong kho từ cấp cao xuống thấp.
local function enchantCandidates()
    local items = {}
    for uid, item in pairs(enchantItems:All()) do
        items[#items + 1] = {
            uid = uid, name = item:GetId(), tier = item:GetTier(), amount = item:GetAmount(),
        }
    end
    table.sort(items, function(a, b)
        if a.tier == b.tier then return a.uid < b.uid end
        return a.tier > b.tier
    end)
    return items
end

-- Chọn từ cấp cao xuống thấp, trừ số bản sao đã dành cho các mục trước.
-- Hết sách hoặc mọi cấp đều bị từ chối: bỏ qua mục đó, tiếp tục mục kế.
local function enchantPlan(items, slots, rejected)
    local plan, used = {}, {}
    for index, name in ipairs(enchantWanted) do
        if #plan >= #slots then break end
        for _, item in ipairs(items) do
            if item.name == (enchantRules[name] and enchantRules[name].id or name)
                and (not enchantRules[name] or not enchantRules[name].tier or item.tier == enchantRules[name].tier)
                and not rejected[index .. ":" .. item.uid]
                and (used[item.uid] or 0) < item.amount then
                plan[#plan + 1] = {uid = item.uid, index = index}
                used[item.uid] = (used[item.uid] or 0) + 1
                break
            end
        end
    end
    return plan
end

features.AutoEquipEnchant = {
    configureCatalog = function(values, resolve)
        local _, labels, byName = resolve(dir, "Enchant", values)
        enchantOrder, enchantRules, resolveCatalog = labels, byName, resolve
    end,
    getNames = function() return table.clone(enchantOrder) end,
    getList = function() return table.clone(enchantWanted) end,
    add = function(name)
        if resolveCatalog then
            local entries = resolveCatalog(dir, "Enchant", {name})
            local entry = entries[1]
            enchantRules[entry.name] = entry
            name = entry.name
        elseif not table.find(enchantOrder, name) then return false end
        enchantWanted[#enchantWanted + 1] = name
        enchantRevision += 1
        return true
    end,
    clear = function()
        table.clear(enchantWanted)
        enchantRevision += 1
    end,
    duy = function(on)
        if enchantJob then task.cancel(enchantJob); enchantJob = nil end
        if not on then return end
        local rejected, pending = {}, nil
        local revision = enchantRevision
        local rebuild = appliedEnchantRevision ~= nil and appliedEnchantRevision ~= revision
        local rank
        local lastError
        local cachedCandidates,nextCandidates,candidateRevision=nil,0,nil
        local nextReview=0

        -- Đồng bộ bộ enchant đang đeo với danh sách yêu cầu.
        local function step()
            local data = save.Get()
            if not data then return end
            -- Mỗi request chờ data xác nhận tối đa 3s trước khi thao tác tiếp.
            if pending then
                local actual = equippedAt(data, pending.slot)
                local done = pending.clear and actual == nil or not pending.clear and actual == pending.uid
                if not done and os.clock() < pending.deadline then return end
                if not done and not pending.clear and pending.revision == enchantRevision then
                    rejected[pending.index .. ":" .. pending.uid] = true
                end
                pending = nil
            end
            if revision ~= enchantRevision then
                revision = enchantRevision
                nextReview=0;nextCandidates=0
                rebuild = true
                table.clear(rejected)
            end
            if rank ~= data.Rank then
                rank = data.Rank
                nextReview=0
                table.clear(rejected)
                nextCandidates=0
            end
            -- Clear button reset danh sách yêu cầu; danh sách rỗng thì dừng equip.
            if #enchantWanted == 0 then return 5 end
            if os.clock()<nextReview then return 5 end
            local slots = enchantSlots(data)
            if not cachedCandidates or os.clock()>=nextCandidates or candidateRevision~=enchantRevision then
                cachedCandidates=enchantCandidates()
                nextCandidates=os.clock()+3;candidateRevision=enchantRevision
            end
            local plan = enchantPlan(cachedCandidates, slots, rejected)
            if #plan == 0 then
                nextReview=os.clock()+30;cachedCandidates=nil;table.clear(rejected)
                return 5
            end

            -- Gửi một thao tác slot và đánh dấu đang chờ xác nhận.
            local function send(clear, slot, entry)
                if clear then net.Fire("Enchants_ClearSlot", slot)
                else net.Fire("Enchants_Equip", entry.uid) end
                pending = {
                    clear = clear, slot = slot, uid = entry and entry.uid,
                    index = entry and entry.index, revision = revision, deadline = os.clock() + 3,
                }
            end

            -- Đổi danh sách thì tháo từng ô trước khi gắn lại theo thứ tự mới.
            -- Mở thêm slot không đổi revision, nên giữ nguyên các ô đã đúng.
            -- Tháo lần lượt các ô khi danh sách yêu cầu thay đổi.
            if rebuild then
                for _, slot in ipairs(slots) do
                    if equippedAt(data, slot) then
                        send(true, slot)
                        return
                    end
                end
                rebuild = false
            end
            appliedEnchantRevision = revision

            -- Game tự lấp ô trống đầu tiên. Xử lý từ trái sang phải để giữ
            -- đúng thứ tự Add và tránh tháo lại các quyển đã gắn đúng ô.
            for index, slot in ipairs(slots) do
                local entry = plan[index]
                local actual = equippedAt(data, slot)
                if actual ~= (entry and entry.uid) then
                    if actual then
                        send(true, slot)
                    elseif entry then
                        send(false, slot, entry)
                    end
                    return
                end
            end
            -- Đã khớp bộ sách: nghỉ một phút, trả bộ nhớ danh sách kho.
            nextReview=os.clock()+60
            cachedCandidates=nil;table.clear(rejected)
            return 5
        end

        enchantJob = task.defer(function()
            while true do
                local ok, err = pcall(backgroundWork,"equipEnchant",step)
                if not ok and tostring(err) ~= lastError then
                    lastError = tostring(err)
                    warn("[Auto Enchant] " .. lastError)
                elseif ok then lastError = nil end
                task.wait(ok and type(err)=="number" and err or 1)
            end
        end)
    end,
}

return features

end

-- ==================== MAIL ====================
moduleFactories.mail=function()
local features = {}

local lib = game:GetService("ReplicatedStorage").Library
local net = require(lib.Client.Network)
local save = require(lib.Client.Save)
local items = require(lib.Items)
local constants = require(lib.Balancing.Constants)
local mailbox = require(lib.Types.Mailbox)
local flags = require(lib.Client.FFlags)
local player = game:GetService("Players").LocalPlayer
local mailJob

-- Tự nhận toàn bộ thư; khi server báo cooldown thì đợi 30 giây.
features.MailAutoClaim = {
    duy = function(on)
        if mailJob then
            task.cancel(mailJob)
            mailJob = nil
        end
        if not on then return end

        mailJob = task.defer(function()
            while true do
                local ok, result, message = pcall(backgroundWork,"claimMail",net.Invoke,"Mailbox: Claim All")
                local responseText = string.lower(tostring(message or result or ""))
                local cooldown = responseText:find("wait") and responseText:find("second")
                task.wait(cooldown and 30 or 5)
            end
        end)
    end,
}

-- Auto Gift / Mỗi dòng là một món, có thể gửi qua nhiều stack cùng tên.
-- Sửa Class và ID nội bộ của món tại đây. Thứ tự ID trong mỗi nhóm là thứ tự dropdown.
local giftCatalog = {
    Currency = { "Diamonds" },
    Pet = { "Stingray" },
    Consumable = { "Patch Coin Boost II", "Pumpkin Damage Boost II", "Island Luck Boost II" },
}

-- Ghép tên boost cấp II với ID gốc và cấp trong inventory.
local configuredItems
local resolveConfigured
local directory = require(lib.Directory)
local tierTwoBoostIds = {
    ["Patch Coin Boost II"] = "Patch Coin Boost",
    ["Pumpkin Damage Boost II"] = "Pumpkin Damage Boost",
    ["Island Luck Boost II"] = "Island Luck Boost",
}

-- Giữ các dòng Auto Gift theo thứ tự Add Item.
local rules = {}
local recipient = ""
local giftEnabled = false
local giftJob
local giftRevision = 0
-- Quy đổi hậu tố k, m, b và t sang hệ số.
local suffixes = { [""] = 1, k = 1e3, m = 1e6, b = 1e9, t = 1e12 }

-- Đổi Amount hoặc Keep thành số nguyên hợp lệ.
local function parseAmount(text)
    local number, suffix = tostring(text or ""):lower():gsub(",", ""):match("^%s*(%d+%.?%d*)%s*([kmbt]?)%s*$")
    if not number then return nil end
    local amount = tonumber(number) * suffixes[suffix]
    if amount > 2^53 - 1 or amount % 1 ~= 0 then return nil end
    return amount
end

-- Kiểm tra stack có đủ điều kiện gửi qua mail.
local function canGiftItem(class, entry)
    if entry._lk then return false end
    local ok, tradable = pcall(function()
        return items.From(class, table.clone(entry)):IsTradable()
    end)
    return ok and tradable
end

-- Lấy kho hiện tại từ Save của client.
local function giftInventory()
    local data = save.Get()
    return data and data.Inventory or {}, data
end

-- Tính phí gửi thư theo dữ liệu mailbox của game.
local function mailFee(data)
    local multiplier = flags.Get(flags.Keys.DiamondSink_MailboxFee_Mult)
    if type(multiplier) ~= "number" or multiplier <= 0 then multiplier = 1 end
    local base = math.floor(constants.MailboxDiamondCost * multiplier)
    if not data.MailboxResetTime or data.MailboxResetTime < workspace:GetServerTimeNow()
        or (data.Gamepasses and data.Gamepasses.VIP) or player:GetAttribute("Partner") then
        return base
    end
    return math.min(math.floor(base * mailbox.DiamondCostGrowthRate^(data.MailboxSendsSinceReset or 0)),
        math.floor(mailbox.DiamondCostCap * multiplier))
end

-- Đếm Diamonds có thể dùng để kiểm tra phí.
local function countDiamonds(inventory)
    local count = 0
    for _, entry in pairs(inventory.Currency or {}) do
        if entry.id == "Diamonds" then count += entry._am or 1 end
    end
    return count
end

-- Tìm số lượng và stack lớn nhất theo đúng Class và Item ID.
local function findGiftStock(inventory, rule)
    local stock, largestUid, largest = 0, nil, 0
    for uid, entry in pairs(inventory[rule.class] or {}) do
        if entry.id == rule.id and (not rule.tier or (entry.tn or 1) == rule.tier) and canGiftItem(rule.class, entry) then
            local amount = entry._am or 1
            stock += amount
            if amount > largest then largestUid, largest = uid, amount end
        end
    end
    return stock, largestUid, largest
end

-- Gửi đúng Amount trong một thư khi stack và phần Keep đều đủ.
local function sendRule(rule, revision)
    local inventory, data = giftInventory()
    if not data then return end
    local stock, uid, stack = findGiftStock(inventory, rule)
    local quantity = rule.amount
    if not uid or stack < quantity then return end
    local fee = mailFee(data)
    if countDiamonds(inventory) < fee then return end
    local isDiamonds = rule.class == "Currency" and rule.id == "Diamonds"
    local available = stock - rule.keep - (isDiamonds and fee or 0)
    if available < quantity or not giftEnabled or revision ~= giftRevision then return end

    -- Chờ trước khi đọc lại kho nếu server báo gửi lỗi.
    local ok, accepted = pcall(net.Invoke, "EF_Relay", recipient, "", rule.class, uid, quantity)
    if not ok or not accepted then
        task.wait(5)
        return
    end

    -- Đợi kho xác nhận trừ stack trước khi gửi thư kế tiếp.
    repeat
        task.wait(0.25)
        local live, liveData = giftInventory()
        local entry = live[rule.class] and live[rule.class][uid]
        if liveData and (not entry or (entry._am or 1) < stack) then break end
    until not giftEnabled or revision ~= giftRevision
end

-- Duyệt lần lượt các quy tắc gửi quà khi Auto Gift đang bật.
local function autoGift()
    while giftEnabled do
        local revision = giftRevision
        if recipient ~= "" and recipient:lower() ~= player.Name:lower() then
            for _, rule in ipairs(rules) do
                if not giftEnabled or revision ~= giftRevision then break end
                sendRule(rule, revision)
            end
        end
        task.wait(2)
    end
    giftJob = nil
end

features.MailAutoGift = {
    configureCatalog = function(values, resolve)
        assert(type(values) == "table", "lists.mail phải là bảng Class -> danh sách")
        local catalog, resolved = {}, {}
        for class, names in pairs(values) do
            assert(items.Types[class], "Mail Class không hợp lệ: " .. tostring(class))
            local _, labels, byName = resolve(directory, class, names)
            catalog[class], resolved[class] = labels, byName
        end
        giftCatalog, configuredItems, resolveConfigured = catalog, resolved, resolve
    end,
    getFee = mailFee,
    setRecipient = function(value)
        local name = value:match("^%s*(.-)%s*$")
        if recipient ~= name then recipient = name; giftRevision += 1 end
    end,
    -- Liệt kê Class từ bảng giftCatalog.
    getClasses = function()
        local classes = {}
        for class in pairs(giftCatalog) do classes[#classes + 1] = class end
        table.sort(classes)
        return classes
    end,
    -- Lấy riêng các Item ID của Class đã chọn.
    getNames = function(class)
        return table.clone(giftCatalog[class] or {})
    end,
    add = function(class, name, amountText, keepText)
        local ids = giftCatalog[class]
        local selected
        if configuredItems and ids and name then
            local ok, entries = pcall(resolveConfigured, directory, class, {name})
            if not ok then return false, tostring(entries) end
            selected = entries[1]
            name = selected.name
        end
        if not ids or not name or (not selected and not table.find(ids, name)) then
            return false, "Chọn Item Class và Item ID trong cùng nhóm"
        end
        local amount, keep = parseAmount(amountText), parseAmount(keepText)
        if not amount or amount <= 0 or keep == nil then
            return false, "Amount phải lớn hơn 0 và Keep từ 0 trở lên"
        end
        local boostId = not configuredItems and class == "Consumable" and tierTwoBoostIds[name]
        rules[#rules + 1] = {
            class = class,
            name = name,
            id = selected and selected.id or boostId or name,
            tier = selected and selected.tier or (boostId and 2 or nil),
            amount = amount,
            keep = keep,
        }
        giftRevision += 1
        return true
    end,
    -- Xóa quy tắc Auto Gift được thêm gần nhất.
    removeLast = function()
        if #rules > 0 then table.remove(rules); giftRevision += 1 end
    end,
    getList = function() return table.clone(rules) end,
    duy = function(enabled)
        if giftEnabled ~= enabled then giftRevision += 1 end
        giftEnabled = enabled
        if enabled and not giftJob then giftJob = task.defer(autoGift) end
    end,
}

return features

end

-- ==================== WEBHOOK ====================
moduleFactories.webhook=function()
local features = {}
local library = game:GetService("ReplicatedStorage").Library
local http = game:GetService("HttpService")
local player = game:GetService("Players").LocalPlayer
local save = require(library.Client.Save)
local inventoryCmds = require(library.Client.InventoryCmds)
local petItem = require(library.Items.PetItem)
local exist = require(library.Client.GlobalExistCmds)
local rap = require(library.Client.RAPCmds)

-- Khai báo các loại pet có thể chọn để nhận thông báo.
local eventOptions = { "Huge", "Titanic", "Gargantuan" }
local selected = {}
local webhookUrl = ""
local watchJob
-- Giữ URL ảnh đã tra theo ID asset Roblox.
local thumbnails = {}

-- Phân loại pet theo cờ Huge, Titanic hoặc Gargantuan.
local function petCategory(item)
    if item:IsGargantuan() then return "Gargantuan" end
    if item:IsTitanic() then return "Titanic" end
    if item:IsHuge() then return "Huge" end
end

-- So sánh theo ID và biến thể để việc gộp stack hoặc đổi UID không tạo báo giả.
local function readPets()
    local data = save.Get()
    if not data or type(data.Inventory) ~= "table" then return nil end
    local container = inventoryCmds.Container()
    if not container then return nil end
    local inventory = petItem:All()
    local snapshot = {}
    for _, item in pairs(inventory) do
        local category = petCategory(item)
        if category then
            local id = item:GetId()
            local petType = item:GetType()
            local shiny = item:IsShiny()
            local key = id .. ":" .. petType .. ":" .. tostring(shiny)
            local record = snapshot[key]
            if not record then
                record = { id = id, petType = petType, shiny = shiny, category = category, amount = 0 }
                snapshot[key] = record
            end
            record.amount += item:GetAmount()
        end
    end
    return snapshot, container
end

-- Định dạng số Exist và RAP có dấu phân cách hàng nghìn.
local function formatNumber(value)
    if type(value) ~= "number" then return "Chưa có dữ liệu" end
    local digits = string.format("%.0f", value)
    return (digits:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

-- Đổi ID asset của pet sang URL ảnh dùng trong Discord.
local function thumbnailUrl(icon)
    local id = type(icon) == "string" and icon:match("^rbxassetid://(%d+)$")
    if not id then return nil end
    if thumbnails[id] then return thumbnails[id] end
    local ok, result = pcall(function()
        local source = game:HttpGet("https://thumbnails.roblox.com/v1/assets?assetIds=" .. id
            .. "&size=150x150&format=Png&isCircular=false")
        local row = http:JSONDecode(source).data[1]
        return row and row.state == "Completed" and row.imageUrl or nil
    end)
    if ok and type(result) == "string" and result:match("^https://") then
        thumbnails[id] = result
        return result
    end
end

-- Dựng embed thông báo pet với dữ liệu theo biến thể.
local function buildDropPayload(record)
    local item = petItem(record.id):SetType(record.petType):SetShiny(record.shiny)
    local embed = {
        title = record.category:upper() .. " DROP",
        description = ("**Name Pet: %s**\n**Exist: %s**\n**Rap: %s**\n**Account:**\n||%s||"):format(
            item:GetName(), formatNumber(exist.Get(item)), formatNumber(rap.Get(item)), player.Name),
        color = 16769288,
    }
    local image = thumbnailUrl(item:GetIcon())
    if image then embed.thumbnail = { url = image } end
    return { embeds = { embed }, allowed_mentions = { parse = {} } }
end

-- Gửi payload JSON tới URL Discord và kiểm tra mã HTTP.
local function postWebhook(url, buildPayload, value)
    if not url:match("^https://discord%.com/api/webhooks/%d+/[%w_-]+$") then
        return false, "Hãy nhập URL webhook Discord hợp lệ"
    end
    local send = request or http_request
    if type(send) ~= "function" then return false, "Executor không hỗ trợ HTTP request" end

    local ok, result = pcall(function()
        return send({
            Url = url .. "?wait=true",
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = http:JSONEncode(buildPayload(value)),
        })
    end)
    -- Không đưa URL/token vào Output khi request lỗi.
    if not ok or type(result) ~= "table" then return false, "Không gửi được tới Discord" end
    local status = tonumber(result.StatusCode)
    if not status or status < 200 or status >= 300 then
        return false, "Discord HTTP " .. tostring(status or "không rõ")
    end
    return true
end

-- Chia sẻ luồng gửi Discord với tab Trading.
features.WebhookDelivery = { post = postWebhook, thumbnail = thumbnailUrl }

-- Gửi thông báo pet tới URL webhook chung.
local function postDrop(record)
    return postWebhook(webhookUrl, buildDropPayload, record)
end

-- Lấy kho đã tải làm mốc rồi chỉ báo lượng pet tăng sau đó.
local function watchDrops()
    local previous, previousContainer
    while true do
        local current, container = readPets()
        if current then
            local baseline = container == previousContainer and previous
            previous, previousContainer = current, container
            if baseline then
                for key, record in pairs(current) do
                    local oldAmount = baseline[key] and baseline[key].amount or 0
                    if record.amount > oldAmount and selected[record.category] then
                        local ok, reason = postDrop(record)
                        if not ok then warn("[Webhook] " .. reason) end
                    end
                end
            end
        else
            previous, previousContainer = nil, nil
        end
        task.wait(1)
    end
end

features.WebhookEnabled = {
    getOptions = function() return table.clone(eventOptions) end,
    setUrl = function(value) webhookUrl = value:match("^%s*(.-)%s*$") end,
    setSelection = function(values)
        selected = {}
        for _, value in ipairs(values or {}) do selected[value] = true end
    end,
    duy = function(enabled)
        if enabled and not watchJob then
            watchJob = task.defer(watchDrops)
        elseif not enabled and watchJob then
            task.cancel(watchJob)
            watchJob = nil
        end
    end,
    test = function()
        task.defer(function()
            if next(selected) == nil then
                warn("[Webhook] Chọn Huge, Titanic hoặc Gargantuan trước khi test")
                return
            end
            local snapshot = readPets()
            if not snapshot then
                warn("[Webhook] Chưa đọc được kho pet")
                return
            end
            -- Kho không có thứ tự cố định. Chọn ID/biến thể đầu tiên theo thứ tự tên.
            local firstKey, firstPet
            for key, record in pairs(snapshot) do
                if selected[record.category] and record.amount > 0 and (not firstKey or key < firstKey) then
                    firstKey, firstPet = key, record
                end
            end
            if not firstPet then
                warn("[Webhook] Kho chưa có pet thuộc các loại đã chọn")
                return
            end
            local ok, reason = postDrop(firstPet)
            if ok then print("[Webhook] Discord đã nhận tin test")
            else warn("[Webhook] " .. reason) end
        end)
    end,
}

-- Webhook Rank dùng URL, mốc và vòng theo dõi riêng.
local rankWebhookUrl = ""
local targetRank
local rankJob
local observedRank
-- Ghi nhớ các cặp URL và mốc rank đã báo trong phiên.
local notifiedRanks = {}

-- Dựng embed báo mốc rank theo mẫu đã chọn.
local function buildRankPayload(rank)
    return {
        embeds = {{
            title = "Rank quest completed",
            description = ("||%s|| **has reached rank %s**"):format(player.Name, rank),
            color = 65464,
        }},
        allowed_mentions = { parse = {} },
    }
end

-- Theo dõi rank hiện tại để gửi khi đạt mốc.
local function watchRank()
    while true do
        local url, target = rankWebhookUrl, targetRank
        local data = save.Get()
        local currentRank = data and tonumber(data.Rank)
        local delay = 1
        local reached=target and currentRank and currentRank>=target
        local advanced=not target and observedRank and currentRank and currentRank>observedRank
        if currentRank and observedRank==nil then observedRank=currentRank end
        if url ~= "" and currentRank and (reached or advanced) then
            local key = url .. ":" .. tostring(target or currentRank)
            if not notifiedRanks[key] then
                local ok, reason = postWebhook(url, buildRankPayload, currentRank)
                if ok then
                    notifiedRanks[key] = true
                    observedRank=currentRank
                else
                    warn("[Webhook Rank] " .. reason)
                    delay = 10
                end
            end
        end
        task.wait(delay)
    end
end

features.RankWebhookEnabled = {
    setUrl = function(value) rankWebhookUrl = value:match("^%s*(.-)%s*$") end,
    -- Nhận rank mục tiêu là số nguyên dương.
    setTarget = function(value)
        local number = tonumber(value)
        targetRank = number and number >= 1 and number < math.huge and number % 1 == 0 and number or nil
    end,
    duy = function(enabled)
        if enabled and not rankJob then
            local data=save.Get()
            observedRank=data and tonumber(data.Rank)
            rankJob = task.defer(watchRank)
        elseif not enabled and rankJob then
            task.cancel(rankJob)
            rankJob = nil
        end
    end,
    test = function()
        local url, target = rankWebhookUrl, targetRank
        if not target then
            warn("[Webhook Rank] Nhập Target Rank là số nguyên dương để test")
            return
        end
        task.defer(function()
            local ok, reason = postWebhook(url, buildRankPayload, target)
            if ok then print("[Webhook Rank] Discord đã nhận tin test")
            else warn("[Webhook Rank] " .. reason) end
        end)
    end,
}

return features

end

-- ==================== MAP ACCESS: MAP Ở STORAGE / VA CHẠM TỐI THIỂU ====================
-- MapUtil giữ reference map; MapCmds chỉ raycast lớp giới hạn trong Workspace.
moduleFactories.mapAccess=function()
    local rs=game:GetService("ReplicatedStorage")
    local lib=rs.Library
    local worlds=require(lib.Util.WorldsUtil)
    local mapUtil=require(lib.Util.MapUtil)
    local mapCmds=require(lib.Client.MapCmds)
    local records,bindings,tasks={},{},{}
    local wanted,ready=false,true
    local mapController
    local rootConnection,vault,collisionRoot,refreshWhitelist
    local metrics={moved=0,parts=0,status="idle"}
    local api={}
    local function live(object)return object and object.Parent~=nil end
    local function bind(target,key,value)
        bindings[#bindings+1]={target=target,key=key,old=target[key],value=value}
        target[key]=value
    end
    local function findWhitelist()
        if not debug or type(debug.getupvalues)~="function"or type(debug.info)~="function"then return end
        for _,value in pairs(debug.getupvalues(mapCmds.SetPetZoneScope))do
            if type(value)=="function"and debug.info(value,"n")=="updateWhitelists"then return value end
        end
    end
    local function forget(record,part)
        local entry=record.parts[part]
        if not entry then return end
        for _,connection in ipairs(entry.connections)do connection:Disconnect()end
        entry.copy:Destroy();record.parts[part]=nil;metrics.parts-=1
    end
    local function addPart(record,part)
        if not wanted or records[record.root.Name]~=record or record.parts[part]
            or not part:IsA("BasePart")or not part:IsDescendantOf(record.root)then return end
        local parent=part.Parent
        local zone=parent and parent.Parent and parent.Parent.Parent
        local bound=parent and parent.Name=="BREAK_ZONES"and parent.Parent.Name=="INTERACT"
            and zone and zone.Parent==record.root
        -- Không clone mọi part CanCollide: một zone tải muộn có thể mang hàng chục nghìn part.
        local ground=false
        if not bound and part.CanCollide then
            local node=part
            while node and node~=record.root do
                if (node.Name=="Ground"or node.Name=="GROUND")and node.Parent
                    and (node.Parent.Name=="PARTS"or node.Parent.Name=="PARTS_LOD")then ground=true;break end
                node=node.Parent
            end
        end
        if not bound and not ground then return end
        local container=record.floor
        if bound then
            local shell=record.shells[zone]
            if not shell then
                local folder=Instance.new("Folder");folder.Name=zone.Name;folder.Parent=record.collision
                local interact=Instance.new("Folder");interact.Name="INTERACT";interact.Parent=folder
                shell=Instance.new("Folder");shell.Name="BREAK_ZONES";shell.Parent=interact
                record.shells[zone]=shell
            end
            container=shell
        end
        local copy=part:Clone()
        if not copy then error("collision part is not Archivable: "..part.Name)end
        for _,child in ipairs(copy:GetChildren())do child:Destroy()end
        copy.Transparency=1;copy.Anchored=true;copy.CanTouch=false;copy.CastShadow=false
        local entry={copy=copy,connections={}}
        record.parts[part]=entry;metrics.parts+=1
        local function sync()
            if live(copy)then
                copy.CFrame=part.CFrame;copy.Size=part.Size
                copy.CanCollide=part.CanCollide;copy.CanQuery=part.CanQuery
            end
        end
        copy.Parent=container;sync()
        for _,property in ipairs({"CFrame","Size","CanCollide","CanQuery"})do
            entry.connections[#entry.connections+1]=part:GetPropertyChangedSignal(property):Connect(sync)
        end
    end
    local function restoreRecord(record)
        record.cancelled=true
        if record.worker then pcall(task.cancel,record.worker);record.worker=nil end
        if record.pending then table.clear(record.pending)end
        for _,connection in ipairs(record.connections)do connection:Disconnect()end
        -- Trả nền thật trước khi bỏ nền thay thế để tránh nhân vật rơi.
        if record.root.Parent==vault then record.root.Parent=workspace end
        for part in pairs(record.parts)do forget(record,part)end
        record.collision:Destroy();record.floor:Destroy()
        if records[record.root.Name]==record then records[record.root.Name]=nil end
    end
    local function relocate(root)
        if not wanted or root.Parent~=workspace or not root.Name:match("^Map%d+$")then return end
        if records[root.Name]then return end
        local collision=Instance.new("Folder");collision.Name=root.Name;collision.Parent=collisionRoot
        local floor=Instance.new("Folder");floor.Name=root.Name.."_Floors";floor.Parent=collisionRoot
        local record={root=root,collision=collision,floor=floor,parts={},shells={},connections={},pending={},preparing=true}
        records[root.Name]=record
        local function valid()
            return wanted and not record.cancelled and records[root.Name]==record
                and(root.Parent==workspace or root.Parent==vault)
        end
        local function queuePart(part)
            if not valid()or not part:IsA("BasePart")then return end
            if not part.CanCollide and not(part.Parent and part.Parent.Name=="BREAK_ZONES")then return end
            record.pending[part]=true
            if record.worker then return end
            record.worker=task.defer(function()
                while next(record.pending)and optimizePacing.Check(valid)do
                    -- Lượt quét chính có thể drain queue trong lúc Check yield.
                    local object=next(record.pending)
                    if not object then break end
                    record.pending[object]=nil
                    local success,err=pcall(addPart,record,object)
                    if not success then metrics.lastError=tostring(err)end
                end
                record.worker=nil
            end)
        end
        local ok,problem=pcall(function()
            -- Nghe trước khi quét để không bỏ part sinh trong lúc nhường CPU.
            record.connections[1]=root.DescendantAdded:Connect(queuePart)
            record.connections[2]=root.DescendantRemoving:Connect(function(part)
                forget(record,part)
                local shell=record.shells[part]
                if shell then shell.Parent.Parent:Destroy();record.shells[part]=nil end
            end)
            local finished=optimizePacing.Walk(root,function(part)addPart(record,part)end,valid)
            if not finished or not valid()then return end
            while next(record.pending)do
                if not optimizePacing.Check(valid)then return end
                local part=next(record.pending)
                if not part then break end
                record.pending[part]=nil
                addPart(record,part)
            end
            -- Chuyển sau khi đã dựng đầy đủ va chạm. Các lookup nhận lại map gốc qua getter.
            root.Parent=vault
            record.preparing=false
            record.connections[3]=root.AncestryChanged:Connect(function()
                if wanted and root.Parent~=vault then task.defer(function()
                    if wanted and root.Parent~=vault and records[root.Name]==record then
                        restoreRecord(record);pcall(refreshWhitelist)
                    end
                end)end
            end)
            refreshWhitelist()
        end)
        if not ok or not valid()or record.preparing then
            if records[root.Name]==record then restoreRecord(record)end
            if not ok then error(problem)end
            return
        end
        metrics.moved+=1;metrics.status="map_outside_workspace"
    end
    local function queue(root,controller)
        if tasks[root]then return end
        tasks[root]=task.defer(function()
            local started=os.clock()
            while wanted and root.Parent==workspace do
                local state=controller and controller.StartupState and controller.StartupState()
                if state and state.ready then break end
                if os.clock()-started>=optimizePacing.timeout then metrics.status="map_wait_timeout";tasks[root]=nil;ready=next(tasks)==nil;return end
                task.wait(0.1)
            end
            if wanted and root.Parent==workspace then
                local ok,problem=pcall(relocate,root)
                if not ok then metrics.lastError=tostring(problem);metrics.status="map_fallback"end
            end
            tasks[root]=nil;ready=next(tasks)==nil
        end)
    end
    function api.SetEnabled(on,controller)
        if not on then
            wanted=false;ready=true
            if rootConnection then rootConnection:Disconnect();rootConnection=nil end
            for _,thread in pairs(tasks)do pcall(task.cancel,thread)end;table.clear(tasks)
            for _,record in pairs(records)do restoreRecord(record)end
            for i=#bindings,1,-1 do local b=bindings[i];if b.target[b.key]==b.value then b.target[b.key]=b.old end end
            table.clear(bindings)
            if vault then vault:Destroy();vault=nil end
            if collisionRoot then collisionRoot:Destroy();collisionRoot=nil end
            if refreshWhitelist then pcall(refreshWhitelist)end
            if mapController and mapController.IsManagedMap==api.IsManagedMap then mapController.IsManagedMap=nil end
            mapController=nil
            metrics.status="idle";return true
        end
        if wanted then return true end
        local ok,value=pcall(findWhitelist)
        if not ok or type(value)~="function"then metrics.status="native_whitelist_unavailable";return false end
        refreshWhitelist=value;wanted=true;ready=false
        mapController=controller
        if controller then controller.IsManagedMap=api.IsManagedMap end
        vault=Instance.new("Folder");vault.Name="DuyDuyRankMaps";vault.Parent=rs
        collisionRoot=Instance.new("Folder");collisionRoot.Name="DuyDuyRankCollision";collisionRoot.Parent=workspace
        for _,key in ipairs({"GetMapFromWorld","GetMapFromWorldUnsafe"})do
            local original=worlds[key]
            bind(worlds,key,function(world,...)
                local record=world and records[world.MapName]
                if wanted and record and live(record.root)and worlds.IsOnWorld(world)then return record.root end
                return original(world,...)
            end)
        end
        local originalOptional=mapUtil.GetOptional
        bind(mapUtil,"GetOptional",function(...)
            -- Chỉ bộ dựng raycast dùng lớp mỏng; mọi caller khác vẫn nhận map dữ liệu gốc.
            if wanted and debug.info(2,"f")==refreshWhitelist then
                local world=worlds.GetWorld();local record=world and records[world.MapName]
                if record and record.root.Parent==vault then return record.collision end
            end
            return originalOptional(...)
        end)
        rootConnection=workspace.ChildAdded:Connect(function(root)
            if root.Name:match("^Map%d+$")then ready=false;queue(root,controller)end
        end)
        local found=false
        for _,root in ipairs(workspace:GetChildren())do
            if root.Name:match("^Map%d+$")then found=true;queue(root,controller)end
        end
        if not found then ready=true end
        return true
    end
    function api.IsReady()return ready end
    function api.IsManagedMap(root)
        local record=root and records[root.Name]
        return record~=nil and record.root==root and root.Parent==vault
    end
    function api.Metrics()local r=table.clone(metrics);r.ready=ready;return r end
    function api.Stop()api.SetEnabled(false)end
    return api
end

-- ==================== STATIC SCENE ARCHIVE ====================
-- Codec đóng gói dữ liệu, không chạy worker hoặc sửa cảnh khi require.
moduleFactories.sceneArchive=function()
 local http=game:GetService("HttpService")
 local compress=lz4compress or (type(lz4)=="table" and lz4.compress)
 local decompress=lz4decompress or (type(lz4)=="table" and lz4.decompress)
 local allowed={Folder=true,Model=true,Part=true,WedgePart=true,CornerWedgePart=true}
 local common={"Name","Archivable"}
 local partProperties={"Size","CFrame","PivotOffset","Color","Material","MaterialVariant",
  "Transparency","Reflectance","CastShadow","CanCollide","CanTouch","CanQuery","Anchored",
  "CollisionGroup","Massless","RootPriority","TopSurface","BottomSurface","LeftSurface",
  "RightSurface","FrontSurface","BackSurface"}
 local function encode(value)
  local kind=typeof(value)
  if kind=="Vector3" then return {t="v",v={value.X,value.Y,value.Z}} end
  if kind=="Color3" then return {t="c",v={value.R,value.G,value.B}} end
  if kind=="CFrame" then return {t="f",v={value:GetComponents()}} end
  if kind=="EnumItem" then return {t="e",kind=tostring(value.EnumType):gsub("^Enum%.",""),v=value.Name} end
  if kind=="number" or kind=="boolean" or kind=="string" then return value end
  error("Unsupported scene value: "..kind)
 end
 local function decode(value)
  if type(value)~="table" then return value end
  if value.t=="v" then return Vector3.new(table.unpack(value.v)) end
  if value.t=="c" then return Color3.new(table.unpack(value.v)) end
  if value.t=="f" then return CFrame.new(table.unpack(value.v)) end
  if value.t=="e" then return Enum[value.kind][value.v] end
  error("Invalid scene value")
 end
 local function equal(a,b)
  if typeof(a)~=typeof(b) then return false end
  if typeof(a)=="CFrame" then
   return (a.Position-b.Position).Magnitude<0.0001 and a.LookVector:Dot(b.LookVector)>0.99999
    and a.UpVector:Dot(b.UpVector)>0.99999
  end
  if typeof(a)=="Vector3" then return (a-b).Magnitude<0.0001 end
  if typeof(a)=="Color3" then return math.abs(a.R-b.R)+math.abs(a.G-b.G)+math.abs(a.B-b.B)<0.00001 end
  return a==b
 end
 local codec={available=type(compress)=="function" and type(decompress)=="function"}
 function codec.pack(root,checkpoint)
  assert(codec.available,"LZ4 unavailable")
  -- Cha luôn đứng trước con; không phụ thuộc thứ tự GetDescendants của engine.
  local objects={root};local cursor=1
  while cursor<=#objects do
   if checkpoint then checkpoint()end
   for _,v in ipairs(objects[cursor]:GetChildren()) do objects[#objects+1]=v end
   assert(#objects<=513,"Scene archive exceeds node budget")
   cursor+=1
  end
  local ids={};for i,v in ipairs(objects) do ids[v]=i end
  local rows={}
  for i,v in ipairs(objects) do
   if checkpoint then checkpoint()end
   assert(allowed[v.ClassName],"Unsupported scene class: "..v.ClassName)
   if v:IsA("Model") then assert(v.PrimaryPart==nil or ids[v.PrimaryPart],"External model reference") end
   local props={};for _,key in ipairs(common) do props[key]=encode(v[key]) end
   if v:IsA("BasePart") then
    assert(v.Anchored and v.CustomPhysicalProperties==nil,"Nonstatic/custom physical part")
    for _,key in ipairs(partProperties) do props[key]=encode(v[key]) end
    if v:IsA("Part") then props.Shape=encode(v.Shape) end
   elseif v:IsA("Model") then props.WorldPivot=encode(v.WorldPivot) end
   local attrs={};for key,value in pairs(v:GetAttributes()) do attrs[key]=encode(value) end
   rows[i]={class=v.ClassName,parent=ids[v.Parent] or 0,props=props,attrs=attrs,tags=v:GetTags(),
    primary=v:IsA("Model") and ids[v.PrimaryPart] or nil,
    scale=v:IsA("Model") and v:GetScale() or nil,
    pivot=v:IsA("Model") and encode(v:GetPivot()) or nil}
  end
  local raw=http:JSONEncode({version=2,nodes=rows})
  local packed=compress(raw)
  assert(decompress(packed,#raw)==raw,"LZ4 verification failed")
  return {data=packed,rawBytes=#raw,nodes=#rows}
 end
 function codec.unpack(record,checkpoint)
  local archive=http:JSONDecode(decompress(record.data,record.rawBytes))
  assert(archive.version==2 and #archive.nodes==record.nodes,"Invalid scene archive")
  local objects={}
  local ok,problem=pcall(function()
   for i,row in ipairs(archive.nodes) do
    if checkpoint then checkpoint()end
    assert(allowed[row.class],"Invalid scene class")
    local v=Instance.new(row.class);objects[i]=v
    if v:IsA("Model") then v:ScaleTo(row.scale) end
    for key,value in pairs(row.props) do v[key]=decode(value) end
    for key,value in pairs(row.attrs) do v:SetAttribute(key,decode(value)) end
    for _,tag in ipairs(row.tags) do v:AddTag(tag) end
    if row.parent~=0 then v.Parent=assert(objects[row.parent],"Invalid scene parent") end
   end
   for i,row in ipairs(archive.nodes) do
    if row.primary then objects[i].PrimaryPart=assert(objects[row.primary],"Invalid model primary part") end
   end
   for i,row in ipairs(archive.nodes) do
    if checkpoint then checkpoint()end
    local v=objects[i]
    for key,value in pairs(row.props) do assert(equal(v[key],decode(value)),"Scene property differs: "..key) end
    if v:IsA("Model") then
     assert(equal(v:GetPivot(),decode(row.pivot)),"Scene model pivot differs")
     assert(math.abs(v:GetScale()-row.scale)<0.00001,"Scene model scale differs")
    end
   end
  end)
  if not ok then for _,v in ipairs(objects) do v:Destroy() end;error(problem) end
  return objects[1]
 end
 return codec
end

-- ==================== OPTIMIZE ====================
-- ==================== OPT-FX: CHẶN HIỆU ỨNG TẠI NGUỒN ====================
-- Không tắt handler cập nhật máu/nhận pet/nhận thưởng; chỉ bọc hàm đã đọc source.
moduleFactories.rankVisuals=function(isOn,metrics)
    local environment=getgenv()
    local previous=environment.DuyDuyRankNativeVisuals
    if type(previous)=="table"and type(previous.Stop)=="function"then previous.Stop()end
    local client=game:GetService("ReplicatedStorage").Library.Client
    local bindings,suspended={},{}
    local active=true
    local api={}
    local function on()return active and isOn()end
    -- [OPT-FX-01] Binding có chủ sở hữu; Stop không đè thay đổi của script khác.
    local function bind(environment,name,make)
        if not on()then return false end
        local original=environment and environment[name]
        if type(original)~="function"then return false end
        local replacement=make(original)
        if type(replacement)~="function"then return false end
        local ok=pcall(function()environment[name]=replacement end)
        if ok and environment[name]==replacement then
            bindings[#bindings+1]={environment=environment,name=name,original=original,replacement=replacement}
            return true
        end
        return false
    end
    local function skip(key)
        return function(original)return function(...)
            if on()then metrics[key]=(metrics[key]or 0)+1;return end
            return original(...)
        end end
    end
    -- [OPT-FX-02] Hit: giữ nguyên event native, bỏ co/giãn model, Tween và tiếng hit.
    local function hitEvent(fn)
        if not debug or type(debug.getupvalues)~="function"then return end
        local ok,values=pcall(debug.getupvalues,fn)
        if not ok then return end
        local found
        for _,value in pairs(values)do
            if type(value)=="table"then
                local valid,yes=pcall(function()
                    return type(value.FireAsync)=="function"and type(value.Connect)=="function"
                end)
                if valid and yes then if found then return end;found=value end
            end
        end
        return found
    end
    local ok,frontend=pcall(function()return require(client.BreakableFrontend)end)
    if ok and type(getfenv)=="function"then
        local got,environment=pcall(getfenv,frontend.Get)
        if got and type(environment)=="table"then
            local silentCallers={}
            for _,name in ipairs({"playHitAnimation","bonusAnimation","updateBreakable","createBreakable","destroyBreakable"})do
                if type(environment[name])=="function"then silentCallers[environment[name]]=true end
            end
            -- These native call sites discard Audio.Play's return value; other callers keep it.
            if debug and type(debug.info)=="function"then
                local audioOK,audio=pcall(function()return require(client.Parent.Audio)end)
                if audioOK then bind(audio,"Play",function(original)return function(...)
                    if on()and silentCallers[debug.info(2,"f")]then
                        metrics.skippedBreakableSounds=(metrics.skippedBreakableSounds or 0)+1
                        return
                    end
                    return original(...)
                end end)end
            end
            bind(environment,"AutoTapEffect",skip("skippedTapFX"))
            bind(environment,"bonusAnimation",skip("skippedBonusFX"))
            bind(environment,"playHitAnimation",function(original)
                local event=hitEvent(original)
                if not event then return end
                return function(record,...)
                    if not on()then return original(record,...)end
                    metrics.skippedHitFX=(metrics.skippedHitFX or 0)+1
                    event:FireAsync(record)
                end
            end)
        end
    end
    -- [OPT-FX-03] Coin Jar: không sinh xu vật lý/Sound/delayed physics.
    -- CalculateCoins/Explode/Data listener vẫn native để claim đúng điều kiện server.
    if type(getconnections)=="function"and type(getfenv)=="function"then
        local found,items=pcall(function()
            return getconnections(require(client.Network).Fired("Random Events: Coin Jar Data"))
        end)
        if found then for _,connection in ipairs(items)do
            if type(connection.Function)=="function"then
                local got,environment=pcall(getfenv,connection.Function)
                if got and type(environment)=="table"and type(environment.SpawnCoin)=="function"
                    and type(environment.CalculateCoins)=="function"and type(environment.Explode)=="function"then
                    bind(environment,"SpawnCoin",function(original)return function(context,...)
                        if not on()then return original(context,...)end
                        context.CoinSpawnQueue=0
                        metrics.skippedJarCoins=(metrics.skippedJarCoins or 0)+1
                    end end)
                    bind(environment,"SetupCoinUpdateEvent",function(original)return function(context,...)
                        if not on()then return original(context,...)end
                        if context.CoinUpdateEvent then
                            context.CoinUpdateEvent:Disconnect();context.CoinUpdateEvent=nil
                        end
                        context.CoinSpawnQueue=0
                        metrics.skippedJarTickers=(metrics.skippedJarTickers or 0)+1
                    end end)
                    break
                end
            end
        end end
    end
    -- [OPT-FX-04] Disable callbacks đã đăng ký; Disabled LocalScript chưa đủ.
    local player=game:GetService("Players").LocalPlayer
    local prefix="Players."..player.Name..".PlayerScripts."
    local allowed={
        ["Scripts.Game.EventUpgrades Frontend"]={[272]=true},
        ["Scripts.Game.Upgrades Frontend 2"]={[252]=true},
        ["Scripts.Game.Random Events.Coin Jar"]={[115]=true},
    }
    function api.RefreshCallbacks()
        if not on()then return false end
        if type(getconnections)~="function"or not debug or type(debug.info)~="function"then return true end
        local run=game:GetService("RunService")
        for _,signal in ipairs({run.Heartbeat,run.RenderStepped,run.Stepped})do
            local ok,connections=pcall(getconnections,signal)
            if ok then for _,connection in ipairs(connections)do
                if not optimizePacing.Check(on)then return false end
                local fn=connection.Function
                if connection.Enabled==true and type(fn)=="function"and not suspended[connection]then
                    local got,source,line=pcall(function()return debug.info(fn,"s"),debug.info(fn,"l")end)
                    if got and type(source)=="string"then
                        source=source:gsub("^[@=]","")
                        local suffix=source:sub(1,#prefix)==prefix and source:sub(#prefix+1)
                        local isGui=suffix and suffix:sub(1,13)=="Scripts.GUIs."
                        local lines=suffix and allowed[suffix]
                        if isGui or(lines and lines[line])then
                            local disabled=pcall(function()connection:Disable()end)
                            if disabled then
                                suspended[connection]=true
                                metrics.extraSuspended=(metrics.extraSuspended or 0)+1
                            end
                        end
                    end
                end
            end end
        end
        return true
    end
    -- [OPT-FX-05] Cleanup trả đúng hàm/listener do khối này sở hữu.
    function api.Stop()
        if not active then return end
        active=false
        for i=#bindings,1,-1 do
            local record=bindings[i]
            if record.environment[record.name]==record.replacement then
                pcall(function()record.environment[record.name]=record.original end)
            end
            bindings[i]=nil
        end
        for connection in pairs(suspended)do
            if connection.Connected~=false then pcall(function()connection:Enable()end)end
            suspended[connection]=nil
        end
        metrics.extraSuspended=0
        if environment.DuyDuyRankNativeVisuals==api then environment.DuyDuyRankNativeVisuals=nil end
    end
    metrics.fxBindings=#bindings
    environment.DuyDuyRankNativeVisuals=api
    return api
end
-- ==================== OPT-FX END ====================

-- ==================== OPT-CORE: GUI ROBLOX / QUYỀN / RETRY GIỚI HẠN ====================
moduleFactories.coreCleaner=function(metrics,protected)
    local environment=getgenv()
    local previous=environment.DuyDuyRankCoreCleaner
    if type(previous)=="table"and type(previous.Stop)=="function"then previous.Stop()end
    local running=true
    local core,connection,worker
    local queue,pending,timers={},{},{}
    local attempts=setmetatable({}, {__mode="k"})
    metrics.status="starting";metrics.remaining=nil
    metrics.checks=0;metrics.processing=false;metrics.pendingRoots=0
    -- [OPT-CORE-01] Đọc/xóa trong scope executor; luôn trả identity cũ, không yield ở đây.
    local function privileged(fn)
        local getter=getthreadidentity or get_thread_identity or getidentity
        local setter=setthreadidentity or set_thread_identity or setidentity
        local old
        if type(getter)=="function"and type(setter)=="function"then
            local ok,value=pcall(getter)
            if ok then old=value;pcall(setter,8)end
        end
        local result=table.pack(pcall(fn))
        if old~=nil then pcall(setter,old)end
        return table.unpack(result,1,result.n)
    end
    local function later(delay,fn)
        local handle
        handle=task.delay(delay,function()timers[handle]=nil;if running then fn()end end)
        timers[handle]=true
    end
    local enqueue
    -- [OPT-CORE-02] Dỡ từ lá lên; tránh Destroy một RobloxGui lớn trong một nhịp.
    -- Mỗi thao tác đặc quyền không yield; nhường CPU bên ngoài scope identity.
    local function destroyRoot(root)
        local stack={{object=root}}
        local function alive()return running and root.Parent==core end
        while #stack>0 do
            if not optimizePacing.Check(alive)then
                return true,root.Parent~=core
            end
            local frame=stack[#stack]
            local object=frame.object
            if not frame.children then
                local ok,children=privileged(function()
                    assert(object~=protected and not(protected and protected:IsDescendantOf(object)),"Protected UI dependency")
                    return object:GetChildren()
                end)
                if not ok then return false,children end
                frame.children=children;frame.index=1
            end
            local child=frame.children[frame.index]
            if child then
                frame.index+=1
                if child.Parent==object then stack[#stack+1]={object=child}end
            else
                local ok,problem=privileged(function()
                    -- Con sinh thêm trong lúc yield cũng được dỡ từng nhánh.
                    local children=object:GetChildren()
                    if #children>0 then frame.children=children;frame.index=1;return end
                    object:Destroy();table.remove(stack)
                    metrics.nodesDestroyed=(metrics.nodesDestroyed or 0)+1
                end)
                if not ok then return false,problem end
            end
        end
        return true,root.Parent~=core
    end
    local function process()
        if worker then return end
        worker=task.defer(function()
            while running and #queue>0 do
                local root=table.remove(queue)
                metrics.processing=true;metrics.pendingRoots=#queue
                local ok,removed=destroyRoot(root)
                -- Giữ pending trong cả lúc dỡ; các lượt kiểm 0.8/2/5s không xếp trùng root.
                pending[root]=nil
                if ok and removed then
                    metrics.destroyed=(metrics.destroyed or 0)+1
                elseif not ok or removed==false then
                    local still,attached=privileged(function()return root~=protected and root.Parent==core end)
                    if still and attached then
                        metrics.failed=(metrics.failed or 0)+1
                        metrics.lastError=not ok and tostring(removed)or "Destroy did not remove root"
                        if (attempts[root]or 0)<3 then later(.4,function()enqueue(root)end)end
                    end
                end
                if #queue>0 then optimizePacing.Check(function()return running end,true)end
            end
            metrics.processing=false;metrics.pendingRoots=#queue
            if running and core then
                local ok,children=privileged(function()return core:GetChildren()end)
                if ok then
                    local remaining=0
                    for _,root in ipairs(children)do if root~=protected then remaining+=1 end end
                    metrics.remaining=remaining;metrics.status=remaining==0 and "empty"or "partial"
                end
            end
            worker=nil
        end)
    end
    enqueue=function(root)
        if not running or root==protected or pending[root]or(attempts[root]or 0)>=3 then return end
        attempts[root]=(attempts[root]or 0)+1
        pending[root]=true;queue[#queue+1]=root;metrics.pendingRoots=#queue;process()
    end
    -- [OPT-CORE-03] Acquire sau startup, kiểm chứng kết quả; lỗi không giả thành đã xóa.
    local function check()
        if not running then return end
        metrics.checks=(metrics.checks or 0)+1
        local ok,children=privileged(function()
            core=core or game:GetService("CoreGui")
            assert(core,"CoreGui is not available in this execution context")
            return core:GetChildren()
        end)
        if not ok then
            metrics.status="unavailable";metrics.lastError=tostring(children);return
        end
        if not connection then
            local hooked,value=privileged(function()
                return core.ChildAdded:Connect(function(root)
                    -- Avoid removing a root while the engine is still parenting it.
                    later(.05,function()enqueue(root)end)
                end)
            end)
            if hooked then connection=value else metrics.lastError=tostring(value)end
        end
        local remaining=0
        for _,root in ipairs(children)do
            if root~=protected then remaining+=1;enqueue(root)end
        end
        metrics.remaining=remaining
        metrics.status=remaining==0 and "empty"or "processing"
    end
    -- Bounded startup verification, then only ChildAdded remains.
    later(0,check);later(.8,check);later(2,check);later(5,check)
    local api={Stop=function()
        if not running then return end
        running=false
        if connection then connection:Disconnect();connection=nil end
        if worker then pcall(task.cancel,worker);worker=nil end
        for timer in pairs(timers)do pcall(task.cancel,timer)end
        table.clear(timers);table.clear(queue);table.clear(pending)
        metrics.processing=false;metrics.pendingRoots=0
        metrics.status="stopped"
    end}
    local stop=api.Stop
    api.Stop=function()
        stop()
        if environment.DuyDuyRankCoreCleaner==api then environment.DuyDuyRankCoreCleaner=nil end
    end
    environment.DuyDuyRankCoreCleaner=api
    return api
end
-- ==================== OPT-CORE END ====================

-- [OPT-MAIN] Session → phân loại/thuộc tính → cất cảnh → FX/callback → queue → lifecycle.
moduleFactories.optimize=function()
local features = {}
local lighting = game:GetService("Lighting")
local soundService = game:GetService("SoundService")
local players = game:GetService("Players")
local localPlayer = players.LocalPlayer
local tweenService = game:GetService("TweenService")
local runService = game:GetService("RunService")
local environment = type(getgenv) == "function" and getgenv() or _G
local previous = environment.DuyDuyRankOptimize
if type(previous) == "table" and type(previous.stop) == "function" then previous.stop() end
local session = type(previous) == "table" and type(previous.session) == "table" and previous.session or {}
session.renderOwners = session.renderOwners or {}
if session.renderDisabled == nil then session.renderDisabled = false end
local controller = {active=true, session=session, renderError=false, refreshEvent=false}
local connections = {}
local queue, pending = {}, setmetatable({}, {__mode="k"})
local scanStack = {}
local first, last = 1, 0
local processing = false
local initialSweepDone=true
local initialSweepError
local syncItemPopups
local deepJob
local deepGeneration=0
local nativeVisuals
local deepStarted=false
local deepConnections,deepTimers={},{}
local disabledGuiScripts={}
local disabledBackgroundScripts={}
local scheduleDeepReconcile
local nativeVariables
local nativeOrb
local orbVisualOverrides
local nativeWorldFX
local worldFXOverrides
local pendingCosmetics=setmetatable({}, {__mode="k"})
local parkedGeometry = {}
-- Kho cảnh ngoài Workspace; giữ tham chiếu để native tiếp tục dùng và có thể phục hồi.
local sceneVault = Instance.new("Folder")
sceneVault.Name = "DuyDuyRankSceneVault"
sceneVault.Parent = game:GetService("ReplicatedStorage")
local eggSceneRoots={CustomEggs=true,RenderedEggs=true,ZoneEggs=true,InfinityEggs=true}
local sceneProxies=setmetatable({}, {__mode="k"})
local parkedProxies={}
local proxyConnections={}
local sceneInstancing = require(game:GetService("ReplicatedStorage").Library.Client.InstancingCmds)
local sceneEnterConnection
local suspendedCallbacks = {}
local deepMetrics = {parked=0,suspended=0,setupReady=false,callbacksReady=false,reconciling=false}
local sceneCodec=moduleFactories.sceneArchive()
local archivedStatic={}
local archiveAttempted=setmetatable({}, {__mode="k"})
local archiveBytes="DUY_DUY_SCENE_ARCHIVE_V1\n"
local archiveNeedsCompaction=false
local archivePath="duy duy rank/"..tostring(localPlayer.UserId).."/scene-cache.bin"
deepMetrics.archivedNodes=0
deepMetrics.archiveRawBytes=0
deepMetrics.archivePackedBytes=0
deepMetrics.blockedWorldFX=0
deepMetrics.expiredCosmetics=0

-- Giữ cây dữ liệu và vùng tương tác; tách cảnh khỏi Workspace khi Super bật.
local states = {
    lootBoxes = false,
    objects = false,
    super = false,
}
local originals = setmetatable({}, { __mode = "k" })
local applied = setmetatable({}, { __mode = "k" })
local watchedEffects = setmetatable({}, { __mode = "k" })
local effectGuards = {}
-- Theo dõi khối thay thế của từng vật thể trong zone.
local objectBoxes = {}
local damageConnection
local boxSize = Vector3.new(1.75, 1.75, 1.75)
local bounceInfo = TweenInfo.new(0.11, Enum.EasingStyle.Quad, Enum.EasingDirection.Out, 0, true)
local invisibleParticles = NumberSequence.new(1)

-- Khai báo các nhóm vật thể được thay bằng khối xám.
local objectFolders = {
    Breakables = true,
    AnimatedBreakables = true,
    Chests = true,
    RandomEvents = true,
}

-- Tìm vật thể gốc thuộc nhóm đối tượng trong zone.
local function getZoneObject(instance)
    local current = instance
    while current and current ~= workspace do
        local parent = current.Parent
        local things = parent and parent.Parent
        if things and things.Name == "__THINGS" and things.Parent == workspace then
            if objectFolders[parent.Name] and (current:IsA("Model") or current:IsA("BasePart")) then
                return current
            end
            return nil
        end
        current = parent
    end
    return nil
end

-- Nhận diện nhân vật của người chơi khác.
local function isOtherCharacter(instance)
    if instance.Parent~=workspace or not instance:IsA("Model") then return false end
    local player = players:GetPlayerFromCharacter(instance)
    return player ~= nil and player ~= localPlayer
end

-- Gắn khối xám hiển thị vào part của vật thể.
local function ensureObjectBox(object)
    local record = objectBoxes[object]
    if record and record.box.Parent then return end
    local anchor = object:IsA("BasePart") and object
        or object.PrimaryPart or object:FindFirstChildWhichIsA("BasePart", true)
    if not anchor then return end
    local box = Instance.new("BoxHandleAdornment")
    box.Name = "OptimizeObjectBox"
    box.Adornee = anchor
    box.Size = boxSize
    box.Color3 = Color3.fromRGB(128, 128, 128)
    objectBoxes[object] = { box = box, nextBounce = 0 }
    box.Parent = anchor
end

-- Dọn khối xám do script tạo cho vật thể.
local function removeObjectBox(object)
    local record = objectBoxes[object]
    if not record then return end
    objectBoxes[object] = nil
    record.box:Destroy()
end

-- Làm khối xám nảy khi vật thể nhận sát thương.
local function connectObjectDamage()
    if damageConnection then return end
    local client = game:GetService("ReplicatedStorage").Library.Client
    local breakables = require(client.BreakableCmds)
    if not controller.active or not states.objects or states.super or damageConnection then return end
    damageConnection = breakables.DamageDealt:Connect(function(data)
        if not controller.active or not states.objects or states.super or not data.model then return end
        local object = getZoneObject(data.model)
        local record = object and objectBoxes[object]
        local now = os.clock()
        if not record or not record.box.Parent or now < record.nextBounce then return end
        record.nextBounce = now + 0.24
        record.box.CFrame = CFrame.identity
        tweenService:Create(record.box, bounceInfo, { CFrame = CFrame.new(0, 0.55, 0) }):Play()
    end)
end

-- Nhận diện tên các thư mục chứa đồ rơi.
local dropFolderNames = {
    coins = true,
    orbs = true,
    lootbags = true,
    lootboxes = true,
    lootbox = true,
}

-- Chỉ ẩn hình khối trong các nhóm render đã xác nhận dưới Workspace.__THINGS.
local superVisualFolders = {
    pets = true,
    shinyrelics = true,
    hoverboards = true,
}

-- Liệt kê nhóm map đặc biệt nằm trực tiếp dưới Workspace.
local mapRoots = {
    ["PSX Hall"] = true,
    ["PSX Portal"] = true,
    GREYBOX_WIP = true,
}

-- Liệt kê nhóm map nằm trong Workspace.__THINGS.
local mapThings = {
    Ornaments = true,
    __FAKE_GROUND = true,
    __FAKE_INSTANCE_GROUND = true,
    __FAKE_INSTANCE_BREAK_ZONES = true,
}

-- Nhận diện hình khối map có thể ẩn trong Super Optimize.
local function isMapGeometry(instance)
    if not (instance:IsA("BasePart") or instance:IsA("Decal") or instance:IsA("Texture")) then
        return false
    end
    local current = instance
    while current and current ~= workspace do
        local name = current.Name
        local lowerName = string.lower(name)
        if lowerName:find("chest", 1, true) or lowerName:find("breakable", 1, true) then
            return false
        end
        local parent = current.Parent
        if parent == workspace then
            return mapRoots[name] == true or name:match("^Map%d*$") ~= nil
                or name:match("^Border%d+$") ~= nil or name:match("^ALWAYS_RENDERING_%d+$") ~= nil
                or name:match("^Zone %d+$") ~= nil
        end
        if parent and parent.Parent == workspace and parent.Name == "__THINGS" then
            return mapThings[name] == true
        end
        current = parent
    end
    return false
end

-- Nhận diện thư mục hiển thị theo đúng cây object của game.
local function getVisualFolderName(instance)
    local parent = instance.Parent
    if not parent or parent.Parent ~= workspace then return nil end
    if not (instance:IsA("Folder") or instance:IsA("Model")) then return nil end
    local name = string.lower(instance.Name)
    if parent.Name == "__THINGS" and (dropFolderNames[name] or superVisualFolders[name]) then
        return name
    end
    if parent.Name == "__DEBRIS" and name == "currency" then return name end
    return nil
end

-- Nhận diện thư mục túi quà và hộp quà.
local function isLootBoxFolder(name)
    name = string.lower(name)
    return name == "lootbags" or name == "lootboxes" or name == "lootbox"
end

-- Kiểm tra toggle hiện tại có yêu cầu ẩn nhóm đó không.
local function isFolderDisabled(name)
    if states.super then return true end
    if states.lootBoxes and isLootBoxFolder(name) then return true end
    return states.objects and (name == "coins" or name == "orbs" or name == "currency")
end

-- Chọn thuộc tính hiển thị cần đổi theo loại instance.
local noVisualChanges = {}
local hiddenPart = {LocalTransparencyModifier=1}
local hiddenSuperPart = {LocalTransparencyModifier=1, CastShadow=false, Material=Enum.Material.Plastic, Reflectance=0}
local hiddenTexture = {Transparency=1}
local hiddenSky = {CelestialBodiesShown=false, StarCount=0}
local hiddenAtmosphere = {Density=0, Haze=0, Glare=0}
local hiddenParticles = {Enabled=false, Transparency=invisibleParticles}
local hiddenPortalParticles = {Rate=0, Transparency=invisibleParticles}
local hiddenEffect = {Enabled=false}
local function isPortalParticle(instance)
    if not instance:IsA("ParticleEmitter") or instance.Name~="sparkles" then return false end
    local portal=instance.Parent
    local teleports=portal and portal.Parent
    local model=teleports and teleports.Parent
    local instances=model and model.Parent
    return teleports~=nil and teleports.Name=="Teleports" and instances~=nil
        and instances.Name=="Instances" and instances.Parent==workspace:FindFirstChild("__THINGS")
end
local function getHiddenProperties(instance)
    if instance:IsA("BasePart") then
        return states.super and hiddenSuperPart or hiddenPart
    elseif instance:IsA("Decal") or instance:IsA("Texture") then
        return hiddenTexture
    elseif instance:IsA("Sky") then
        return hiddenSky
    elseif instance:IsA("Atmosphere") then
        return hiddenAtmosphere
    elseif instance:IsA("ParticleEmitter") then
        -- Native Instance Portals dùng Enabled biểu thị cổng dùng được.
        -- Rate=0 chặn hạt mà không tranh bật/tắt với vòng cập nhật của game.
        if states.super and isPortalParticle(instance) then return hiddenPortalParticles end
        return hiddenParticles
    elseif instance:IsA("Trail")
        or instance:IsA("Beam") or instance:IsA("BillboardGui")
        or instance:IsA("SurfaceGui") or instance:IsA("Highlight")
        or instance:IsA("Smoke") or instance:IsA("Fire")
        or instance:IsA("Sparkles") or instance:IsA("PostEffect")
        or instance:IsA("Clouds") or instance:IsA("PointLight")
        or instance:IsA("SpotLight") or instance:IsA("SurfaceLight") then
        return hiddenEffect
    end
    return nil
end

-- Lưu từng thuộc tính theo trạng thái mong muốn để các toggle không khôi phục đè nhau.
local function readProperty(instance, property)
    local ok, value = pcall(function() return instance[property] end)
    if not ok and type(gethiddenproperty) == "function" then ok, value = pcall(gethiddenproperty, instance, property) end
    return ok and value ~= nil, value
end

local function writeProperty(instance, property, value)
    local ok = pcall(function() instance[property] = value end)
    if not ok and type(sethiddenproperty) == "function" then ok = pcall(sethiddenproperty, instance, property, value) end
    return ok
end

local function applyProperties(instance, desired)
    local saved = originals[instance]
    local written = applied[instance]
    if saved then
        for property, value in pairs(saved) do
            if desired[property] == nil then
                local ok, current = readProperty(instance, property)
                -- Không ghi đè thay đổi mới của game hoặc Optimize Event.
                if ok and current == written[property] then writeProperty(instance, property, value) end
                saved[property] = nil
                written[property] = nil
            end
        end
    end
    for property, value in pairs(desired) do
        local ok, current = readProperty(instance, property)
        if ok and current ~= value and writeProperty(instance, property, value) then
            saved = saved or {}
            written = written or {}
            if saved[property] == nil then saved[property] = current end
            written[property] = value
        end
    end
    if saved and next(saved) then originals[instance], applied[instance] = saved, written
    else originals[instance], applied[instance] = nil, nil end
end

local function setLocalHidden(instance, hidden)
    local desired = (hidden and getHiddenProperties(instance)) or noVisualChanges
    if instance:IsA("Terrain") and states.super then
        desired = table.clone(desired)
        desired.WaterWaveSize, desired.WaterWaveSpeed = 0, 0
        desired.WaterReflectance, desired.WaterTransparency, desired.Decoration = 0, 1, false
    end
    applyProperties(instance, desired)
end

local function removeEffectGuard(instance)
    local guard=effectGuards[instance]
    if not guard then return end
    effectGuards[instance]=nil
    guard.changed:Disconnect()
    guard.destroyed:Disconnect()
end

local function guardReactivatedEffect(instance)
    if not effectGuards[instance] then
        local guard={}
        effectGuards[instance]=guard
        guard.changed=instance:GetPropertyChangedSignal("Enabled"):Connect(function()
            if controller.active and states.super and instance.Enabled then
                setLocalHidden(instance,true)
            end
        end)
        guard.destroyed=instance.Destroying:Connect(function()removeEffectGuard(instance)end)
    end
    setLocalHidden(instance,true)
end

-- Chỉ nhận host chữ thưởng/sát thương đã xác minh từ WorldFX; không dọn cả __DEBRIS.
local function trackCosmeticHost(instance)
    local root=instance:IsA("BillboardGui") and instance.Parent or instance
    if not root or root.Name~="RewardBillboard" or not root:IsA("BasePart") then return end
    local debris=root.Parent
    if debris and debris.Name=="__DEBRIS" and debris.Parent==workspace
        and root.Anchored and not root.CanCollide
        and root:FindFirstChildWhichIsA("BillboardGui") then
        if not pendingCosmetics[root] then
            pendingCosmetics[root]=true
            local timer
            timer=task.delay(10,function()
                deepTimers[timer]=nil;pendingCosmetics[root]=nil
                if controller.active and states.super and root.Parent==debris
                    and root.Anchored and not root.CanCollide then
                    root:Destroy();deepMetrics.expiredCosmetics+=1
                end
            end)
            deepTimers[timer]=true
        end
    end
end

-- Nhận diện các instance thuộc nhóm hiệu ứng hiển thị.
local function isWorldEffect(instance)
    return instance:IsA("BillboardGui") or instance:IsA("SurfaceGui")
        or instance:IsA("ParticleEmitter") or instance:IsA("Trail")
        or instance:IsA("Beam") or instance:IsA("Highlight")
        or instance:IsA("Smoke") or instance:IsA("Fire")
        or instance:IsA("Sparkles") or instance:IsA("PostEffect")
        or instance:IsA("Clouds") or instance:IsA("PointLight")
        or instance:IsA("SpotLight") or instance:IsA("SurfaceLight")
        or instance:IsA("Atmosphere")
end

-- Kiểm tra instance có nằm trong nhóm đang bị ẩn không.
local function hasDisabledFolderAncestor(instance)
    local current = instance
    while current and current ~= workspace do
        local name = getVisualFolderName(current)
        if name and isFolderDisabled(name) then
            return true
        end
        current = current.Parent
    end
    return false
end

-- Xác định instance có cần ẩn theo cấu hình hiện tại không.
local function shouldHide(instance)
    if states.super then
        -- Giữ ScreenGui và UI có nút tương tác; không sửa dữ liệu/collision/Transparency của part.
        if instance:IsA("BillboardGui") or instance:IsA("SurfaceGui") then
            return not instance:FindFirstChildWhichIsA("GuiButton", true)
        end
        return instance:IsDescendantOf(workspace) or instance:IsDescendantOf(lighting)
    end
    if states.objects then
        if getZoneObject(instance) then return true end
        if isWorldEffect(instance) then
            local current = instance
            while current and current.Parent ~= workspace do
                local parent = current.Parent
                if parent and parent.Name == "__DEBRIS" and parent.Parent == workspace then
                    if current.Name:match("^ParticleHost_") or current.Name == "RewardBillboard" then return true end
                    break
                end
                current = parent
            end
        end
    end
    if states.super and isMapGeometry(instance) then return true end
    if instance:IsA("BasePart") and instance.CanCollide then return false end
    return hasDisabledFolderAncestor(instance)
        or ((states.lootBoxes or states.super) and isWorldEffect(instance))
end

-- [RANK-SUPER-SCENE] Danh sách phụ thuộc tập trung, đối chiếu native v640.
-- MapCmds raycast INTERACT.BREAK_ZONES + __FAKE_GROUND; MapUtil/WorldsUtil
-- còn tra MapN/zone trực tiếp. Giữ nguyên các đường đó, không chuyển cả MapN.
-- Native Potato Mode cũng giữ các nhánh sau khi cất cảnh của zone xa.
local requiredZoneBranches = {INTERACT=true, PERSISTENT=true, SPAWNS=true, PARTS=true, PARTS_LOD=true}
local requiredSceneryChildren = {Ground=true, GROUND=true, TradingPlazaPortal=true}
local function isMapZone(instance)
    local root=instance and instance.Parent
    return root~=nil and root.Parent==workspace and root.Name:match("^Map%d*$")~=nil
end
local function isRankSceneryRoot(instance)
    local parent=instance.Parent
    if not parent or sceneProxies[instance] then return false end
    if parent.Name=="__THINGS"and parent.Parent==workspace
        and (eggSceneRoots[instance.Name]or instance.Name=="BalloonGifts"or instance.Name=="VictoryScene"
            or instance.Name=="HiddenPresents"or(instance.Name=="Instances"and sceneInstancing.GetInstanceID()==nil))then
        return instance:IsA("Folder") or instance:IsA("Model")
    end
    -- BreakableFrontend giữ tham chiếu trực tiếp tới particleHost/HUDAdornee.
    -- Cất nguyên object để giữ CFrame/children; không Destroy đối tượng game còn giữ.
    if parent.Name=="__DEBRIS" and parent.Parent==workspace then
        return instance:IsA("BasePart") and instance.Name:match("^ParticleHost_%d+$")~=nil
            and instance.Anchored and not instance.CanCollide
    end
    if isMapZone(parent) then return not requiredZoneBranches[instance.Name] end
    -- Rank uses remote machines and surveyed gate/egg coordinates instead of prompts.
    if parent.Name=="INTERACT"and isMapZone(parent.Parent)then
        return instance.Name~="BREAK_ZONES"and instance.Name~="BREAKABLE_SPAWNS"
            and instance.Name~="SPAWNS"and instance.Name~="Teleports"
    end
    if (parent.Name=="PARTS" or parent.Name=="PARTS_LOD") and isMapZone(parent.Parent) then
        return not requiredSceneryChildren[instance.Name]
    end
    -- Rank map thường không dùng mô hình nhà event. Giữ folder Plots cho native lookup.
    if parent.Name=="Plots" and parent.Parent==workspace:FindFirstChild("__THINGS") then
        return sceneInstancing.GetInstanceID()==nil and (instance:IsA("Model") or instance:IsA("Folder"))
    end
    return false
end
local protectedGeometryNames = {
    "zone","spawn","tele","bound","trigger","portal","egg","gate","break",
    "chest","dotted","marker","landing","center","prompt","interact","merchant",
    "machine","orb","sign","ground","floor","wall","collision","limit","pad",
}
local function isExteriorRoot(instance)
    local parent=instance.Parent
    if parent and parent.Name=="__THINGS" and parent.Parent==workspace
        and (instance.Name=="Ornaments" or instance.Name=="ShinyRelics") then
        return instance:IsA("Model") or instance:IsA("Folder")
    end
    if instance.Parent~=workspace or not (instance:IsA("Model") or instance:IsA("Folder")) then return false end
    local name=instance.Name
    -- Cảnh ngoài map; không cất MapN, zone, nhân vật hoặc __THINGS.
    return name=="ALWAYS_RENDERING" or name:match("^ALWAYS_RENDERING_%d+$")~=nil
        or name:match("^Border%d+$")~=nil or name:match("^FlyBorder%d+$")~=nil
        or name=="PSX Hall" or name=="PSX Portal"
end
local function canParkGeometry(instance)
    if sceneProxies[instance]then return false end
    if states.super and (isExteriorRoot(instance) or isRankSceneryRoot(instance) or isOtherCharacter(instance)) then return true end
    if not states.super or not instance:IsA("BasePart") or not instance.Anchored
        or instance.CanCollide or #instance:GetChildren()>0 or not isMapGeometry(instance) then return false end
    local node=instance
    while node and node~=workspace do
        local name=string.lower(node.Name)
        for _,word in ipairs(protectedGeometryNames) do
            if name:find(word,1,true) then return false end
        end
        node=node.Parent
    end
    -- Loại cả part là PrimaryPart dù không có con: native có thể dùng làm điểm đến.
    local parent=instance.Parent
    if parent and parent:IsA("Model") and parent.PrimaryPart==instance then return false end
    return true
end
local function parkGeometry(instance)
    if not canParkGeometry(instance) then return false end
    local parent=instance.Parent
    if sceneAccess and parent.Name=="__THINGS"and parent.Parent==workspace then
        sceneAccess.RememberBranch(instance.Name,instance)
    end
    local ok=pcall(function()instance.Parent=sceneVault end)
    if ok and instance.Parent==sceneVault then
        parkedGeometry[instance]=parent
        if parent.Name=="__THINGS"and parent.Parent==workspace then
            -- Native đã giữ tham chiếu vẫn đọc được root gốc trong storage.
            -- Giữ đường dẫn để caller tải muộn không mắc WaitForChild vô hạn.
            local proxy=Instance.new("Folder")
            proxy.Name=instance.Name
            sceneProxies[proxy]=true
            parkedProxies[instance]=proxy
            proxyConnections[instance]=proxy.ChildAdded:Connect(function(child)
                task.defer(function()
                    if controller.active and states.super and instance.Parent==sceneVault and child.Parent==proxy then child.Parent=instance end
                end)
            end)
            proxy.Parent=parent
        end
        deepMetrics.parked+=1
        if scheduleDeepReconcile and (parent.Name=="PARTS"or parent.Name=="PARTS_LOD")then scheduleDeepReconcile()end
        return true
    end
    return false
end
local function releaseSceneProxy(instance)
    if proxyConnections[instance]then proxyConnections[instance]:Disconnect();proxyConnections[instance]=nil end
    local proxy=parkedProxies[instance]
    if not proxy then return end
    if proxy.Parent then
        for _,child in ipairs(proxy:GetChildren()) do pcall(function()child.Parent=instance end) end
        if #proxy:GetChildren()==0 then proxy:Destroy() end
    end
    sceneProxies[proxy]=nil
    parkedProxies[instance]=nil
end
local function hasLiveSceneParent(parent)
    -- Một nhánh cha cũng có thể đã được cất. Lần theo parent gốc thay vì
    -- hiểu nhầm mọi parent ngoài Workspace là world đã unload.
    local current=parent
    while current and current~=sceneVault do
        if current==workspace or current:IsDescendantOf(workspace) then return true end
        if controller.IsManagedMap and controller.IsManagedMap(current)then return true end
        current=parkedGeometry[current] or current.Parent
    end
    return false
end
local function isStaticArchiveContext(root,parent)
    if not (root:IsA("Model") or root:IsA("Folder")) then return false end
    if parent==workspace then return root.Name:match("^Border%d+$")~=nil end
    local zone=parent.Parent
    local map=zone and zone.Parent
    return (parent.Name=="PARTS" or parent.Name=="PARTS_LOD") and map~=nil
        and(map.Parent==workspace or(controller.IsManagedMap and controller.IsManagedMap(map)))
        and map.Name:match("^Map%d*$")~=nil
end
local function archiveStaticRoot(root,parent,runAlive)
    -- Chỉ biên/đồ trang trí PARTS đã tách; giữ Model gốc cho tham chiếu native.
    -- Các loại geometry khác phải được bổ sung codec và kiểm chứng riêng.
    if not sceneCodec.available or archiveAttempted[root] or not isStaticArchiveContext(root,parent)
        or root.Parent~=sceneVault then return false end
    archiveAttempted[root]=true
    local function alive()
        return(not runAlive or runAlive())and controller.active and deepStarted and states.super and root.Parent==sceneVault
            and parkedGeometry[root]==parent
    end
    local function checkpoint()assert(optimizePacing.Check(alive),"Scene archive cancelled")end
    -- Đếm có giới hạn trước khi đóng gói; không GetDescendants toàn nhánh lớn.
    local nodes=0
    local counted=optimizePacing.Walk(root,function()nodes+=1 end,function()return alive()and nodes<=513 end)
    if not counted or nodes<17 or nodes>513 then return false end
    local ok,record=pcall(sceneCodec.pack,root,checkpoint)
    if not ok then return end
    local verified,copy=pcall(sceneCodec.unpack,record,checkpoint)
    if not verified then return end
    local sameCount=#copy:GetDescendants()+1==nodes
    copy:Destroy()
    if not sameCount or not alive()then return end
    local frame=string.format("%010d%010d%010d",#record.data,record.rawBytes,record.nodes)..record.data
    -- Root của map cũ đã dỡ: bỏ frame cũ trước khi ghi tiếp, tránh đầy cache
    -- sau nhiều lần đổi map dù số cảnh đang giữ không tăng.
    local activeBytes=archiveBytes
    if archiveNeedsCompaction then
        local frames={"DUY_DUY_SCENE_ARCHIVE_V1\n"}
        for _,active in pairs(archivedStatic) do
            frames[#frames+1]=string.format("%010d%010d%010d",#active.data,active.rawBytes,active.nodes)..active.data
        end
        activeBytes=table.concat(frames)
    end
    local nextBytes=activeBytes..frame
    if #nextBytes>4*1024*1024 then return end -- Giới hạn archive của một phiên treo dài.
    -- Thiếu API tệp: giữ bản nén trong RAM; không giả báo đã lưu xuống đĩa.
    if type(writefile)=="function" and type(readfile)=="function" then
        local saved=pcall(function()
            if type(makefolder)=="function" then pcall(makefolder,"duy duy rank/"..tostring(localPlayer.UserId)) end
            writefile(archivePath,nextBytes)
            assert(readfile(archivePath)==nextBytes,"Scene archive file verification failed")
        end)
        if not saved then return end -- Không giải phóng cảnh khi file chưa ghi đúng.
    end
    archiveBytes=nextBytes
    archiveNeedsCompaction=false
    archivedStatic[root]=record -- Đặt bản phục hồi trước khi giải phóng part gốc.
    deepMetrics.archivedNodes+=record.nodes-1
    deepMetrics.archiveRawBytes+=record.rawBytes
    deepMetrics.archivePackedBytes+=#record.data
    for _,child in ipairs(root:GetChildren()) do child:Destroy() end
    return true
end
local function forgetArchivedRoot(root)
    local record=archivedStatic[root]
    if not record then return end
    archivedStatic[root]=nil
    deepMetrics.archivedNodes-=record.nodes-1
    deepMetrics.archiveRawBytes-=record.rawBytes
    deepMetrics.archivePackedBytes-=#record.data
    archiveNeedsCompaction=true
    if next(archivedStatic)==nil then
        archiveBytes="DUY_DUY_SCENE_ARCHIVE_V1\n";archiveNeedsCompaction=false
    end
end
local function restoreArchivedRoot(root)
    local record=archivedStatic[root]
    if not record then return true end
    local ok,copy=pcall(sceneCodec.unpack,record)
    if not ok then warn("[Super Optimize] Không giải nén được cảnh: "..tostring(copy));return false end
    local primary=copy:IsA("Model") and copy.PrimaryPart
    local pivot=copy:IsA("Model") and copy.WorldPivot
    for _,child in ipairs(copy:GetChildren()) do child.Parent=root end
    if root:IsA("Model") then root.PrimaryPart=primary;root.WorldPivot=pivot end
    copy:Destroy()
    forgetArchivedRoot(root)
    return true
end
local function restoreGeometry(plotsOnly)
    for instance,parent in pairs(parkedGeometry) do
        if plotsOnly and parent.Name~="Plots"and instance.Name~="Instances"then continue end
        if not restoreArchivedRoot(instance) then continue end
        releaseSceneProxy(instance)
        -- Map/world cũ đã unload: không dựng lại geometry của world đó.
        if instance.Parent==sceneVault then
            if hasLiveSceneParent(parent) then
                pcall(function()instance.Parent=parent end)
            else pcall(function()instance:Destroy()end) end
        end
        parkedGeometry[instance]=nil
    end
    local count=0;for _ in pairs(parkedGeometry) do count+=1 end
    deepMetrics.parked=count
end

-- [RANK-SUPER-CALLBACKS] Danh sách callback chỉ hiển thị; không tắt cả LocalScript.
-- Chỉ thêm nguồn sau khi đã đọc callback của game, không dùng tên gần giống.
local cosmeticCallbackSources = {
    -- Native v640: chỉ UI/hoạt ảnh trứng trưng bày, không gửi hatch/nhận pet.
    ["Scripts.GUIs.Leveling XP Bar"]={[99]=true},
    ["Scripts.GUIs.Wings HUD"]={[54]=true},
    ["Scripts.GUIs.Ultimates HUD"]={[237]=true},
    ["Scripts.GUIs.Inventory"]={[562]=true,[3437]=true},
    ["Scripts.GUIs.Ranks"]={[990]=true},
    ["Scripts.GUIs.Teleport Map V2"]={[1195]=true},
    ["Scripts.GUIs.Bottom Buttons"]={[404]=true},
    ["Scripts.GUIs.Achievements"]={[409]=true},
    ["Scripts.Game.CustomEggs Frontend"]={[268]=true,[318]=true},
    -- Hotbar Farming: dirty UI/drag gradient; worker riêng được dừng ở dưới.
    ["Scripts.Game.Farming.Farm Hotbar & Inventory"]={[435]=true,[444]=true},
    -- Native v652: dựng lại icon khi kho đổi và hiệu ứng drag; không nhận vật phẩm.
    ["Scripts.Game.Hotbar (Main Game)"]={[601]=true},
    -- Dòng khai báo callback native v1216; khác phiên bản thì bỏ qua thay vì đoán.
    ["Scripts.Game.Lighting Manager"]={[78]=true},
    ["Scripts.Game.Machine Animations.Gold Machine Anim"]={[43]=true},
    ["Scripts.Game.Machine Animations.Index Machine Anim"]={[76]=true},
    ["Scripts.Game.Machine Animations.Item Creator Anim"]={[41]=true},
}
local cosmeticModuleSources = {
    -- Chỉ phần màu/particle/serial FX. Giữ exportParallel, bulkMove và PlayerPet.
    ["ReplicatedStorage.Library.Client.CustomPet"]={[3866]=true},
}
local function restoreCallbacks()
    for connection in pairs(suspendedCallbacks) do
        if connection.Connected~=false then pcall(function()connection:Enable()end) end
        suspendedCallbacks[connection]=nil
    end
    deepMetrics.suspended=0
end
local function suspendCosmeticCallbacks(alive)
    if type(getconnections)~="function" or not debug or type(debug.info)~="function" then return true end
    local prefix="Players."..localPlayer.Name..".PlayerScripts."
    for _,signal in ipairs({runService.Heartbeat,runService.RenderStepped}) do
        local ok,items=pcall(getconnections,signal)
        if ok then for _,connection in ipairs(items) do
            if not optimizePacing.Check(alive)then return false end
            local fn=connection.Function
            if connection.Enabled==true and not suspendedCallbacks[connection] and type(fn)=="function" then
                local got,source=pcall(function()return debug.info(fn,"s")end)
                local suffix=got and source:sub(1,#prefix)==prefix and source:sub(#prefix+1)
                local allowed=suffix and cosmeticCallbackSources[suffix] or (got and cosmeticModuleSources[source])
                if allowed and allowed[debug.info(fn,"l")] then
                    local disabled=pcall(function()connection:Disable()end)
                    if disabled then suspendedCallbacks[connection]=true;deepMetrics.suspended+=1 end
                end
            end
        end end
    end
    return true
end
local function stopDeepOptimize()
    deepStarted=false
    deepGeneration+=1
    deepMetrics.setupReady=false
    deepMetrics.callbacksReady=false
    deepMetrics.reconciling=false
    if nativeVisuals then nativeVisuals.Stop();nativeVisuals=nil end
    if deepJob then pcall(task.cancel,deepJob);deepJob=nil end
    for _,connection in ipairs(deepConnections)do connection:Disconnect()end
    table.clear(deepConnections)
    for timer in pairs(deepTimers)do pcall(task.cancel,timer)end
    table.clear(deepTimers)
    scheduleDeepReconcile=nil
    if sceneEnterConnection then sceneEnterConnection:Disconnect();sceneEnterConnection=nil end
    for instance in pairs(effectGuards)do removeEffectGuard(instance)end
    restoreCallbacks()
    restoreGeometry()
    table.clear(watchedEffects)
    if nativeVariables then applyProperties(nativeVariables,{})end
    if nativeOrb then applyProperties(nativeOrb,{})end
    if nativeWorldFX then applyProperties(nativeWorldFX,{})end
    table.clear(pendingCosmetics)
    for script in pairs(disabledGuiScripts)do applyProperties(script,{})end
    table.clear(disabledGuiScripts)
    deepMetrics.disabledGuiScripts=0
    for script in pairs(disabledBackgroundScripts)do applyProperties(script,{})end
    table.clear(disabledBackgroundScripts)
    deepMetrics.disabledBackgroundScripts=0
    deepMetrics.nativePotato=false
end
local function startDeepOptimize()
    if deepStarted then return end
    deepStarted=true
    deepGeneration+=1
    local generation=deepGeneration
    local function alive()return controller.active and states.super and deepStarted and deepGeneration==generation end
    deepMetrics.setupReady=false
    deepMetrics.callbacksReady=false
    -- Worker nhường CPU có kiểm tra generation; OFF/re-exec không tiếp tục sửa bản mới.
    task.defer(function()
    local success,problem=pcall(function()
    if not optimizePacing.Check(alive,true)then return end
    local visuals=moduleFactories.rankVisuals(alive,deepMetrics)
    if not alive()then visuals.Stop();return end
    nativeVisuals=visuals
    if sceneInstancing.InstanceGlobalEnter then
        sceneEnterConnection=sceneInstancing.InstanceGlobalEnter:Connect(function()restoreGeometry(true)end)
    end
    local function connect(signal,fn)
        local connection=signal:Connect(fn)
        deepConnections[#deepConnections+1]=connection
        return connection
    end
    local scripts=localPlayer:FindFirstChild("PlayerScripts")
    scripts=scripts and scripts:FindFirstChild("Scripts")
    local guiScripts=scripts and scripts:FindFirstChild("GUIs")
    local function disableGuiScript(script)
        if script:IsA("LocalScript")and not disabledGuiScripts[script]then
            disabledGuiScripts[script]=true
            applyProperties(script,{Disabled=true})
            deepMetrics.disabledGuiScripts=(deepMetrics.disabledGuiScripts or 0)+1
        end
    end
    if guiScripts then
        connect(guiScripts.DescendantAdded,disableGuiScript)
        if not optimizePacing.Walk(guiScripts,disableGuiScript,alive)then return end
    end
    -- [OPT-BACKGROUND-SCRIPTS] Mã đã đọc: UI hotbar Farming có while task.wait().
    -- Rank dùng Save/remote, không dùng UI này. Không mở rộng theo tên gần giống.
    local gameScripts=scripts and scripts:FindFirstChild("Game")
    local function disableBackgroundScript(script)
        local parent=script.Parent
        if script:IsA("LocalScript")and script.Name=="Farm Hotbar & Inventory"
            and parent and parent.Name=="Farming"and parent.Parent==gameScripts
            and not disabledBackgroundScripts[script]then
            disabledBackgroundScripts[script]=true
            applyProperties(script,{Disabled=true})
            deepMetrics.disabledBackgroundScripts=(deepMetrics.disabledBackgroundScripts or 0)+1
        end
    end
    if gameScripts then
        local farming=gameScripts:FindFirstChild("Farming")
        if farming then for _,script in ipairs(farming:GetChildren())do disableBackgroundScript(script)end end
        connect(gameScripts.DescendantAdded,disableBackgroundScript)
    end
    local playerConnections={}
    local function preparePlayer(player)
        if player==localPlayer or playerConnections[player]then return end
        playerConnections[player]=connect(player.CharacterAdded,function(character)
            task.defer(function()
                if controller.active and states.super and character.Parent==workspace then parkGeometry(character)end
            end)
        end)
        if player.Character then parkGeometry(player.Character)end
    end
    local ok,value=pcall(function()return require(game.ReplicatedStorage.Library.Variables)end)
    if not alive()then return end
    if ok and type(value)=="table"then
        nativeVariables=value;applyProperties(nativeVariables,{PotatoMode=true})
        deepMetrics.nativePotato=nativeVariables.PotatoMode==true
    end
    local fxOK,fx=pcall(function()return require(game.ReplicatedStorage.Library.Client.WorldFX)end)
    if not alive()then return end
    if fxOK and type(fx)=="table"then
        nativeWorldFX=fx;worldFXOverrides={}
        local function skipWorldFX()deepMetrics.blockedWorldFX+=1 end
        for _,name in ipairs({"AddCurrency","Damage","RewardBillboard","Poof","SmallPuff"})do
            if type(fx[name])=="function"then worldFXOverrides[name]=skipWorldFX end
        end
        applyProperties(nativeWorldFX,worldFXOverrides)
    end
    local orbOK,orbClass=pcall(function()return require(game.ReplicatedStorage.Library.Client.OrbCmds.Orb)end)
    if not alive()then return end
    if orbOK and type(orbClass)=="table"and type(orbClass.Collect)=="function"
        and type(orbClass.RenderParticles)=="function"then
        nativeOrb=orbClass
        local originalCollect=orbClass.Collect
        orbVisualOverrides={RenderParticles=function()end,Collect=function(self,target,position,silent)
            return originalCollect(self,target,position,states.super or silent)
        end}
        applyProperties(nativeOrb,orbVisualOverrides)
    end
    local function reconcile()
        -- Nén chỉ tiết kiệm bộ nhớ: chờ xong bước dọn bắt buộc/sàn/CoreGui,
        -- rồi chạy nền. Không giữ UI/farm ở trạng thái chờ nén cả bản đồ.
        if not initialSweepDone or not deepMetrics.setupReady or not deepMetrics.callbacksReady
            or(controller.CanArchive and not controller.CanArchive())then
            scheduleDeepReconcile(.5);return
        end
        deepMetrics.reconciles=(deepMetrics.reconciles or 0)+1
        -- Only records touched by reparent/unload; no Workspace, player or emitter rescan.
        for instance,parent in pairs(parkedGeometry)do
            if instance.Parent~=sceneVault or not hasLiveSceneParent(parent)then
                forgetArchivedRoot(instance);releaseSceneProxy(instance)
                parkedGeometry[instance]=nil;deepMetrics.parked-=1
                if instance.Parent==sceneVault then pcall(function()instance:Destroy()end)end
            end
        end
        if not sceneCodec.available then return end
        for root,parent in pairs(parkedGeometry)do
            if not archiveAttempted[root]and isStaticArchiveContext(root,parent)then
                archiveStaticRoot(root,parent,alive)
                -- Một root/lượt; codec cũng nhường CPU giữa các node/property.
                scheduleDeepReconcile(.5)
                break
            end
        end
    end
    local pendingReconcile,reconcileAgain=false,false
    scheduleDeepReconcile=function(delay)
        if not alive()then return end
        if pendingReconcile then reconcileAgain=true;return end
        pendingReconcile=true
        deepJob=task.delay(delay or .5,function()
            deepJob=nil
            if not alive()then return end
            deepMetrics.reconciling=true
            local success,problem=pcall(reconcile)
            if not alive()then return end
            pendingReconcile=false
            deepMetrics.reconciling=false
            if not success then
                local message=tostring(problem)
                if deepMetrics.lastError~=message then
                    deepMetrics.lastError=message;warn("[Super Optimize] Reconcile: "..message)
                end
            end
            if reconcileAgain then reconcileAgain=false;scheduleDeepReconcile(.5)end
        end)
    end
    local function debrisHost(host)
        -- Native names hosts after parenting; inspect once after that construction turn.
        task.defer(function()
            if controller.active and states.super and host.Parent then
                trackCosmeticHost(host);parkGeometry(host)
            end
        end)
    end
    local debris=workspace:FindFirstChild("__DEBRIS")
    if debris then
        connect(debris.ChildAdded,debrisHost)
        for _,host in ipairs(debris:GetChildren())do
            if not optimizePacing.Check(alive)then return end
            trackCosmeticHost(host);parkGeometry(host)
        end
    end
    connect(workspace.ChildAdded,function(root)
        if root.Name=="__DEBRIS"then connect(root.ChildAdded,debrisHost)end
        if root.Name:match("^Map%d*$")and nativeVariables then
            applyProperties(nativeVariables,{PotatoMode=true})
        end
    end)
    connect(sceneVault.ChildRemoved,function(instance)
        if parkedGeometry[instance]then
            forgetArchivedRoot(instance);releaseSceneProxy(instance)
            parkedGeometry[instance]=nil;deepMetrics.parked-=1
        end
    end)
    -- Unload events are batched into one reconciliation after the removal finishes.
    connect(workspace.ChildRemoved,function(root)
        if root.Name:match("^Map%d*$")then scheduleDeepReconcile()end
    end)
    connect(players.PlayerAdded,preparePlayer)
    connect(players.PlayerRemoving,function(player)
        local connection=playerConnections[player]
        if not connection then return end
        connection:Disconnect();playerConnections[player]=nil
        local index=table.find(deepConnections,connection)
        if index then table.remove(deepConnections,index)end
    end)
    for _,player in ipairs(players:GetPlayers())do
        if not optimizePacing.Check(alive)then return end
        preparePlayer(player)
    end
    if suspendCosmeticCallbacks(alive)==false then return end
    if not alive()then return end
    if nativeVisuals.RefreshCallbacks()==false then return end
    -- One late-startup pass catches GUI callbacks registered while modules were loading.
    local timer
    timer=task.delay(3,function()
        deepTimers[timer]=nil
        if alive()then
            if suspendCosmeticCallbacks(alive)==false then return end
            if not alive()then return end
            if nativeVisuals and nativeVisuals.RefreshCallbacks()==false then return end
            if not alive()then return end
            deepMetrics.callbacksReady=true
        end
    end)
    deepTimers[timer]=true
    scheduleDeepReconcile()
    end)
    if alive()then
        deepMetrics.setupReady=success
        if not success then initialSweepError=tostring(problem)end
    end
    end)
end
controller.deepMetrics=deepMetrics

-- [OPT-RENDER] Nhiều caller dùng chung quyền tắt cảnh 3D.
local function requestRendering(owner, off)
    if not controller.active then
        local current = environment.DuyDuyRankOptimize
        if current and current ~= controller then return current.requestRendering(owner, off) end
        return false
    end
    session.renderOwners[owner] = off and true or nil
    local disabled = next(session.renderOwners) ~= nil
    if session.renderDisabled == disabled then return true end
    local ok, problem = pcall(function() runService:Set3dRenderingEnabled(not disabled) end)
    if ok then session.renderDisabled = disabled
    elseif controller.renderError ~= tostring(problem) then
        controller.renderError = tostring(problem)
        warn("[Super Optimize] Tắt cảnh 3D không khả dụng, dùng bộ lọc hiển thị: " .. controller.renderError)
    end
    return ok
end
controller.requestRendering = requestRendering

local function applyGlobalSettings()
    local values = {}
    if states.super or states.lootBoxes then values.FogStart, values.FogEnd = 0, 1000000 end
    if states.super then
        values.GlobalShadows, values.ShadowSoftness = false, 0
        values.EnvironmentDiffuseScale, values.EnvironmentSpecularScale = 0, 0
    end
    applyProperties(lighting, values)
    -- [OPT-PRESENTATION] Presentation only; never stop Sound/Ended or alter physics.
    applyProperties(soundService, states.super and {
        AmbientReverb=Enum.ReverbType.NoReverb, DopplerScale=0,
        AcousticSimulationEnabled=false,
    } or {})
    local ok, rendering = pcall(function() return settings().Rendering end)
    if ok then
        applyProperties(rendering, states.super and {
            QualityLevel=Enum.QualityLevel.Level01,
            MeshPartDetailLevel=Enum.MeshPartDetailLevel.Level01,
        } or {})
    end
    local got, userSettings = pcall(function() return UserSettings():GetService("UserGameSettings") end)
    if got then
        applyProperties(userSettings, states.super and {
            SavedQualityLevel=Enum.SavedQualitySetting.QualityLevel1,
            ReducedMotion=true, VignetteEnabled=false,
        } or {})
    end
end

local function anyVisual()
    return states.super or states.objects or states.lootBoxes
end

local function enqueue(instance)
    if pending[instance] then return end
    last += 1
    pending[instance], queue[last] = true, instance
end

local function nextQueuedVisual()
    if first>last then return nil end
    local instance=queue[first]
    queue[first]=nil
    pending[instance]=nil
    first+=1
    if first>last then first,last=1,0 end
    return instance
end

-- Duyệt theo nhánh, chỉ giữ các danh sách con ở những tầng đang đi qua.
-- Vật thể đi qua trong lượt đầu không cần bản ghi riêng trong hàng đợi.
local function nextScanVisual()
    while #scanStack>0 do
        local children=scanStack[#scanStack]
        local instance=table.remove(children)
        if #children==0 then table.remove(scanStack) end
        if instance then return instance end
    end
    return nil
end

local visualClasses={}
local function hasVisualProperties(instance)
    local class=instance.ClassName
    local supported=visualClasses[class]
    if supported==nil then
        supported=instance:IsA("BasePart") or instance:IsA("Terrain") or instance:IsA("Decal")
            or instance:IsA("Texture") or instance:IsA("Sky") or isWorldEffect(instance)
        visualClasses[class]=supported
    end
    return supported
end

local function processOne(instance)
    -- Lighting có bộ thuộc tính toàn cục riêng, không phục hồi trong lượt quét cảnh.
    if instance == lighting then return false end
    if states.super then trackCosmeticHost(instance) end
    if parkGeometry(instance) then return true end
    if not originals[instance] and not hasVisualProperties(instance) then return false end
    if states.objects and not states.super and instance:IsA("BasePart") then
        local object = getZoneObject(instance)
        if object then ensureObjectBox(object) end
    end
    setLocalHidden(instance, shouldHide(instance))
    if states.super and isWorldEffect(instance) then
        local ok=readProperty(instance,"Enabled")
        if ok and not isPortalParticle(instance)then guardReactivatedEffect(instance)end
    end
    return false
end

local function refreshEventVisuals()
    local shared = controller.shared
    local feature = shared and shared.EventOptimize
    if feature and type(feature.refresh) == "function" then feature.refresh() end
end

local function processVisualEntry(object, walk)
    if walk and object~=workspace and object~=lighting
        and not object:IsDescendantOf(workspace) and not object:IsDescendantOf(lighting) then return end
    if object.Parent then
        local parked=processOne(object)
        if walk and not parked then
            local children=object:GetChildren()
            if #children>0 then scanStack[#scanStack+1]=children end
        end
    elseif originals[object] then
        applyProperties(object,noVisualChanges)
    end
end

local function startProcessing()
    if processing then return end
    processing = true
    task.defer(function()
        local lastError
        local function alive()return controller.active end
        while controller.active and (first<=last or #scanStack>0) do
            local startup=not initialSweepDone
            local pace=optimizePacing.Metrics()
            for step=1,pace.stepLimit do
                if not optimizePacing.Check(alive)then break end
                -- Dành lượt định kỳ cho thay đổi mới trong khi quét cảnh ban đầu.
                local object,walk
                if step%4==1 then object=nextQueuedVisual() end
                if not object then object=nextScanVisual();walk=object~=nil end
                if not object then object=nextQueuedVisual() end
                if not object then break end
                local ok, problem=pcall(processVisualEntry,object,walk)
                if not ok and tostring(problem)~=lastError then
                    if startup then initialSweepError=tostring(problem)end
                    lastError=tostring(problem)
                    warn("[Optimize] " .. lastError)
                end
            end
            if first<=last or #scanStack>0 then
                if not optimizePacing.Check(alive,true)then break end
            end
        end
        table.clear(queue);table.clear(pending);table.clear(scanStack)
        first,last,processing=1,0,false
        initialSweepDone=true
        if controller.active and controller.refreshEvent and not states.super then
            controller.refreshEvent = false
            refreshEventVisuals()
        end
    end)
end

local function disconnectWatches()
    for _, connection in ipairs(connections) do connection:Disconnect() end
    table.clear(connections)
end

-- ScreenGui được quản lý riêng trong suppressGameUI. Bộ lọc cảnh chỉ dùng Workspace và Lighting.
local visualRoots={workspace,lighting}
local function watchRoots()
    if #connections>0 or not anyVisual() then return end
    for _, root in ipairs(visualRoots) do
        connections[#connections+1]=root.DescendantAdded:Connect(function(instance)
            if not controller.active or not anyVisual() then return end
            if not originals[instance] and not hasVisualProperties(instance)
                and not (states.super and (isExteriorRoot(instance) or isRankSceneryRoot(instance) or isOtherCharacter(instance))) then return end
            enqueue(instance)
            startProcessing()
        end)
    end
    connections[#connections+1]=workspace.DescendantRemoving:Connect(function(instance)
        if states.super and scheduleDeepReconcile and (instance.Name=="PARTS" or instance.Name=="PARTS_LOD"
            or instance.Name=="INTERACT" or isMapZone(instance))then scheduleDeepReconcile()end
        removeEffectGuard(instance)
        watchedEffects[instance]=nil
        if objectBoxes[instance] then removeObjectBox(instance) end
        if originals[instance] then
            -- Trả thuộc tính ngay khi object rời scope, không giữ object đã bị game dọn.
            applyProperties(instance,{})
        end
    end)
end

-- Chỉ quét khi đổi trạng thái; xử lý theo lô, không quét lại toàn map mỗi frame.
local function refreshVisuals()
    table.clear(scanStack)
    initialSweepDone=not anyVisual()
    initialSweepError=nil
    if anyVisual() then
        watchRoots()
        scanStack[1]=table.clone(visualRoots)
    else
        disconnectWatches()
        for instance in pairs(originals) do enqueue(instance) end
    end
    applyGlobalSettings()
    startProcessing()
end

-- Đồng bộ tùy chọn Item Popups theo Super Optimize.
syncItemPopups = function()
    if session.popupBusy then return end
    if not states.super and session.itemPopupOriginal == nil then return end
    session.popupBusy = true
    task.defer(function()
        local ok, err = pcall(function()
            local library = game:GetService("ReplicatedStorage").Library
            local settings = require(library.Client.SettingsCmds)
            local save = require(library.Client.Save)
            local network = require(library.Client.Network)
            local key = "ItemNotifications"
            local options = require(library.Shared.Variables).SettingsInfo[key].options
            local off = assert(table.find(options, "Off"), "Không tìm thấy tùy chọn Off")
            local current = settings.GetValue(key)
            assert(options[current], "Chưa đọc được Item Popups")

            -- Remote của menu chỉ chuyển sang lựa chọn kế tiếp trong vòng.
            local attempts = 0
            local lastTarget
            while true do
                local owner=environment.DuyDuyRankOptimize
                local on=owner and owner.active and owner.states.super
                if on and session.itemPopupOriginal == nil then session.itemPopupOriginal = current end
                local target = on and off or session.itemPopupOriginal
                if not target or current == target then
                    if not on then session.itemPopupOriginal = nil end
                    return
                end
                if target ~= lastTarget then
                    lastTarget = target
                    attempts = 0
                end
                assert(attempts < #options, "Không chuyển được Item Popups tới lựa chọn yêu cầu")
                attempts += 1
                local success, reason, newValue = network.Invoke("Toggle Setting", key)
                assert(success and options[newValue], reason or "Game từ chối đổi Item Popups")
                current = newValue
                local data = save.Get()
                if data and data.Settings then data.Settings[key] = current end
                if current ~= target then task.wait(0.2) end
            end
        end)
        session.popupBusy = false
        if not ok then warn("[Super Optimize] Item Popups: " .. tostring(err)) end
    end)
end

-- Áp dụng thay đổi trạng thái của một toggle Optimize.
local function updateState(key, enabled)
    if not controller.active then return end
    enabled = enabled == true
    if states[key] == enabled then return end
    states[key] = enabled
    -- Super đã bao phủ hai bộ lọc nhẹ. Áp lựa chọn đó khi tắt Super.
    if states.super and key ~= "super" then return end
    if key == "objects" or key == "super" then
        if states.objects and not states.super then
            task.defer(connectObjectDamage)
        else
            if damageConnection then damageConnection:Disconnect(); damageConnection = nil end
            for object in pairs(objectBoxes) do removeObjectBox(object) end
        end
    end
    if key == "super" then
        if enabled then startDeepOptimize() else stopDeepOptimize() end
        controller.refreshEvent = not enabled
        requestRendering("super", enabled)
        syncItemPopups()
    end
    refreshVisuals()
end

features.OptimizeDisableLootBoxes = {
    duy = function(enabled)
        updateState("lootBoxes", enabled)
    end,
}

features.OptimizeDisableObjects = {
    duy = function(enabled)
        updateState("objects", enabled)
    end,
}

features.OptimizeSuper = {
    requestRendering = requestRendering,
    duy = function(enabled, shared)
        if shared then controller.shared = shared end
        updateState("super", enabled)
    end,
}

-- [OPT-FPS-GOVERNOR] 12 at startup/settle, 8 steady; no global setfpscap hook.
local fpsTarget = 12
local previousFpsCap
local fpsEnabled = false
local setFpsCap = setfpscap or set_fps_cap
local getFpsCap = getfpscap or get_fps_cap
local fpsJob
local fpsConnections={}
local fpsBoostUntil=0
local fpsBootAt=0
local lastFpsApplied
local fpsError

local function readFpsCap()
    if type(getFpsCap)~="function"then return nil end
    local ok,value=pcall(getFpsCap)
    if ok and type(value)=="number"and value>=0 then return value end
end

local function desiredFpsCap()
    local now=os.clock()
    if now<fpsBoostUntil or not localPlayer.Character
        or(localPlayer:GetAttribute("__LOADED")~=true and now-fpsBootAt<180)then
        return fpsTarget
    end
    return math.min(8,fpsTarget)
end

-- Áp dụng giới hạn FPS qua API của executor.
local function applyFpsCap(value)
    if type(setFpsCap) ~= "function" then
        if fpsError~="unsupported"then warn("[FPS Limit] Executor không hỗ trợ giới hạn FPS")end
        fpsError="unsupported"
        return false
    end
    local ok, err = pcall(setFpsCap, value)
    if ok then lastFpsApplied=value;fpsError=nil
    elseif fpsError~=tostring(err)then fpsError=tostring(err);warn("[FPS Limit] "..fpsError)end
    return ok
end

local function stopFpsGovernor()
    fpsEnabled=false
    if fpsJob then pcall(task.cancel,fpsJob);fpsJob=nil end
    for _,connection in ipairs(fpsConnections)do connection:Disconnect()end
    table.clear(fpsConnections)
end

local function refreshFpsCap()
    if controller.active and fpsEnabled then
        local wanted=desiredFpsCap()
        if readFpsCap()~=wanted then return applyFpsCap(wanted)end
        return true
    end
end

features.OptimizeFpsLimit = {
    setTarget = function(value)
        if not controller.active then return false end
        local fps = tonumber(value)
        if not fps or fps < 1 or fps > 2000 or fps % 1 ~= 0 then
            warn("[FPS Limit] Nhập số nguyên từ 1 đến 2000")
            return false
        end
        fpsTarget = fps
        if fpsEnabled then refreshFpsCap()end
        return true
    end,
    duy = function(enabled)
        if not controller.active or enabled == fpsEnabled then return end
        if enabled then
            local saved=readFpsCap()or 0
            fpsBootAt=os.clock();fpsBoostUntil=fpsBootAt+150
            if applyFpsCap(fpsTarget) then
                previousFpsCap = saved
                fpsEnabled = true
                local function boost()
                    if not controller.active or not fpsEnabled then return end
                    fpsBoostUntil=math.max(fpsBoostUntil,os.clock()+30)
                    refreshFpsCap()
                end
                fpsConnections[#fpsConnections+1]=localPlayer.CharacterAdded:Connect(boost)
                fpsConnections[#fpsConnections+1]=localPlayer.OnTeleport:Connect(boost)
                fpsJob=task.spawn(function()
                    while controller.active and fpsEnabled do
                        task.wait(5)
                        if controller.active and fpsEnabled then refreshFpsCap()end
                    end
                end)
            end
        else
            -- Don't overwrite a cap another script changed after our last write.
            local current=readFpsCap()
            local owned=current==nil or current==lastFpsApplied
            stopFpsGovernor()
            if owned and previousFpsCap~=nil then applyFpsCap(previousFpsCap)end
            previousFpsCap = nil
            lastFpsApplied=nil
        end
    end,
}

controller.states=states
-- [OPT-STARTUP] Chỉ phản ánh trạng thái, không quét cây để kiểm tra sẵn sàng.
controller.StartupState=function()
    local ready=not anyVisual()or(initialSweepDone and not processing
        and(not states.super or(deepMetrics.setupReady==true and deepMetrics.callbacksReady==true)))
    return {ready=ready,active=controller.active,error=initialSweepError,
        visualPending=math.max(0,last-first+1),scanning=#scanStack>0,
        callbacksReady=not states.super or deepMetrics.callbacksReady==true,
        archivePending=deepJob~=nil or deepMetrics.reconciling==true,pacing=optimizePacing.Metrics()}
end
controller.stop=function()
    if not controller.active then return end
    states.super,states.objects,states.lootBoxes=false,false,false
    disconnectWatches()
    stopDeepOptimize()
    if #sceneVault:GetChildren()==0 then sceneVault:Destroy() end
    if damageConnection then damageConnection:Disconnect();damageConnection=nil end
    for object in pairs(objectBoxes) do removeObjectBox(object) end
    for instance in pairs(originals) do applyProperties(instance,{}) end
    refreshEventVisuals()
    table.clear(queue);table.clear(pending);table.clear(scanStack)
    first,last=1,0
    requestRendering("super",false)
    syncItemPopups()
    features.OptimizeFpsLimit.duy(false)
    controller.active=false
end
environment.DuyDuyRankOptimize=controller

return features

end

-- ==================== LIFE: CẤU HÌNH / VÒNG ĐỜI ====================
-- ANTI-AFK: luôn bật, không có control/launcher flag để tắt.
local antiAfkStop
local function startAntiAfk()
 local env=getgenv()
 if type(env.DuyDuyRankAntiAfk)=="function" then env.DuyDuyRankAntiAfk() end
 local input=game:GetService("UserInputService")
 local player=game:GetService("Players").LocalPlayer
 local active=true
 local connections={}
 local pulse,release
 local methods={}
 local status={attempts=0,confirmed=0,lastInputAt=os.clock(),lastEngineIdle=0}
 env.DuyDuyRankAntiAfkStatus=status
 local function add(name,prepare)
  methods[#methods+1]={name=name,prepare=prepare}
 end
 -- Ưu tiên input bên trong client, kể cả mobile/cửa sổ nền.
 local ok,virtual=pcall(function()return input:CreateVirtualInput()end)
 if ok and virtual then
  add("VirtualInput",function()
   if input:GetFocusedTextBox() then return end
   return function(down)virtual:SendKey(down,Enum.KeyCode.Space,false)end
  end)
 end
 local managerOk,manager=pcall(function()return game:GetService("VirtualInputManager")end)
 if managerOk and manager then
  add("VirtualInputManager",function()
   if input:GetFocusedTextBox() then return end
   return function(down)manager:SendKeyEvent(down,Enum.KeyCode.Space,false,game)end
  end)
 end
 local userOk,user=pcall(function()return game:GetService("VirtualUser")end)
 if userOk and user then
  add("VirtualUser",function()
   local camera=workspace.CurrentCamera
   if not camera then return end
   user:CaptureController()
   return function(down)
    if down then user:Button2Down(Vector2.new(0,0),camera.CFrame)
    else user:Button2Up(Vector2.new(0,0),camera.CFrame) end
   end
  end)
 end
 if type(keypress)=="function" and type(keyrelease)=="function" then
  add("Native",function()
   if input:GetFocusedTextBox() or (type(isrbxactive)=="function" and not isrbxactive()) then return end
   return function(down)if down then keypress(0x20) else keyrelease(0x20) end end
  end)
 end
 local function observed(event)
  -- Cùng nhóm input mà EngineIdleRule của game chấp nhận; không tính di chuột.
  local kind=event.UserInputType
  if kind==Enum.UserInputType.Keyboard or kind==Enum.UserInputType.Touch
   or kind==Enum.UserInputType.MouseButton1 or kind==Enum.UserInputType.MouseButton2
   or kind==Enum.UserInputType.MouseButton3 then
   status.lastInputAt=os.clock()
   status.confirmed+=1
  end
 end
 connections[#connections+1]=input.InputBegan:Connect(observed)
 local nextInput=os.clock()+30
 local function cleanup()
  active=false
  for _,connection in ipairs(connections)do connection:Disconnect()end
  table.clear(connections)
  if pulse then pcall(task.cancel,pulse);pulse=nil end
  if release then pcall(release,false);release=nil end
  status.stopped=true
  if env.DuyDuyRankAntiAfk==cleanup then env.DuyDuyRankAntiAfk=nil end
 end
 antiAfkStop=cleanup;env.DuyDuyRankAntiAfk=cleanup
 connections[#connections+1]=player.Idled:Connect(function(seconds)
  status.lastEngineIdle=seconds
  nextInput=0 -- Cần thử lại dù API lần trước không ném lỗi.
 end)
 local preferred=1
 local warned=false
 connections[#connections+1]=game:GetService("RunService").Heartbeat:Connect(function()
  if not active or pulse or os.clock()<nextInput then return end
  nextInput=os.clock()+30
  pulse=task.defer(function()
   if release then
    local released=pcall(release,false)
    if not released then nextInput=os.clock()+10;pulse=nil;return end
    release=nil
   end
   local confirmed=false
   for offset=0,#methods-1 do
    if not active then break end
    local index=(preferred+offset-1)%#methods+1
    local method=methods[index]
    local ready,send=pcall(method.prepare)
    if ready and send then
     local before=status.confirmed
     status.attempts+=1;status.method=method.name
     release=send
     local down=pcall(send,true)
     if down then task.wait(0.08)end
     local up=pcall(send,false)
     if up or not down then release=nil end
     if down and up then
      task.wait(0.25)
      if status.confirmed>before then
       preferred=index;confirmed=true;warned=false;break
      end
     end
     if down and not up then break end -- Không chồng phương thức khi chưa nhả được phím.
    end
   end
   status.inputConfirmed=confirmed
   if not confirmed then
    nextInput=os.clock()+10
    if not warned then
     warned=true
     warn("[Duy Duy / Anti-AFK] Chưa xác nhận input được Roblox ghi nhận; executor có thể không hỗ trợ. Sẽ thử lại.")
    end
   end
   pulse=nil
  end)
 end)
end
-- ==================== HATCH FX / ALWAYS ON ====================
-- Chỉ bỏ trình diễn; callback native vẫn xử lý pet, MN_Sweep và CompletedHatching.
local fastHatchStop
local function startFastHatch()
    local environment=getgenv()
    local previous=environment.DuyDuyRankHatchFX
    if type(previous)=="table"and type(previous.Stop)=="function"then previous.Stop()end
    local control={active=true,skipped=0,status="waiting_frontend"}
    local ownedEnv,original,wrapper
    local function stop()
        control.active=false
        if control.thread then pcall(task.cancel,control.thread);control.thread=nil end
        if ownedEnv and ownedEnv.PlayNormalEggAnimation==wrapper then
            ownedEnv.PlayNormalEggAnimation=original
        end
        control.status="stopped"
    end
    control.Stop=stop
    environment.DuyDuyRankHatchFX=control
    fastHatchStop=stop
    local function candidateEnvironment()
        -- getsenv có thể trả bảng rỗng trên một số executor/client.
        -- Environment của callback network là đường gọi thật đã xác minh.
        if type(getconnections)=="function"and type(getfenv)=="function"then
            local ok,connections=pcall(function()
                local library=game:GetService("ReplicatedStorage"):FindFirstChild("Library")
                local network=library and require(library.Client.Network)
                return network and getconnections(network.Fired("Eggs_PlayOpenAnimation"))
            end)
            if ok then
                for _,connection in ipairs(connections or {})do
                    local fn=connection.Function
                    if type(fn)=="function"then
                        local okEnv,e=pcall(getfenv,fn)
                        if okEnv and type(e)=="table"and type(e.PlayNormalEggAnimation)=="function"then return e end
                    end
                end
            end
        end
        if type(getsenv)=="function"then
            local player=game:GetService("Players").LocalPlayer
            local scripts=player and player:FindFirstChild("PlayerScripts")
            scripts=scripts and scripts:FindFirstChild("Scripts")
            scripts=scripts and scripts:FindFirstChild("Game")
            local frontend=scripts and scripts:FindFirstChild("Egg Opening Frontend")
            if frontend then
                local ok,e=pcall(getsenv,frontend)
                if ok and type(e)=="table"and type(e.PlayNormalEggAnimation)=="function"then return e end
            end
        end
    end
    local function install()
        local e=candidateEnvironment()
        if not e then return false end
        local saved=e.PlayNormalEggAnimation
        wrapper=function(...)
            if not control.active then return saved(...)end
            control.skipped+=1
        end
        original=saved;ownedEnv=e
        e.PlayNormalEggAnimation=wrapper
        control.status="ready"
        return true
    end
    local installedOK,installed=pcall(install)
    if installedOK and installed then return end
    control.thread=task.defer(function()
        local attempts=0
        while control.active do
            attempts+=1
            local ok,installed=pcall(install)
            if ok and installed then control.thread=nil;return end
            if attempts==5 then
                control.status="unsupported_or_loading"
                warn("[Rank / Hatch] Chưa tìm được hàm bỏ hoạt ảnh; sẽ thử lại khi game tải xong.")
            end
            task.wait(attempts<5 and 1 or 5)
        end
    end)
end
-- ==================== HATCH FX END ====================

local api={}
api.Defaults={FarmAutoTap=false,FarmInfinityPetSpeed=true,FarmFastFarm=false,
 FarmAutoCollectOrb=true,OptimizeDisableLootBoxes=true,OptimizeDisableObjects=true,
 OptimizeSuper=true,OptimizeFpsLimit=true,AutoOpenGifts=true,AutoClaimFreeGift=true,AutoEquipEnchant=true,
 WebhookEnabled=true,RankWebhookEnabled=true,MailAutoClaim=true,
 FarmAutoPetSlot=true,FarmAutoEggSlot=true,FarmAutoBuyNextArea=true}
local loaded,all={},{}
local mapAccess
local backgroundStarted=false
local rankMode=false
local rankSettings={"FarmAutoPetSlot","FarmAutoEggSlot","FarmAutoBuyNextArea"}
local desiredRankSettings={}
function api.SetRankMode(on)
 rankMode=on==true
 for _,id in ipairs(rankSettings) do
  if desiredRankSettings[id] then desiredRankSettings[id].original(rankMode and desiredRankSettings[id].wanted) end
 end
end
local hidden=setmetatable({},{__mode="k"})
local uiConnections={}
local uiAddedConnection
local protectedGui
-- [RANK-CORE-UI] Destructive; rejoin rebuilds native menus after Super.
local coreCleaner
local coreCleanupMetrics={destroyed=0,failed=0,status="idle",checks=0,processing=false,pendingRoots=0}
local function coreCleanupReady()
    return(coreCleanupMetrics.checks or 0)>=4 and not coreCleanupMetrics.processing
        and(coreCleanupMetrics.pendingRoots or 0)==0
end
local function stopCoreCleanup()
    if coreCleaner then coreCleaner.Stop();coreCleaner=nil end
end
local function destroyCoreUI()
    stopCoreCleanup()
    coreCleaner=moduleFactories.coreCleaner(coreCleanupMetrics,protectedGui)
end
function api.ReadOptimizeDiagnostics()
 local controller=getgenv().DuyDuyRankOptimize
 return {core=table.clone(coreCleanupMetrics),runtime=sceneAccess and sceneAccess.Metrics(),
  scene=controller and controller.deepMetrics and table.clone(controller.deepMetrics),
  farm=all.FarmFastFarm and all.FarmFastFarm.metrics(),map=mapAccess and mapAccess.Metrics(),
  background=backgroundQueue and backgroundQueue.Metrics(),pacing=optimizePacing.Metrics()}
end
-- [OPT-STARTUP] UI gọi sau các toggle Optimize, trước mọi toggle farm/rank.
function api.WaitForOptimize(cancelled,timeout)
 local started=os.clock()
 while true do
  if cancelled and cancelled()then return false,"cancelled"end
  local controller=getgenv().DuyDuyRankOptimize
  if not controller or not controller.active then return true end
  local state=controller.StartupState and controller.StartupState()
  local coreDone=not controller.states.super or coreCleanupReady()
  if state and state.error then return false,"initial sweep: "..state.error end
  if state and state.ready and coreDone
      and (not controller.states.super or not mapAccess or mapAccess.IsReady())then return true end
  if os.clock()-started>=(timeout or optimizePacing.timeout)then
   return false,"optimization startup timed out; farm was not started"
  end
  task.wait(0.05)
 end
end
function api.StartBackground()
 if backgroundStarted then return end
 backgroundStarted=true
 if all.RankFarmSupport then all.RankFarmSupport.StartToys()end
end
local coreStates={}
local topbarState
local function restoreCoreUI(reveal)
 local starter=game:GetService("StarterGui")
 for kind,enabled in pairs(coreStates) do pcall(function()starter:SetCoreGuiEnabled(kind,enabled)end) end
 table.clear(coreStates)
 if topbarState~=nil then pcall(function()starter:SetCore("TopbarEnabled",topbarState)end);topbarState=nil end
 if reveal then pcall(function()starter:SetCore("TopbarEnabled",true)end) end
end
local function suppressCoreUI()
 local starter=game:GetService("StarterGui")
 for _,kind in ipairs({Enum.CoreGuiType.Chat,Enum.CoreGuiType.PlayerList,Enum.CoreGuiType.Backpack,
  Enum.CoreGuiType.Health,Enum.CoreGuiType.EmotesMenu}) do
  local ok,enabled=pcall(function()return starter:GetCoreGuiEnabled(kind)end)
  if ok then
   coreStates[kind]=enabled
   pcall(function()starter:SetCoreGuiEnabled(kind,false)end)
  end
 end
 local ok,value=pcall(function()return starter:GetCore("TopbarEnabled")end)
 if ok and type(value)=="boolean" then
  topbarState=value
  pcall(function()starter:SetCore("TopbarEnabled",false)end)
 end
end
local function restoreGameUI()
 stopCoreCleanup()
 restoreCoreUI()
 if uiAddedConnection then uiAddedConnection:Disconnect();uiAddedConnection=nil end
 for _,record in pairs(uiConnections) do record.enabled:Disconnect();record.destroying:Disconnect() end
 table.clear(uiConnections)
 for gui,enabled in pairs(hidden) do if gui.Parent and gui.Enabled==false then gui.Enabled=enabled end end
 table.clear(hidden)
end
local function suppressGameUI(on)
 restoreGameUI()
 if not on then return end
 suppressCoreUI()
 destroyCoreUI()
 local pg=game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
 local function hide(gui)
  if gui==protectedGui or not gui:IsA("ScreenGui") or hidden[gui]~=nil then return end
  hidden[gui]=gui.Enabled
  gui.Enabled=false
  local record={}
  uiConnections[gui]=record
  record.enabled=gui:GetPropertyChangedSignal("Enabled"):Connect(function()
   if gui.Enabled then gui.Enabled=false end
  end)
  record.destroying=gui.Destroying:Connect(function()
   record.enabled:Disconnect();record.destroying:Disconnect()
   uiConnections[gui]=nil;hidden[gui]=nil
  end)
 end
 for _,gui in ipairs(pg:GetChildren()) do hide(gui) end
 uiAddedConnection=pg.ChildAdded:Connect(hide)
end
function api.Stop()
 backgroundStarted=false
 if mapAccess then mapAccess.Stop();mapAccess=nil end
 if all.RankFarmSupport then all.RankFarmSupport.Stop()end
 if fastHatchStop then fastHatchStop();fastHatchStop=nil end
 if antiAfkStop then antiAfkStop();antiAfkStop=nil end
 restoreGameUI()
 for flag in pairs(api.Defaults) do
  if all[flag] then pcall(all[flag].duy,false,all) end
 end
 local opt=getgenv().DuyDuyRankOptimize
 if loaded.optimize and opt and opt.stop then pcall(opt.stop) end
 if sceneAccess then sceneAccess.Stop();sceneAccess=nil end
 if backgroundQueue then backgroundQueue.Stop();backgroundQueue=nil end
end
function api.Configure(config,gui,options)
 config=config or {}
 backgroundStarted=false
 protectedGui=gui
 if backgroundQueue then backgroundQueue.Stop()end
 backgroundQueue=moduleFactories.backgroundQueue()
 all.RankBackgroundQueue=backgroundQueue
 if mapAccess then mapAccess.Stop()end
 mapAccess=moduleFactories.mapAccess()
 if sceneAccess then sceneAccess.Stop()end
 sceneAccess=moduleFactories.sceneAccess()
 all.RankSceneAccess=sceneAccess
 for _,name in ipairs({"farm","automatic","mail","webhook","optimize"}) do
  loaded[name]=moduleFactories[name]()
  for flag,feature in pairs(loaded[name]) do all[flag]=feature end
 end
 if config.fpsTarget~=nil then assert(all.OptimizeFpsLimit.setTarget(config.fpsTarget),"Invalid fpsTarget") end
 for _,id in ipairs(rankSettings) do
  local feature=all[id]
  local choice={original=feature.duy,wanted=true}
  desiredRankSettings[id]=choice
  feature.duy=function(on)choice.wanted=on==true;choice.original(rankMode and choice.wanted)end
 end
 local wanted=config.enchants or {"Explosive","Strong Pets","Strong Pets","Criticals","Criticals"}
 all.AutoEquipEnchant.configureCatalog(wanted,resolveItemList)
 all.AutoEquipEnchant.clear()
 for _,name in ipairs(wanted) do assert(all.AutoEquipEnchant.add(name),"Unknown enchant: "..tostring(name)) end
 local gifts=config.gifts or "all"
 if gifts=="all" then
  gifts={}
  for _,name in ipairs(all.AutoOpenGifts.getOptions()) do if name~="" then table.insert(gifts,name) end end
 end
 all.AutoOpenGifts.setSelection(gifts)
 local webhook=config.petWebhook or {}
 all.WebhookEnabled.setUrl(webhook.url or "")
 all.WebhookEnabled.setSelection(webhook.events or {"Huge","Titanic","Gargantuan"})
 local rankWebhook=config.rankWebhook or {}
 all.RankWebhookEnabled.setUrl(rankWebhook.url or "")
 all.RankWebhookEnabled.setTarget(rankWebhook.target or rankWebhook.targetRank)
 local super=all.OptimizeSuper
 super.restoreCoreUI=function()restoreCoreUI(true)end
 local original=super.duy
 super.duy=function(on,shared)
  if not on and mapAccess then mapAccess.SetEnabled(false)end
  sceneAccess.SetEnabled(on)
  original(on,shared)
  suppressGameUI(on)
  if on and mapAccess then
   local opt=getgenv().DuyDuyRankOptimize
   opt.CanArchive=function()return coreCleanupReady()and mapAccess~=nil and mapAccess.IsReady()end
   mapAccess.SetEnabled(true,opt)
  end
 end
 if config.mode=="normal" then
  for id,feature in pairs(all) do
   if type(id)=="string" and id:match("^Optimize") and type(feature)=="table" and type(feature.duy)=="function" then
    local disable=feature.duy
    feature.duy=function(_,shared)return disable(false,shared)end
   end
  end
 end
 -- Nội bộ: rank.lua điều phối các worker phụ thuộc AutoRank, UI chỉ nối control.
 all.RankBackground={duy=function(on)api.SetRankMode(on)end}
 startAntiAfk()
 startFastHatch()
 if not(options and options.deferBackground)then api.StartBackground()end
 return all
end
return api
