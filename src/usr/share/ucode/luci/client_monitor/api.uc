'use strict';

import * as fs from 'fs';
import { open_state } from 'luci.client_monitor.state';
import { collector_argv, matches_identity } from 'luci.client_monitor.process';
import { now_seconds, request_valid, note_demand, read_frame, read_refresh, accept_refresh } from 'luci.client_monitor.protocol';

const collecting = { error: 'collecting', retry_ms: 500 };

function ready(state) {
	let record = state.read('collector');
	return record?.ready === true && matches_identity(record, collector_argv);
}

// Hold control so the collector can't retire while we check for it.
function wake(state, now) {
	if (ready(state)) return 'ready';
	let probe = state.guard('collector');
	if (!probe) return 'starting';
	probe.close();
	let last = state.read('launch')?.at;
	if ((type(last) == 'double' || type(last) == 'int') && last <= now && now - last < 1)
		return 'starting';
	if (!fs.access(collector_argv[0], 'x') || !fs.access(collector_argv[1], 'r') ||
	    !state.write('launch', { at: now }))
		return 'unavailable';
	// The launcher inherits no locks. Check collector readiness separately.
	let code = system(['/bin/sh', '-c', '"$@" </dev/null >/dev/null 2>&1 &', 'client-monitor-wake', ...collector_argv], 150);
	return code === 0 ? 'starting' : 'unavailable';
}

function get_data(args) {
	if (!request_valid(args, true)) return { error: 'invalid_argument' };
	let state = open_state(false);
	if (!state) return { error: 'inactive' };
	let control = state.guard('control');
	if (!control) return { error: 'busy', retry_ms: 500 };
	let now = now_seconds(), reply;
	if (state.read('gate')?.active !== true) reply = { error: 'inactive' };
	else if (!read_refresh(state) || !note_demand(state, args, now)) reply = { error: 'state_unavailable' };
	else {
		let status = wake(state, now);
		reply = read_frame(state, now_seconds()) ?? (status == 'unavailable' ? { error: 'collector_unavailable' } : collecting);
	}
	control.close();
	return reply;
}

function force_refresh(args) {
	if (!request_valid(args, false)) return { ok: false, error: 'invalid_argument' };
	let state = open_state(false);
	if (!state) return { ok: false, error: 'inactive' };
	let control = state.guard('control');
	if (!control) return { ok: false, error: 'busy' };
	let now = now_seconds(), status = 'state_unavailable', id;
	if (state.read('gate')?.active !== true) status = 'inactive';
	else if (read_refresh(state) && note_demand(state, {}, now)) {
		id = accept_refresh(state);
		if (id) status = wake(state, now);
	}
	control.close();
	if (id && status == 'starting') {
		// Wait for the collector to register, not for its first sample.
		let until = now_seconds() + 0.12;
		while (now_seconds() < until) {
			if (state.read('gate')?.active !== true) { status = 'inactive'; break; }
			if (ready(state)) { status = 'ready'; break; }
			sleep(10);
		}
	}
	if (id && status == 'ready') return { ok: true, refresh_id: id, message: 'cache cleared' };
	return id ? { ok: false, error: status, pending: true } : { ok: false, error: status };
}

export { get_data, force_refresh };
