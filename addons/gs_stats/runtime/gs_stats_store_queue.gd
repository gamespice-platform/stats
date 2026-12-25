extends RefCounted
## The deltas [GSStatsTracker] has checkpointed for its store and not yet written.

const CHANNEL := "stats.store"

## player id -> {"name": String, "values": GSStatsValues}
var pending: Dictionary = {}
var writing: bool = false
var limit: int = 0
var dropped: int = 0

var _failing: bool = false


## Writes what is pending; the caller has checked there is some and no write is running.
func write(store: Variant, schema: GSStatsSchema) -> GSResult:
	writing = true
	var written := 0
	var failure: GSResult = null

	for player_id in pending.keys():
		if not pending.has(player_id):
			continue  # dropped for the limit while an earlier write was in flight
		var row: Dictionary = pending[player_id]
		pending.erase(player_id)

		var res: GSResult = await store.merge(player_id, row["values"], schema, str(row["name"]))
		if res != null and res.ok:
			written += 1
			continue

		failure = res if res != null else GSResult.fail(GSError.CODE_INTERNAL, "A stats store returned nothing.")
		var unapplied: GSStatsValues = row["values"]
		if failure.error != null and failure.error.context.get("unapplied") is Dictionary:
			unapplied = GSStatsValues.from_dictionary(failure.error.context["unapplied"])
		_restore(player_id, str(row["name"]), unapplied, schema)
		# A store that failed one player is very likely down for the next; the rest wait
		# for the next flush rather than each failing in turn.
		break

	writing = false

	var result := failure if failure != null else GSResult.success(written)
	if failure != null:
		# WARN on the first failure and DEBUG while it lasts: nothing is lost yet, and a
		# store that is down for an hour would otherwise bury the line that said so.
		var fields := {"why": failure.error.message if failure.error != null else "", "players": pending.size()}
		if _failing:
			GSLog.debug(CHANNEL, "lifetime stats still not saving", fields)
		else:
			GSLog.warn(CHANNEL, "lifetime stats are not saving; they will be retried", fields)
		_failing = true
	elif _failing and written > 0:
		_failing = false
		GSLog.info(CHANNEL, "lifetime stats are saving again", {"players": written})

	return result


func pend(player_id: StringName, player_name: String, delta: GSStatsValues, schema: GSStatsSchema, max_pending: int) -> void:
	limit = max_pending
	var row: Dictionary = pending.get(player_id, {"name": player_name, "values": GSStatsValues.new()})
	if player_name != "":
		row["name"] = player_name
	(row["values"] as GSStatsValues).merge_from(delta, schema)
	# To the back: the limit drops from the front.
	pending.erase(player_id)
	pending[player_id] = row
	_trim()


## Puts back a write that failed, with anything checkpointed since folded in ON TOP of it.
func _restore(player_id: StringName, player_name: String, older: GSStatsValues, schema: GSStatsSchema) -> void:
	var restored := older.duplicate_values()
	var newer: Variant = pending.get(player_id)
	if newer is Dictionary:
		restored.merge_from((newer as Dictionary)["values"], schema)
		if str((newer as Dictionary)["name"]) != "":
			player_name = str((newer as Dictionary)["name"])
	pending[player_id] = {"name": player_name, "values": restored}
	_trim()


func _trim() -> void:
	while limit > 0 and pending.size() > limit:
		for oldest: Variant in pending:  # perf-lint: allow all false positive, no literal
			pending.erase(oldest)
			break
		if dropped == 0:
			GSLog.warn(CHANNEL, "too many lifetime stats are waiting; the oldest are dropped", {"limit": limit})
		dropped += 1
