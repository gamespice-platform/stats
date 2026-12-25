@tool
class_name GSStatsTracker
extends Node

## Counts statistics for the players on a server and reports them.
##
## The runtime half of GameSpice Stats: a game calls [method record] as things happen,
## the tracker keeps a per-player set for the session and a delta since the last
## report, and on a timer it hands the deltas to a [GSStatsReporter] and forgets
## them. A player who leaves is reported one last time and dropped.
##
## [codeblock]
## var tracker := GSStatsTracker.new()
## tracker.schema = preload("res://stats.tres")
## tracker.reporter.client = backbone      # GameSpice Auth's GSBackboneClient
## add_child(tracker)
##
## tracker.begin(player_key, display_name)  # on join; player_key is the scoped id
## tracker.record(player_key, &"kills")     # +1 on a counter
## tracker.record(player_key, &"top_speed", 41.2)   # a best keeps the higher
## tracker.end(player_key)                  # on leave; reports and forgets
## [/codeblock]
##
## [b]Where this runs.[/b] On the process that holds the integration credential:
## a dedicated server, or the app's own service. Never in a client build — an
## integration token in a client is a token in every player's hands, and a stat
## a client reports about itself is a stat it chose.
##
## [b]Deltas, not totals, leave the process.[/b] A counter's delta is what was
## added since the last flush; a gauge's is its newest reading; a best's is the
## best since. The backbone merges each by the same kind, so two servers
## reporting the same player, or one server restarting mid-session, add up
## rather than overwrite. The session set is for the game's own HUD and is never
## sent.
##
## [b]And optionally a store of lifetime totals, beside the backbone or instead of it.[/b]
## With [member store] set, every delta the tracker would report is also merged into the
## store at the same moment — a checkpoint (a flush, a leave, shutdown) — by the same rule.
## A server with no backbone still keeps every player's totals; one with both keeps both,
## and the two cannot disagree about which readings they were told of.

const CHANNEL := "stats"

## Cells per stat whose keys [method record_later] keeps worked out; past it the cache starts over.
const CELL_KEYS_KEPT := 4096

## Emitted when a reading is recorded. [param value] is the session value after it.
signal recorded(player_id: StringName, stat_id: StringName, value: float)

## Emitted before a player's session closes, while [method session_values] still answers for them.
signal session_ending(player_id: StringName)

## Emitted when a player's session closes, with its row (id, player, server, map, joined, left, duration).
signal session_ended(session: Dictionary)

## Emitted when a reading is refused: an undeclared stat, a non-finite number.
signal refused(player_id: StringName, stat_id: StringName, reason: String)

## Emitted by [method event] after its rules ran, so medals or achievements can share the stream.
signal event_seen(player_id: StringName, event_name: StringName, data: Dictionary)

## Emitted after each flush, successful or not.
signal reported(result: GSResult)

## Emitted after each write to [member store], successful or not.
signal stored(result: GSResult)

@export_group("Stats")

@export var schema: GSStatsSchema = null

## Read the schema from this JSON file when [member schema] is unset.
@export_file("*.json") var schema_file: String = ""

@export_group("Reporting")

## Hand deltas to the reporter at all. Off, every counter still works and nothing leaves the
## process; on, only stats marked [member GSStatsDef.publish] go.
@export var report_to_backbone: bool = false

## Seconds between flushes. 0 leaves flushing to the caller.
@export_range(0.0, 600.0, 1.0, "or_greater") var report_interval: float = 30.0

## Declare the schema to the backbone when reporting starts.
@export var define_on_start: bool = true

@export_group("Event log")

## Keep an append-only row per accepted reading, for [method drain_events].
@export var log_events: bool = false

## Oldest rows are dropped past this, so a consumer that never drains cannot grow memory.
## 0 keeps every row (memory is then the consumer's to drain).
@export_range(0, 1000000, 100, "or_greater") var max_events: int = 50000

## Put the linked TMC user id on sessions that were begun with one. Off, sessions stay opaque.
@export var link_tmc_user: bool = false

## Optional [code]func(player_id: StringName) -> bool[/code] saying a player is a bot, for a
## [method begin] whose meta has no `is_bot`. Bots never carry a linked-user claim.
var bot_check: Callable = Callable()

## Optional `func() -> float` returning seconds, for [member GSStatsDef.max_rate]; the engine clock when unset.
var clock: Callable = Callable()

var reporter := GSStatsReporter.new()

## Where lifetime totals are kept: a [GSStatsStore], or anything with the same
## [code]merge(player_id, values, schema, player_name)[/code] coroutine. Null keeps none.
##
## [b]Untyped on purpose[/b], so a game can hand it its own store — one that writes through
## a service it already has — without subclassing anything. Assign it before the tracker
## enters the tree, so the flush timer is started for it; a store that suspends must be
## opened first.
var store = null

## player id -> {"name": String, "session": GSStatsValues, "delta": GSStatsValues}
var _players: Dictionary = {}
var _timer: Timer = null
var _started: bool = false
var _defined: bool = false
var _events: Array[Dictionary] = []
var _session_seq: int = 0

## axis -> value: breakdown values applied to every record that does not name its own.
var _context: Dictionary = {}

## player id -> {"name": String, "values": GSStatsValues}: deltas checkpointed for the store
## and not yet written to it. The store's half of what the reporter's queue is.
var _store_pending: Dictionary = {}
var _store_writing: bool = false
## What [method record_later] holds until [method apply_pending]:
## player -> {stat -> [readings, cells, dims by cell]}, readings and their cells in the order they came.
var _pending: Dictionary = {}
## Sums the held readings instead of [member _pending] when GameSpice Sim is there; else null.
var _tally: GSStatsTally = null
## stat id -> {cell -> PackedStringArray of "stat|axis:value" keys}, worked out under the current context.
var _cell_keys: Dictionary = {}
var _store_failing: bool = false


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	var res := start()
	if not res.ok:
		GSLog.result(CHANNEL, "stats tracker", res)


func start() -> GSResult:
	if _started:
		return GSResult.success(self)

	if schema == null and schema_file != "":
		var loaded := GSStatsSchema.load_json(schema_file)
		if not loaded.ok:
			return loaded
		schema = loaded.value

	if schema == null:
		return GSResult.fail(
			GSError.CODE_STATE, "The tracker has no schema.", "assign schema or schema_file"
		)

	var valid := schema.validate()
	if not valid.ok:
		return valid

	reporter.schema = schema
	if store != null and store.get("schema") == null:
		store.set("schema", schema)

	if (report_to_backbone or store != null) and report_interval > 0.0:
		_timer = Timer.new()
		_timer.name = "ReportTimer"
		_timer.wait_time = report_interval
		_timer.autostart = true
		_timer.timeout.connect(_on_report_due)
		add_child(_timer)

	_started = true
	_tally = GSStatsTally.make()

	GSLog.info(
		CHANNEL,
		"stats tracker ready",
		{
			"stats": schema.size(),
			"published": schema.published().size(),
			"reporting": report_to_backbone,
			"store": store != null,
		}
	)

	return GSResult.success(self)


func _exit_tree() -> void:
	_settle_all()
	if not _started or (not report_to_backbone and store == null):
		return
	_checkpoint_all()
	if report_to_backbone:
		# Before anything is awaited: a process that is quitting may not live to see an answer.
		reporter.save_pending()
	if store != null:
		# Awaited, like the reporter's: a server that stops between flushes does not lose
		# the last interval of everybody's lifetime totals either.
		await flush_store()
		store.finish()
	if report_to_backbone and (reporter.queued() > 0 or reporter.pending_kills() > 0):
		# A final, awaited flush so a server that stops between reports does not
		# lose the last interval of every player's play.
		await reporter.flush_all()


# --- Players ----------------------------------------------------------------

## Starts counting for a player and opens their session. Idempotent; a second call updates the name.
##
## [param meta] may carry `session_id`, `server`, `map` and `tmc_user` (kept only with [member link_tmc_user]).
func begin(player_id: StringName, player_name: String = "", meta: Dictionary = {}) -> void:
	if _players.has(player_id):
		(_players[player_id] as Dictionary)["name"] = player_name
		return
	_session_seq += 1
	var sid := str(meta.get("session_id", ""))
	if sid == "":
		sid = "%d-%d-%d" % [int(Time.get_unix_time_from_system()), randi() % 1000000, _session_seq]
	var bot := bool(meta["is_bot"]) if meta.has("is_bot") else (bot_check.is_valid() and bool(bot_check.call(player_id)))
	_players[player_id] = {
		"is_bot": bot,
		"name": player_name,
		"session": GSStatsValues.new(),
		"delta": GSStatsValues.new(),
		"rate": {},
		"session_id": sid,
		"joined": Time.get_unix_time_from_system(),
		"server": str(meta.get("server", "")),
		"map": str(meta.get("map", _context.get("map", ""))),
		"tmc_user": str(meta.get("tmc_user", "")) if link_tmc_user and not bot else "",
	}
	if report_to_backbone:
		reporter.note_session(_session_row(player_id, _players[player_id], 0.0), player_name)


## Stops counting for a player: their outstanding delta is queued and they are
## forgotten. Returns the session set, for a "match summary".
func end(player_id: StringName) -> GSStatsValues:
	if not _players.has(player_id):
		return GSStatsValues.new()
	_settle(player_id)
	session_ending.emit(player_id)
	if _tally != null:
		_tally.drop(player_id)
	var row: Dictionary = _players[player_id]
	_checkpoint(player_id, row)
	_players.erase(player_id)
	var closed := _session_row(player_id, row, Time.get_unix_time_from_system())
	if report_to_backbone:
		reporter.note_session(closed, str(row["name"]))
	session_ended.emit(closed)
	return row["session"]


## The player's open session as a row: id, player key, server, map, join and (when open) no leave.
func session_info(player_id: StringName) -> Dictionary:
	if not _players.has(player_id):
		return {}
	var out := _session_row(player_id, _players[player_id], 0.0)
	out["name"] = (_players[player_id] as Dictionary)["name"]
	return out


func _session_row(player_id: StringName, row: Dictionary, left: float) -> Dictionary:
	var out := {
		"session": row["session_id"], "player": String(player_id), "server": row["server"],
		"map": row["map"], "joined": row["joined"], "is_bot": row["is_bot"],
	}
	if left > 0.0:
		out["left"] = left
		out["duration"] = left - float(row["joined"])
	if row["tmc_user"] != "":
		out["tmc_user"] = row["tmc_user"]
	return out


## Returns the logged event rows and empties the log. Each row is
## `{session, player, is_bot, stat, dims, value, t}`, the append-only shape a column store takes as
## it is; tables, totals and timeframes are queries over it.
func drain_events() -> Array[Dictionary]:
	var out := _events.slice(-max_events) if max_events > 0 else _events
	_events = []
	return out


func has_player(player_id: StringName) -> bool:
	return _players.has(player_id)


func players() -> Array[StringName]:
	var out: Array[StringName] = []
	for id in _players:
		out.append(id)
	return out


## The player's session values so far. Empty for an unknown player.
func session_values(player_id: StringName) -> GSStatsValues:
	if not _players.has(player_id):
		return GSStatsValues.new()
	_settle(player_id)
	return (_players[player_id] as Dictionary)["session"]


# --- Recording --------------------------------------------------------------

## Sets tracker-wide breakdown values, e.g. `{map = &"dm_canyon"}` on map load.
##
## Merged over what was set before; an empty value clears that axis.
func set_context(dims: Dictionary) -> void:
	# Held readings land in the cells of the context they were made in.
	_settle_all()
	_cell_keys.clear()
	_tally = GSStatsTally.make() if _started else null
	for axis in dims:
		if str(dims[axis]) == "":
			_context.erase(str(axis))
		else:
			_context[str(axis)] = str(dims[axis])


## Records who killed whom, for the per-pair table on the site. Only sent with [member report_to_backbone].
## [param meta] may carry killer_name, victim_name, killer_bot, victim_bot, headshot, map, mode; a bot id is
## one the caller flags, since the tracker only knows the players it began.
func record_kill(killer: StringName, victim: StringName, weapon: String = "", meta: Dictionary = {}) -> bool:
	if not report_to_backbone:
		return false
	var k: Dictionary = _players.get(killer, {})
	var v: Dictionary = _players.get(victim, {})
	return reporter.note_kill({
		"killer": String(killer), "victim": String(victim),
		"killer_name": str(meta.get("killer_name", k.get("name", ""))),
		"victim_name": str(meta.get("victim_name", v.get("name", ""))),
		"killer_bot": bool(meta.get("killer_bot", k.get("is_bot", false))),
		"victim_bot": bool(meta.get("victim_bot", v.get("is_bot", false))),
		"weapon": weapon, "map": str(meta.get("map", _context.get("map", ""))), "mode": str(meta.get("mode", _context.get("mode", ""))),
		"t": int(Time.get_unix_time_from_system()), "headshot": bool(meta.get("headshot", false)),
	})


func context() -> Dictionary:
	return _context.duplicate()


## Applies a reading to a player's session and delta, by the stat's kind.
##
## [param value] defaults to one, which is what a counter usually wants. A
## player not begun is begun with no name, so a game that only ever calls this
## still works; naming them is what [method begin] is for.
##
## [param dims] names breakdown values (`{weapon = &"rifle"}`); axes the stat does not break
## down by are ignored and missing ones come from [method set_context].
func record(player_id: StringName, stat_id: StringName, value: float = 1.0, dims: Dictionary = {}) -> GSResult:
	# Readings of this stat held earlier go in first, so the sums run in the order they came.
	if not _pending.is_empty() and _pending.has(player_id) and (_pending[player_id] as Dictionary).has(stat_id):
		_apply_player(player_id)
	elif _tally != null and _tally.holds(player_id, stat_id):
		_settle(player_id)
	if not _started:
		var s := start()
		if not s.ok:
			return s

	var def := schema.find(stat_id)
	if def == null:
		refused.emit(player_id, stat_id, "undeclared")
		return GSResult.fail(
			GSError.CODE_INVALID, "No such stat is declared.", String(stat_id)
		)
	if def.derived != null:
		refused.emit(player_id, stat_id, "derived")
		return GSResult.fail(
			GSError.CODE_INVALID, "A derived stat is computed, not recorded.", String(stat_id)
		)

	if not _players.has(player_id):
		begin(player_id)

	var row: Dictionary = _players[player_id]
	var session: GSStatsValues = row["session"]
	var delta: GSStatsValues = row["delta"]

	var why := ""
	if is_finite(value):
		why = def.misfit(session.get_value(stat_id), value, session.has(stat_id))
	if why != "":
		refused.emit(player_id, stat_id, why)
		return GSResult.fail(GSError.CODE_INVALID, "A reading does not fit its stat.", "%s: %s" % [stat_id, why])

	if def.max_rate > 0.0 and not _within_rate(row, def, value):
		refused.emit(player_id, stat_id, "over_rate")
		return GSResult.fail(GSError.CODE_QUOTA, "A reading grows faster than max_rate allows.", String(stat_id))

	var cell_dims := _cell_dims(def, dims)
	var applied := session.record(def, value, cell_dims)
	if not applied.ok:
		refused.emit(player_id, stat_id, applied.code())
		return applied
	delta.record(def, value, cell_dims)

	if log_events:
		_log_event(row, player_id, stat_id, value, dims)
	recorded.emit(player_id, stat_id, float(applied.value))
	return applied


## Holds a counter reading for [method apply_pending], which a game calls once per tick: the same
## totals and cells as one [method record] per reading (each held reading is added in the order it
## came), for a dictionary append per reading instead of a validation, two merges and a signal.
##
## [param cell] names [param dims]: for one stat, the same cell always comes with the same dims, so the
## breakdown cells are worked out once per cell rather than once per reading.
##
## Recorded at once instead, so nothing a held reading could change is held: an undeclared, derived or
## non-counter stat; a stat with a [code]max_rate[/code], a minimum or a maximum; a reading that is not
## finite or does not fit its type; and every reading while [member log_events] is on. Reading the
## tracker (a player's session values, a leave, a flush, a context change) applies what is held first.
## [signal recorded] fires once per player and stat per apply, with the session value after it.
## Returns whether the reading was held or recorded.
func record_later(player_id: StringName, stat_id: StringName, value: float, dims: Dictionary, cell: String) -> bool:
	var def: GSStatsDef = schema.find(stat_id) if _started else null
	if def == null or log_events or not _holdable(def, value):
		return record(player_id, stat_id, value, dims).ok
	if not _players.has(player_id):
		begin(player_id)
	if _tally != null:
		var kind := _tally.kind_of(stat_id, cell)
		if kind < 0:
			if _tally.kinds() >= CELL_KEYS_KEPT:
				_settle_all()
				_tally = GSStatsTally.make()
				return record_later(player_id, stat_id, value, dims, cell)
			kind = _tally.add_kind(stat_id, cell, _cell_keys_for(def, cell, dims))
		var row: Dictionary = _players[player_id]  # perf-lint: allow untyped_array a player's row holds mixed values
		_tally.hold(player_id, kind, value, row["session"], row["delta"])
		return true
	var held: Variant = _pending.get(player_id)
	if held == null:
		held = {}
		_pending[player_id] = held
	var entry: Variant = held.get(stat_id)
	if entry == null:
		entry = [[], [], {}]
		held[stat_id] = entry
	(entry[0] as Array).append(value)
	(entry[1] as Array).append(cell)
	if not (entry[2] as Dictionary).has(cell):
		entry[2][cell] = dims
	return true


## Folds every reading [method record_later] holds into the sessions and deltas. Nearly free when
## nothing is held. With a [GSStatsTally] this only announces the new totals: the sets are written when read.
func apply_pending() -> void:
	if _tally != null:
		_tally.announce(recorded)
	if _pending.is_empty():
		return
	for player_id: StringName in _pending.keys():
		_apply_player(player_id)


func pending_players() -> int:
	return _pending.size() if _tally == null else _tally.waiting()


## Brings one player's stored sets up to date.
func _settle(player_id: StringName) -> void:
	if _pending.has(player_id):
		_apply_player(player_id)
	if _tally != null and _tally.holding(player_id):
		var row: Dictionary = _players[player_id]  # perf-lint: allow untyped_array a player's row holds mixed values
		_tally.settle(player_id, row["session"], row["delta"], recorded)


func _settle_all() -> void:
	for player_id: StringName in _players.keys():
		_settle(player_id)


## A counter whose every reading is accepted, whatever came before: what [method record_later] may hold.
static func _holdable(def: GSStatsDef, value: float) -> bool:
	if def.kind != GSStatsDef.Kind.COUNTER or def.derived != null or def.max_rate > 0.0 or def.has_min or def.has_max:
		return false
	if not is_finite(value):
		return false
	match def.value_type:
		GSStatsDef.ValueType.INT:
			return value == floorf(value)
		GSStatsDef.ValueType.BOOL:
			return false
		GSStatsDef.ValueType.DURATION:
			return value >= 0.0
	return true


func _apply_player(player_id: StringName) -> void:
	var held: Dictionary = _pending[player_id]
	_pending.erase(player_id)
	var row: Dictionary = _players.get(player_id, {})
	if row.is_empty():
		return
	var session: GSStatsValues = row["session"]
	var delta: GSStatsValues = row["delta"]
	for stat_id: StringName in held:
		var entry: Array = held[stat_id]
		var def := schema.find(stat_id)
		if def == null:
			continue
		var tags: Array = entry[1]
		var dims_by_cell: Dictionary = entry[2]
		var keys: Array = []
		keys.resize(tags.size())
		for i in tags.size():
			keys[i] = _cell_keys_for(def, tags[i], dims_by_cell[tags[i]])
		session.fold(stat_id, entry[0], keys)
		delta.fold(stat_id, entry[0], keys)
	for stat_id: StringName in held:
		recorded.emit(player_id, stat_id, session.get_value(stat_id))


## The "stat|axis:value" keys a reading of [param def] named [param cell] lands in, kept per cell.
func _cell_keys_for(def: GSStatsDef, cell: String, dims: Dictionary) -> PackedStringArray:
	var by_cell: Variant = _cell_keys.get(def.id)
	if by_cell == null:
		by_cell = {}
		_cell_keys[def.id] = by_cell
	var known: Variant = by_cell.get(cell)
	if known != null:
		return known
	var keys := PackedStringArray()
	var cell_dims := _cell_dims(def, dims)
	for axis in cell_dims:
		keys.append(GSStatsValues.cell_key(def.id, "%s:%s" % [axis, cell_dims[axis]]))
	if by_cell.size() >= CELL_KEYS_KEPT:
		by_cell.clear()
	by_cell[cell] = keys
	return keys


## Runs every rule listening for [param event_name] over [param data] and returns how many readings
## landed. [param data] may carry `tags` (a PackedStringArray), numeric fields a rule's value names,
## and breakdown values (`weapon`).
func event(player_id: StringName, event_name: StringName, data: Dictionary = {}) -> int:
	if not _started and not start().ok:
		return 0
	var landed := 0
	for rule in schema.rules:
		if rule.on != event_name:
			continue
		var reading := rule.reading(player_id, data)
		if is_nan(reading):
			continue
		if record(player_id, rule.stat, reading, data).ok:
			landed += 1
	event_seen.emit(player_id, event_name, data)
	return landed


## A token bucket per player and stat: max_rate per minute, full at the start, refilled by time.
func _within_rate(row: Dictionary, def: GSStatsDef, value: float) -> bool:
	if value <= 0.0:
		return true
	var now := float(clock.call()) if clock.is_valid() else Time.get_ticks_msec() / 1000.0
	var buckets: Dictionary = row["rate"]
	var b: Dictionary = buckets.get(def.id, {"tokens": def.max_rate, "t": now})
	var tokens := minf(def.max_rate, float(b["tokens"]) + (now - float(b["t"])) * def.max_rate / 60.0)
	if value > tokens:
		b["tokens"] = tokens
		b["t"] = now
		buckets[def.id] = b
		return false
	buckets[def.id] = {"tokens": tokens - value, "t": now}
	return true


func _log_event(row: Dictionary, player_id: StringName, stat_id: StringName, value: float, dims: Dictionary) -> void:
	var all := _context.duplicate()
	for k in dims:
		if typeof(dims[k]) in [TYPE_STRING, TYPE_STRING_NAME]:
			all[str(k)] = str(dims[k])
	var clean := {}
	for k in all:
		var v := str(all[k])
		if v != "" and GSStatsDef.is_valid_id(str(k)) and GSStatsDef.is_valid_id(v):
			clean[str(k)] = v
	_events.append({
		"session": row["session_id"], "player": String(player_id), "stat": String(stat_id),
		"dims": clean, "is_bot": row["is_bot"], "value": value, "t": Time.get_unix_time_from_system(),
	})
	if max_events > 0 and _events.size() > max_events * 1.1:  # late: a trim copies the whole log
		_events = _events.slice(_events.size() - max_events)


## The cells a reading also lands in: one per breakdown axis that has a usable value.
func _cell_dims(def: GSStatsDef, dims: Dictionary) -> Dictionary:
	var out := {}
	for axis in def.breakdowns:
		var v := str(dims.get(axis, dims.get(StringName(axis), _context.get(axis, ""))))
		if v == "":
			continue
		if not GSStatsDef.is_valid_id(v):
			GSLog.debug(CHANNEL, "breakdown value skipped", {"axis": axis, "value": v.substr(0, 24)})
			continue
		out[axis] = v
	return out


# --- Reporting --------------------------------------------------------------

## Moves every player's delta into the reporter's queue, then flushes.
##
## What the timer calls. Callable directly at a round end so the board on the
## site moves when the round does rather than up to an interval later.
##
## With a [member store], the same deltas are written to it first. The result is the
## reporter's when reporting is on and the store's when only the store is; the store's is
## also emitted as [signal stored].
func flush() -> GSResult:
	if not report_to_backbone:
		if store == null:
			return GSResult.success(0)
		_checkpoint_all()
		return await flush_store()

	if define_on_start and not _defined and reporter.is_available():
		var defined := await reporter.define()
		if defined.ok:
			_defined = true
		else:
			# Filing still works against stats the site already knows; a define
			# that failed is retried on the next flush, and said so once.
			GSLog.warn(
				CHANNEL,
				"could not declare the stats schema; will retry",
				{"why": defined.error.message}
			)

	_checkpoint_all()
	if store != null:
		await flush_store()
	var res := await reporter.flush_all()
	reported.emit(res)
	return res


func _checkpoint_all() -> void:
	_settle_all()
	for id in _players:
		_checkpoint(id, _players[id])


## Queues a player's delta and clears it. Does nothing for an empty delta.
func _checkpoint(player_id: StringName, row: Dictionary) -> void:
	var delta: GSStatsValues = row["delta"]
	if delta.is_empty():
		return
	if store != null:
		# The same delta the reporter is about to be handed, at the same moment, so the
		# store and the backbone are told of exactly the same readings.
		_pend_for_store(player_id, str(row["name"]), delta)
	if not report_to_backbone:
		# Reporting off queues nothing: a leaver's delta would sit in a queue no flush ever sends,
		# and the reporter would warn for every unpublished stat. Cleared so it cannot grow.
		delta.clear()
		return
	var meta := {"session": row["session_id"], "bot": row["is_bot"], "user": row["tmc_user"], "map": row["map"]}
	var queued := reporter.queue(player_id, str(row["name"]), delta.to_dictionary(), meta, delta.cells)
	if not queued.ok:
		GSLog.warn(
			CHANNEL,
			"a player's stats could not be queued",
			{"player": String(player_id).substr(0, 12), "why": queued.error.message}
		)
	delta.clear()


## Writes every checkpointed delta to [member store]. Returns how many players were written.
##
## [b]A failed write keeps what did not land[/b], like the reporter's queue: a store that is
## down for ten minutes costs ten minutes of latency, not ten minutes of totals. What did not
## land is the store's [code]error.context["unapplied"][/code] when it says, and the whole
## delta when it does not.
##
## [b]Taken out before the write and put back UNDER anything newer.[/b] A player keeps
## playing while their write is in flight, and a newer checkpoint lands in the pending set
## meanwhile. Putting the failed older one back on top of it would hand a gauge its older
## reading; folding the newer one into the older keeps the order the readings happened in,
## for every kind. One write runs at a time; a second call while one is in flight returns
## and leaves its players for the next.
func flush_store() -> GSResult:
	if store == null or _store_pending.is_empty() or _store_writing:
		return GSResult.success(0)

	_store_writing = true
	var written := 0
	var failure: GSResult = null

	for player_id in _store_pending.keys():
		var row: Dictionary = _store_pending[player_id]
		_store_pending.erase(player_id)

		var res: GSResult = await store.merge(player_id, row["values"], schema, str(row["name"]))
		if res != null and res.ok:
			written += 1
			continue

		failure = res if res != null else GSResult.fail(GSError.CODE_INTERNAL, "A stats store returned nothing.")
		var unapplied: GSStatsValues = row["values"]
		if failure.error != null and failure.error.context.get("unapplied") is Dictionary:
			unapplied = GSStatsValues.from_dictionary(failure.error.context["unapplied"])
		_restore_for_store(player_id, str(row["name"]), unapplied)
		# A store that failed one player is very likely down for the next; the rest wait
		# for the next flush rather than each failing in turn.
		break

	_store_writing = false

	var result := failure if failure != null else GSResult.success(written)
	if failure != null:
		# WARN on the first failure and DEBUG while it lasts: nothing is lost yet, and a
		# store that is down for an hour would otherwise bury the line that said so.
		var fields := {"why": failure.error.message if failure.error != null else "", "players": _store_pending.size()}
		if _store_failing:
			GSLog.debug(CHANNEL, "lifetime stats still not saving", fields)
		else:
			GSLog.warn(CHANNEL, "lifetime stats are not saving; they will be retried", fields)
		_store_failing = true
	elif _store_failing and written > 0:
		_store_failing = false
		GSLog.info(CHANNEL, "lifetime stats are saving again", {"players": written})

	stored.emit(result)
	return result


## How many players have deltas waiting for [member store].
func store_pending() -> int:
	return _store_pending.size()


func _pend_for_store(player_id: StringName, player_name: String, delta: GSStatsValues) -> void:
	if not _store_pending.has(player_id):
		_store_pending[player_id] = {"name": player_name, "values": GSStatsValues.new()}
	var row: Dictionary = _store_pending[player_id]
	if player_name != "":
		row["name"] = player_name
	(row["values"] as GSStatsValues).merge_from(delta, schema)


## Puts back a write that failed, with anything checkpointed since folded in ON TOP of it.
func _restore_for_store(player_id: StringName, player_name: String, older: GSStatsValues) -> void:
	var restored := older.duplicate_values()
	var newer: Variant = _store_pending.get(player_id)
	if newer is Dictionary:
		restored.merge_from((newer as Dictionary)["values"], schema)
		if str((newer as Dictionary)["name"]) != "":
			player_name = str((newer as Dictionary)["name"])
	_store_pending[player_id] = {"name": player_name, "values": restored}


func _on_report_due() -> void:
	await flush()


func describe() -> Dictionary:
	return {
		"players": _players.size(),
		"schema": schema.describe() if schema != null else null,
		"reporting": report_to_backbone,
		"context": _context,
		"event_log": _events.size() if log_events else -1,
		"interval": report_interval,
		"defined": _defined,
		"reporter": reporter.describe(),
		"store": store.describe() if store != null and store.has_method("describe") else null,
		"store_pending": _store_pending.size(),
		"held_players": pending_players(),
	}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	var d := describe()
	var keys := d.keys()
	keys.sort()
	for k in keys:
		out.append("%-12s %s" % [str(k), str(d[k])])
	return out
