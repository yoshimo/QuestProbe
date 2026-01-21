
-- Ensures the separate SavedVariables (physical file: QuestProbe_ExportBuilds.lua)
QuestProbeExportBuilds        = QuestProbeExportBuilds        or { meta = {}, rows = {} }
QuestProbeExportBuildsSharded = QuestProbeExportBuildsSharded or { meta = {}, shards = {} }

-- Defensive shape (keeps fields consistent if file was previously empty)
QuestProbeExportBuilds.meta.generatedAt   = QuestProbeExportBuilds.meta.generatedAt   or 0
QuestProbeExportBuilds.meta.addonVersion  = QuestProbeExportBuilds.meta.addonVersion  or ""
QuestProbeExportBuilds.meta.schemaVersion = QuestProbeExportBuilds.meta.schemaVersion or 0
QuestProbeExportBuilds.meta.which         = QuestProbeExportBuilds.meta.which         or "first"
QuestProbeExportBuilds.meta.range         = QuestProbeExportBuilds.meta.range         or { from = nil, to = nil }
QuestProbeExportBuilds.meta.total         = QuestProbeExportBuilds.meta.total         or 0
QuestProbeExportBuilds.meta.includes      = QuestProbeExportBuilds.meta.includes      or {}

QuestProbeExportBuildsSharded.meta.generatedAt   = QuestProbeExportBuildsSharded.meta.generatedAt   or 0
QuestProbeExportBuildsSharded.meta.addonVersion  = QuestProbeExportBuildsSharded.meta.addonVersion  or ""
QuestProbeExportBuildsSharded.meta.schemaVersion = QuestProbeExportBuildsSharded.meta.schemaVersion or 0
QuestProbeExportBuildsSharded.meta.which         = QuestProbeExportBuildsSharded.meta.which         or "first"
QuestProbeExportBuildsSharded.meta.totalShards   = QuestProbeExportBuildsSharded.meta.totalShards   or 0
QuestProbeExportBuildsSharded.meta.totalRows     = QuestProbeExportBuildsSharded.meta.totalRows     or 0
