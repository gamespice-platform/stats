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
