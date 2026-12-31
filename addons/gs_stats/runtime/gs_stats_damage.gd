class_name GSStatsDamage
extends RefCounted

## Files a landed GameSpice Combat `GSDamage` with a [GSStatsEventFeed]: the hit by body zone, and a round that crossed a wall or body or bounced.
## Read by GameSpice Sim's `GSSimStatFeed`, duck-typed on the damage (GameSpice Stats names no combat class); what every shooter repeats, called from a `damage_applied` handler for players' shots.

## Reports [param damage] through [param feed]; returns how many events were filed (0 to 2).
static func report(feed: GSStatsEventFeed, damage: Object) -> int:
	if feed == null or damage == null:
		return 0
	return int(report_penetration(feed, damage)) + int(report_hitzone(feed, damage))


## A hit by a round that crossed a wall or a body first, or bounced.
static func report_penetration(feed: GSStatsEventFeed, damage: Object) -> bool:
	return feed.native != null and feed.native.call(&"penetration_of", damage)


## A hit that met a hitbox, by its zone; a trace that met none has no zone.
static func report_hitzone(feed: GSStatsEventFeed, damage: Object) -> bool:
	return feed.native != null and feed.native.call(&"zone_of", damage)


## Files every wall a resolved GameSpice Combat `GSShot` crossed (its `penetrations`: `material`, `cost`), whether or not a player was behind it. Call from `shot_resolved` for players' shots; returns how many were filed.
static func report_shot(feed: GSStatsEventFeed, shot: Object) -> int:
	if feed == null or feed.native == null or shot == null:
		return 0
	return feed.native.call(&"walls_of", shot)


## Files a resolved GameSpice Combat `GSShot` as one shot, and a hit when it `hit_anyone()` (accuracy: [GSStatsShots]). Call from `shot_resolved` for players' shots; returns how many counters were filed (0 to 2).
static func report_shot_outcome(feed: GSStatsEventFeed, shot: Object) -> int:
	if feed == null or feed.native == null or shot == null:
		return 0
	return feed.native.call(&"outcome_of", shot)
