#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET_SCRIPT="${REPO_ROOT}/scripts/check-yamabiko-release.sh"

TMPDIR_TEST="$(mktemp -d)"
cleanup() {
	rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

fail() {
	echo "FAIL: $*" >&2
	FAIL_COUNT=$((FAIL_COUNT + 1))
	exit 1
}

pass() {
	echo "PASS: $*"
	PASS_COUNT=$((PASS_COUNT + 1))
}

# Syntax check both bash and POSIX sh
bash -n "$TARGET_SCRIPT" || fail "bash -n failed on $TARGET_SCRIPT"
sh -n "$TARGET_SCRIPT" || fail "sh -n failed on $TARGET_SCRIPT"
pass "syntax check (bash -n and sh -n) on scripts/check-yamabiko-release.sh"

# Create mock gh CLI
MOCK_BIN="${TMPDIR_TEST}/mockbin"
mkdir -p "$MOCK_BIN"
cat > "${MOCK_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [ -z "${MOCK_STATE_DIR:-}" ]; then
	echo "mock gh: MOCK_STATE_DIR not set" >&2
	exit 2
fi

cmd="${1:-}"
shift || true

case "$cmd" in
	api)
		endpoint="${1:-}"
		endpoint_no_query="${endpoint%%\?*}"
		case "$endpoint_no_query" in
			repos/*/releases)
				f="${MOCK_STATE_DIR}/tsubasa_releases.json"
				if [ -f "$f" ]; then
					cat "$f"
					exit 0
				fi
				echo '{"message":"Not Found"}' >&2
				exit 1
				;;
			repos/*/releases/tags/*)
				tag="${endpoint_no_query##*/}"
				f="${MOCK_STATE_DIR}/yamabiko_tag_${tag}.json"
				if [ -f "$f" ]; then
					cat "$f"
					exit 0
				fi
				echo '{"message":"Not Found"}' >&2
				exit 1
				;;
			*)
				echo "mock gh api: unexpected endpoint ${endpoint}" >&2
				exit 2
				;;
		esac
		;;
	release)
		sub="${1:-}"
		shift || true
		if [ "$sub" != "download" ]; then
			echo "mock gh release: unexpected subcommand ${sub}" >&2
			exit 2
		fi
		tag="${1:-}"
		shift || true
		dest_dir="."
		patterns=()
		while [ "$#" -gt 0 ]; do
			case "$1" in
				-R|--repo)
					shift 2
					;;
				-p|--pattern)
					patterns+=("$2")
					shift 2
					;;
				-D|--dir)
					dest_dir="$2"
					shift 2
					;;
				--clobber)
					shift
					;;
				*)
					shift
					;;
			esac
		done
		asset_dir="${MOCK_STATE_DIR}/assets/${tag}"
		mkdir -p "$dest_dir"
		for pat in "${patterns[@]}"; do
			if [ ! -f "${asset_dir}/${pat}" ]; then
				echo "mock gh release download: asset ${pat} not found for ${tag}" >&2
				exit 1
			fi
			cp "${asset_dir}/${pat}" "${dest_dir}/${pat}"
		done
		exit 0
		;;
	*)
		echo "mock gh: unexpected command ${cmd}" >&2
		exit 2
		;;
esac
EOF
chmod 755 "${MOCK_BIN}/gh"

make_fake_binary() {
	local out_path="$1"
	local reported_ver="$2"
	cat > "$out_path" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-version" ]; then
	echo "yamabiko ${reported_ver} (wire protocol 2; fake)"
	exit 0
fi
exit 0
EOF
	chmod 755 "$out_path"
}

make_repo_fixture() {
	local repo_dir="$1"
	local ver="$2"
	mkdir -p "${repo_dir}/files/usr/share/yamabiko"
	local tmpbin="${TMPDIR_TEST}/fixture_bin_${ver}_$$"
	make_fake_binary "$tmpbin" "$ver"
	gzip -9 -n -c "$tmpbin" > "${repo_dir}/files/usr/share/yamabiko/yamabiko.gz"
	chmod 644 "${repo_dir}/files/usr/share/yamabiko/yamabiko.gz"
	rm -f "$tmpbin"
	printf '%s\n' "$ver" > "${repo_dir}/yamabiko-version.txt"
}

make_release_assets() {
	local state_dir="$1"
	local tag="$2"
	local ver="$3"
	local reported_ver="$4"
	local layout="$5"       # subdir | root
	local sum_style="$6"    # space | star
	local corrupt_sha="$7"  # 0 | 1

	local asset_dir="${state_dir}/assets/${tag}"
	local build_dir="${TMPDIR_TEST}/pkg_${tag}_${RANDOM}"
	mkdir -p "$asset_dir" "$build_dir"

	local tar_name="yamabiko-${ver}-linux-amd64.tar.gz"
	local sums_name="SHA256SUMS-${ver}"

	if [ "$layout" = "subdir" ]; then
		mkdir -p "${build_dir}/yamabiko-${ver}-linux-amd64"
		make_fake_binary "${build_dir}/yamabiko-${ver}-linux-amd64/yamabiko" "$reported_ver"
		tar -czf "${asset_dir}/${tar_name}" -C "$build_dir" "yamabiko-${ver}-linux-amd64"
	else
		make_fake_binary "${build_dir}/yamabiko" "$reported_ver"
		tar -czf "${asset_dir}/${tar_name}" -C "$build_dir" "yamabiko"
	fi
	rm -rf "$build_dir"

	local sha
	sha="$(sha256sum "${asset_dir}/${tar_name}" | awk '{print $1}')"
	if [ "$corrupt_sha" = "1" ]; then
		sha="0000000000000000000000000000000000000000000000000000000000000000"
	fi

	if [ "$sum_style" = "star" ]; then
		printf '%s *%s\n' "$sha" "$tar_name" > "${asset_dir}/${sums_name}"
	else
		printf '%s  %s\n' "$sha" "$tar_name" > "${asset_dir}/${sums_name}"
	fi
}

file_sha() {
	sha256sum "$1" | awk '{print $1}'
}

run_checker() {
	local repo_dir="$1"
	local state_dir="$2"
	local gh_out="$3"
	local force="${4:-0}"
	PATH="${MOCK_BIN}:${PATH}" \
	MOCK_STATE_DIR="$state_dir" \
	REPO_DIR="$repo_dir" \
	FORCE_UPDATE="$force" \
	GITHUB_OUTPUT="$gh_out" \
	"$TARGET_SCRIPT"
}

# =====================================================================
# Case A: Already up-to-date (same version + matching bundled binary)
# =====================================================================
case_a_repo="${TMPDIR_TEST}/case_a_repo"
case_a_state="${TMPDIR_TEST}/case_a_state"
case_a_out="${TMPDIR_TEST}/case_a_gh_output"
mkdir -p "$case_a_state"
: > "$case_a_out"
make_repo_fixture "$case_a_repo" "310.30"
cat > "${case_a_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v310.30", "draft": false, "prerelease": false}
]
EOF

gz_sha_before="$(file_sha "${case_a_repo}/files/usr/share/yamabiko/yamabiko.gz")"
txt_sha_before="$(file_sha "${case_a_repo}/yamabiko-version.txt")"

out_a="$(run_checker "$case_a_repo" "$case_a_state" "$case_a_out" 0)"
gz_sha_after="$(file_sha "${case_a_repo}/files/usr/share/yamabiko/yamabiko.gz")"
txt_sha_after="$(file_sha "${case_a_repo}/yamabiko-version.txt")"

[ "$gz_sha_before" = "$gz_sha_after" ] || fail "Case A: yamabiko.gz changed unexpectedly"
[ "$txt_sha_before" = "$txt_sha_after" ] || fail "Case A: yamabiko-version.txt changed unexpectedly"
grep -q '^version=310.30$' "$case_a_out" || fail "Case A: missing version=310.30 in GITHUB_OUTPUT"
grep -q '^updated=false$' "$case_a_out" || fail "Case A: missing updated=false in GITHUB_OUTPUT"
printf '%s\n' "$out_a" | grep -q 'status=up-to-date' || fail "Case A: missing status=up-to-date summary (took another branch)"
pass "Case A: up-to-date idempotency (exit 0, files untouched, updated=false)"

# =====================================================================
# Case B: Skip draft and prerelease in tsubasa, pick latest stable
# =====================================================================
case_b_repo="${TMPDIR_TEST}/case_b_repo"
case_b_state="${TMPDIR_TEST}/case_b_state"
case_b_out="${TMPDIR_TEST}/case_b_gh_output"
mkdir -p "$case_b_state"
: > "$case_b_out"
make_repo_fixture "$case_b_repo" "310.30"
cat > "${case_b_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v999.99", "draft": true, "prerelease": false},
  {"tag_name": "v999.98-rc.1", "draft": false, "prerelease": true},
  {"tag_name": "v311.10", "draft": false, "prerelease": false},
  {"tag_name": "v310.30", "draft": false, "prerelease": false}
]
EOF
cat > "${case_b_state}/yamabiko_tag_v311.10.json" <<'EOF'
{
  "tag_name": "v311.10",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-311.10-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-311.10"}
  ]
}
EOF
make_release_assets "$case_b_state" "v311.10" "311.10" "311.10" "subdir" "space" "0"

out_b="$(run_checker "$case_b_repo" "$case_b_state" "$case_b_out" 0)"
[ "$(tr -d '[:space:]' < "${case_b_repo}/yamabiko-version.txt")" = "311.10" ] || fail "Case B: expected 311.10"
grep -q '^version=311.10$' "$case_b_out" || fail "Case B: missing version=311.10 in GITHUB_OUTPUT"
grep -q '^updated=true$' "$case_b_out" || fail "Case B: missing updated=true in GITHUB_OUTPUT"
pass "Case B: skipped draft/prerelease and picked latest stable v311.10"

# =====================================================================
# Case C: tsubasa has v9.9.9, yamabiko release 404 / missing asset / prerelease -> exit 0, files untouched
# =====================================================================
for subcase in 404 missing_sums prerelease; do
	case_c_repo="${TMPDIR_TEST}/case_c_${subcase}_repo"
	case_c_state="${TMPDIR_TEST}/case_c_${subcase}_state"
	case_c_out="${TMPDIR_TEST}/case_c_${subcase}_gh_output"
	mkdir -p "$case_c_state"
	: > "$case_c_out"
	make_repo_fixture "$case_c_repo" "310.30"
	cat > "${case_c_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v9.9.9", "draft": false, "prerelease": false}
]
EOF
	if [ "$subcase" = "missing_sums" ]; then
		cat > "${case_c_state}/yamabiko_tag_v9.9.9.json" <<'EOF'
{
  "tag_name": "v9.9.9",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-9.9.9-linux-amd64.tar.gz"}
  ]
}
EOF
	elif [ "$subcase" = "prerelease" ]; then
		cat > "${case_c_state}/yamabiko_tag_v9.9.9.json" <<'EOF'
{
  "tag_name": "v9.9.9",
  "draft": false,
  "prerelease": true,
  "assets": [
    {"name": "yamabiko-9.9.9-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-9.9.9"}
  ]
}
EOF
	fi

	gz_before="$(file_sha "${case_c_repo}/files/usr/share/yamabiko/yamabiko.gz")"
	txt_before="$(file_sha "${case_c_repo}/yamabiko-version.txt")"

	out_c="$(run_checker "$case_c_repo" "$case_c_state" "$case_c_out" 0)"
	gz_after="$(file_sha "${case_c_repo}/files/usr/share/yamabiko/yamabiko.gz")"
	txt_after="$(file_sha "${case_c_repo}/yamabiko-version.txt")"

	[ "$gz_before" = "$gz_after" ] || fail "Case C (${subcase}): yamabiko.gz modified"
	[ "$txt_before" = "$txt_after" ] || fail "Case C (${subcase}): yamabiko-version.txt modified"
	printf '%s\n' "$out_c" | grep -q '未就绪' || fail "Case C (${subcase}): missing waiting message in output"
	grep -q '^updated=false$' "$case_c_out" || fail "Case C (${subcase}): expected updated=false"
	pass "Case C (${subcase}): yamabiko release not ready -> exit 0, files untouched"
done

# =====================================================================
# Case D: SHA256SUMS mismatch -> non-zero exit, files untouched
# =====================================================================
case_d_repo="${TMPDIR_TEST}/case_d_repo"
case_d_state="${TMPDIR_TEST}/case_d_state"
case_d_out="${TMPDIR_TEST}/case_d_gh_output"
mkdir -p "$case_d_state"
: > "$case_d_out"
make_repo_fixture "$case_d_repo" "310.30"
cat > "${case_d_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v9.9.9", "draft": false, "prerelease": false}
]
EOF
cat > "${case_d_state}/yamabiko_tag_v9.9.9.json" <<'EOF'
{
  "tag_name": "v9.9.9",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-9.9.9-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-9.9.9"}
  ]
}
EOF
make_release_assets "$case_d_state" "v9.9.9" "9.9.9" "9.9.9" "subdir" "space" "1"

gz_before="$(file_sha "${case_d_repo}/files/usr/share/yamabiko/yamabiko.gz")"
txt_before="$(file_sha "${case_d_repo}/yamabiko-version.txt")"

if run_checker "$case_d_repo" "$case_d_state" "$case_d_out" 0 >/dev/null 2>&1; then
	fail "Case D: expected non-zero exit on SHA256 mismatch"
fi

[ "$gz_before" = "$(file_sha "${case_d_repo}/files/usr/share/yamabiko/yamabiko.gz")" ] || fail "Case D: yamabiko.gz modified"
[ "$txt_before" = "$(file_sha "${case_d_repo}/yamabiko-version.txt")" ] || fail "Case D: yamabiko-version.txt modified"
pass "Case D: SHA256 mismatch rejected with non-zero exit, files untouched"

# =====================================================================
# Case E: Binary -version mismatch (expected 9.9.9, binary reports 1.2.3)
# =====================================================================
case_e_repo="${TMPDIR_TEST}/case_e_repo"
case_e_state="${TMPDIR_TEST}/case_e_state"
case_e_out="${TMPDIR_TEST}/case_e_gh_output"
mkdir -p "$case_e_state"
: > "$case_e_out"
make_repo_fixture "$case_e_repo" "310.30"
cat > "${case_e_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v9.9.9", "draft": false, "prerelease": false}
]
EOF
cat > "${case_e_state}/yamabiko_tag_v9.9.9.json" <<'EOF'
{
  "tag_name": "v9.9.9",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-9.9.9-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-9.9.9"}
  ]
}
EOF
make_release_assets "$case_e_state" "v9.9.9" "9.9.9" "1.2.3" "subdir" "space" "0"

gz_before="$(file_sha "${case_e_repo}/files/usr/share/yamabiko/yamabiko.gz")"
txt_before="$(file_sha "${case_e_repo}/yamabiko-version.txt")"

if run_checker "$case_e_repo" "$case_e_state" "$case_e_out" 0 >/dev/null 2>&1; then
	fail "Case E: expected non-zero exit on binary -version mismatch"
fi

[ "$gz_before" = "$(file_sha "${case_e_repo}/files/usr/share/yamabiko/yamabiko.gz")" ] || fail "Case E: yamabiko.gz modified"
[ "$txt_before" = "$(file_sha "${case_e_repo}/yamabiko-version.txt")" ] || fail "Case E: yamabiko-version.txt modified"
pass "Case E: binary -version mismatch rejected with non-zero exit, files untouched"

# =====================================================================
# Case F: Normal update (star-format SHA256SUMS + subdir layout)
# =====================================================================
case_f_repo="${TMPDIR_TEST}/case_f_repo"
case_f_state="${TMPDIR_TEST}/case_f_state"
case_f_out="${TMPDIR_TEST}/case_f_gh_output"
mkdir -p "$case_f_state"
: > "$case_f_out"
make_repo_fixture "$case_f_repo" "310.30"
cat > "${case_f_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v312.50", "draft": false, "prerelease": false}
]
EOF
cat > "${case_f_state}/yamabiko_tag_v312.50.json" <<'EOF'
{
  "tag_name": "v312.50",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-312.50-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-312.50"}
  ]
}
EOF
make_release_assets "$case_f_state" "v312.50" "312.50" "312.50" "subdir" "star" "0"

out_f="$(run_checker "$case_f_repo" "$case_f_state" "$case_f_out" 0)"
[ "$(tr -d '[:space:]' < "${case_f_repo}/yamabiko-version.txt")" = "312.50" ] || fail "Case F: yamabiko-version.txt not updated to 312.50"
gunzip -t "${case_f_repo}/files/usr/share/yamabiko/yamabiko.gz" || fail "Case F: gunzip -t failed"
gunzip -c "${case_f_repo}/files/usr/share/yamabiko/yamabiko.gz" > "${TMPDIR_TEST}/case_f_bin"
chmod 755 "${TMPDIR_TEST}/case_f_bin"
ver_f="$("${TMPDIR_TEST}/case_f_bin" -version | awk '{print $2; exit}')"
[ "$ver_f" = "312.50" ] || fail "Case F: extracted binary version mismatch: ${ver_f}"
grep -q '^version=312.50$' "$case_f_out" || fail "Case F: missing version=312.50 in GITHUB_OUTPUT"
grep -q '^updated=true$' "$case_f_out" || fail "Case F: missing updated=true in GITHUB_OUTPUT"
pass "Case F: normal update to 312.50 succeeded (gunzip -t + -version + GITHUB_OUTPUT verified)"

# =====================================================================
# Case G: Corrupted local yamabiko.gz with matching version txt -> self-repair
# =====================================================================
case_g_repo="${TMPDIR_TEST}/case_g_repo"
case_g_state="${TMPDIR_TEST}/case_g_state"
case_g_out="${TMPDIR_TEST}/case_g_gh_output"
mkdir -p "$case_g_state" "${case_g_repo}/files/usr/share/yamabiko"
: > "$case_g_out"
printf '310.30\n' > "${case_g_repo}/yamabiko-version.txt"
printf 'not-a-valid-gzip' > "${case_g_repo}/files/usr/share/yamabiko/yamabiko.gz"
cat > "${case_g_state}/tsubasa_releases.json" <<'EOF'
[
  {"tag_name": "v310.30", "draft": false, "prerelease": false}
]
EOF
cat > "${case_g_state}/yamabiko_tag_v310.30.json" <<'EOF'
{
  "tag_name": "v310.30",
  "draft": false,
  "prerelease": false,
  "assets": [
    {"name": "yamabiko-310.30-linux-amd64.tar.gz"},
    {"name": "SHA256SUMS-310.30"}
  ]
}
EOF
make_release_assets "$case_g_state" "v310.30" "310.30" "310.30" "root" "space" "0"

out_g="$(run_checker "$case_g_repo" "$case_g_state" "$case_g_out" 0)"
gunzip -t "${case_g_repo}/files/usr/share/yamabiko/yamabiko.gz" || fail "Case G: repaired yamabiko.gz failed gunzip -t"
grep -q '^updated=true$' "$case_g_out" || fail "Case G: expected updated=true on self-repair"
pass "Case G: corrupted local yamabiko.gz self-repaired (root-layout archive verified)"

# =====================================================================
# Case H: FORCE_UPDATE=1 re-downloads even when version matches
# =====================================================================
case_h_out="${TMPDIR_TEST}/case_h_gh_output"
: > "$case_h_out"
out_h="$(run_checker "$case_g_repo" "$case_g_state" "$case_h_out" 1)"
grep -q '^version=310.30$' "$case_h_out" || fail "Case H: missing version=310.30"
grep -q '^updated=true$' "$case_h_out" || fail "Case H: expected updated=true with FORCE_UPDATE=1"
pass "Case H: FORCE_UPDATE=1 forced re-download and repack"

echo "ALL CHECKS PASSED (${PASS_COUNT} passed, ${FAIL_COUNT} failed)"
