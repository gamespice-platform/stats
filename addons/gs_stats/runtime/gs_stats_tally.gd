class_name GSStatsTally
extends RefCounted

## The held counter readings of [method GSStatsTracker.record_later] summed by GameSpice Sim's `GSSimStatTally`, and
## per tick one call that names the counters that changed. The sums start from the stored values and run in arrival
## order. `GSSimStatFeed` files into the same object by the handles given out here.
##
## A player's sets are written on [method settle], which the tracker does before anybody reads or changes them.
## Without the library [method make] returns null and the tracker records every reading at once.

const CLASS := &"GSSimStatTally"

## The `GSSimStatTally`.
var sim: RefCounted = null
## stat -> {cell -> kind handle}.
var _kinds: Dictionary[StringName, Dictionary] = {}
var _kind_count := 0
## By kind handle: the stat and its "stat|axis:value" cell keys.
var _kind_stats: Array[StringName] = []
var _kind_cells: Array[PackedStringArray] = []
## Key handles, and what each names; [member _is_cell] says whether that is a cell or the stat itself.
var _keys: Dictionary[String, int] = {}
var _names: PackedStringArray = PackedStringArray()
var _is_cell: PackedByteArray = PackedByteArray()
var _slots: Dictionary[StringName, int] = {}
var _players: Array[StringName] = []
## player -> true while sums are held that the stored sets do not have.
var _held: Dictionary[StringName, bool] = {}


static func make() -> GSStatsTally:
	if not ClassDB.class_exists(CLASS):
		return null
	var out := GSStatsTally.new()
	out.sim = ClassDB.instantiate(CLASS)
	return out if out.sim != null else null


## The handle of a stat and cell, or -1 before [method add_kind].
func kind_of(stat_id: StringName, cell: String) -> int:
	var by_cell: Variant = _kinds.get(stat_id)
	return -1 if by_cell == null else int((by_cell as Dictionary).get(cell, -1))


func kinds() -> int:
	return _kind_count


## The native handle of a player who has held readings, or -1.
func slot_of(player_id: StringName) -> int:
	return _slots.get(player_id, -1)


func add_kind(def: GSStatsDef, cell: String, cell_keys: PackedStringArray) -> int:
	var stat_id := def.id
	var cells := PackedInt64Array()
	for key in cell_keys:
		cells.append(_key(key, true))
	var kind: int = sim.call(&"add_stat", def, _key(String(stat_id), false), cells)
	_kinds.get_or_add(stat_id, {})[cell] = kind
	_kind_stats.append(stat_id)
	_kind_cells.append(cell_keys)
	_kind_count += 1
	return kind


## Adds one reading to a player's sums, which start from [param session] and [param delta]. Returns `held`, or why
## the stat's bounds or rate refuse it.
func hold(player_id: StringName, kind: int, value: float, session: GSStatsValues, delta: GSStatsValues) -> StringName:
	var slot: int = _slots.get(player_id, -1)
	if slot < 0:
		slot = sim.call(&"add_player")
		_slots[player_id] = slot
		if _players.size() <= slot:
			_players.resize(slot + 1)
		_players[slot] = player_id
	_held[player_id] = true
	var said: StringName = sim.call(&"offer", slot, kind, value)
	if said == &"ask":
		said = sim.call(&"offer_from", slot, kind, value, _starts(kind, session), _starts(kind, delta))
	return said


## Whether [param stat_id] is being summed for this player.
func holds(player_id: StringName, stat_id: StringName) -> bool:
	return _held.has(player_id) and sim.call(&"holds", _slots[player_id], _keys.get(String(stat_id), -1))


func holding(player_id: StringName) -> bool:
	return _held.has(player_id)


## How many players have a counter that changed since it was last announced.
func waiting() -> int:
	return sim.call(&"waiting")


## Calls [param tell] with player, stat and session total for each counter that changed since the last call.
func announce(tell: Signal) -> void:
	_tell(tell, sim.call(&"fresh"))


## Writes a player's sums into their sets, then announces what changed.
func settle(player_id: StringName, session: GSStatsValues, delta: GSStatsValues, tell: Signal) -> void:
	if not _held.erase(player_id):
		return
	var slot := _slots[player_id]
	var fresh: PackedFloat64Array = sim.call(&"fresh_of", slot)
	var sums: PackedFloat64Array = sim.call(&"settle", slot)
	for i in range(0, sums.size(), 3):
		var key := int(sums[i])
		if _is_cell[key] == 1:
			session.cells[_names[key]] = sums[i + 1]
			delta.cells[_names[key]] = sums[i + 2]
		else:
			session.values[StringName(_names[key])] = sums[i + 1]
			delta.values[StringName(_names[key])] = sums[i + 2]
	_tell(tell, fresh)


## Forgets a settled player.
func drop(player_id: StringName) -> void:
	if _slots.has(player_id):
		sim.call(&"remove_player", _slots[player_id])
		_slots.erase(player_id)


func _tell(tell: Signal, fresh: PackedFloat64Array) -> void:
	if not tell.has_connections():
		return
	for i in range(0, fresh.size(), 3):
		tell.emit(_players[int(fresh[i])], StringName(_names[int(fresh[i + 1])]), fresh[i + 2])


func _key(text: String, cell: bool) -> int:
	var known: int = _keys.get(text, -1)
	if known >= 0:
		return known
	_keys[text] = _names.size()
	_names.append(text)
	_is_cell.append(1 if cell else 0)
	return _names.size() - 1


func _starts(kind: int, from: GSStatsValues) -> PackedFloat64Array:
	var out := PackedFloat64Array([from.get_value(_kind_stats[kind])])
	for key in _kind_cells[kind]:
		out.append(float(from.cells.get(key, 0.0)))
	return out
