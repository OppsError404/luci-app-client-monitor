'use strict';

const HOSTAPD_PREFIX = 'hostapd.';
const MAX_APS = 64;
const MAX_SSID_BYTES = 32;
const MAX_STATIONS = 4096;

function valid_iface(iface) {
	return type(iface) == 'string' && length(iface) <= 15
		&& iface != '.' && iface != '..' && index(iface, '\x00') < 0
		&& match(iface, /^[A-Za-z0-9_.-]+$/) != null;
}

function frequency(value) {
	return type(value) == 'int' && value >= 0 && value <= 100000 ? value : null;
}

function display_ssid(raw) {
	// POSIX regex stops at NUL. Scan bytes to strip C0/DEL without touching UTF-8.
	let ssid = '';
	for (let i = 0; i < length(raw); i++) {
		let byte = ord(raw, i);
		if (byte >= 32 && byte != 127)
			ssid += substr(raw, i, 1);
	}
	return ssid || 'unknown';
}

function normalize_ap(iface, raw_ssid, freq) {
	if (!valid_iface(iface) || type(raw_ssid) != 'string'
		|| length(raw_ssid) > MAX_SSID_BYTES || freq == null)
		return null;

	let ssid = display_ssid(raw_ssid);
	let band = 'unknown';
	if (freq >= 2400 && freq < 2500)
		band = '2.4_Ghz';
	else if (freq >= 5935 && freq <= 7125)
		band = '6_Ghz'; // Includes 5935 and 5955 MHz, below 6000.
	else if (freq >= 5000 && freq < 5935)
		band = '5_Ghz';

	return { iface, ssid, freq, band, key: `(${ssid}, ${band})` };
}

// [] confirms no APs. null means the scan failed or was incomplete.
function discover_aps(io) {
	let names = io.objects(HOSTAPD_PREFIX);
	if (type(names) != 'array' || length(names) > MAX_APS)
		return null;

	let aps = [], seen = {};
	for (let name in names) {
		if (type(name) != 'string')
			return null;
		if (index(name, HOSTAPD_PREFIX) != 0)
			continue;
		let iface = substr(name, length(HOSTAPD_PREFIX));
		if (!valid_iface(iface) || seen[iface])
			continue;
		seen[iface] = true;
		// The BSS can outlive its netdev during teardown.
		if (io.exists && io.exists('/sys/class/net/' + iface) === false)
			continue;

		let status = io.ubus(name, 'get_status');
		if (type(status) != 'object')
			return null;
		// hostapd also exposes wired 802.1X ports.
		if (status.driver == 'wired')
			continue;
		let ap = normalize_ap(iface, status.ssid, frequency(status.frequency) ?? frequency(status.freq));
		if (!ap)
			return null;
		push(aps, ap);
	}
	return aps;
}

function cached_topology(cache) {
	if (type(cache) != 'object' || type(cache.generation) != 'int' || cache.generation < 0
		|| type(cache.aps) != 'array' || length(cache.aps) > MAX_APS)
		return null;

	let aps = [], seen = {};
	for (let entry in cache.aps) {
		if (type(entry) != 'object')
			return null;
		let ap = normalize_ap(entry.iface, entry.ssid, frequency(entry.freq));
		if (!ap || seen[ap.iface])
			return null;
		seen[ap.iface] = true;
		push(aps, ap);
	}
	return aps;
}

function valid_counter(value) {
	// ucode's ubus binding reads hostapd u64 counters as signed.
	return type(value) == 'int' && value >= 0 && value <= 0x7fffffffffffffff;
}

function signal_percentage(signal) {
	if (type(signal) != 'int' || signal <= -100)
		return 0;
	if (signal >= -40)
		return 100;
	// Add half the divisor to match r3's rounding with integer division.
	return ((signal + 100) * 100 + 30) / 60;
}

function read_stations(io, iface) {
	if (!valid_iface(iface))
		return null;

	let clients = io.ubus(HOSTAPD_PREFIX + iface, 'get_clients')?.clients;
	if (type(clients) != 'object' || length(clients) > MAX_STATIONS)
		return null;

	let result = {};
	for (let address, client in clients) {
		if (length(address) != 17 || match(address, /^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$/) == null)
			return null;
		let mac = lc(address);
		if (result[mac] || type(client) != 'object')
			return null;

		// A driver can report the association without reporting bytes.
		let rx = null, tx = null;
		if ('bytes' in client) {
			let bytes = client.bytes;
			if (type(bytes) != 'object' || !valid_counter(bytes.rx) || !valid_counter(bytes.tx))
				return null;
			// The AP's Tx is the client's Rx.
			rx = bytes.tx;
			tx = bytes.rx;
		} else if (client.assoc !== true) {
			return null;
		}
		result[mac] = { rx, tx, signal_pct: signal_percentage(client.signal) };
	}
	return result;
}

function create_ap_source(io) {
	let confirmed = [], cache_generation = null, scanned_at = null, retry_after = 0;

	function topology(now, force) {
		let cache = io.ap_cache();
		let aps = cached_topology(cache);
		if (aps != null) {
			if (cache_generation !== cache.generation)
				confirmed = aps;
			cache_generation = cache.generation;
			scanned_at = null;
			return confirmed;
		}

		if (!force && scanned_at != null && now - scanned_at < retry_after)
			return confirmed;

		scanned_at = now;
		aps = discover_aps(io);
		// Retry incomplete scans sooner without clearing the last good result.
		retry_after = aps == null ? 5 : 30;
		if (aps != null) {
			confirmed = aps;
			cache_generation = null;
		}
		return confirmed;
	}

	return { topology, stations: (iface) => read_stations(io, iface) };
}

export { discover_aps, create_ap_source };
