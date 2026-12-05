#!/usr/bin/ucode
'use strict';

import * as fs from 'fs';
import { prepare_assets, assets_ready, remove_assets } from 'luci.client_monitor.assets';
import { start_runtime, stop_runtime } from 'luci.client_monitor.lifecycle';
import { open_state } from 'luci.client_monitor.state';
import { collector_argv, matches_identity } from 'luci.client_monitor.process';

let action = ARGV[0];
if (length(ARGV) !== 1) exit(2);
if (action === 'status') {
	let runtime = open_state(false);
	let gate = runtime?.read('gate');
	if (gate?.stopping === true) { print('stopping\n'); exit(1); }
	if (gate?.active !== true) { print('stopped\n'); exit(1); }
	let collector = matches_identity(runtime.read('collector'), collector_argv);
	print(collector ? 'active (collector running)\n' : 'active (collector idle)\n');
	exit(0);
}
if (index(['start', 'stop', 'prepare', 'remove'], action) < 0) exit(2);
let start = action === 'start';
let state = open_state(start || action === 'prepare' || action === 'remove');
if (!state) exit(action === 'stop' && !fs.lstat('/tmp/client-monitor-native') ? 0 : 1);
let guard = state.guard('service');
if (!guard) exit(75);
let ok = false;
if (action === 'prepare') {
	ok = state.read('gate')?.active !== true && prepare_assets();
} else if (action === 'remove') {
	ok = stop_runtime() && remove_assets() && state.clear();
} else if (!start) {
	// Leave the assets up so the page can report that the service stopped.
	ok = stop_runtime();
} else {
	let gate = state.read('gate');
	if (gate?.stopping !== true && (gate?.active === true ? assets_ready() : prepare_assets()) && start_runtime()) {
		ok = true;
		if (gate?.active !== true)
			system(['/bin/sh', '-c', '/usr/bin/ap_monitor manual </dev/null >/dev/null 2>&1 &'], 250);
	}
}
guard.close();
exit(ok ? 0 : 1);
