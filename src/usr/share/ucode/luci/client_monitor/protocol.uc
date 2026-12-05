'use strict';

const viewer_ttl = 15;
const viewer_cap = 64;
const max_interval = 3600;
const max_generation = 2147483647;
const default_interval = 2;

function now_seconds() {
	let stamp = clock(true);
	return stamp[0] + stamp[1] / 1000000000.0;
}

function nonnegative(n) {
	return (type(n) == 'int' || type(n) == 'double') && n >= 0 && n - n == 0;
}

function safe_client(id) {
	return !!(type(id) == 'string' && length(id) >= 1 && length(id) <= 96 &&
		index(id, chr(0)) < 0 && match(id, /^[A-Za-z0-9_-]+$/));
}

function request_valid(args, read) {
	if (type(args) != 'object') return false;
	for (let key, value in args) {
		if (key == 'ubus_rpc_session' && type(value) == 'string') continue;
		if (read && key == 'client' && safe_client(value)) continue;
		if (read && key == 'interval' && type(value) == 'int' && value >= -2147483648 && value <= 2147483647) continue;
		return false;
	}
	return true;
}

function read_demand(state, now) {
	let saved = state.read('viewers'), viewers = {}, interval = default_interval;
	let heartbeat = saved?.heartbeat;
	if (!nonnegative(heartbeat) || heartbeat > now) heartbeat = null;
	if (type(saved?.viewers) == 'object' && length(keys(saved.viewers)) <= viewer_cap) {
		for (let id, entry in saved.viewers) {
			if (!safe_client(id) || !nonnegative(entry?.at) || entry.at > now || now - entry.at > viewer_ttl ||
			    type(entry.interval) != 'int' || entry.interval < 1 || entry.interval > max_interval)
				continue;
			viewers[id] = entry;
			interval = min(interval, entry.interval);
		}
	}
	return { heartbeat, viewers, interval };
}

// Callers must hold control when updating demand or refresh state.
function note_demand(state, args, now) {
	let demand = read_demand(state, now), viewers = demand.viewers;
	let client = args?.client, interval = args?.interval;
	if (safe_client(client) && type(interval) == 'int' && interval >= 1 &&
	    (exists(viewers, client) || length(keys(viewers)) < viewer_cap))
		viewers[client] = { interval: min(interval, max_interval), at: now };
	return state.write('viewers', { heartbeat: now, viewers });
}

function read_refresh(state) {
	let value = state.read('refresh'), accepted = value?.accepted, applied = value?.applied;
	if (type(accepted) != 'int' || type(applied) != 'int' || applied < 0 || accepted < applied || accepted > max_generation)
		return null;
	return { accepted, applied };
}

function accept_refresh(state) {
	let value = read_refresh(state);
	// Don't reset the generation if the active refresh record is lost.
	if (!value || value.accepted == max_generation) return null;
	value.accepted++;
	return state.write('refresh', value) ? value.accepted : null;
}

function frame_generation(frame) {
	if (!exists(frame, '_refresh_id')) return 0;
	let id = frame._refresh_id;
	if (type(id) != 'string' || length(id) > 10 || index(id, chr(0)) >= 0 || !match(id, /^[1-9][0-9]*$/)) return null;
	let generation = int(id);
	return generation <= max_generation ? generation : null;
}

function valid_frame(frame) {
	if (type(frame) != 'object' || frame._version != '3.0' || frame._format != 'short_keys' ||
	    type(frame._ts) != 'int' || frame._ts < 0 || !nonnegative(frame._runtime_s) ||
	    type(frame.groups) != 'object' || type(frame.totals) != 'object' || frame_generation(frame) == null)
		return false;
	for (let kind in ['wan', 'lan', 'wireless', 'bridge', 'other']) {
		let group = frame.groups[kind];
		if (type(group) != 'object' || type(group.l) != 'string' || !nonnegative(group.trx) ||
		    !nonnegative(group.ttx) || !nonnegative(group.trxr) || !nonnegative(group.ttxr) ||
		    type(kind == 'bridge' ? group.c : group.ifs) != 'array')
			return false;
	}
	if (type(frame.groups.lan.pts) != 'array' || type(frame.groups.wireless.ap) != 'array') return false;
	for (let kind in ['lan', 'wireless']) {
		let totals = frame.totals[kind];
		if (!nonnegative(totals?.rrx) || !nonnegative(totals?.rtx)) return false;
	}
	return true;
}

function read_envelope(state, now) {
	let envelope = state.read('snapshot');
	return nonnegative(envelope?.at) && envelope.at <= now && valid_frame(envelope.data) ? envelope : null;
}

function read_frame(state, now) {
	let envelope = read_envelope(state, now);
	return envelope && now - envelope.at <= 5 ? envelope.data : null;
}

function reconcile_refresh(state, now) {
	let value = read_refresh(state);
	if (!value || value.applied == value.accepted) return value;
	let envelope = read_envelope(state, now);
	let stamp = envelope ? frame_generation(envelope.data) : 0;
	if (stamp > value.applied && stamp <= value.accepted &&
	    state.write('refresh', { accepted: value.accepted, applied: stamp }))
		value.applied = stamp;
	return value;
}

// Only acknowledge the generation this sample started with.
function publish_frame(state, frame, now, generation) {
	let value = read_refresh(state);
	if (!value || type(generation) != 'int' || generation < 0 || generation > value.accepted ||
	    !nonnegative(now) || type(frame) != 'object')
		return false;
	let applied = max(value.applied, generation), data = {};
	for (let name, item in frame) if (name != '_refresh_id') data[name] = item;
	if (applied) data._refresh_id = '' + applied;
	if (!valid_frame(data) || !state.write('snapshot', { at: now, data })) return false;
	return applied == value.applied || state.write('refresh', { accepted: value.accepted, applied });
}

export { now_seconds, request_valid, note_demand, read_demand, read_refresh, accept_refresh,
	read_frame, reconcile_refresh, publish_frame };
