#!/usr/bin/ucode
'use strict';

import * as fs from 'fs';
import { open_state } from 'luci.client_monitor.state';
import { collector_argv, process_identity } from 'luci.client_monitor.process';
import { now_seconds, read_demand, read_refresh, reconcile_refresh, publish_frame } from 'luci.client_monitor.protocol';
import { create_input } from 'luci.client_monitor.input';
import { create_topology } from 'luci.client_monitor.topology';
import { create_ap_source } from 'luci.client_monitor.ap';
import { create_accounting } from 'luci.client_monitor.nft';
import { create_collector } from 'luci.client_monitor.collector';

if (length(ARGV) != 1 || ARGV[0] !== 'run') exit(2);
let stop = false;
function request_stop() { stop = true; }
if (signal('TERM', request_stop) != request_stop || signal('INT', request_stop) != request_stop) exit(125);

let state = open_state(false);
if (!state) exit(1);
let control;
for (let i = 0; i < 8 && !stop && !control; i++) {
	control = state.guard('control');
	if (!control) sleep(20);
}
if (!control) exit(75);
let run = state.read('gate')?.active === true && state.guard('collector');
let identity = run && process_identity(int(fs.readlink('/proc/self')), collector_argv);
if (!identity || !read_refresh(state) || !state.write('collector', { ...identity, ready: true })) {
	run?.close?.();
	control.close();
	exit(1);
}
control.close();

let io = create_input({ runtime: state.runtime, ap_cache: () => state.read('ap_cache') });
function save_registry(registry) {
	let guard = state.guard('control');
	if (!guard) return false;
	let saved = !stop && state.read('gate')?.active === true && state.write('registry', registry) === true;
	guard.close();
	return saved;
}
let collector = create_collector({
	monotonic: now_seconds, wall: time, topology: create_topology(io), aps: create_ap_source(io),
	accounting: create_accounting(io), load_registry: () => state.read('registry'), save_registry
});

let began = now_seconds(), last_started = null, last_attempted = 0;
let samples = 0, burst = 0, idle_before = false, recover = true, stop_until;
while (true) {
	control = state.guard('control');
	if (!control) {
		if (stop) {
			stop_until ??= now_seconds() + 0.2;
			if (now_seconds() >= stop_until) break;
		}
		sleep(25);
		continue;
	}
	let now = now_seconds(), active = state.read('gate')?.active === true;
	let refresh = active && (recover ? reconcile_refresh(state, now) : read_refresh(state));
	let demand = active && read_demand(state, now);
	let idle = demand ? now - (demand.heartbeat ?? began) : 0;
	let pending = refresh && refresh.accepted > refresh.applied ? refresh.accepted : 0;
	if (stop || !active || !refresh || (idle >= 60 && !pending)) {
		// Hold control through retirement so a returning poll can wake a new collector.
		state.write('collector', { ...identity, ready: false });
		state.write('launch', { at: null });
		run.close();
		control.close();
		exit(0);
	}
	if (idle_before && idle <= 2) burst = 5;
	idle_before = idle > 10;
	let interval = samples < 2 || burst > 0 ? 1 : idle_before ? 10 : demand.interval;
	let due = last_started == null || now - last_started >= interval ||
		(pending > 0 && (pending !== last_attempted || now - last_started >= 0.5));
	control.close();
	if (!due) { sleep(125); continue; }

	last_started = now;
	last_attempted = pending;
	io.begin_pass?.(now + 1.6);
	let frame;
	try { frame = collector.collect(pending > 0); } catch (e) { /* keep the last good sample */ }
	recover = true;
	if (!stop && frame) {
		for (let i = 0; i < 6 && !stop; i++) {
			control = state.guard('control');
			if (control) {
				if (!stop && state.read('gate')?.active === true)
					recover = !publish_frame(state, frame, now_seconds(), pending);
				control.close();
				break;
			}
			sleep(15);
		}
	}
	samples++;
	if (burst > 0) burst--;
}
run.close();
