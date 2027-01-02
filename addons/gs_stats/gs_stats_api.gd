extends RefCounted

## GameSpice Stats's API level. The rule for bumping it is on [GSAddonApi].
##
## LEVEL rises by one for anything a game could call that did not exist before. OLDEST is
## raised to LEVEL when something a game could have called is removed or changes meaning,
## because every pack built before that no longer compiles against this addon.

# 1: everything before this file existed.
# 2: GSStatsTracker.record_later(), apply_pending(), pending_players(); GSStatsValues.fold();
#    GSStatsEventFeed.batched (hits, penetrations, wall passes and shots held until the tick's apply).
# 3: GSStatsTally (GameSpice Sim sums the held readings; GSStatsTally.native switches it off).
# 4: GSStatsReporter.save_pending() (saves what is not yet accepted, for the next start to send).
# 5: GSStatsEventFeed.native (GSSimStatFeed files hits, walls and shots), GSStatsPoints.assists (GSSimAssists),
#    GSStatsTracker.handles_changed. GSStatsValues.fold() and GSStatsTally.native are gone.
# 6: Gone with the move into GameSpice Sim (needs 1130): GSStatsTally.kind_of, kinds, slot_of, add_kind, hold, holds,
#    holding, announce and settle.
const LEVEL := 6
const OLDEST := 6
