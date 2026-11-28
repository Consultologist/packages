#!/usr/bin/env bash
# Tests for scripts/publish.sh. Run from the repository: tests/publish_test.sh
# It re-runs itself in `docker run ubuntu:26.04` (use DOCKER_CONFIG=$(mktemp -d)
# if your Docker config has a broken credential helper).
# shellcheck disable=SC2015  # `a && ok || bad` is intended: ok never fails
set -uo pipefail

if [ "${1:-}" != "--inside" ]; then
  repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  exec docker run --rm -v "$repo":/repo:ro ubuntu:26.04 bash /repo/tests/publish_test.sh --inside
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq reprepro gnupg dpkg-dev >/dev/null || { echo "setup failed"; exit 1; }
mkdir /work && cp -R /repo/. /work/ && cd /work || exit 1
chmod +x scripts/publish.sh

pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1: $2"; }

# ---- keys: certify-only primary + signing subkey; only the subkey's secret is used ----
adm=$(mktemp -d); chmod 700 "$adm"
GNUPGHOME=$adm gpg --batch --quiet --passphrase '' --quick-gen-key 'Test Admin <t@example.invalid>' ed25519 cert never
fpr=$(GNUPGHOME=$adm gpg --batch --list-keys --with-colons | awk -F: '/^fpr/ {print $10; exit}')
GNUPGHOME=$adm gpg --batch --quiet --passphrase '' --quick-add-key "$fpr" ed25519 sign never
GNUPGHOME=$adm gpg --batch --export-secret-subkeys "$fpr" > /tmp/subkey.gpg
GNUPGHOME=$(mktemp -d); export GNUPGHOME; chmod 700 "$GNUPGHOME"
gpg --batch --quiet --import /tmp/subkey.gpg 2>/dev/null
# P13: digests
printf 'personal-digest-preferences SHA512\ncert-digest-algo SHA512\ndigest-algo SHA512\n' > "$GNUPGHOME/gpg.conf"

# ---- fixtures ----
mkdeb() { # dir package version
  local b; b=$(mktemp -d); mkdir "$b/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nSection: utils\nPriority: optional\nMaintainer: T <t@example.invalid>\nDescription: test\n' "$2" "$3" > "$b/DEBIAN/control"
  dpkg-deb --build "$b" "$1/$2_$3_amd64.deb" >/dev/null
}
release() { # base tag package version -> $base/Consultologist/factoryctl/$tag
  local d=$1/Consultologist/factoryctl/$2; mkdir -p "$d"
  mkdeb "$d" "$3" "$4"
  (cd "$d" && sha256sum ./*.deb | sed 's| \./| |' > SHA256SUMS)
  echo "$d"
}
run() { ./scripts/publish.sh --from-dir "$1" --out "$2" > "$2.log" 2>&1; }
fresh() { mktemp -d; }

# 1 publishes_and_signs
b=$(fresh); o=$(fresh)/out; release "$b" v0.1.0 factoryctl 0.1.0-1 >/dev/null
if run "$b" "$o"; then
  ok1=1
  gpgv --keyring "$o/key.gpg" "$o/dists/stable/InRelease" >/dev/null 2>&1 || { ok1=0; bad publishes_and_signs "gpgv on InRelease failed"; }
  [ "$ok1" = 1 ] && { gpgv --keyring "$o/key.gpg" "$o/dists/stable/Release.gpg" "$o/dists/stable/Release" >/dev/null 2>&1 || { ok1=0; bad publishes_and_signs "Release.gpg failed"; }; }
  [ "$ok1" = 1 ] && { gpg --batch --export > /tmp/exp.gpg; cmp -s /tmp/exp.gpg "$o/key.gpg" && ! head -c 5 "$o/key.gpg" | grep -q -- '-----' || { ok1=0; bad publishes_and_signs "key.gpg not the unarmored export"; }; }
  [ "$ok1" = 1 ] && { grep -q '^Package: factoryctl' "$o/dists/stable/main/binary-amd64/Packages" || { ok1=0; bad publishes_and_signs "Packages lacks factoryctl"; }; }
  [ "$ok1" = 1 ] && { [ -f "$o/index.html" ] && ls "$o"/pool/main/f/factoryctl/*.deb >/dev/null 2>&1 || { ok1=0; bad publishes_and_signs "index.html or pool missing"; }; }
  [ "$ok1" = 1 ] && ok publishes_and_signs
else bad publishes_and_signs "run failed: $(cat "$o.log")"; fi

# 2 digest is SHA-512 (P13) and the key setup is subkey-only (P13)
sig=$(gpg --list-packets "$o/dists/stable/Release.gpg" 2>&1)
if printf "%s" "$sig" | grep -q "digest algo 10"; then ok signature_digest_sha512
else bad signature_digest_sha512 "$sig"; fi
sec=$(gpg --batch --list-secret-keys --with-colons)
prim_caps=$(printf '%s\n' "$sec" | awk -F: '$1=="sec" {print $12}' | tr -d '[:upper:]')
prim_stub=$(printf '%s\n' "$sec" | awk -F: '$1=="sec" {print $15}')
sub_caps=$(printf '%s\n' "$sec" | awk -F: '$1=="ssb" {print $12}' | tr -d '[:upper:]')
if [ "$prim_caps" = c ] && [ "$prim_stub" = '#' ] && [ "$sub_caps" = s ]; then ok key_is_certify_only_primary_with_signing_subkey
else bad key_is_certify_only_primary_with_signing_subkey "caps=$prim_caps stub=$prim_stub sub=$sub_caps"; fi

# 3 rejects_bad_checksum
b=$(fresh); o=$(fresh)/out; d=$(release "$b" v0.1.0 factoryctl 0.1.0-1)
printf 'x' >> "$d"/factoryctl_0.1.0-1_amd64.deb
if run "$b" "$o"; then bad rejects_bad_checksum "exit 0"
elif [ -e "$o" ]; then bad rejects_bad_checksum "out exists"
elif grep -q 'checksum mismatch' "$o.log"; then ok rejects_bad_checksum
else bad rejects_bad_checksum "$(cat "$o.log")"; fi

# 4 rejects_foreign_package
b=$(fresh); o=$(fresh)/out; d=$(release "$b" v0.1.0 factoryctl 0.1.0-1)
mkdeb "$d" other 0.1.0-1; (cd "$d" && sha256sum ./*.deb | sed 's| \./| |' > SHA256SUMS)
if run "$b" "$o"; then bad rejects_foreign_package "exit 0"
elif [ -e "$o" ]; then bad rejects_foreign_package "out exists"
elif grep -q 'other_0.1.0-1_amd64.deb' "$o.log"; then ok rejects_foreign_package
else bad rejects_foreign_package "$(cat "$o.log")"; fi

# 5 rejects_unlisted_deb (a good deb, not in SHA256SUMS)
b=$(fresh); o=$(fresh)/out; d=$(release "$b" v0.1.0 factoryctl 0.1.0-1)
mkdeb "$d" factoryctl 9.9.9-1
if run "$b" "$o"; then bad rejects_unlisted_deb "exit 0"
elif [ -e "$o" ]; then bad rejects_unlisted_deb "out exists"
elif grep -q 'factoryctl_9.9.9-1_amd64.deb is not listed' "$o.log"; then ok rejects_unlisted_deb
else bad rejects_unlisted_deb "$(cat "$o.log")"; fi

# 6 skips_drafts_and_prereleases (a bad draft and a bad prerelease are never looked at)
b=$(fresh); o=$(fresh)/out; release "$b" v0.1.0 factoryctl 0.1.0-1 >/dev/null
d=$(release "$b" v0.2.0 factoryctl 0.2.0-1); touch "$d/draft"
d=$(release "$b" v0.3.0 factoryctl 0.3.0-1); touch "$d/prerelease"
if run "$b" "$o" && grep -q '^Version: 0.1.0-1' "$o/dists/stable/main/binary-amd64/Packages" \
   && ! grep -qE '^Version: 0\.[23]' "$o/dists/stable/main/binary-amd64/Packages"; then ok skips_drafts_and_prereleases
else bad skips_drafts_and_prereleases "$(cat "$o.log")"; fi

# 7 newest_version_indexed (and what reprepro keeps)
b=$(fresh); o=$(fresh)/out; release "$b" v0.1.0 factoryctl 0.1.0-1 >/dev/null; release "$b" v0.1.1 factoryctl 0.1.1-1 >/dev/null
if run "$b" "$o"; then
  P=$o/dists/stable/main/binary-amd64/Packages
  echo "     Packages versions: $(grep '^Version:' "$P" | tr '\n' ' ') pool: $(find "$o"/pool/main/f/factoryctl -name '*.deb' -printf '%f ')"
  if grep -q '^Version: 0.1.1-1' "$P"; then ok newest_version_indexed; else bad newest_version_indexed "no 0.1.1"; fi
  [ "$(grep -c '^Version:' "$P")" = 1 ] && ok reprepro_keeps_one_version || bad reprepro_keeps_one_version "$(grep -c '^Version:' "$P") versions"
else bad newest_version_indexed "$(cat "$o.log")"; fi

# 8 strict sources.toml
for case in 'bad name|[[source]]\nrepository = "../x"\npackages = ["a1"]' \
            'bad package|[[source]]\nrepository = "A/b"\npackages = ["A"]' \
            'extra key|[[source]]\nrepository = "A/b"\npackages = ["ab"]\nfoo = 1' \
            'missing packages|[[source]]\nrepository = "A/b"' \
            'empty|# nothing'; do
  n=${case%%|*}; body=${case#*|}
  b=$(fresh); s=$(fresh)/s.toml; printf "%b\n" "$body" > "$s"; o=$(fresh)/out
  if ./scripts/publish.sh --sources "$s" --from-dir "$b" --out "$o" >"$o.log" 2>&1; then bad "sources_refused: $n" "exit 0"
  elif [ -e "$o" ]; then bad "sources_refused: $n" "out exists"
  else ok "sources_refused: $n"; fi
done

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
