#!/usr/bin/ucode

// Copyright 2026
// Licensed under the Apache License 2.0.
//
// luci-app-wifirelay 后端（rpcd / ucode）
//
// 暴露 ubus 对象 luci.wifirelay，供 view/wifirelay.js 调用：
//   status        读取当前无线中继状态、射频列表、上级连接信息、后台任务进度
//   scan          扫描指定射频附近的上级 Wi-Fi（iwinfo 命令行）
//   apply         校验参数 → 生成 /var/run/wifirelay/work.sh → 后台应用
//                   模式 relay：STA(network=wifirelay_wwan) + AP(lan) + relayd 伪桥接
//                   模式 wds  ：STA(network=lan, wds=1) + AP(lan)，真二层桥接
//   restore       还原首次应用前备份的 wireless/network/dhcp/firewall
//   set_host_wds  本机作为上级时，给所有启用的 AP 接口打开/关闭 wds=1（4 地址）
//   preview       只生成并返回将执行的脚本（调试/测试用，不落盘不执行）

'use strict';

import { popen, readfile, writefile, stat, mkdir, unlink, chmod } from 'fs';

const ETC_DIR = '/etc/wifirelay';
const STOCK_DIR = '/etc/wifirelay/stock';
const SETTINGS_FILE = '/etc/wifirelay/settings.json';
const RUN_DIR = '/var/run/wifirelay';
const RUNNING_FILE = '/var/run/wifirelay/running';
const RESULT_FILE = '/var/run/wifirelay/result';
const LOG_FILE = '/var/run/wifirelay/apply.log';
const WORK_SCRIPT = '/var/run/wifirelay/work.sh';
const RELAYD_BIN = '/usr/sbin/relayd';
const JOB_TIMEOUT = 150;

const ENC_LIST = [ 'none', 'psk', 'psk2', 'psk-mixed', 'sae' ];
const MODES = [ 'relay', 'wds' ];

/* ------------------------------------------------------------------ 基础工具 */

function shq(s) {
	return `'${replace(`${s}`, `'`, `'\\''`)}'`;
}

// 执行 argv，stdout+stderr 合并返回 { code, out }
function run(argv) {
	let line = join(' ', map(argv, shq)) + ' 2>&1';
	let p = popen(line);
	if (!p)
		return { code: -1, out: '' };
	let out = p.read('all');
	let rc = p.close();
	if (out == null)
		out = '';
	return { code: (type(rc) == 'int') ? rc : 0, out: out };
}

// 把数组拼成一行带单引号的 shell 命令（脚本生成用，所有参数都加引号）
function uc(args) {
	return join(' ', map(args, shq));
}

function file_text(path) {
	let s = null;
	try { s = readfile(path); } catch { s = null; }
	return (type(s) == 'string') ? s : null;
}

function read_json_file(path) {
	let s = file_text(path);
	if (!s || trim(s) == '')
		return null;
	let d = null;
	try { d = json(s); } catch { d = null; }
	return (type(d) == 'object') ? d : null;
}

function ensure_dir(dir) {
	let st = stat(dir);
	if (st && st.type == 'directory')
		return true;
	// ucode 的 fs.mkdir() 只建单层目录，/etc/wifirelay/stock 这类多级路径要先有父目录；
	// 直接用 mkdir -p，父级不存在也能一次建成
	run([ 'mkdir', '-p', dir ]);
	st = stat(dir);
	return !!(st && st.type == 'directory');
}

function uget(cfg, sid, opt) {
	let r = run([ 'uci', '-q', 'get', `${cfg}.${sid}.${opt}` ]);
	if (r.code != 0)
		return null;
	let v = trim(r.out);
	return (v == '') ? null : v;
}

function in_array(arr, v) {
	if (type(arr) != 'array')
		return false;
	for (let x in arr)
		if (x == v)
			return true;
	return false;
}

function contains(s, sub) {
	return index(s, sub) >= 0;
}

/* ------------------------------------------------------------------ 配置读取 */

function radio_names() {
	let out = run([ 'uci', '-q', 'show', 'wireless' ]).out;
	let names = [];
	for (let line in split(out, '\n')) {
		let m = match(line, /^wireless[.]([^.=]+)=wifi-device$/);
		if (m)
			push(names, m[1]);
	}
	return names;
}

function iface_sections() {
	let out = run([ 'uci', '-q', 'show', 'wireless' ]).out;
	let sids = [];
	for (let line in split(out, '\n')) {
		let m = match(line, /^wireless[.]([^.=]+)=wifi-iface$/);
		if (m)
			push(sids, m[1]);
	}
	return sids;
}

function band_label(band) {
	if (band == '2g') return '2.4 GHz';
	if (band == '5g') return '5 GHz';
	if (band == '6g') return '6 GHz';
	return band ? `${band}` : '未知';
}

function wifi_status() {
	let r = run([ 'ubus', 'call', 'network.wireless', 'status' ]);
	let d = null;
	try { d = json(r.out); } catch { d = null; }
	return (type(d) == 'object') ? d : null;
}

function radios_info() {
	let ws = wifi_status();
	let names = radio_names();
	let out = [];
	for (let n in names) {
		let band = uget('wireless', n, 'band');
		let rw = (ws && type(ws[n]) == 'object') ? ws[n] : null;
		push(out, {
			name: n,
			band: band,
			label: `${band_label(band)} · ${n}`,
			up: !!(rw && rw.up),
			phy: (rw && rw.phy) ? rw.phy : null,
			channel: uget('wireless', n, 'channel') ?? 'auto',
			htmode: uget('wireless', n, 'htmode') ?? ''
		});
	}
	return out;
}

function current_mode() {
	let m = uget('wireless', 'wifirelay_sta', 'mode');
	if (m != 'sta')
		return 'none';
	if (uget('wireless', 'wifirelay_sta', 'disabled') == '1')
		return 'none';
	return (uget('wireless', 'wifirelay_sta', 'wds') == '1') ? 'wds' : 'relay';
}

function find_wan_zone() {
	let out = run([ 'uci', '-q', 'show', 'firewall' ]).out;
	for (let line in split(out, '\n')) {
		let m = match(line, /^firewall[.]([^.]+)[.]name='wan'$/);
		if (m)
			return m[1];
	}
	return null;
}

function host_ap_list() {
	let out = run([ 'uci', '-q', 'show', 'wireless' ]).out;
	let sids = [];
	for (let line in split(out, '\n')) {
		let m = match(line, /^wireless[.]([^.=]+)=wifi-iface$/);
		if (m)
			push(sids, m[1]);
	}
	let aps = [];
	for (let s in sids) {
		if (uget('wireless', s, 'mode') != 'ap')
			continue;
		let dis = uget('wireless', s, 'disabled') == '1';
		push(aps, {
			section: s,
			ssid: uget('wireless', s, 'ssid') ?? '',
			device: uget('wireless', s, 'device') ?? '',
			wds: uget('wireless', s, 'wds') == '1',
			enabled: !dis
		});
	}
	return aps;
}

function lan_info() {
	let ipaddr = uget('network', 'lan', 'ipaddr') ?? '';
	let netmask = uget('network', 'lan', 'netmask');
	if (!netmask && contains(ipaddr, '/'))
		netmask = 'CIDR';
	return {
		ipaddr: ipaddr,
		netmask: netmask ?? '',
		gateway: uget('network', 'lan', 'gateway') ?? '',
		dns: uget('network', 'lan', 'dns') ?? '',
		proto: uget('network', 'lan', 'proto') ?? '',
		dhcp_ignore: (uget('dhcp', 'lan', 'ignore') == '1')
	};
}

function find_sta_ifname() {
	let ws = wifi_status();
	if (ws) {
		for (let rname in ws) {
			let r = ws[rname];
			if (type(r) != 'object' || type(r.interfaces) != 'array')
				continue;
			for (let it in r.interfaces) {
				if (it.section == 'wifirelay_sta' && it.ifname)
					return it.ifname;
			}
		}
	}
	// 兜底：从 iw dev 里找第一个 managed 接口
	let out = run([ 'iw', 'dev' ]).out;
	let cur = null;
	for (let line in split(out, '\n')) {
		let t = trim(line);
		let m = match(t, /^Interface[ \t]+(.+)$/);
		if (m) {
			cur = m[1];
			continue;
		}
		if (cur && match(t, /^type[ \t]+managed$/))
			return cur;
		if (cur && match(t, /^type[ \t]+/))
			cur = null;
	}
	return null;
}

function sta_link() {
	let ifname = find_sta_ifname();
	let res = { ifname: ifname, connected: false, ssid: null, signal: null, bssid: null };
	if (!ifname)
		return res;

	let r = run([ 'iw', 'dev', ifname, 'link' ]);
	if (r.code == 0 && contains(r.out, 'Connected to')) {
		res.connected = true;
		let m = match(r.out, /Connected to ([0-9a-fA-F:]{17})/);
		if (m) res.bssid = m[1];
		m = match(r.out, /SSID:[ \t]*(.+)/);
		if (m) res.ssid = trim(m[1]);
		m = match(r.out, /signal:[ \t]*(-?[0-9]+)/);
		if (m) res.signal = int(m[1]);
		return res;
	}

	// 未关联：用 iwinfo 再取一次（可能是 WDS 接口还没拿到 SSID）
	let r2 = run([ 'iwinfo', ifname, 'info' ]);
	let m = match(r2.out, /ESSID:[ \t]*"([^"]*)"/);
	if (m && m[1] != '' && m[1] != 'unknown')
		res.ssid = m[1];
	m = match(r2.out, /Signal:[ \t]*(-?[0-9]+)/);
	if (m)
		res.signal = int(m[1]);
	return res;
}

function wwan_status() {
	let r = run([ 'ubus', 'call', 'network.interface.wifirelay_wwan', 'status' ]);
	let d = null;
	try { d = json(r.out); } catch { d = null; }
	if (type(d) != 'object')
		return { up: false, ip: null, gateway: null };
	let ip = null;
	let gw = null;
	if (type(d['ipv4-address']) == 'array' && length(d['ipv4-address']) > 0)
		ip = d['ipv4-address'][0].address ?? null;
	if (type(d.route) == 'array' && length(d.route) > 0)
		gw = d.route[0].nexthop ?? null;
	return { up: d.up == true, ip: ip, gateway: gw };
}

function job_state() {
	let running = false;
	let action = '';
	let st = stat(RUNNING_FILE);
	if (st) {
		let mt = st.mtime ?? 0;
		if (time() - mt > JOB_TIMEOUT) {
			try { unlink(RUNNING_FILE); } catch { }
		} else {
			running = true;
			let a = file_text(RUNNING_FILE);
			action = a ? trim(a) : '';
		}
	}

	let result = null;
	let rt = file_text(RESULT_FILE);
	if (rt && trim(rt) != '') {
		result = {};
		for (let ln in split(rt, '\n')) {
			let p = index(ln, '=');
			if (p === null || p <= 0)
				continue;
			let k = substr(ln, 0, p);
			let v = substr(ln, p + 1);
			if (k == 'ok')
				result.ok = (v == '1');
			else if (k == 'linked')
				result.linked = (v == '1');
			else if (k == 'restored')
				result.restored = (v == '1');
			else if (k == 'time')
				result.time = int(v);
			else
				result[k] = v;
		}
	}

	let logtxt = file_text(LOG_FILE) ?? '';
	if (length(logtxt) > 4000)
		logtxt = substr(logtxt, length(logtxt) - 4000);

	return { running: running, action: action, result: result, log: logtxt };
}

/* ------------------------------------------------------------------ status */

// 下行 AP 概况：本插件创建的 wifirelay_ap 是否启用 + 其它已启用的原有 AP
function down_ap_info() {
	let own = false, own_ssid = '', own_dev = '';
	if (uget('wireless', 'wifirelay_ap', 'mode') == 'ap' && uget('wireless', 'wifirelay_ap', 'disabled') != '1') {
		own = true;
		own_ssid = uget('wireless', 'wifirelay_ap', 'ssid') ?? '';
		own_dev = uget('wireless', 'wifirelay_ap', 'device') ?? '';
	}
	let others = [];
	for (let s in iface_sections()) {
		if (s == 'wifirelay_ap' || s == 'wifirelay_sta')
			continue;
		if (uget('wireless', s, 'mode') != 'ap')
			continue;
		if (uget('wireless', s, 'disabled') == '1')
			continue;
		push(others, {
			section: s,
			ssid: uget('wireless', s, 'ssid') ?? '',
			device: uget('wireless', s, 'device') ?? ''
		});
	}
	return { own: own, own_ssid: own_ssid, own_device: own_dev, others: others };
}

function api_status() {
	let mode = current_mode();
	let settings = read_json_file(SETTINGS_FILE);
	let radios = radios_info();
	let lan = lan_info();
	let link = sta_link();
	let wwan = (mode == 'relay') ? wwan_status() : { up: false, ip: null, gateway: null };
	let relay_running = false;
	if (mode == 'relay') {
		let r = run([ 'pidof', 'relayd' ]);
		relay_running = (r.code == 0 && trim(r.out) != '');
	}
	let has_relayd = !!stat(RELAYD_BIN);
	let aps = host_ap_list();
	let apinfo = down_ap_info();
	let ap_total = 0;
	let ap_wds = 0;
	for (let a in aps) {
		if (!a.enabled)
			continue;
		ap_total++;
		if (a.wds)
			ap_wds++;
	}
	let warnings = [];
	if (mode == 'relay' && !has_relayd)
		push(warnings, '未安装 relayd，relayd 伪桥接无法工作：请安装 relayd（opkg install relayd）。');
	if (mode == 'relay' && has_relayd && !relay_running)
		push(warnings, 'relayd 进程未运行：请重新应用配置，或查看下方日志。');
	if (mode != 'none' && !link.connected)
		push(warnings, '当前未连接到上级 Wi-Fi：请检查上级是否开机、密码是否变更，或上级是否支持所选模式。');
	if (!apinfo.own && length(apinfo.others) == 0)
		push(warnings, '当前没有启用的下行 AP：终端无法连接本机 Wi-Fi；请新建下行 AP 或启用原有 AP。');

	return {
		ok: true,
		mode: mode,
		settings: settings,
		backup: !!stat(`${STOCK_DIR}/wireless`),
		radios: radios,
		lan: lan,
		link: link,
		wwan: wwan,
		relayd: relay_running,
		ap: apinfo,
		packages: { relayd: has_relayd },
		host_wds: {
			aps: aps,
			enabled_total: ap_total,
			enabled_wds: ap_wds,
			all_wds: (ap_total > 0 && ap_wds == ap_total)
		},
		job: job_state(),
		warnings: warnings,
		ts: time()
	};
}

/* ------------------------------------------------------------------ scan */

// 取某个 radio 上已存在的 netdev 名（iwinfo 命令行扫描需要设备名）
function radio_ifname(radio) {
	let ws = wifi_status();
	if (ws) {
		for (let rn in ws) {
			if (rn != radio)
				continue;
			let r = ws[rn];
			if (type(r) == 'object' && type(r.interfaces) == 'array') {
				for (let it in r.interfaces) {
					if (it.ifname)
						return it.ifname;
				}
			}
		}
	}
	return null;
}

// 把 iwinfo 的 Encryption 描述归类成 UCI encryption 建议值
function classify_encryption(txt) {
	let d = { encryption: 'unsupported', desc: '未知加密', open: false };
	if (type(txt) != 'string' || txt == '')
		return d;
	if (match(txt, /none/)) {
		d.encryption = 'none';
		d.desc = '开放（无密码）';
		d.open = true;
		return d;
	}
	if (match(txt, /802[.]1X|EAP/)) {
		d.encryption = 'unsupported';
		d.desc = 'WPA-Enterprise（需证书，不支持）';
		return d;
	}
	if (match(txt, /SAE/)) {
		if (match(txt, /PSK/)) {
			d.encryption = 'psk2';
			d.desc = 'WPA2/WPA3 混合（建议选 WPA2-PSK）';
		} else {
			d.encryption = 'sae';
			d.desc = 'WPA3-SAE';
		}
		return d;
	}
	if (match(txt, /WPA2/) && match(txt, /WPA /)) {
		d.encryption = 'psk-mixed';
		d.desc = 'WPA/WPA2-PSK';
		return d;
	}
	if (match(txt, /WPA[23]/)) {
		d.encryption = 'psk2';
		d.desc = 'WPA2-PSK';
		return d;
	}
	if (match(txt, /WPA/)) {
		d.encryption = 'psk';
		d.desc = 'WPA-PSK';
		return d;
	}
	if (match(txt, /WEP/)) {
		d.encryption = 'unsupported';
		d.desc = 'WEP（不支持）';
		return d;
	}
	return d;
}

// 基于 iwinfo.uc 的 crypto.key_mgmt 数组（只来自 RSN IE，即 WPA2/WPA3）
function classify_keymgmt(km) {
	let d = { encryption: 'none', desc: '开放（无密码）', open: true };
	if (type(km) != 'array' || !length(km))
		return d;
	let has_sae = false, has_psk = false, has_eap = false, any = false;
	for (let k in km) {
		if (type(k) != 'string')
			continue;
		any = true;
		if (contains(k, 'SAE'))
			has_sae = true;
		if (contains(k, 'PSK'))
			has_psk = true;
		if (contains(k, '802.1x') || contains(k, '802.1X') || contains(k, 'EAP'))
			has_eap = true;
	}
	if (!any)
		return d;
	if (has_eap)
		return { encryption: 'unsupported', desc: 'WPA-Enterprise（需证书，不支持）', open: false };
	if (has_sae && has_psk)
		return { encryption: 'psk2', desc: 'WPA2/WPA3 混合（建议选 WPA2-PSK）', open: false };
	if (has_sae)
		return { encryption: 'sae', desc: 'WPA3-SAE', open: false };
	return { encryption: 'psk2', desc: 'WPA2-PSK', open: false };
}

// 可显示 SSID：非空且不含控制字符（隐藏网络在 iwinfo 里是 \0 占位）
function ssid_printable(s) {
	if (type(s) != 'string' || s == '')
		return false;
	for (let i = 0; i < length(s); i++) {
		let c = ord(s, i);
		if (c < 32)
			return false;
	}
	return true;
}

// 旧版 iwinfo CLI（C 实现，不支持 -j）的文本输出解析
function parse_scan_text(out) {
	let results = [];
	let cur = null;
	for (let line in split(out, '\n')) {
		let t = trim(line);
		let m = match(t, /^Cell [0-9]+ - Address: ([0-9A-Fa-f:]{17})/);
		if (m) {
			if (cur)
				push(results, cur);
			cur = { bssid: m[1], ssid: null, channel: null, signal: null, enctxt: '' };
			continue;
		}
		if (!cur)
			continue;
		m = match(t, /^ESSID: "(.*)"$/);
		if (m) { cur.ssid = m[1]; continue; }
		m = match(t, /Channel: ([0-9]+)/);
		if (m) { cur.channel = int(m[1]); continue; }
		m = match(t, /Signal: (-?[0-9]+) dBm/);
		if (m) { cur.signal = int(m[1]); continue; }
		m = match(t, /^Encryption: ?(.*)$/);
		if (m) { cur.enctxt = trim(m[1]); continue; }
	}
	if (cur)
		push(results, cur);
	return results;
}

function api_scan(device) {
	if (type(device) != 'string' || !match(device, /^[A-Za-z0-9_]+$/))
		return { ok: false, error: '无效的射频名称' };

	let ok = false;
	for (let n in radio_names())
		if (n == device)
			ok = true;
	if (!ok)
		return { ok: false, error: `未找到射频 ${device}` };

	// 注意：不能用 `ubus call iwinfo scan`——iwinfo 与插件同属 rpcd 进程，
	// 在 rpcd ucode 处理函数里再调 iwinfo 会自锁超时。这里调用 iwinfo 命令行
	// （走 nl80211，不经过 ubus）；新版 ImmortalWrt 的 iwinfo 支持 `-j` 输出 JSON，
	// 旧版 C 实现没有 `-j`，回退到文本解析。
	let ifname = radio_ifname(device);
	if (!ifname)
		return { ok: false, error: '该射频当前没有可用接口（未启动或无接口），无法扫描；请手动输入上级 SSID' };

	let seen = {};   // ssid -> best entry

	let r = run([ 'iwinfo', '-j', ifname, 'scan' ]);
	let cells = null;
	if (r.code == 0 && trim(r.out) != '' && substr(trim(r.out), 0, 1) == '[') {
		try { cells = json(r.out); } catch { cells = null; }
	}

	if (type(cells) == 'array') {
		for (let c in cells) {
			if (type(c) != 'object')
				continue;
			let ssid = c.ssid;
			if (!ssid_printable(ssid))
				continue;   // 隐藏网络（控制字符占位）跳过
			let crypto = (type(c.crypto) == 'object') ? c.crypto : {};
			let enc = classify_keymgmt(crypto.key_mgmt);
			let sig = (type(c.dbm) == 'int') ? c.dbm : -100;
			let prev = seen[ssid];
			if (!prev || sig > prev.signal)
				seen[ssid] = {
					ssid: ssid,
					bssid: c.bssid ?? '',
					channel: (type(c.channel) == 'int') ? c.channel : null,
					signal: sig,
					encryption: enc.encryption,
					desc: enc.desc,
					open: enc.open
				};
		}
	} else {
		let r2 = run([ 'iwinfo', ifname, 'scan' ]);
		if (r2.code != 0 || trim(r2.out) == '')
			return { ok: false, error: `扫描失败（${ifname}）：射频未启动或被占用` };
		let list0 = parse_scan_text(r2.out);
		for (let b in list0) {
			let ssid = b.ssid;
			if (!ssid_printable(ssid))
				continue;
			let enc = classify_encryption(b.enctxt);
			let sig = (b.signal != null) ? b.signal : -100;
			let prev = seen[ssid];
			if (!prev || sig > prev.signal)
				seen[ssid] = {
					ssid: ssid,
					bssid: b.bssid,
					channel: b.channel,
					signal: sig,
					encryption: enc.encryption,
					desc: enc.desc,
					open: enc.open
				};
		}
	}

	let list = [];
	for (let k in seen)
		push(list, seen[k]);
	sort(list, (a, b) => (a.signal > b.signal) ? -1 : ((a.signal < b.signal) ? 1 : 0));
	return { ok: true, results: list };
}

/* ------------------------------------------------------------------ 参数校验 */

function check_ssid(s, label) {
	if (type(s) != 'string' || trim(s) == '')
		return `${label}不能为空`;
	if (trim(s) != s)
		return `${label}首尾不能有空格`;
	if (length(s) < 1 || length(s) > 32)
		return `${label}长度需为 1–32 个字符`;
	if (contains(s, '\n') || contains(s, '\r'))
		return `${label}不能包含换行`;
	return null;
}

function check_key(enc, key, label) {
	if (enc == 'none')
		return null;
	if (type(key) != 'string' || key == '')
		return `${label}不能为空`;
	if (length(key) < 8 || length(key) > 63)
		return `${label}长度需为 8–63 位（WPA 密码要求）`;
	for (let i = 0; i < length(key); i++) {
		let c = ord(key, i);
		if (c < 32 || c > 126)
			return `${label}只能包含可见 ASCII 字符`;
		if (c == 34)
			return `${label}不能包含双引号`;
	}
	return null;
}

function ip_parse(s) {
	if (type(s) != 'string')
		return null;
	let m = match(s, /^([0-9]{1,3})[.]([0-9]{1,3})[.]([0-9]{1,3})[.]([0-9]{1,3})$/);
	if (!m)
		return null;
	let o = [];
	for (let i = 1; i <= 4; i++) {
		let v = int(m[i]);
		if (v === null || v < 0 || v > 255)
			return null;
		push(o, v);
	}
	return o;
}

function ip_int(o) {
	return (((o[0] * 256 + o[1]) * 256 + o[2]) * 256 + o[3]);
}

function ip_str(o) {
	return `${o[0]}.${o[1]}.${o[2]}.${o[3]}`;
}

// 校验并规范化 apply 的 payload，返回 { cfg } 或 { error }
function normalize_payload(payload) {
	let p = null;
	if (type(payload) == 'string') {
		try { p = json(payload); } catch { p = null; }
	} else if (type(payload) == 'object') {
		p = payload;
	}
	if (type(p) != 'object')
		return { error: '参数格式错误' };

	let mode = p.mode;
	if (!in_array(MODES, mode))
		return { error: '请选择中继模式（relay 或 wds）' };

	let radios = radio_names();
	let has_radio = (name) => {
		if (type(name) != 'string' || !match(name, /^[A-Za-z0-9_]+$/))
			return false;
		for (let r in radios)
			if (r == name)
				return true;
		return false;
	};

	if (!has_radio(p.up_radio))
		return { error: '上行射频无效' };

	let e = check_ssid(p.up_ssid, '上级 Wi-Fi 名称');
	if (e != null)
		return { error: e };
	if (!in_array(ENC_LIST, p.up_enc))
		return { error: '上级 Wi-Fi 加密方式无效' };
	if (p.up_enc == 'sae' && mode == 'wds')
		return { error: 'WDS 模式建议使用 WPA2-PSK（WPA3-SAE 在部分驱动上无法启用 4 地址模式）' };
	e = check_key(p.up_enc, p.up_key, '上级 Wi-Fi 密码');
	if (e != null)
		return { error: e };

	// 下行 AP 可选：down_enable=false 表示不新建下行 AP，沿用本机原有 AP；
	// 兼容旧前端（没有 down_enable 字段）：传了非空 down_ssid 时视为要新建
	let down_enable = (type(p.down_enable) == 'bool') ? p.down_enable
		: (type(p.down_ssid) == 'string' && trim(p.down_ssid) != '');
	let down_radio = '', down_ssid = '', down_enc = 'none', down_key = '';
	if (down_enable) {
		if (!has_radio(p.down_radio))
			return { error: '下行射频无效（新建下行 AP 时需要选择射频）' };
		e = check_ssid(p.down_ssid, '终端 Wi-Fi 名称');
		if (e != null)
			return { error: e };
		if (!in_array(ENC_LIST, p.down_enc))
			return { error: '终端 Wi-Fi 加密方式无效' };
		e = check_key(p.down_enc, p.down_key, '终端 Wi-Fi 密码');
		if (e != null)
			return { error: e };
		if (p.up_radio == p.down_radio && p.up_ssid == p.down_ssid)
			return { error: '同一射频上，上行与下行 Wi-Fi 名称不能相同' };
		down_radio = p.down_radio;
		down_ssid = trim(p.down_ssid);
		down_enc = p.down_enc;
		down_key = (p.down_enc == 'none') ? '' : p.down_key;
	}

	let ip = ip_parse(p.ip);
	if (!ip)
		return { error: '本机管理 IP 格式不正确' };
	let gw = ip_parse(p.gateway);
	if (!gw)
		return { error: '上级网关 IP 格式不正确' };

	let prefix = int(p.prefix ?? 24);
	if (prefix === null || prefix < 8 || prefix > 30)
		return { error: '子网掩码前缀需在 8–30 之间' };

	let ipn = ip_int(ip);
	let gwn = ip_int(gw);
	if (ipn == gwn)
		return { error: '本机管理 IP 不能与上级网关相同' };

	let size = 1 << (32 - prefix);
	let net = ipn - (ipn % size);
	if ((gwn - (gwn % size)) != net)
		return { error: '本机管理 IP 与上级网关不在同一网段' };
	if (ipn == net || ipn == net + size - 1)
		return { error: '本机管理 IP 不能是网络地址或广播地址' };
	if (gwn == net || gwn == net + size - 1)
		return { error: '上级网关 IP 不能是网络地址或广播地址' };

	return {
		cfg: {
			mode: mode,
			up_radio: p.up_radio,
			up_ssid: trim(p.up_ssid),
			up_enc: p.up_enc,
			up_key: (p.up_enc == 'none') ? '' : p.up_key,
			down_enable: down_enable,
			down_radio: down_radio,
			down_ssid: down_ssid,
			down_enc: down_enc,
			down_key: down_key,
			ip: ip_str(ip),
			prefix: prefix,
			gateway: ip_str(gw)
		}
	};
}

/* ------------------------------------------------------------------ 脚本生成 */

function emit_header(L, action, mode) {
	push(L, '#!/bin/sh');
	push(L, `# luci-app-wifirelay ${action} script (mode=${mode ?? ''}) generated at ${time()}`);
	push(L, `RUN=${shq(RUN_DIR)}`);
	push(L, `ACTION=${shq(action)}`);
	push(L, 'exec >>"$RUN/apply.log" 2>&1');
	push(L, 'log() { echo "[wifirelay] $(date \'+%H:%M:%S\') $*"; }');
	push(L, 'fail() { log "FAIL: $1"; printf \'ok=0\\naction=%s\\nlinked=0\\nerror=%s\\ntime=%s\\n\' "$ACTION" "$1" "$(date +%s)" > "$RUN/result"; rm -f "$RUN/running"; exit 1; }');
	push(L, 'finish() { printf \'ok=1\\naction=%s\\nlinked=%s\\nerror=\\ntime=%s\\n\' "$ACTION" "${LINKED:-0}" "$(date +%s)" > "$RUN/result"; rm -f "$RUN/running"; log "done ok=1 linked=${LINKED:-0}"; }');
	push(L, '');
	push(L, 'STOCK=' + shq(STOCK_DIR));
	push(L, 'mkdir -p "$STOCK"');
	push(L, 'for f in wireless network dhcp firewall; do');
	push(L, '\t[ -f "$STOCK/$f" ] || cp -a "/etc/config/$f" "$STOCK/$f" || fail "backup $f failed"');
	push(L, 'done');
	push(L, '');
}

// 首次应用前备份（RPC 里同步做，保证备份先于任何改动）
function backup_stock() {
	if (!ensure_dir(STOCK_DIR))
		return false;
	for (let f in [ 'wireless', 'network', 'dhcp', 'firewall' ]) {
		let dst = `${STOCK_DIR}/${f}`;
		if (stat(dst))
			continue;
		let r = run([ 'cp', '-a', `/etc/config/${f}`, dst ]);
		if (r.code != 0)
			return false;
	}
	return true;
}

// 读取首次应用前备份里的 disabled 原始值：true / false；备份中没有该接口则 null
function stock_disabled(sid) {
	let r0 = run([ 'uci', '-c', STOCK_DIR, '-q', 'get', `wireless.${sid}` ]);
	if (r0.code != 0 || trim(r0.out) == '')
		return null;
	let r = run([ 'uci', '-c', STOCK_DIR, '-q', 'get', `wireless.${sid}.disabled` ]);
	return (r.code == 0 && trim(r.out) == '1');
}

// 其它 STA/AP 接口的 disabled 归属：
//   先以首次应用前备份里的原始状态为基准（把上一次应用停用的原有 AP 恢复回来），
//   再停用与本次配置冲突的接口：上行射频上的 STA/AP；新建下行 AP 时，下行射频上的 AP。
//   备份里没有的接口（之后手工新增的）只在冲突时停用，其余情况不动。
function disable_other_ifaces(L, cfg) {
	let sids = iface_sections();
	for (let s in sids) {
		if (s == 'wifirelay_sta' || s == 'wifirelay_ap')
			continue;
		let cur_dis = (uget('wireless', s, 'disabled') == '1');
		let dev = uget('wireless', s, 'device');
		let mode = uget('wireless', s, 'mode');
		let hit = false;
		if (dev == cfg.up_radio && (mode == 'sta' || mode == 'ap'))
			hit = true;
		if (cfg.down_enable && dev == cfg.down_radio && mode == 'ap')
			hit = true;

		let sd = stock_disabled(s);
		if (sd != null) {
			let want_dis = sd || hit;
			if (want_dis && !cur_dis)
				push(L, uc([ 'uci', '-q', 'set', `wireless.${s}.disabled=1` ]));
			else if (!want_dis && cur_dis)
				push(L, uc([ 'uci', '-q', 'delete', `wireless.${s}.disabled` ]));
			continue;
		}
		if (hit && !cur_dis)
			push(L, uc([ 'uci', '-q', 'set', `wireless.${s}.disabled=1` ]));
	}
}

function build_apply_script(cfg) {
	let L = [];
	let mode = cfg.mode;

	emit_header(L, 'apply', mode);
	push(L, `MODE=${mode}`);

	push(L, `log "apply start: mode=${mode} up_radio=${cfg.up_radio} down=${cfg.down_enable ? cfg.down_radio : 'existing-aps'} mgmt=${cfg.ip}/${cfg.prefix} gw=${cfg.gateway}"`);
	push(L, '[ -f /etc/config/wireless ] || fail "missing /etc/config/wireless"');
	push(L, '[ -n "$(uci -q get network.lan)" ] || fail "missing network.lan"');
	push(L, '');

	push(L, '# --- 停用会冲突的旧接口 ---');
	disable_other_ifaces(L, cfg);
	push(L, '');

	push(L, '# --- 无线：上行 STA ---');
	push(L, uc([ 'uci', '-q', 'delete', 'wireless.wifirelay_sta' ]));
	push(L, uc([ 'uci', '-q', 'delete', 'wireless.wifirelay_ap' ]));
	push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta=wifi-iface' ]));
	push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_sta.device=${cfg.up_radio}` ]));
	push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta.mode=sta' ]));
	push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_sta.ssid=${cfg.up_ssid}` ]));
	push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_sta.encryption=${cfg.up_enc}` ]));
	if (cfg.up_enc != 'none')
		push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_sta.key=${cfg.up_key}` ]));
	if (mode == 'relay') {
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta.network=wifirelay_wwan' ]));
	} else {
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta.network=lan' ]));
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta.wds=1' ]));
	}
	push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_sta.disabled=0' ]));
	push(L, '');

	if (cfg.down_enable) {
		push(L, '# --- 无线：下行 AP（新建 wifirelay_ap） ---');
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_ap=wifi-iface' ]));
		push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_ap.device=${cfg.down_radio}` ]));
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_ap.mode=ap' ]));
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_ap.network=lan' ]));
		push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_ap.ssid=${cfg.down_ssid}` ]));
		push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_ap.encryption=${cfg.down_enc}` ]));
		if (cfg.down_enc != 'none')
			push(L, uc([ 'uci', '-q', 'set', `wireless.wifirelay_ap.key=${cfg.down_key}` ]));
		push(L, uc([ 'uci', '-q', 'set', 'wireless.wifirelay_ap.disabled=0' ]));
	} else {
		push(L, '# --- 无线：不新建下行 AP，沿用本机原有 AP（wifirelay_ap 已在上方删除） ---');
	}
	push(L, '');

	push(L, '# --- 网络：lan 改为同网段静态地址，关闭 DHCP ---');
	push(L, uc([ 'uci', '-q', 'set', 'network.lan.proto=static' ]));
	push(L, uc([ 'uci', '-q', 'set', `network.lan.ipaddr=${cfg.ip}/${cfg.prefix}` ]));
	push(L, uc([ 'uci', '-q', 'delete', 'network.lan.netmask' ]));
	push(L, uc([ 'uci', '-q', 'set', `network.lan.gateway=${cfg.gateway}` ]));
	push(L, uc([ 'uci', '-q', 'delete', 'network.lan.dns' ]));
	push(L, uc([ 'uci', '-q', 'add_list', `network.lan.dns=${cfg.gateway}` ]));
	push(L, '');

	if (mode == 'relay') {
		push(L, '# --- relayd 伪桥接：wwan(DHCP) + relay(lan ↔ wwan) ---');
		push(L, uc([ 'uci', '-q', 'delete', 'network.wifirelay_wwan' ]));
		push(L, uc([ 'uci', '-q', 'delete', 'network.wifirelay_relay' ]));
		push(L, uc([ 'uci', '-q', 'set', 'network.wifirelay_wwan=interface' ]));
		push(L, uc([ 'uci', '-q', 'set', 'network.wifirelay_wwan.proto=dhcp' ]));
		push(L, uc([ 'uci', '-q', 'set', 'network.wifirelay_relay=interface' ]));
		push(L, uc([ 'uci', '-q', 'set', 'network.wifirelay_relay.proto=relay' ]));
		push(L, uc([ 'uci', '-q', 'add_list', 'network.wifirelay_relay.network=lan' ]));
		push(L, uc([ 'uci', '-q', 'add_list', 'network.wifirelay_relay.network=wifirelay_wwan' ]));
	} else {
		push(L, '# --- WDS：STA 直接并入 br-lan，删除 relayd 相关接口 ---');
		push(L, uc([ 'uci', '-q', 'delete', 'network.wifirelay_wwan' ]));
		push(L, uc([ 'uci', '-q', 'delete', 'network.wifirelay_relay' ]));
	}
	push(L, '');

	push(L, '# --- DHCP：关闭 lan 的 DHCPv4/DHCPv6/RA ---');
	push(L, uc([ 'uci', '-q', 'set', 'dhcp.lan.ignore=1' ]));
	push(L, uc([ 'uci', '-q', 'set', 'dhcp.lan.dhcpv4=disabled' ]));
	push(L, uc([ 'uci', '-q', 'set', 'dhcp.lan.dhcpv6=disabled' ]));
	push(L, uc([ 'uci', '-q', 'set', 'dhcp.lan.ra=disabled' ]));
	push(L, '');

	push(L, '# --- 防火墙：仅 relay 模式把 wifirelay_wwan 放进 wan 区域 ---');
	let wz = find_wan_zone();
	if (wz) {
		push(L, uc([ 'uci', '-q', 'del_list', `firewall.${wz}.network=wifirelay_wwan` ]));
		if (mode == 'relay')
			push(L, uc([ 'uci', '-q', 'add_list', `firewall.${wz}.network=wifirelay_wwan` ]));
	} else {
		push(L, 'log "warning: firewall wan zone not found, skip"');
	}
	push(L, '');

	push(L, 'uci commit wireless || fail "uci commit wireless"');
	push(L, 'uci commit network || fail "uci commit network"');
	push(L, 'uci commit dhcp || fail "uci commit dhcp"');
	push(L, 'uci commit firewall || fail "uci commit firewall"');
	push(L, 'sync');
	push(L, 'sleep 2');
	push(L, '');
	push(L, 'log "reloading wifi/network/firewall/dnsmasq/odhcpd/relayd"');
	push(L, 'wifi reload >/dev/null 2>&1');
	push(L, '/etc/init.d/network reload >/dev/null 2>&1');
	push(L, '/etc/init.d/firewall reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/dnsmasq ] && /etc/init.d/dnsmasq reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/odhcpd ] && /etc/init.d/odhcpd reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/relayd ] && /etc/init.d/relayd reload >/dev/null 2>&1');
	push(L, '');
	push(L, '# --- 等待上级连接建立（最多约 40 秒） ---');
	push(L, 'sleep 6');
	push(L, 'LINKED=0');
	push(L, 'STA=""');
	push(L, 'IPV4=""');
	push(L, 'i=0');
	push(L, 'while [ $i -lt 18 ]; do');
	push(L, '\ti=$((i + 1))');
	push(L, '\tSTA=$(iw dev 2>/dev/null | awk \'/Interface /{n=$2} /type managed/{print n; exit}\')');
	push(L, '\tif [ -n "$STA" ] && iw dev "$STA" link 2>/dev/null | grep -q "Connected to"; then');
	push(L, '\t\tif [ "$MODE" = "wds" ]; then LINKED=1; break; fi');
	push(L, '\t\tIPV4=$(ubus call network.interface.wifirelay_wwan status 2>/dev/null | jsonfilter -e \'@["ipv4-address"][0].address\' 2>/dev/null)');
	push(L, '\t\tif [ -n "$IPV4" ]; then LINKED=1; break; fi');
	push(L, '\tfi');
	push(L, '\tsleep 2');
	push(L, 'done');
	push(L, '[ -x /etc/init.d/relayd ] && /etc/init.d/relayd reload >/dev/null 2>&1');
	push(L, 'log "verify: linked=$LINKED sta_if=$STA wwan_ip=$IPV4"');
	push(L, 'finish');
	push(L, '');
	return join('\n', L);
}

function build_restore_script() {
	let L = [];
	emit_header(L, 'restore', '');
	push(L, 'log "restore start"');
	push(L, 'for f in wireless network dhcp firewall; do');
	push(L, '\t[ -f "$STOCK/$f" ] || fail "missing backup: $f"');
	push(L, 'done');
	push(L, 'for f in wireless network dhcp firewall; do');
	push(L, '\tcp -a "$STOCK/$f" "/etc/config/$f" || fail "restore $f failed"');
	push(L, 'done');
	push(L, `rm -f ${shq(SETTINGS_FILE)}`);
	push(L, 'sync');
	push(L, 'sleep 2');
	push(L, 'log "reloading to restored config"');
	push(L, 'wifi reload >/dev/null 2>&1');
	push(L, '/etc/init.d/network reload >/dev/null 2>&1');
	push(L, '/etc/init.d/firewall reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/dnsmasq ] && /etc/init.d/dnsmasq reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/odhcpd ] && /etc/init.d/odhcpd reload >/dev/null 2>&1');
	push(L, '[ -x /etc/init.d/relayd ] && /etc/init.d/relayd reload >/dev/null 2>&1');
	push(L, 'sleep 2');
	push(L, 'LINKED=0');
	push(L, 'printf \'ok=1\\naction=%s\\nrestored=1\\nlinked=0\\nerror=\\ntime=%s\\n\' "$ACTION" "$(date +%s)" > "$RUN/result"');
	push(L, 'rm -f "$RUN/running"');
	push(L, 'log "restore done"');
	push(L, '');
	return join('\n', L);
}

function build_host_wds_script(enable) {
	let L = [];
	emit_header(L, 'host_wds', '');
	push(L, `ENABLE=${enable ? 1 : 0}`);
	push(L, `log "set host wds enable=$ENABLE"`);
	push(L, 'for s in $(uci -q show wireless | sed -n "s/^wireless[.]([^.=]*)=wifi-iface$/\\1/p"); do');
	push(L, '\t[ "$(uci -q get wireless.$s.mode)" = "ap" ] || continue');
	push(L, '\t[ "$(uci -q get wireless.$s.disabled)" = "1" ] && continue');
	push(L, '\tif [ "$ENABLE" = "1" ]; then');
	push(L, '\t\tuci -q set wireless.$s.wds=1');
	push(L, '\t\tlog "wds on: $s"');
	push(L, '\telse');
	push(L, '\t\tuci -q delete wireless.$s.wds');
	push(L, '\t\tlog "wds off: $s"');
	push(L, '\tfi');
	push(L, 'done');
	push(L, 'uci commit wireless || fail "uci commit wireless"');
	push(L, 'sleep 2');
	push(L, 'wifi reload >/dev/null 2>&1');
	push(L, 'sleep 4');
	push(L, 'LINKED=0');
	push(L, 'finish');
	push(L, '');
	return join('\n', L);
}

/* ------------------------------------------------------------------ 任务启动 */

function launch(action, script_text) {
	if (!ensure_dir(RUN_DIR))
		return { ok: false, error: '无法创建运行目录 /var/run/wifirelay' };

	try { writefile(LOG_FILE, ''); } catch { }
	try { writefile(RESULT_FILE, ''); } catch { }
	try { writefile(WORK_SCRIPT, script_text); } catch { }
	if (!stat(WORK_SCRIPT))
		return { ok: false, error: '写入任务脚本失败' };
	try { chmod(WORK_SCRIPT, 493); } catch { }  // 0755
	try { writefile(RUNNING_FILE, action); } catch { }

	let rc = system([ 'start-stop-daemon', '-S', '-b', '-x', WORK_SCRIPT ]);
	if (rc != 0) {
		try { unlink(RUNNING_FILE); } catch { }
		return { ok: false, error: `启动后台任务失败（rc=${rc}）` };
	}
	return { ok: true, started: true, action: action };
}

function job_running() {
	let st = stat(RUNNING_FILE);
	if (!st)
		return false;
	if (time() - (st.mtime ?? 0) > JOB_TIMEOUT) {
		try { unlink(RUNNING_FILE); } catch { }
		return false;
	}
	return true;
}

/* ------------------------------------------------------------------ apply / preview */

function try_prepare(payload) {
	let n = normalize_payload(payload);
	if (n.error)
		return { error: n.error };
	let cfg = n.cfg;
	if (cfg.mode == 'relay' && !stat(RELAYD_BIN))
		return { error: '未安装 relayd：请先执行 opkg update && opkg install relayd' };
	return { cfg: cfg };
}

function api_preview(payload) {
	let r = try_prepare(payload);
	if (r.error)
		return { ok: false, error: r.error };
	return {
		ok: true,
		mode: r.cfg.mode,
		script: (r.cfg.mode == 'relay' || r.cfg.mode == 'wds') ? build_apply_script(r.cfg) : ''
	};
}

function api_apply(payload) {
	if (job_running())
		return { ok: false, error: '已有任务在执行，请等待完成后再试' };
	let r = try_prepare(payload);
	if (r.error)
		return { ok: false, error: r.error };
	let cfg = r.cfg;

	// 先备份首次应用前的原始配置（已存在则不覆盖）
	if (!backup_stock())
		return { ok: false, error: '备份 /etc/config 配置失败，已中止' };

	if (!ensure_dir(ETC_DIR))
		return { ok: false, error: '无法创建 /etc/wifirelay' };
	try {
		writefile(SETTINGS_FILE, sprintf('%J\n', cfg));
		chmod(SETTINGS_FILE, 384);  // 0600
	} catch { }

	let res = launch('apply', build_apply_script(cfg));
	if (!res.ok)
		return res;
	res.mode = cfg.mode;
	res.mgmt = cfg.ip;
	return res;
}

function api_restore() {
	if (job_running())
		return { ok: false, error: '已有任务在执行，请等待完成后再试' };
	if (!stat(`${STOCK_DIR}/wireless`))
		return { ok: false, error: '没有可还原的备份（尚未应用过中继配置）' };
	return launch('restore', build_restore_script());
}

function api_host_wds(payload) {
	if (job_running())
		return { ok: false, error: '已有任务在执行，请等待完成后再试' };
	let p = null;
	if (type(payload) == 'string') {
		try { p = json(payload); } catch { p = null; }
	} else if (type(payload) == 'object') {
		p = payload;
	}
	if (type(p) != 'object' || type(p.enable) != 'bool')
		return { ok: false, error: '参数错误：enable 需为布尔值' };
	return launch('host_wds', build_host_wds_script(p.enable));
}

/* ------------------------------------------------------------------ 导出 */

const methods = {
	status:       { args: {},                   call: () => api_status() },
	scan:         { args: { device: '' },       call: (req) => api_scan(req.args.device) },
	apply:        { args: { payload: '' },      call: (req) => api_apply(req.args.payload) },
	restore:      { args: {},                   call: () => api_restore() },
	set_host_wds: { args: { payload: '' },      call: (req) => api_host_wds(req.args.payload) },
	preview:      { args: { payload: '' },      call: (req) => api_preview(req.args.payload) }
};

const exported = { 'luci.wifirelay': methods };

// CLI 自测模式：ucode luci.wifirelay.uc status
//               ucode luci.wifirelay.uc scan radio0
//               ucode luci.wifirelay.uc preview '{"mode":"relay",...}'
if (trim(readfile('/proc/self/comm') ?? '') != 'rpcd') {
	let argv = ARGV ?? [];
	if (!length(argv)) {
		print('usage: luci.wifirelay.uc <status|scan|preview|apply|restore|set_host_wds> [arg]\n');
		print('methods: ', keys(methods), '\n');
		exit(1);
	}
	let name = argv[0];
	if (!methods[name]) {
		print(`unknown method: ${name}\n`);
		exit(1);
	}
	let arg = argv[1];
	let out;
	if (name == 'scan')
		out = methods.scan.call({ args: { device: arg ?? '' } });
	else if (name == 'apply' || name == 'preview' || name == 'set_host_wds')
		out = methods[name].call({ args: { payload: arg ?? '' } });
	else
		out = methods[name].call({ args: {} });
	print(sprintf('%J\n', out));
	exit(0);
}

return exported;
