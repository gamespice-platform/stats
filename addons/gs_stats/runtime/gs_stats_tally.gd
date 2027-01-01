class_name GSStatsTally
extends RefCounted

## The held counter readings of [method GSStatsTracker.record_later] summed by GameSpice Sim's `GSSimStatTally`, and
## per tick one call that names the counters that changed. The sums start from the stored values and run in arrival
## order. `GSSimStatFeed` files into the same object. GameSpice Sim fills and reads the tables here itself.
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


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func make() -> GSStatsTally:
	if not ClassDB.class_exists(CLASS):
		return null
	var out := GSStatsTally.new()
	out.sim = ClassDB.instantiate(CLASS)
	return out if out.sim != null else null


## How many players have a counter that changed since it was last announced.
func waiting() -> int:
	return sim.call(&"waiting")


## Forgets a settled player.
func drop(player_id: StringName) -> void:
	if _slots.has(player_id):
		sim.call(&"remove_player", _slots[player_id])
		_slots.erase(player_id)
