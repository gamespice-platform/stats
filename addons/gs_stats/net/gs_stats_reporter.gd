class_name GSStatsReporter
extends RefCounted

## Sends players' statistics to the TMC backbone, coalesced and in batches,
## without losing them.
##
## [b]GameSpice Auth is not a dependency and [code]GSBackboneClient[/code] is not
## named.[/b] The family rule: a script that mentions an absent
## [code]class_name[/code] fails to parse. The client is held as an [Object] and
## its [code]post_integration(path, body)[/code] is called by name — the generic
## hook GameSpice Auth exposes for exactly this. It stamps [code]ts[/code] and
## [code]nonce[/code], adds the bearer header and rate-limits locally, so
## everything about authenticating to the backbone lives in one place and this
## class does not know a token exists. The same seam GameSpice Leaderboard's reporter
## uses, so a game wires one client and both report through it.
##
## [b]Coalesced, because a stat is a running figure and not an event.[/b] A
## player who scored forty kills between two flushes is one row saying forty,
## not forty rows. Readings for one player are merged by the stat's own kind
## before anything is sent — counters sum, gauges keep the newest, bests keep the
## higher — which is the same rule the backbone applies on arrival, so the order
## in which the pieces land does not change the answer.
##
## [b]Queued and retried, and bounded.[/b] Nothing is sent per event. A failed
## flush keeps the queue; it is only emptied after the backbone said yes, because
## re-queueing on failure reorders against a flush already in progress. The queue
## is bounded by [b]players[/b], not readings — coalescing makes a player's row
## the unit — and past the bound the oldest player is dropped, since the row
## somebody is waiting to see is the newest one.
##
## [b]The credential decides whose stats these are.[/b] Nothing in a body names
## an app or a server: an app-scoped integration files app-wide figures, a
## server-scoped one files that server's, and the site rolls the second up into
## the first. See [code]docs/api/integration-api.md[/code] in website-city.
##
## [b]A player id is a pseudonym, never an account id.[/b] It is the per-scope
## key GameSpice User's [code]GSUserScope[/code] derives, or the one the backbone's
## [code]play/scope-key[/code] hands a client on join. An id shaped like a
## GameSpice Auth account uid ([code]backbone:…[/code]) is refused here, because a
## server that filed those would hand every operator a stable global identifier
## for every player — the thing the scoped key exists to prevent — and it would
## do so without anything failing.

const CHANNEL := "stats.report"

## The integration endpoints, relative to `/api/integration/v1/`.
const SUBMIT_PATH := "stats/v2/submit"
const DEFINE_PATH := "stats/define"

## Stats one declaration may carry, as the site caps it (`STATS_MAX_DEFINE`). A schema past it
## is sent in several calls; one call over the cap is refused whole, and no stat is declared.
const DEFINE_LIMIT := 25

## The scope an integration needs. Named so a 403 can say which box to tick.
const SCOPE_WRITE := "STATS_WRITE"
const SCOPE_READ := "STATS_READ"

## Sessions per request, as the site caps them.
const SESSION_LIMIT := 200

## Values (totals and breakdown cells together) per request; the site drops the rest of a batch.
const CELL_LIMIT := 1000

## Longest name, map or player id the site stores.
const LABEL_LIMIT := 64

## What the site's player key is made of; one other character refuses the whole batch.
const KEY_CHARS := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-"
## A whole id made of [constant KEY_CHARS].
static var _key_pattern := RegEx.create_from_string("^[A-Za-z0-9._:\\-]+\\z")

## The rows a batch is made of, in the order a split sends them.
const BATCH_KINDS: Array[String] = ["sessions", "players", "kills"]

## Refusals in a row, with nothing accepted between, after which a batch is dropped whole instead of split.
const REFUSED_RUN := 16

## The site remembers a batch for a day; one a killed process may have sent is not repeated past this.
const RESEND_SEC := 20 * 3600

## Batches kept from killed processes; the oldest go first.
const WAITING_LIMIT := 64

## GSSpool, loaded by path: an older GameSpice Core without it only means nothing is saved.
const SPOOL := "res://addons/gs_core/core/gs_spool.gd"

const PLAYER_PATH := "stats/player"
const TOP_PATH := "stats/top"

## Prefix of an account-shaped id this reporter refuses as a player.
const ACCOUNT_PREFIX := "backbone:"

## The backbone client. Any object with `post_integration(String, Dictionary)`.
var client: Object = null

## Registry name to find a client under when [member client] is not set.
var client_service: StringName = &"gs_backbone_client"

## The stats readings are checked against and coalesced by.
var schema: GSStatsSchema = null

## The server id sent with a batch; 0 sends none (a server credential uses its own).
var server_id: int = 0

## Players held between flushes. Past this the oldest player is dropped.
##
## A player's row is a few hundred bytes, so five hundred is a full server's
## worth several times over and well under the request cap.
var player_limit: int = 500

## Players per request. Matched to what the backbone caps a submission at.
var batch_limit: int = 50

## Sessions opened or closed and not yet acknowledged: session id -> wire row.
var _sessions: Dictionary = {}

## row key -> {"player", "name", "values": GSStatsValues, "bot", "session", "user"}, in arrival order.
var _queue: Dictionary = {}

## Kills waiting for the next batch, oldest first; the oldest are dropped past [member kill_cap].
var _kills: Array = []

## Most kills one batch carries; the site accepts the same number.
const KILL_LIMIT := 200

var kill_cap: int = 2000

var sent: int = 0
var dropped: int = 0
var failures: int = 0

## Readings the site would not take out of batches it accepted.
var refused: int = 0
var last_error: String = ""


static func with_client(p_client: Object, p_schema: GSStatsSchema) -> GSStatsReporter:
	var r := GSStatsReporter.new()
	r.client = p_client
	r.schema = p_schema
	return r


func is_available() -> bool:
	if client == null or not is_instance_valid(client):
		var found := GSRegistry.get_service(client_service)
		client = found if found != null and found.has_method("post_integration") else null
	return client != null and client.has_method("post_integration") and schema != null


## Whether an id may be filed as a player.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func is_player_id(candidate: String) -> bool:
	if candidate.length() > LABEL_LIMIT or candidate.begins_with(ACCOUNT_PREFIX):
		return false
	return _key_pattern.search(candidate) != null


## [param text] cut to [param limit] UTF-16 units, which is how the site measures it (an emoji is two).
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func clip(text: String, limit: int = LABEL_LIMIT) -> String:
	var out := text.substr(0, limit)
	var units := out.to_utf16_buffer()
	if units.size() <= limit * 2:
		return out
	units = units.slice(0, maxi(limit, 0) * 2)
	# A pair cut in two leaves its high surrogate: that goes too.
	if not units.is_empty() and units[-1] >= 0xD8 and units[-1] <= 0xDB:
		units = units.slice(0, -2)
	return units.get_string_from_utf16()


## Whether the site judged the request itself wrong, so the same body fails for ever. A wrong clock
## or a reused nonce is also a 400, whose body says only "Unauthorized."; that one passes.
static func is_refusal(error: GSError) -> bool:
	if error.http_status == 400:
		return not error.detail.contains("Unauthorized.")
	return error.http_status == 413 or error.http_status == 422


## Queues a player's readings. Coalesced into what is already held for them.
##
## [param readings] is stat id -> value. A stat the schema does not declare, or
## does not publish, is skipped with a warning the first time — the backbone
## would refuse the whole batch for it, and a game that renamed a stat should
## find out from a log line rather than from every submission failing.
# hot-script: rules runs on a scoring event. Per-tick work here: WRITE IT IN RUST.
func queue(
	player_id: StringName, player_name: String, readings: Dictionary, meta: Dictionary = {}, cells: Dictionary = {}
) -> GSResult:
	if schema == null:
		return GSResult.fail(GSError.CODE_STATE, "The reporter has no schema.")

	if not is_player_id(String(player_id)):
		return GSResult.fail(
			GSError.CODE_INVALID,
			"A player id must be a pseudonymous scoped key, not an account id.",
			String(player_id).substr(0, 16)
		)

	var session := str(meta.get("session", ""))
	var qkey := String(player_id) if session == "" else "%s|%s" % [player_id, session]
	var row: Dictionary = _queue.get(qkey, {})
	var values: GSStatsValues = row.get("values", GSStatsValues.new())
	var accepted := 0

	for key in readings:
		var id := StringName(str(key))
		var def := schema.find(id)
		if def == null or not def.publish:
			_warn_once(id, "unknown" if def == null else "unpublished")
			continue
		var raw: Variant = readings[key]
		if not (raw is float or raw is int):
			continue
		var recorded := values.record(def, float(raw))
		if recorded.ok:
			accepted += 1

	for key in cells:
		var def := schema.find(StringName(str(key).split("|")[0]))
		if def == null or not def.publish or not (cells[key] is float or cells[key] is int):
			continue
		if values.record_cell(def, str(key), float(cells[key])):
			accepted += 1

	if accepted == 0:
		return GSResult.success(0)

	# Re-inserted rather than updated in place so a player who keeps scoring
	# moves to the newest end and is the last to be dropped.
	_queue.erase(qkey)
	_queue[qkey] = {
		"player": String(player_id), "name": clip(player_name), "values": values,
		"bot": bool(meta.get("bot", false)), "session": session, "user": str(meta.get("user", "")),
	}

	while _queue.size() > player_limit:
		var oldest: Variant = _queue.keys()[0]
		_queue.erase(oldest)
		dropped += 1
		if dropped == 1 or dropped % 100 == 0:
			GSLog.warn(
				CHANNEL,
				"the stats queue is full; dropping the oldest player",
				{"limit": player_limit, "dropped": dropped}
			)

	return GSResult.success(accepted)


## The batch sent and not yet acknowledged: resent unchanged, under the same id, until it is.
var _inflight: Dictionary = {}

## Frozen batches to send before a new one: the parts of a refused batch, and what a killed process left.
var _waiting: Array[Dictionary] = []
var _refused_run: int = 0
var _spool: RefCounted = null
var _spool_checked := false
var _batch_seq: int = 0


## A random v4 UUID, the form the site's batch id requires.
static func new_uuid() -> String:
	var b := Crypto.new().generate_random_bytes(16)
	return _uuid_from(b)


## The id as the site wants it: a UUID passes, anything else maps to a stable one, so a game's own id keeps naming one session.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func wire_session_id(id: String) -> String:
	var shape := RegEx.create_from_string("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$")
	if shape.search(id) != null:
		return id
	return _uuid_from(id.md5_buffer())


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _uuid_from(b: PackedByteArray) -> String:
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	var h := b.hex_encode()
	return "%s-%s-%s-%s-%s" % [h.substr(0, 8), h.substr(8, 4), h.substr(12, 4), h.substr(16, 4), h.substr(20, 12)]


func pending_kills() -> int:
	return _kills.size() + _frozen("kills")


func queued() -> int:
	return _queue.size() + _frozen("players")


## Rows of [param kind] in the batches frozen and not yet accepted.
func _frozen(kind: String) -> int:
	var out := int(_inflight.get(kind, []).size())  # perf-lint: allow alloc read once per report
	for batch in _waiting:
		out += int(batch[kind].size())
	return out


## Records a session opening or closing; the newest row for an id wins. Sent with the next batch.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func note_session(row: Dictionary, player_name: String = "") -> void:
	var sid := str(row.get("session", ""))
	var player := str(row.get("player", ""))
	if sid == "" or not is_player_id(player):
		return
	var wire := {
		"session": wire_session_id(sid), "player": player, "bot": bool(row.get("is_bot", false)),
		"name": clip(player_name), "map": clip(str(row.get("map", ""))),
		"joined": int(row.get("joined", 0)), "left": int(row["left"]) if row.has("left") else null,
	}
	sid = wire["session"]
	_sessions.erase(sid)
	_sessions[sid] = wire
	ClassDB.class_call_static(&"GSSimStatRules", &"trim_oldest", _sessions, player_limit * 10)


## Queues one kill (killer, victim, weapon, time, map, bot flags). World deaths and suicides are not pairs and are refused.
func note_kill(kill: Dictionary) -> bool:
	return ClassDB.class_call_static(&"GSSimStatFeed", &"note_kill", self, kill)


func _has_work() -> bool:
	return not (_queue.is_empty() and _inflight.is_empty() and _waiting.is_empty() and _sessions.is_empty() and _kills.is_empty())


## Saves what is not yet accepted, for the next start to send if this process is killed. Every flush does it
## before it posts; call it when the process is about to end.
func save_pending() -> void:
	_attach_spool()
	if _spool == null:
		return
	if not _has_work():
		_spool.call("save", {})
		return
	var batches: Array[Dictionary] = _waiting.duplicate()
	if not _inflight.is_empty():
		batches.push_front(_inflight)
	var rows: Array[Dictionary] = []
	for row: Dictionary in _queue.values():
		var kept: Dictionary = row.duplicate()  # perf-lint: allow untyped_array a wire row
		var values: GSStatsValues = row["values"]
		kept["values"] = values.to_dictionary().merged(values.cells)
		rows.append(kept)
	_spool.call("save", {"batches": batches, "rows": rows, "sessions": _sessions, "kills": _kills})


## Finds the saved state of killed processes the first time there is a client, which names whose it is.
func _attach_spool() -> void:
	if _spool_checked or not is_available():
		return
	_spool_checked = true
	if not ResourceLoader.exists(SPOOL):
		return
	_spool = (load(SPOOL) as GDScript).call("for_client", "stats", client)
	while _spool != null:
		var state: Dictionary = _spool.call("recover")  # perf-lint: allow untyped_array a decoded file
		if state.is_empty():
			return
		_load_saved(state)
		save_pending()
		GSLog.info(CHANNEL, "sending what an ended process had not reported", {"batches": _waiting.size()})


## Puts a saved state in front of this process's own rows, as batches. One that may have been sent keeps its id.
func _load_saved(state: Dictionary) -> void:  # perf-lint: allow untyped_array a decoded file
	var oldest := Time.get_unix_time_from_system() - RESEND_SEC
	for batch: Dictionary in state.get("batches", []):
		if float(batch.get("sent_at", INF)) < oldest:
			_report_lost(batch, "a batch from an ended process is too old to repeat safely; dropping it")
		else:
			_waiting.append(batch)

	var mine := [_queue, _sessions, _kills]
	_queue = {}
	for row: Dictionary in state.get("rows", []):
		row["values"] = GSStatsValues.from_dictionary(row["values"])
		_queue[str(_queue.size())] = row
	_sessions = state.get("sessions", {})
	_kills = state.get("kills", [])
	while not (_queue.is_empty() and _sessions.is_empty() and _kills.is_empty()):
		_waiting.append(_freeze_batch())
		for s: Dictionary in _waiting.back()["sessions"]:
			_sessions.erase(s["session"])
	_queue = mine[0]
	_sessions = mine[1]
	_kills = mine[2]
	while _waiting.size() > WAITING_LIMIT:
		_report_lost(_waiting.pop_front(), "too many batches from ended processes; dropping the oldest")


## Counts a batch's rows as lost, and says why.
func _report_lost(batch: Dictionary, message: String, error: GSError = null) -> void:  # perf-lint: allow untyped_array a wire body
	var rows := 0
	for kind in BATCH_KINDS:
		rows += int(batch[kind].size())
	dropped += rows
	GSLog.error(CHANNEL, message, {"rows": rows, "why": error.message if error != null else "",
		"detail": error.detail.left(300) if error != null else ""})


## Replaces a refused batch by smaller ones under new ids (one kind of row each, then halves), so only the row the
## site refuses is lost. False when there is nothing left to split, or nothing at all is being accepted.
func _split_inflight() -> bool:
	_refused_run += 1
	var parts: Array[Dictionary] = []  # perf-lint: allow alloc only on a refusal
	for kind in BATCH_KINDS:
		if not _inflight[kind].is_empty():
			parts.append(_make_batch({kind: _inflight[kind]}))  # perf-lint: allow alloc only on a refusal
	if parts.size() == 1:
		for kind in BATCH_KINDS:
			var rows: Array = _inflight[kind]  # perf-lint: allow untyped_array wire rows
			if rows.size() > 1:
				var half := rows.size() / 2
				parts = [_make_batch({kind: rows.slice(0, half)}), _make_batch({kind: rows.slice(half)})]  # perf-lint: allow alloc only on a refusal
	if parts.size() < 2 or _refused_run > REFUSED_RUN:
		return false
	parts.append_array(_waiting)
	_waiting = parts
	_inflight.clear()
	return true


func _make_batch(rows: Dictionary) -> Dictionary:  # perf-lint: allow untyped_array a wire body
	return {"batch": new_uuid(), "sessions": [], "players": [], "kills": []}.merged(rows, true)


## Emitted with the result when a post has been answered; a flush asked for meanwhile waits on it.
signal flush_ended(result: GSResult)

var _posting := false


func _ended(result: GSResult) -> GSResult:
	_posting = false
	flush_ended.emit(result)
	return result


## Sends up to [member batch_limit] players and removes them on success. A batch the site refused for good is
## split and its parts are sent next, until the one row it refuses is alone and dropped.
## One post runs at a time: a call made meanwhile gets that one's result. Two would post the same batch
## twice, and the later answer could clear a batch that was never sent.
func flush() -> GSResult:
	if _posting:
		return await flush_ended
	_attach_spool()
	if not _has_work():
		return GSResult.success(0)

	if not is_available():
		return GSResult.fail(
			GSError.CODE_STATE,
			"No backbone client to report through.",
			"assign GSStatsReporter.client from gs-auth's GSBackboneClient"
		)

	if _inflight.is_empty():
		_inflight = _freeze_batch() if _waiting.is_empty() else _waiting.pop_front()
	_inflight["sent_at"] = _inflight.get("sent_at", int(Time.get_unix_time_from_system()))
	save_pending()
	var count: int = _inflight["players"].size()

	var body := {"v": 2, "batch": _inflight["batch"], "sessions": _inflight["sessions"], "players": _inflight["players"]}
	if not _inflight["kills"].is_empty():
		body["kills"] = _inflight["kills"]
	if server_id > 0:
		body["server"] = server_id
	_posting = true
	var result: Variant = await client.call("post_integration", SUBMIT_PATH, body)

	if not (result is GSResult):
		failures += 1
		last_error = "the client returned something that is not a GSResult"
		return _ended(GSResult.fail(GSError.CODE_INTERNAL, last_error))

	var typed := result as GSResult
	if not typed.ok:
		failures += 1
		last_error = typed.error.message
		if typed.error.context.get("backoff", false):
			# GSBackboneClient.is_backoff: no call went out, the client is pausing after
			# earlier failures (it logged those). The queue is kept; the next tick retries.
			pass
		elif is_refusal(typed.error):
			if _split_inflight():
				return _ended(GSResult.success(0))
			_report_lost(_inflight, "the backbone refused a batch as invalid; dropping it", typed.error)
			_settle_inflight()
			save_pending()
		elif typed.error.http_status == 403:
			# Will not fix itself; retrying it for ever only fills the log.
			GSLog.warn(
				CHANNEL,
				"the backbone refused the report; the integration may lack a scope",
				{"need": SCOPE_WRITE}
			)
		else:
			GSLog.warn(
				CHANNEL,
				"stats report failed; keeping the queue",
				{"why": typed.error.message, "queued": _queue.size()}
			)
		return _ended(typed)

	_refused_run = 0
	_settle_inflight()
	if not _has_work():
		save_pending()
	_note_refused(typed.value)
	sent += count
	last_error = ""

	GSLog.debug(CHANNEL, "stats reported", {"players": count})
	return _ended(GSResult.success(count))


## Forgets the batch in flight and the sessions it carried.
func _settle_inflight() -> void:
	if _inflight.is_empty():
		return
	for s: Dictionary in _inflight["sessions"]:
		# Kept when it changed meanwhile (an open session that has since closed).
		if _sessions.get(s["session"]) == s:
			_sessions.erase(s["session"])
	_inflight.clear()


## Counts what an accepted batch still lost, and says so the first time and every hundredth.
func _note_refused(reply: Variant) -> void:
	if not (reply is Dictionary and reply.has("refused") and reply["refused"] is Array):
		return
	var list: Array = reply["refused"]  # perf-lint: allow untyped_array decoded JSON
	if list.is_empty():
		return
	if refused == 0 or refused / 100 != (refused + list.size()) / 100:
		GSLog.warn(CHANNEL, "the backbone refused some readings", {"first": list[0], "count": list.size()})  # perf-lint: allow alloc once per hundred refusals
	refused += list.size()


## Moves up to one batch out of the queues, for [member _inflight], so a retry resends the same body.
func _freeze_batch() -> Dictionary:
	var players: Array = []
	var room := CELL_LIMIT
	for qkey: String in _queue.keys():
		var row: Dictionary = _queue[qkey]
		var vals: GSStatsValues = row["values"]
		var count := vals.values.size() + vals.cells.size()
		if players.size() >= batch_limit or (count > room and not players.is_empty()):
			break
		if count > room:
			vals = vals.take(room)  # one player over the limit; the rest stays queued
		else:
			_queue.erase(qkey)
		room -= count
		var entry := {
			"player": str(row["player"]), "bot": bool(row["bot"]), "name": str(row["name"]),
			"stats": vals.to_dictionary(),
		}
		if row["session"] != "":
			entry["session"] = wire_session_id(row["session"])
		if row["user"] != "" and not row["bot"]:
			entry["user"] = str(row["user"]).substr(0, 64)
		if not vals.cells.is_empty():
			entry["by"] = vals.to_by()
		players.append(entry)
	var frozen: Array = []
	for sid in _sessions.keys().slice(0, SESSION_LIMIT):
		frozen.append(_sessions[sid].duplicate())
	var kills: Array = _kills.slice(0, KILL_LIMIT)
	_kills = _kills.slice(kills.size())
	_batch_seq += 1
	return _make_batch({"players": players, "sessions": frozen, "kills": kills})


## Flushes until the queue is empty or a flush fails. A batch refused for good is gone, so the
## rest still goes out; its failure is the result.
func flush_all() -> GSResult:
	var total := 0
	var lost: GSResult = null
	_attach_spool()
	while _has_work():
		var res := await flush()
		if res.ok:
			total += int(res.value)
		elif is_refusal(res.error):
			lost = res
		else:
			return res
	return lost if lost != null else GSResult.success(total)


## Declares the schema's published stats to the backbone.
##
## Idempotent on the backbone's side: send the whole table at boot and only the
## changed ones move. Presentation — a name, a unit — is editorial and separate
## from filing, which is why this is its own call rather than folded into the
## first submission.
##
## Sent [constant DEFINE_LIMIT] stats at a time. The first refused call ends it and is the
## result; the caller retries the whole table, which the site takes as unchanged rows.
func define() -> GSResult:
	if not is_available():
		return GSResult.fail(
			GSError.CODE_STATE, "No backbone client to declare through."
		)

	var list: Array = []
	for d in schema.published():
		list.append(wire_definition(d))

	if list.is_empty():
		return GSResult.fail(
			GSError.CODE_STATE,
			"No stat is published; there is nothing to declare.",
			"set GSStatsDef.publish on the ones the site should hold"
		)

	var last: GSResult = null
	for at in range(0, list.size(), DEFINE_LIMIT):
		var result: Variant = await client.call(
			"post_integration", DEFINE_PATH, {"stats": list.slice(at, at + DEFINE_LIMIT)}
		)
		if not (result is GSResult):
			return GSResult.fail(
				GSError.CODE_INTERNAL, "the client returned something that is not a GSResult"
			)
		last = result as GSResult
		if not last.ok:
			return last
	return last


# --- Reading the backbone's copy ------------------------------------------

## Every value the backbone holds for [param player_id] under this credential.
##
## Through the client's `get_integration`, which needs `STATS_READ` — a scope
## kept separate from writing so a HUD that reads can never file. The value is
## the backbone's reply: [code]{player, name, stats: [{key, name, kind, unit,
## decimals, value}, …]}[/code].
func fetch_player(player_id: StringName) -> GSResult:
	if client == null or not client.has_method("get_integration"):
		return GSResult.fail(
			GSError.CODE_STATE,
			"No backbone client that can read.",
			"the client needs get_integration(path, query)"
		)

	var result: Variant = await client.call(
		"get_integration", PLAYER_PATH, {"player": String(player_id)}
	)
	return _read_result(result)


## One stat as a ranking: the players holding its best values.
##
## [param player_id], when given, adds a [code]self[/code] row with that
## player's derived rank whether or not they are on the page.
# hot-script: rules runs on a scoring event. Per-tick work here: WRITE IT IN RUST.
func fetch_top(
	stat_id: StringName,
	limit: int = 25,
	offset: int = 0,
	player_id: StringName = &""
) -> GSResult:
	if client == null or not client.has_method("get_integration"):
		return GSResult.fail(
			GSError.CODE_STATE,
			"No backbone client that can read.",
			"the client needs get_integration(path, query)"
		)

	var query := {"stat": String(stat_id), "limit": limit, "offset": offset}
	if player_id != &"":
		query["player"] = String(player_id)

	var result: Variant = await client.call("get_integration", TOP_PATH, query)
	return _read_result(result)


func _read_result(result: Variant) -> GSResult:
	if not (result is GSResult):
		return GSResult.fail(
			GSError.CODE_INTERNAL, "the client returned something that is not a GSResult"
		)
	var typed := result as GSResult
	if not typed.ok and typed.error.http_status == 403:
		GSLog.warn(
			CHANNEL,
			"the backbone refused the read; the integration may lack a scope",
			{"need": SCOPE_READ}
		)
	return typed


var _warned: Dictionary = {}


func _warn_once(id: StringName, why: String) -> void:
	if _warned.has(id):
		return
	_warned[id] = true
	GSLog.warn(
		CHANNEL,
		"a reading names a stat that will not be reported",
		{"stat": String(id), "why": why}
	)


func describe() -> Dictionary:
	return {
		"available": is_available(),
		"queued": queued(),
		"sessions": _sessions.size(),
		"kills": pending_kills(),
		"sent": sent,
		"dropped": dropped,
		"failures": failures,
		"refused": refused,
		"last_error": last_error,
	}


## A stat as the backbone's `StatsDefineInput` names it: `key` on the wire, `id`
## here. `to_dictionary()` is this addon's file format, not the wire, and sending it
## had every definition refused by the schema — the two ends had never met.
static func wire_definition(d: GSStatsDef) -> Dictionary:
	return d.to_wire()
