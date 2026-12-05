'use strict';

import * as fs from 'fs';

// Don't reuse the legacy runtime directory.
const runtime = '/tmp/client-monitor-native';
const limits = {
	gate: 4096, snapshot: 1048576, refresh: 4096, viewers: 32768,
	registry: 1048576, ap_cache: 65536, ap_request: 4096, collector: 8192, launch: 4096
};
const locks = { control: 'control.lock', collector: 'collector.lock', ap: 'ap.lock', service: 'service.lock' };

function root_process() {
	// Check all four UIDs: real, effective, saved and filesystem.
	let status = fs.readfile('/proc/self/status', 4096);
	return type(status) == 'string' && !!match(status, /\nUid:[ \t]+0[ \t]+0[ \t]+0[ \t]+0\n/);
}

function safe_tmp(st) {
	return st && st.type == 'directory' && st.uid === 0 &&
		(st.perm.sticky || (!st.perm.group_write && !st.perm.other_write));
}

function private_dir(st) {
	return st && st.type == 'directory' && st.uid === 0 && st.mode === 0700;
}

function same_inode(a, b) {
	return a && b && a.inode === b.inode &&
		a.dev.major === b.dev.major && a.dev.minor === b.dev.minor;
}

function lookup(allowed, key) {
	// ucode truncates object keys at NUL.
	return type(key) == 'string' && index(key, chr(0)) == -1 ? allowed[key] : null;
}

function filename(key) {
	return runtime + '/' + (key == 'ap_cache' ? 'current-aps.json' : key + '.json');
}

function private_file(st) {
	return st && st.type == 'file' && st.uid === 0 && st.nlink === 1 && st.mode === 0600;
}

function fd_stat(file) {
	let fd = file.fileno();
	return fd !== null ? fs.stat('/proc/self/fd/' + fd) : null;
}

function parse_object(raw) {
	if (index(raw, chr(0)) != -1) return null;
	let text = trim(raw, ' \t\r\n');
	if (substr(text, 0, 1) != '{' || substr(text, -1) != '}') return null;
	// json-c accepts comments. State files don't, except inside strings.
	if ((index(text, '//') != -1 || index(text, '/*') != -1) &&
		match(replace(text, /"([^"\\]|\\.)*"/g, '""'), /\/[\/*]/)) return null;
	try {
		let value = json(text);
		return type(value) == 'object' ? value : null;
	} catch (e) { return null; }
}

function read_state(valid_dir, key) {
	let limit = lookup(limits, key);
	if (!limit || !valid_dir()) return null;
	let path = filename(key), before = fs.lstat(path);
	if (!private_file(before) || before.size > limit) return null;
	let file = fs.open(path, 're');
	if (!file) return null;
	let fd = fd_stat(file), named = fs.lstat(path), raw = null;
	if (private_file(fd) && private_file(named) && same_inode(before, fd) &&
		same_inode(named, fd) && fd.size <= limit && valid_dir())
		raw = file.read(limit + 1);
	file.close();
	// A concurrent rename may leave us reading the previous, unmodified inode.
	return type(raw) == 'string' && length(raw) <= limit && length(raw) === fd.size ?
		parse_object(raw) : null;
}

function safe_destination(path) {
	// fs.error() gives strerror(), so match the ENOENT text explicitly.
	fs.error();
	let st = fs.lstat(path);
	return st ? private_file(st) : fs.error() === 'No such file or directory';
}

function write_state(valid_dir, key, value) {
	let limit = lookup(limits, key);
	if (!limit || type(value) != 'object' || !valid_dir()) return false;
	let raw;
	try { raw = sprintf('%J', value); } catch (e) { return false; }
	let size = length(raw);
	if (!size || size > limit) return false;

	let path = filename(key), temp = path + '.tmp';
	if (!safe_destination(path)) return false;
	// Callers hold control. Recover only this key's temporary file.
	let old = fs.lstat(temp);
	if (old) {
		if (!private_file(old) || old.size > limit || !valid_dir()) return false;
		let there = fs.lstat(temp);
		if (!private_file(there) || !same_inode(old, there) || fs.unlink(temp) !== true) return false;
	}

	let file = fs.open(temp, 'wex', 0600);
	if (!file) return false;
	let fd = fd_stat(file), named = fs.lstat(temp);
	let ready = private_file(fd) && private_file(named) && same_inode(fd, named) && valid_dir() &&
		file.write(raw) === size && file.flush() === true;
	// Check flush errors on tmpfs: close() ignores fclose failures.
	let closed = file.close();
	named = fs.lstat(temp);
	if (valid_dir() && private_file(named) && same_inode(fd, named)) {
		if (ready && closed === true && named.size === size && safe_destination(path) &&
			fs.rename(temp, path) === true) return true;
		fs.unlink(temp);
	}
	return false;
}

function take_guard(valid_dir, key) {
	let name = lookup(locks, key);
	if (!name || !valid_dir()) return null;
	let path = runtime + '/' + name, before = fs.lstat(path), file;
	if (!before) {
		file = fs.open(path, 'aex', 0600);
		if (!file) before = fs.lstat(path); // Another caller may have created the lock.
	}
	if (!file && private_file(before)) file = fs.open(path, 'r+e');
	if (!file) return null;
	let fd = fd_stat(file), named = fs.lstat(path);
	if (private_file(fd) && private_file(named) && same_inode(fd, named) &&
		(!before || same_inode(before, fd)) && valid_dir() && file.lock('xn') === true) {
		named = fs.lstat(path);
		if (private_file(named) && same_inode(fd, named) && valid_dir()) return file;
	}
	file.close(); // Never unlink a lock file; another process may still hold it.
	return null;
}

function open_state(create) {
	if (!root_process()) return null;
	let parent = fs.lstat('/tmp');
	if (!safe_tmp(parent)) return null;
	let dir = fs.lstat(runtime);
	if (!dir && create === true) {
		fs.mkdir(runtime, 0700);
		dir = fs.lstat(runtime);
	}
	let current = fs.lstat('/tmp');
	if (!safe_tmp(current) || !same_inode(parent, current) || !private_dir(dir)) return null;
	function valid_dir() {
		let base = fs.lstat('/tmp'), here = fs.lstat(runtime);
		return safe_tmp(base) && same_inode(parent, base) && private_dir(here) && same_inode(dir, here);
	}
	return { runtime, read: key => read_state(valid_dir, key),
		write: (key, value) => write_state(valid_dir, key, value),
		guard: key => take_guard(valid_dir, key), clear: () => {
			// Close the gate and drain writers first. Leave lock files in place.
			if (!valid_dir()) return false;
			for (let key, limit in limits) {
				for (let path in [filename(key), filename(key) + '.tmp']) {
					fs.error();
					let st = fs.lstat(path);
					if (!st && fs.error() === 'No such file or directory') continue;
					if (!private_file(st) || st.size > limit || fs.unlink(path) !== true) return false;
				}
			}
			return true;
		} };
}

export { open_state };
