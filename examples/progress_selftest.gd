extends Node
## Offline suite for GSStatsPlayerProgress. godot --headless --path . res://examples/progress_selftest.tscn

const KILLS := &"kills"
const BEST := &"best"
const Boards := preload("res://addons/gs_stats/runtime/gs_stats_boards.gd")

var _passed := 0
var _failed := 0


class Body:
	extends RefCounted
	var is_bot := false
	var display_name := "p"


class Site:
	extends RefCounted
	var posts: Array = []

	func post_integration(path: String, body: Dictionary) -> GSResult:
		posts.append([path, body])
		return GSResult.success({})


class Game:
	extends GSStatsPlayerProgress
	var after: Array = []

	func _label() -> String:
		return "selftest"

	func _make_schema() -> GSStatsSchema:
		var out := GSStatsSchema.new()
		add_def(out, KILLS, GSStatsDef.Kind.COUNTER, "Kills", "kills", true)
		add_def(out, BEST, GSStatsDef.Kind.BEST, "Best", "kills", true)
		GSStatsRank.declare(out, &"rank_score", "Rank score")
		return out

	func _board_rows() -> Variant:
		return [{"key": "t.kills", "stat": "kills", "name": "Most kills in a visit", "unit": "kills"}]

	func _rank_terms() -> Array:
		return [{"stat": "kills", "weight": 2.0}]

	func _after_record(player_id: StringName, _key_id: StringName, stat: StringName, _filed: GSResult) -> void:
		after.append([player_id, stat])


func _ready() -> void:
	var g := Game.new()
	add_child(g)
	var set_up := g.setup("", false)
	_check(set_up.ok and g.stats != null and g.feed != null and g.rank != null, "setup builds stats, feed and rank")
	_check(g.achievements == null and g.link == null, "no catalogue, no achievements")

	var human := Body.new()
	var bot := Body.new()
	bot.is_bot = true
	g.players[&"a"] = human
	g.players[&"b"] = bot

	g.record(&"a", KILLS, 3.0)
	g.record(&"b", KILLS, 3.0)
	g.record(&"ghost", KILLS, 1.0)
	_check(g.stats.has_player(&"a") and not g.stats.has_player(&"b") and not g.stats.has_player(&"ghost"), "stand-ins and unknown ids are not counted")
	_check(is_equal_approx(g.session_values(&"a").get_value(KILLS), 3.0), "a reading is filed")
	_check(g.after.size() == 1 and g.after[0] == [&"a", KILLS], "_after_record runs once, for the counted reading")

	g.durable_key_fn = func(id: StringName) -> String: return "key-" + String(id)
	_check(g.filed_under(&"a") == &"a", "a key stays as first read")
	g.durable_key_fn = Callable()

	g.publish_rank(&"a")
	_check(g.stats.has_player(&"a") and g.describe()["tracking"] == 1, "describe counts the player")

	g.leave(&"a")
	_check(not g.stats.has_player(&"a"), "leave ends counting")

	await _boards()

	var off := g.set_reporting(false)
	_check(off.ok and not g.stats.report_to_backbone, "reporting off is a success")

	print("progress_selftest: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 else 0)


## What goes on a site board: a durable person's figure, once, and only while reporting is on.
func _boards() -> void:
	_check(Boards.is_seat_key(&"u12") and Boards.is_seat_key(&"u12-7") and not Boards.is_seat_key(&"key-c") and not Boards.is_seat_key(&"ulf"), "a nameless seat's key is told from a durable one")
	var g := Game.new()
	add_child(g)
	g.durable_key_fn = func(id: StringName) -> String: return "key-" + String(id) if id != &"anon" else ""
	g.setup("", false)
	var boards: Node = g.stats.get_node_or_null("Boards")

	if not ResourceLoader.exists(Boards.MANAGER):
		_check(boards == null, "without GameSpice Leaderboard there are no boards")
		return

	var site := Site.new()
	boards.client = site

	for id: StringName in [&"c", &"anon"]:
		g.players[id] = Body.new()
		g.record(id, KILLS, 2.0)

	boards.submit_all()
	_check(boards.manager.reporter.queued() == 0, "nothing goes to a board while reporting is off")

	g.stats.report_to_backbone = true
	g.leave(&"c")
	g.leave(&"anon")
	_check(boards.manager.reporter.queued() == 1, "a leaver with a durable key is filed, one without is not")
	boards.manager.reporter.flush_all()
	var entries: Array = site.posts.filter(func(p: Array) -> bool: return p[0] == "leaderboard/submit")
	_check(entries.size() == 1 and entries[0][1]["entries"][0]["player"] == "key-c" and is_equal_approx(entries[0][1]["entries"][0]["value"], 2.0), "the board gets the key and the figure")

	g.players[&"d"] = Body.new()
	g.record(&"d", KILLS, 3.0)
	await boards.drain()
	entries = site.posts.filter(func(p: Array) -> bool: return p[0] == "leaderboard/submit")
	_check(entries.size() == 2 and entries[1][1]["entries"][0]["player"] == "key-d", "a drain files whoever is still playing and sends it")
	g.stats.report_to_backbone = false


func _check(ok: bool, what: String) -> void:
	if ok:
		_passed += 1
	else:
		_failed += 1
		print("FAIL: ", what)
