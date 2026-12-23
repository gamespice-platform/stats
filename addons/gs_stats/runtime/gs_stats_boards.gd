extends Node

## The site's leaderboards over a [GSStatsTracker]: on the server, each person's figure for this visit is filed on the board it names, every [constant SUBMIT_INTERVAL] and as they leave. The site keeps a player's best, so a board reads "most in one visit" (or "best" for a best or a fewest).
## Attach with [method attach]. A row is `{"key", "stat", "name"}` plus optional `"description"`, `"unit"`, `"kind"` ("SCORE" default, "POINTS", "PENALTY", "TIME"), `"decimals"`.
## Nothing is sent while the tracker's [member GSStatsTracker.report_to_backbone] is off, and never for a bot or a nameless seat. GameSpice Leaderboard is loaded by path, so a game without it still parses this file and has no boards.

const CHANNEL := "stats.boards"
const MANAGER := "res://addons/gs_leaderboard/runtime/gs_leaderboard_manager.gd"
const BOARD_DEF := "res://addons/gs_leaderboard/core/gs_leaderboard_def.gd"
const CLIENT_SERVICE := &"gs_backbone_client"
const SUBMIT_INTERVAL := 60.0

var stats: GSStatsTracker = null

## A GSLeaderboardManager over [member rows].
var manager: Node = null

var rows: Array = []

## Optional `func(key: StringName) -> bool`: whether this tracker key may go on a board.
var accepts: Callable = Callable()

## The backbone client; unset, the registered one.
var client: Object = null


## The boards [param of] describes, as GSLeaderboardDefs. Empty without GameSpice Leaderboard.
static func definitions(of: Array) -> Array:
	var out: Array = []

	if not ResourceLoader.exists(BOARD_DEF):
		return out

	var script: GDScript = load(BOARD_DEF)

	for row: Dictionary in of:
		var kind: int = script.get_script_constant_map()["Kind"][str(row.get("kind", "SCORE"))]
		var board: Resource = script.make(StringName(str(row["key"])), kind)
		board.display_name = str(row["name"])
		board.description = str(row.get("description", ""))
		board.unit = str(row.get("unit", ""))
		board.decimals = int(row.get("decimals", board.decimals))
		board.publish = true
		out.append(board)

	return out


## Puts boards on [param tracker], as its child. Null when there are no rows or no GameSpice Leaderboard.
static func attach(tracker: GSStatsTracker, of: Variant, accept: Callable = Callable()) -> Node:
	if tracker == null or not (of is Array) or (of as Array).is_empty() or not ResourceLoader.exists(MANAGER):
		return null

	var made: Node = load("res://addons/gs_stats/runtime/gs_stats_boards.gd").new()
	made.name = "Boards"
	made.stats = tracker
	made.rows = of
	made.accepts = accept
	tracker.add_child(made)
	return made


func _ready() -> void:
	manager = load(MANAGER).new()
	manager.name = "Manager"
	add_child(manager)

	for board: Resource in definitions(rows):
		var defined: GSResult = manager.define(board)

		if not defined.ok:
			GSLog.warn(CHANNEL, "a board definition was refused", {"why": defined.error.message})

	var timer := Timer.new()
	timer.wait_time = SUBMIT_INTERVAL
	timer.autostart = true
	timer.timeout.connect(submit_all)
	add_child(timer)
	stats.session_ending.connect(submit_player)


## Whether results go to the site: the stats switch, and a client to send them through.
func _reporting() -> bool:
	var on := stats.report_to_backbone

	if on and manager.reporter.client == null:
		manager.reporter.client = client if client != null else GSRegistry.get_service(CLIENT_SERVICE)

	on = on and manager.reporter.is_available()
	manager.report_to_backbone = on
	return on


func submit_all() -> void:
	for key: StringName in stats.players():
		submit_player(key)


## Files everybody's boards and sends them now, awaited: for a server about to quit.
func drain() -> void:
	for key: StringName in stats.players():
		await submit_player(key)

	if _reporting():
		var _sent: GSResult = await manager.reporter.flush_all()


## A nameless seat's key (`u<userid>`, GameSpice Game's fallback): it is someone else's after a restart, so it holds no board row.
static func is_seat_key(key: StringName) -> bool:
	var text := String(key)
	return text.begins_with("u") and text.substr(1).get_slice("-", 0).is_valid_int()


## Files what [param key] has this visit. A zero is nothing earned (and would top a fewest board for ever).
func submit_player(key: StringName) -> void:
	if not _reporting() or is_seat_key(key) or (accepts.is_valid() and not bool(accepts.call(key))):
		return

	var session := stats.session_info(key)

	if session.is_empty() or bool(session.get("is_bot", false)):
		return

	# Read before the first await: a leaver's session is gone right after this returns.
	var values := stats.session_values(key)
	var held := str(session.get("name", ""))
	var filed: Dictionary = {}

	for row: Dictionary in rows:
		var value := values.get_value(StringName(str(row["stat"])), 0.0)

		if value > 0.0:
			filed[StringName(str(row["key"]))] = value

	for id: StringName in filed:
		var sent: GSResult = await manager.submit_async(id, {}, key, held, filed[id])

		if not sent.ok:
			GSLog.debug(CHANNEL, "a board submission was refused", {"board": String(id), "why": sent.error.message})
