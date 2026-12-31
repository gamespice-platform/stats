class_name GSStatsEventFeed
extends RefCounted
## Turns a game's own events into tracker records: the game supplies ids and an event source, never the shape.
## Batching stays in [GSStatsReporter]; other inputs add a [code]report_*[/code] method calling
## [method actor], so identity rules live in one place. Hits, walls and shots are read and filed by GameSpice Sim's
## `GSSimStatFeed` ([member native]), which asks [method _key], [member is_bot] and [method _open] once per player.

const CLASS := &"GSSimStatFeed"

## The `GSSimStatFeed`; null without GameSpice Sim, and then hits, walls and shots are not filed.
var native: RefCounted = null
var tracker: GSStatsTracker
## [code]func(id: Variant) -> StringName[/code]: the stats key of a game-side id. Default is [code]StringName(str(id))[/code].
var key_of: Callable:
	set(told):
		key_of = told
		if native != null:
			native.call(&"forget")
## [code]func(id: Variant) -> String[/code]: a display name, or "" when unknown.
var name_of: Callable
## [code]func(id: Variant) -> bool[/code]. When unset the tracker's own flag for a begun player applies.
var is_bot: Callable:
	set(told):
		is_bot = told
		if native != null:
			native.call(&"forget")
## [code]func() -> Dictionary[/code] merged under every event (map, mode); the tracker context fills what is missing.
var extra: Callable
## The game calls [method GSStatsTracker.apply_pending] once per tick to announce what hits, walls and shots added.
## Off, the end of the frame does. Kills are always recorded at once.
var batched: bool = false:
	set(on):
		batched = on
		if native != null:
			native.call(&"set_batched", on)


func _init(tracker_: GSStatsTracker) -> void:
	tracker = tracker_
	if not ClassDB.class_exists(CLASS):
		GSLog.error("stats", "GameSpice Sim has no GSSimStatFeed: hits, walls and shots are not counted")
		return
	native = ClassDB.instantiate(CLASS)
	native.call(&"serve", self)
	if tracker != null:
		tracker.handles_changed.connect(Callable(native, &"forget"))
		tracker.session_ended.connect(Callable(native, &"forget").unbind(1))


## Resolves an id to {key, name, bot, is_bot}; `is_bot` makes it the meta [method GSStatsTracker.begin] takes. A name equal to the key is no name: a bot's key is a storage id, and showing it as a name is wrong.
func actor(id: Variant) -> Dictionary:
	var key := _key(id)
	var label := str(name_of.call(id)) if name_of.is_valid() else ""
	if label == "" or label == String(key):
		label = str(tracker.session_info(key).get("name", "")) if tracker != null else ""
	if label == String(key):
		label = ""
	var bot := bool(is_bot.call(id)) if is_bot.is_valid() else false
	return {"key": key, "name": label, "bot": bot, "is_bot": bot}


## The stats key of [param id]; [method actor] without the name and bot lookups a hit does not use.
func _key(id: Variant) -> StringName:
	return key_of.call(id) if key_of.is_valid() else StringName(str(id))


## Opens [param key]'s row with the feed's own name and bot flag when nothing has: the tracker opens
## one on a first reading knowing neither, and files a bot's hits as a person's.
func _open(key: StringName, id: Variant) -> void:
	if tracker.has_player(key):
		return
	var who := actor(id)
	tracker.begin(key, who["name"], who)


## Files one kill for the head-to-head table. Names given in [param meta] as killer_name / victim_name win; refused for world deaths and suicides.
func report_kill(killer: Variant, victim: Variant, weapon: String = "", meta: Dictionary = {}) -> bool:
	if tracker == null or killer == null or victim == null:
		return false
	var k := actor(killer)
	var v := actor(victim)
	if k["key"] == &"" or v["key"] == &"" or k["key"] == v["key"]:
		return false
	var data: Dictionary = extra.call() if extra.is_valid() else {}
	data.merge(meta, true)
	if str(data.get("killer_name", "")) in ["", String(k["key"])]:
		data["killer_name"] = k["name"]
	if str(data.get("victim_name", "")) in ["", String(v["key"])]:
		data["victim_name"] = v["name"]
	data["killer_bot"] = bool(data.get("killer_bot", k["bot"]))
	data["victim_bot"] = bool(data.get("victim_bot", v["bot"]))
	return tracker.record_kill(k["key"], v["key"], weapon, data)


## Files one landed hit by body zone (see [GSStatsHitzones]; the schema must declare them). [param side] is left/middle/right or "". World and self hits are refused.
func report_hit(shooter: Variant, victim: Variant, weapon: String, zone: StringName, amount: float = 0.0, killed: bool = false, side: StringName = &"") -> bool:
	return native != null and native.call(&"hit", shooter, victim, weapon, zone, amount, killed, side)


## Files one hit by a round that passed [param kind] (wall or body) first; see [GSStatsPenetration]. World and self hits are refused.
func report_penetration(shooter: Variant, victim: Variant, weapon: String, kind: StringName, amount: float = 0.0, killed: bool = false) -> bool:
	return native != null and native.call(&"penetration", shooter, victim, weapon, kind, amount, killed)


## Files one wall a round crossed: its [param cost] in power and one pass, by material and weapon-and-material (see [method GSStatsPenetration.declare_walls]). Refused for an unnamed material or a world shooter.
func report_wall_pass(shooter: Variant, weapon: String, material: StringName, cost: float) -> bool:
	return native != null and native.call(&"wall", shooter, weapon, material, cost)


## Files one resolved shot: a pull of the trigger, and a hit when it met someone (see [method GSStatsShots.declare]). Refused for an unnamed shooter or when the schema lacks [constant GSStatsShots.SHOTS].
func report_shot_outcome(shooter: Variant, weapon: String, hit: bool) -> bool:
	return native != null and native.call(&"outcome", shooter, weapon, hit)


## Connects a resolved-shot signal (GameSpice Combat's `shot_resolved(shot)`) to [method report_shot_outcome]: the one line that gives any game accuracy.
## The shot is read by duck type (`attacker`, `weapon_id`, `hit_anyone()`), so GameSpice Stats names no GameSpice Combat class. Declare [method GSStatsShots.declare] in the schema before the tracker starts; returns false (and connects nothing) when it is missing.
## Players only: a shooter [member key_of] gives no key (a bot, an NPC, the world) files nothing.
func bind_shots(source: Signal) -> bool:
	if native == null or tracker == null or not tracker.schema.has(GSStatsShots.SHOTS):
		return false
	source.connect(Callable(native, &"outcome_of"))
	return true


## Connects a damage signal to [method report_penetration]. [param adapter] maps its arguments to {shooter, victim, weapon, kind, amount, killed}, or {} to skip the event.
func bind_penetrations(source: Signal, adapter: Callable) -> void:
	source.connect(func(a: Variant = null, b: Variant = null, c: Variant = null) -> void:
		var e: Dictionary = adapter.call(a, b, c)
		if e.is_empty():
			return
		var _r := report_penetration(e.get("shooter"), e.get("victim"), str(e.get("weapon", "")), StringName(str(e.get("kind", ""))), float(e.get("amount", 0.0)), bool(e.get("killed", false))))


## Connects a damage signal to [method report_hit]. [param adapter] maps its arguments to {shooter, victim, weapon, zone, amount, killed, side}.
func bind_hits(source: Signal, adapter: Callable) -> void:
	source.connect(func(a: Variant = null, b: Variant = null, c: Variant = null) -> void:
		var e: Dictionary = adapter.call(a, b, c)
		if e.is_empty():
			return
		var _r := report_hit(e.get("shooter"), e.get("victim"), str(e.get("weapon", "")), StringName(str(e.get("zone", ""))), float(e.get("amount", 0.0)), bool(e.get("killed", false)), StringName(str(e.get("side", "")))))


## Connects a kill signal. [param adapter] maps its arguments to {killer, victim, weapon, ...meta}; the signal's arity is the adapter's.
func bind_kills(source: Signal, adapter: Callable) -> void:
	source.connect(func(a: Variant = null, b: Variant = null, c: Variant = null) -> void:
		var e: Dictionary = adapter.call(a, b, c)
		var meta := e.duplicate()
		for k in ["killer", "victim", "weapon"]:
			meta.erase(k)
		report_kill(e.get("killer"), e.get("victim"), str(e.get("weapon", "")), meta))
