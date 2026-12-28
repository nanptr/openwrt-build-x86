#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULTS_SCRIPT="${REPO_ROOT}/files/etc/uci-defaults/99-x86-64-defaults"

TMPDIR_TEST="$(mktemp -d)"
cleanup() {
	rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT

PASS_COUNT=0

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

pass() {
	echo "PASS: $*"
	PASS_COUNT=$((PASS_COUNT + 1))
}

count_exact_line() {
	file="$1"
	target="$2"
	if [ ! -f "$file" ]; then
		echo 0
		return 0
	fi
	awk -v target="$target" '$0 == target { c++ } END { print c + 0 }' "$file"
}

assert_eq() {
	actual="$1"
	expected="$2"
	msg="$3"
	[ "$actual" = "$expected" ] || fail "${msg}: expected '${expected}', got '${actual}'"
}

assert_sysupgrade_clean() {
	conf="$1"
	ctx="$2"
	[ -f "$conf" ] || return 0
	if grep -Eq '^/etc/rc\.d/' "$conf"; then
		fail "${ctx}: sysupgrade.conf unexpectedly contains /etc/rc.d/ entry"
	fi
	if grep -Fqx '/etc/init.d/yamabiko' "$conf"; then
		fail "${ctx}: sysupgrade.conf unexpectedly contains /etc/init.d/yamabiko entry"
	fi
	if grep -Eq '^/opt/yamabiko($|/)' "$conf"; then
		fail "${ctx}: sysupgrade.conf unexpectedly contains /opt/yamabiko entry"
	fi
}

# Rewrite filesystem paths in a source script into an isolated sandbox directory.
# Never modifies or accesses host /etc, /rom, /var, /sys, or /opt.
build_sandbox_script() {
	sandbox="$1"
	out_script="$2"
	src_script="${3:-$DEFAULTS_SCRIPT}"

	sed \
		-e '/^[[:space:]]*#/b' \
		-e '/^[[:space:]]*for p in /b' \
		-e 's|grep -Fqx /etc/yamabiko/|__KEEP_GREP_YAMABIKO__|g' \
		-e 's|echo /etc/yamabiko/|__KEEP_ECHO_YAMABIKO__|g' \
		-e "s|\([[:space:]\">]\)/etc/|\1${sandbox}/etc/|g" \
		-e "s|^\(/etc/\)|${sandbox}\1|g" \
		-e "s|\([[:space:]\">]\)/rom/|\1${sandbox}/rom/|g" \
		-e "s|^\(/rom/\)|${sandbox}\1|g" \
		-e "s|\([[:space:]\">]\)/var/|\1${sandbox}/var/|g" \
		-e "s|\([[:space:]\">]\)/sys/|\1${sandbox}/sys/|g" \
		-e 's|__KEEP_GREP_YAMABIKO__|grep -Fqx /etc/yamabiko/|g' \
		-e 's|__KEEP_ECHO_YAMABIKO__|echo /etc/yamabiko/|g' \
		"$src_script" > "$out_script"

	# Safety guard: ensure no unrewritten host filesystem path remains in executable lines.
	leaked="$(
		sed \
			-e '/^[[:space:]]*#/d' \
			-e '/^[[:space:]]*for p in /d' \
			-e "s|'[^']*'||g" \
			-e 's|grep -Fqx /etc/yamabiko/||g' \
			-e 's|echo /etc/yamabiko/||g' \
			-e "s|${sandbox}/|__SANDBOX__/|g" \
			"$out_script" | grep -En '(^|[[:space:]">])/(etc|rom|var|sys|opt)/' || true
	)"
	if [ -n "$leaked" ]; then
		fail "sandbox rewrite safety check failed; unrewritten host path(s) found: ${leaked}"
	fi
}

setup_sandbox() {
	sandbox="$1"
	mkdir -p \
		"${sandbox}/bin" \
		"${sandbox}/etc/init.d" \
		"${sandbox}/etc/rc.d" \
		"${sandbox}/etc/yamabiko" \
		"${sandbox}/etc/nikki-cache" \
		"${sandbox}/etc/nikki/run" \
		"${sandbox}/state"

	# Mock uci so network/ttyd sections see already-configured values and skip cleanly.
	cat > "${sandbox}/bin/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ] && [ "${2:-}" = "get" ]; then
	case "${3:-}" in
		network.br_lan_dev.name)
			echo "br-lan"
			exit 0
			;;
		ttyd.@ttyd[0].url_override)
			echo "/ttyd/"
			exit 0
			;;
	esac
fi
exit 0
EOF
	chmod 755 "${sandbox}/bin/uci"

	# Mock main yamabiko init script (firmware-owned) so *.toml matching does not error.
	cat > "${sandbox}/etc/init.d/yamabiko" <<EOF
#!/bin/sh
case "\${1:-}" in
	enable)
		ln -sf ../init.d/yamabiko "${sandbox}/etc/rc.d/S95yamabiko"
		ln -sf ../init.d/yamabiko "${sandbox}/etc/rc.d/K10yamabiko"
		;;
	start)
		;;
esac
exit 0
EOF
	chmod 755 "${sandbox}/etc/init.d/yamabiko"

	echo 0 > "${sandbox}/state/jp3_enable_count"
	echo 0 > "${sandbox}/state/jp3_start_count"
}

install_mock_jp3_init() {
	sandbox="$1"
	enable_rc="${2:-0}"
	start_rc="${3:-0}"

	cat > "${sandbox}/etc/init.d/yamabiko-jp3" <<EOF
#!/bin/sh
set -eu
case "\${1:-}" in
	enable)
		c="\$(cat "${sandbox}/state/jp3_enable_count")"
		echo \$((c + 1)) > "${sandbox}/state/jp3_enable_count"
		if [ "${enable_rc}" = "0" ]; then
			ln -sf ../init.d/yamabiko-jp3 "${sandbox}/etc/rc.d/S96yamabiko-jp3"
			ln -sf ../init.d/yamabiko-jp3 "${sandbox}/etc/rc.d/K10yamabiko-jp3"
		fi
		exit ${enable_rc}
		;;
	start)
		c="\$(cat "${sandbox}/state/jp3_start_count")"
		echo \$((c + 1)) > "${sandbox}/state/jp3_start_count"
		exit ${start_rc}
		;;
esac
exit 0
EOF
	chmod 755 "${sandbox}/etc/init.d/yamabiko-jp3"
}

run_sandbox_defaults() {
	sh_cmd="$1"
	sandbox="$2"
	script_path="${sandbox}/99-x86-64-defaults.sandbox.sh"
	build_sandbox_script "$sandbox" "$script_path" "$DEFAULTS_SCRIPT"
	PATH="${sandbox}/bin:${PATH}" $sh_cmd "$script_path"
}

run_sandbox_jp3_block() {
	sh_cmd="$1"
	sandbox="$2"
	raw_block="${sandbox}/jp3_block.raw.sh"
	script_path="${sandbox}/jp3_block.sandbox.sh"
	{
		echo '#!/bin/sh'
		sed -n '/^# yamabiko-jp3/,$p' "$DEFAULTS_SCRIPT"
	} > "$raw_block"
	[ -s "$raw_block" ] || fail "failed to extract yamabiko-jp3 block from ${DEFAULTS_SCRIPT}"
	build_sandbox_script "$sandbox" "$script_path" "$raw_block"
	PATH="${sandbox}/bin:${PATH}" $sh_cmd "$script_path"
}

# Scenario a: syntax checks on real files/etc/uci-defaults/99-x86-64-defaults
sh -n "$DEFAULTS_SCRIPT" || fail "sh -n failed on ${DEFAULTS_SCRIPT}"
pass "Scenario a: sh -n syntax check passed on files/etc/uci-defaults/99-x86-64-defaults"

if command -v busybox >/dev/null 2>&1; then
	busybox sh -n "$DEFAULTS_SCRIPT" || fail "busybox sh -n failed on ${DEFAULTS_SCRIPT}"
	pass "Scenario a: busybox sh -n syntax check passed on files/etc/uci-defaults/99-x86-64-defaults"
fi

run_suite_with_shell() {
	sh_cmd="$1"
	sh_label="$2"
	suite_root="${TMPDIR_TEST}/suite_${sh_label}"
	mkdir -p "$suite_root"

	# Scenario b: OTA upgrade left init executable + jp3.toml, but S96/K10 symlinks missing;
	# then re-run a second time to verify idempotency.
	sb="${suite_root}/case_b"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
/etc/yamabiko/
EOF

	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario b (run 1): non-zero exit"
	en_cnt="$(cat "${sb}/state/jp3_enable_count")"
	st_cnt="$(cat "${sb}/state/jp3_start_count")"
	assert_eq "$en_cnt" "1" "[${sh_label}] Scenario b (run 1): enable count"
	[ "$st_cnt" -ge 1 ] || fail "[${sh_label}] Scenario b (run 1): expected start_count >= 1, got ${st_cnt}"
	[ -L "${sb}/etc/rc.d/S96yamabiko-jp3" ] && [ -e "${sb}/etc/rc.d/S96yamabiko-jp3" ] \
		|| fail "[${sh_label}] Scenario b (run 1): S96yamabiko-jp3 symlink missing"
	[ -L "${sb}/etc/rc.d/K10yamabiko-jp3" ] && [ -e "${sb}/etc/rc.d/K10yamabiko-jp3" ] \
		|| fail "[${sh_label}] Scenario b (run 1): K10yamabiko-jp3 symlink missing"
	jp3_lines="$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")"
	assert_eq "$jp3_lines" "1" "[${sh_label}] Scenario b (run 1): sysupgrade.conf jp3 line count"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario b (run 1)"

	# Re-run on same sandbox: enable must NOT be called again, sysupgrade.conf still has 1 line.
	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario b (run 2): non-zero exit"
	en_cnt2="$(cat "${sb}/state/jp3_enable_count")"
	st_cnt2="$(cat "${sb}/state/jp3_start_count")"
	assert_eq "$en_cnt2" "1" "[${sh_label}] Scenario b (run 2): enable count should stay 1"
	assert_eq "$st_cnt2" "2" "[${sh_label}] Scenario b (run 2): start count should be 2"
	jp3_lines2="$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")"
	assert_eq "$jp3_lines2" "1" "[${sh_label}] Scenario b (run 2): sysupgrade.conf jp3 line count"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario b (run 2)"
	pass "[${sh_label}] Scenario b: missing symlinks restored once (enable=1, start=1->2), idempotent on re-run"

	# Scenario b2: partial symlink missing (only K10 missing) and enable/start failure tolerance.
	sb="${suite_root}/case_b2"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb" 1 1
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	ln -sf ../init.d/yamabiko-jp3 "${sb}/etc/rc.d/S96yamabiko-jp3"
	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario b2: script should exit 0 even when enable/start fail"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "1" "[${sh_label}] Scenario b2: enable count when K10 missing"
	assert_eq "$(cat "${sb}/state/jp3_start_count")" "1" "[${sh_label}] Scenario b2: start still called after enable failure"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario b2"
	pass "[${sh_label}] Scenario b2: partial missing symlink triggers enable and enable/start failures are non-fatal"

	# Scenario c: both S96 and K10 symlinks already exist -> enable=0, start=1.
	sb="${suite_root}/case_c"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	ln -sf ../init.d/yamabiko-jp3 "${sb}/etc/rc.d/S96yamabiko-jp3"
	ln -sf ../init.d/yamabiko-jp3 "${sb}/etc/rc.d/K10yamabiko-jp3"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
/etc/init.d/yamabiko-jp3
EOF

	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario c: non-zero exit"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "0" "[${sh_label}] Scenario c: enable count"
	assert_eq "$(cat "${sb}/state/jp3_start_count")" "1" "[${sh_label}] Scenario c: start count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "1" \
		"[${sh_label}] Scenario c: sysupgrade.conf jp3 line count"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario c"
	pass "[${sh_label}] Scenario c: existing symlinks skip enable (enable=0, start=1, no duplicate sysupgrade entry)"

	# Scenario d: init executable, but /etc/yamabiko/jp3.toml missing -> enable=0, start=0, exit 0.
	sb="${suite_root}/case_d"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	# Put another toml to prove jp3 specifically checks jp3.toml, not *.toml.
	printf 'listen = "127.0.0.1:11081"\n' > "${sb}/etc/yamabiko/jp2.toml"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
EOF

	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario d: non-zero exit"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "0" "[${sh_label}] Scenario d: enable count"
	assert_eq "$(cat "${sb}/state/jp3_start_count")" "0" "[${sh_label}] Scenario d: start count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "1" \
		"[${sh_label}] Scenario d: sysupgrade.conf keeps executable jp3 init"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario d"
	pass "[${sh_label}] Scenario d: missing jp3.toml skips enable/start (enable=0, start=0, exit 0)"

	# Scenario e: /etc/init.d/yamabiko-jp3 missing -> enable=0, start=0, not added to sysupgrade.conf,
	# existing sysupgrade.conf entries preserved verbatim.
	sb="${suite_root}/case_e"
	setup_sandbox "$sb"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
/etc/custom-preserve.conf
EOF

	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario e: non-zero exit"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "0" "[${sh_label}] Scenario e: enable count"
	assert_eq "$(cat "${sb}/state/jp3_start_count")" "0" "[${sh_label}] Scenario e: start count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "0" \
		"[${sh_label}] Scenario e: missing init must not be added to sysupgrade.conf"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/nikki-cache")" "1" \
		"[${sh_label}] Scenario e: /etc/nikki-cache preserved"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/sysupgrade.conf")" "1" \
		"[${sh_label}] Scenario e: /etc/sysupgrade.conf preserved"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/custom-preserve.conf")" "1" \
		"[${sh_label}] Scenario e: custom entry preserved"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario e"

	# Also verify non-executable init script is silently skipped without writing sysupgrade.conf.
	sb="${suite_root}/case_e_nonexec"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	chmod 644 "${sb}/etc/init.d/yamabiko-jp3"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
EOF
	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario e (non-exec): non-zero exit"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "0" "[${sh_label}] Scenario e (non-exec): enable count"
	assert_eq "$(cat "${sb}/state/jp3_start_count")" "0" "[${sh_label}] Scenario e (non-exec): start count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "0" \
		"[${sh_label}] Scenario e (non-exec): non-exec init must not be added to sysupgrade.conf"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario e (non-exec)"
	pass "[${sh_label}] Scenario e: missing/non-exec init skipped cleanly without polluting sysupgrade.conf"

	# Scenario f: explicit anti-pollution check including legacy forbidden entries cleanup
	# while preserving /etc/init.d/yamabiko-jp3.
	sb="${suite_root}/case_f"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	cat > "${sb}/etc/sysupgrade.conf" <<'EOF'
/etc/nikki-cache
/etc/sysupgrade.conf
/etc/init.d/yamabiko
/etc/rc.d/S95yamabiko
/etc/rc.d/K10yamabiko
/opt/yamabiko
/opt/yamabiko/
EOF
	run_sandbox_defaults "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario f: non-zero exit"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario f"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "1" \
		"[${sh_label}] Scenario f: /etc/init.d/yamabiko-jp3 present after legacy cleanup"
	pass "[${sh_label}] Scenario f: no /etc/rc.d/, /etc/init.d/yamabiko, or /opt/yamabiko entries in sysupgrade.conf"

	# Scenario g: sysupgrade.conf without trailing newline must not glue entries together
	# and must remain idempotent on re-run.
	sb="${suite_root}/case_g"
	setup_sandbox "$sb"
	install_mock_jp3_init "$sb"
	printf 'listen = "127.0.0.1:11087"\n' > "${sb}/etc/yamabiko/jp3.toml"
	printf '/etc/nikki-cache\n/etc/custom-no-newline' > "${sb}/etc/sysupgrade.conf"

	run_sandbox_jp3_block "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario g (run 1): non-zero exit"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/custom-no-newline")" "1" \
		"[${sh_label}] Scenario g (run 1): /etc/custom-no-newline exact line count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "1" \
		"[${sh_label}] Scenario g (run 1): /etc/init.d/yamabiko-jp3 exact line count"
	if grep -Fq '/etc/custom-no-newline/etc/init.d/yamabiko-jp3' "${sb}/etc/sysupgrade.conf"; then
		fail "[${sh_label}] Scenario g (run 1): glued line /etc/custom-no-newline/etc/init.d/yamabiko-jp3 found"
	fi
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "1" "[${sh_label}] Scenario g (run 1): enable count"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario g (run 1)"

	run_sandbox_jp3_block "$sh_cmd" "$sb" || fail "[${sh_label}] Scenario g (run 2): non-zero exit"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/custom-no-newline")" "1" \
		"[${sh_label}] Scenario g (run 2): /etc/custom-no-newline exact line count"
	assert_eq "$(count_exact_line "${sb}/etc/sysupgrade.conf" "/etc/init.d/yamabiko-jp3")" "1" \
		"[${sh_label}] Scenario g (run 2): /etc/init.d/yamabiko-jp3 exact line count"
	assert_eq "$(cat "${sb}/state/jp3_enable_count")" "1" "[${sh_label}] Scenario g (run 2): enable count should stay 1"
	assert_sysupgrade_clean "${sb}/etc/sysupgrade.conf" "[${sh_label}] Scenario g (run 2)"
	pass "[${sh_label}] Scenario g: sysupgrade.conf without trailing newline safely separated and idempotent on re-run"
}

run_suite_with_shell "sh" "sh"
if command -v busybox >/dev/null 2>&1; then
	run_suite_with_shell "busybox sh" "busybox_sh"
fi

echo "ALL UCI-DEFAULTS YAMABIKO-JP3 TESTS PASSED (${PASS_COUNT} passed)"
exit 0
