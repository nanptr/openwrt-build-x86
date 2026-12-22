#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INIT_SCRIPT="${REPO_ROOT}/files/etc/init.d/yamabiko"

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

# 1. Syntax check with sh -n (and busybox ash -n if available)
sh -n "$INIT_SCRIPT" || fail "sh -n failed on $INIT_SCRIPT"
pass "sh -n syntax check passed on files/etc/init.d/yamabiko"

if command -v busybox >/dev/null 2>&1; then
	busybox ash -n "$INIT_SCRIPT" || fail "busybox ash -n failed on $INIT_SCRIPT"
	pass "busybox ash -n syntax check passed on files/etc/init.d/yamabiko"
fi

# Extract ensure_binary function into a standalone sourceable file
FUNC_FILE="${TMPDIR_TEST}/ensure_binary.sh"
awk '
	/^ensure_binary\(\)/ { in_fn = 1 }
	in_fn { print }
	in_fn && /^}/ { exit }
' "$INIT_SCRIPT" > "$FUNC_FILE"

[ -s "$FUNC_FILE" ] || fail "failed to extract ensure_binary from $INIT_SCRIPT"

make_fake_bin() {
	out="$1"
	ver="$2"
	cat > "$out" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-version" ]; then
	echo "yamabiko ${ver} (wire protocol 2; fake)"
	exit 0
fi
exit 0
EOF
	chmod 755 "$out"
}

make_corrupt_bin() {
	out="$1"
	cat > "$out" <<'EOF'
#!/bin/sh
exit 1
EOF
	chmod 755 "$out"
}

make_rom_gz() {
	out_gz="$1"
	ver="$2"
	tmp_src="${TMPDIR_TEST}/src_${ver}_$$"
	make_fake_bin "$tmp_src" "$ver"
	gzip -9 -n -c "$tmp_src" > "$out_gz"
	rm -f "$tmp_src"
}

run_suite_with_shell() {
	sh_cmd="$1"
	sh_label="$2"
	work="${TMPDIR_TEST}/suite_${sh_label}"
	mkdir -p "$work"

	rom_new="${work}/rom_310.30.gz"
	rom_bad="${work}/rom_bad.gz"
	make_rom_gz "$rom_new" "310.30"
	printf 'corrupted-not-gzip-data' > "$rom_bad"

	# Case 1: bin does not exist -> extracted from rom
	bin1="${work}/case1/opt/yamabiko/yamabiko"
	out1="$($sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin1' YB_ROM_GZ='$rom_new' ensure_binary; printf '%s\n' \"\$YB_BIN_UPDATED\"")"
	[ "$out1" = "1" ] || fail "[$sh_label] Case 1: expected YB_BIN_UPDATED=1, got '$out1'"
	[ -x "$bin1" ] || fail "[$sh_label] Case 1: bin not executable"
	v1="$("$bin1" -version | awk '{print $2; exit}')"
	[ "$v1" = "310.30" ] || fail "[$sh_label] Case 1: expected 310.30, got '$v1'"
	pass "[$sh_label] Case 1: missing bin extracted from rom (version 310.30, updated=1)"

	# Case 2: bin corrupted (-version exits 1) -> replaced from rom
	bin2="${work}/case2/yamabiko"
	mkdir -p "${work}/case2"
	make_corrupt_bin "$bin2"
	out2="$($sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin2' YB_ROM_GZ='$rom_new' ensure_binary; printf '%s\n' \"\$YB_BIN_UPDATED\"")"
	[ "$out2" = "1" ] || fail "[$sh_label] Case 2: expected YB_BIN_UPDATED=1, got '$out2'"
	v2="$("$bin2" -version | awk '{print $2; exit}')"
	[ "$v2" = "310.30" ] || fail "[$sh_label] Case 2: expected 310.30, got '$v2'"
	pass "[$sh_label] Case 2: corrupted bin replaced from rom (version 310.30, updated=1)"

	# Case 3: bin works but version differs from rom -> replaced with rom version
	bin3="${work}/case3/yamabiko"
	mkdir -p "${work}/case3"
	make_fake_bin "$bin3" "309.0-rc.3"
	ino3_before="$(stat -c '%i' "$bin3")"
	out3="$($sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin3' YB_ROM_GZ='$rom_new' ensure_binary; printf '%s\n' \"\$YB_BIN_UPDATED\"")"
	ino3_after="$(stat -c '%i' "$bin3")"
	[ "$out3" = "1" ] || fail "[$sh_label] Case 3: expected YB_BIN_UPDATED=1, got '$out3'"
	[ "$ino3_before" != "$ino3_after" ] || fail "[$sh_label] Case 3: expected inode to change on atomic replace"
	v3="$("$bin3" -version | awk '{print $2; exit}')"
	[ "$v3" = "310.30" ] || fail "[$sh_label] Case 3: expected 310.30, got '$v3'"
	pass "[$sh_label] Case 3: outdated working bin (309.0-rc.3) atomically replaced by rom (310.30)"

	# Case 4a: bin version matches rom -> NOT replaced (inode unchanged)
	ino4_before="$(stat -c '%i' "$bin3")"
	out4a="$($sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin3' YB_ROM_GZ='$rom_new' ensure_binary; printf '%s\n' \"\$YB_BIN_UPDATED\"")"
	ino4_after="$(stat -c '%i' "$bin3")"
	[ "$out4a" = "0" ] || fail "[$sh_label] Case 4a: expected YB_BIN_UPDATED=0, got '$out4a'"
	[ "$ino4_before" = "$ino4_after" ] || fail "[$sh_label] Case 4a: bin inode changed when version already matched"
	pass "[$sh_label] Case 4a: matching bin not replaced (inode preserved, updated=0)"

	# Case 4b: corrupted rom does NOT destroy existing valid bin
	out4b="$($sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin3' YB_ROM_GZ='$rom_bad' ensure_binary; printf '%s\n' \"\$YB_BIN_UPDATED\"")"
	ino4b_after="$(stat -c '%i' "$bin3")"
	v4b="$("$bin3" -version | awk '{print $2; exit}')"
	[ "$out4b" = "0" ] || fail "[$sh_label] Case 4b: expected YB_BIN_UPDATED=0, got '$out4b'"
	[ "$ino4_before" = "$ino4b_after" ] || fail "[$sh_label] Case 4b: bad rom disturbed existing good bin"
	[ "$v4b" = "310.30" ] || fail "[$sh_label] Case 4b: existing good bin broken"
	if ls "${work}/case3/"*.tmp.* >/dev/null 2>&1; then
		fail "[$sh_label] Case 4b: leftover tmp file found"
	fi
	pass "[$sh_label] Case 4b: bad rom leaves existing good bin intact (exit 0, no leftover tmp)"

	# Case 5: missing rom with good bin -> 0; missing rom & missing bin -> non-zero
	$sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='$bin3' YB_ROM_GZ='${work}/nonexistent.gz' ensure_binary" \
		|| fail "[$sh_label] Case 5a: missing rom with good bin should return 0"
	if $sh_cmd -c "set -eu; . '$FUNC_FILE'; YB_BIN_PATH='${work}/no_bin' YB_ROM_GZ='${work}/nonexistent.gz' ensure_binary"; then
		fail "[$sh_label] Case 5b: missing rom and missing bin should return non-zero"
	fi
	pass "[$sh_label] Case 5: missing rom fallback behavior verified"
}

run_suite_with_shell "sh" "sh"
if command -v busybox >/dev/null 2>&1; then
	run_suite_with_shell "busybox ash" "busybox_ash"
fi

echo "ALL INIT TESTS PASSED (${PASS_COUNT} passed)"
