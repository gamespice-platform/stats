extends "res://examples/stats_selftest_sql.gd"

## Exercises gs-stats without a backbone.
##
## The backbone client is faked one level above HTTP — the untyped
## `post_integration` seam is the whole point of it — so every check here is
## about what this addon promises: that a reading merges by its kind, that a
## reporter never loses what it was given, and that an account id never leaves
## the process as a player.
##
## [codeblock]
## godot --headless --path . res://examples/stats_selftest.tscn
## [/codeblock]

const CHECKS := 307

## Sections entered against sections that ran to their last line, and against this. A
## runtime error inside a section aborts that function and nothing says so; a section that
## bailed out early after a failed guard is counted as not finished on purpose. The CHECKS
## total is the other half — see docs/testing.md.
const SECTIONS := 24


func _ready() -> void:
	GSLog.set_level(GSLog.Level.WARN)
	await _run()


func _run() -> void:
	_line("gs-stats self-test")
	_line("")

	_test_kinds()
	_test_schema()
	_test_values()
	await _test_tracker()
	await _test_reporter_coalesces()
	await _test_reporter_keeps_its_queue()
	_test_reporter_bounds_its_queue()
	_test_reporter_refuses_account_ids()
	await _test_reporter_define()
	await _test_tracker_reports_on_leave()
	await _test_reporter_reads()
	await _test_client()
	await _test_memory_store()
	await _test_tracker_store()
	await _test_sql_store()
	_test_v2_declarations()
	_test_cells_and_events()
	await _test_batch_ids()
	await _test_refused_row()
	await _test_saved_report()
	await _test_v2_submit()
	await _test_site_contract()
	await _test_kills()
	_test_held_readings()

	_line("")
	_line("%d passed, %d failed" % [_passed, _failed])
	_finish()


func _test_kinds() -> void:
	_section("kinds")

	var counter := GSStatsDef.make(&"kills", GSStatsDef.Kind.COUNTER)
	var gauge := GSStatsDef.make(&"level", GSStatsDef.Kind.GAUGE)
	var best := GSStatsDef.make(&"top_speed", GSStatsDef.Kind.BEST)
	var lowest := GSStatsDef.make(&"best_lap", GSStatsDef.Kind.LOWEST)

	_check("a counter adds", counter.merge(3.0, 4.0) == 7.0)
	_check("a gauge takes the newest", gauge.merge(3.0, 4.0) == 4.0 and gauge.merge(4.0, 3.0) == 3.0)
	_check("a best keeps the higher", best.merge(3.0, 4.0) == 4.0 and best.merge(4.0, 3.0) == 4.0)
	_check("a lowest keeps the lower", lowest.merge(3.0, 4.0) == 3.0 and lowest.merge(4.0, 3.0) == 3.0)

	# The first reading of anything is that reading — including a counter,
	# whose first submission is its first total, and a lowest, which must not
	# be compared against an implicit zero it can never beat.
	_check("a first reading stands", lowest.merge(0.0, 42.0, false) == 42.0 and counter.merge(0.0, 5.0, false) == 5.0)

	_check("kind names round-trip", GSStatsDef.kind_from_name("best") == GSStatsDef.Kind.BEST)
	_check("an unknown kind is refused", GSStatsDef.kind_from_name("median") < 0)

	best.unit = "m/s"
	best.decimals = 1
	_check("a value formats with its unit", best.format_value(41.26) == "41.3 m/s")

	_line("")
	_done()


func _test_schema() -> void:
	_section("schema")

	var schema := GSStatsSchema.new()
	schema.define(&"kills")
	schema.define(&"deaths")
	schema.define(&"top_speed", GSStatsDef.Kind.BEST, "Top speed").publish = true

	_check("a schema validates", schema.validate().ok)
	_check("a stat is found by id", schema.find(&"deaths") != null)
	_check("and a missing one is null", schema.find(&"assists") == null)
	_check("published() is the published subset", schema.published().size() == 1)

	schema.define(&"kills")
	_check("a duplicate id is refused", not schema.validate().ok)
	schema.stats.pop_back()

	schema.define(&"no spaces allowed")
	_check("a malformed id is refused", not schema.validate().ok)
	schema.stats.pop_back()

	# Round trip through the wire shape, which is also the JSON file shape.
	var parsed := GSStatsSchema.from_dictionary(schema.to_dictionary())
	_check("a schema round-trips", parsed.ok and (parsed.value as GSStatsSchema).size() == 3)
	if parsed.ok:
		var back := parsed.value as GSStatsSchema
		_check("with kinds intact", back.find(&"top_speed").kind == GSStatsDef.Kind.BEST)
		_check("and publish flags intact", back.find(&"top_speed").publish and not back.find(&"kills").publish)

	var bad := GSStatsSchema.from_dictionary({"stats": [{"id": "x", "kind": "median"}]})
	_check("an unknown kind in a file is refused", not bad.ok)

	var site_schema := GSStatsSchema.new()
	var late := site_schema.define(&"late", GSStatsDef.Kind.COUNTER, "Late")
	late.publish = true
	late.order = 2
	var early := site_schema.define(&"early", GSStatsDef.Kind.BEST, "Early")
	early.publish = true
	early.order = 1
	site_schema.define(&"private_counter").publish = false
	var ratio := site_schema.define(&"ratio", GSStatsDef.Kind.COUNTER, "Ratio")
	ratio.publish = true
	ratio.order = 3
	ratio.derived = GSStatsDerived.new()
	ratio.derived.op = GSStatsDerived.Op.DIFFERENCE
	ratio.derived.num = &"late"
	ratio.derived.den = &"early"
	var pm := site_schema.define(&"per_min", GSStatsDef.Kind.COUNTER, "Per minute")
	pm.publish = true
	pm.order = 4
	pm.derived = GSStatsDerived.new()
	pm.derived.op = GSStatsDerived.Op.PER_MINUTE
	pm.derived.num = &"late"
	pm.derived.den = &"early"
	early.format = "number"
	var doc := site_schema.to_site_defs(7)
	var rows: Array = doc["stats"]
	_check("site defs carry the format, version and app id", doc["format"] == "gs-stat-defs" and doc["version"] == 1 and doc["game"] == 7)
	_check("site defs leave the app id out when it is 0", not site_schema.to_site_defs().has("game"))
	_check("site defs list published stats in order", rows.size() == 4 and rows[0]["key"] == "early" and rows[1]["key"] == "late")
	_check("a derived stat names its inputs, difference as diff", rows[2]["derivedOp"] == "diff" and rows[2]["derivedNum"] == "late" and rows[2]["derivedDen"] == "early")
	_check("an empty format is omitted, a set one kept", not rows[1].has("format") and rows[0]["format"] == "number")
	_check("a per_minute stat is exported as ratio with scale x60", rows.size() == 4 and rows[3]["derivedOp"] == "ratio" and rows[3]["derivedScale"] == 60.0)
	ratio.derived.scale = 2.0
	_check("a scaled difference is left out of the site defs", site_schema.to_site_defs()["stats"].size() == 3)
	_check("a best stat keeps its kind in capitals", rows[0]["kind"] == "BEST")

	var many := GSStatsSchema.new()
	for i in range(GSStatsSchema.MAX_STATS + 1):
		many.define(StringName("s%d" % i))
	var capped := many.validate()
	_check("the cap refuses one too many", not capped.ok and capped.code() == GSError.CODE_QUOTA)

	_line("")
	_done()


func _test_values() -> void:
	_section("values")

	var schema := GSStatsSchema.new()
	var kills := schema.define(&"kills")
	var speed := schema.define(&"top_speed", GSStatsDef.Kind.BEST)

	var v := GSStatsValues.new()
	v.record(kills, 1.0)
	v.record(kills, 1.0)
	v.record(speed, 30.0)
	v.record(speed, 25.0)
	_check("readings merge by kind", v.get_value(&"kills") == 2.0 and v.get_value(&"top_speed") == 30.0)

	var nan := v.record(kills, NAN)
	_check("a NaN reading is refused", not nan.ok and v.get_value(&"kills") == 2.0)
	var inf := v.record(speed, INF)
	_check("and so is an infinite one", not inf.ok and v.get_value(&"top_speed") == 30.0)

	var other := GSStatsValues.new()
	other.record(kills, 3.0)
	other.record(speed, 28.0)
	other.values[&"unknown"] = 9.0
	v.merge_from(other, schema)
	_check("a merge is a walk by the same rules", v.get_value(&"kills") == 5.0 and v.get_value(&"top_speed") == 30.0)
	_check("and skips what the schema does not know", not v.has(&"unknown"))

	var read := GSStatsValues.from_dictionary({"kills": 4, "top_speed": 12.5, "name": "banana"})
	_check("a dictionary reads numerics only", read.size() == 2 and read.get_value(&"kills") == 4.0)

	_line("")
	_done()


func _test_tracker() -> void:
	_section("tracker")

	var tracker := GSStatsTracker.new()
	tracker.name = "Tracker"
	tracker.schema = _make_schema()
	tracker.report_to_backbone = false
	add_child(tracker)

	_check("the tracker starts", tracker.start().ok)

	# A GDScript lambda captures by value, so a counter incremented inside one
	# stays zero outside it. An Array is a reference and is appended instead.
	var seen: Array = []
	tracker.recorded.connect(func(_p: StringName, s: StringName, v: float) -> void:
		seen.append([s, v]))

	tracker.begin(&"p1", "Ada")
	tracker.record(&"p1", &"kills")
	tracker.record(&"p1", &"kills")
	tracker.record(&"p1", &"top_speed", 30.0)
	tracker.record(&"p1", &"top_speed", 20.0)
	tracker.record(&"p1", &"level", 3.0)
	tracker.record(&"p1", &"level", 4.0)

	var session := tracker.session_values(&"p1")
	_check(
		"a session accumulates by kind",
		session.get_value(&"kills") == 2.0
			and session.get_value(&"top_speed") == 30.0
			and session.get_value(&"level") == 4.0
	)
	_check("and each reading is signalled", seen.size() == 6)

	var undeclared := tracker.record(&"p1", &"assists")
	_check("an undeclared stat is refused", not undeclared.ok)

	tracker.record(&"p2", &"deaths", 1.0)
	_check("a player not begun is begun", tracker.has_player(&"p2"))

	# An unpublished stat, which is what the reporter warns about when it is queued.
	tracker.record(&"p1", &"secret", 5.0)
	var summary := tracker.end(&"p1")
	_check("ending returns the session", summary.get_value(&"kills") == 2.0)
	_check("and forgets the player", not tracker.has_player(&"p1"))
	# Reporting is off: a leave queues nothing and warns about nothing. It used to fill a
	# queue no flush would send and log "will not be reported why=unpublished" per leave.
	_check("with reporting off, a leave queues nothing", tracker.reporter.queued() == 0)
	_check(
		"and says nothing about stats it was never going to report",
		(tracker.reporter.get("_warned") as Dictionary).is_empty()
	)

	_check("describe() answers", tracker.describe().has("players"))

	tracker.queue_free()

	_line("")
	_done()


func _test_reporter_coalesces() -> void:
	_section("reporter coalesces")

	var backbone := FakeBackbone.new()
	var reporter := GSStatsReporter.with_client(backbone, _make_schema())

	reporter.queue(&"p1", "Ada", {"kills": 3, "top_speed": 30.0, "level": 3})
	reporter.queue(&"p1", "Ada", {"kills": 4, "top_speed": 20.0, "level": 5})
	reporter.queue(&"p2", "Bob", {"deaths": 1})

	_check("two readings of one player are one row", reporter.queued() == 2)

	var res := await reporter.flush()
	_check("a flush succeeds", res.ok and int(res.value) == 2, res)
	_check("and empties the queue", reporter.queued() == 0)

	var body: Dictionary = backbone.calls[0]["body"]
	var players: Array = body["players"]
	var ada: Dictionary = players[0]
	var stats: Dictionary = ada["stats"]
	_check("the batch goes to stats/submit", str(backbone.calls[0]["path"]) == GSStatsReporter.SUBMIT_PATH)
	_check(
		"coalesced by kind: counter summed, best kept, gauge newest",
		float(stats["kills"]) == 7.0 and float(stats["top_speed"]) == 30.0 and float(stats["level"]) == 5.0
	)
	_check("the row names the player", str(ada["player"]) == "p1" and str(ada["name"]) == "Ada")

	# What is not published does not leave.
	reporter.queue(&"p3", "Eve", {"secret": 1, "nope": 2})
	_check("unpublished and unknown stats queue nothing", reporter.queued() == 0)

	_line("")
	_done()


func _test_reporter_keeps_its_queue() -> void:
	_section("reporter keeps its queue")

	var backbone := FakeBackbone.new()
	var reporter := GSStatsReporter.with_client(backbone, _make_schema())

	for i in range(5):
		reporter.queue(StringName("p%d" % i), "P", {"kills": 1})

	backbone.fail = true
	var failed := await reporter.flush()
	_check("a failed flush reports failure", not failed.ok)
	_check("and the queue is intact", reporter.queued() == 5)
	_check("and counted", reporter.failures == 1)

	backbone.fail = false
	var ok := await reporter.flush()
	_check("the next flush sends it all", ok.ok and int(ok.value) == 5, ok)
	_check("in one request", backbone.calls.size() == 2 and (backbone.calls[1]["body"]["players"] as Array).size() == 5)

	# A forbidden is not retried in the log's face, but it is not lost either.
	reporter.queue(&"p9", "P", {"kills": 1})
	backbone.fail = true
	backbone.status = 403
	var forbidden := await reporter.flush()
	_check("a 403 keeps the queue too", not forbidden.ok and reporter.queued() == 1)

	# A pause answer from the client is not a new failure to warn about.
	var warned: Array[int] = [0]
	var count_warn := func(rec: Dictionary) -> void:
		if int(rec.get("level", -1)) == GSLog.Level.WARN:
			warned[0] += 1
	GSLog.signals().record.connect(count_warn)
	var paused := await _flush_paused(reporter)
	GSLog.signals().record.disconnect(count_warn)
	_check("a backoff result keeps the queue", not paused.ok and reporter.queued() == 1)
	_check("and logs no warning", warned[0] == 0)

	var without := GSStatsReporter.new()
	without.schema = _make_schema()
	without.queue(&"p1", "P", {"kills": 1})
	var none := await without.flush()
	_check("no client is a state error, not a crash", not none.ok and none.code() == GSError.CODE_STATE)

	_line("")
	_done()


## Flushes through a client that answers like GSBackboneClient during its pause.
func _flush_paused(reporter: GSStatsReporter) -> GSResult:
	var paused := PausedBackbone.new()
	var kept: Object = reporter.client
	reporter.client = paused
	var res := await reporter.flush()
	reporter.client = kept
	return res


class PausedBackbone extends RefCounted:
	func post_integration(_path: String, _body: Dictionary) -> GSResult:
		var error := GSError.make(GSError.CODE_HTTP, "paused")
		error.context["backoff"] = true
		return GSResult.failure(error)


func _test_reporter_bounds_its_queue() -> void:
	_section("reporter bounds its queue")

	var reporter := GSStatsReporter.with_client(FakeBackbone.new(), _make_schema())
	reporter.player_limit = 10

	for i in range(40):
		reporter.queue(StringName("p%d" % i), "P", {"kills": i})

	_check("the queue holds the limit", reporter.queued() == 10)
	_check("and counts what it dropped", reporter.dropped == 30)
	_check("keeping the newest", reporter._queue.has(&"p39") and not reporter._queue.has(&"p0"))

	# A player who keeps scoring is moved to the newest end, so an active
	# player is not the one dropped.
	reporter.queue(&"p30", "P", {"kills": 1})
	reporter.queue(&"p99", "P", {"kills": 1})
	_check("an active player survives the trim", reporter._queue.has(&"p30") and not reporter._queue.has(&"p31"))

	_line("")
	_done()


func _test_reporter_refuses_account_ids() -> void:
	_section("reporter refuses account ids")

	var reporter := GSStatsReporter.with_client(FakeBackbone.new(), _make_schema())

	var account := reporter.queue(&"backbone:clx8f2k0000", "Ada", {"kills": 1})
	_check(
		"a gs-auth account uid is refused as a player",
		not account.ok and account.code() == GSError.CODE_INVALID and reporter.queued() == 0
	)

	var scoped := reporter.queue(&"Qx3v_9LkP2mR8sT1uVwXyZ", "Ada", {"kills": 1})
	_check("a scoped key is accepted", scoped.ok and reporter.queued() == 1)

	_check("an empty id is not a player", not GSStatsReporter.is_player_id(""))

	var lazy := GSStatsReporter.new()
	lazy.schema = _make_schema()
	lazy.client_service = &"stats_selftest_client"
	_check("no client and none registered is unavailable", not lazy.is_available())
	var fake := FakeBackbone.new()
	GSRegistry.register(&"stats_selftest_client", fake)
	_check("a client is found by service name", lazy.is_available() and lazy.client == fake)
	GSRegistry.unregister_instance(&"stats_selftest_client", fake)

	_line("")
	_done()


func _test_reporter_define() -> void:
	_section("reporter declares")

	var backbone := FakeBackbone.new()
	var reporter := GSStatsReporter.with_client(backbone, _make_schema())

	var defined := await reporter.define()
	_check("define() posts the published stats", defined.ok, defined)
	if not backbone.calls.is_empty():
		var body: Dictionary = backbone.calls[0]["body"]
		var list: Array = body["stats"]
		_check("to stats/define", str(backbone.calls[0]["path"]) == GSStatsReporter.DEFINE_PATH)
		_check("only the published ones", list.size() == 4)
		var first: Dictionary = list[0]
		# StatsDefineInput's shape: `key`, never `id` — the site's comment on the
		# field says as much and this once sent `id` anyway.
		_check("with the wire shape", first.has("key") and not first.has("id") and first.has("kind") and first.has("unit") and first.has("decimals"))
		_check("and the kind by name", first["kind"] is String)

	var wide_schema := GSStatsSchema.new()
	for i in GSStatsReporter.DEFINE_LIMIT + 3:
		wide_schema.define(StringName("wide_%d" % i)).publish = true
	var wide_backbone := FakeBackbone.new()
	var wide := await GSStatsReporter.with_client(wide_backbone, wide_schema).define()
	var sizes: Array = wide_backbone.calls.map(func(c: Dictionary) -> int: return (c["body"]["stats"] as Array).size())
	_check("a schema past the site's cap is declared in several calls", wide.ok and sizes == [GSStatsReporter.DEFINE_LIMIT, 3])

	var quiet := GSStatsReporter.with_client(backbone, GSStatsSchema.new())
	quiet.schema.define(&"private")
	var nothing := await quiet.define()
	_check("nothing published is nothing to declare", not nothing.ok and nothing.code() == GSError.CODE_STATE)

	_line("")
	_done()


func _test_tracker_reports_on_leave() -> void:
	_section("tracker reports")

	var backbone := FakeBackbone.new()
	var tracker := GSStatsTracker.new()
	tracker.name = "ReportingTracker"
	tracker.schema = _make_schema()
	tracker.report_to_backbone = true
	tracker.report_interval = 0.0
	tracker.reporter.client = backbone
	add_child(tracker)

	tracker.begin(&"p1", "Ada")
	tracker.record(&"p1", &"kills")
	tracker.record(&"p1", &"kills")
	tracker.record(&"p1", &"secret", 5.0)

	var first := await tracker.flush()
	_check("a flush declares first, then files", first.ok and backbone.calls.size() == 2, first)
	if backbone.calls.size() == 2:
		_check("define before submit", str(backbone.calls[0]["path"]) == GSStatsReporter.DEFINE_PATH)
		var stats: Dictionary = (backbone.calls[1]["body"]["players"] as Array)[0]["stats"]
		_check("the delta is what was counted", float(stats["kills"]) == 2.0)
		_check("and the unpublished stat stayed home", not stats.has("secret"))

	# Deltas, not totals: the next flush carries only what happened since.
	tracker.record(&"p1", &"kills")
	await tracker.flush()
	var second_stats: Dictionary = (backbone.calls[2]["body"]["players"] as Array)[0]["stats"]
	_check("the next flush is a delta", float(second_stats["kills"]) == 1.0)
	_check("while the session is the total", tracker.session_values(&"p1").get_value(&"kills") == 3.0)

	# Nothing happened: nothing is sent.
	var idle := await tracker.flush()
	_check("an idle flush sends nothing", idle.ok and backbone.calls.size() == 3)
	_check("declared once", tracker.describe()["defined"] == true)

	# A player leaving is reported on the next flush, not lost.
	tracker.record(&"p1", &"deaths")
	tracker.end(&"p1")
	_check("leaving queues the last delta", tracker.reporter.queued() == 1)
	await tracker.flush()
	var last: Dictionary = (backbone.calls[3]["body"]["players"] as Array)[0]["stats"]
	_check("and it is sent", float(last["deaths"]) == 1.0)

	tracker.queue_free()
	_line("")
	_done()


func _test_memory_store() -> void:
	_section("lifetime store, in memory")

	var store := GSStatsStoreMemory.new()
	var no_rules: GSResult = await store.merge(&"p1", {"kills": 1})
	_check("a merge with no schema to merge by is refused", not no_rules.ok and no_rules.code() == GSError.CODE_STATE)

	var schema := _store_schema()
	await store.merge(&"p1", {"kills": 3, "level": 2, "top_speed": 30.0, "best_lap": 12.0}, schema, "Ada")
	var totals: GSResult = await store.merge(&"p1", {"kills": 4, "level": 1, "top_speed": 20.0, "best_lap": 15.0}, schema)
	var v: GSStatsValues = totals.value if totals.ok else GSStatsValues.new()
	_check(
		"each kind merges by its own rule: 3+4 kills, level replaced, best kept, lowest kept",
		v.get_value(&"kills") == 7.0 and v.get_value(&"level") == 1.0
			and v.get_value(&"top_speed") == 30.0 and v.get_value(&"best_lap") == 12.0
	)
	_check(
		"a first LOWEST reading stands, rather than losing to an implicit zero",
		(await store.values_for(&"p1")).value.get_value(&"best_lap") == 12.0
	)

	var odd: GSResult = await store.merge(&"p2", {"kills": NAN, "assists": 4, "name": "x", "top_speed": 41.0}, schema, "Bo")
	_check(
		"a NaN, an undeclared stat and a non-number are left out; the rest lands",
		odd.ok and (odd.value as GSStatsValues).size() == 1 and (odd.value as GSStatsValues).get_value(&"top_speed") == 41.0
	)

	var nobody: GSResult = await store.values_for(&"nobody")
	_check("a player with nothing is an empty set, not null", nobody.ok and (nobody.value as GSStatsValues).is_empty())

	await store.merge(&"p3", {"kills": 7, "best_lap": 10.0}, schema, "Cy")
	await store.merge(&"p4", {"kills": 1, "best_lap": 12.0}, schema, "Di")
	var kills: GSResult = await store.top(&"kills")
	var shape: Array = (kills.value as Array).map(func(r): return "%s=%d" % [r["player"], r["rank"]]) if kills.ok else []
	_check("a counter ranks highest first, a tie sharing its rank", str(shape) == str(["p1=1", "p3=1", "p4=3"]), kills)
	var laps: GSResult = await store.top(&"best_lap", 2)
	var lap_shape: Array = (laps.value as Array).map(func(r): return "%s=%d" % [r["player"], r["rank"]]) if laps.ok else []
	_check("a LOWEST ranks lowest first, and a limit is a limit", str(lap_shape) == str(["p3=1", "p1=2"]), laps)
	_check(
		"a row carries the player's name",
		laps.ok and (laps.value as Array)[0]["name"] == "Cy"
	)

	var unknown: GSResult = await store.top(&"assists")
	_check("a ranking of an undeclared stat is refused, not empty", not unknown.ok and unknown.code() == GSError.CODE_INVALID)

	_check(
		"a rank counts who is strictly ahead; absent is 0",
		(await store.rank_of(&"best_lap", &"p4")).value == 2 and (await store.rank_of(&"best_lap", &"p2")).value == 0
	)

	var removed: GSResult = await store.remove_player(&"p1")
	_check("a player can be forgotten", removed.ok and removed.value == true and (await store.values_for(&"p1")).value.is_empty())

	_line("")
	_done()


## A store that fails on demand, part-way, the way the SQL store reports it.
class FlakyStatsStore extends GSStatsStoreMemory:
	var fail_with_unapplied: Dictionary = {}
	var fail_all: bool = false
	var calls: int = 0

	func _merge(player_id: StringName, incoming: GSStatsValues, p_schema: GSStatsSchema, player_name: String) -> GSResult:
		calls += 1
		if fail_all:
			return GSResult.fail(GSError.CODE_IO, "the database is down")
		if not fail_with_unapplied.is_empty():
			# Apply everything but the unapplied stats, then fail naming them.
			var landed := GSStatsValues.new()
			for id in incoming.values:
				if not fail_with_unapplied.has(String(id)):
					landed.values[id] = incoming.values[id]
			await super(player_id, landed, p_schema, player_name)
			var res := GSResult.fail(GSError.CODE_IO, "lost the connection part-way")
			res.error.context["unapplied"] = fail_with_unapplied.duplicate()
			fail_with_unapplied = {}
			return res
		return await super(player_id, incoming, p_schema, player_name)


func _test_tracker_store() -> void:
	_section("the tracker keeps lifetime totals")

	var store := FlakyStatsStore.new()
	var tracker := GSStatsTracker.new()
	tracker.name = "StoringTracker"
	tracker.schema = _store_schema()
	tracker.report_to_backbone = false
	tracker.report_interval = 0.0
	tracker.store = store
	add_child(tracker)
	tracker.start()
	_check("the tracker hands the store its schema", store.schema == tracker.schema)

	tracker.begin(&"p1", "Ada")
	tracker.record(&"p1", &"kills", 2.0)
	tracker.record(&"p1", &"level", 3.0)
	var first: GSResult = await tracker.flush()
	_check("with no backbone, a flush still writes the store", first.ok and first.value == 1, first)
	_check("and the reporter is never touched", tracker.reporter.queued() == 0)
	_check("the store holds the totals", (await store.values_for(&"p1")).value.get_value(&"kills") == 2.0)

	tracker.record(&"p1", &"kills", 1.0)
	tracker.end(&"p1")
	_check("a leave checkpoints the last delta for the store", tracker.store_pending() == 1)
	await tracker.flush()
	tracker.begin(&"p1", "Ada")
	tracker.record(&"p1", &"kills", 4.0)
	await tracker.flush()
	_check(
		"so a second session adds to the lifetime total: 2 + 1 + 4",
		(await store.values_for(&"p1")).value.get_value(&"kills") == 7.0
	)

	# The store fails part-way: only what did not land is kept, so nothing is counted twice.
	tracker.record(&"p1", &"kills", 5.0)
	tracker.record(&"p1", &"level", 9.0)
	store.fail_with_unapplied = {"level": 9.0}
	var partial: GSResult = await tracker.flush()
	_check("a write that fails part-way is reported", not partial.ok)
	_check("and only what did not land waits", tracker.store_pending() == 1
		and (tracker.get("_store_pending")[&"p1"]["values"] as GSStatsValues).size() == 1)
	await tracker.flush()
	var after: GSStatsValues = (await store.values_for(&"p1")).value
	_check(
		"then lands once: the kills that landed are not added again (7 + 5), and the level arrives",
		after.get_value(&"kills") == 12.0 and after.get_value(&"level") == 9.0
	)

	# A store that is down keeps everything, and a newer reading is folded on TOP of the
	# older one when it comes back — a gauge must end at its newest reading.
	store.fail_all = true
	tracker.record(&"p1", &"level", 10.0)
	await tracker.flush()
	tracker.record(&"p1", &"level", 11.0)
	tracker.record(&"p1", &"kills", 1.0)
	await tracker.flush()
	store.fail_all = false
	await tracker.flush()
	var back: GSStatsValues = (await store.values_for(&"p1")).value
	_check(
		"a store that was down loses nothing, and a gauge ends at its newest reading",
		back.get_value(&"level") == 11.0 and back.get_value(&"kills") == 13.0 and tracker.store_pending() == 0
	)

	tracker.queue_free()

	# Both: the store and the reporter are handed the same deltas.
	var backbone := FakeBackbone.new()
	var both_store := GSStatsStoreMemory.new()
	var both := GSStatsTracker.new()
	both.name = "BothTracker"
	both.schema = _make_schema()
	both.report_to_backbone = true
	both.report_interval = 0.0
	both.reporter.client = backbone
	both.store = both_store
	add_child(both)
	both.record(&"p9", &"kills", 3.0)
	both.record(&"p9", &"secret", 2.0)
	var flushed: GSResult = await both.flush()
	var sent: Dictionary = (backbone.calls[-1]["body"]["players"] as Array)[0]["stats"] if backbone.calls.size() > 1 else {}
	var kept: GSStatsValues = (await both_store.values_for(&"p9")).value
	_check(
		"with both, the backbone and the store are told the same kills",
		flushed.ok and float(sent.get("kills", 0)) == 3.0 and kept.get_value(&"kills") == 3.0
	)
	_check(
		"and an unpublished stat stays home but is still kept",
		not sent.has("secret") and kept.get_value(&"secret") == 2.0
	)
	both.queue_free()

	_line("")
	_done()


## A batched feed against a per-hit one, fed the same hits: the totals and every cell, to the last bit.
func _test_held_readings() -> void:
	_section("held readings match per-hit records")
	var now := _feed_tracker(false)
	GSStatsTally.native = false
	var later := _feed_tracker(true)
	GSStatsTally.native = true
	# The same as `later` in a project without GameSpice Sim.
	var summed := _feed_tracker(true)
	# Skipping GameSpice Sim's sums is only right where there is none: with the addon in the project (or
	# GS_SIM_REQUIRE_NATIVE=1) a library without the class fails here instead of testing the script twice.
	var expected := OS.get_environment("GS_SIM_REQUIRE_NATIVE") == "1" or FileAccess.file_exists("res://addons/gs_sim/gs_sim.gdextension")
	var held_native := (summed[0] as GSStatsTracker)._tally != null
	_check("held: GameSpice Sim sums the readings (%s)" % ("expected" if expected else "no gs-sim here"), held_native or (not expected and OS.has_environment("CI")))
	var emits: Dictionary = {}
	later[0].recorded.connect(func(p: StringName, s: StringName, v: float) -> void:
		emits[[p, s]] = v)
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var weapons := ["rifle", "smg", ""]
	var zones := [&"head", &"chest", &"knee"]
	for i in 3000:
		var who := rng.randi_range(1, 4)
		var victim := rng.randi_range(1, 4)
		var w: String = weapons[rng.randi() % 3]
		var amount := rng.randf_range(0.5, 99.5)
		var killed := rng.randf() < 0.1
		for pair: Array in [now, later, summed]:
			var feed: GSStatsEventFeed = pair[1]
			feed.report_hit(who, victim, w, zones[i % 3], amount, killed, [&"", &"left", &"right"][i % 3])
			feed.report_penetration(who, victim, w, [&"wall", &"body"][i % 2], amount * 0.5, killed)
			feed.report_wall_pass(who, w, [&"wood", &"steel"][i % 2], amount * 0.01)
			feed.report_shot_outcome(who, w, i % 4 != 0)
			if i % 97 == 0:
				(pair[0] as GSStatsTracker).record(&"p%d" % who, GSStatsHitzones.DAMAGE, 0.3)
			if i % 89 == 0:
				(pair[0] as GSStatsTracker).record_later(&"p%d" % who, &"t.best", amount, {}, "")
		if i % 61 == 0:
			(summed[0] as GSStatsTracker).apply_pending()
		if i == 1500:
			(summed[0] as GSStatsTracker).set_context({})
	var t_now: GSStatsTracker = now[0]
	var t_later: GSStatsTracker = later[0]
	var t_summed: GSStatsTracker = summed[0]
	_check("held: the summed readings wait for the apply too", t_summed.pending_players() > 0)
	t_summed.apply_pending()
	_check("held: and none waits after it", t_summed.pending_players() == 0)
	_check("held: readings wait for the apply", t_later.pending_players() > 0)
	_check("held: a best is recorded at once", t_later.session_values(&"p2").get_value(&"t.best") == t_now.session_values(&"p2").get_value(&"t.best"))
	_check("held: reading a session applies its player first", _same_values(t_now, t_later, &"p1") and t_later.pending_players() > 0)
	t_later.apply_pending()
	_check("held: nothing is left after the apply", t_later.pending_players() == 0)
	var same := true
	for id: StringName in [&"p1", &"p2", &"p3", &"p4"]:
		same = same and _same_values(t_now, t_later, id) and _same_values(t_now, t_summed, id)
	_check("held: totals, cells and deltas match per-hit records exactly", same and t_now.session_values(&"p3").get_value(GSStatsHitzones.DAMAGE) > 0.0)
	var last_ok := true
	for key: Array in emits:
		last_ok = last_ok and emits[key] == t_later.session_values(key[0]).get_value(key[1])
	_check("held: recorded fires with each final total", last_ok and emits.size() > 4)
	_check("held: dims are kept per cell", (later[1] as GSStatsEventFeed)._dims.size() > 0 and (now[1] as GSStatsEventFeed)._dims.size() == (later[1] as GSStatsEventFeed)._dims.size())
	(now[1] as GSStatsEventFeed).is_bot = func(id: Variant) -> bool: return int(id) >= 100
	var _bot_hit: bool = (now[1] as GSStatsEventFeed).report_hit(101, 1, "rifle", &"head", 5.0)
	_check("hitzones: a bot's first hit opens its session as a bot's", t_now.session_info(&"p101")["is_bot"] == true and t_now.session_info(&"p1")["is_bot"] == false)
	t_now.queue_free()
	t_later.queue_free()
	t_summed.queue_free()
	_done()


func _feed_tracker(batched: bool) -> Array:
	var tracker := GSStatsTracker.new()
	tracker.schema = GSStatsSchema.from_dictionary({"stats": [{"id": "t.best", "kind": "BEST"}]}).value
	GSStatsHitzones.declare(tracker.schema)
	GSStatsPenetration.declare(tracker.schema)
	GSStatsPenetration.declare_walls(tracker.schema)
	GSStatsShots.declare(tracker.schema)
	tracker.report_to_backbone = false
	tracker.define_on_start = false
	add_child(tracker)
	tracker.start()
	var feed := GSStatsEventFeed.new(tracker)
	feed.key_of = func(id: Variant) -> StringName: return StringName("p%s" % id)
	feed.batched = batched
	return [tracker, feed]


func _same_values(a: GSStatsTracker, b: GSStatsTracker, id: StringName) -> bool:
	var va := a.session_values(id)
	var vb := b.session_values(id)
	var da: GSStatsValues = a._players[id]["delta"]
	var db: GSStatsValues = b._players[id]["delta"]
	return va.values == vb.values and va.cells == vb.cells and da.values == db.values and da.cells == db.cells


func _finish() -> void:
	if not GSPlatform.is_headless():
		return

	await get_tree().process_frame

	print("%d of %d sections ran to their last line" % [_completed, _entered])
	if _entered != SECTIONS or _completed != _entered:
		print("ERROR: %d sections entered and %d completed, %d expected. One aborted or was skipped." % [
			_entered, _completed, SECTIONS
		])
		get_tree().quit(1)
		return
	# The total the section counter cannot be. A runtime error inside a section aborts
	# that function, and a counter is satisfied because the section had already
	# announced itself. See docs/testing.md.
	if _passed + _failed != CHECKS:
		print("ERROR: %d checks ran, %d expected. A section aborted part-way." % [
			_passed + _failed, CHECKS
		])
		get_tree().quit(1)
		return

	get_tree().quit(1 if _failed > 0 else 0)
