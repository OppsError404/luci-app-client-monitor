'use strict';

import * as fs from 'fs';

const collector_argv = ['/usr/bin/ucode', '/usr/libexec/client-monitor-collect.uc', 'run'];

function same_inode(a, b) {
	return !!(a && b && a.inode === b.inode && a.dev.major === b.dev.major && a.dev.minor === b.dev.minor);
}

function process_identity(pid, argv) {
	if (type(pid) != 'int' || pid < 1 || pid > 2147483647 || type(argv) != 'array' || !length(argv)) return null;
	let proc = '/proc/' + pid, owner = fs.stat('/proc/self'), info = fs.stat(proc);
	if (!owner || !info || info.uid !== owner.uid) return null;
	let stat = fs.readfile(proc + '/stat', 4097);
	if (type(stat) != 'string' || length(stat) > 4096) return null;
	let first = match(stat, /^([1-9][0-9]*) \([^\n]*\) ([A-Za-z]) /);
	if (!first || first[1] != '' + pid || index(['Z', 'X', 'x'], first[2]) >= 0) return null;
	// The matched prefix ends at field 3; starttime is field 22.
	let start = split(substr(stat, length(first[0])), ' ')[18];
	if (!start || !match(start, /^[1-9][0-9]*$/)) return null;
	let expected = join(chr(0), argv) + chr(0);
	let actual = fs.readfile(proc + '/cmdline', length(expected) + 1);
	if (actual !== expected || !same_inode(fs.stat(proc + '/exe'), fs.stat(argv[0])) ||
	    !same_inode(fs.stat(proc + '/root'), fs.stat('/')) || !same_inode(info, fs.stat(proc)))
		return null;
	return { pid, start, inode: info.inode, major: info.dev.major, minor: info.dev.minor };
}

function matches_identity(record, argv) {
	let live = process_identity(record?.pid, argv);
	return !!(live && live.start === record.start && live.inode === record.inode &&
		live.major === record.major && live.minor === record.minor);
}

export { collector_argv, process_identity, matches_identity };
