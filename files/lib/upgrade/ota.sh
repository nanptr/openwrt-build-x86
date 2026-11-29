. /lib/functions.sh
. /lib/functions/system.sh

export_ota_url() {
	local board

	# 判定依据用固件的 target，而不是 board_name：x86 的 board_name 由 DMI 派生
	# （本机实测 lenovo-beijing-limited-bynuc12zs），枚举 board_name 必然漏，
	# 漏掉就等于 OTA 整体不可用（/bin/ota 直接 "Unsupported device."）。
	board="$(board_name 2>/dev/null)"
	unset DISTRIB_TARGET
	. /etc/openwrt_release 2>/dev/null || true

	case "${DISTRIB_TARGET:-}" in
		x86/*)
			OTA_URL_BASE="https://github.com/nanptr/openwrt-build-x86/releases/latest/download"
			OTA_RELEASES_URL="https://github.com/nanptr/openwrt-build-x86/releases"
			export OTA_URL_BASE OTA_RELEASES_URL
			return 0
		;;
	esac

	echo "ota: unsupported target '${DISTRIB_TARGET:-unknown}' (board '${board:-unknown}')" >&2
	return 1
}
