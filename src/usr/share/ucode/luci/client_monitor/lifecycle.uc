'use strict';

import * as fs from 'fs';
import { open_state } from 'luci.client_monitor.state';
import { collector_argv, matches_identity } from 'luci.client_monitor.process';
import { now_seconds, read_refresh } from 'luci.client_monitor.protocol';

function take_control(state, until) {
	while (now_seconds() < until) {
		let guard = state.guard('control');
		if (guard) return guard;
		sleep(15);
	}
	return null;
}

function start_runtime() {
	let state = open_state(true);
	if (!state) return false;
	let control = take_control(state, now_seconds() + 0.25);
	if (!control) return false;
	let gate = state.read('gate'), refresh = read_refresh(state), ok = false;
	if (gate?.active === true) ok = !!refresh;
	else if (gate?.stopping !== true && (gate?.active === false || !fs.lstat(state.runtime + '/gate.json'))) {
		let collector = state.guard('collector'), ap = state.guard('ap');
		// A stop before first startup can leave a closed gate without a generation.
		let bootstrap = !fs.lstat(state.runtime + '/refresh.json') && !fs.lstat(state.runtime + '/snapshot.json');
		if (collector && ap && (refresh || (bootstrap && state.write('refresh', { accepted: 0, applied: 0 }))))
			ok = state.write('viewers', { heartbeat: null, viewers: {} }) === true &&
			     state.write('launch', { at: null }) === true && state.write('snapshot', {}) === true &&
			     state.write('gate', { active: true }) === true;
		ap?.close();
		collector?.close();
	}
	control.close();
	return ok;
}

function stop_runtime() {
	let state = open_state(false);
	if (!state) return !fs.lstat('/tmp/client-monitor-native');
	let until = now_seconds() + 3.5;
	let control = take_control(state, now_seconds() + 0.25);
	if (!control) return false;
	let instance = state.read('collector');
	let blocked = state.write('gate', { active: false, stopping: true });
	control.close();
	if (!blocked) return false;
	// Wait for locks, not PIDs. If the wait times out, keep the gate closed.
	while (now_seconds() < until) {
		control = take_control(state, until);
		if (!control) break;
		let gate = state.read('gate');
		if (gate?.stopping !== true) {
			control.close();
			return gate?.active === false;
		}
		let collector = state.guard('collector'), ap = state.guard('ap');
		let settled = collector && ap && !matches_identity(instance, collector_argv);
		let ok = settled && state.write('gate', { active: false }) === true;
		ap?.close();
		collector?.close();
		control.close();
		if (settled) return ok;
		sleep(25);
	}
	return false;
}

export { start_runtime, stop_runtime };
