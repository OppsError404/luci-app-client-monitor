'use strict';

import * as fs from 'fs';
import * as ubus from 'ubus';
import * as uci from 'uci';

const max_input = 1048576;
const ubus_timeout_ms = 1000;
// ubus name lookup has no timeout. Bound each read in its own child so a
// stalled provider doesn't cost us earlier replies.
const ubus_probe = `
	import * as ubus from 'ubus';
	let conn = ubus.connect(null, 1);
	if (!conn) exit(1);
	let data;
	if (ARGV[0] === 'list') {
		let names = conn.list(), prefix = ARGV[1];
		if (conn.error(true) || type(names) != 'array' || length(names) > 4096) exit(1);
		data = filter(names, name => type(name) == 'string' && index(name, prefix) == 0);
	} else if (ARGV[0] === 'call') {
		data = conn.call(ARGV[1], ARGV[2], {});
		if (conn.error(true) || type(data) != 'object') exit(1);
	} else exit(1);
	let output = sprintf('%J', data);
	if (length(output) > ${max_input}) exit(1);
	print(output);
`;
const programs = {
	bridge: ['/usr/sbin/bridge', '/sbin/bridge', '/bin/bridge'],
	ip: ['/usr/sbin/ip', '/sbin/ip', '/bin/ip'],
	iw: ['/usr/sbin/iw', '/sbin/iw'],
	nft: ['/usr/sbin/nft', '/sbin/nft']
};

function monotonic() {
	let t = clock(true);
	return t[0] + t[1] / 1000000000.0;
}

function wait_ms(timeout, deadline) {
	if (deadline == null) return timeout;
	let left = (deadline - monotonic()) * 1000.0;
	// system(..., 0) has no timeout. Skip the launch with under 1 ms left.
	return left >= 1 ? int(min(timeout, left)) : 0;
}

function read_bounded(path, limit) {
	if (type(path) != 'string' || type(limit) != 'int' || limit <= 0 || limit > max_input)
		return null;
	let data = fs.readfile(path, limit + 1);
	return type(data) == 'string' && length(data) <= limit ? data : null;
}

function open_lease(path, limit) {
	if (type(path) != 'string' || substr(path, 0, 1) != '/' || index(path, chr(0)) != -1 ||
	    type(limit) != 'int' || limit <= 0 || limit > max_input)
		return null;
	let st = fs.lstat(path), self = fs.stat('/proc/self');
	// OpenWrt dnsmasq runs as UID 453 but can write leases before dropping root.
	if (!st || !self || st.type != 'file' || st.nlink != 1 || (st.mode & 0x12) ||
	    st.size > limit || (st.uid != 0 && st.uid != 453 && st.uid != self.uid))
		return null;
	let file = fs.open(path, 're');
	if (!file) return null;
	let fd = fs.stat('/proc/self/fd/' + file.fileno());
	let result = null;
	if (fd && fd.inode == st.inode && fd.dev.major == st.dev.major && fd.dev.minor == st.dev.minor &&
	    fd.uid == st.uid && fd.type == 'file' && fd.nlink == 1 && !(fd.mode & 0x12)) {
		let data = file.read(limit + 1);
		if (type(data) == 'string' && length(data) <= limit) result = data;
	}
	file.close();
	return result;
}

function execute_read(argv, timeout, limit, deadline) {
	if (type(argv) != 'array' || !length(argv) || length(argv) > 32 ||
	    type(timeout) != 'int' || timeout < 1 || timeout > 5000 ||
	    type(limit) != 'int' || limit < 1 || limit > max_input)
		return { code: -1, stdout: null };
	for (let item in argv)
		if (type(item) != 'string' || length(item) > 4096 || index(item, chr(0)) != -1)
			return { code: -1, stdout: null };
	if (!wait_ms(timeout, deadline)) return { code: -1, stdout: null };
	// mkstemp unlinks the file. Use exec so system() can time out the tool itself.
	let file = fs.mkstemp('/tmp/cm-capture-XXXXXX');
	if (!file) return { code: -1, stdout: null };
	let command = ['/bin/sh', '-c', 'out=$1; shift; exec "$@" > "$out" 2>/dev/null',
		'cm-capture', '/proc/self/fd/' + file.fileno()];
	for (let arg in argv) push(command, arg);
	let wait = wait_ms(timeout, deadline);
	if (!wait) {
		file.close();
		return { code: -1, stdout: null };
	}
	let code = -1;
	try { code = system(command, wait) ?? -1; } catch (e) { /* unavailable */ }
	let output = null;
	if (file.seek(0)) {
		let captured = file.read(limit + 1);
		if (type(captured) == 'string' && length(captured) <= limit) output = captured;
	}
	file.close();
	return { code, stdout: output };
}

function installed_tool(name) {
	for (let path in programs[name] ?? []) {
		if (fs.access(path, 'x')) return path;
	}
	return null;
}

function allowed_call(object, method) {
	if (type(object) != 'string' || index(object, chr(0)) != -1) return false;
	if (object === 'network.interface') return method === 'dump';
	if (object === 'network') return method === 'interface_dump';
	if (method === 'status') return !!match(object, /^network\.interface\.[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$/);
	return (method === 'get_status' || method === 'get_clients') && !!match(object, /^hostapd\.[A-Za-z0-9_.-]{1,15}$/);
}

function create_input(options) {
	let bus, executable, deadline = null;

	function begin_pass(until) {
		// Absolute monotonic seconds; only external calls use this budget.
		// An expired pass must not fall back to direct ubus calls.
		deadline = (type(until) == 'int' || type(until) == 'double') && until - until == 0 ? until : 0;
	}

	function bounded_ubus(args) {
		if (!wait_ms(ubus_timeout_ms, deadline)) return null;
		executable ??= fs.readlink('/proc/self/exe');
		if (!executable) return null;
		let result = execute_read([executable, '-S', '-e', ubus_probe, '--', ...args], ubus_timeout_ms, max_input, deadline);
		if (result.code !== 0 || result.stdout == null) return null;
		try { return json(result.stdout); } catch (e) { return null; }
	}

	function get_bus() {
		if (!bus) bus = ubus.connect(null, 1);
		return bus;
	}

	function objects(prefix) {
		if (prefix !== 'hostapd.' && prefix !== 'network.interface.') return null;
		if (deadline != null) return bounded_ubus(['list', prefix]);
		let conn = get_bus();
		if (!conn) return null;
		let names = conn.list();
		if (conn.error(true) || type(names) != 'array' || length(names) > 4096) return null;
		return filter(names, name => type(name) == 'string' && index(name, prefix) == 0);
	}

	function call(object, method) {
		if (!allowed_call(object, method)) return null;
		if (deadline != null) return bounded_ubus(['call', object, method]);
		let conn = get_bus();
		if (!conn) return null;
		let result = conn.call(object, method, {});
		if (conn.error(true) || type(result) != 'object') return null;
		return result;
	}

	function config(name) {
		if (name != 'network' && name != 'dhcp' && name != 'wireless' && name != 'firewall') return null;
		let cursor = uci.cursor();
		if (!cursor) return null;
		let result = [];
		cursor.foreach(name, name == 'firewall' ? 'zone' : null, row => {
			if (length(result) >= 1024) return false;
			push(result, row);
		});
		return result;
	}

	function command(argv, timeout, limit) {
		if (!wait_ms(1, deadline) || type(argv) != 'array' || type(argv[0]) != 'string')
			return { code: -1, stdout: null };
		let path = installed_tool(replace(argv[0], /^.*\//, ''));
		if (!path) return { code: -1, stdout: null };
		let args = [path];
		for (let i = 1; i < length(argv); i++) push(args, argv[i]);
		return execute_read(args, timeout, limit, deadline);
	}

	function nft_batch(content) {
		// The collector verifies table ownership under lock before calling this.
		if (!wait_ms(1, deadline)) return false;
		let tool = installed_tool('nft');
		if (!tool || !options.runtime || type(content) != 'string' ||
		    !length(content) || length(content) > 131072)
			return false;
		let file = fs.mkstemp(options.runtime + '/nft-XXXXXX');
		if (!file) return false;
		let done = false;
		if (file.write(content) == length(content) && file.flush()) {
			let input = '/proc/self/fd/' + file.fileno();
			let check = execute_read([tool, '-c', '-f', input], 2000, 8192, deadline);
			if (check.code === 0 && check.stdout !== null) {
				// Check and apply share one deadline.
				let apply = execute_read([tool, '-f', input], 2000, 8192, deadline);
				done = apply.code === 0 && apply.stdout !== null;
			}
		}
		file.close();
		return done;
	}

	return {
		begin_pass,
		read: read_bounded, lease: open_lease,
		exists: path => !!fs.access(path), link: fs.readlink,
		list: path => { let names = fs.lsdir(path); return names && length(names) <= 4096 ? names : null; },
		config, objects, ubus: call, command, nft_batch,
		ap_cache: options.ap_cache ?? (() => null)
	};
}

export { create_input, read_bounded, execute_read, monotonic };
