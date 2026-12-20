'use strict';
'require view';
'require rpc';
'require ui';
'require dom';

/*
 * 无线中继（relayd 伪桥接 / WDS 真桥接）LuCI 页面
 *
 * 后端：/usr/share/rpcd/ucode/luci.wifirelay.uc（ubus 对象 luci.wifirelay）
 *   status / scan / apply / restore / set_host_wds
 *
 * 应用与还原由后台脚本执行（会重启 wireless/network），当前页面可能因管理 IP
 * 变化而断开；这里只负责表单、扫描选网和轮询任务日志。
 */

var callStatus = rpc.declare({ object: 'luci.wifirelay', method: 'status' });
var callScan = rpc.declare({ object: 'luci.wifirelay', method: 'scan', params: [ 'device' ] });
var callApply = rpc.declare({ object: 'luci.wifirelay', method: 'apply', params: [ 'payload' ] });
var callRestore = rpc.declare({ object: 'luci.wifirelay', method: 'restore' });
var callHostWds = rpc.declare({ object: 'luci.wifirelay', method: 'set_host_wds', params: [ 'payload' ] });

var ENC_OPTIONS = [
	[ 'psk2', 'WPA2-PSK（推荐）' ],
	[ 'psk-mixed', 'WPA/WPA2-PSK 混合' ],
	[ 'psk', 'WPA-PSK' ],
	[ 'sae', 'WPA3-SAE' ],
	[ 'none', '开放（无密码）' ]
];

var DOWN_MODE_OPTIONS = [
	[ 'existing', '不设置下行（沿用本机原有 AP，默认）' ],
	[ 'custom', '新建下行 AP（填写 SSID / 加密 / 密码）' ]
];

var PREFIX_OPTIONS = [
	[ '24', '255.255.255.0（/24）' ],
	[ '16', '255.255.0.0（/16）' ],
	[ '23', '255.255.254.0（/23）' ],
	[ '25', '255.255.255.128（/25）' ],
	[ '26', '255.255.255.192（/26）' ],
	[ '22', '255.255.252.0（/22）' ],
	[ '8', '255.0.0.0（/8）' ]
];

var ACTION_LABEL = {
	apply: '应用无线中继配置',
	restore: '还原为应用前配置',
	host_wds: '更新 WDS 接入开关'
};

var MODE_HINT = {
	relay: 'relayd 伪桥接（通用）：上级路由是任意品牌都行；用户态转发 DHCP/ARP。IPv6 不通，单频中继速率减半。上下行建议分属不同射频（如 2.4G 连上级、5G 发终端）。',
	wds: 'WDS 真桥接（4 地址）：二层桥接，IPv6 可过，性能更好；但上级 AP 必须同样开启 WDS（wds=1）且用相同的 WPA2 加密与密码，部分原厂固件/驱动不支持。'
};

function toast(msg, kind) {
	ui.addNotification(null, E('p', {}, msg), kind || 'info');
}

function rpcErr(res) {
	if (res && res.error) return res.error;
	if (res && res.body && res.body.error) return res.body.error;
	return '未知错误';
}

function trim(s) {
	return String(s == null ? '' : s).replace(/^\s+|\s+$/g, '');
}

function isIpv4(s) {
	return /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/.test(s);
}

function suggestIp(gw) {
	if (!isIpv4(gw)) return '';
	var p = gw.split('.');
	p[3] = (p[3] === '2') ? '3' : '2';
	return p.join('.');
}

/* 选项既支持 [value, label] 二元组（ENC_OPTIONS / PREFIX_OPTIONS），也支持 { value, label } 对象 */
function optVal(o) {
	return Array.isArray(o) ? o[0] : o.value;
}

function optLabel(o) {
	return Array.isArray(o) ? o[1] : o.label;
}

function makeSelect(options, cur) {
	var s = E('select', { 'class': 'cbi-input-select' });
	options.forEach(function(o) {
		s.appendChild(E('option', { value: String(optVal(o)) }, optLabel(o)));
	});
	cur = String(cur == null ? '' : cur);
	for (var i = 0; i < options.length; i++) {
		if (String(optVal(options[i])) === cur) {
			s.value = String(optVal(options[i]));
			break;
		}
	}
	return s;
}

function encLabel(v) {
	for (var i = 0; i < ENC_OPTIONS.length; i++)
		if (ENC_OPTIONS[i][0] === v) return ENC_OPTIONS[i][1];
	return v;
}

function fld(label, ctrl, help) {
	var kids = [ E('div', { 'class': 'wr-label' }, label), ctrl ];
	if (help) kids.push(E('div', { 'class': 'wr-help' }, help));
	return E('div', { 'class': 'wr-field' }, kids);
}

return view.extend({
	load: function() {
		return callStatus().catch(function() { return {}; });
	},

	render: function(data) {
		var self = this;
		this.st = data || {};
		this.startTime = Date.now() / 1000;
		this.pendingAction = null;
		this.fails = 0;
		this.hostSig = '';
		this.timer = null;

		document.head.appendChild(E('link', {
			rel: 'stylesheet',
			type: 'text/css',
			href: L.resource('wifirelay.css')
		}));

		var st = this.st;
		var settings = st.settings || {};
		var radios = st.radios || [];
		var radioOpts = radios.map(function(r) {
			return { value: r.name, label: r.label + (r.up ? '' : '（射频未启动）') };
		});
		if (!radioOpts.length) radioOpts = [ { value: 'radio0', label: '2.4 GHz · radio0' } ];

		function pickRadio(cur, fallback) {
			for (var i = 0; i < radioOpts.length; i++)
				if (radioOpts[i].value === cur) return cur;
			return fallback;
		}

		var mode = (st.mode && st.mode !== 'none') ? st.mode : (settings.mode === 'wds' ? 'wds' : 'relay');
		var upRadio = pickRadio(settings.up_radio, radioOpts[0].value);
		var downRadio = pickRadio(settings.down_radio, upRadio);
		var gateway = settings.gateway || st.lan && st.lan.gateway || '';
		var ip = settings.ip || suggestIp(gateway);
		var prefix = String(settings.prefix || 24);
		/* 下行 AP 可选：旧版设置里没有 down_enable 时，有 down_ssid 视为「新建下行」 */
		var downEnable = (typeof settings.down_enable === 'boolean') ? settings.down_enable : !!settings.down_ssid;

		/* ---------------- 控件 ---------------- */

		var selUpRadio = makeSelect(radioOpts, upRadio);
		var inUpSsid = E('input', { type: 'text', 'class': 'cbi-input-text wr-grow', placeholder: '上级路由的 Wi-Fi 名称（区分大小写）', maxlength: '32' });
		inUpSsid.value = settings.up_ssid || '';
		var btnScan = E('button', { type: 'button', 'class': 'btn cbi-button' }, [ '扫描附近 Wi-Fi' ]);
		var selUpEnc = makeSelect(ENC_OPTIONS, settings.up_enc || 'psk2');
		var inUpKey = E('input', { type: 'password', 'class': 'cbi-input-text', placeholder: '8–63 位；开放网络留空', autocomplete: 'new-password', maxlength: '63' });
		inUpKey.value = (settings.up_enc && settings.up_enc !== 'none') ? (settings.up_key || '') : '';

		var selDownRadio = makeSelect(radioOpts, downRadio);
		var inDownSsid = E('input', { type: 'text', 'class': 'cbi-input-text', placeholder: '终端连接本机时看到的 Wi-Fi 名称', maxlength: '32' });
		inDownSsid.value = settings.down_ssid || '';
		var selDownEnc = makeSelect(ENC_OPTIONS, settings.down_enc || 'psk2');
		var inDownKey = E('input', { type: 'password', 'class': 'cbi-input-text', placeholder: '8–63 位；开放网络留空', autocomplete: 'new-password', maxlength: '63' });
		inDownKey.value = (settings.down_enc && settings.down_enc !== 'none') ? (settings.down_key || '') : '';
		var selDownMode = makeSelect(DOWN_MODE_OPTIONS, downEnable ? 'custom' : 'existing');
		this.downFieldsBox = E('div', { 'class': 'wr-grid wr-down-fields' }, [
			fld('下行射频', selDownRadio, '与上行同一射频时，下行 AP 会共用信道并降为半速；双频机建议上/下行分开射频。'),
			fld('终端 Wi-Fi 名称（SSID）', inDownSsid, null),
			fld('终端加密方式', selDownEnc, null),
			fld('终端 Wi-Fi 密码', inDownKey, '密码需 8–63 位。')
		]);
		this.downHint = E('div', { 'class': 'wr-help' });

		var inGw = E('input', { type: 'text', 'class': 'cbi-input-text', placeholder: '例如 192.168.10.1' });
		inGw.value = gateway;
		var inIp = E('input', { type: 'text', 'class': 'cbi-input-text', placeholder: '例如 192.168.10.2' });
		inIp.value = ip;
		var selPrefix = makeSelect(PREFIX_OPTIONS, prefix);

		this.form = {
			mode: mode,
			up_radio: selUpRadio, up_ssid: inUpSsid, up_enc: selUpEnc, up_key: inUpKey,
			down_mode: selDownMode, down_radio: selDownRadio, down_ssid: inDownSsid, down_enc: selDownEnc, down_key: inDownKey,
			gateway: inGw, ip: inIp, prefix: selPrefix
		};
		selDownMode.addEventListener('change', function() {
			self.setDownMode(selDownMode.value === 'custom');
		});
		this.setDownMode(downEnable);

		/* 上行射频变化时，如果下行射频原来跟着上行，就一起跟着变 */
		var trackDown = (selDownRadio.value === selUpRadio.value);
		selUpRadio.addEventListener('change', function() {
			if (trackDown) selDownRadio.value = selUpRadio.value;
			self.updateRadioHint();
		});
		selDownRadio.addEventListener('change', function() {
			trackDown = (selDownRadio.value === selUpRadio.value);
			self.updateRadioHint();
		});
		inGw.addEventListener('change', function() {
			if (!trim(inIp.value) && isIpv4(trim(inGw.value)))
				inIp.value = suggestIp(trim(inGw.value));
		});

		/* 模式选择卡片 */
		this.modeCards = {};
		var modeRadios = {};
		function modeCard(val, title, desc) {
			var input = E('input', { type: 'radio', name: 'wr_mode', value: val });
			if (val === mode) input.checked = true;
			modeRadios[val] = input;
			var label = E('label', { 'class': 'wr-mode-card' + (val === mode ? ' active' : '') }, [
				input,
				E('div', { 'class': 'wr-mode-body' }, [
					E('div', { 'class': 'wr-mode-title' }, title),
					E('div', { 'class': 'wr-mode-desc' }, desc)
				])
			]);
			label.addEventListener('change', function() {
				if (input.checked) self.setMode(val);
			});
			self.modeCards[val] = label;
			return label;
		}

		this.modeHint = E('div', { 'class': 'wr-help wr-mode-hint' }, MODE_HINT[mode]);

		/* WDS 上级机开关卡片 */
		this.wdsBody = E('div', { 'class': 'wr-wds-body' });
		this.wdsBox = E('div', { 'class': 'wr-card' }, [
			E('h3', {}, '允许 WDS 接入（本机作为上级 / WDS 服务端）'),
			E('div', { 'class': 'wr-help' }, '如果上级路由也是 OpenWrt/ImmortalWrt：在上级机上安装本插件并打开下面的开关（给它的 AP 接口加 wds=1），中继机才能用「WDS 真桥接」连上来。仅 WDS 模式需要；relayd 模式无需设置。'),
			this.wdsBody
		]);
		this.wdsBox.style.display = (mode === 'wds') ? '' : 'none';

		/* 状态与任务区 */
		this.statusBox = E('div', { 'class': 'wr-card wr-status-card' });
		this.jobBox = E('div', { 'class': 'wr-job' });

		/* 底部操作栏 */
		this.restoreBtn = E('button', {
			type: 'button',
			'class': 'btn cbi-button cbi-button-negative',
			'click': function() { self.onRestore(); }
		}, [ '还原为应用前配置' ]);
		this.restoreBtn.disabled = !st.backup;

		var actions = E('div', { 'class': 'wr-actions' }, [
			E('button', {
				type: 'button',
				'class': 'btn cbi-button cbi-button-action important',
				'click': function() { self.onApply(); }
			}, [ '应用并重启网络' ]),
			this.restoreBtn,
			E('button', {
				type: 'button',
				'class': 'btn cbi-button',
				'click': function() { self.manualRefresh(); }
			}, [ '刷新状态' ])
		]);

		btnScan.addEventListener('click', function() { self.openScan(); });

		var page = E('div', { 'class': 'wr-page' }, [
			E('h2', {}, '无线中继'),
			E('div', { 'class': 'cbi-map-descr' },
				'把本机设为无线中继：终端连接本机的下行 Wi-Fi，IP 由上级路由统一分配（与上级同网段）。支持 relayd 伪桥接（通用）与 WDS 真桥接两种模式；首次应用前自动备份原始配置，可随时一键还原。'),

			this.statusBox,
			this.jobBox,

			E('div', { 'class': 'wr-card' }, [
				E('h3', {}, '中继模式'),
				E('div', { 'class': 'wr-modes' }, [
					modeCard('relay', 'relayd 伪桥接（通用）', '上级路由是任意品牌都行；用户态转发 DHCP/ARP，IPv6 不通，单频中继速率减半。'),
					modeCard('wds', 'WDS 真桥接（4 地址）', '二层桥接、IPv6 可过、性能更好；要求上级 AP 也开启 WDS（wds=1）且加密为 WPA2-PSK。')
				]),
				this.modeHint
			]),

			E('div', { 'class': 'wr-card' }, [
				E('h3', {}, '① 上行：连接上级 Wi-Fi'),
				E('div', { 'class': 'wr-grid' }, [
					fld('上行射频', selUpRadio, null),
					fld('上级 Wi-Fi 名称（SSID）', E('div', { 'class': 'wr-inline' }, [ inUpSsid, btnScan ]), '点「扫描附近 Wi-Fi」可直接选取；隐藏网络请手工输入。'),
					fld('上级加密方式', selUpEnc, '上级是 WPA2/WPA3 混合时选 WPA2-PSK 或混合；WPA3-SAE 在 relayd 模式下可能连不上。'),
					fld('上级 Wi-Fi 密码', inUpKey, null)
				])
			]),

			E('div', { 'class': 'wr-card' }, [
				E('h3', {}, '② 下行：发射给终端（可选）'),
				E('div', { 'class': 'wr-field wr-down-mode' }, [
					E('div', { 'class': 'wr-label' }, '下行处理方式'),
					selDownMode,
					this.downHint
				]),
				this.downFieldsBox,
				E('div', { 'class': 'wr-help' }, '提示：上行射频上原有的 STA/AP 接口会被自动停用；只有选「新建下行 AP」时才会停用所选下行射频上原有的 AP。还原时恢复。')
			]),

			E('div', { 'class': 'wr-card' }, [
				E('h3', {}, '③ 管理地址（与上级同网段）'),
				E('div', { 'class': 'wr-grid' }, [
					fld('上级网关 IP', inGw, '上级路由的管理地址，例如 192.168.10.1。'),
					fld('本机管理 IP', inIp, '不能与上级网关或网内其它设备冲突；不能以 .0 / 广播地址结尾。'),
					fld('子网掩码', selPrefix, null)
				]),
				E('div', { 'class': 'wr-help' }, '应用后本机 LAN 改为上面的静态地址并关闭 DHCP 服务；终端连上后由上级路由分配同网段 IP，网关为上级网关。管理页面改用 http://本机管理IP/ 访问。')
			]),

			this.wdsBox,
			actions
		]);

		this.renderStatus();
		this.renderJob();
		this.renderHostWds();
		this.updateRadioHint();
		this.schedulePoll(6000);

		window.addEventListener('beforeunload', function() {
			if (self.timer) clearTimeout(self.timer);
		});

		return page;
	},

	/* ---------------- 交互 ---------------- */

	setDownMode: function(on) {
		this.downFieldsBox.style.display = on ? '' : 'none';
		this.downHint.textContent = on
			? '将新建（或覆盖）下行 AP：写入 wireless.wifirelay_ap（network=lan）；与上行 STA 同射频时共用信道、速率减半。'
			: '不新建下行 AP：本机原有的 AP（例如 2.4G 的原有 Wi-Fi）保持原样继续发射，终端连它们即可上网；仅自动停用与上行 STA 同射频的 AP。';
	},

	setMode: function(val) {
		var self = this;
		this.form.mode = val;
		Object.keys(this.modeCards).forEach(function(k) {
			self.modeCards[k].classList.toggle('active', k === val);
		});
		this.modeHint.textContent = MODE_HINT[val] || '';
		this.wdsBox.style.display = (val === 'wds') ? '' : 'none';
	},

	updateRadioHint: function() {
		/* 仅用于刷新提示文案，目前无动态内容，保留占位 */
	},

	collect: function() {
		var f = this.form;
		var downOn = f.down_mode.value === 'custom';
		return {
			mode: f.mode,
			up_radio: f.up_radio.value,
			up_ssid: trim(f.up_ssid.value),
			up_enc: f.up_enc.value,
			up_key: f.up_key.value,
			down_enable: downOn,
			down_radio: downOn ? f.down_radio.value : '',
			down_ssid: downOn ? trim(f.down_ssid.value) : '',
			down_enc: downOn ? f.down_enc.value : 'none',
			down_key: downOn ? f.down_key.value : '',
			gateway: trim(f.gateway.value),
			ip: trim(f.ip.value),
			prefix: parseInt(f.prefix.value, 10)
		};
	},

	validate: function(v) {
		if (!v.up_ssid) return '请填写上级 Wi-Fi 名称（可点「扫描附近 Wi-Fi」选取）';
		if (v.up_enc !== 'none' && (v.up_key.length < 8 || v.up_key.length > 63)) return '上级 Wi-Fi 密码需为 8–63 位';
		if (v.down_enable) {
			if (!v.down_ssid) return '请填写终端 Wi-Fi 名称（下行 SSID），或把下行改为「不设置下行」';
			if (v.down_enc !== 'none' && (v.down_key.length < 8 || v.down_key.length > 63)) return '终端 Wi-Fi 密码需为 8–63 位';
			if (v.up_radio === v.down_radio && v.up_ssid === v.down_ssid) return '同一射频上，上行与下行 Wi-Fi 名称不能相同';
		} else {
			/* 不新建下行：应用后至少要有 1 个不在上行射频上的已启用原有 AP，否则终端没有任何 Wi-Fi 可连 */
			var aps = (this.st && this.st.host_wds && this.st.host_wds.aps) || [];
			var usable = aps.filter(function(a) {
				return a.enabled && a.section !== 'wifirelay_ap' && a.section !== 'wifirelay_sta' && a.device !== v.up_radio;
			});
			if (!usable.length)
				return '已选「不设置下行」，但应用后本机没有可用的下行 AP（与上行同射频的原有 AP 会被停用）；请改为「新建下行 AP」';
		}
		if (!isIpv4(v.gateway)) return '请填写正确的上级网关 IP（例如 192.168.10.1）';
		if (!isIpv4(v.ip)) return '请填写正确的本机管理 IP（例如 192.168.10.2）';
		if (v.ip === v.gateway) return '本机管理 IP 不能与上级网关相同';
		return null;
	},

	openScan: function() {
		var self = this;
		var dev = this.form.up_radio.value;
		var box = E('div', { 'class': 'wr-scan' }, [
			E('div', { 'class': 'wr-scan-sub' }, '正在扫描 ' + dev + '，约需 5–10 秒…')
		]);
		ui.showModal('扫描上级 Wi-Fi（' + dev + '）', [
			box,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '关闭' ])
			])
		]);

		callScan(dev).then(function(res) {
			if (!res || res.ok === false) {
				dom.content(box, [ E('div', { 'class': 'wr-alert wr-alert-warn' }, '扫描失败：' + rpcErr(res)) ]);
				return;
			}
			var list = res.results || [];
			if (!list.length) {
				dom.content(box, [ E('div', { 'class': 'wr-muted' }, '没有扫描到可用的 Wi-Fi（上级可能太远，或该射频未启动）。') ]);
				return;
			}
			var rows = list.map(function(r) {
				var usable = (r.encryption !== 'unsupported');
				var btn = E('button', {
					'class': 'btn cbi-button' + (usable ? ' cbi-button-action' : ''),
					'click': function() { if (usable) self.pickScan(r); }
				}, [ usable ? '使用' : '不支持' ]);
				if (!usable) btn.disabled = true;
				return E('div', { 'class': 'wr-scan-row' }, [
					E('div', { 'class': 'wr-scan-main' }, [
						E('div', { 'class': 'wr-scan-ssid' }, r.ssid),
						E('div', { 'class': 'wr-scan-sub' }, '%s dBm · 信道 %s · %s'.format(r.signal, r.channel == null ? '?' : r.channel, r.desc))
					]),
					btn
				]);
			});
			dom.content(box, rows);
		}).catch(function(e) {
			dom.content(box, [ E('div', { 'class': 'wr-alert wr-alert-warn' }, '扫描失败：' + e) ]);
		});
	},

	pickScan: function(r) {
		var f = this.form;
		f.up_ssid.value = r.ssid;
		f.up_enc.value = r.encryption;
		f.up_key.value = '';
		ui.hideModal();
		try { f.up_key.focus(); } catch (e) { }
		toast('已填入「%s」，请输入上级 Wi-Fi 密码'.format(r.ssid), 'info');
	},

	onApply: function() {
		var self = this;
		if (this.st.job && this.st.job.running) {
			toast('任务正在执行，请等待完成后再试。', 'warning');
			return;
		}
		var v = this.collect();
		var err = this.validate(v);
		if (err) {
			toast(err, 'danger');
			return;
		}

		var body = [
			E('p', {}, '模式：' + (v.mode === 'wds' ? 'WDS 真桥接（4 地址）' : 'relayd 伪桥接（通用）')),
			E('p', {}, '上行：%s（%s，%s）'.format(v.up_ssid, v.up_radio, encLabel(v.up_enc))),
			(v.down_enable
				? E('p', {}, '下行：新建 %s（%s，%s）'.format(v.down_ssid, v.down_radio, encLabel(v.down_enc)))
				: E('p', {}, '下行：不新建，沿用本机原有 AP（原有 AP 保持原样）')),
			E('p', {}, '管理地址：http://%s/ （掩码 /%s，网关 %s）'.format(v.ip, v.prefix, v.gateway)),
			E('p', { 'class': 'wr-warn-text' }, '应用后本机 LAN 会改成上面的静态地址并关闭 DHCP，无线与网络会重启，当前页面会断开；请用新地址重新登录。'),
			(!this.st.backup ? E('p', { 'class': 'wr-muted' }, '首次应用会自动备份当前 wireless/network/dhcp/firewall 配置，可在本页一键还原。') : null)
		].filter(function(x) { return x != null; });

		ui.showModal('确认应用无线中继', [
			E('div', { 'class': 'wr-modal' }, body),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
				E('button', { 'class': 'btn cbi-button cbi-button-action important', 'click': function() {
					ui.hideModal();
					self.execJob('apply', callApply(JSON.stringify(v)));
				} }, [ '确定应用' ])
			])
		]);
	},

	onRestore: function() {
		var self = this;
		if (this.st.job && this.st.job.running) {
			toast('任务正在执行，请等待完成后再试。', 'warning');
			return;
		}
		if (!this.st.backup) {
			toast('没有可还原的备份。', 'warning');
			return;
		}
		ui.showModal('确认还原', [
			E('div', { 'class': 'wr-modal' }, [
				E('p', {}, '将把 wireless / network / dhcp / firewall 四个配置文件还原为首次应用本插件之前的状态，并重启网络与无线。'),
				E('p', { 'class': 'wr-warn-text' }, '还原后管理地址会变回原来的设置（例如 192.168.x.1），当前页面会断开，请用原地址重新登录。期间通过本机中继上网的终端会断网。')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
				E('button', { 'class': 'btn cbi-button cbi-button-negative', 'click': function() {
					ui.hideModal();
					self.execJob('restore', callRestore());
				} }, [ '确定还原' ])
			])
		]);
	},

	onToggleHostWds: function(enable) {
		var self = this;
		if (this.st.job && this.st.job.running) {
			toast('任务正在执行，请等待完成后再试。', 'warning');
			return;
		}
		ui.showModal(enable ? '开启 WDS 接入' : '关闭 WDS 接入', [
			E('div', { 'class': 'wr-modal' }, [
				E('p', {}, enable
					? '将给本机所有已启用的 AP 接口加上 wds=1（4 地址模式），并重启无线。上级机的 Wi-Fi 会短暂中断。'
					: '将移除本机所有 AP 接口的 wds=1 并重启无线，上级机的 Wi-Fi 会短暂中断。'),
				E('p', { 'class': 'wr-help' }, '对应的中继机需要用相同的 SSID、密码和 WPA2 加密，并在 WDS 模式下连接。')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn cbi-button', 'click': function() { ui.hideModal(); } }, [ '取消' ]),
				E('button', { 'class': 'btn cbi-button cbi-button-action', 'click': function() {
					ui.hideModal();
					self.execJob('host_wds', callHostWds(JSON.stringify({ enable: !!enable })));
				} }, [ '确定' ])
			])
		]);
	},

	manualRefresh: function() {
		var self = this;
		callStatus().then(function(res) {
			if (res && res.ok) {
				self.st = res;
				self.fails = 0;
				self.renderStatus();
				self.renderJob();
				self.renderHostWds();
				self.restoreBtn.disabled = !res.backup;
				toast('状态已刷新', 'info');
			}
		}).catch(function(e) {
			toast('刷新失败：' + e, 'danger');
		});
	},

	/* ---------------- 任务与轮询 ---------------- */

	execJob: function(action, promise) {
		var self = this;
		this.pendingAction = action;
		promise.then(function(res) {
			if (!res || res.ok === false) {
				self.pendingAction = null;
				toast('操作失败：' + rpcErr(res), 'danger');
				return;
			}
			self.renderJob();
			self.schedulePoll(800);
		}).catch(function(e) {
			self.pendingAction = null;
			toast('请求失败：' + e, 'danger');
		});
	},

	pollOnce: function() {
		var self = this;
		return callStatus().then(function(res) {
			self.fails = 0;
			if (res && res.ok) self.st = res;
			self.renderStatus();
			self.renderJob();
			self.renderHostWds();
			self.restoreBtn.disabled = !(self.st && self.st.backup);
			return self.st;
		}).catch(function() {
			self.fails++;
			return null;
		});
	},

	schedulePoll: function(delay) {
		var self = this;
		if (this.timer) clearTimeout(this.timer);
		var jobRunning = !!(this.st && this.st.job && this.st.job.running);
		var fast = (!!this.pendingAction || jobRunning) && this.fails < 6;
		if (!delay) delay = fast ? 1500 : 6000;
		this.timer = setTimeout(function() {
			self.pollOnce().then(function(res) {
				if (self.pendingAction && res && res.job && !res.job.running) {
					var r = res.job.result || {};
					var act = self.pendingAction;
					self.pendingAction = null;
					if (r.ok) {
						if (act === 'restore') toast('已还原为应用前配置', 'info');
						else if (act === 'host_wds') toast('WDS 接入开关已更新', 'info');
						else toast(r.linked ? '中继已应用，已检测到上级连接' : '中继配置已写入（尚未检测到上级连接）', r.linked ? 'info' : 'warning');
					} else {
						toast('操作失败：' + (r.error || '未知错误'), 'danger');
					}
				}
				self.schedulePoll();
			});
		}, delay);
	},

	/* ---------------- 渲染 ---------------- */

	renderStatus: function() {
		var st = this.st || {};
		var mode = st.mode || 'none';
		var link = st.link || {};
		var wwan = st.wwan || {};
		var lan = st.lan || {};

		var badgeTxt, badgeCls;
		if (mode === 'relay') { badgeTxt = 'relayd 伪桥接 · 已启用'; badgeCls = 'wr-badge-ok'; }
		else if (mode === 'wds') { badgeTxt = 'WDS 真桥接 · 已启用'; badgeCls = 'wr-badge-ok'; }
		else { badgeTxt = '未启用 · 普通路由模式'; badgeCls = 'wr-badge-idle'; }

		var kv = E('div', { 'class': 'wr-kv' });
		function row(k, v) {
			kv.appendChild(E('div', { 'class': 'wr-kv-row' }, [
				E('div', { 'class': 'wr-kv-k' }, k),
				E('div', { 'class': 'wr-kv-v' }, v)
			]));
		}

		row('当前模式', badgeTxt);

		if (mode === 'none') {
			row('上级连接', '—');
		} else if (link.connected) {
			row('上级连接', [
				'已连接 ', E('strong', {}, link.ssid || '（未知 SSID）'),
				(link.signal != null ? ' · 信号 ' + link.signal + ' dBm' : ''),
				(link.bssid ? ' · ' + link.bssid : '')
			]);
		} else {
			row('上级连接', E('span', { 'class': 'wr-warn-text' }, '未连接'));
		}

		if (mode === 'relay') {
			if (wwan.ip) row('上级分配地址', wwan.ip + (wwan.gateway ? '　网关 ' + wwan.gateway : ''));
			else row('上级分配地址', E('span', { 'class': 'wr-warn-text' }, '未获取到（检查上级密码/信号）'));
			row('relayd 进程', st.relayd ? '运行中' : E('span', { 'class': 'wr-warn-text' }, '未运行'));
		} else if (mode === 'wds') {
			row('上级分配地址', '—（WDS 的 STA 已并入 br-lan）');
		}

		row('本机管理地址', (lan.ipaddr || '—')
			+ (lan.proto ? '　proto ' + lan.proto : '')
			+ '　LAN DHCP ' + (lan.dhcp_ignore ? '已关闭' : '开启'));

		var ap = st.ap || {};
		var apParts = [];
		if (ap.own) apParts.push((ap.own_ssid || '（未知 SSID）') + '（' + (ap.own_device || '?') + '，本插件创建）');
		(ap.others || []).forEach(function(a) {
			apParts.push((a.ssid || '（未知 SSID）') + '（' + (a.device || '?') + '，原有 AP）');
		});
		if (apParts.length) row('下行 Wi-Fi', apParts.join('、'));
		else row('下行 Wi-Fi', E('span', { 'class': 'wr-warn-text' }, '没有启用的 AP'));

		row('配置备份', st.backup ? '已有（可还原到应用前配置）' : '暂无（首次应用时自动创建）');

		var kids = [
			E('div', { 'class': 'wr-card-head' }, [
				E('h3', {}, '当前状态'),
				E('span', { 'class': 'wr-badge ' + badgeCls }, badgeTxt)
			]),
			kv
		];

		var warns = st.warnings || [];
		if (warns.length) {
			kids.push(E('div', { 'class': 'wr-alert wr-alert-warn' }, warns.map(function(w) {
				return E('div', {}, w);
			})));
		}

		dom.content(this.statusBox, kids);
	},

	renderJob: function() {
		var st = this.st || {};
		var job = st.job || {};
		var kids = [];

		if (job.running) {
			kids.push(E('div', { 'class': 'wr-alert wr-alert-info' }, [
				E('div', { 'class': 'wr-job-title' }, [
					E('span', { 'class': 'wr-spinner' }),
					' 正在执行：' + (ACTION_LABEL[job.action] || job.action || '任务') + '… 约需 10–45 秒。若管理地址变化，本页会断开，请用新地址重新访问。'
				]),
				E('pre', { 'class': 'wr-log' }, job.log || '')
			]));
		} else {
			var r = job.result;
			if (r && r.time && (Date.now() / 1000 - r.time < 900)) {
				var cls, msg;
				if (!r.ok) {
					cls = 'wr-alert-danger';
					msg = '上次操作失败：' + (r.error || '未知错误');
				} else if (r.action === 'restore' || r.restored) {
					cls = 'wr-alert-ok';
					msg = '已还原为应用前的配置，请用原来的管理地址重新登录。';
				} else if (r.action === 'host_wds') {
					cls = 'wr-alert-ok';
					msg = 'WDS 接入开关已更新。';
				} else if (r.linked) {
					cls = 'wr-alert-ok';
					msg = '中继配置已应用，已检测到上级连接。本机管理地址：http://'
						+ ((st.settings && st.settings.ip) || this.form.ip.value) + '/';
				} else {
					cls = 'wr-alert-warn';
					msg = '配置已写入，但暂未检测到上级连接：请检查上级名称/密码/信号，或上级是否支持所选模式（WDS 还需上级开启 wds=1）。';
				}
				var block = [ E('div', { 'class': 'wr-job-title' }, msg) ];
				if (!r.ok || (r.action === 'apply' && !r.linked)) {
					block.push(E('details', { 'class': 'wr-details' }, [
						E('summary', {}, '查看执行日志'),
						E('pre', { 'class': 'wr-log' }, job.log || '')
					]));
				}
				kids.push(E('div', { 'class': 'wr-alert ' + cls }, block));
			}
		}

		dom.content(this.jobBox, kids);
	},

	renderHostWds: function() {
		var self = this;
		var hw = (this.st && this.st.host_wds) || { aps: [] };
		var aps = hw.aps || [];
		var sig = JSON.stringify([
			hw.all_wds ? 1 : 0, hw.enabled_total || 0, hw.enabled_wds || 0,
			(this.st && this.st.job && this.st.job.running) ? 1 : 0,
			aps.map(function(a) { return a.section + ':' + (a.wds ? 1 : 0) + ':' + (a.enabled ? 1 : 0); })
		]);
		if (sig === this.hostSig) return;
		this.hostSig = sig;

		var enabledAps = aps.filter(function(a) { return a.enabled; });
		var kids = [];

		if (!enabledAps.length) {
			kids.push(E('div', { 'class': 'wr-muted' }, '本机当前没有启用的 AP 接口（wifi-iface 且 mode=ap），无需设置。'));
		} else {
			var list = E('div', { 'class': 'wr-host-list' });
			enabledAps.forEach(function(a) {
				list.appendChild(E('div', { 'class': 'wr-host-row' }, [
					E('span', { 'class': 'wr-host-ssid' }, a.ssid || '（无 SSID）'),
					E('span', { 'class': 'wr-muted' }, ' ' + a.device + ' · ' + a.section),
					E('span', { 'class': 'wr-pill ' + (a.wds ? 'wr-pill-on' : 'wr-pill-off') }, a.wds ? 'WDS 已开' : 'WDS 未开')
				]));
			});
			kids.push(list);

			var allOn = !!hw.all_wds;
			var btn = E('button', {
				type: 'button',
				'class': 'btn cbi-button ' + (allOn ? 'cbi-button-negative' : 'cbi-button-action'),
				'click': function() { self.onToggleHostWds(!allOn); }
			}, [ allOn ? '关闭 WDS 接入（移除所有 AP 的 wds=1）' : '开启 WDS 接入（给所有 AP 加 wds=1）' ]);
			if (this.st && this.st.job && this.st.job.running) btn.disabled = true;
			kids.push(E('div', { 'class': 'wr-host-actions' }, [ btn ]));
		}

		dom.content(this.wdsBody, kids);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
