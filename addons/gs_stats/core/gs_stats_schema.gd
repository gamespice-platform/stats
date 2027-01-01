@tool
class_name GSStatsSchema
extends Resource

## Every statistic a game keeps, declared once.
##
## A schema is what a value is checked against before it is counted, what the
## reporter coalesces by, and what is declared to the backbone at boot so that a
## submission names something the site already knows the kind and the unit of.
## A value for a stat nobody declared is refused rather than invented, for the
## reason a leaderboard entry on an undefined board is: a stat born from a
## submission has no name, no merge rule and no unit, so it renders as a number
## nobody can read and merges the wrong way.
##
## Built in code, in the inspector, or from a JSON file the same shape as
## [method to_dictionary] — a game that ships its stats as data can hand the same
## file to the site's operator.

## The most stats one owner may declare. Matched to the backbone's ceiling.
##
## A reporter with a bug that keys a stat by map, or by player, would otherwise
## declare one per map for ever, and every individual request that did it would
## look reasonable.
const MAX_STATS := 200

@export var stats: Array[GSStatsDef] = []

## Event rules for [method GSStatsTracker.event].
@export var rules: Array[GSStatsRule] = []

const VERSION := 2

var _by_id: Dictionary = {}
var _indexed_count: int = -1


## Declares a stat and returns it, for building a schema in code.
# hot-script: rules runs on a scoring event. Per-tick work here: WRITE IT IN RUST.
func define(
	id: StringName,
	kind: GSStatsDef.Kind = GSStatsDef.Kind.COUNTER,
	name: String = ""
) -> GSStatsDef:
	var d := GSStatsDef.make(id, kind, name)
	stats.append(d)
	_indexed_count = -1
	return d


# hot-script: hook asked by gs-sim only where a game overrides it. Per-tick work here: WRITE IT IN RUST.
func find(id: StringName) -> GSStatsDef:
	_reindex()
	return _by_id.get(id)


func has(id: StringName) -> bool:
	_reindex()
	return _by_id.has(id)


func ids() -> PackedStringArray:
	var out := PackedStringArray()
	for d in stats:
		out.append(String(d.id))
	return out


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func published() -> Array[GSStatsDef]:
	var out: Array[GSStatsDef] = []
	for d in stats:
		if d.publish:
			out.append(d)
	return out


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func size() -> int:
	return stats.size()


## Refuses a duplicate id, a malformed one, and more stats than the backbone
## will accept.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func validate() -> GSResult:
	if stats.size() > MAX_STATS:
		return GSResult.fail(
			GSError.CODE_QUOTA,
			"Too many stats declared.",
			"%d, the most is %d" % [stats.size(), MAX_STATS]
		)

	var seen := {}
	for d in stats:
		if d == null:
			return GSResult.fail(GSError.CODE_INVALID, "A null stat definition.")
		var valid := d.validate()
		if not valid.ok:
			return valid
		if seen.has(d.id):
			return GSResult.fail(
				GSError.CODE_INVALID,
				"A stat id is declared twice.",
				String(d.id)
			)
		seen[d.id] = true

	for d in stats:
		if d.derived != null:
			var bad := _validate_derived(d, seen)
			if not bad.ok:
				return bad
	for r in rules:
		if r == null or not seen.has(r.stat):
			return GSResult.fail(
				GSError.CODE_INVALID, "A rule names a stat that is not declared.",
				String(r.stat) if r != null else ""
			)
		if _by_id_of(r.stat).derived != null:
			return GSResult.fail(GSError.CODE_INVALID, "A rule cannot feed a derived stat.", String(r.stat))

	return GSResult.success(self)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _by_id_of(sid: StringName) -> GSStatsDef:
	for d in stats:
		if d.id == sid:
			return d
	return null


## A derived stat reads two declared, stored stats and breaks down by what both do.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _validate_derived(d: GSStatsDef, seen: Dictionary) -> GSResult:
	for input in [d.derived.num, d.derived.den]:
		if not seen.has(input):
			return GSResult.fail(
				GSError.CODE_INVALID, "A derived stat reads an undeclared stat.",
				"%s: %s" % [d.id, input]
			)
		if _by_id_of(input).derived != null:
			return GSResult.fail(
				GSError.CODE_INVALID, "A derived stat cannot read another derived stat.",
				"%s: %s" % [d.id, input]
			)
	var a := _by_id_of(d.derived.num)
	var b := _by_id_of(d.derived.den)
	for axis in d.breakdowns:
		if not (axis in a.breakdowns) or not (axis in b.breakdowns):
			return GSResult.fail(
				GSError.CODE_INVALID, "A derived stat breaks down only by axes both inputs do.",
				"%s: %s" % [d.id, axis]
			)
	if d.derived.op == GSStatsDerived.Op.PER_MINUTE and b.value_type != GSStatsDef.ValueType.DURATION:
		return GSResult.fail(
			GSError.CODE_INVALID, "per_minute divides by a DURATION stat.", "%s: %s" % [d.id, b.id]
		)
	return GSResult.success(self)


func to_dictionary() -> Dictionary:
	var out: Array = []
	for d in stats:
		out.append(d.to_dictionary())
	var rule_list: Array = []
	for r in rules:
		rule_list.append(r.to_dictionary())
	return {"version": VERSION, "stats": out, "rules": rule_list}


## True for a derived stat the site cannot compute: its diff ignores scale, so a scaled difference
## has no mapping. [method to_site_defs] leaves it out.
func site_unsupported(d: GSStatsDef) -> bool:
	return d.derived != null and d.derived.op == GSStatsDerived.Op.DIFFERENCE and d.derived.scale != 1.0


## The published stats as the site's stat-catalog document (`gs-stat-defs`, version 1), the file the
## hub imports. [param game] is the site app id; 0 leaves it out so one file imports into any app.
func to_site_defs(game: int = 0) -> Dictionary:
	var out: Array = []
	var ordered := published()
	# sort_custom is not stable, so ties fall back to declaration order.
	var pos := {}
	for i in ordered.size():
		pos[ordered[i]] = i
	ordered.sort_custom(func(a: GSStatsDef, b: GSStatsDef) -> bool:
		return a.order < b.order or (a.order == b.order and pos[a] < pos[b]))
	for d in ordered:
		if site_unsupported(d):
			continue
		var e := {
			"key": String(d.id),
			"name": d.display_name,
			"description": d.description,
			"kind": d.kind_name().to_upper() if d.derived == null else "COUNTER",
			"unit": d.unit,
			"decimals": d.decimals,
			"category": d.category,
			"column": "HIDDEN" if not d.visible else d.column.to_upper(),
			"better": d.better if d.better != "" else null,
		}
		# An empty format would blank the one the site already stores on import.
		if d.format != "":
			e["format"] = d.format
		if d.derived != null:
			var op := d.derived.op_name().to_lower()
			e["derivedOp"] = "diff" if op == "difference" else ("ratio" if op == "per_minute" else op)
			e["derivedNum"] = String(d.derived.num)
			e["derivedDen"] = String(d.derived.den)
			# The site's ratio has no seconds divisor, so per_minute is ratio times 60.
			e["derivedScale"] = d.derived.scale * 60.0 if op == "per_minute" else d.derived.scale
		out.append(e)
	var doc := {"format": "gs-stat-defs", "version": 1, "stats": out}
	if game > 0:
		doc["game"] = game
	return doc


static func from_dictionary(data: Dictionary) -> GSResult:
	var schema := GSStatsSchema.new()
	if int(data.get("version", 1)) > VERSION:
		return GSResult.fail(
			GSError.CODE_PARSE, "This schema is a newer version than gs-stats reads.",
			str(data.get("version"))
		)
	var list: Variant = data.get("stats", [])
	if not (list is Array):
		return GSResult.fail(
			GSError.CODE_PARSE, "A schema is an object with a 'stats' list."
		)

	for entry in (list as Array):
		if not (entry is Dictionary):
			return GSResult.fail(
				GSError.CODE_PARSE, "Each stat must be an object."
			)
		var parsed := GSStatsDef.from_dictionary(entry as Dictionary)
		if not parsed.ok:
			return parsed
		schema.stats.append(parsed.value)

	var rule_list: Variant = data.get("rules", [])
	if not (rule_list is Array):
		return GSResult.fail(GSError.CODE_PARSE, "A schema's 'rules' is a list.")
	for entry in (rule_list as Array):
		if not (entry is Dictionary):
			return GSResult.fail(GSError.CODE_PARSE, "Each rule must be an object.")
		var rule := GSStatsRule.from_dictionary(entry as Dictionary)
		if not rule.ok:
			return rule
		schema.rules.append(rule.value)

	var valid := schema.validate()
	if not valid.ok:
		return valid
	return GSResult.success(schema)


static func load_json(path: String) -> GSResult:
	var read := GSPaths.read_json(path)
	if not read.ok:
		return read.wrap("Could not read the stats schema.")
	if not (read.value is Dictionary):
		return GSResult.fail(
			GSError.CODE_PARSE, "The stats schema must be a JSON object.", path
		)
	var parsed := from_dictionary(read.value as Dictionary)
	if not parsed.ok:
		return parsed.wrap("The stats schema at %s is invalid." % path)
	return parsed


# hot-script: hook asked by gs-sim only where a game overrides it. Per-tick work here: WRITE IT IN RUST.
func _reindex() -> void:
	# Rebuilt whenever the array changed size, which is the only way it changes
	# from the inspector or from define(); a def edited in place keeps its id.
	if _indexed_count == stats.size():
		return
	_by_id.clear()
	for d in stats:
		if d != null:
			_by_id[d.id] = d
	_indexed_count = stats.size()


func describe() -> Dictionary:
	return {
		"stats": stats.size(),
		"published": published().size(),
		"rules": rules.size(),
		"ids": ids(),
	}
