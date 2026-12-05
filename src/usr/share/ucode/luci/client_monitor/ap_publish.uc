'use strict';

const MAX_GENERATION = 0xffffffffffffffff;
const MAX_SCANS = 3;
const HANDOFF_WAIT_MS = 3200; // Let one full scan finish.
const ADD_ACTIONS = ['add', 'ifup'];
const TEARDOWN_ACTIONS = ['remove', 'unregister', 'down', 'ifdown', 'link'];

function active(state) {
	return state.read('gate')?.active === true;
}

function generation_of(record) {
	let generation = record?.generation;
	return type(generation) == 'int' && generation >= 0 ? generation : 0;
}

function control_guard(state) {
	// Retry briefly so a busy control lock doesn't drop an AP event.
	for (let delay in [0, 5, 10, 20, 40]) {
		if (delay) sleep(delay);
		let guard = state.guard('control');
		if (guard) return guard;
	}
	return null;
}

function drain(state, scan, ap, generation) {
	for (let pass = 1; ; pass++) {
		let aps;
		try { aps = scan(generation); } catch (e) { /* incomplete discovery */ }
		let control = control_guard(state);
		if (!control) {
			// Leave the request pending for the next owner.
			ap.close();
			return { status: 'busy', generation };
		}
		let status = 'inactive';
		if (active(state)) {
			let latest = generation_of(state.read('ap_request'));
			if (latest > generation) {
				generation = latest;
				if (pass < MAX_SCANS) {
					// Mark the last pass so the first new event can take over.
					if (pass + 1 < MAX_SCANS || state.write('ap_request', { generation, last_pass: true }) === true) {
						control.close();
						continue;
					}
					status = 'state-error';
				} else {
					// The successor (or next entrant if it exits) handles the request.
					status = 'busy';
				}
			} else if (latest != generation) {
				status = 'state-error';
			} else if (type(aps) != 'array') {
				status = 'scan-failed';
			} else {
				status = state.write('ap_cache', { generation, aps }) === true ? 'published' : 'state-error';
			}
		}
		// Release ap under control so a new request can't be left queued at exit.
		ap.close();
		control.close();
		return { status, generation };
	}
}

function publish_ap(state, scan) {
	let control = control_guard(state);
	if (!control) return { status: 'busy' };
	if (!active(state)) {
		control.close();
		return { status: 'inactive' };
	}

	let request = state.read('ap_request');
	let requested = generation_of(request), published = generation_of(state.read('ap_cache'));
	let last = max(requested, published);
	if (last == MAX_GENERATION) {
		control.close();
		return { status: 'state-error' };
	}
	let generation = last + 1;
	let ap = state.guard('ap');
	if (!ap && requested <= published) {
		// A live owner leaves a pending request. Without one, the lock may be unusable.
		control.close();
		return { status: 'busy' };
	}
	let pending = { generation }, handoff = false;
	if (!ap && request?.last_pass === true) {
		let token = generation_of({ generation: request.successor });
		handoff = token == 0 || token > requested;
		pending = { generation, last_pass: true, successor: handoff ? generation : token };
	}
	if (state.write('ap_request', pending) !== true) {
		ap?.close();
		control.close();
		return { status: 'state-error' };
	}
	control.close();
	if (ap) return drain(state, scan, ap, generation);
	return { status: handoff ? 'handoff' : 'queued', generation };
}

function now_ms() {
	let t = clock(true);
	return t[0] * 1000 + t[1] / 1000000;
}

function finish_handoff(state, scan, token) {
	let until = now_ms() + HANDOFF_WAIT_MS;
	while (now_ms() < until) {
		let control = state.guard('control');
		if (control) {
			if (!active(state)) {
				control.close();
				return { status: 'inactive' };
			}
			let request = state.read('ap_request');
			let generation = generation_of(request);
			if (request?.successor !== token) {
				let published = generation_of(state.read('ap_cache'));
				control.close();
				// Another publisher can take over the pending request first.
				return { status: published >= token ? 'published' : generation > token ? 'queued' : 'state-error',
					generation: token };
			}
			let ap = state.guard('ap');
			if (ap) {
				if (state.write('ap_request', { generation }) !== true) {
					ap.close();
					control.close();
					return { status: 'state-error' };
				}
				control.close();
				return drain(state, scan, ap, generation);
			}
			control.close();
		}
		sleep(25);
	}
	return { status: 'busy', generation: token };
}

function run_ap(args, deps) {
	let mode = args[0], add = false;
	if (length(args) == 1 && mode === 'test')
		return { status: 'test' };
	if (mode === 'hotplug' && length(args) == 3) {
		let action = args[1], iface = args[2];
		add = index(ADD_ACTIONS, action) >= 0;
		if ((!add && index(TEARDOWN_ACTIONS, action) < 0) || type(iface) != 'string' ||
		    length(iface) > 15 || iface === '.' || iface === '..' || index(iface, chr(0)) >= 0 ||
		    !match(iface, /^[A-Za-z0-9_.-]+$/))
			return { status: 'usage' };
	} else if (length(args) != 1 || (mode !== 'manual' && mode !== 'discover')) {
		return { status: 'usage' };
	}

	let state = deps.open_state(false);
	if (!state || !active(state)) return { status: 'inactive' };
	// Probe outside control. On teardown the netdev may already be gone.
	if (add && deps.wireless(args[2]) !== true) return { status: 'ignored' };
	let scan = generation => deps.scan(generation, state);
	let result = publish_ap(state, scan);
	return result.status == 'handoff' ? finish_handoff(state, scan, result.generation) : result;
}

export { publish_ap, run_ap };