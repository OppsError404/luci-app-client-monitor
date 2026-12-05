'use strict';

// Only the wire timestamp uses wall time. Rates and expiry use monotonic time.
const registry_ttl = 86400;
const bridge_idle = 180;
const max_delta_age = 5.0;

function number(value) {
	return type(value) == 'int' || type(value) == 'double';
}

function valid_bytes(value) {
	return number(value) && value >= 0 && value < 1e30;
}

function bytes(value) {
	return valid_bytes(value) ? value : 0;
}

function add(a, b) {
	// Keep the sum exact while it fits in a signed integer.
	return (b > 9223372036854775807 - a) ? a + 0.0 + b : a + b;
}

function whole(value) {
	return type(value) == 'int' || value >= 9223372036854775807 ? value : int(value);
}

function mac_ok(mac) {
	return type(mac) == 'string' && !!match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/);
}

function order(a, b) {
	return a < b ? -1 : a > b ? 1 : 0;
}

function named(value) {
	return type(value) == 'string' && length(value) > 0 && length(value) <= 253 &&
		!match(value, /[[:cntrl:]]/) && index(value, chr(0)) == -1 ? value : '';
}

function ip_address(value) {
	let address = named(value);
	return address && !match(lc(address), /^fe[89ab][0-9a-f]:/) ? address : '';
}

function router_name(value) {
	return !!match(lc(value), /tenda|tp-?link|d-?link|netgear|asus|linksys|mikrotik|ubiquiti|zte|gl[.]?inet|archer|miwifi|mi-router|aiot-router|(^|[^a-z])(router|bridge|ap)($|[^a-z])|(xiaomi|redmi|huawei).*(ax[0-9]{2}|be[0-9]{2})/);
}

function online(device) {
	return device != null && device.carrier !== false &&
		(device.oper == 'up' || device.carrier === true);
}

function raw_source(device) {
	return 'ifindex:' + (device.ifindex ?? '?');
}

function group(label) {
	return { l: label, trx: 0, ttx: 0, trxr: 0, ttxr: 0 };
}

function append_interface(bucket, name, label, kind, rx, tx, rates) {
	let frame = { n: name, l: label, os: 'up', ty: kind, rxb: whole(rx), txb: whole(tx),
		rxr: whole(rates[0]), txr: whole(rates[1]) };
	push(bucket.ifs, frame);
	bucket.trx = add(bucket.trx, frame.rxb);
	bucket.ttx = add(bucket.ttx, frame.txb);
	bucket.trxr = add(bucket.trxr, frame.rxr);
	bucket.ttxr = add(bucket.ttxr, frame.txr);
}

function identity_fields(output, identity) {
	if (identity.ip) output.ip = identity.ip;
	if (identity.hostname) output.hn = identity.hostname;
	return output;
}

function mac_list(map) {
	return sort(keys(map), order);
}

function interface_order(a, b) {
	let rank = { wan: 0, smart: 2, wifi_combined: 3, lan_port: 5, other: 6 };
	return order(rank[a.ty] ?? 7, rank[b.ty] ?? 7) || order(a.l, b.l) || order(a.n, b.n);
}

function create_collector(sources) {
	let previous = {}, next = {};
	let member_previous = {}, member_next = {};
	let downstream = {};
	let stored = sources.load_registry ? sources.load_registry() : null;
	let registry = { lan: {}, wifi: {} };
	let registry_count = { lan: 0, wifi: 0 };
	for (let kind in ['lan', 'wifi']) {
		if (type(stored?.[kind]) != 'object') continue;
		for (let mac, entry in stored[kind]) {
			if (mac_ok(mac) && type(entry) == 'object' && number(entry.seen) && entry.seen >= 0 &&
			    registry_count[kind] < 2048) {
				registry[kind][mac] = { ip: ip_address(entry.ip), hostname: named(entry.hostname),
					port: named(entry.port), seen: entry.seen };
				registry_count[kind]++;
			}
		}
	}
	let registry_dirty = false, last_save = null;

	function rate(key, source, now, rx, tx) {
		let last = previous[key];
		let elapsed = last ? now - last.at : 0;
		let valid = last && last.source == source && elapsed > 0 && elapsed <= max_delta_age &&
			rx >= last.rx && tx >= last.tx;
		next[key] = (valid && rx == last.rx && tx == last.tx) ? last :
			{ at: now, source, rx, tx };
		return valid ? [(rx - last.rx) / (elapsed + 0.0), (tx - last.tx) / (elapsed + 0.0)] : [0, 0];
	}

	function member_source(key, source, now, rx, tx) {
		let last = member_previous[key];
		let generation = last && last.source == source && rx >= last.rx && tx >= last.tx ? last.generation : now;
		member_next[key] = { source, generation, rx, tx };
		return source + '@' + generation;
	}

	function prune(now) {
		for (let kind in ['lan', 'wifi']) {
			for (let mac, entry in registry[kind]) {
				if (entry.seen > now || now - entry.seen > registry_ttl) {
					delete registry[kind][mac];
					registry_count[kind]--;
					registry_dirty = true;
				}
			}
		}
	}

	function identity(kind, mac, port, sample, now) {
		let old = registry[kind][mac];
		let leases = sample.leases;
		let ip = ip_address(leases.mac2ip[mac]) || old?.ip || ip_address(sample.neighbors[mac]);
		let hostname = named(leases.mac2name[mac]) || named(leases.ip2name[ip]) || old?.hostname || '';
		let entry = { ip, hostname, port, seen: now };
		if (!old || old.ip != ip || old.hostname != hostname || old.port != port)
			registry_dirty = true;
		if (old || registry_count[kind] < 2048) {
			registry[kind][mac] = entry;
			if (!old) registry_count[kind]++;
		}
		return entry;
	}

	function wired(groups, sample, aps, now, force) {
		let members = {}, locations = {}, lan_set = {};
		for (let port in sample.ports) {
			if (!aps[port]) {
				members[port] = {};
				lan_set[port] = true;
			}
		}
		for (let entry in sample.fdb) {
			if (!members[entry.dev] || !mac_ok(entry.mac) || sample.local_macs[entry.mac] || locations[entry.mac])
				continue;
			members[entry.dev][entry.mac] = true;
			locations[entry.mac] = entry.dev;
		}
		// FDB entries can age out while clients are still connected. Prefer fresh entries.
		for (let port, last in downstream) {
			if (!members[port] || length(keys(members[port])) || !online(sample.ifaces[port]) ||
			    now - last.at > bridge_idle)
				continue;
			for (let mac in last.macs) {
				if (!locations[mac]) members[port][mac] = true;
			}
		}
		let wanted = {}, ports = [];
		for (let port in sort(keys(members), order)) {
			let device = sample.ifaces[port];
			let up = online(device);
			let macs = mac_list(members[port]);
			if (length(macs) <= 1)
				delete downstream[port];
			else if (locations[macs[0]] == port)
				downstream[port] = { at: now, macs };
			if (!up && !length(macs)) continue;
			let ids = {}, primary = macs[0] ?? '', ap = null;
			for (let mac in macs) {
				ids[mac] = identity('lan', mac, port, sample, now);
				if (length(macs) > 1 && !ap &&
				    (sample.gateways[ids[mac].ip] || router_name(ids[mac].hostname)))
					ap = mac;
			}
			primary = ap || primary;
			let id = ids[primary];
			let label = sample.port_alias[port] || port;
			let row = { p: port, pl: label, hn: id?.hostname || label, ip: id?.ip || '',
				m: primary, mc: length(macs), dh: [], rrx: 0, rtx: 0, cs: 'down' };
			if (ap) {
				row.bam = ap;
				if (id.ip) row.bridge_ap_ip = id.ip;
			}
			if (length(macs) > 1) push(row.dh, 'bridge');
			if (id?.ip && sample.gateways[id.ip]) push(row.dh, 'gateway');
			if (!primary && device?.speed > 0 && device.speed <= 10) push(row.dh, 'eth_issue');
			// Match r3: count only eligible sub-clients, even on a down port.
			let eligible = [];
			for (let mac in macs) {
				let sub = ids[mac];
				if (mac == primary || (sub.ip && (sub.ip == row.ip || sample.gateways[sub.ip]))) continue;
				push(eligible, { mac, id: sub });
				wanted[mac] = true;
			}
			push(ports, { row, eligible, up });
		}
		for (let port in downstream)
			if (!members[port]) delete downstream[port];

		let counters = sources.accounting.sample(now, wanted, force) ?? {};
		let rx_sum = 0, tx_sum = 0, signature = [], known_clients = false;
		for (let view in ports) {
			let row = view.row, port = row.p, up = view.up;
			if (row.mc > 1) {
				let subs = [], bridge_clients = [], brx = 0, btx = 0, rules = [];
				for (let sub in view.eligible) {
					let mac = sub.mac, id = sub.id, entry = counters[mac];
					let rx = bytes(entry?.rx), tx = bytes(entry?.tx);
					push(subs, { m: mac, ip: id.ip, hn: id.hostname, rrx: rx, rtx: tx });
					push(bridge_clients, identity_fields({ m: mac, rrx: rx, rtx: tx }, id));
					brx = add(brx, rx);
					btx = add(btx, tx);
					if (entry) {
						let source = (up ? 'up:' : 'down:') + (entry.source ?? '');
						push(rules, mac + '=' + member_source('nft:' + port + ':' + mac, source, now, rx, tx));
					}
				}
				if (length(subs)) row.sc = subs;
				// Use per-MAC totals only if every sub-client has counters.
				if (length(rules) && length(rules) == length(subs)) {
					row.rrx = brx;
					row.rtx = btx;
					// Use the exact membership so different sets don't share a baseline.
					row.cs = sprintf('nft:%d:%s', row.mc, join('.', rules));
				}
				push(groups.bridge.c, { k: sprintf('Bridge AP (%s)', row.pl), p: port, c: bridge_clients,
					tot: { rrx: brx, rtx: btx } });
				groups.bridge.trx = add(groups.bridge.trx, brx);
				groups.bridge.ttx = add(groups.bridge.ttx, btx);
			}
			let source = row.cs;
			if (row.cs == 'down' && up) {
				let device = sample.ifaces[port];
				// Port Tx is client Rx.
				row.rrx = bytes(device.tx);
				row.rtx = bytes(device.rx);
				row.cs = 'phys';
				// A port reset can be hidden by growth on a different port.
				source = member_source('phys:' + port, raw_source(device), now, row.rrx, row.rtx);
			}
			push(groups.lan.pts, row);
			push(signature, port + '=' + source);
			known_clients ||= row.mc > 0;
			rx_sum = add(rx_sum, row.rrx);
			tx_sum = add(tx_sum, row.rtx);
		}
		if (known_clients) {
			let rates = rate('lan', join(',', signature), now, rx_sum, tx_sum);
			append_interface(groups.lan, '__lan_combined__', 'LAN Ports (combined)', 'lan_port', rx_sum, tx_sum, rates);
		}
		return { lan_set, totals: { rrx: rx_sum, rtx: tx_sum } };
	}

	function wireless(group, sample, aps, now) {
		let buckets = {}, essids = {}, claimed = {};
		let total_rx = 0, total_tx = 0, wire_rx = 0, wire_tx = 0, composition = [];
		for (let ap in aps) {
			let device = sample.ifaces[ap.iface];
			let up = online(device);
			let stations = up ? sources.aps.stations(ap.iface) : null;
			let bucket = buckets[ap.key];
			if (up && !bucket) {
				bucket = { k: ap.key, e: ap.ssid + ', ' + ap.band, c: [], tot: { rrx: 0, rtx: 0 } };
				buckets[ap.key] = bucket;
			}
			let rx = 0, tx = 0, signature = [];
			let complete = type(stations) == 'object', observed = false;
			if (complete) {
				for (let mac in mac_list(stations)) {
					if (!mac_ok(mac) || claimed[mac]) continue;
					let entry = stations[mac];
					if (type(entry) != 'object') {
						complete = false;
						continue;
					}
					claimed[mac] = true;
					observed = true;
					let id = identity('wifi', mac, ap.iface, sample, now);
					let client = identity_fields({ m: mac, sp: entry.signal_pct }, id);
					let rrx = entry.rx, rtx = entry.tx;
					if (valid_bytes(rrx) && valid_bytes(rtx)) {
						client.rrx = rrx;
						client.rtx = rtx;
						push(signature, mac + '=' + member_source('wifi:' + ap.iface + ':' + mac, 'station', now, rrx, rtx));
						rx = add(rx, rrx);
						tx = add(tx, rtx);
					} else {
						// Omit unknown bytes so the graph doesn't treat them as zero.
						complete = false;
					}
					push(bucket.c, client);
				}
			}
			let source = 'down';
			if (complete) {
				source = join('.', signature);
			} else if (up) {
				// Use the whole AP's counters instead of a partial station sum.
				rx = bytes(device.tx);
				tx = bytes(device.rx);
				source = 'phys:' + member_source('phys:' + ap.iface, raw_source(device), now, rx, tx);
			}
			// AP panel totals need a station reply; interface totals don't.
			if (complete || observed) {
				bucket.tot.rrx = add(bucket.tot.rrx, rx);
				bucket.tot.rtx = add(bucket.tot.rtx, tx);
				wire_rx = add(wire_rx, rx);
				wire_tx = add(wire_tx, tx);
			}
			source = ap.iface + '=' + source;
			let totals = essids[ap.ssid] ?? { rx: 0, tx: 0, count: 0, active: 0, source: [] };
			totals.rx = add(totals.rx, rx);
			totals.tx = add(totals.tx, tx);
			totals.count++;
			if (observed) totals.active++;
			push(totals.source, source);
			essids[ap.ssid] = totals;
			push(composition, source);
			total_rx = add(total_rx, rx);
			total_tx = add(total_tx, tx);
		}
		for (let key in sort(keys(buckets), order)) {
			let bucket = buckets[key];
			sort(bucket.c, (a, b) => order(a.m, b.m));
			push(group.ap, bucket);
		}
		for (let ssid, totals in essids) {
			if (totals.count > 1 && totals.active * 3 >= totals.count * 2) {
				let rates = rate('smart:' + ssid, join(',', totals.source), now, totals.rx, totals.tx);
				append_interface(group, '__smart_' + ssid + '__', ssid + ' (smart)', 'smart', totals.rx, totals.tx, rates);
			}
		}
		if (total_rx > 0 || total_tx > 0) {
			let rates = rate('wifi', join(',', composition), now, total_rx, total_tx);
			append_interface(group, '__wifi_combined__', 'Wireless (combined)', 'wifi_combined', total_rx, total_tx, rates);
		}
		sort(group.ifs, interface_order);
		return { rrx: wire_rx, rtx: wire_tx };
	}

	function collect(force) {
		let now = sources.monotonic();
		let ts = sources.wall();
		if (force) {
			previous = {};
			member_previous = {};
			downstream = {};
			registry = { lan: {}, wifi: {} };
			registry_count = { lan: 0, wifi: 0 };
			registry_dirty = true;
		}
		next = {};
		member_next = {};
		prune(now);
		let sample = sources.topology.sample(now, force);
		let aps = sort(sources.aps.topology(now, force) ?? [], (a, b) => order(a.iface, b.iface));
		let hosts = {}, bridges = {};
		for (let ap in aps) hosts[ap.iface] = true;
		for (let bridge in sample.bridges) bridges[bridge] = true;
		let groups = { wan: group('WAN Interfaces'), lan: group('LAN'),
			wireless: group('Wireless'), bridge: group('Bridge APs'), other: group('Other Interfaces') };
		groups.wan.ifs = [];
		groups.lan.ifs = [];
		groups.lan.pts = [];
		groups.wireless.ifs = [];
		groups.wireless.ap = [];
		groups.bridge.c = [];
		groups.other.ifs = [];
		let lan = wired(groups, sample, hosts, now, force);
		let wifi = wireless(groups.wireless, sample, aps, now);
		for (let iface, device in sample.ifaces) {
			if (!online(device) || hosts[iface]) continue;
			let kind = sample.wan[iface] ? 'wan' : 'other';
			if (kind == 'other' && (lan.lan_set[iface] || (bridges[iface] && !sample.vpn[iface]) ||
			    match(iface, /^(dummy|veth|docker|virbr|ifb|teql|sit[0-9]|gre[0-9]|ip6tnl)/) && !sample.vpn[iface]))
				continue;
			let role = sample.wan[iface] || sample.vpn[iface];
			let label = role ? sprintf('%s (%s)', role, iface) : iface;
			let rx = bytes(device.rx), tx = bytes(device.tx);
			append_interface(groups[kind], iface, label, kind, rx, tx,
				rate('if:' + iface, kind + ':' + raw_source(device), now, rx, tx));
		}
		for (let kind in ['wan', 'other']) sort(groups[kind].ifs, interface_order);
		if (sources.save_registry && (registry_dirty || last_save == null || now - last_save >= 60)) {
			if (sources.save_registry(registry)) {
				registry_dirty = false;
				last_save = now;
			}
		}
		previous = next;
		member_previous = member_next;
		return { _version: '3.0', _format: 'short_keys', _ts: int(ts),
			_runtime_s: (sources.monotonic() - now), groups, totals: { lan: lan.totals, wireless: wifi } };
	}

	return { collect };
}

export { create_collector };
