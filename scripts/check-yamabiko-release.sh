#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="${REPO_DIR:-.}"
TSUBASA_REPO="${TSUBASA_REPO:-AFK-in-RL/tsubasa}"
YAMABIKO_REPO="${YAMABIKO_REPO:-AFK-in-RL/yamabiko}"
FORCE_UPDATE="${FORCE_UPDATE:-0}"

GZ_FILE="${REPO_DIR}/files/usr/share/yamabiko/yamabiko.gz"
VERSION_FILE="${REPO_DIR}/yamabiko-version.txt"

TMPDIR_WORK="$(mktemp -d)"
GZ_TMP=""
VER_TMP=""

cleanup() {
	rm -rf "$TMPDIR_WORK"
	if [ -n "$GZ_TMP" ]; then
		rm -f "$GZ_TMP"
	fi
	if [ -n "$VER_TMP" ]; then
		rm -f "$VER_TMP"
	fi
}
trap cleanup EXIT

write_github_output() {
	local out_ver="$1"
	local out_updated="$2"
	if [ -n "${GITHUB_OUTPUT:-}" ] && [ -f "$GITHUB_OUTPUT" ]; then
		printf 'version=%s\nupdated=%s\n' "$out_ver" "$out_updated" >> "$GITHUB_OUTPUT"
	fi
}

# 1. Query latest non-draft, non-prerelease tsubasa release
tsubasa_json="$(gh api "repos/${TSUBASA_REPO}/releases?per_page=20")"
tag="$(printf '%s' "$tsubasa_json" | jq -r '[.[] | select((.draft // false) == false and (.prerelease // false) == false)] | .[0].tag_name // empty')"

if [ -z "$tag" ]; then
	echo "ERROR: no stable release found in ${TSUBASA_REPO}" >&2
	exit 1
fi

ver="${tag#v}"
if [ -z "$ver" ] || ! printf '%s\n' "$ver" | grep -Eq '^[0-9][0-9.]*[0-9]$'; then
	echo "ERROR: invalid version '${ver}' parsed from tag '${tag}'" >&2
	exit 1
fi
case "$ver" in
	*..*)
		echo "ERROR: invalid version '${ver}' (contains consecutive dots)" >&2
		exit 1
		;;
esac

echo "Latest stable ${TSUBASA_REPO} release: ${tag} (version ${ver})"

# 2. Idempotency check (skip when already up-to-date and bundled binary is valid and matches)
cur_ver=""
if [ -f "$VERSION_FILE" ]; then
	cur_ver="$(tr -d '[:space:]' < "$VERSION_FILE" 2>/dev/null || true)"
fi

if [ "$FORCE_UPDATE" != "1" ] && [ "$cur_ver" = "$ver" ]; then
	if [ -f "$GZ_FILE" ] && gunzip -t "$GZ_FILE" 2>/dev/null; then
		cur_bin="$TMPDIR_WORK/cur_yamabiko"
		if gunzip -c "$GZ_FILE" > "$cur_bin" 2>/dev/null && chmod 755 "$cur_bin"; then
			cur_bin_vstr="$("$cur_bin" -version 2>/dev/null || true)"
			cur_bin_ver="$(printf '%s\n' "$cur_bin_vstr" | awk '{print $2; exit}')"
			if [ "$cur_bin_ver" = "$ver" ]; then
				echo "版本未变化且内置二进制一致 (${ver})，跳过更新。"
				echo "SUMMARY version=${ver} updated=false status=up-to-date"
				write_github_output "$ver" "false"
				exit 0
			fi
		fi
	fi
	echo "本地 yamabiko-version.txt 已为 ${ver}，但内置 yamabiko.gz 缺失、损坏或版本不一致，将重新下载修复。"
fi

# 3. Query matching yamabiko client release and verify assets are ready
yb_tag="$tag"
yb_json=""
if ! yb_json="$(gh api "repos/${YAMABIKO_REPO}/releases/tags/${yb_tag}" 2>/dev/null)"; then
	if [ "$yb_tag" != "v${ver}" ]; then
		yb_tag="v${ver}"
		yb_json="$(gh api "repos/${YAMABIKO_REPO}/releases/tags/${yb_tag}" 2>/dev/null || true)"
	else
		yb_json=""
	fi
fi

if [ -z "$yb_json" ] || ! printf '%s' "$yb_json" | jq -e 'type == "object" and (.tag_name | type == "string") and (.tag_name | length > 0)' >/dev/null 2>&1; then
	echo "tsubasa 已发布 ${tag}，但 ${YAMABIKO_REPO} 配套客户端 release 尚未就绪，跳过本次更新，等下次定时检查重试。"
	echo "SUMMARY version=${ver} updated=false status=waiting-client"
	write_github_output "$ver" "false"
	exit 0
fi

yb_draft="$(printf '%s' "$yb_json" | jq -r '.draft // false')"
yb_prerelease="$(printf '%s' "$yb_json" | jq -r '.prerelease // false')"
if [ "$yb_draft" = "true" ] || [ "$yb_prerelease" = "true" ]; then
	echo "tsubasa 已发布 ${tag}，但 ${YAMABIKO_REPO} 对应 release 仍为 draft/prerelease 未就绪，跳过本次更新，等下次定时检查重试。"
	echo "SUMMARY version=${ver} updated=false status=waiting-client"
	write_github_output "$ver" "false"
	exit 0
fi

tarball_name="yamabiko-${ver}-linux-amd64.tar.gz"
sums_name="SHA256SUMS-${ver}"

has_tarball="$(printf '%s' "$yb_json" | jq -r --arg n "$tarball_name" '[.assets[]? | select(.name == $n)] | length')"
has_sums="$(printf '%s' "$yb_json" | jq -r --arg n "$sums_name" '[.assets[]? | select(.name == $n)] | length')"

if [ "$has_tarball" -lt 1 ] || [ "$has_sums" -lt 1 ]; then
	echo "tsubasa 已发布 ${tag}，但 ${YAMABIKO_REPO} 配套客户端资产未就绪（需要 ${tarball_name} 与 ${sums_name}），跳过本次更新，等下次定时检查重试。"
	echo "SUMMARY version=${ver} updated=false status=waiting-client"
	write_github_output "$ver" "false"
	exit 0
fi

dl_tag="$(printf '%s' "$yb_json" | jq -r '.tag_name')"
if [ -z "$dl_tag" ]; then
	dl_tag="$yb_tag"
fi

# 4. Download, verify SHA256, extract, verify -version, compress, round-trip verify, atomically replace
dl_dir="$TMPDIR_WORK/dl"
extract_dir="$TMPDIR_WORK/extract"
mkdir -p "$dl_dir" "$extract_dir"

gh release download "$dl_tag" \
	-R "$YAMABIKO_REPO" \
	-p "$tarball_name" \
	-p "$sums_name" \
	-D "$dl_dir" \
	--clobber

tarball_path="$dl_dir/$tarball_name"
sums_path="$dl_dir/$sums_name"

if [ ! -f "$tarball_path" ] || [ ! -f "$sums_path" ]; then
	echo "ERROR: downloaded assets missing in ${dl_dir}" >&2
	exit 1
fi

expected_sha="$(awk -v target="$tarball_name" '
	{
		sub(/\r$/, "")
		h = $1
		if (length(h) == 64 && h ~ /^[0-9a-fA-F]+$/) {
			rest = $0
			sub(/^[0-9a-fA-F]+[ \t]+/, "", rest)
			sub(/^\*/, "", rest)
			if (rest == target) {
				print tolower(h)
				count++
			}
		}
	}
	END {
		if (count != 1) exit 1
	}
' "$sums_path")" || {
	echo "ERROR: failed to find unique valid SHA256 entry for ${tarball_name} in ${sums_name}" >&2
	exit 1
}

if [ -z "$expected_sha" ]; then
	echo "ERROR: empty expected SHA256 for ${tarball_name}" >&2
	exit 1
fi

actual_sha="$(sha256sum "$tarball_path" | awk '{print tolower($1)}')"
if [ "$actual_sha" != "$expected_sha" ]; then
	echo "ERROR: SHA256 mismatch for ${tarball_name}: expected ${expected_sha}, got ${actual_sha}" >&2
	exit 1
fi

tar -xzf "$tarball_path" -C "$extract_dir"

matches_file="$TMPDIR_WORK/matches.txt"
find "$extract_dir" -mindepth 1 -maxdepth 2 -type f -name yamabiko > "$matches_file"
match_count="$(wc -l < "$matches_file" | tr -d '[:space:]')"
if [ "$match_count" -ne 1 ]; then
	echo "ERROR: expected exactly 1 yamabiko binary in archive, found ${match_count}" >&2
	exit 1
fi

extracted_bin="$(head -n 1 "$matches_file")"
chmod 755 "$extracted_bin"

bin_vstr="$("$extracted_bin" -version)"
bin_ver="$(printf '%s\n' "$bin_vstr" | awk '{print $2; exit}')"
if [ "$bin_ver" != "$ver" ]; then
	echo "ERROR: yamabiko -version mismatch: expected '${ver}', got '${bin_ver}' (raw: ${bin_vstr})" >&2
	exit 1
fi

orig_bin_sha="$(sha256sum "$extracted_bin" | awk '{print $1}')"
gzip -9 -n -c "$extracted_bin" > "$TMPDIR_WORK/yamabiko.gz"
roundtrip_sha="$(gunzip -c "$TMPDIR_WORK/yamabiko.gz" | sha256sum | awk '{print $1}')"
if [ "$roundtrip_sha" != "$orig_bin_sha" ]; then
	echo "ERROR: gzip round-trip SHA256 mismatch: expected ${orig_bin_sha}, got ${roundtrip_sha}" >&2
	exit 1
fi

mkdir -p "$(dirname "$GZ_FILE")"
mkdir -p "$(dirname "$VERSION_FILE")"

GZ_TMP="${GZ_FILE}.tmp.$$"
VER_TMP="${VERSION_FILE}.tmp.$$"

cp "$TMPDIR_WORK/yamabiko.gz" "$GZ_TMP"
chmod 644 "$GZ_TMP"
printf '%s\n' "$ver" > "$VER_TMP"
chmod 644 "$VER_TMP"

mv -f "$GZ_TMP" "$GZ_FILE"
GZ_TMP=""
mv -f "$VER_TMP" "$VERSION_FILE"
VER_TMP=""

echo "Updated bundled yamabiko to ${ver} (binary sha256: ${orig_bin_sha})"
echo "SUMMARY version=${ver} updated=true status=updated"
write_github_output "$ver" "true"
