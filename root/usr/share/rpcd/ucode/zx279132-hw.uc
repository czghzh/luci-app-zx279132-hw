#!/usr/bin/env ucode
// SPDX-License-Identifier: Apache-2.0

'use strict';

import { access, lsdir, popen, readfile } from 'fs';

function read_text(path) {
	let data = readfile(path);

	if (data == null)
		return null;

	return trim(replace(data, /\x00/g, ''));
}

function read_num(path) {
	let text = read_text(path);

	if (text == null || text == '')
		return null;

	let m = match(text, /^-?\d+$/);

	if (!m)
		return null;

	return +text;
}

function read_uptime() {
	let text = read_text('/proc/uptime');

	if (!text)
		return null;

	let parts = split(text, /\s+/);

	return length(parts) > 0 ? +parts[0] : null;
}

function read_temps() {
	let temps = [];
	let thermal_entries = lsdir('/sys/class/thermal') || [];

	sort(thermal_entries);

	for (let entry in thermal_entries) {
		if (!match(entry, /^thermal_zone\d+$/))
			continue;

		let base = '/sys/class/thermal/' + entry;
		let raw = read_num(base + '/temp');

		if (raw == null || raw <= -273000)
			continue;

		let ztype = read_text(base + '/type') || entry;

		push(temps, {
			label: ztype,
			temp_c: raw / 1000.0
		});
	}

	let ieee_entries = lsdir('/sys/class/ieee80211') || [];

	sort(ieee_entries);

	for (let phy in ieee_entries) {
		if (!match(phy, /^phy\d+$/))
			continue;

		let dirs = [
			'/sys/class/ieee80211/' + phy + '/hwmon',
			'/sys/class/ieee80211/' + phy + '/device/hwmon'
		];

		for (let hroot in dirs) {
			if (!access(hroot, 'r'))
				continue;

			let hmons = lsdir(hroot) || [];
			let found = false;

			sort(hmons);

			for (let hm in hmons) {
				if (!match(hm, /^hwmon\d+$/))
					continue;

				let raw = read_num(hroot + '/' + hm + '/temp1_input');

				if (raw == null || raw <= -273000)
					continue;

				push(temps, {
					label: 'Wi-Fi ' + phy,
					temp_c: raw / 1000.0
				});
				found = true;
				break;
			}

			if (found)
				break;
		}
	}

	return temps;
}

function read_cpu() {
	let model = read_text('/proc/device-tree/model') || 'ZTE ZX279132';
	let compat = read_text('/proc/device-tree/compatible') || '';
	let soc = 'ZX279132';

	if (index(compat, 'zx279133') >= 0)
		soc = 'ZX279133';
	else if (index(compat, 'zx279131') >= 0)
		soc = 'ZX279131';
	else if (index(compat, 'zx279132') >= 0)
		soc = 'ZX279132';

	let load = [ 0, 0, 0 ];
	let load_text = read_text('/proc/loadavg');

	if (load_text) {
		let lp = split(load_text, /\s+/);

		if (length(lp) >= 3)
			load = [ +lp[0], +lp[1], +lp[2] ];
	}

	let total = null;
	let cores = [];
	let stat_text = readfile('/proc/stat');

	if (stat_text) {
		for (let line in split(stat_text, '\n')) {
			let m = match(line, /^(cpu(\d*))\s+(.+)$/);

			if (!m)
				continue;

			let cols = split(trim(m[3]), /\s+/);

			if (length(cols) < 4)
				continue;

			let user = +cols[0];
			let nice = +cols[1];
			let sys = +cols[2];
			let idle = +cols[3];
			let iowait = length(cols) > 4 ? +cols[4] : 0;
			let irq = length(cols) > 5 ? +cols[5] : 0;
			let softirq = length(cols) > 6 ? +cols[6] : 0;
			let steal = length(cols) > 7 ? +cols[7] : 0;
			let all = user + nice + sys + idle + iowait + irq + softirq + steal;
			let idle_all = idle + iowait;

			if (m[2] == '') {
				total = { total: all, idle: idle_all };
			} else {
				push(cores, {
					id: +m[2],
					total: all,
					idle: idle_all
				});
			}
		}
	}

	return {
		model: model,
		soc: soc,
		load: load,
		total: total,
		cores: cores,
		temps: read_temps()
	};
}

function read_memory() {
	let mem_text = readfile('/proc/meminfo');
	let info = {
		total_kb: 0,
		available_kb: 0,
		free_kb: 0,
		buffers_kb: 0,
		cached_kb: 0,
		ddr_mb: 0,
		reserved_mb: 0
	};

	if (!mem_text)
		return info;

	for (let line in split(mem_text, '\n')) {
		let m = match(line, /^([A-Za-z0-9_()]+):\s+(\d+)/);

		if (!m)
			continue;

		let key = m[1];
		let val = +m[2];

		if (key == 'MemTotal')
			info.total_kb = val;
		else if (key == 'MemAvailable')
			info.available_kb = val;
		else if (key == 'MemFree')
			info.free_kb = val;
		else if (key == 'Buffers')
			info.buffers_kb = val;
		else if (key == 'Cached')
			info.cached_kb = val;
	}

	if (info.available_kb == 0 && info.free_kb > 0)
		info.available_kb = info.free_kb + info.buffers_kb + info.cached_kb;

	let total_mb = info.total_kb / 1024.0;
	let ddr_mb = 128;

	while (ddr_mb < total_mb && ddr_mb < 16384)
		ddr_mb *= 2;

	info.ddr_mb = ddr_mb;
	info.reserved_mb = ddr_mb > total_mb ? int(ddr_mb - total_mb + 0.5) : 0;

	return info;
}

function read_ponctl_fallback(optical) {
	if (!access('/usr/sbin/ponctl', 'x'))
		return;

	let proc = popen('/usr/sbin/ponctl --device pon0 status --json 2>/dev/null', 'r');

	if (!proc)
		return;

	let out = proc.read('all');

	proc.close();

	if (!out)
		return;

	try {
		let snap = json(trim(out));

		if (!snap || !snap.line)
			return;

		optical.available = true;
		optical.configured_mode = snap.line.configured_mode || '';
		optical.active_mode = snap.line.active_mode || '';
		optical.optical_signal = snap.line.optical_signal === true;

		if (snap.registration && snap.registration.onu_state)
			optical.onu_state_name = snap.registration.onu_state;
		if (snap.datapath)
			optical.service_ready = snap.datapath.service_ready === true;

		if (snap.frontend && !snap.frontend.error) {
			optical.diag_ok = true;
			if (snap.frontend.rx_power_dbm != null)
				optical.rx_dbm = +snap.frontend.rx_power_dbm;
			if (snap.frontend.tx_power_dbm != null)
				optical.tx_dbm = +snap.frontend.tx_power_dbm;
			if (snap.frontend.temperature_celsius != null)
				optical.temp_c = +snap.frontend.temperature_celsius;
			if (snap.frontend.voltage_volts != null)
				optical.voltage_v = +snap.frontend.voltage_volts;
		}
	} catch (e) {
	}
}

function read_optical() {
	let optical = {
		available: false,
		configured_mode: '',
		active_mode: '',
		optical_signal: false,
		xgtc_sync: false,
		onu_state: 0,
		onu_state_name: '',
		onu_id_valid: false,
		onu_id: 0,
		service_ready: false,
		diag_ok: false,
		bosa_vendor_name: '',
		bosa_vendor_pn: '',
		temp_raw: null,
		voltage_raw: null,
		tx_bias_raw: null,
		tx_pwr_raw: null,
		rx_pwr_raw: null,
		rx_dbm: null,
		tx_dbm: null,
		temp_c: null,
		voltage_v: null,
		tx_bias_ma: null,
		omci_rx: 0,
		omci_tx: 0
	};

	let text = readfile('/sys/kernel/debug/zx279132-xpon/status');

	if (!text) {
		read_ponctl_fallback(optical);
		return optical;
	}

	optical.available = true;

	for (let line in split(text, '\n')) {
		let m;

		m = match(line, /^configured_mode:\s*(\S+)/);
		if (m) {
			optical.configured_mode = m[1];
			continue;
		}

		m = match(line, /^active_mode:\s*(\S+)/);
		if (m) {
			optical.active_mode = m[1];
			continue;
		}

		m = match(line, /^optical_signal:\s*(\d+)/);
		if (m) {
			optical.optical_signal = (+m[1]) != 0;
			continue;
		}

		m = match(line, /^bosa_diag_ret:\s*(-?\d+)/);
		if (m) {
			optical.diag_ok = (+m[1]) == 0;
			continue;
		}

		m = match(line, /^bosa_vendor_name:\s*(.*)$/);
		if (m) {
			optical.bosa_vendor_name = trim(m[1]);
			continue;
		}

		m = match(line, /^bosa_vendor_pn:\s*(.*)$/);
		if (m) {
			optical.bosa_vendor_pn = trim(m[1]);
			continue;
		}

		m = match(line, /bosa_temp_raw:\s*(-?\d+)\s+voltage_raw:\s*(\d+)\s+tx_bias_raw:\s*(\d+)\s+tx_pwr_raw:\s*(\d+)\s+rx_pwr_raw:\s*(\d+)/);
		if (m) {
			optical.temp_raw = +m[1];
			optical.voltage_raw = +m[2];
			optical.tx_bias_raw = +m[3];
			optical.tx_pwr_raw = +m[4];
			optical.rx_pwr_raw = +m[5];
			optical.temp_c = optical.temp_raw / 256.0;
			optical.voltage_v = optical.voltage_raw / 10000.0;
			optical.tx_bias_ma = optical.tx_bias_raw * 0.002;
			continue;
		}

		m = match(line, /xgtc_sync:\s*(\d+)/);
		if (m) {
			optical.xgtc_sync = (+m[1]) != 0;
		}

		m = match(line, /onu_state:\s*(\d+)\s+onu_id_valid:\s*(\d+)\s+onu_id:\s*(\d+)/);
		if (m) {
			optical.onu_state = +m[1];
			optical.onu_id_valid = (+m[2]) != 0;
			optical.onu_id = +m[3];
			let sm = match(line, /service_ready:\s*(\d+)/);
			if (sm)
				optical.service_ready = (+sm[1]) != 0;
			continue;
		}

		m = match(line, /^omci_rx:\s*(\d+)\s+omci_tx:\s*(\d+)/);
		if (m) {
			optical.omci_rx = +m[1];
			optical.omci_tx = +m[2];
			continue;
		}
	}

	return optical;
}

function read_np() {
	let np = {
		available: false,
		hw_ready: false,
		enabled: false,
		spa_active: false,
		ppu_prog_len: 0,
		ppu_pc_range: '',
		flows_active: 0,
		flows_max: 2048,
		flows_added: 0,
		flows_deleted: 0,
		flows_failed: 0,
		hash_full: 0,
		hw_bytes_total: 0,
		hw_pkts_total: 0,
		hw_bytes_up: 0,
		hw_pkts_up: 0,
		hw_bytes_dn: 0,
		hw_pkts_dn: 0,
		hw_bytes_lan: 0,
		hw_pkts_lan: 0,
		has_hw_traffic: false,
		ppu_drop: 0,
		ppu_cnt0: 0,
		idm_rx_smct: 0,
		uopc_nomci: 0,
		smmu0_ikey: 0,
		se_stat_vld: 0,
		port_map: {
			'0': 'pon0',
			'5': 'lan1',
			'2': 'lan2',
			'3': 'lan3',
			'4': 'lan4',
			'15': 'cpu'
		},
		port_hw_bytes: {},
		top_flows: []
	};

	let text = readfile('/sys/kernel/debug/zx279132-np/offload');

	if (!text)
		return np;

	np.available = true;

	let m;

	m = match(text, /hw_ready:\s*(\d+)\s+enabled:\s*(\d+)\s+spa_active:\s*(\d+)\s+ppu_prog_len:\s*(\d+)\s+\(PC\s+([^)]+)\)/);
	if (m) {
		np.hw_ready = (+m[1]) != 0;
		np.enabled = (+m[2]) != 0;
		np.spa_active = (+m[3]) != 0;
		np.ppu_prog_len = +m[4];
		np.ppu_pc_range = m[5];
	}

	m = match(text, /flows_active:\s*(\d+)\s+added:\s*(\d+)\s+deleted:\s*(\d+)\s+failed:\s*(\d+)\s+hash_full:\s*(\d+)/);
	if (m) {
		np.flows_active = +m[1];
		np.flows_added = +m[2];
		np.flows_deleted = +m[3];
		np.flows_failed = +m[4];
		np.hash_full = +m[5];
	}

	m = match(text, /ppu_drop=(\d+)\s+ppu_cnt0=(\d+)\s+idm_rx_smct=(\d+)\s+uopc_nomci=(\d+)\s+smmu0_ikey=(\d+)\s+\S+\s+se_stat_vld=(\d+)/);
	if (m) {
		np.ppu_drop = +m[1];
		np.ppu_cnt0 = +m[2];
		np.idm_rx_smct = +m[3];
		np.uopc_nomci = +m[4];
		np.smmu0_ikey = +m[5];
		np.se_stat_vld = +m[6];
	}

	m = match(text, /hw_traffic:\s*total_bytes=(\d+)\s+total_pkts=(\d+)\s+up_bytes=(\d+)\s+up_pkts=(\d+)\s+dn_bytes=(\d+)\s+dn_pkts=(\d+)\s+lan_bytes=(\d+)\s+lan_pkts=(\d+)/);
	if (m) {
		np.has_hw_traffic = true;
		np.hw_bytes_total = +m[1];
		np.hw_pkts_total = +m[2];
		np.hw_bytes_up = +m[3];
		np.hw_pkts_up = +m[4];
		np.hw_bytes_dn = +m[5];
		np.hw_pkts_dn = +m[6];
		np.hw_bytes_lan = +m[7];
		np.hw_pkts_lan = +m[8];
	}

	let has_port_hw_bytes = false;
	let in_flows = false;
	let flows = [];

	for (let line in split(text, '\n')) {
		let pm = match(line, /^port_map:\s*(.+)$/);

		if (pm) {
			for (let tok in split(trim(pm[1]), /\s+/)) {
				let kv = match(tok, /^(\d+)=([A-Za-z0-9_.-]+)$/);

				if (kv)
					np.port_map[kv[1]] = kv[2];
			}
			continue;
		}

		let phm = match(line, /^port_hw_bytes:\s*(.+)$/);

		if (phm) {
			has_port_hw_bytes = true;
			for (let tok in split(trim(phm[1]), /\s+/)) {
				let kv = match(tok, /^([A-Za-z0-9_.-]+)_(rx|tx)=(\d+)$/);

				if (!kv)
					continue;

				let pname = kv[1];
				let dir = kv[2];
				let val = +kv[3];

				if (!np.port_hw_bytes[pname])
					np.port_hw_bytes[pname] = { rx: 0, tx: 0 };

				np.port_hw_bytes[pname][dir] = val;
			}
			continue;
		}

		if (line == 'active_flows:') {
			in_flows = true;
			continue;
		}

		if (!in_flows)
			continue;

		let fm = match(line, /^\s*id=(\d+)\(b(\d+):w(\d+)\)\s+(v4|v6)\s+(\S+)\s+in=(\d+)\s+out=(\d+)\s+(\S+)\s+->\s+(\S+)\s+vlan=(\d+)\/(\d+)\(p(\d+)\)\s+pppoe=(\d+)\/(\d+):(0x[0-9a-fA-F]+)\s+tcont=(\d+)\s+gem=(\d+)\s+mtu=(\d+)\s+pkts=(\d+)\s+bytes=(\d+)/);

		if (!fm)
			continue;

		let in_num = fm[6];
		let out_num = fm[7];
		let in_if = np.port_map[in_num] || ('port' + in_num);
		let out_if = np.port_map[out_num] || ('port' + out_num);
		let pkts = +fm[19];
		let bytes = +fm[20];

		if (!np.has_hw_traffic) {
			np.hw_pkts_total += pkts;
			np.hw_bytes_total += bytes;
			if (in_num == '0' && out_num != '0') {
				np.hw_pkts_dn += pkts;
				np.hw_bytes_dn += bytes;
			} else if (out_num == '0' && in_num != '0') {
				np.hw_pkts_up += pkts;
				np.hw_bytes_up += bytes;
			} else {
				np.hw_pkts_lan += pkts;
				np.hw_bytes_lan += bytes;
			}
		}

		if (!has_port_hw_bytes) {
			if (!np.port_hw_bytes[in_if])
				np.port_hw_bytes[in_if] = { rx: 0, tx: 0 };
			if (!np.port_hw_bytes[out_if])
				np.port_hw_bytes[out_if] = { rx: 0, tx: 0 };

			np.port_hw_bytes[in_if].rx += bytes;
			np.port_hw_bytes[out_if].tx += bytes;
		}

		push(flows, {
			id: +fm[1],
			bucket: +fm[2],
			way: +fm[3],
			ip_ver: fm[4],
			proto: fm[5],
			in_port: +in_num,
			out_port: +out_num,
			in_if: uc(in_if),
			out_if: uc(out_if),
			src: fm[8],
			dst: fm[9],
			rx_vid: +fm[10],
			tx_vid: +fm[11],
			tx_pcp: +fm[12],
			rx_pppoe: (+fm[13]) != 0,
			tx_pppoe: (+fm[14]) != 0,
			pppoe_sid: fm[15],
			tcont: +fm[16],
			gem: +fm[17],
			mtu: +fm[18],
			pkts: pkts,
			bytes: bytes
		});
	}

	sort(flows, (a, b) => (b.bytes > a.bytes) ? 1 : ((b.bytes < a.bytes) ? -1 : 0));

	if (length(flows) > 32)
		flows = slice(flows, 0, 32);

	np.top_flows = flows;

	return np;
}

function read_port(name, is_pon, port_hw_bytes) {
	let base = '/sys/class/net/' + name;

	if (!access(base, 'r'))
		return null;

	let operstate = read_text(base + '/operstate') || 'unknown';
	let carrier = read_num(base + '/carrier');
	let speed = read_num(base + '/speed');
	let duplex = read_text(base + '/duplex') || '';
	let sw_rx_bytes = read_num(base + '/statistics/rx_bytes');
	let sw_tx_bytes = read_num(base + '/statistics/tx_bytes');
	let rx_dropped = read_num(base + '/statistics/rx_dropped');
	let tx_dropped = read_num(base + '/statistics/tx_dropped');
	let hw = port_hw_bytes[name] || {};
	let hw_rx_bytes = hw.rx != null ? hw.rx : 0;
	let hw_tx_bytes = hw.tx != null ? hw.tx : 0;
	let sw_rx = sw_rx_bytes != null ? sw_rx_bytes : 0;
	let sw_tx = sw_tx_bytes != null ? sw_tx_bytes : 0;

	return {
		name: name,
		is_pon: is_pon,
		operstate: operstate,
		carrier: carrier == 1,
		speed: speed != null ? speed : -1,
		duplex: duplex,
		sw_rx_bytes: sw_rx,
		sw_tx_bytes: sw_tx,
		hw_rx_bytes: hw_rx_bytes,
		hw_tx_bytes: hw_tx_bytes,
		rx_bytes: sw_rx + hw_rx_bytes,
		tx_bytes: sw_tx + hw_tx_bytes,
		rx_dropped: rx_dropped != null ? rx_dropped : 0,
		tx_dropped: tx_dropped != null ? tx_dropped : 0
	};
}

function read_ports(port_hw_bytes) {
	let ports = [];
	let seen = {};
	let defaults = [ 'pon0', 'lan1', 'lan2', 'lan3', 'lan4' ];

	for (let name in defaults) {
		let p = read_port(name, name == 'pon0', port_hw_bytes);

		if (p) {
			push(ports, p);
			seen[name] = true;
		}
	}

	/* Auto-discover extra lan* interfaces if a board has more than 4 LAN ports */
	let entries = lsdir('/sys/class/net') || [];
	let extra = [];

	for (let entry in entries) {
		if (!seen[entry] && match(entry, /^lan\d+$/))
			push(extra, entry);
	}

	sort(extra);

	for (let name in extra) {
		let p = read_port(name, false, port_hw_bytes);

		if (p)
			push(ports, p);
	}

	return ports;
}

const methods = {
	status: {
		call: function() {
			let np = read_np();

			return {
				uptime: read_uptime(),
				cpu: read_cpu(),
				memory: read_memory(),
				optical: read_optical(),
				np: np,
				ports: read_ports(np.port_hw_bytes)
			};
		}
	}
};

return { 'luci.zx279132-hw': methods };
