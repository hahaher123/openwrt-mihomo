# mihomo 定时任务公共函数 (.autoupdate.sh / .autorestart.sh 共用)。
#
# 由调用方提供这些变量 (source 前设好):
#   CRONTAB   计划任务文件路径
#   BEGIN/END 托管块标记
#   CRON_INIT cron init 脚本路径 (仅 cron_reload 用, 本库不含该函数)
# 由调用方提供 die() (错误信息里带各自用途)。
#
# 注意: 本文件里的函数只用变量与参数, 不硬编码绝对路径, 所以离线 harness
# 把调用方脚本路径重写后, 本文件无需重写即可跟着跑。

# cron 时间字段: 只允许 0-9 * / , - 与空格, 且必须 5 段。
# 页面上的 validSchedule() 用同一条规则先行拦一次。
validate_schedule() {
	local sched="$1"

	printf '%s' "$sched" | grep -qE '^[0-9*/, -]+$' \
		|| die "非法的执行时间 '$sched' (只允许 0-9 空格 * / , -)"

	# 数段数必须临时关掉通配展开: 值里几乎一定含 '*', 而 "$sched" 一旦不加引号
	# 就会被当成通配符展开成当前目录下的文件名 (段数于是变成几十上百, 校验必然失败)。
	set -f
	# shellcheck disable=SC2086
	set -- $sched
	set +f

	[ $# -eq 5 ] || die "非法的执行时间 '$sched' (需要 5 段: 分 时 日 月 周)"
}

# ---- crontab 读写 (只动托管块) ----

strip_block() {
	[ -f "$CRONTAB" ] || return 0

	awk -v b="$BEGIN" -v e="$END" '
		$0 == b { skip = 1; next }
		$0 == e { skip = 0; next }
		!skip   { print }
	' "$CRONTAB"
}

write_crontab() {
	# $1 = 托管块里的那行命令; 空字符串表示不写块
	local t="$CRONTAB.$$" line="$1"

	mkdir -p "$(dirname "$CRONTAB")" || die "无法创建 $(dirname "$CRONTAB")"

	strip_block > "$t" || { rm -f "$t"; die "读取 $CRONTAB 失败"; }

	if [ -n "$line" ]; then
		[ -s "$t" ] && printf '\n' >> "$t"
		{
			printf '%s\n' "$BEGIN"
			printf '%s\n' "$line"
			printf '%s\n' "$END"
		} >> "$t"
	fi

	chmod 600 "$t"
	mv -f "$t" "$CRONTAB" || { rm -f "$t"; die "替换 $CRONTAB 失败"; }
}

managed_line() {
	[ -f "$CRONTAB" ] || return 0

	awk -v b="$BEGIN" -v e="$END" '
		$0 == b { inblk = 1; next }
		$0 == e { inblk = 0; next }
		inblk && !/^#/ { print }
	' "$CRONTAB"
}

# ---- uci 读写 (命令行 uci, 不经过 ubus, 因此不会触发服务 reload) ----

# 参数化保存: $1=section mihomo.<sec> $2=类型 $3=用途文案 $4=enabled
# $5=schedule 可选 $6=target 可选 (有 target 的 autoupdate 传, autorestart 传空)
# 段不存在时先建出来; 空 schedule/target 删除对应键而非留空串。
uci_save_settings() {
	local sec="$1" typ="$2" label="$3" enabled="$4" schedule="$5" target="$6"

	command -v uci >/dev/null 2>&1 || die "系统里没有 uci 命令, 无法保存$label设置"

	uci -q get "mihomo.$sec" >/dev/null 2>&1 \
		|| uci -q set "mihomo.$sec=$typ" >/dev/null 2>&1 \
		|| die "无法创建 uci 段 mihomo.$sec"

	uci -q set "mihomo.$sec.enabled=$enabled"

	if [ -n "$schedule" ]; then
		uci -q set "mihomo.$sec.schedule=$schedule"
	else
		uci -q delete "mihomo.$sec.schedule" 2>/dev/null
	fi

	if [ -n "$target" ]; then
		uci -q set "mihomo.$sec.target=$target"
	else
		uci -q delete "mihomo.$sec.target" 2>/dev/null
	fi

	# autoupdate 旧版本把订阅链接快照在 mihomo.autoupdate.url, 那是「配置与
	# 来源脱钩」的根源 (链接现在只在 <workdir>/sources 一份)。顺手删掉这个
	# 历史键, 别让残留值继续误导人。autorestart 段没有这个键, 删了也无害。
	uci -q delete "mihomo.$sec.url" 2>/dev/null

	uci -q commit mihomo || die "写入 /etc/config/mihomo 失败"
}
