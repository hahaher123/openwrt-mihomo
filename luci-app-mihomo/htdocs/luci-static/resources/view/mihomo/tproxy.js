'use strict';
'require view';
'require poll';
'require fs';
'require uci';
'require ui';

var SCRIPT_PATH = '/etc/mihomo/tproxy.sh';
var NFT_PATH = '/etc/mihomo/clash.nft';
var GEN_PATH = '/usr/share/mihomo/tproxy-gen.sh';

// 仅用于「UCI 无 mihomo.tproxy 节」时的展示兜底; 权威默认值在
// tproxy-gen.sh (seed/reset 的单一事实源), 两处必须保持一致。
var DEFAULTS = {
	redirect_port: '7893',
	tproxy_port: '7894',
	fwmark: '0x100',
	table: '256',
	proxy_ip: [
		'198.18.0.0/16', '149.154.160.0/20', '91.108.0.0/16',
		'109.239.140.0/24', '91.105.192.0/23', '185.76.151.0/24',
		'95.161.64.0/20', '1.1.1.1/32', '1.0.0.1/32', '8.8.8.8/32',
		'8.8.4.4/32', '9.9.9.9/32', '149.112.112.112/32',
		'94.140.14.14/32', '94.140.15.15/32', '162.159.192.0/24',
		'162.159.193.0/24', '162.159.195.0/24'
	],
	private_ip: [
		'0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
		'169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16',
		'224.0.0.0/4', '240.0.0.0/4'
	]
};

var RE_UINT = /^[0-9]+$/;
var RE_MARK = /^0x[0-9a-fA-F]{1,8}$/;
var RE_CIDR4 = /^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\/(3[0-2]|[12][0-9]|[0-9]))?$/;

// "每行一个 CIDR" 文本 -> 数组: 丢弃空行与 # 注释行。裸 IP 视为 /32。
// 校验失败返回 { error: 描述 } (含行号与原文), 成功返回 { list: [...] }。
function parseIpLines(text) {
	var out = [];
	var lines = String(text || '').split(/\n/);

	for (var i = 0; i < lines.length; i++) {
		var line = lines[i].trim();

		if (line === '' || line.charAt(0) === '#')
			continue;

		if (!RE_CIDR4.test(line))
			return { error: _('第 %d 行无效: "%s"').format(i + 1, line) };

		if (line.indexOf('/') < 0)
			line = line + '/32';

		out.push(line);
	}

	return { list: out };
}

return view.extend({
	handleToggleTransparent: function(ev) {
		var self = this;
		var next = (uci.get('mihomo', 'main', 'transparent') == '1') ? '0' : '1';

		uci.set('mihomo', 'main', 'transparent', next);

		return uci.save().then(function() {
			return uci.apply();
		}).then(function() {
			ui.addNotification(null, E('p', next == '1'
				? _('透明代理已开启, mihomo 重启后将自动加载路由与 nft 规则')
				: _('透明代理已关闭, 规则将在服务停止/重启时移除')), 'info');

			// 立即同步开关显示, 不等轮询周期
			if (self.updateToggleUI)
				self.updateToggleUI();
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('修改透明代理开关失败: %s').format(String(e.message || e))), 'error');
		});
	},

	// 读取当前参数 (UCI 缺项回落到 DEFAULTS)
	collectParams: function() {
		return {
			redirect_port: uci.get('mihomo', 'tproxy', 'redirect_port') || DEFAULTS.redirect_port,
			tproxy_port:   uci.get('mihomo', 'tproxy', 'tproxy_port')   || DEFAULTS.tproxy_port,
			fwmark:        uci.get('mihomo', 'tproxy', 'fwmark')        || DEFAULTS.fwmark,
			table:         uci.get('mihomo', 'tproxy', 'table')         || DEFAULTS.table,
			proxy_ip:      uci.get('mihomo', 'tproxy', 'proxy_ip')      || DEFAULTS.proxy_ip,
			private_ip:    uci.get('mihomo', 'tproxy', 'private_ip')    || DEFAULTS.private_ip
		};
	},

	refreshParamUI: function() {
		if (!this.paramInputs)
			return;

		var p = this.collectParams();

		this.paramInputs.redirect_port.value = p.redirect_port;
		this.paramInputs.tproxy_port.value = p.tproxy_port;
		this.paramInputs.fwmark.value = p.fwmark;
		this.paramInputs.table.value = p.table;
		this.paramInputs.proxy_ip.value = (p.proxy_ip || []).join('\n');
		this.paramInputs.private_ip.value = (p.private_ip || []).join('\n');
	},

	// 前端先挡一次; 生成脚本里还会再挡一次 (权威校验)
	validateForm: function() {
		var inp = this.paramInputs;
		var ports = [ [ inp.redirect_port.value, 'REDIRECT 端口' ], [ inp.tproxy_port.value, 'TPROXY 端口' ] ];
		var i;

		for (i = 0; i < ports.length; i++) {
			if (!RE_UINT.test(ports[i][0]) || +ports[i][0] < 1 || +ports[i][0] > 65535) {
				ui.addNotification(null, E('p', _('%s 无效: 需要 1-65535 的整数').format(ports[i][1])), 'error');
				return null;
			}
		}

		if (inp.redirect_port.value == inp.tproxy_port.value) {
			ui.addNotification(null, E('p', _('REDIRECT 端口与 TPROXY 端口不能相同')), 'error');
			return null;
		}

		if (!RE_MARK.test(inp.fwmark.value)) {
			ui.addNotification(null, E('p', _('fwmark 无效: 需要 0x 开头的十六进制, 如 0x100')), 'error');
			return null;
		}

		if (!RE_UINT.test(inp.table.value) || +inp.table.value < 1) {
			ui.addNotification(null, E('p', _('路由表号无效: 需要 >=1 的整数')), 'error');
			return null;
		}

		var proxy = parseIpLines(inp.proxy_ip.value);

		if (proxy.error) {
			ui.addNotification(null, E('p', _('代理 IP 段格式错误, 未写入: %s; 每行一个 IPv4 CIDR, 如 8.8.8.8/32').format(proxy.error)), 'error');
			return null;
		}

		var priv = parseIpLines(inp.private_ip.value);

		if (priv.error) {
			ui.addNotification(null, E('p', _('私有 IP 段格式错误, 未写入: %s; 每行一个 IPv4 CIDR, 如 192.168.0.0/16').format(priv.error)), 'error');
			return null;
		}

		return {
			redirect_port: inp.redirect_port.value,
			tproxy_port: inp.tproxy_port.value,
			fwmark: inp.fwmark.value,
			table: inp.table.value,
			proxy_ip: proxy.list,
			private_ip: priv.list
		};
	},

	handleApplyParams: function(ev) {
		var self = this;
		var btn = (ev && (ev.target || ev.currentTarget)) || null;

		var vals = this.validateForm();

		if (vals === null)
			return Promise.resolve();

		btn.disabled = true;

		if (!uci.get('mihomo', 'tproxy'))
			uci.add('mihomo', 'tproxy', 'tproxy');

		uci.set('mihomo', 'tproxy', 'redirect_port', vals.redirect_port);
		uci.set('mihomo', 'tproxy', 'tproxy_port', vals.tproxy_port);
		uci.set('mihomo', 'tproxy', 'fwmark', vals.fwmark);
		uci.set('mihomo', 'tproxy', 'table', vals.table);
		uci.set('mihomo', 'tproxy', 'proxy_ip', vals.proxy_ip);
		uci.set('mihomo', 'tproxy', 'private_ip', vals.private_ip);

		return uci.save().then(function() {
			return fs.exec(GEN_PATH, [ 'apply' ]).then(function(res) {
				var out = (res && res.stdout) ? res.stdout.trim() : '';

			if (res && res.code === 0) {
				// 生成器 apply 已把暂存提交进 /etc/config, 重读快照以显示权威值
				return uci.unload('mihomo').then(function() {
					return uci.load('mihomo');
				}).then(function() {
					self.refreshParamUI();
					ui.addNotification(null, E('p', out || _('参数已应用')), 'info');
				});
			} else {
					out = (out + (res && res.stderr ? '\n' + res.stderr : '')).trim();
					ui.addNotification(null, E('p', _('应用失败: %s').format(out || _('未知错误'))), 'error');
				}
			});
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('应用参数失败: %s').format(String(e.message || e))), 'error');
		}).finally(function() {
			btn.disabled = false;
		});
	},

	doResetParams: function(ev) {
		var self = this;

		return fs.exec(GEN_PATH, [ 'reset' ]).then(function(res) {
			var out = (res && res.stdout) ? res.stdout.trim() : '';

			if (res && res.code === 0) {
				return uci.unload('mihomo').then(function() {
					return uci.load('mihomo');
				}).then(function() {
					self.refreshParamUI();
					ui.addNotification(null, E('p', out || _('已恢复初始参数')), 'info');
				});
			}

			out = (out + (res && res.stderr ? '\n' + res.stderr : '')).trim();
			ui.addNotification(null, E('p', _('重置失败: %s').format(out || _('未知错误'))), 'error');
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('重置失败: %s').format(String(e.message || e))), 'error');
		});
	},

	handleResetParams: function(ev) {
		var self = this;

		ui.showModal(_('重置透明代理参数'), [
			E('p', _('将把全部透明代理参数恢复为初始设置 (当前已生效的参数), 并立即重新生成与加载规则。继续?')),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'btn',
					'click': ui.hideModal
				}, [ _('取消') ]),
				' ',
				E('button', {
					'class': 'btn cbi-button-negative',
					'click': ui.createHandlerFn(self, function() {
						ui.hideModal();
						return self.doResetParams();
					})
				}, [ _('确认重置') ])
			])
		]);
	},

	handleCheck: function(outputPre, ev) {
		outputPre.textContent = _('检查中…');

		return fs.exec('/etc/init.d/mihomo', [ 'tproxystatus' ]).then(function(res) {
			var out = (res && res.stdout) ? res.stdout : '';
			if (res && res.stderr)
				out += (out ? '\n' : '') + '[stderr]\n' + res.stderr;

			outputPre.textContent = out || _('(无输出)');
		}).catch(function(e) {
			// rc.common prints its usage text on the stdout stream, so show
			// both streams when the command fails instead of a bare message.
			var msg = (e && (e.stdout || e.stderr)) || String(e.message || e);

			if (e && e.stdout && e.stderr)
				msg = e.stdout + '\n[stderr]\n' + e.stderr;

			outputPre.textContent = _('检查失败: %s').format(msg);
		});
	},

	load: function() {
		return uci.load('mihomo');
	},

	render: function(data) {
		var self = this;

		var transparentBtn = E('button', {
			'class': 'btn cbi-button',
			'style': 'font-size:1.1em; padding:8px 22px;',
			'click': ui.createHandlerFn(self, 'handleToggleTransparent')
		}, [ '' ]);

		var transparentInfo = E('span', {
			'style': 'margin-left:12px; font-weight:600;'
		}, [ '' ]);

		// 开关按钮与状态文字统一从这里刷新: 首次渲染、点击开关之后、
		// 以及轮询发现 uci 状态变化 (比如在别处修改过) 时都走这一条路。
		this.updateToggleUI = function() {
			var on = (uci.get('mihomo', 'main', 'transparent') == '1');

			transparentBtn.className = 'btn cbi-button ' + (on ? 'cbi-button-negative' : 'cbi-button-positive');
			transparentBtn.textContent = on ? _('关闭透明代理') : _('开启透明代理');

			transparentInfo.style.color = on ? '#2e9e44' : '#b06000';
			transparentInfo.textContent = on ? _('已开启') : _('未开启');
		};

		this.updateToggleUI();

		// 轮询同步开关状态: 点了开关后若 apply 尚未落地、或在其它页面改过,
		// 这里会自动把按钮与状态文字纠正过来。
		poll.add(function() {
			return Promise.resolve(self.updateToggleUI());
		}, 5);

		var inputStyle = 'width:160px; padding:6px 8px; border:1px solid #e2e2e2; border-radius:6px; background:#f6f6f6;';
		var taStyle = 'width:100%; font-family:monospace; white-space:pre; padding:8px; border:1px solid #e2e2e2; border-radius:6px; background:#f6f6f6;';

		var mkInput = function(key, label, title) {
			var inp = E('input', {
				'type': 'text',
				'style': inputStyle,
				'title': title || ''
			}, []);
			inp.setAttribute('data-key', key);

			return E('div', { 'style': 'margin:6px 0' }, [
				E('label', { 'style': 'display:inline-block; width:220px; font-weight:600;' }, [ label ]),
				inp
			]);
		};

		var mkTa = function(key, label, rows, hint) {
			var ta = E('textarea', {
				'rows': rows,
				'style': taStyle,
				'placeholder': _('每行一个 IPv4 CIDR, 空行与 # 开头的注释行会被忽略')
			}, []);
			ta.setAttribute('data-key', key);

			return E('div', { 'style': 'margin:10px 0' }, [
				E('label', { 'style': 'display:block; font-weight:600; margin-bottom:4px;' }, [ label ]),
				ta,
				hint ? E('div', { 'style': 'font-size:0.85em; color:#888; margin-top:4px;' }, [ hint ]) : E([])
			]);
		};

		var rowRedirect = mkInput('redirect_port', _('REDIRECT 端口 (TCP)'),
			_('转发与本机 TCP 经 REDIRECT 进入的端口, 需与 mihomo 配置 redir-port 一致'));
		var rowTproxy = mkInput('tproxy_port', _('TPROXY 端口 (UDP)'),
			_('转发与本机 UDP 经 TPROXY 进入的端口, 需与 mihomo 配置 tproxy-port 一致'));
		var rowMark = mkInput('fwmark', _('fwmark 策略路由标记'),
			_('UDP TPROXY 使用的 fwmark, 需与策略路由 (tproxy.sh) 一致, 不得与系统其它 mark 冲突'));
		var rowTable = mkInput('table', _('策略路由表号'),
			_('ip rule 使用的策略路由表号'));

		var rowProxyIp = mkTa('proxy_ip', _('代理 IP 段 (命中则进入代理)'), 12,
			_('目标为这些网段的流量进入 mihomo; 默认含 fake-ip 段 198.18.0.0/16, 配合分流 DNS (mosdns/oxidns) 的 Fake-ip 解析实现域名分流'));
		var rowPrivateIp = mkTa('private_ip', _('私有 IP 段 (规避代理)'), 10,
			_('这些网段的 UDP 流量不进 TPROXY, 保持直连'));

		this.paramInputs = {
			redirect_port: rowRedirect.querySelector('[data-key="redirect_port"]'),
			tproxy_port: rowTproxy.querySelector('[data-key="tproxy_port"]'),
			fwmark: rowMark.querySelector('[data-key="fwmark"]'),
			table: rowTable.querySelector('[data-key="table"]'),
			proxy_ip: rowProxyIp.querySelector('[data-key="proxy_ip"]'),
			private_ip: rowPrivateIp.querySelector('[data-key="private_ip"]')
		};

		this.refreshParamUI();

		var applyBtn = E('button', {
			'class': 'btn cbi-button cbi-button-apply',
			'style': 'margin-right:8px;',
			'click': ui.createHandlerFn(self, 'handleApplyParams')
		}, [ _('应用参数') ]);

		var resetBtn = E('button', {
			'class': 'btn cbi-button cbi-button-negative',
			'click': ui.createHandlerFn(self, 'handleResetParams')
		}, [ _('重置为初始设置') ]);

		var outputPre = E('pre', {
			'style': 'max-height:360px; overflow:auto; padding:10px; white-space:pre-wrap; word-break:break-all; background:#f6f6f6; border:1px solid #e2e2e2; border-radius:8px; font-size:0.9em;'
		}, [ _('点击「检查规则状态」查看当前 ip rule 与 nft 规则') ]);

		return E([
			E('h2', [ _('透明代理 (TPROXY)') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('开启后, mihomo 启动前自动添加 fwmark 策略路由并加载 nft 规则, 服务停止时自动移除。'),
				E('br'),
				_('规则文件 %s 与 %s 由下方参数自动生成, 手工修改会被「应用参数」覆盖。').format(SCRIPT_PATH, NFT_PATH),
				E('br'),
				_('端口需与 mihomo 配置文件中的 redir-port / tproxy-port 一致; 域名分流由外部分流 DNS (mosdns/oxidns) 将代理域名解析到 fake-ip 段实现。'),
				E('br'),
				E('b', {}, [ _('注意: 请勿再保留旧版 fw4 include 文件 /etc/nftables.d/11-clash.nft, 否则规则会重复加载。') ])
			]),

			E('div', { 'style': 'margin:14px 0' }, [ transparentBtn, transparentInfo ]),

			E('h3', {}, [ _('关键参数') ]),
			rowRedirect,
			rowTproxy,
			rowMark,
			rowTable,
			rowProxyIp,
			rowPrivateIp,
			E('div', { 'style': 'margin:14px 0' }, [ applyBtn, resetBtn ]),

			E('h3', {}, [ _('规则状态检查') ]),
			E('div', { 'style': 'margin-bottom:8px' }, [
				E('button', {
					'class': 'btn cbi-button cbi-button-apply',
					'click': ui.createHandlerFn(self, 'handleCheck', outputPre)
				}, [ _('检查规则状态') ])
			]),
			outputPre
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
