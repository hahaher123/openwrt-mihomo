#!/bin/bash
# Generate /etc/mihomo/tproxy.sh and /etc/mihomo/clash.nft from UCI params
# (named section mihomo.tproxy). Managed by the luci-app-mihomo 透明代理 page.
#
# Modes:
#   seed    create mihomo.tproxy with defaults if the section is missing;
#           if the section is missing but existing files are present, migrate
#           their values into UCI first (protects hand-edits from pre-r6)
#   render  validate params and (re)write both files (atomic, no rule reload)
#   apply   render + re-apply rules live when main.transparent=1
#           (nft table replace + policy route, no mihomo restart needed)
#   reset   force mihomo.tproxy back to defaults, render + apply
#
# Defaults below are the single source of truth for "初始设置"; the 透明代理
# page (tproxy.js DEFAULTS) mirrors them for display only.
# Port/mark/table notes: redirect/tproxy ports must match mihomo config.yaml
# (redir-port / tproxy-port); fwmark must be unique among local policy marks.

GEN_NAME="tproxy-gen"
TPROXY_SH="/etc/mihomo/tproxy.sh"
CLASH_NFT="/etc/mihomo/clash.nft"

DEF_REDIRECT_PORT="7893"
DEF_TPROXY_PORT="7894"
DEF_FWMARK="0x100"
DEF_TABLE="256"
DEF_PROXY_IP="198.18.0.0/16 149.154.160.0/20 91.108.0.0/16 109.239.140.0/24 91.105.192.0/23 185.76.151.0/24 95.161.64.0/20 1.1.1.1/32 1.0.0.1/32 8.8.8.8/32 8.8.4.4/32 9.9.9.9/32 149.112.112.112/32 94.140.14.14/32 94.140.15.15/32 162.159.192.0/24 162.159.193.0/24 162.159.195.0/24"
DEF_PRIVATE_IP="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4"

# Not user-editable (page 只开放代理段/私有段): hardcoded v6 destinations
# whose IPv6 cannot be proxied (proxy nodes are v4-only).
BLOCK_IP6="2001:b28:f23c::/48 2001:b28:f23d::/48 2001:b28:f23f::/48 2001:67c:4e8::/48 2a0a:f280::/32 2606:4700:4700::1111/128 2606:4700:4700::1001/128 2001:4860:4860::8888/128 2001:4860:4860::8844/128 2620:fe::fe/128 2620:fe::9/128 2a10:50c0::ad1:ff/128 2a10:50c0::ad2:ff/128 2606:4700:110::/48"

err()	{ echo "ERR $*"; exit 1; }
ok()	{ echo "OK $*"; }

# ---------------------------------------------------------------- uci read --
load_params() {
	if [ ! -f /lib/functions.sh ]; then
		err "/lib/functions.sh 不存在"
	fi
	# shellcheck disable=SC1091
	. /lib/functions.sh
	config_load mihomo

	config_get redirect_port tproxy redirect_port "$DEF_REDIRECT_PORT"
	config_get tproxy_port  tproxy tproxy_port  "$DEF_TPROXY_PORT"
	config_get fwmark       tproxy fwmark       "$DEF_FWMARK"
	config_get table        tproxy table        "$DEF_TABLE"

	PROXY_IP=""
	PRIVATE_IP=""
	config_list_foreach tproxy proxy_ip   _collect_proxy
	config_list_foreach tproxy private_ip _collect_private
	[ -z "$PROXY_IP" ]   && PROXY_IP="$DEF_PROXY_IP"
	[ -z "$PRIVATE_IP" ] && PRIVATE_IP="$DEF_PRIVATE_IP"
}
_collect_proxy()   { PROXY_IP="$PROXY_IP${PROXY_IP:+ }$1"; }
_collect_private() { PRIVATE_IP="$PRIVATE_IP${PRIVATE_IP:+ }$1"; }

# -------------------------------------------------------------- validation --
is_uint() { case "$1" in ''|*[!0-9]*) return 1;; esac; return 0; }
valid_port()  { is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_table() { is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 4294967295 ]; }
valid_mark()  { printf '%s' "$1" | grep -Eq '^0x[0-9a-fA-F]{1,8}$'; }

# v4 CIDR (bare IP is accepted and treated as /32)
valid_cidr() {
	local addr prefix o1 o2 o3 o4
	case "$1" in
		*/*) addr="${1%/*}"; prefix="${1#*/}" ;;
		*)   addr="$1"; prefix="32" ;;
	esac
	is_uint "$prefix" || return 1
	[ "$prefix" -le 32 ] || return 1
	local IFS='.'
	set -- $addr
	[ $# -eq 4 ] || return 1
	for addr in "$@"; do
		is_uint "$addr" || return 1
		[ "$addr" -le 255 ] || return 1
	done
	return 0
}

validate_params() {
	valid_port  "$redirect_port" || err "redirect_port 无效: '$redirect_port' (需要 1-65535)"
	valid_port  "$tproxy_port"   || err "tproxy_port 无效: '$tproxy_port' (需要 1-65535)"
	[ "$redirect_port" = "$tproxy_port" ] && err "redirect_port 与 tproxy_port 不能相同"
	valid_mark  "$fwmark" || err "fwmark 无效: '$fwmark' (需要 0x 开头的十六进制, 如 0x100)"
	valid_table "$table"  || err "table 无效: '$table' (需要 >=1 的整数)"

	local ip
	for ip in $PROXY_IP; do
		valid_cidr "$ip" || err "代理 IP 段无效: '$ip' (需要 IPv4 CIDR, 如 8.8.8.8/32)"
	done
	for ip in $PRIVATE_IP; do
		valid_cidr "$ip" || err "私有 IP 段无效: '$ip' (需要 IPv4 CIDR, 如 192.168.0.0/16)"
	done
	return 0
}

# ----------------------------------------------------------------- render --
# Render a nft set body: "elements = { A,\n             B,\n ... }" (stock
# formatting: 13-space continuation). Empty list -> no elements line.
render_set() {
	local out="" first=1 ip
	for ip in $1; do
		if [ $first -eq 1 ]; then
			out="$ip"
			first=0
		else
			out="$out,
	             $ip"
		fi
	done
	if [ -z "$out" ]; then
		printf '\t\ttype ipv4_addr\n\t\tflags interval\n'
	else
		printf '\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { %s }\n' "$out"
	fi
}

# Same for the v6 block set (kept separate: it may be empty in theory).
render_set6() {
	local out="" first=1 ip
	for ip in $1; do
		if [ $first -eq 1 ]; then
			out="$ip"
			first=0
		else
			out="$out,\n             $ip"
		fi
	done
	if [ -z "$out" ]; then
		printf '\t\ttype ipv6_addr\n\t\tflags interval\n'
	else
		printf '\t\ttype ipv6_addr\n\t\tflags interval\n\t\telements = { %b }\n' "$out"
	fi
}

render_files() {
	local tmp_sh tmp_nft
	tmp_sh="/tmp/tproxy-gen.$$.sh"
	tmp_nft="/tmp/tproxy-gen.$$.nft"

	{
		printf '#!/bin/bash\n'
		printf '# mihomo tproxy route setup (GENERATED by tproxy-gen.sh from uci mihomo.tproxy)\n'
		printf '# 手工修改会被「透明代理」页面的参数覆盖; 参数在 LuCI 透明代理页面修改。\n'
		printf '# Usage: tproxy.sh start|stop\n\n'
		printf 'MARK="%s"\n' "$fwmark"
		printf 'TABLE="%s"\n\n' "$table"
		printf 'case "$1" in\n'
		printf '\tstart)\n'
		printf '\t\t# 查重后再加: "ip rule add" 不指定 priority 时内核每次自动分配一个\n'
		printf '\t\t# 更低的新优先级, 内核因此把重复添加当成不同规则 (不报 File exists),\n'
		printf '\t\t# 反复 start 会积累出多条内容相同的规则。虽然只有第一条参与匹配,\n'
		printf '\t\t# 其余纯属残留, 但还是从源头上防一下。\n'
		printf '\t\t# 路由侧同理: "local default" 已存在时不再重复添加。\n'
		printf '\t\tip rule show 2>/dev/null | grep -q "fwmark $MARK lookup $TABLE" || \\\n'
		printf '\t\t\tip rule add fwmark $MARK table $TABLE 2>/dev/null\n'
		printf '\t\tip route show table $TABLE 2>/dev/null | grep -q "local default" || \\\n'
		printf '\t\t\tip route add local default dev lo table $TABLE 2>/dev/null\n'
		printf '\t\t;;\n'
		printf '\tstop)\n'
		printf '\t\t# stop 只删第一条匹配; 历史残留可能有多条, 循环删到删不动为止。\n'
		printf '\t\twhile ip rule del fwmark $MARK table $TABLE 2>/dev/null; do :; done\n'
		printf '\t\tip route del local default dev lo table $TABLE 2>/dev/null\n'
		printf '\t\t;;\n'
		printf 'esac\n\n'
		printf 'exit 0\n'
	} > "$tmp_sh"

	{
		printf '# mihomo transparent proxy nft rules (standalone table "inet clash")\n'
		printf '# GENERATED by tproxy-gen.sh from uci mihomo.tproxy.\n'
		printf '# 手工修改会被「透明代理」页面的参数覆盖; 代理段/私有段在页面修改,\n'
		printf '# block_ip6 (v6 硬编码封锁段) 不开放编辑。\n'
		printf '# Mixed mode: TCP goes REDIRECT (redir-port %s), UDP goes TPROXY\n' "$redirect_port"
		printf '# (tproxy-port %s). REDIRECT is a NAT statement and must live in a\n' "$tproxy_port"
		printf '# nat-type chain; TPROXY only works in a filter-type prerouting chain,\n'
		printf '# hence the two separate chains below.\n'
		printf '# Ports must match mihomo config.yaml: redir-port: %s / tproxy-port: %s\n' "$redirect_port" "$tproxy_port"
		printf '# Note: do NOT keep the old fw4 include /etc/nftables.d/11-clash.nft at\n'
		printf '# the same time, otherwise the rules will be duplicated.\n\n'
		printf 'table inet clash {\n\n'
		printf '\tset proxy_ip {\n'
		render_set "$PROXY_IP"
		printf '\t}\n\n'
		printf '\t# Hardcoded-IP destinations whose IPv6 cannot be proxied (proxy nodes\n'
		printf '\t# are v4-only): dropped instead, so clients fall back to their IPv4\n'
		printf '\t# endpoints which are caught by proxy_ip above.\n'
		printf '\tset block_ip6 {\n'
		render_set6 "$BLOCK_IP6"
		printf '\t}\n\n'
		printf '\tset private {\n'
		render_set "$PRIVATE_IP"
		printf '\t}\n\n'
		printf '\t# Forwarded TCP: REDIRECT (nat chain only; no fwmark/policy route needed,\n'
		printf '\t# original destination recovered by mihomo via SO_ORIGINAL_DST)\n'
		printf '\tchain nat_prerouting {\n'
		printf '\t\ttype nat hook prerouting priority dstnat; policy accept;\n'
		printf '\t\tip daddr @proxy_ip ip protocol tcp counter redirect to :%s comment "proxy-tcp-redirect"\n' "$redirect_port"
		printf '\t}\n\n'
		printf '\t# Forwarded UDP: TPROXY (filter chain only; needs the fwmark policy\n'
		printf '\t# route from tproxy.sh)\n'
		printf '\tchain clashproxy_udp {\n'
		printf '\t\tip daddr @private return\n'
		printf '\t\tip protocol udp tproxy ip to :%s meta mark set %s counter accept comment "proxy-udp-tproxy"\n' "$tproxy_port" "$fwmark"
		printf '\t}\n\n'
		printf '\tchain filter_prerouting {\n'
		printf '\t\ttype filter hook prerouting priority filter; policy accept;\n'
		printf '\t\tip6 daddr @block_ip6 counter drop comment "block-ip6"\n'
		printf '\t\tip daddr @proxy_ip ip protocol udp jump clashproxy_udp\n'
		printf '\t\treturn\n'
		printf '\t}\n\n'
		printf '\t# Router'"'"'s own TCP: prerouting never sees locally generated traffic,\n'
		printf '\t# so redirect in the nat output chain as well\n'
		printf '\tchain nat_output {\n'
		printf '\t\ttype nat hook output priority dstnat; policy accept;\n'
		printf '\t\tip daddr @proxy_ip ip protocol tcp counter redirect to :%s comment "proxy-tcp-local"\n' "$redirect_port"
		printf '\t}\n\n'
		printf '\t# Router'"'"'s own UDP: mark + policy route back to lo, then caught by\n'
		printf '\t# the filter_prerouting tproxy above\n'
		printf '\tchain filter_output {\n'
		printf '\t\ttype route hook output priority 0; policy accept;\n'
		printf '\t\tip6 daddr @block_ip6 counter drop comment "block-ip6"\n'
		printf '\t\tip daddr @proxy_ip ip protocol udp meta mark set %s counter accept comment "reroute-udp"\n' "$fwmark"
		printf '\t\treturn\n'
		printf '\t}\n'
		printf '}\n'
	} > "$tmp_nft"

	# Syntax check before installing (skip when nft is unavailable).
	if command -v nft >/dev/null 2>&1; then
		if ! nft -c -f "$tmp_nft" 2>/tmp/tproxy-gen.$$.nfterr; then
			local e; e=$(cat /tmp/tproxy-gen.$$.nfterr 2>/dev/null)
			rm -f "$tmp_sh" "$tmp_nft" /tmp/tproxy-gen.$$.nfterr
			err "nft 语法校验失败: ${e:-未知错误}"
		fi
		rm -f /tmp/tproxy-gen.$$.nfterr
	fi

	chmod 755 "$tmp_sh"
	mv "$tmp_sh" "$TPROXY_SH"
	mv "$tmp_nft" "$CLASH_NFT"
}

# ------------------------------------------------------------------ apply --
apply_rules() {
	local transparent
	transparent=$(uci -q get mihomo.main.transparent 2>/dev/null)
	if [ "$transparent" != "1" ]; then
		ok "透明代理未开启, 文件已生成, 开启并重启 mihomo 后生效"
		return 0
	fi
	nft delete table inet clash 2>/dev/null
	sh "$TPROXY_SH" stop 2>/dev/null
	if nft -f "$CLASH_NFT" 2>/tmp/tproxy-gen.$$.applyerr && sh "$TPROXY_SH" start 2>/dev/null; then
		rm -f /tmp/tproxy-gen.$$.applyerr
		ok "规则已重新加载 (nft 表 + 策略路由)"
		return 0
	else
		local e; e=$(cat /tmp/tproxy-gen.$$.applyerr 2>/dev/null)
		rm -f /tmp/tproxy-gen.$$.applyerr
		err "规则重新加载失败: ${e:-未知错误}"
		return 1
	fi
}

# --------------------------------------------- uci write (seed / reset) --
write_defaults_uci() {
	uci set mihomo.tproxy=tproxy
	uci set mihomo.tproxy.redirect_port="$DEF_REDIRECT_PORT"
	uci set mihomo.tproxy.tproxy_port="$DEF_TPROXY_PORT"
	uci set mihomo.tproxy.fwmark="$DEF_FWMARK"
	uci set mihomo.tproxy.table="$DEF_TABLE"
	local ip
	uci delete mihomo.tproxy.proxy_ip 2>/dev/null
	uci delete mihomo.tproxy.private_ip 2>/dev/null
	for ip in $1; do uci add_list mihomo.tproxy.proxy_ip="$ip"; done
	for ip in $2; do uci add_list mihomo.tproxy.private_ip="$ip"; done
	uci commit mihomo
}

# Migrate: pre-r6 users hand-edited the static files. If the UCI section is
# missing, extract their values from the existing files instead of defaults.
migrate_from_files() {
	local p1 p2 m t
	p1=$(grep -oE 'redirect to :[0-9]+' "$CLASH_NFT" 2>/dev/null | head -n1 | grep -oE '[0-9]+$')
	p2=$(grep -oE 'tproxy ip to :[0-9]+' "$CLASH_NFT" 2>/dev/null | head -n1 | grep -oE '[0-9]+$')
	m=$(grep -oE 'mark set 0x[0-9a-fA-F]+' "$CLASH_NFT" 2>/dev/null | head -n1 | grep -oE '0x[0-9a-fA-F]+')
	t=$(grep -oE '^TABLE="[0-9]+"' "$TPROXY_SH" 2>/dev/null | head -n1 | grep -oE '[0-9]+')
	[ -z "$p1" ] && p1="$DEF_REDIRECT_PORT"
	[ -z "$p2" ] && p2="$DEF_TPROXY_PORT"
	[ -z "$m" ]  && m="$DEF_FWMARK"
	[ -z "$t" ]  && t="$DEF_TABLE"

	local proxy private ip
	# set 块内逐行提取: 去掉 "elements = {" 前缀 / 行尾 "}" / 逗号, 压缩空白。
	# 不能用 grep -v elements 整行剔除 —— 那会把 elements 行上的第一个 IP 一起丢掉。
	extract_set() {
		sed -n "/set $1 /,/^[[:space:]]*}\$/p" "$CLASH_NFT" 2>/dev/null \
			| sed -e "/set $1 /d" \
				-e '/type /d' \
				-e '/flags /d' \
				-e 's/^.*elements[[:space:]]*=[[:space:]]*{[[:space:]]*//' \
				-e 's/}[[:space:]]*$//' \
				-e 's/,/ /g' \
				-e 's/[[:space:]][[:space:]]*/ /g' \
				-e 's/^ //; s/ $//' \
			| tr '\n' ' '
	}
	proxy=$(extract_set proxy_ip)
	private=$(extract_set private)
	[ -z "$proxy" ]   && proxy="$DEF_PROXY_IP"
	[ -z "$private" ] && private="$DEF_PRIVATE_IP"

	uci set mihomo.tproxy=tproxy
	uci set mihomo.tproxy.redirect_port="$p1"
	uci set mihomo.tproxy.tproxy_port="$p2"
	uci set mihomo.tproxy.fwmark="$m"
	uci set mihomo.tproxy.table="$t"
	uci delete mihomo.tproxy.proxy_ip 2>/dev/null
	uci delete mihomo.tproxy.private_ip 2>/dev/null
	for ip in $proxy;   do uci add_list mihomo.tproxy.proxy_ip="$ip"; done
	for ip in $private; do uci add_list mihomo.tproxy.private_ip="$ip"; done
	uci commit mihomo
}

cmd_seed() {
	if uci -q get mihomo.tproxy.redirect_port >/dev/null 2>&1; then
		ok "mihomo.tproxy 已存在, 跳过 seed"
		return 0
	fi
	migrate_from_files
	ok "已从现有文件迁移参数到 mihomo.tproxy"
}

cmd_reset() {
	uci -q delete mihomo.tproxy 2>/dev/null
	write_defaults_uci "$DEF_PROXY_IP" "$DEF_PRIVATE_IP"
	ok "已恢复初始参数 (redirect=$DEF_REDIRECT_PORT tproxy=$DEF_TPROXY_PORT mark=$DEF_FWMARK table=$DEF_TABLE)"
}

case "$1" in
	seed)
		cmd_seed
		;;
	render)
		load_params
		validate_params
		render_files
		ok "文件已生成 (生效时机: mihomo 重启加载透明代理规则时)"
		;;
	apply)
		# LuCI 页面 uci.save() 只写暂存区 (/tmp/.uci/mihomo), config_load 读不到;
		# 先合并到 /etc/config 再 load, 无暂存时为 no-op
		uci commit mihomo 2>/dev/null
		load_params
		validate_params
		render_files
		apply_rules
		;;
	reset)
		cmd_reset
		load_params
		validate_params
		render_files
		apply_rules
		;;
	*)
		err "用法: $0 seed|render|apply|reset"
		;;
esac
