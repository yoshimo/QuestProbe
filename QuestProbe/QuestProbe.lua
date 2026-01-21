
-- QuestProbe v1.14.6-sharded-full
-- Sharded SavedVariables with custom shard sizes + all v1.13.1 features restored:
-- - Hybrid resume Option D (resume manual range after reload + post-range missing retry)
-- - Availability tracking (first/last available, last missing; added/removed)
-- - Periodic & event-driven missing-only autos; range-missing-title + autorun on events
-- - Grail methods integration; exports; scanbounds; status; clear; etc.
-- - v1.14.3: Always update records when QUEST_DATA_LOAD_RESULT succeeds (configurable)
-- - v1.14.4+: Sightings: lastSeen only increases; firstSeen only decreases; add expansion to both
-- - v1.14.4+: Exports persist as SavedVariables tables; /qprobe exportbuilds stores in companion SV
-- - v1.14.6: Added /qprobe fixexpansion (backfill) and /qprobe checkexpansion (report-only)

local ADDON_NAME = ...
local ADDON_VERSION = "1.14.6-sharded-full"
local SCHEMA_VERSION = 5 -- schema for record struct (features), not the shard index

-- =========================
-- Small main SavedVariables
-- =========================
QuestProbeIndex = QuestProbeIndex or {
  schema = 2, -- index schema version (incremented if we add more index fields)
  installedAt = time(),
  lastRunAt = 0,
  ---- Sharding
  shardSize = 20000, -- default, configurable (1,000..200,000)
  minID = 1,
  maxID = 600000,
  shards = {}, -- [addonName] = { from=, to=, loaded=true/false, lastCount=0 }
  ---- Settings (migrated below if missing)
  settings = nil, -- created by ensureSettingsDefaults()
  ---- Runtime (volatile, persisted to allow resume)
  runtime = nil, -- { lastRange={from,to,next,postMissing}, ... }
}

---------------------------
-- Utilities
---------------------------
local function Print(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts+1] = tostring(select(i, ...)) end
  DEFAULT_CHAT_FRAME:AddMessage("|cff66ff99[QuestProbe]|r " .. table.concat(parts, " "))
end

local function safe_call(fn, ...)
  local ok, a, b, c, d, e, g, h = pcall(fn, ...)
  if ok then return a, b, c, d, e, g, h end
  return nil
end

local function clamp(n, a, b)
  if n < a then return a end
  if n > b then return b end
  return n
end

local function minBuildStr(a, b)
  if not a then return b end
  if not b then return a end
  local na, nb = tonumber(a), tonumber(b)
  if na and nb then return (na <= nb) and a or b end
  return (a <= b) and a or b
end

-- Compare two build strings (e.g., "56625"), returns -1,0,1
local function cmpBuildStr(a, b)
  if a == b then return 0 end
  local na, nb = tonumber(a), tonumber(b)
  if na and nb then return (na < nb) and -1 or 1 end
  return (a < b) and -1 or 1
end

-- Expansion mapping (TOC-based)
local function expansionFromTOC(toc)
  toc = tonumber(toc) or 0
  if toc == 120000 then return "Midnight PrePatch 1" end
  if toc >= 110000 then return "The War Within" end
  if toc >= 100000 then return "Dragonflight" end
  if toc >=  90000 then return "Shadowlands" end
  if toc >=  80000 then return "Battle for Azeroth" end
  if toc >=  70000 then return "Legion" end
  if toc >=  60000 then return "Warlords of Draenor" end
  if toc >=  50000 then return "Mists of Pandaria" end
  if toc >=  40000 then return "Cataclysm" end
  if toc >=  30000 then return "Wrath of the Lich King" end
  if toc >=  20000 then return "The Burning Crusade" end
  if toc >=  10000 then return "Classic" end
  return "Unknown"
end

local function getClientCtx()
  local ver, build, buildDate, toc = GetBuildInfo()
  return {
    version = ver,
    build = build,
    buildDate = buildDate,
    interface = toc,
    expansion = expansionFromTOC(toc),
    now = time(),
    getBuildInfo = {
      version = ver,
      build = build,
      buildDate = buildDate,
      interface = toc,
      raw = { ver, build, buildDate, toc },
    },
  }
end

-- ===========================
-- AddOn API compatibility (11.x moved APIs to C_AddOns)
-- ===========================
local function Addon_GetNumAddOns()
  if C_AddOns and C_AddOns.GetNumAddOns then
    return C_AddOns.GetNumAddOns()
  end
  if GetNumAddOns then
    return GetNumAddOns()
  end
  return 0
end

local function Addon_GetAddOnInfo(i)
  if C_AddOns and C_AddOns.GetAddOnInfo then
    return C_AddOns.GetAddOnInfo(i)
  end
  if GetAddOnInfo then
    return GetAddOnInfo(i)
  end
  return nil
end

local function Addon_IsLoaded(name)
  if C_AddOns and C_AddOns.IsAddOnLoaded then
    return C_AddOns.IsAddOnLoaded(name)
  end
  if IsAddOnLoaded then
    return IsAddOnLoaded(name)
  end
  return false
end

local function Addon_Load(name)
  if C_AddOns and C_AddOns.LoadAddOn then
    return C_AddOns.LoadAddOn(name)
  end
  if LoadAddOn then return LoadAddOn(name) end
  return false, "AddOn loading API unavailable"
end

-- ===========================
-- Settings & runtime defaults
-- ===========================
local function ensureSettingsDefaults()
  QuestProbeIndex.settings = QuestProbeIndex.settings or {}
  local S = QuestProbeIndex.settings
  local defaults = {
    -- Auto: missing-only behavior
    autoMissingOnLogin = true,
    autoMissingOnEvents = true,
    autoMissingLimit = 500,
    autoMissingDebounceSec = 2,
    missingFields = { title=true, type=true, tag=true, objectives=true, link=true },
    -- Periodic missing-only scan (off by default)
    autoPeriodicScan = false,
    autoPeriodicIntervalSec = 300,
    -- Queue
    queueTickInterval = 0.02,
    maxPending = 50,
    -- Hybrid resume Option D
    autoResumeRange = true,
    postRangeMissing = true,
    -- Range-missing-title auto & config
    rangeFrom = 1,
    rangeTo = 300000,
    autoRangeMissingTitleOnEvents = true,
    rangeMissingTitleLimit = 1000,
    rangeMissingTitleDebounceSec = 3,
  }
  for k, v in pairs(defaults) do
    if S[k] == nil then S[k] = v end
  end
  -- v1.14.3: Always update on QUEST_DATA_LOAD_RESULT success
  if S.alwaysUpdateOnQuestDataLoadResult == nil then
    S.alwaysUpdateOnQuestDataLoadResult = true
  end
  QuestProbeIndex.runtime = QuestProbeIndex.runtime or {}
end

-- ===========================
-- Shard naming & range math
-- ===========================
local function ShardSize()
  local sz = tonumber(QuestProbeIndex.shardSize) or 20000
  return clamp(sz, 1000, 200000) -- sane bounds
end

local function RangeForID(id)
  local sz = ShardSize()
  local startID = (math.floor((id - 1) / sz) * sz) + 1
  local endID = startID + sz - 1
  return startID, endID
end

local function FormatRange(fromID, toID)
  return string.format("%06d_%06d", fromID, toID)
end

local function AddonNameForRange(fromID, toID)
  -- FIXED: ensure "Shard" (not "Shared")
  return "QuestProbe_Shard_" .. FormatRange(fromID, toID)
end

local function SVNameForRange(fromID, toID)
  return "QuestProbeDB_" .. FormatRange(fromID, toID)
end

local function shardKeyFromSVName(svName)
  return svName and svName:match("^QuestProbeDB_(%d+_%d+)$") or nil
end

local function shardBoundsFromKey(key)
  local a, b = (key or ""):match("^(%d+)_(%d+)$")
  return tonumber(a), tonumber(b)
end

-- warn once per missing shard
local missingShardWarned = {}
local function warnMissingShard(fromID, toID)
  local addonName = AddonNameForRange(fromID, toID)
  if missingShardWarned[addonName] then return end
  missingShardWarned[addonName] = true
  local svName = SVNameForRange(fromID, toID)
  Print(("Missing shard AddOn |cffffcc00%s|r (SV: |cffffcc00%s|r). Create this LOD shard:"):format(addonName, svName))
  Print((" Folder: Interface/AddOns/%s"):format(addonName))
  Print((" .toc : ## LoadOnDemand: 1  ## SavedVariables: %s ; file: Shard.lua"):format(svName))
  Print((" Shard.lua: %s = %s or { quests = {} } ; %s.quests = %s.quests or {}"):format(svName, svName, svName, svName))
end

-- ===========================
-- Shard loader / table access
-- ===========================
local function EnsureShardLoadedForID(id)
  if type(id) ~= "number" or id < 1 then return nil end
  local fromID, toID = RangeForID(id)
  local shardAddon = AddonNameForRange(fromID, toID)
  local svName = SVNameForRange(fromID, toID)
  if not Addon_IsLoaded(shardAddon) then
    local ok = Addon_Load(shardAddon)
    if not ok then
      warnMissingShard(fromID, toID)
      return nil
    end
  end
  _G[svName] = _G[svName] or { quests = {} }
  local sv = _G[svName]
  sv.quests = sv.quests or {}
  QuestProbeIndex.shards[shardAddon] = QuestProbeIndex.shards[shardAddon] or { from=fromID, to=toID }
  QuestProbeIndex.shards[shardAddon].loaded = true
  return sv, fromID, toID, shardAddon, svName
end

local function GetRecord(id)
  local sv = EnsureShardLoadedForID(id)
  if not sv then return nil end
  return sv.quests[id]
end

local function PutRecord(id, rec)
  local sv = EnsureShardLoadedForID(id)
  if not sv then return false end
  sv.quests[id] = rec
  return true
end

-- Enumerate across ALL shards installed (loads on demand).
-- callback(id, rec, sv, svName) — return false to stop early
local function ForEachRecord(callback)
  local num = Addon_GetNumAddOns()
  for i=1, num do
    local name = (select(1, Addon_GetAddOnInfo(i)))
    if name and name:match("^QuestProbe_Shard_%d+_%d+$") then
      if not Addon_IsLoaded(name) then
        Addon_Load(name) -- if fails, shard not present -> skip silently
      end
      if Addon_IsLoaded(name) then
        local range = name:gsub("^QuestProbe_Shard_", "")
        local svName = "QuestProbeDB_" .. range
        local sv = _G[svName]
        if sv and sv.quests then
          for qid, rec in pairs(sv.quests) do
            if callback(qid, rec, sv, svName) == false then return end
          end
          local count = 0; for _ in pairs(sv.quests) do count = count + 1 end
          QuestProbeIndex.shards[name] = QuestProbeIndex.shards[name] or {}
          QuestProbeIndex.shards[name].lastCount = count
          local a,b = range:match("^(%d+)_(%d+)$")
          if a and b then
            QuestProbeIndex.shards[name].from = tonumber(a)
            QuestProbeIndex.shards[name].to = tonumber(b)
          end
          QuestProbeIndex.shards[name].loaded = true
        end
      end
    end
  end
end

-- ===================
-- Snapshot & Merge
-- ===================
local function copyTagInfo(t) if not t then return nil end local out = {}; for k,v in pairs(t) do out[k]=v end; return out end
local function copyObjectives(objs)
  if not objs then return nil end
  local out = {}
  for i, o in ipairs(objs) do
    out[i] = {
      text=o.text, type=o.type, numRequired=o.numRequired,
      numFulfilled=o.numFulfilled, finished=o.finished, isCapstone=o.isCapstone,
    }
  end
  return out
end

local function collectSnapshot(questID)
  local title = safe_call(C_QuestLog.GetTitleForQuestID, questID)
  local link = safe_call(GetQuestLink, questID)
  local isCompleted = safe_call(C_QuestLog.IsQuestFlaggedCompleted, questID)
  local isWorld = safe_call(C_QuestLog.IsWorldQuest, questID)
  local isRepeat = safe_call(C_QuestLog.IsRepeatableQuest, questID)
  local isTrivial = safe_call(C_QuestLog.IsQuestTrivial, questID)
  local qType = safe_call(C_QuestLog.GetQuestType, questID)
  local tagInfo = safe_call(C_QuestLog.GetQuestTagInfo, questID)
  local objectives = safe_call(C_QuestLog.GetQuestObjectives, questID)
  local inLog = safe_call(C_QuestLog.IsOnQuest, questID)
  return {
    core = {
      title=title, link=link, type=qType,
      isWorldQuest=isWorld, isRepeatable=isRepeat, isTrivial=isTrivial,
      isCompleted=isCompleted, isInLog=inLog,
    },
    tagInfo = copyTagInfo(tagInfo),
    objectives = copyObjectives(objectives),
  }
end

local function mergeQuestRecord(existing, incoming, clientCtx, loadSucceeded, questID)
  existing = existing or {
    id = questID,
    core = {},
    tagInfo = nil,
    objectives = nil,
    buildsSeen = {},
    load = { attempted=false, successAnyRun=false, lastSuccess=nil },
    firstCollectedAt = clientCtx.now,
    lastCollectedAt = clientCtx.now,

    -- initial firstSeen/lastSeen (include expansion)
    firstSeen = {
      version = clientCtx.version,
      build = clientCtx.build,
      buildDate = clientCtx.buildDate,
      interface = clientCtx.interface,
      expansion = clientCtx.expansion,
      getBuildInfo = {
        version = clientCtx.getBuildInfo.version,
        build = clientCtx.getBuildInfo.build,
        buildDate = clientCtx.getBuildInfo.buildDate,
        interface = clientCtx.getBuildInfo.interface,
        raw = { unpack(clientCtx.getBuildInfo.raw) },
      },
    },
    lastSeen = {
      version = clientCtx.version,
      build = clientCtx.build,
      buildDate = clientCtx.getBuildInfo.buildDate,
      interface = clientCtx.interface,
      expansion = clientCtx.expansion,
      getBuildInfo = {
        version = clientCtx.getBuildInfo.version,
        build = clientCtx.getBuildInfo.build,
        buildDate = clientCtx.getBuildInfo.buildDate,
        interface = clientCtx.getBuildInfo.interface,
        raw = { unpack(clientCtx.getBuildInfo.raw) },
      },
    },

    latest = {
      at = clientCtx.now,
      client = {
        version = clientCtx.version,
        build = clientCtx.build,
        buildDate = clientCtx.getBuildInfo.buildDate,
        interface = clientCtx.interface,
        getBuildInfo = {
          version = clientCtx.getBuildInfo.version,
          build = clientCtx.getBuildInfo.build,
          buildDate = clientCtx.getBuildInfo.buildDate,
          interface = clientCtx.getBuildInfo.interface,
          raw = { unpack(clientCtx.getBuildInfo.raw) },
        },
      },
      core = {},
      tagInfo = nil,
      objectives = nil,
    },

    availability = {}, -- filled below / on result update
    schema = SCHEMA_VERSION,
  }

  local rec = existing
  rec.lastCollectedAt = clientCtx.now

  -- First-seen MIN build: overwrite only if current build is LOWER than stored min.
  local oldMin = rec.firstSeen.build
  local newMin = minBuildStr(rec.firstSeen.build, clientCtx.build)
  rec.firstSeen.build = newMin
  if newMin ~= oldMin then
    rec.firstSeen.version = clientCtx.version
    rec.firstSeen.buildDate = clientCtx.buildDate
    rec.firstSeen.interface = clientCtx.interface
    rec.firstSeen.expansion = clientCtx.expansion
    rec.firstSeen.getBuildInfo.version = clientCtx.getBuildInfo.version
    rec.firstSeen.getBuildInfo.build = clientCtx.getBuildInfo.build
    rec.firstSeen.getBuildInfo.buildDate = clientCtx.getBuildInfo.buildDate
    rec.firstSeen.getBuildInfo.interface = clientCtx.getBuildInfo.interface
    rec.firstSeen.getBuildInfo.raw = { unpack(clientCtx.getBuildInfo.raw) }
  end

  -- Last-seen MAX build: replace only if current build is HIGHER than stored max.
  local doUpdateLast = false
  if not rec.lastSeen or not rec.lastSeen.build then
    doUpdateLast = true
  else
    local cmp = cmpBuildStr(clientCtx.build, rec.lastSeen.build)
    if cmp > 0 then doUpdateLast = true end
  end
  if doUpdateLast then
    rec.lastSeen.version = clientCtx.version
    rec.lastSeen.build = clientCtx.build
    rec.lastSeen.buildDate = clientCtx.getBuildInfo.buildDate
    rec.lastSeen.interface = clientCtx.interface
    rec.lastSeen.expansion = clientCtx.expansion
    rec.lastSeen.getBuildInfo.version = clientCtx.getBuildInfo.version
    rec.lastSeen.getBuildInfo.build = clientCtx.getBuildInfo.build
    rec.lastSeen.getBuildInfo.buildDate = clientCtx.getBuildInfo.buildDate
    rec.lastSeen.getBuildInfo.interface = clientCtx.getBuildInfo.interface
    rec.lastSeen.getBuildInfo.raw = { unpack(clientCtx.getBuildInfo.raw) }
  end

  rec.buildsSeen[clientCtx.build] = true
  rec.load.attempted = true
  rec.load.lastSuccess = (loadSucceeded and true) or false
  if loadSucceeded then rec.load.successAnyRun = true end

  -- Non-destructive fill of core on first acquisitions
  if incoming.core then
    if rec.core.title == nil then rec.core.title = incoming.core.title end
    if rec.core.link == nil then rec.core.link = incoming.core.link end
    if rec.core.type == nil then rec.core.type = incoming.core.type end
    if rec.core.isWorldQuest == nil then rec.core.isWorldQuest = incoming.core.isWorldQuest end
    if rec.core.isRepeatable == nil then rec.core.isRepeatable = incoming.core.isRepeatable end
    if rec.core.isTrivial == nil then rec.core.isTrivial = incoming.core.isTrivial end
    if rec.core.isCompleted == nil then rec.core.isCompleted = incoming.core.isCompleted end
    if rec.core.isInLog == nil then rec.core.isInLog = incoming.core.isInLog end
  end
  if rec.tagInfo == nil and incoming.tagInfo ~= nil then rec.tagInfo = incoming.tagInfo end
  if rec.objectives == nil and incoming.objectives ~= nil then rec.objectives = incoming.objectives end

  rec.latest.at = clientCtx.now
  rec.latest.client.version = clientCtx.version
  rec.latest.client.build = clientCtx.build
  rec.latest.client.buildDate = clientCtx.getBuildInfo.buildDate
  rec.latest.client.interface = clientCtx.interface
  rec.latest.client.getBuildInfo.version = clientCtx.getBuildInfo.version
  rec.latest.client.getBuildInfo.build = clientCtx.getBuildInfo.build
  rec.latest.client.getBuildInfo.buildDate = clientCtx.getBuildInfo.buildDate
  rec.latest.client.getBuildInfo.interface = clientCtx.getBuildInfo.interface
  rec.latest.client.getBuildInfo.raw = { unpack(clientCtx.getBuildInfo.raw) }
  rec.latest.core = incoming.core or {}
  rec.latest.tagInfo = incoming.tagInfo
  rec.latest.objectives = incoming.objectives

  return rec
end

local function processQuest(questID, loadSucceeded)
  local incoming = collectSnapshot(questID)
  local ctx = getClientCtx()
  local existing = GetRecord(questID)
  local merged = mergeQuestRecord(existing, incoming, ctx, loadSucceeded, questID)
  PutRecord(questID, merged)
  return merged
end

-- =========
-- Queue
-- =========
local queue = {
  list = {},
  index = 0,
  active=false,
  ticker=nil,
  pending={},
  tick=(QuestProbeIndex.settings and QuestProbeIndex.settings.queueTickInterval) or 0.02,
  maxPending=(QuestProbeIndex.settings and QuestProbeIndex.settings.maxPending) or 50,
  reason=nil,
}
local function queueReset()
  queue.list = {}; queue.index=0; queue.active=false; queue.reason=nil
  if queue.ticker then queue.ticker:Cancel() end
  queue.ticker=nil
  wipe(queue.pending)
end
local function queueAddIDs(ids)
  for _,id in ipairs(ids) do table.insert(queue.list, id) end
end
local function pendingCount() local c=0; for _ in pairs(queue.pending) do c=c+1 end; return c end

-- ======================
-- Availability tracking
-- ======================
local function updateAvailabilityOnResult(questID, success)
  local rec = GetRecord(questID)
  if not rec then return end
  rec.availability = rec.availability or {}
  local av = rec.availability
  local ver, build, buildDate, toc = GetBuildInfo()
  if success then
    av.everAvailable = true
    av.currentlyMissing = false
    if not av.firstAvailable then
      av.firstAvailable = { build = build, version = ver, buildDate = buildDate, interface = toc }
    else
      if av.firstAvailable.build and cmpBuildStr(build, av.firstAvailable.build) < 0 then
        av.firstAvailable = { build = build, version = ver, buildDate = buildDate, interface = toc }
      end
    end
    if (not av.lastAvailable) or (av.lastAvailable.build and cmpBuildStr(build, av.lastAvailable.build) > 0) or (not av.lastAvailable.build) then
      av.lastAvailable = { build = build, version = ver, buildDate = buildDate, interface = toc }
    end
  else
    av.currentlyMissing = true
    if (not av.lastMissing) or (av.lastMissing.build and cmpBuildStr(build, av.lastMissing.build) > 0) or (not av.lastMissing.build) then
      av.lastMissing = { build = build, version = ver, buildDate = buildDate, interface = toc }
    end
  end
  PutRecord(questID, rec)
end

-- ======================
-- Missing-only helpers for post-range retry
-- ======================
local function recordHasField(rec, field)
  if not rec then return false end
  if field == "title" then return rec.core and rec.core.title and rec.core.title ~= "" end
  if field == "type" then return rec.core and rec.core.type ~= nil end
  if field == "tag" then return rec.tagInfo ~= nil end
  if field == "objectives" then return rec.objectives ~= nil and #rec.objectives > 0 end
  if field == "link" then return rec.core and rec.core.link and rec.core.link ~= "" end
  return false
end

-- Check by questID whether any of the requested fields are missing.
-- Returns true if the record is absent or missing at least one enabled field.
local function isRecordMissingByID(id, fields)
  local rec = GetRecord(id)
  if not rec then
    -- Not in DB yet -> considered missing (so we can seed it)
    return true
  end
  local total, have = 0, 0
  for fname, enabled in pairs(fields or {}) do
    if enabled then
      total = total + 1
      if recordHasField(rec, fname) then
        have = have + 1
      end
    end
  end
  if total == 0 then
    -- No fields requested -> treat as not missing
    return false
  end
  return have < total
end

local function gatherMissingIDs(limit, fields)
  local ids = {}
  ForEachRecord(function(id, rec)
    local total, have = 0, 0
    for fname, enabled in pairs(fields or {}) do
      if enabled then
        total = total + 1
        if recordHasField(rec, fname) then have = have + 1 end
      end
    end
    if total > 0 and have < total then
      table.insert(ids, id)
      if limit and #ids >= limit then return false end
    end
  end)
  table.sort(ids)
  return ids
end

-- Post-range missing retry (hybrid)
local function schedulePostRangeMissing(reasonLabel)
  local S = QuestProbeIndex.settings or {}
  local limit = tonumber(S.autoMissingLimit) or 500
  local fields = S.missingFields or { title=true, type=true, tag=true, objectives=true, link=true }
  local ids = gatherMissingIDs(limit, fields)
  if #ids == 0 then
    Print("Post-range missing retry: no quests need retry.")
    return
  end
  local function queueNow()
    queueReset()
    queueAddIDs(ids)
    queue.reason = reasonLabel or "auto:post-range-missing"
    if startQueue() then
      Print(("Post-range missing retry: queued %d quest(s)."):format(#ids))
    end
  end
  if queue.active then
    C_Timer.After(1.0, function() if not queue.active then queueNow() end end)
    return
  end
  queueNow()
end

-- ======================
-- Queue stepping & result handling
-- ======================
local function onQuestDataLoadResult(questID, success)
  -- 1) Optional: ALWAYS update on success, even if not our queue, if enabled
  local S = QuestProbeIndex.settings or {}
  if success and S.alwaysUpdateOnQuestDataLoadResult then
    processQuest(questID, true)
    updateAvailabilityOnResult(questID, true)
  end

  -- 2) If this ID was part of our queue, finalize the usual queue bookkeeping
  if queue.pending[questID] then
    queue.pending[questID] = nil

    -- Ensure failed loads in-queue are recorded too
    if not success then
      processQuest(questID, false)
      updateAvailabilityOnResult(questID, false)
    end

    if queue.active and queue.index >= #queue.list and next(queue.pending) == nil then
      -- Hybrid post-range missing if this was a manual range
      local rt = QuestProbeIndex.runtime or {}
      local lr = rt.lastRange
      if queue.reason == "manual:range" and lr then
        -- clear marker
        if lr.from and lr.to then rt.lastRange = nil end
        if S.postRangeMissing then schedulePostRangeMissing("auto:post-range-missing") end
      end
      Print("Scan complete. Data saved in shard SVs. /reload to flush to disk.")
      queueReset()
    end
  end
end

local function stepQueue()
  if queue.index >= #queue.list then
    if next(queue.pending) == nil then
      local rt = QuestProbeIndex.runtime or {}
      local lr = rt.lastRange
      local S = QuestProbeIndex.settings or {}
      if queue.reason == "manual:range" and lr then
        rt.lastRange = nil
        if S.postRangeMissing then schedulePostRangeMissing("auto:post-range-missing") end
      end
      Print("Scan complete. Data saved in shard SVs. /reload to flush to disk.")
      queueReset()
    end
    return
  end
  if pendingCount() >= queue.maxPending then return end
  queue.index = queue.index + 1
  local id = queue.list[queue.index]
  processQuest(id, false)

  -- Update resume marker on each step
  local rt = QuestProbeIndex.runtime or {}
  if rt.lastRange and type(id)=="number" then
    local nextID = id + 1
    if nextID > (rt.lastRange.to or nextID) then nextID = (rt.lastRange.to or nextID) + 1 end
    if not rt.lastRange.next or rt.lastRange.next < nextID then rt.lastRange.next = nextID end
  end

  queue.pending[id] = true
  C_QuestLog.RequestLoadQuestByID(id)
end

local function startQueue()
  if queue.active then Print("Already scanning…"); return false end
  queue.active = true
  queue.ticker = C_Timer.NewTicker(queue.tick, stepQueue)
  return true
end

-- ======================
-- Auto-missing scheduler
-- ======================
local autoTimer = nil
function scheduleAutoMissing(reason)
  local S = QuestProbeIndex.settings or {}
  if not S.autoMissingOnEvents then return end
  local delay = tonumber(S.autoMissingDebounceSec) or 2
  if autoTimer then autoTimer:Cancel() end
  autoTimer = C_Timer.NewTimer(delay, function()
    autoTimer = nil
    if queue.active then return end
    local limit = tonumber(S.autoMissingLimit) or 500
    local fields = S.missingFields or { title=true, type=true, tag=true, objectives=true, link=true }
    local ids = gatherMissingIDs(limit, fields)
    if #ids == 0 then return end
    queueReset()
    queueAddIDs(ids)
    queue.reason = "auto:missing-batch"
    if startQueue() then
      Print(("Auto (%s): queued %d missing quest(s)."):format(reason or "events", #ids))
    end
  end)
end

local function processCurrentLogMissing()
  local S = QuestProbeIndex.settings or {}
  local numEntries = C_QuestLog.GetNumQuestLogEntries()
  if not numEntries or numEntries <= 0 then return end
  local fields = S.missingFields or { title=true, type=true, tag=true, objectives=true, link=true }
  local limit = tonumber(S.autoMissingLimit) or 500
  local queued = {}
  for index = 1, numEntries do
    local info = C_QuestLog.GetInfo(index)
    local qid = info and info.questID
    if qid and qid > 0 and isRecordMissingByID(qid, fields) then
      table.insert(queued, qid)
      if limit and #queued >= limit then break end
    end
  end
  if #queued > 0 and not queue.active then
    queueReset()
    queueAddIDs(queued)
    queue.reason = "auto:questlog"
    if startQueue() then
      Print(("Auto (quest log): queued %d missing quest(s)."):format(#queued))
    end
  end
end

-- ======================
-- Periodic autoscan
-- ======================
local periodicTicker = nil
local function stopPeriodic()
  if periodicTicker then periodicTicker:Cancel() end
  periodicTicker = nil
end
local function startPeriodic()
  stopPeriodic()
  local S = QuestProbeIndex.settings or {}
  if not S.autoPeriodicScan then return end
  local interval = tonumber(S.autoPeriodicIntervalSec) or 300
  if interval < 10 then interval = 10 end
  if interval > 3600 then interval = 3600 end
  periodicTicker = C_Timer.NewTicker(interval, function()
    if not queue.active then scheduleAutoMissing("periodic") end
  end)
  Print(("Periodic auto-scan (missing-only) started: every %d sec"):format(interval))
end

-- ======================
-- Range-missing-title
-- ======================
local function buildRangeMissingTitleIDs(fromID, toID, limit)
  local ids = {}
  if not fromID or not toID or toID < fromID then return ids end
  for id = fromID, toID do
    local rec = GetRecord(id)
    local hasTitle = rec and rec.core and type(rec.core.title) == "string" and rec.core.title ~= ""
    if not hasTitle then
      table.insert(ids, id)
      if limit and #ids >= limit then break end
    end
  end
  return ids
end

local rangeMissingTimer = nil
local function scheduleRangeMissingTitle(reason)
  local S = QuestProbeIndex.settings or {}
  if not S.autoRangeMissingTitleOnEvents then return end
  local delay = tonumber(S.rangeMissingTitleDebounceSec) or 3
  if rangeMissingTimer then rangeMissingTimer:Cancel() end
  rangeMissingTimer = C_Timer.NewTimer(delay, function()
    rangeMissingTimer = nil
    if queue.active then return end
    local fromID = tonumber(S.rangeFrom) or 1
    local toID = tonumber(S.rangeTo) or 300000
    local limit = tonumber(S.rangeMissingTitleLimit) or 1000
    local ids = buildRangeMissingTitleIDs(fromID, toID, limit)
    if #ids == 0 then return end
    queueReset()
    queueAddIDs(ids)
    queue.reason = "auto:range-missing-title:" .. (reason or "events")
    if startQueue() then
      Print(("Auto range-missing-title (%s): queued %d quest(s) in %d..%d."):format(reason or "events", #ids, fromID, toID))
    end
  end)
end

-- ======================
-- Grail integration (methods only)
-- ======================
local function grailAvailable()
  return type(Grail) == "table"
     and type(Grail.QuestName) == "function"
     and type(Grail.QuestNPCAccepts) == "function"
     and type(Grail.QuestNPCTurnins) == "function"
end

local function grailQuestName(id)
  if not grailAvailable() then return nil end
  local ok, name = pcall(Grail.QuestName, Grail, id)
  if not ok then return nil end
  return name
end

local function grailQuestNPCAccepts(id)
  if not grailAvailable() then return nil end
  local ok, list = pcall(Grail.QuestNPCAccepts, Grail, id)
  if not ok then return nil end
  return list
end

local function grailQuestNPCTurnins(id)
  if not grailAvailable() then return nil end
  local ok, list = pcall(Grail.QuestNPCTurnins, Grail, id)
  if not ok then return nil end
  return list
end

local function isEmptyString(s) return type(s) == "string" and (s == "" or s:match("^%s*$")) end
local function isEmptyTable(t) if type(t) ~= "table" then return true end for _ in pairs(t) do return false end return true end

local function isMissingOrEmptyInGrail(id)
  local name = grailQuestName(id)
  if name == nil or isEmptyString(name) then return true end
  local accepts = grailQuestNPCAccepts(id); if accepts == nil or isEmptyTable(accepts) then return true end
  local turnins = grailQuestNPCTurnins(id); if turnins == nil or isEmptyTable(turnins) then return true end
  return false
end

local function grailIsTreasure(id)
  if type(Grail) ~= "table" then return false end
  if type(Grail.QuestType) == "function" then
    local ok, qt = pcall(Grail.QuestType, Grail, id)
    if ok and qt ~= nil then
      local s = tostring(qt):upper()
      if s:find("TREASURE") then return true end
      if type(qt) == "number" and type(Grail.QUEST_TYPE_TREASURE) == "number" and qt == Grail.QUEST_TYPE_TREASURE then return true end
    end
  end
  if type(Grail.IsTreasure) == "function" then
    local ok, res = pcall(Grail.IsTreasure, Grail, id)
    if ok and res then return true end
  end
  return false
end

local function grailGetAnyCoords(id)
  if type(Grail) ~= "table" then return nil, nil end
  local methods = { "QuestLocations", "QuestCoordinates", "QuestMapPositions", "QuestPositions" }
  for _, m in ipairs(methods) do
    local fn = Grail[m]
    if type(fn) == "function" then
      local ok, data = pcall(fn, Grail, id)
      if ok and data ~= nil then return data, m end
    end
  end
  return nil, nil
end

local function hasAnyEntry(tbl)
  if type(tbl) ~= "table" then return false end
  for _, v in pairs(tbl) do
    if type(v) == "table" then if hasAnyEntry(v) then return true end
    else return true end
  end
  return false
end

-- ======================
-- Report-only: check expansions (no writes)
-- ======================
local function CheckMissingExpansions(opts)
  local scope = (opts.scope or "both")
  local fromID, toID = opts.fromID, opts.toID

  local global = { inspected = 0, firstMissing = 0, lastMissing = 0, bothMissing = 0 }
  local perShard = {}  -- ["000001_020000"] = { inspected=0, firstMissing=0, lastMissing=0, bothMissing=0 }

  local function bumpShard(skey, field)
    local s = perShard[skey]
    if not s then s = { inspected=0, firstMissing=0, lastMissing=0, bothMissing=0 } perShard[skey]=s end
    s[field] = (s[field] or 0) + 1
  end

  ForEachRecord(function(id, rec, _, svName)
    if (not fromID or id >= fromID) and (not toID or id <= toID) then
      local key = svName and svName:match("^QuestProbeDB_(%d+_%d+)$") or "unknown"
      global.inspected = global.inspected + 1
      bumpShard(key, "inspected")

      local firstUnknown = false
      local lastUnknown  = false

      if scope == "first" or scope == "both" then
        local t = rec.firstSeen
        if not (t and t.expansion and t.expansion ~= "") then firstUnknown = true end
      end
      if scope == "last" or scope == "both" then
        local t = rec.lastSeen
        if not (t and t.expansion and t.expansion ~= "") then lastUnknown = true end
      end

      if firstUnknown then
        global.firstMissing = global.firstMissing + 1
        bumpShard(key, "firstMissing")
      end
      if lastUnknown then
        global.lastMissing = global.lastMissing + 1
        bumpShard(key, "lastMissing")
      end
      if firstUnknown and lastUnknown then
        global.bothMissing = global.bothMissing + 1
        bumpShard(key, "bothMissing")
      end
    end
  end)

  -- Summary
  Print(("checkexpansion: inspected=%d  firstMissing=%d  lastMissing=%d  bothMissing=%d%s")
    :format(global.inspected, global.firstMissing, global.lastMissing, global.bothMissing,
            (fromID and toID) and ("  range="..fromID..".."..toID) or ""))

  -- Per-shard breakdown (sorted by shard key)
  local keys = {}
  for k in pairs(perShard) do table.insert(keys, k) end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local s = perShard[k]
    Print(("[%s] inspected=%d  firstMissing=%d  lastMissing=%d  bothMissing=%d")
      :format(k, s.inspected or 0, s.firstMissing or 0, s.lastMissing or 0, s.bothMissing or 0))
  end
end

-- ======================
-- Backfill expansions (from tag.interface or tag.getBuildInfo.interface)
-- ======================
local function BackfillExpansions(opts)
  local scope = (opts.scope or "both")
  local fromID, toID = opts.fromID, opts.toID
  local dry = opts.dryrun
  local total, fixedFirst, fixedLast, inspected = 0, 0, 0, 0

  local function maybeFix(tag)
    if not tag then return false end
    if tag.expansion and tag.expansion ~= "" then return false end
    local toc = tag.interface or (tag.getBuildInfo and tag.getBuildInfo.interface)
    if not toc then return false end
    local exp = expansionFromTOC(toc)
    if not dry then tag.expansion = exp end
    return true
  end

  ForEachRecord(function(id, rec)
    if (not fromID or id >= fromID) and (not toID or id <= toID) then
      inspected = inspected + 1
      local didFirst, didLast = false, false
      if scope == "first" or scope == "both" then
        if rec.firstSeen then didFirst = maybeFix(rec.firstSeen) end
      end
      if scope == "last" or scope == "both" then
        if rec.lastSeen then didLast = maybeFix(rec.lastSeen) end
      end
      if didFirst then fixedFirst = fixedFirst + 1 end
      if didLast  then fixedLast  = fixedLast  + 1 end
      if didFirst or didLast then total = total + 1 end
    end
  end)

  if dry then
    Print(("fixexpansion (DRY-RUN): would update %d record(s); first=%d, last=%d; inspected=%d%s")
      :format(total, fixedFirst, fixedLast, inspected,
              (fromID and toID) and (" in "..fromID..".."..toID) or ""))
  else
    Print(("fixexpansion: updated %d record(s); first=%d, last=%d; inspected=%d%s. /reload recommended.")
      :format(total, fixedFirst, fixedLast, inspected,
              (fromID and toID) and (" in "..fromID..".."..toID) or ""))
  end
end

-- ======================
-- Export builds (first/last)  [TABLE STORAGE ONLY, WITH EXPANSION, + PER-SHARD]
-- Writes to companion addon SVs:
--   QuestProbeExportBuilds
--   QuestProbeExportBuildsSharded
-- ======================
local function exportBuilds(opts)
  -- Ensure companion SVs exist (use RequiredDeps: QuestProbe_ExportBuilds in TOC)
  if not _G.QuestProbeExportBuilds or not _G.QuestProbeExportBuildsSharded then
    Print("|cffff4444QuestProbe_ExportBuilds not loaded|r — cannot write export results. Enable it and /reload.")
    return
  end

  local rows, count = {}, 0
  local sharded = {}  -- key "000001_020000" -> { meta=?, rows=? }

  ForEachRecord(function(id, rec, sv, svName)
    if (not opts.fromID or id >= opts.fromID) and (not opts.toID or id <= opts.toID) then
      local tag = (opts.which == "last") and rec.lastSeen or rec.firstSeen
      local gbi = tag and tag.getBuildInfo
      if gbi then
        local row = {
          version          = gbi.version,
          build            = gbi.build,
          buildDate        = gbi.buildDate,
          interface        = gbi.interface,
          expansion        = tag.expansion or "Unknown",
          firstCollectedAt = rec.firstCollectedAt,
          lastCollectedAt  = rec.lastCollectedAt,
        }
        rows[id] = row
        count = count + 1

        -- Per-shard bucket in companion file
        local key = (svName and svName:match("^QuestProbeDB_(%d+_%d+)$")) or nil
        if key then
          local bucket = sharded[key]
          if not bucket then
            local ra, rb = key:match("^(%d+)_(%d+)$")
            bucket = {
              meta = {
                from = tonumber(ra), to = tonumber(rb),
                which = opts.which,
                includes = {
                  "version","build","buildDate","interface","expansion","firstCollectedAt","lastCollectedAt"
                },
              },
              rows = {},
            }
            sharded[key] = bucket
          end
          sharded[key].rows[id] = row
        end
      end
    end
  end)

  -- Consolidated export → companion SV
  _G.QuestProbeExportBuilds.meta = {
    generatedAt   = time(),
    addonVersion  = ADDON_VERSION,
    schemaVersion = SCHEMA_VERSION,
    which         = opts.which,
    range         = { from = opts.fromID, to = opts.toID },
    total         = count,
    includes      = {
      "version","build","buildDate","interface","expansion","firstCollectedAt","lastCollectedAt"
    },
  }
  _G.QuestProbeExportBuilds.rows = rows

  -- Per-shard export → companion SV
  local totalShards, totalRows = 0, 0
  for _, bucket in pairs(sharded) do
    local c = 0; for _ in pairs(bucket.rows) do c = c + 1 end
    bucket.meta.total = c
    totalShards = totalShards + 1
    totalRows   = totalRows + c
  end

  _G.QuestProbeExportBuildsSharded.meta = {
    generatedAt   = time(),
    addonVersion  = ADDON_VERSION,
    schemaVersion = SCHEMA_VERSION,
    which         = opts.which,
    totalShards   = totalShards,
    totalRows     = totalRows,
  }
  _G.QuestProbeExportBuildsSharded.shards = sharded

  Print(("Exported %d quest build rows to |cff33ff99QuestProbe_ExportBuilds|r SavedVariables. /reload to flush."):format(count))
end

-- ======================
-- Added / Removed helpers
-- ======================
local function isRemovedCandidate(rec)
  if not rec or not rec.availability then return false end
  local av = rec.availability
  if not av.everAvailable then return false end
  if not av.lastMissing or not av.lastAvailable then return false end
  return cmpBuildStr(av.lastMissing.build or "", av.lastAvailable.build or "") > 0
end

local function isAddedCandidate(rec, sinceBuild)
  if not rec or not rec.availability then return false end
  local av = rec.availability
  if not av.everAvailable or not av.firstAvailable or not av.firstAvailable.build then return false end
  if sinceBuild and sinceBuild ~= "" then
    return cmpBuildStr(av.firstAvailable.build, sinceBuild) >= 0
  end
  return true
end

-- ======================
-- Migration (mono -> shards) & Resharding
-- ======================
local function migrateMonolithicIfPresent()
  local old = _G["QuestProbeDB"]
  if not old or not old.quests then return end
  local moved, total = 0, 0
  for id, rec in pairs(old.quests) do
    total = total + 1
    if type(id)=="number" and id>0 and type(rec)=="table" then
      PutRecord(id, rec)
      moved = moved + 1
    end
    if (moved % 5000) == 0 then C_Timer.After(0, function() end) end
  end
  old.quests = nil
  Print(("Migrated %d/%d records into shard SVs. /reload to flush and shrink main SV."):format(moved, total))
end

local function ReshardAllData()
  local sz = ShardSize()
  Print(("Re-sharding all data to shard size %d..."):format(sz))
  local total, moved, skipped, missing = 0, 0, 0, 0
  local missingTargets = {}
  ForEachRecord(function(id, rec, srcSV, srcSVName)
    total = total + 1
    local targetSV, _, _, targetAddon, targetSVName = EnsureShardLoadedForID(id)
    if not targetSV then
      missing = missing + 1
      missingTargets[targetAddon or targetSVName or "?"] = true
      return
    end
    if targetSVName ~= srcSVName then
      targetSV.quests[id] = rec
      srcSV.quests[id] = nil
      moved = moved + 1
    else
      skipped = skipped + 1
    end
  end)
  if next(missingTargets) then
    Print("|cffff3333Some destination shards are missing; cannot move those records.|r")
    for addonName in pairs(missingTargets) do
      Print(" - missing shard: " .. addonName)
    end
  end
  Print(("Reshard complete: total=%d, moved=%d, stayed=%d, missingTargets=%d"):format(total, moved, skipped, missing))
  Print("Tip: /reload to flush to disk and free old shard files.")
end

-- ======================
-- Events
-- ======================
local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED")
f:RegisterEvent("QUEST_DATA_LOAD_RESULT")
f:RegisterEvent("PLAYER_ENTERING_WORLD")
f:RegisterEvent("CRITERIA_UPDATE")
f:RegisterEvent("QUEST_ACCEPTED")
f:RegisterEvent("QUEST_TURNED_IN")
f:RegisterEvent("QUEST_REMOVED")
f:RegisterEvent("QUEST_WATCH_UPDATE")
f:RegisterEvent("QUEST_LOG_UPDATE")
f:SetScript("OnEvent", function(_, event, ...)
  if event == "ADDON_LOADED" then
    local name = ...
    if name ~= ADDON_NAME then return end
    ensureSettingsDefaults()
    queue.tick = QuestProbeIndex.settings.queueTickInterval or 0.02
    queue.maxPending = QuestProbeIndex.settings.maxPending or 50
    QuestProbeIndex.lastRunAt = time()
    migrateMonolithicIfPresent()
    return
  end

  if event == "QUEST_DATA_LOAD_RESULT" then
    local questID, success = ...
    if type(questID)=="number" then onQuestDataLoadResult(questID, success) end
    return
  end

  if event == "PLAYER_ENTERING_WORLD" then
    local S = QuestProbeIndex.settings or {}
    local rt = QuestProbeIndex.runtime or {}
    local lr = rt.lastRange
    if S.autoResumeRange and lr and type(lr.next)=="number" and lr.next <= (lr.to or lr.next-1) then
      if not queue.active then
        queueReset()
        for id = lr.next, lr.to do table.insert(queue.list, id) end
        queue.reason = "manual:range"
        if startQueue() then
          Print(("Resuming range %d..%d at %d after reload."):format(lr.from, lr.to, lr.next))
        end
      end
    end
    if S.autoMissingOnLogin then
      processCurrentLogMissing()
      scheduleAutoMissing("login")
    end
    if S.autoPeriodicScan then startPeriodic() else stopPeriodic() end
    scheduleRangeMissingTitle("login")
    return
  end

  if event == "QUEST_LOG_UPDATE" then
    local S = QuestProbeIndex.settings or {}
    if S.autoMissingOnEvents then
      processCurrentLogMissing()
      scheduleAutoMissing("quest_log")
    end
    scheduleRangeMissingTitle("quest_log")
    return
  end

  if event == "QUEST_ACCEPTED" then
    local a1, a2 = ...
    local questID = tonumber(a2) or tonumber(a1)
    local S = QuestProbeIndex.settings or {}
    if questID and S.autoMissingOnEvents then
      local fields = S.missingFields
      if isRecordMissingByID(questID, fields) and not queue.active then
        queueReset(); queueAddIDs({questID}); queue.reason = "auto:accepted"
        if startQueue() then Print(("Auto (accepted): queued quest %d (missing)."):format(questID)) end
      end
    end
    scheduleRangeMissingTitle("accepted")
    return
  end

  if event == "QUEST_TURNED_IN" or event == "QUEST_REMOVED" or event == "QUEST_WATCH_UPDATE" then
    local questID = ...
    local S = QuestProbeIndex.settings or {}
    if questID and S.autoMissingOnEvents then
      local fields = S.missingFields
      if isRecordMissingByID(questID, fields) and not queue.active then
        queueReset(); queueAddIDs({questID}); queue.reason = "auto:"..event:lower()
        if startQueue() then Print(("Auto (%s): queued quest %d (missing)."):format(event:lower(), questID)) end
      end
    end
    scheduleRangeMissingTitle(event:lower())
    return
  end

  if event == "CRITERIA_UPDATE" then
    local S = QuestProbeIndex.settings or {}
    if S.autoMissingOnEvents then scheduleAutoMissing("criteria") end
    scheduleRangeMissingTitle("criteria")
    return
  end
end)

-- ======================
-- Slash commands
-- ======================
SLASH_QUESTPROBE1 = "/qprobe"
SlashCmdList["QUESTPROBE"] = function(msg)
  ensureSettingsDefaults()
  local S = QuestProbeIndex.settings or {}
  local cmd, rest = msg:match("^(%S*)%s*(.*)$")
  cmd = (cmd or ""):lower(); rest = rest or ""

  if cmd == "" or cmd == "help" then
    Print("Commands:")
    Print("/qprobe id <questID> - probe a single quest id (sharded SV)")
    Print("/qprobe range <from> <to> - probe an inclusive range (manual; resumes after reload)")
    Print("/qprobe missing [options] - scan only quests with missing info")
    Print(" options: any|allmissing unloaded fields=title,type,tag,objectives,link limit=1000 range=A-B")
    Print("/qprobe rangemissingtitle [options] - queue only IDs in range missing a title")
    Print(" options: range=A-B limit=N (defaults use /qprobe setrange and rangemissinglimit)")
    Print("/qprobe setrange <from> <to> - set configured range used by rangemissingtitle")
    Print("/qprobe autorangemissingtitle on|off - toggle auto run after quest events (default on)")
    Print("/qprobe rangemissinglimit <n> - set auto/manual cap for rangemissingtitle (default 1000)")
    Print("/qprobe rangemissingdebounce <sec> - debounce for auto rangemissingtitle (default 3)")
    Print("/qprobe grailmissing [options] - queue quests missing/empty in Grail (QuestName/NPCAccepts/NPCTurnins)")
    Print(" options: source=probe|range range=A-B limit=N")
    Print("/qprobe grailtreasures [options] - print treasure chest quests with no coords (Grail methods only)")
    Print(" options: source=probe|range range=A-B limit=N")
    Print("/qprobe exportbuilds [options] - export questID -> {version,build,buildDate,interface,expansion,firstCollectedAt,lastCollectedAt}")
    Print(" options: which=first|last range=A-B")
    Print("/qprobe added [options] - list quests first seen (firstAvailable build + expansion)")
    Print(" options: range=A-B limit=N since=BUILD")
    Print("/qprobe removed [options] - list quests that appear removed (older success -> newer missing; includes expansion)")
    Print(" options: range=A-B limit=N")
    Print("/qprobe show exportbuilds <questId>  - show last export row for an ID")
    Print("/qprobe show added <questId>        - show last 'added' row for an ID")
    Print("/qprobe show removed <questId>      - show last 'removed' row for an ID")
    Print("/qprobe fixexpansion [options] - backfill missing expansion on firstSeen/lastSeen from interface")
    Print(" options: scope=first|last|both range=A-B [dryrun]")
    Print("/qprobe checkexpansion [options] - report missing expansion counts (read-only)")
    Print(" options: scope=first|last|both range=A-B")
    Print("/qprobe automissing on|off - toggle auto missing-only checks on login/events")
    Print("/qprobe missinglimit <n> - set auto missing queue limit (default 500)")
    Print("/qprobe missingdebounce <sec> - set auto missing debounce seconds (default 2)")
    Print("/qprobe autoscan on|off - toggle periodic missing-only scans (default off)")
    Print("/qprobe scanfreq <sec> - set periodic scan frequency (10..3600, default 300)")
    Print("/qprobe tick <sec> - set queue tick interval (0.005..0.5, default 0.02)")
    Print("/qprobe pending <n> - set max concurrent loads (default 50)")
    Print("/qprobe autoresume on|off - toggle auto-resume for manual range scans (default on)")
    Print("/qprobe postrangemissing on|off - toggle missing-only retry after finishing a manual range (default on)")
    Print("/qprobe alwayseventupdate on|off - always update on QUEST_DATA_LOAD_RESULT success (default on)")
    Print("/qprobe scanbounds - print lowest/highest questID with a collected title")
    Print("/qprobe shard show - show current shard size")
    Print("/qprobe shard size <n> - set shard size (1,000..200,000)")
    Print("/qprobe shard migrate - re-shard existing data to current shard size")
    Print("/qprobe shardlist - list installed shard files and counts")
    Print("/qprobe migrate - import old QuestProbeDB.quests into shards")
    Print("/qprobe status - show scan status")
    Print("/qprobe stop - stop current scan")
    Print("/qprobe clear - clear ALL shard data (danger!)")
    Print("/qprobe build - print current client build info")
    Print("/qprobe version - show addon & schema versions")
    return
  end

  if cmd == "version" then
    Print(("QuestProbe v%s, record schema v%d, index schema v%d"):format(ADDON_VERSION, SCHEMA_VERSION, QuestProbeIndex.schema or 0))
    return
  end

  -- v1.14.3: toggle always-update on QUEST_DATA_LOAD_RESULT success
  if cmd == "alwayseventupdate" then
    local arg = (rest or ""):lower()
    if arg ~= "on" and arg ~= "off" then
      Print("Usage: /qprobe alwayseventupdate on|off")
      return
    end
    local on = (arg == "on")
    S.alwaysUpdateOnQuestDataLoadResult = on
    Print("Always update on QUEST_DATA_LOAD_RESULT(success):", on and "ON" or "OFF")
    return
  end

  if cmd == "automissing" then
    local on = (rest == "on")
    if rest ~= "on" and rest ~= "off" then Print("Usage: /qprobe automissing on|off"); return end
    S.autoMissingOnLogin = on
    S.autoMissingOnEvents = on
    Print("Auto missing-only checks:", on and "ON" or "OFF")
    return
  end

  if cmd == "missinglimit" then
    local n = tonumber(rest)
    if not n or n < 1 or n > 100000 then Print("Usage: /qprobe missinglimit <1..100000>"); return end
    S.autoMissingLimit = n
    Print("Auto missing queue limit set to", n)
    return
  end

  if cmd == "missingdebounce" then
    local s = tonumber(rest)
    if not s or s < 0 or s > 30 then Print("Usage: /qprobe missingdebounce <0..30>"); return end
    S.autoMissingDebounceSec = s
    Print("Auto missing debounce set to", s, "sec")
    return
  end

  if cmd == "autoscan" then
    local on = (rest == "on")
    if rest ~= "on" and rest ~= "off" then Print("Usage: /qprobe autoscan on|off"); return end
    S.autoPeriodicScan = on
    if on then startPeriodic() else stopPeriodic() end
    Print("Periodic missing-only scans:", on and "ON" or "OFF")
    return
  end

  if cmd == "scanfreq" then
    local sec = tonumber(rest)
    if not sec or sec < 10 or sec > 3600 then
      Print("Usage: /qprobe scanfreq <10..3600>")
      return
    end
    S.autoPeriodicIntervalSec = sec
    if S.autoPeriodicScan then startPeriodic() end
    Print("Periodic scan frequency set to", sec, "sec")
    return
  end

  if cmd == "tick" then
    local sec = tonumber(rest)
    if not sec or sec < 0.005 or sec > 0.5 then
      Print("Usage: /qprobe tick <0.005..0.5>")
      return
    end
    S.queueTickInterval = sec
    queue.tick = sec
    if queue.active then
      if queue.ticker then queue.ticker:Cancel() end
      queue.ticker = C_Timer.NewTicker(sec, stepQueue)
    end
    Print("Queue tick interval set to", sec, "sec")
    return
  end

  if cmd == "pending" then
    local n = tonumber(rest)
    if n and n > 0 and n <= 500 then
      S.maxPending = n
      queue.maxPending = n
      Print("Set max pending requests to", n)
    else
      Print("Usage: /qprobe pending <1..500>")
    end
    return
  end

  if cmd == "autoresume" then
    local on = (rest == "on")
    if rest ~= "on" and rest ~= "off" then Print("Usage: /qprobe autoresume on|off"); return end
    S.autoResumeRange = on
    Print("Auto-resume for manual range scans:", on and "ON" or "OFF")
    return
  end

  if cmd == "postrangemissing" then
    local on = (rest == "on")
    if rest ~= "on" and rest ~= "off" then Print("Usage: /qprobe postrangemissing on|off"); return end
    S.postRangeMissing = on
    Print("Post-range missing-only retry:", on and "ON" or "OFF")
    return
  end

  if cmd == "scanbounds" then
    local lowest, highest, count = nil, nil, 0
    ForEachRecord(function(id, rec)
      if rec and rec.core and type(rec.core.title) == "string" and rec.core.title ~= "" then
        count = count + 1
        if not lowest or id < lowest then lowest = id end
        if not highest or id > highest then highest = id end
      end
    end)
    if count == 0 then
      Print("No quests with a collected title yet.")
    else
      Print(("Bounds with title: lowest=%d, highest=%d, count=%d"):format(lowest, highest, count))
    end
    return
  end

  if cmd == "setrange" then
    local a, b = rest:match("^(%d+)%s+(%d+)$")
    local fromID = tonumber(a); local toID = tonumber(b)
    if not fromID or not toID or toID < fromID then Print("Usage: /qprobe setrange <from> <to>"); return end
    S.rangeFrom = fromID
    S.rangeTo = toID
    Print(("Configured range set to %d..%d"):format(fromID, toID))
    return
  end

  if cmd == "autorangemissingtitle" then
    local on = (rest == "on")
    if rest ~= "on" and rest ~= "off" then Print("Usage: /qprobe autorangemissingtitle on|off"); return end
    S.autoRangeMissingTitleOnEvents = on
    Print("Auto range-missing-title on quest events:", on and "ON" or "OFF")
    return
  end

  if cmd == "rangemissinglimit" then
    local n = tonumber(rest)
    if not n or n < 1 or n > 100000 then Print("Usage: /qprobe rangemissinglimit <1..100000>"); return end
    S.rangeMissingTitleLimit = n
    Print("Range-missing-title limit set to", n)
    return
  end

  if cmd == "rangemissingdebounce" then
    local s = tonumber(rest)
    if not s or s < 0 or s > 60 then Print("Usage: /qprobe rangemissingdebounce <0..60>"); return end
    S.rangeMissingTitleDebounceSec = s
    Print("Range-missing-title debounce set to", s, "sec")
    return
  end

  if cmd == "id" then
    local id = tonumber(rest)
    if not id then Print("Usage: /qprobe id <questID>"); return end
    queueReset(); queueAddIDs({id}); queue.reason="manual:id"
    if startQueue() then Print("Probing quest id", id) end
    return
  end

  if cmd == "range" then
    local a, b = rest:match("^(%d+)%s+(%d+)$")
    local fromID = tonumber(a); local toID = tonumber(b)
    if not fromID or not toID or toID < fromID then Print("Usage: /qprobe range <from> <to>"); return end
    -- Hybrid resume marker
    QuestProbeIndex.runtime = QuestProbeIndex.runtime or {}
    QuestProbeIndex.runtime.lastRange = { from=fromID, to=toID, next=fromID, postMissing=S.postRangeMissing }
    queueReset()
    for id=fromID,toID do table.insert(queue.list, id) end
    queue.reason = "manual:range"
    if startQueue() then
      Print(("Probing range %d..%d (sharded)"):format(fromID, toID))
    end
    return
  end

  if cmd == "missing" then
    -- parse missing options
    local function parseMissingArgs(rest)
      local opts = { mode="any", fields={ title=true, type=true, tag=true, objectives=true, link=true }, unloaded=false, limit=nil, fromID=nil, toID=nil }
      local function trim(s) return (s:gsub("^%s+",""):gsub("%s+$","")) end
      rest = rest or ""
      for token in rest:gmatch("%S+") do
        if token == "any" then opts.mode = "any"
        elseif token == "allmissing" then opts.mode = "allmissing"
        elseif token == "unloaded" then opts.unloaded = true
        elseif token:match("^fields=") then
          local list = token:match("^fields=(.+)$"); if list then
            opts.fields = {}
            for name in list:gmatch("([^,]+)") do
              name = trim(name):lower()
              if name == "title" or name == "type" or name == "tag" or name == "objectives" or name == "link" then
                opts.fields[name]=true
              end
            end
          end
        elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n then opts.limit=n end
        elseif token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then opts.fromID=tonumber(a); opts.toID=tonumber(b) end
        end
      end
      return opts
    end
    local opts = parseMissingArgs(rest)
    if queue.active then Print("Scan already in progress; use /qprobe stop first."); return end
    local ids = {}
    if opts.fromID and opts.toID and opts.toID >= opts.fromID then
      -- numeric range restriction (include IDs not yet in DB)
      for id=opts.fromID, opts.toID do
        local rec = GetRecord(id)
        if opts.unloaded then
          if rec and rec.load and rec.load.successAnyRun == true then
            -- skip loaded
          else
            table.insert(ids, id)
            if opts.limit and #ids >= opts.limit then break end
          end
        else
          local total, have = 0, 0
          for fname, enabled in pairs(opts.fields or {}) do
            if enabled then total = total + 1; if rec and recordHasField(rec, fname) then have = have + 1 end end
          end
          local miss = (opts.mode == "allmissing") and (have == 0) or (have < total)
          if total>0 and miss then
            table.insert(ids, id)
            if opts.limit and #ids >= opts.limit then break end
          end
        end
      end
    else
      -- full DB iteration
      ForEachRecord(function(id, rec)
        if (not opts.fromID or id >= opts.fromID) and (not opts.toID or id <= opts.toID) then
          if opts.unloaded then
            if not (rec.load and rec.load.successAnyRun == true) then
              table.insert(ids, id); if opts.limit and #ids >= opts.limit then return false end
            end
          else
            local total, have = 0, 0
            for fname, enabled in pairs(opts.fields or {}) do
              if enabled then total = total + 1; if recordHasField(rec, fname) then have = have + 1 end end
            end
            local miss = (opts.mode == "allmissing") and (have == 0) or (have < total)
            if total>0 and miss then
              table.insert(ids, id); if opts.limit and #ids >= opts.limit then return false end
            end
          end
        end
      end)
    end
    table.sort(ids)
    if #ids == 0 then Print("No quests with missing info matched your criteria."); return end
    queueReset(); queueAddIDs(ids); queue.reason = "manual:missing"
    if startQueue() then
      Print(("Missing-scan queued %d quest(s)."):format(#ids))
    end
    return
  end

  if cmd == "rangemissingtitle" then
    local fromID = S.rangeFrom or 1
    local toID = S.rangeTo or 300000
    local limit = S.rangeMissingTitleLimit or 1000
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then fromID=tonumber(a); toID=tonumber(b) end
      elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n and n>0 then limit=n end
      end
    end
    if not fromID or not toID or toID < fromID then Print("Usage: /qprobe rangemissingtitle [range=A-B] [limit=N]"); return end
    if queue.active then Print("Scan already in progress; use /qprobe stop first."); return end
    local ids = buildRangeMissingTitleIDs(fromID, toID, limit)
    if #ids == 0 then Print(("No quests missing a title in %d..%d."):format(fromID, toID)); return end
    queueReset(); queueAddIDs(ids); queue.reason = "manual:range-missing-title"
    if startQueue() then Print(("Range-missing-title queued %d quest(s) in %d..%d."):format(#ids, fromID, toID)) end
    return
  end

  if cmd == "grailmissing" then
    local function parseGrailMissingArgs(rest)
      local opts = { source="probe", fromID=nil, toID=nil, limit=nil }
      rest = rest or ""
      for token in rest:gmatch("%S+") do
        if token:match("^source=") then local s = token:match("^source=(%a+)$"); if s=="probe" or s=="range" then opts.source=s end
        elseif token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then opts.fromID=tonumber(a); opts.toID=tonumber(b) end
        elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n and n>0 then opts.limit=n end
        end
      end
      return opts
    end
    local opts = parseGrailMissingArgs(rest)
    if not grailAvailable() then Print("Grail methods not available. Enable Grail and /reload."); return end
    if opts.source == "range" and (not opts.fromID or not opts.toID or opts.toID < opts.fromID) then
      Print("Invalid range. Usage: /qprobe grailmissing source=range range=A-B [limit=N]"); return
    end
    if queue.active then Print("Scan already in progress; use /qprobe stop first."); return end
    local ids = {}
    if opts.source == "probe" then
      ForEachRecord(function(id, _)
        if isMissingOrEmptyInGrail(id) then
          table.insert(ids,id)
          if opts.limit and #ids>=opts.limit then return false end
        end
      end)
    else
      for id=opts.fromID, opts.toID do
        if isMissingOrEmptyInGrail(id) then
          table.insert(ids,id)
          if opts.limit and #ids>=opts.limit then break end
        end
      end
    end
    table.sort(ids)
    if #ids == 0 then Print("No IDs matched 'missing/empty in Grail'."); return end
    queueReset(); queueAddIDs(ids); queue.reason = "manual:grailmissing"
    if startQueue() then
      if opts.source == "probe" then
        Print(("Grail-missing queued %d quest(s) from shard DB."):format(#ids))
      else
        Print(("Grail-missing queued %d quest(s) from range %d-%d."):format(#ids, opts.fromID, opts.toID))
      end
    end
    return
  end

  if cmd == "grailtreasures" then
    local function parseGrailTreasuresArgs(rest)
      local opts = { source="probe", fromID=nil, toID=nil, limit=nil }
      rest = rest or ""
      for token in rest:gmatch("%S+") do
        if token:match("^source=") then local s=token:match("^source=(%a+)$"); if s=="probe" or s=="range" then opts.source=s end
        elseif token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then opts.fromID=tonumber(a); opts.toID=tonumber(b) end
        elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n and n>0 then opts.limit=n end
        end
      end
      return opts
    end
    local opts = parseGrailTreasuresArgs(rest)
    if type(Grail) ~= "table" then Print("Grail not detected. Enable Grail and /reload."); return end
    if type(Grail.QuestName) ~= "function" then Print("Grail:QuestName not available."); return end
    if opts.source == "range" and (not opts.fromID or not opts.toID or opts.toID < opts.fromID) then
      Print("Invalid range. Usage: /qprobe grailtreasures source=range range=A-B [limit=N]"); return
    end
    local printed, checked = 0, 0
    local function maybePrint(id)
      if not grailIsTreasure(id) then return end
      local coords = select(1, grailGetAnyCoords(id))
      local noCoords = (coords == nil) or (not hasAnyEntry(coords))
      if not noCoords then return end
      local title = nil
      local ok, nm = pcall(Grail.QuestName, Grail, id)
      if ok and type(nm)=="string" and nm~="" then title = nm else
        local t = C_QuestLog.GetTitleForQuestID(id); if type(t)=="string" and t~="" then title = t end
      end
      if title then Print(("Treasure w/o coords: %d — %s"):format(id, title))
      else Print(("Treasure w/o coords: %d"):format(id)) end
      printed = printed + 1
    end
    if opts.source=="probe" then
      ForEachRecord(function(id, _) checked=checked+1; maybePrint(id); if opts.limit and printed>=opts.limit then return false end end)
    else
      for id=opts.fromID, opts.toID do checked=checked+1; maybePrint(id); if opts.limit and printed>=opts.limit then break end end
    end
    Print(("Grail treasures without coordinates: %d (checked %d)"):format(printed, checked))
    return
  end

  -- NEW: /qprobe exportbuilds which=first|last [range=A-B]
  if cmd == "exportbuilds" then
    local opts = { which = "first", fromID = nil, toID = nil }
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^which=") then
        local w = token:match("^which=(%a+)$")
        if w == "first" or w == "last" then opts.which = w end
      elseif token:match("^range=") then
        local a, b = token:match("^range=(%d+)%-([%d]+)$")
        if a and b then opts.fromID, opts.toID = tonumber(a), tonumber(b) end
      end
    end
    exportBuilds(opts)
    return
  end

  -- /qprobe fixexpansion [scope=first|last|both] [range=A-B] [dryrun]
  if cmd == "fixexpansion" then
    local opts = { scope = "both", fromID = nil, toID = nil, dryrun = false }
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^scope=") then
        local s = (token:match("^scope=(%a+)$") or ""):lower()
        if s == "first" or s == "last" or s == "both" then opts.scope = s end
      elseif token:match("^range=") then
        local a, b = token:match("^range=(%d+)%-([%d]+)$")
        if a and b then opts.fromID, opts.toID = tonumber(a), tonumber(b) end
      elseif token == "dryrun" then
        opts.dryrun = true
      end
    end
    BackfillExpansions(opts)
    return
  end

  -- /qprobe checkexpansion [scope=first|last|both] [range=A-B]
  if cmd == "checkexpansion" then
    local opts = { scope = "both", fromID = nil, toID = nil }
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^scope=") then
        local s = (token:match("^scope=(%a+)$") or ""):lower()
        if s == "first" or s == "last" or s == "both" then opts.scope = s end
      elseif token:match("^range=") then
        local a, b = token:match("^range=(%d+)%-([%d]+)$")
        if a and b then opts.fromID, opts.toID = tonumber(a), tonumber(b) end
      end
    end
    CheckMissingExpansions(opts)
    return
  end

  if cmd == "added" then
    local fromID, toID, limit, sinceBuild = nil, nil, nil, nil
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then fromID=tonumber(a); toID=tonumber(b) end
      elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n and n>0 then limit=n end
      elseif token:match("^since=") then sinceBuild = token:match("^since=(%S+)$")
      end
    end

    -- Build rows (with expansion) + per-shard
    local rows, count = {}, 0
    local sharded = {}

    ForEachRecord(function(id, rec, sv, svName)
      if (not fromID or id >= fromID) and (not toID or id <= toID) then
        if isAddedCandidate(rec, sinceBuild) then
          local av = rec.availability or {}
          local row = {
            title                   = rec.core and rec.core.title or "",
            firstAvailableBuild     = av.firstAvailable and av.firstAvailable.build or "",
            firstAvailableExpansion = av.firstAvailable and expansionFromTOC(av.firstAvailable.interface) or "",
            lastAvailableBuild      = av.lastAvailable and av.lastAvailable.build or "",
            lastAvailableExpansion  = av.lastAvailable and expansionFromTOC(av.lastAvailable.interface) or "",
          }
          rows[id] = row
          count = count + 1

          local key = shardKeyFromSVName(svName)
          if key then
            local bucket = sharded[key]
            if not bucket then
              local a,b = shardBoundsFromKey(key)
              bucket = {
                meta = {
                  from = a, to = b,
                  includes = {
                    "title",
                    "firstAvailableBuild","firstAvailableExpansion",
                    "lastAvailableBuild","lastAvailableExpansion",
                  },
                  sinceBuild = sinceBuild,
                },
                rows = {},
              }
              sharded[key] = bucket
            end
            sharded[key].rows[id] = row
          end

          if limit and count >= limit then return false end
        end
      end
    end)

    if count == 0 then
      if sinceBuild and sinceBuild ~= "" then Print(("No 'added' quests found since build %s."):format(sinceBuild))
      else Print("No 'added' quests found from current data.") end
      return
    end

    -- Persist consolidated + per-shard
    QuestProbeIndex.added = {
      meta = {
        generatedAt   = time(),
        addonVersion  = ADDON_VERSION,
        schemaVersion = SCHEMA_VERSION,
        range         = { from = fromID, to = toID },
        total         = count,
        sinceBuild    = sinceBuild,
        includes      = {
          "title",
          "firstAvailableBuild","firstAvailableExpansion",
          "lastAvailableBuild","lastAvailableExpansion",
        },
      },
      rows = rows,
    }

    local totalShards, totalRows = 0, 0
    for _, b in pairs(sharded) do
      local c = 0; for _ in pairs(b.rows) do c = c + 1 end
      b.meta.total = c
      totalShards = totalShards + 1
      totalRows = totalRows + c
    end
    QuestProbeIndex.addedSharded = {
      meta = {
        generatedAt   = time(),
        addonVersion  = ADDON_VERSION,
        schemaVersion = SCHEMA_VERSION,
        totalShards   = totalShards,
        totalRows     = totalRows,
        sinceBuild    = sinceBuild,
      },
      shards = sharded,
    }

    -- Console preview (brief)
    local printed = 0
    for id, r in pairs(rows) do
      Print(("[%d] %s  first=%s (%s), lastAvail=%s (%s)")
        :format(id,
          r.title ~= "" and r.title or "<no title>",
          r.firstAvailableBuild or "-", r.firstAvailableExpansion or "-",
          r.lastAvailableBuild or "-",  r.lastAvailableExpansion or "-"
        ))
      printed = printed + 1
      if limit and printed >= limit then break end
    end
    Print(("Added candidates: %d%s"):format(count, sinceBuild and sinceBuild ~= "" and (" (since " .. sinceBuild .. ")") or ""))
    return
  end

  if cmd == "removed" then
    local fromID, toID, limit = nil, nil, nil
    for token in (rest or ""):gmatch("%S+") do
      if token:match("^range=") then local a,b=token:match("^range=(%d+)%-([%d]+)$"); if a and b then fromID=tonumber(a); toID=tonumber(b) end
      elseif token:match("^limit=") then local n=tonumber(token:match("^limit=(%d+)$")); if n and n>0 then limit=n end
      end
    end

    -- Build rows (with expansion) + per-shard
    local rows, count = {}, 0
    local sharded = {}

    ForEachRecord(function(id, rec, sv, svName)
      if (not fromID or id >= fromID) and (not toID or id <= toID) then
        if isRemovedCandidate(rec) then
          local av = rec.availability or {}
          local row = {
            title                   = rec.core and rec.core.title or "",
            firstAvailableBuild     = av.firstAvailable and av.firstAvailable.build or "",
            firstAvailableExpansion = av.firstAvailable and expansionFromTOC(av.firstAvailable.interface) or "",
            lastAvailableBuild      = av.lastAvailable and av.lastAvailable.build or "",
            lastAvailableExpansion  = av.lastAvailable and expansionFromTOC(av.lastAvailable.interface) or "",
            lastMissingBuild        = av.lastMissing and av.lastMissing.build or "",
            lastMissingExpansion    = av.lastMissing and expansionFromTOC(av.lastMissing.interface) or "",
            removedAtBuild          = av.lastMissing and av.lastMissing.build or "",
            removedAtExpansion      = av.lastMissing and expansionFromTOC(av.lastMissing.interface) or "",
          }
          rows[id] = row
          count = count + 1
          local key = shardKeyFromSVName(svName)
          if key then
            local bucket = sharded[key]
            if not bucket then
              local a,b = shardBoundsFromKey(key)
              bucket = {
                meta = {
                  from = a, to = b,
                  includes = {
                    "title",
                    "firstAvailableBuild","firstAvailableExpansion",
                    "lastAvailableBuild","lastAvailableExpansion",
                    "lastMissingBuild","lastMissingExpansion",
                    "removedAtBuild","removedAtExpansion",
                  },
                },
                rows = {},
              }
              sharded[key] = bucket
            end
            sharded[key].rows[id] = row
          end
          if limit and count >= limit then return false end
        end
      end
    end)

    if count == 0 then
      Print("No removed candidates found with current data.")
      return
    end

    -- Persist consolidated + per-shard
    QuestProbeIndex.removed = {
      meta = {
        generatedAt   = time(),
        addonVersion  = ADDON_VERSION,
        schemaVersion = SCHEMA_VERSION,
        range         = { from = fromID, to = toID },
        total         = count,
        includes      = {
          "title",
          "firstAvailableBuild","firstAvailableExpansion",
          "lastAvailableBuild","lastAvailableExpansion",
          "lastMissingBuild","lastMissingExpansion",
          "removedAtBuild","removedAtExpansion",
        },
      },
      rows = rows,
    }

    local totalShards, totalRows = 0, 0
    for _, b in pairs(sharded) do
      local c = 0; for _ in pairs(b.rows) do c = c + 1 end
      b.meta.total = c
      totalShards = totalShards + 1
      totalRows = totalRows + c
    end
    QuestProbeIndex.removedSharded = {
      meta = {
        generatedAt   = time(),
        addonVersion  = ADDON_VERSION,
        schemaVersion = SCHEMA_VERSION,
        totalShards   = totalShards,
        totalRows     = totalRows,
      },
      shards = sharded,
    }

    -- Console preview (brief)
    local printed = 0
    for id, r in pairs(rows) do
      Print(("[%d] %s  first=%s (%s), lastAvail=%s (%s), removedAt=%s (%s)")
        :format(id,
          r.title ~= "" and r.title or "<no title>",
          r.firstAvailableBuild or "-", r.firstAvailableExpansion or "-",
          r.lastAvailableBuild or "-",  r.lastAvailableExpansion or "-",
          r.removedAtBuild or "-",      r.removedAtExpansion or "-"
        ))
      printed = printed + 1
      if limit and printed >= limit then break end
    end
    Print(("Removed candidates: %d"):format(count))
    return
  end

  -- ======================
  -- Viewer commands
  -- ======================
  if cmd == "show" then
    local which, arg = rest:match("^(%S+)%s*(.*)$")
    which = (which or ""):lower()
    local qid = tonumber(arg)

    if which == "exportbuilds" then
      if not qid then Print("Usage: /qprobe show exportbuilds <questId>"); return end
      local t = _G.QuestProbeExportBuilds
      if not (t and t.rows and t.rows[qid]) then Print("No exportbuilds row found for quest", qid); return end
      local r = t.rows[qid]
      Print(("exportbuilds[%d]: version=%s build=%s interface=%s expansion=%s firstAt=%s lastAt=%s")
        :format(qid, tostring(r.version or ""), tostring(r.build or ""), tostring(r.interface or ""),
                tostring(r.expansion or ""), tostring(r.firstCollectedAt or ""), tostring(r.lastCollectedAt or "")))
      return
    end

    if which == "added" then
      if not qid then Print("Usage: /qprobe show added <questId>"); return end
      local t = QuestProbeIndex.added
      if not (t and t.rows and t.rows[qid]) then Print("No added row found for quest", qid); return end
      local r = t.rows[qid]
      Print(("added[%d]: title=%s first=%s (%s) lastAvail=%s (%s)")
        :format(qid, r.title ~= "" and r.title or "<no title>",
                tostring(r.firstAvailableBuild or "-"), tostring(r.firstAvailableExpansion or "-"),
                tostring(r.lastAvailableBuild or "-"),  tostring(r.lastAvailableExpansion or "-")))
      return
    end

    if which == "removed" then
      if not qid then Print("Usage: /qprobe show removed <questId>"); return end
      local t = QuestProbeIndex.removed
      if not (t and t.rows and t.rows[qid]) then Print("No removed row found for quest", qid); return end
      local r = t.rows[qid]
      Print(("removed[%d]: title=%s first=%s (%s) lastAvail=%s (%s) removedAt=%s (%s)")
        :format(qid, r.title ~= "" and r.title or "<no title>",
                tostring(r.firstAvailableBuild or "-"), tostring(r.firstAvailableExpansion or "-"),
                tostring(r.lastAvailableBuild or "-"),  tostring(r.lastAvailableExpansion or "-"),
                tostring(r.removedAtBuild or "-"),      tostring(r.removedAtExpansion or "-")))
      return
    end

    Print("Usage: /qprobe show exportbuilds|added|removed <questId>")
    return
  end

  if cmd == "shard" then
    local sub, rest2 = rest:match("^(%S+)%s*(.*)$")
    sub = (sub or ""):lower()
    if sub == "show" or sub == "" then
      Print(("Shard size: %d (IDs per file)"):format(ShardSize()))
      return
    end
    if sub == "size" then
      local n = tonumber(rest2)
      if not n then Print("Usage: /qprobe shard size <n>"); return end
      n = clamp(math.floor(n), 1000, 200000)
      QuestProbeIndex.shardSize = n
      missingShardWarned = {}
      Print(("Shard size set to %d. Run /qprobe shard migrate to re-shard existing data."):format(n))
      return
    end
    if sub == "migrate" then
      ReshardAllData()
      return
    end
    Print("Usage: /qprobe shard show | size <n> | migrate")
    return
  end

  if cmd == "shardlist" then
    local tot = 0
    ForEachRecord(function() end) -- refresh counts
    for addon, meta in pairs(QuestProbeIndex.shards) do
      Print(("[%s] %d..%d  loaded=%s  count=%s"):format(
        addon, meta.from or -1, meta.to or -1, meta.loaded and "yes" or "no", tostring(meta.lastCount or "?")))
      tot = tot + (meta.lastCount or 0)
    end
    Print(("Total records across shards: %d"):format(tot))
    return
  end

  if cmd == "migrate" then
    migrateMonolithicIfPresent()
    return
  end

  if cmd == "status" then
    local saved = 0; ForEachRecord(function() saved = saved + 1 end)
    local pend = 0; for _ in pairs(queue.pending) do pend = pend + 1 end
    local lr = (QuestProbeIndex.runtime or {}).lastRange
    if lr then
      Print(("Active=%s, Queue=%d/%d, Pending=%d, Saved=%d  RangeResume=%d..%d at next=%s  Tick=%.3f s  ShardSize=%d")
        :format(queue.active and "yes" or "no", queue.index, #queue.list, pend, saved, lr.from or -1, lr.to or -1, lr.next or "nil", queue.tick, ShardSize()))
    else
      Print(("Active=%s, Queue=%d/%d, Pending=%d, Saved=%d  Tick=%.3f s  ShardSize=%d")
        :format(queue.active and "yes" or "no", queue.index, #queue.list, pend, saved, queue.tick, ShardSize()))
    end
    return
  end

  if cmd == "stop" then
    queueReset()
    Print("Stopped.")
    return
  end

  if cmd == "clear" then
    -- Danger: wipes ALL shards
    ForEachRecord(function(_, _, sv) sv.quests = {} end)
    Print("Cleared all QuestProbe shard data (sv.quests in each shard).")
    return
  end

  if cmd == "build" then
    local ver, build, date, toc = GetBuildInfo()
    Print(("Build: %s Version: %s Date: %s TOC: %s"):format(build, ver, date, tostring(toc)))
    return
  end

  Print("Unknown command. Try /qprobe help")
end
