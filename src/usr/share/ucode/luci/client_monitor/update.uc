'use strict';

import * as fs from 'fs';
import * as ubus from 'ubus';

const upstream = 'OppsError404/luci-app-client-monitor';
const api_url = 'https://api.github.com/repos/' + upstream + '/releases/latest';
const version_file = '/usr/share/client-monitor/version';

let bus, pending, cached, checked_at;

function version_parts(version) {
	let parts = type(version) == 'string' && index(version, chr(0)) < 0 &&
		match(version, /^v?([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})(-r([0-9]{1,9}))?$/);
	return parts ? [int(parts[1]), int(parts[2]), int(parts[3]), int(parts[5] || '0')] : null;
}

function newer(latest, current) {
	for (let i = 0; i < length(latest); i++)
		if (latest[i] !== current[i]) return latest[i] > current[i];
	return false;
}

function release_result(version, current, status, response) {
	let result = { current_version: version };
	if (status || response?.code !== 0 || type(response.stdout) != 'string')
		return { ...result, error: 'Could not reach GitHub' };
	let release;
	try { release = json(response.stdout); } catch (e) {}
	let tag = release?.tag_name, latest = version_parts(tag);
	if (!latest) return { ...result, error: 'GitHub returned an unrecognized release' };
	return {
		...result,
		latest_version: replace(tag, /^v/, ''),
		has_update: newer(latest, current),
		release_url: 'https://github.com/' + upstream + '/releases/tag/' + tag
	};
}

function remember(result) {
	cached = result;
	checked_at = clock(true)[0];
	return result;
}

function update_check(args) {
	for (let key, value in args)
		if (!(key == 'force' && type(value) == 'bool') &&
		    !(key == 'ubus_rpc_session' && type(value) == 'string'))
			return { error: 'invalid_argument' };

	let version = trim(fs.readfile(version_file, 128) || '');
	let current = version_parts(version);
	if (!current) return { error: 'Installed version unavailable' };

	let checking = { current_version: version, error: 'checking' };
	if (pending) return checking;
	// Reuse one result across tabs. Coalesce immediate manual retries as well.
	let ttl = args.force ? 2 : cached?.error ? 300 : 3600;
	if (cached?.current_version === version && clock(true)[0] - checked_at < ttl)
		return cached;

	bus ??= ubus.connect(null, 16);
	// rpcd's file plugin runs the fixed command off the RPC loop, bounds the
	// captured output, and reaps the child. The worker caps total download time.
	if (bus) pending = bus.defer('file', 'exec', {
		command: '/usr/bin/ucode',
		params: ['-e', 'exit(system(ARGV, 12000));', '--',
			'/bin/uclient-fetch', '-q', '-T', '8', '-O-', api_url]
	}, function(status, reply) {
		pending = null;
		remember(release_result(version, current, status, reply));
	});
	return pending ? checking : remember({ current_version: version, error: 'Update check unavailable' });
}

export { update_check };
