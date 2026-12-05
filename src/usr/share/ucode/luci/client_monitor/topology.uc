'use strict';

const sys_net = '/sys/class/net';
const text_limit = 262144;
const fdb_limit = 1048576;
const netifd_prefix = 'network.interface.';

function array(value) {
	return type(value) == 'array' ? value : [];
}

function clean(value) {
	return type(value) == 'string' && index(value, '\x00') < 0;
}

function dev_name(value) {
	return clean(value) && length(value) <= 15 && value != '.' && value != '..' &&
		value != 'lo' && !!match(value, /^[A-Za-z0-9_.-]+$/);
}

function logical_name(value) {
	return clean(value) && length(value) <= 64 && !!match(value, /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/);
}

function mac_address(value) {
	if (!clean(value) || !match(value, /^[[:xdigit:]]{2}(:[[:xdigit:]]{2}){5}$/)) return null;
	if ((int(substr(value, 0, 2), 16) & 1) || value == '00:00:00:00:00:00') return null;
	return lc(value);
}

function address(value) {
	let addr = clean(value) && iptoarr(value);
	if (!addr) return null;
	if (length(addr) == 4 && addr[0] >= 224 || length(addr) == 16 && addr[0] == 255) return null;
	let ip = arrtoip(addr);
	return ip == '0.0.0.0' || ip == '::' ? null : ip;
}

function decimal(raw) {
	if (!match(raw || '', /^[0-9]+$/)) return null;
	if (length(raw) > 1 && substr(raw, 0, 1) == '0') raw = replace(raw, /^0+/, '') || '0';
	// int() is signed. json() keeps uint64 but clamps overflow, so check first.
	if (length(raw) > 20 || length(raw) == 20 && raw > '18446744073709551615') return null;
	return length(raw) >= 19 ? json(raw) : int(raw, 10);
}

function hex(raw, cap) {
	return length(raw) <= cap && match(raw || '', /^[[:xdigit:]]+$/) ? int(raw, 16) : null;
}

function attr_hex(raw) {
	return hex(match(raw, /^0[xX]/) ? substr(raw, 2) : raw, 8);
}

function fields(line) {
	return split(trim(line), /[[:space:]]+/);
}

function options(value) {
	if (clean(value)) return split(trim(value), /[,[:space:]]+/);
	return array(value);
}

function read_text(io, path, limit) {
	let raw = io.read(path, limit);
	return clean(raw) && length(raw) <= limit ? raw : '';
}

function attr(io, dev, name) {
	return trim(read_text(io, sys_net + '/' + dev + '/' + name, 128));
}

function command_text(io, argv, limit) {
	let result = io.command(argv, 500, limit);
	return result?.code === 0 && clean(result.stdout) && length(result.stdout) <= limit ? result.stdout : '';
}

function interface_names(io) {
	let known = {}, proc = {};
	for (let dev in array(io.list(sys_net))) if (dev_name(dev)) known[dev] = true;
	for (let line in split(read_text(io, '/proc/net/dev', text_limit), '\n')) {
		let m = match(line, /^[[:space:]]*([^:[:space:]]+):[[:space:]]*(.*)$/);
		if (!m || !dev_name(m[1])) continue;
		let f = fields(m[2]);
		if (length(f) != 16 || !match(m[2], /^[0-9]+([[:space:]]+[0-9]+){15}[[:space:]]*$/)) continue;
		let rx = decimal(f[0]), tx = decimal(f[8]);
		if (rx == null || tx == null) continue;
		known[m[1]] = true;
		proc[m[1]] = { rx, tx };
	}
	return { known, proc };
}

function read_ifaces(io, known, proc, local_macs) {
	let ifaces = {};
	for (let dev in sort(keys(known))) {
		let raw_carrier = attr(io, dev, 'carrier');
		let carrier = raw_carrier == '1' ? true : raw_carrier == '0' ? false : null;
		let oper = attr(io, dev, 'operstate');
		if (!match(oper, /^(up|down|unknown|notpresent|lowerlayerdown|dormant|testing)$/)) oper = 'unknown';
		if (carrier === false) {
			// netifd's force_link can say up with no carrier.
			oper = 'down';
		} else if (oper == 'unknown') {
			let flags = attr_hex(attr(io, dev, 'flags'));
			if (flags != null) oper = (flags & 1) && !match(dev, /^ifb/) ? 'up' : 'down';
			else if (carrier === true) oper = 'up';
		}
		let speed = decimal(attr(io, dev, 'speed'));
		let mac = mac_address(attr(io, dev, 'address'));
		if (mac) local_macs[mac] = true;
		// Rx and Tx are from the router's side of the link.
		ifaces[dev] = {
			rx: proc[dev]?.rx ?? decimal(attr(io, dev, 'statistics/rx_bytes')) ?? 0,
			tx: proc[dev]?.tx ?? decimal(attr(io, dev, 'statistics/tx_bytes')) ?? 0,
			oper, carrier, speed: speed > 0 && speed < 4294967295 ? speed : null,
		};
		// Names can be reused. Take ifindex only from the current sysfs entry.
		let ifindex = decimal(attr(io, dev, 'ifindex'));
		if (ifindex > 0 && ifindex <= 2147483647) ifaces[dev].ifindex = ifindex;
	}
	return ifaces;
}

function attach(layout, bridge, dev) {
	if (!dev_name(dev) || dev == bridge || (layout.master[dev] && layout.master[dev] != bridge)) return;
	layout.master[dev] = bridge;
	layout.bridges[bridge].members[dev] = true;
}

function bridge_layout(io, known, network, statuses) {
	let layout = { bridges: {}, master: {} }, configured = {};
	for (let s in network) {
		if (s?.['.type'] == 'device' && s.type == 'bridge' && dev_name(s.name)) {
			configured[s.name] = options(s.ports);
		} else if (s?.['.type'] == 'interface' && s.type == 'bridge' && logical_name(s['.name'])) {
			let dev = statuses[s['.name']]?.device;
			if (dev_name(dev)) configured[dev] = options(s.ifname);
		}
	}
	for (let dev in sort(keys(known))) {
		let base = sys_net + '/' + dev;
		if (configured[dev] == null && !io.exists(base + '/bridge')) continue;
		let list = io.list(base + '/brif');
		layout.bridges[dev] = { reported: type(list) == 'array', members: {} };
		for (let member in array(list)) {
			attach(layout, dev, member);
			if (dev_name(member)) known[member] = true;
		}
	}
	if (!length(keys(layout.bridges))) return layout;
	for (let dev in keys(known)) {
		if (layout.master[dev]) continue;
		let target = io.link(sys_net + '/' + dev + '/master');
		let br = clean(target) && split(target, '/')[-1];
		if (br && layout.bridges[br]) attach(layout, br, dev);
	}
	for (let br, state in layout.bridges) {
		// An empty list is a successful read, not a reason to fall back.
		if (state.reported || length(keys(state.members))) continue;
		for (let dev in configured[br] || []) if (dev_name(dev) && known[dev]) attach(layout, br, dev);
	}
	return layout;
}

function binary_fdb(io, br, members, local_macs) {
	let raw = io.read(sys_net + '/' + br + '/brforward', fdb_limit);
	let entries = [];
	if (type(raw) != 'string' || length(raw) > fdb_limit || length(raw) % 16)
		return { entries, fallback: true };
	let ports = {}, fallback = false;
	if (length(raw)) for (let dev in keys(members)) {
		let p = attr(io, dev, 'brport/port_no');
		let n = match(p, /^0[xX]/) ? attr_hex(p) : decimal(p);
		if (n > 0 && n <= 65535) ports[n] = ports[n] == null ? dev : false;
	}
	// Linux UAPI __fdb_entry: mac[6], port_lo, is_local, age[4], port_hi, pad[3].
	for (let i = 0; i < length(raw); i += 16) {
		if (ord(raw, i) & 1) continue;
		let mac = sprintf('%02x:%02x:%02x:%02x:%02x:%02x',
			ord(raw, i), ord(raw, i + 1), ord(raw, i + 2), ord(raw, i + 3), ord(raw, i + 4), ord(raw, i + 5));
		if (mac == '00:00:00:00:00:00') continue;
		if (ord(raw, i + 7)) {
			local_macs[mac] = true;
			continue;
		}
		let dev = ports[ord(raw, i + 6) | (ord(raw, i + 12) << 8)];
		if (dev) push(entries, { mac, dev, bridge: br });
		else fallback = true;
	}
	return { entries, fallback };
}

function text_fdb(raw, layout, fallback, known) {
	let entries = [];
	for (let line in split(raw, '\n')) {
		let f = fields(line), mac = mac_address(f[0]), dev = f[2];
		if (!mac || f[1] != 'dev' || !dev_name(dev)) continue;
		let br = null, vlan = null, bad = false;
		for (let i = 3; i < length(f); i++) {
			let token = f[i];
			if (token == 'self' || token == 'permanent') { bad = true; break; }
			if (token == 'master') {
				if (br || !dev_name(f[i + 1])) { bad = true; break; }
				br = f[++i];
			} else if (token == 'vlan') {
				if (vlan != null) { bad = true; break; }
				vlan = decimal(f[++i]);
				if (!(vlan > 0 && vlan < 4095)) { bad = true; break; }
			} else if (index(['dst', 'port', 'vni', 'src_vni', 'via', 'nhid', 'link-netnsid'], token) >= 0) {
				i++;
			}
		}
		br ??= layout.master[dev];
		if (bad || !br || !fallback[br] || dev == br) continue;
		// Fall back to the bridge dump when sysfs has no membership data.
		if (!layout.master[dev] && !layout.bridges[br].reported && known[dev]) attach(layout, br, dev);
		if (layout.master[dev] != br) continue;
		let row = { mac, dev, bridge: br };
		if (vlan != null) row.vlan = vlan;
		push(entries, row);
	}
	return entries;
}

function forwarding(io, layout, known, local_macs) {
	let native = [], fallback = {};
	for (let br, state in layout.bridges) {
		let result = binary_fdb(io, br, state.members, local_macs);
		for (let entry in result.entries) push(native, entry);
		// brforward has no VLAN IDs. Use a shared dump for VLAN-aware bridges.
		if (result.fallback || attr(io, br, 'bridge/vlan_filtering') == '1') fallback[br] = true;
	}
	let rows = length(keys(fallback))
		? text_fdb(command_text(io, ['bridge', 'fdb', 'show'], fdb_limit), layout, fallback, known) : [];
	let entries = [], covered = {}, seen = {};
	for (let row in rows) {
		if (local_macs[row.mac]) continue;
		let key = join('/', [row.bridge, row.dev, row.mac]);
		let tagged = key + '/' + (row.vlan ?? '');
		covered[key] = true;
		if (!seen[tagged]) push(entries, row);
		seen[tagged] = true;
	}
	for (let row in native) {
		let key = join('/', [row.bridge, row.dev, row.mac]);
		if (!local_macs[row.mac] && !covered[key]) push(entries, row);
		covered[key] = true;
	}
	return entries;
}

function netifd_statuses(io, network) {
	let result = {};
	let dump = io.ubus('network.interface', 'dump');
	if (type(dump?.interface) != 'array') dump = io.ubus('network', 'interface_dump');
	if (type(dump?.interface) == 'array') {
		for (let s in dump.interface) if (logical_name(s?.interface)) result[s.interface] = s;
		return result;
	}
	// Prefer standard and configured names. If listing fails, try only wan.
	let names = { wan: true, wan6: true, lan: true };
	for (let s in network) if (s?.['.type'] == 'interface' && logical_name(s['.name'])) names[s['.name']] = true;
	let objects = io.objects ? io.objects(netifd_prefix) : null;
	let available = {};
	for (let name in array(objects)) {
		if (!clean(name) || index(name, netifd_prefix) != 0) continue;
		let logical = substr(name, length(netifd_prefix));
		if (logical_name(logical)) names[logical] = available[logical] = true;
	}
	if (objects == null) available.wan = true;
	let count = 0;
	for (let name in keys(names)) {
		if (!available[name]) continue;
		if (count++ >= 4) break;
		let s = io.ubus(netifd_prefix + name, 'status');
		if (type(s) == 'object') result[name] = s;
	}
	return result;
}

function route_field(raw, size) {
	return length(raw) == size && !!match(raw, /^[[:xdigit:]]+$/);
}

function route_gateway(raw, size) {
	let bytes = [];
	// /proc/net/route displays the little-endian IPv4 word on this SDK target.
	if (size == 8) for (let i = 6; i >= 0; i -= 2) push(bytes, int(substr(raw, i, 2), 16));
	else for (let i = 0; i < size; i += 2) push(bytes, int(substr(raw, i, 2), 16));
	return address(arrtoip(bytes));
}

function routes(io, statuses) {
	let gateways = {}, defaults = {}, logical_defaults = {};
	for (let line in split(read_text(io, '/proc/net/route', text_limit), '\n')) {
		let f = fields(line), flags = hex(f[3], 8);
		if (!dev_name(f[0]) || !(flags & 1) || (flags & 0x200) ||
		    !route_field(f[1], 8) || !route_field(f[2], 8) || !route_field(f[7], 8)) continue;
		let ip = route_gateway(f[2], 8);
		if (ip) gateways[ip] = true;
		if (f[1] == '00000000' && f[7] == '00000000') defaults[f[0]] = true;
	}
	for (let line in split(read_text(io, '/proc/net/ipv6_route', text_limit), '\n')) {
		let f = fields(line), flags = hex(f[8], 8);
		if (!dev_name(f[9]) || !(flags & 1) || (flags & 0x200) ||
		    !route_field(f[0], 32) || !route_field(f[2], 32) || !route_field(f[4], 32) ||
		    !route_field(f[1], 2) || hex(f[1], 2) > 128 || !route_field(f[3], 2) || hex(f[3], 2) > 128)
			continue;
		let ip = route_gateway(f[4], 32);
		if (ip) gateways[ip] = true;
		if (f[1] == '00' && f[3] == '00' && match(f[0], /^0{32}$/)) defaults[f[9]] = true;
	}
	for (let logical, s in statuses) {
		if (s.up === false) continue;
		for (let r in array(s.route)) {
			if (r?.nexthop != null && (!clean(r.nexthop) || !iptoarr(r.nexthop))) continue;
			let ip = address(r?.nexthop);
			if (ip) gateways[ip] = true;
			if (r?.mask === 0 && (r.target == '0.0.0.0' || r.target == '::')) logical_defaults[logical] = true;
		}
	}
	return { gateways, defaults, logical_defaults };
}

function vpn_proto(proto) {
	if (proto == 'wireguard') return 'WireGuard';
	if (proto == 'openvpn') return 'OpenVPN';
	if (index(['ipsec', 'l2tp', 'pptp', 'xfrm', 'vpn'], proto) >= 0) return 'VPN';
	return null;
}

function vpn_name(name) {
	if (match(name, /^(wg|nordlynx|mullvad|proton)/)) return 'WireGuard';
	if (match(name, /^(tun|tap|ovpn)/)) return 'OpenVPN';
	if (match(name, /^(ipsec|l2tp|pptp)/)) return 'VPN';
	return null;
}

function link_roles(network, firewall, statuses, routes, ifaces) {
	let links = {}, wan = {}, vpn = {}, lan = {}, described = {};
	let wan_logical = { wan: true, wan6: true }, lan_logical = { lan: true }, wan_devices = {}, lan_devices = {};
	for (let s in firewall) {
		if (s?.['.type'] != 'zone' || (s.name != 'lan' && s.name != 'wan')) continue;
		let logical = s.name == 'wan' ? wan_logical : lan_logical;
		let devices = s.name == 'wan' ? wan_devices : lan_devices;
		for (let name in options(s.network)) if (logical_name(name)) logical[name] = true;
		for (let name in options(s.device)) if (dev_name(name) && ifaces[name]) devices[name] = true;
	}
	let sections = {};
	for (let s in network) if (s?.['.type'] == 'interface' && logical_name(s['.name'])) sections[s['.name']] = s;
	for (let name in keys(statuses)) sections[name] ??= {};
	let configured_wan = length(keys(wan_devices)) > 0;
	for (let name, cfg in sections) {
		let s = statuses[name], proto = s?.proto || cfg.proto;
		if (wan_logical[name] || proto == 'pppoe') configured_wan = true;
		let physical = [], main = null;
		let devices = dev_name(s?.device) && ifaces[s.device] ? [s.device] : options(cfg.device || cfg.ifname);
		for (let d in devices) if (dev_name(d) && ifaces[d]) push(physical, d);
		if (dev_name(s?.l3_device) && ifaces[s.l3_device]) main = s.l3_device;
		else if (proto == 'pppoe' && ifaces['pppoe-' + name]) main = 'pppoe-' + name;
		else if (ifaces[name] && (vpn_proto(proto) || !length(physical))) main = name;
		else main = physical[0];
		if (!main) continue;
		links[name] = { proto, main, physical };
		if (proto) described[main] = true;
		let label = vpn_proto(proto);
		if (label) vpn[main] = label;
		if (lan_logical[name]) {
			lan[main] = true;
			for (let d in physical) lan[d] = true;
		}
	}
	for (let dev in keys(lan_devices)) lan[dev] = true;
	for (let dev in keys(ifaces)) {
		let label = !described[dev] && !lan[dev] && !wan_devices[dev] && vpn_name(dev);
		if (label) vpn[dev] = label;
	}
	function mark(dev, label) {
		if (!vpn[dev] && (label == 'PPPoE' || wan[dev] == null || wan[dev] == 'Wan Port')) wan[dev] = label;
	}
	for (let name, link in links) {
		let d = link.main, explicit = wan_logical[name] || link.proto == 'pppoe' || wan_devices[d];
		if (vpn[d] || !explicit && (lan[d] || !routes.logical_defaults[name] && !routes.defaults[d])) continue;
		let pppoe = link.proto == 'pppoe' || !!match(d, /^pppoe/);
		let underlay = pppoe && !match(d, /^pppoe/) && index(link.physical, d) >= 0;
		mark(d, underlay ? 'Wan Port' : pppoe ? 'PPPoE' : 'WAN');
		for (let phys in link.physical) if (phys != d && !lan[phys]) mark(phys, 'Wan Port');
	}
	for (let dev in keys(wan_devices)) if (!wan[dev]) mark(dev, 'WAN');
	for (let dev in keys(routes.defaults)) if (ifaces[dev] && !lan[dev] && !wan[dev])
		mark(dev, match(dev, /^pppoe/) ? 'PPPoE' : 'WAN');
	if (!configured_wan && !length(keys(wan)) && !length(keys(routes.defaults)) && !length(keys(routes.logical_defaults))) {
		// Legacy guess, only when neither config nor routes identify WAN.
		let best = null, rank = 0;
		for (let dev, info in ifaces) {
			if (lan[dev] || vpn[dev]) continue;
			let prefix = match(dev, /^pppoe/) ? 2 : match(dev, /^wan/) ? 1 : 0;
			if (!prefix) continue;
			let priority = prefix + (info.oper == 'up' ? 2 : 0);
			if (priority > rank) { rank = priority; best = dev; }
		}
		if (best) mark(best, match(best, /^pppoe/) ? 'PPPoE' : 'WAN');
	}
	return { wan, vpn, lan };
}

function wired_ports(io, layout, roles) {
	let ports = {}, port_alias = {};
	function add(dev) {
		if (roles.wan[dev] || roles.vpn[dev] || layout.bridges[dev]) return;
		let base = sys_net + '/' + dev;
		if (io.exists(base + '/wireless') || io.exists(base + '/phy80211') ||
		    match(dev, /^(phy[0-9]+-(ap|sta|p2p)|wlan[0-9]|ra[0-9]|wl[0-9]|wlo[0-9]|ath[0-9]|wifi[0-9]|mon[0-9])/)) return;
		ports[dev] = true;
		let lan = match(dev, /^lan([0-9]+)$/);
		port_alias[dev] = lan ? 'LAN ' + lan[1] : dev;
	}
	for (let br, state in layout.bridges) if (!roles.wan[br])
		for (let dev in keys(state.members)) add(dev);
	for (let dev in keys(roles.lan)) if (!layout.master[dev] || !roles.wan[layout.master[dev]]) add(dev);
	return { ports: sort(keys(ports)), port_alias };
}

function read_neigh(io) {
	let neighbors = {};
	for (let line in split(command_text(io, ['ip', 'neigh', 'show'], text_limit), '\n')) {
		let f = fields(line), ip = address(f[0]);
		if (!ip || match(ip, /^fe[89ab][[:xdigit:]]:/) || f[1] != 'dev' || !dev_name(f[2])) continue;
		let mac = null, bad = false;
		for (let i = 3; i < length(f); i++) {
			if (f[i] == 'lladdr') mac = mac_address(f[++i]);
			else if (index(['FAILED', 'INCOMPLETE', 'PROBE', 'NONE'], f[i]) >= 0) bad = true;
		}
		if (!bad && mac && (!neighbors[mac] || index(ip, ':') < 0)) neighbors[mac] = ip;
	}
	return neighbors;
}

function read_arp(io, supplemental) {
	let neighbors = {};
	for (let mac, ip in supplemental) neighbors[mac] = ip;
	for (let line in split(read_text(io, '/proc/net/arp', text_limit), '\n')) {
		let f = fields(line), mac = mac_address(f[3]);
		if (!mac || length(f) != 6 || !dev_name(f[5]) || !(attr_hex(f[2]) & 2)) continue;
		let ip = address(f[0]);
		if (ip && index(ip, ':') < 0) neighbors[mac] = ip;
	}
	return neighbors;
}

function hostname(value) {
	return clean(value) && length(value) <= 253 && match(value, /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/) &&
		lc(value) != 'localhost' ? value : null;
}

function read_leases(io) {
	let mac2ip = {}, mac2name = {}, ip2name = {};
	let files = { 'dhcp.leases': true };
	let extra = filter(array(io.list('/tmp')), (name) => clean(name) && length(name) <= 255 &&
		!!match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]*\.leases$/));
	for (let name in sort(extra)) files[name] = true;
	let limit = 0;
	if (io.lease) for (let file in keys(files)) {
		if (limit++ >= 32) break;
		// Lease files in /tmp go through ownership and inode checks.
		let data = io.lease('/tmp/' + file, text_limit);
		if (!clean(data) || length(data) > text_limit) continue;
		for (let line in split(data, '\n')) {
			let f = fields(line), mac = mac_address(f[1]), ip = address(f[2]), name = hostname(f[3]);
			// Let dnsmasq handle expiry; lease times aren't monotonic.
			if (length(f) < 4 || !mac || !ip || decimal(f[0]) == null) continue;
			mac2ip[mac] ??= ip;
			if (name) {
				if (mac2ip[mac] == ip) mac2name[mac] ??= name;
				ip2name[ip] ??= name;
			}
		}
	}
	for (let s in array(io.config('dhcp'))) {
		if (s?.['.type'] != 'host') continue;
		let ip = address(s.ip), name = hostname(s.name);
		for (let token in options(s.mac)) {
			let mac = mac_address(token);
			if (!mac) continue;
			if (ip) mac2ip[mac] ??= ip;
			if (name) {
				mac2name[mac] ??= name;
				if (mac2ip[mac]) ip2name[mac2ip[mac]] ??= mac2name[mac];
			}
		}
		if (ip && name) ip2name[ip] ??= name;
	}
	for (let line in split(read_text(io, '/etc/hosts', text_limit), '\n')) {
		let f = fields(split(line, '#', 2)[0]), ip = address(f[0]), name = hostname(f[1]);
		if (ip && name) ip2name[ip] ??= name;
	}
	for (let mac, ip in mac2ip) if (ip2name[ip]) mac2name[mac] ??= ip2name[ip];
	return { mac2ip, mac2name, ip2name };
}

function create_topology(io) {
	let cache = {};
	function cached(key, now, force, ttl, load) {
		let old = cache[key];
		if (!force && old && now >= old.at && now - old.at < ttl) return old.data;
		let data = load();
		cache[key] = { at: now, data };
		return data;
	}
	function sample(now, force) {
		let metadata = cached('network', now, force, 10, () => {
			let network = array(io.config('network'));
			return { network, statuses: netifd_statuses(io, network), firewall: array(io.config('firewall')) };
		});
		let names = interface_names(io);
		let layout = bridge_layout(io, names.known, metadata.network, metadata.statuses), local_macs = {};
		let ifaces = read_ifaces(io, names.known, names.proc, local_macs);
		let fdb = forwarding(io, layout, names.known, local_macs);
		let route = routes(io, metadata.statuses), roles = link_roles(metadata.network, metadata.firewall, metadata.statuses, route, ifaces);
		let wired = wired_ports(io, layout, roles);
		let neighbors = read_arp(io, cached('neigh', now, force, 15, () => read_neigh(io)));
		return { ifaces, bridges: sort(keys(layout.bridges)), ports: wired.ports, port_alias: wired.port_alias,
			fdb, local_macs, gateways: route.gateways, neighbors,
			leases: cached('leases', now, force, 10, () => read_leases(io)), wan: roles.wan, vpn: roles.vpn };
	}
	return { sample };
}

export { create_topology };
