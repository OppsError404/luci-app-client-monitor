'use strict';

import * as fs from 'fs';

const relative = '/luci-static/resources/view/client_monitor';
const web = '/www' + relative;
const ram = '/tmp' + relative;
const parent = '/tmp/luci-static/resources/view';
const names = ['client_monitor.js', 'client_monitor.css'];
const marker = 'client-monitor assets 1\n';
const max_compressed = 262144;
const max_asset = 524288;

function protected_dir(st) {
	return st?.type === 'directory' && st.uid === 0 && !(st.mode & 0x12);
}

function absent(path) {
	fs.error();
	return fs.lstat(path) === null && fs.error() === 'No such file or directory';
}

function ensure_parents(create) {
	let tmp = fs.lstat('/tmp');
	if (tmp?.type !== 'directory' || tmp.uid !== 0 || ((tmp.mode & 0x12) && !tmp.perm.sticky)) return false;
	for (let path in ['/www', '/www/luci-static', '/www/luci-static/resources', '/www/luci-static/resources/view', web])
		if (!protected_dir(fs.lstat(path))) return false;
	for (let path in ['/tmp/luci-static', '/tmp/luci-static/resources', parent]) {
		if (create && absent(path)) fs.mkdir(path, 0755);
		if (!protected_dir(fs.lstat(path))) return false;
	}
	return true;
}

function regular(path, limit) {
	let st = fs.lstat(path);
	return st?.type === 'file' && st.uid === 0 && st.nlink === 1 && !(st.mode & 0x12) && st.size > 0 && st.size <= limit;
}

function link_target(path) {
	let st = fs.lstat(path);
	return st?.type === 'link' && st.uid === 0 && st.nlink === 1 ? fs.readlink(path) : null;
}

function generation(path) {
	if (type(path) !== 'string' || index(path, parent + '/.client-monitor-') !== 0 ||
	    !match(substr(path, length(parent + '/.client-monitor-')), /^[A-Za-z0-9]{6}$/) ||
	    !protected_dir(fs.lstat(path)) || !regular(path + '/.owner', 64) ||
	    fs.readfile(path + '/.owner', 65) !== marker) return false;
	let entries = fs.lsdir(path);
	if (!entries || length(entries) !== length(names) + 1) return false;
	for (let name in names)
		if (!regular(path + '/' + name, max_asset)) return false;
	return true;
}

function write_new(path, data) {
	let file = fs.open(path, 'wex', 0644);
	if (!file) return false;
	let ok = file.write(data) === length(data) && file.flush() === true;
	return file.close() === true && ok && fs.lstat(path)?.size === length(data);
}

function expand(name, directory) {
	// The shell command is safe only for names from our fixed asset list.
	let input = web + '/' + name + '.gz';
	if (!regular(input, max_compressed)) return false;
	let pipe = fs.popen('exec /bin/gunzip -c ' + input + ' 2>/dev/null', 're');
	if (!pipe) return false;
	let data = pipe.read(max_asset + 1), code = pipe.close();
	return code === 0 && type(data) === 'string' && length(data) > 0 && length(data) <= max_asset &&
		write_new(directory + '/' + name, data);
}

function clear_stage(path) {
	// Only clean up a new stage or a verified former target. Never recurse.
	for (let name in [...names, '.owner']) fs.unlink(path + '/' + name);
	fs.rmdir(path);
}

function assets_ready() {
	if (!ensure_parents(false) || !generation(link_target(ram))) return false;
	for (let name in names)
		if (link_target(web + '/' + name) !== ram + '/' + name || !fs.access(web + '/' + name, 'r')) return false;
	return true;
}

function remove_legacy_assets() {
	// r3 unpacked these two files into a directory at the native link path.
	if (!protected_dir(fs.lstat(ram))) return false;
	let entries = fs.lsdir(ram);
	if (!entries) return false;
	for (let name in entries)
		if (index(names, name) < 0 || !regular(ram + '/' + name, max_asset)) return false;
	for (let name in entries)
		if (fs.unlink(ram + '/' + name) !== true) return false;
	return fs.rmdir(ram) === true;
}

function prepare_assets() {
	if (!ensure_parents(true)) return false;
	let old = link_target(ram), legacy = protected_dir(fs.lstat(ram));
	if (old ? !generation(old) : !legacy && !absent(ram)) return false;
	for (let name in names) {
		let path = web + '/' + name;
		if (link_target(path) !== ram + '/' + name && !absent(path)) return false;
	}
	let stage = fs.mkdtemp(parent + '/.client-monitor-XXXXXX');
	if (!stage) return false;
	let ok = true, created = [], published = false;
	for (let name in names)
		if (!expand(name, stage)) { ok = false; break; }
	ok = ok && write_new(stage + '/.owner', marker) && generation(stage) && fs.chmod(stage, 0755) === true;
	if (ok) {
		for (let name in names) {
			let link = web + '/' + name, target = ram + '/' + name;
			if (link_target(link) === target) continue;
			if (fs.symlink(target, link) !== true) { ok = false; break; }
			push(created, name);
		}
	}
	let pending = stage + '.link';
	if (ok && fs.symlink(stage, pending) === true) {
		let available = old ? link_target(ram) === old : absent(ram);
		if (legacy) available = remove_legacy_assets();
		published = available && fs.rename(pending, ram) === true;
		if (!published && link_target(pending) === stage) fs.unlink(pending);
	}
	if (!published) {
		for (let name in created)
			if (link_target(web + '/' + name) === ram + '/' + name) fs.unlink(web + '/' + name);
		clear_stage(stage);
		return false;
	}
	if (!assets_ready()) return false;
	if (old && old !== stage && generation(old)) clear_stage(old);
	return true;
}

function remove_assets() {
	for (let path in ['/www', '/www/luci-static', '/www/luci-static/resources', '/www/luci-static/resources/view', web])
		if (!protected_dir(fs.lstat(path))) return false;
	let old = link_target(ram);
	if (old ? !ensure_parents(false) || !generation(old) : !absent(ram)) return false;
	for (let name in names) {
		let path = web + '/' + name;
		if (link_target(path) === ram + '/' + name && fs.unlink(path) !== true) return false;
	}
	if (!old) return true;
	if (link_target(ram) !== old || fs.unlink(ram) !== true) return false;
	clear_stage(old);
	return absent(ram) && absent(old);
}

export { prepare_assets, assets_ready, remove_assets };
