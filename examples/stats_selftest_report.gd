extends "res://examples/stats_selftest_base.gd"

## What becomes of a report the site refuses, or whose process ends before it is sent.


## Refuses any batch holding the player [member bad], as the site does for one row it cannot take. It has a
## credential, so what a reporter had not sent is saved.
class PickyBackbone extends FakeBackbone:
	var bad: String = ""
	var config := PickyConfig.new()

	func post_integration(path: String, body: Dictionary) -> GSResult:
		fail = status == 500 or (bad != "" and JSON.stringify(body).contains('"%s"' % bad))
		return super(path, body)


class PickyConfig extends RefCounted:
	var integration_token: String = "stats-selftest-%d" % OS.get_process_id()


## One row the site refuses costs that row, not the fifty players sent with it.
func _test_refused_row() -> void:
	_section("a refused batch is split")
	var site := PickyBackbone.new()
	site.config = null
	site.status = 400
	site.bad = "p7"
	var reporter := GSStatsReporter.with_client(site, _make_schema())
	for i in 20:
		reporter.queue(StringName("p%d" % i), "P", {"kills": 1})
	reporter.note_kill({"killer": "x", "victim": "y", "t": 1})
	await reporter.flush_all()
	_check("only the refused player is lost", reporter.dropped == 1 and reporter.sent == 19 and reporter.queued() == 0 and reporter.pending_kills() == 0)
	var ids := {}
	for sent in site.calls:
		ids[sent["body"]["batch"]] = true
	_check("each part has its own batch id", ids.size() == site.calls.size())

	site.bad = "P"  # every player's name
	site.calls.clear()
	for i in 50:
		reporter.queue(StringName("q%d" % i), "P", {"kills": 1})
	await reporter.flush_all()
	_check("a wholly refused report ends in few requests", reporter.queued() == 0 and reporter.dropped == 51 and site.calls.size() < 40)
	_line("")
	_done()


## A process that is killed with the site down leaves its report to the next one.
func _test_saved_report() -> void:
	_section("a report outlives its process")
	var site := PickyBackbone.new()
	site.status = 500
	var first := GSStatsReporter.with_client(site, _make_schema())
	first.queue(&"p1", "Ada", {"kills": 3})
	await first.flush()
	first.queue(&"p1", "Ada", {"kills": 2}, {}, {"kills|weapon:rifle": 2})
	first.note_kill({"killer": "p1", "victim": "p2", "t": 1})
	await first.flush()
	var id: String = site.calls[0]["body"]["batch"]
	first = null  # what the spool takes for a dead process within one

	site.status = 400
	site.calls.clear()
	var second := GSStatsReporter.with_client(site, _make_schema())
	second.queue(&"p3", "Cy", {"kills": 1})
	var res := await second.flush_all()
	var bodies: Array = site.calls.map(func(c: Dictionary) -> Dictionary: return c["body"])
	_check("the next reporter sends it before its own", res.ok and bodies.size() == 3 and bodies[2]["players"][0]["player"] == "p3")
	_check("the batch that may have gone out keeps its id", bodies[0]["batch"] == id and bodies[0]["players"][0]["stats"] == {"kills": 3.0})
	_check("the rest arrives whole", bodies[1]["players"][0]["stats"] == {"kills": 2.0} and bodies[1]["players"][0]["by"] == {"weapon": {"rifle": {"kills": 2.0}}} and bodies[1]["kills"].size() == 1)
	second = null
	var third := GSStatsReporter.with_client(site, _make_schema())
	await third.flush_all()
	_check("and is sent once", site.calls.size() == 3)

	site.status = 500
	third.queue(&"p1", "Ada", {"kills": 1})
	await third.flush()
	third._inflight["sent_at"] = 1
	third.save_pending()
	third = null
	site.status = 400
	var fourth := GSStatsReporter.with_client(site, _make_schema())
	await fourth.flush_all()
	_check("a batch older than the site's memory is not repeated", site.calls.size() == 4 and fourth.dropped == 1)
	_line("")
	_done()


## A stand-in for GameSpice Auth's GSAuthClient, the player's own token.
class FakeApp extends RefCounted:
	var calls: Array[Dictionary] = []
	var fail: bool = false
	var during := Callable()

	func post_app(path: String, body: Dictionary) -> GSResult:
		calls.append({"path": path, "body": body.duplicate(true)})
		if during.is_valid():
			during.call()
		if fail:
			return GSResult.fail(GSError.CODE_HTTP, "no network")
		return GSResult.success({"players": 1, "readings": (body["stats"] as Dictionary).size()})

	func get_app(path: String, query: Dictionary) -> GSResult:
		calls.append({"path": path, "query": query.duplicate(true)})
		return GSResult.success({"player": "me", "stats": []})


func _test_client() -> void:
	_section("client")

	var app := FakeApp.new()
	var mine := GSStatsClient.new()
	mine.name = "MyStats"
	mine.schema = _make_schema()
	for d in mine.schema.stats:
		d.source = "client"
	var server_stat := mine.schema.define(&"rank_points")
	server_stat.publish = true
	mine.report_interval = 0.0
	mine.client = app
	add_child(mine)

	_check("the client starts", mine.start().ok)

	mine.record(&"kills")
	mine.record(&"kills")
	mine.record(&"top_speed", 30.0)
	mine.record(&"top_speed", 20.0)
	mine.record(&"secret", 5.0)

	_check("readings coalesce by kind", mine.session_values().get_value(&"kills") == 2.0 and mine.session_values().get_value(&"top_speed") == 30.0)
	_check("the unpublished one is kept but not pending", mine.session_values().has(&"secret") and mine.pending() == 2)

	var undeclared := mine.record(&"assists")
	_check("an undeclared stat is refused", not undeclared.ok)
	var forged := mine.record(&"rank_points", 99.0)
	_check("a source=server stat is refused by the client", not forged.ok and forged.code() == GSError.CODE_FORBIDDEN and not mine.session_values().has(&"rank_points") and mine.pending() == 2)

	var flushed := await mine.flush()
	_check("a flush posts to stats/submit", flushed.ok and str(app.calls[0]["path"]) == GSStatsClient.SUBMIT_PATH, flushed)
	var body: Dictionary = app.calls[0]["body"]
	_check("with the delta and no app when the token decides", float(body["stats"]["kills"]) == 2.0 and not body.has("app"))
	_check("and clears the delta", mine.pending() == 0)

	mine.app_id = 12
	mine.record(&"kills")
	app.fail = true
	var kept := await mine.flush()
	_check("a failed flush keeps the delta", not kept.ok and mine.pending() == 1)
	app.fail = false
	await mine.flush()
	_check("a device build names its app", int(app.calls[2]["body"]["app"]) == 12)

	var got := await mine.fetch_mine()
	_check("fetch_mine asks stats/me for the app", got.ok and str(app.calls[3]["path"]) == GSStatsClient.MINE_PATH and int(app.calls[3]["query"]["app"]) == 12, got)

	var top := await mine.fetch_top(&"kills", 5)
	_check("fetch_top asks stats/top", top.ok and str(app.calls[4]["path"]) == GSStatsClient.TOP_PATH and int(app.calls[4]["query"]["limit"]) == 5)

	var idle := await mine.flush()
	_check("an idle flush sends nothing", idle.ok and app.calls.size() == 5)

	mine.record(&"kills")
	app.during = func(): mine.record(&"kills")
	await mine.flush()
	_check("a reading made while a flush is in flight stays pending", mine.pending() == 1)
	app.fail = true
	await mine.flush()
	app.fail = false
	app.during = Callable()
	await mine.flush()
	_check("and survives a failed flush, added once", float(app.calls.back()["body"]["stats"]["kills"]) == 2.0 and mine.pending() == 0)

	mine.queue_free()
	_line("")
	_done()
