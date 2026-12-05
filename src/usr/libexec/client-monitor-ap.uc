#!/usr/bin/ucode
'use strict';

import * as fs from 'fs';
import { run_ap } from 'luci.client_monitor.ap_publish';
import { create_input, execute_read } from 'luci.client_monitor.input';
import { open_state } from 'luci.client_monitor.state';

const CACHE = '/tmp/client-monitor-native/current-aps.json';
const USAGE = 'Usage: ap_monitor hotplug <action> <interface>\n' +
	'       ap_monitor manual|discover|test\n';
const io = create_input({});
// libubus lookups can hang. Time out discovery in a child; keep the locks here.
const PROBE = `
	import { discover_aps } from 'luci.client_monitor.ap';
	import { create_input } from 'luci.client_monitor.input';
	let io = create_input({});
	if (length(ARGV)) {
		let name = 'hostapd.' + ARGV[0], names = io.objects('hostapd.');
		printf('%J', names && index(names, name) >= 0 ? io.ubus(name, 'get_status')?.driver !== 'wired' : null);
	} else {
		printf('%J', discover_aps(io));
	}
`;

function router_probe(iface) {
	let executable = fs.readlink('/proc/self/exe');
	if (!executable) return null;
	let args = [executable, '-S', '-e', PROBE, '--'];
	if (iface != null) push(args, iface);
	let result = execute_read(args, 2400, 65536);
	if (result.code !== 0 || result.stdout == null) return null;
	try { return json(result.stdout); } catch (e) { return null; }
}

function wireless(iface) {
	let path = '/sys/class/net/' + iface;
	if (!io.exists(path)) return false;
	if (io.exists(path + '/wireless') || io.exists(path + '/phy80211')) return true;
	let kind = trim(io.read(path + '/type', 16) ?? '');
	if (kind === '801' || kind === '803') return true;

	let hostapd = router_probe(iface);
	if (hostapd === true || hostapd === false) return hostapd;

	return substr(iface, 0, 1) !== '-' && io.command(['iw', 'dev', iface, 'info'], 750, 8192).code === 0;
}

function scan(generation, state) {
	return state.read('gate')?.active === true ? router_probe(null) : null;
}

let result = run_ap(ARGV, { open_state, wireless, scan });
let hotplug = ARGV[0] === 'hotplug';
switch (result.status) {
case 'test':
	print('Client Monitor - AP discovery\nAP list file: ', CACHE, '\n\n', USAGE);
	exit(0);
case 'published':
	if (!hotplug) printf('AP list written to %s\n', CACHE);
	exit(0);
case 'ignored':
	exit(0);
case 'queued':
	if (hotplug) exit(0);
	warn('AP refresh requested; the AP publisher is busy.\n');
	exit(75);
case 'busy':
	warn('AP publisher busy; retry discovery.\n');
	exit(75);
case 'inactive':
	warn('AP discovery inactive: no active Client Monitor runtime.\n');
	exit(69);
case 'usage':
	warn(USAGE);
	exit(2);
case 'scan-failed':
	warn('AP discovery failed or incomplete; AP cache unchanged.\n');
	exit(1);
default:
	warn('AP state write or validation failed; AP cache unchanged.\n');
	exit(1);
}
