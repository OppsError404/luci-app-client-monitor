'use strict';

// Requires nftables-json; we don't parse text listings.
const NFT = '/usr/sbin/nft';
const OWNER = 'luci-app-client-monitor:nft:v1';
const FAMILY = 'bridge';
const TABLE = 'cm_monitor';
const TARGET = FAMILY + ' ' + TABLE;
const HOOKS = { cm_fwd: 'forward', cm_in: 'input', cm_out: 'output' };
const PRIORITY = -200;
const RULES = [
	{ chain: 'cm_fwd', field: 'saddr', tag: 'fwd_tx' },
	{ chain: 'cm_fwd', field: 'daddr', tag: 'fwd_rx' },
	{ chain: 'cm_in',  field: 'saddr', tag: 'in_tx' },
	{ chain: 'cm_out', field: 'daddr', tag: 'out_rx' }
];
const MAX_MACS = 128;
const MAX_TABLES = 128;
const MAX_ADD_MACS = 16;
const MAX_STALE_MACS = 8;
const BATCH_BYTES = 16 * 1024;
const LIST_BYTES = 256 * 1024;
const TIMEOUT_MS = 500;
const CACHE_SECONDS = 1;
const MAX_INT = 9223372036854775807;

function record(value, fields) {
	return type(value) == 'object' && length(value) == fields;
}

function integer(value, min) {
	return type(value) == 'int' && value >= min && value <= MAX_INT;
}

function valid_mac(mac) {
	return type(mac) == 'string' && length(mac) == 17 &&
		match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) != null &&
		mac !== '00:00:00:00:00:00' && !(int(substr(mac, 0, 2), 16) & 1);
}

function wanted_macs(wanted) {
	// Topology must validate MACs before keying them: ucode truncates at NUL.
	if (type(wanted) != 'object' || length(wanted) > MAX_MACS)
		return null;

	let macs = keys(wanted);
	for (let mac in macs)
		if (!valid_mac(mac) || wanted[mac] !== true)
			return null;

	return sort(macs);
}

function listing(io, args, max_rows) {
	try {
		let result = io.command([ NFT, '-j', '-a', 'list', ...args ], TIMEOUT_MS, LIST_BYTES);
		if (type(result) != 'object' || result.code !== 0 ||
		    type(result.stdout) != 'string' || length(result.stdout) > LIST_BYTES)
			return null;

		let data = json(result.stdout);
		if (!record(data, 1) || type(data.nftables) != 'array')
			return null;

		let rows = data.nftables;
		if (!length(rows) || length(rows) > max_rows || !record(rows[0], 1))
			return null;

		let meta = rows[0].metainfo;
		if (!record(meta, 3) || meta.json_schema_version !== 1 ||
		    type(meta.version) != 'string' || type(meta.release_name) != 'string')
			return null;

		return rows;
	}
	catch (e) {
		return null;
	}
}

function table_entry(row) {
	if (!record(row, 1) || type(row.table) != 'object')
		return null;

	let t = row.table;
	let comment = 'comment' in t;
	let flags = 'flags' in t;
	if (!record(t, 3 + (comment ? 1 : 0) + (flags ? 1 : 0)) || t.family !== FAMILY ||
	    type(t.name) != 'string' || !length(t.name) || length(t.name) > 255 ||
	    index(t.name, '\x00') != -1 || !integer(t.handle, 1) ||
	    (comment && type(t.comment) != 'string') || (flags && type(t.flags) != 'array'))
		return null;

	return t;
}

// 0 means no table; null means we couldn't tell.
function inventory(io) {
	let rows = listing(io, [ 'tables', FAMILY ], 1 + MAX_TABLES);
	if (!rows)
		return null;

	let names = {}, handles = {}, found = 0;
	for (let i = 1; i < length(rows); i++) {
		let t = table_entry(rows[i]);
		if (!t || names[t.name] || handles[t.handle])
			return null;

		names[t.name] = handles[t.handle] = true;
		if (t.name === TABLE)
			found = t.handle;
	}

	return found;
}

function rule_comment(spec, mac) {
	return spec.tag + ':' + replace(mac, /:/g, '_');
}

function member_rule(rule) {
	if (!record(rule, 6) || rule.family !== FAMILY || rule.table !== TABLE ||
	    !integer(rule.handle, 1) || type(rule.expr) != 'array' || length(rule.expr) != 2)
		return null;

	let condition = rule.expr[0], action = rule.expr[1];
	if (!record(condition, 1) || !record(condition.match, 3) ||
	    !record(action, 1) || !record(action.counter, 2))
		return null;

	let compare = condition.match, counter = action.counter;
	if (compare.op !== '==' || !valid_mac(compare.right) || !record(compare.left, 1) ||
	    !record(compare.left.payload, 2) || compare.left.payload.protocol !== 'ether' ||
	    !integer(counter.bytes, 0) || !integer(counter.packets, 0))
		return null;

	let mac = compare.right;
	for (let i = 0; i < length(RULES); i++) {
		let spec = RULES[i];
		if (rule.chain === spec.chain && compare.left.payload.field === spec.field &&
		    rule.comment === rule_comment(spec, mac))
			return { mac, dir: i, handle: rule.handle, bytes: counter.bytes };
	}

	return null;
}

function owned_table(io, expected) {
	let rows = listing(io, [ 'table', FAMILY, TABLE ], 5 + MAX_MACS * length(RULES));
	if (!rows || length(rows) < 5)
		return null;

	let t = table_entry(rows[1]);
	// Leave existing tables alone unless they have our ownership marker.
	if (!t || t.name !== TABLE || (expected != null && t.handle !== expected) ||
	    t.comment !== OWNER || (t.flags && length(t.flags)))
		return null;

	let chains = {}, handles = {}, members = {};
	for (let i = 2; i < length(rows); i++) {
		let row = rows[i];
		if (!record(row, 1))
			return null;

		if ('chain' in row) {
			let c = row.chain;
			if (!record(c, 8) || c.family !== FAMILY || c.table !== TABLE || type(c.name) != 'string' ||
			    !(c.name in HOOKS) || c.hook !== HOOKS[c.name] || c.type !== 'filter' ||
			    c.prio !== PRIORITY || c.policy !== 'accept' || !integer(c.handle, 1) ||
			    chains[c.name] || handles[c.handle])
				return null;

			chains[c.name] = c.handle;
			handles[c.handle] = true;
		}
		else {
			let r = member_rule(row.rule);
			if (!r || handles[r.handle])
				return null;

			let m = members[r.mac] ?? (members[r.mac] = {});
			if (m[r.dir])
				return null;

			m[r.dir] = r;
			handles[r.handle] = true;
		}
	}

	if (length(chains) != length(HOOKS) || length(members) > MAX_MACS)
		return null;

	return { handle: t.handle, chains, members };
}

function add_missing(lines, members, macs) {
	let changed = 0;
	for (let mac in macs) {
		if (changed >= MAX_ADD_MACS)
			break;

		let m = members[mac];
		if (m ? length(m) == length(RULES) : length(members) >= MAX_MACS)
			continue;

		m ??= (members[mac] = {});
		for (let i = 0; i < length(RULES); i++) {
			if (m[i])
				continue;

			let spec = RULES[i];
			push(lines, sprintf('add rule %s %s ether %s %s counter comment "%s"',
			                    TARGET, spec.chain, spec.field, mac, rule_comment(spec, mac)));
			m[i] = {}; // Expect a new rule, but don't know its handle yet.
		}
		changed++;
	}
}

function matches_members(expected, readback) {
	if (length(expected) != length(readback))
		return false;

	for (let mac, rules in expected) {
		let actual = readback[mac];
		if (!actual || length(actual) != length(rules))
			return false;

		for (let dir, r in rules)
			if (!actual[dir] || (r.handle != null && actual[dir].handle !== r.handle))
				return false;
	}
	return true;
}

function apply(io, lines, expected) {
	let text = join('\n', lines) + '\n';
	if (length(text) > BATCH_BYTES)
		return null;

	try {
		// The adapter must validate the same staged batch it applies.
		if (io.nft_batch(text) !== true)
			return null;
	}
	catch (e) {
		return null;
	}

	let readback = owned_table(io, expected.handle);
	if (!readback || !matches_members(expected.members, readback.members))
		return null;

	if (expected.chains)
		for (let chain, handle in expected.chains)
			if (readback.chains[chain] !== handle)
				return null;

	return readback;
}

function create_table(io, macs) {
	// Use create so a table that appears during the batch causes it to fail.
	let lines = [ sprintf('create table %s { comment "%s"; }', TARGET, OWNER) ];
	for (let chain, hook in HOOKS)
		push(lines, sprintf('create chain %s %s { type filter hook %s priority %d; policy accept; }',
		                    TARGET, chain, hook, PRIORITY));

	let expected = { members: {} };
	add_missing(lines, expected.members, macs);
	return apply(io, lines, expected);
}

function reconcile(io, model, wanted, macs) {
	// Use handles from this read, never from cache.
	let lines = [], removed = 0;
	for (let mac in sort(keys(model.members))) {
		if (wanted[mac] === true)
			continue;

		let m = model.members[mac];
		for (let dir, r in m)
			push(lines, sprintf('delete rule %s %s handle %d', TARGET, RULES[dir].chain, r.handle));

		delete model.members[mac];
		if (++removed >= MAX_STALE_MACS)
			break;
	}

	add_missing(lines, model.members, macs);
	return length(lines) ? apply(io, lines, model) : model;
}

function project(model, macs, history) {
	let counters = {}, next = {};
	for (let mac in macs) {
		let m = model.members[mac];
		if (!m || length(m) != length(RULES))
			continue;

		// Count switched and router traffic. Offloaded frames can bypass both.
		if (m[1].bytes > MAX_INT - m[3].bytes || m[0].bytes > MAX_INT - m[2].bytes)
			continue;

		let bytes = [ m[0].bytes, m[1].bytes, m[2].bytes, m[3].bytes ];
		let identity = sprintf('nft:%d:%d:%d:%d:%d:%d:%d:%d', model.handle, model.chains.cm_fwd,
		                        model.chains.cm_in, model.chains.cm_out, m[0].handle, m[1].handle,
		                        m[2].handle, m[3].handle);
		let before = history[mac];
		let epoch = 0;
		if (before && before.identity === identity) {
			epoch = before.epoch;
			// Check each rule; growth elsewhere can hide a reset in the total.
			for (let i = 0; i < length(bytes); i++) {
				if (bytes[i] < before.bytes[i]) {
					epoch++;
					break;
				}
			}
		}
		next[mac] = { identity, epoch, bytes };
		counters[mac] = {
			rx: m[1].bytes + m[3].bytes, tx: m[0].bytes + m[2].bytes,
			source: identity + ':' + epoch
		};
	}

	return { counters, next };
}

function create_accounting(io) {
	// One collector owns the table. Check/apply doesn't guard against other edits.
	let present = false, cache = null, history = {};

	// now is monotonic seconds. A missing MAC means unavailable, not zero traffic.
	function sample(now, wanted, force) {
		let macs = wanted_macs(wanted);
		if (!macs || !length(macs) || (type(now) != 'int' && type(now) != 'double') ||
		    !(now >= 0 && now <= MAX_INT)) {
			cache = null;
			return null;
		}

		if (cache && now < cache.now) {
			cache = null;
			present = false;
			history = {};
		}

		let key = join(',', macs);
		if (cache && force !== true && cache.key === key && now - cache.now < CACHE_SECONDS)
			return cache.counters;

		let expected = present ? null : inventory(io);
		let model = null;
		if (present || expected !== null) {
			model = expected === 0 ? create_table(io, macs) : owned_table(io, expected);
			if (expected !== 0 && model)
				model = reconcile(io, model, wanted, macs);
		}

		let observed = model ? project(model, macs, history) : null;
		if (observed)
			history = observed.next;

		present = model != null;
		// Cache counters, not the rule handles used for edits.
		cache = { now, key, counters: observed ? observed.counters : null };
		return cache.counters;
	}

	return { sample };
}

export { create_accounting };
