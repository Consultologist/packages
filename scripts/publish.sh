#!/usr/bin/env bash
# Fetch each source's releases, check them, build a signed apt index, assemble out/.
# Any refusal exits 1 before out/ exists. The index is rebuilt from nothing each run.
#
#   publish.sh [--from-dir DIR] [--out DIR] [--sources FILE]
#
# --from-dir DIR: offline mode (tests). DIR/<owner>/<repo>/<tag>/ holds a release's
#   files; an empty file named `draft` or `prerelease` marks it as such.
# Signing uses the default secret key of the current GNUPGHOME.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
from_dir=""
out="$root/out"
sources="$root/sources.toml"

die() { printf 'publish: refused: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case $1 in
    --from-dir) [ $# -ge 2 ] || die "--from-dir needs a value"; from_dir=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || die "--out needs a value"; out=$2; shift 2 ;;
    --sources) [ $# -ge 2 ] || die "--sources needs a value"; sources=$2; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

re_repo='^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$'
re_pkg='^[a-z0-9][a-z0-9+.-]+$'
re_tag='^v[0-9]+\.[0-9]+\.[0-9]+$'
re_deb='^[a-z0-9][a-z0-9+.-]+_[A-Za-z0-9.+~:-]+_[a-z0-9]+\.deb$'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ---- sources.toml: a strict reader of one fixed shape ----
repos=()   # repository of source i
pkgs=()    # space-separated allowed packages of source i
parse_sources() {
  local line cur=-1 have_repo=0 have_pkgs=0 val item items
  [ -f "$sources" ] || die "no sources file: $sources"
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      ''|'#'*) continue ;;
      '[[source]]')
        if [ $cur -ge 0 ] && { [ $have_repo -ne 1 ] || [ $have_pkgs -ne 1 ]; }; then
          die "sources.toml: source $((cur + 1)) needs repository and packages"
        fi
        cur=$((cur + 1)); have_repo=0; have_pkgs=0; repos[cur]=""; pkgs[cur]="" ;;
      'repository = "'*'"')
        [ $cur -ge 0 ] && [ $have_repo -eq 0 ] || die "sources.toml: unexpected line: $line"
        val=${line#'repository = "'}; val=${val%'"'}
        [[ $val =~ $re_repo ]] || die "sources.toml: bad repository name: $val"
        repos[cur]=$val; have_repo=1 ;;
      'packages = ['*']')
        [ $cur -ge 0 ] && [ $have_pkgs -eq 0 ] || die "sources.toml: unexpected line: $line"
        val=${line#'packages = ['}; val=${val%']'}
        [ -n "$val" ] || die "sources.toml: empty packages list"
        IFS=, read -ra items <<< "$val"
        for item in "${items[@]}"; do
          item=${item# }; item=${item% }
          [[ $item == \"*\" ]] || die "sources.toml: bad package entry: $item"
          item=${item#\"}; item=${item%\"}
          [[ $item =~ $re_pkg ]] || die "sources.toml: bad package name: $item"
          pkgs[cur]="${pkgs[cur]:+${pkgs[cur]} }$item"
        done
        have_pkgs=1 ;;
      *) die "sources.toml: unexpected line: $line" ;;
    esac
  done < "$sources"
  [ $cur -ge 0 ] || die "sources.toml: no [[source]]"
  if [ $have_repo -ne 1 ] || [ $have_pkgs -ne 1 ]; then
    die "sources.toml: source $((cur + 1)) needs repository and packages"
  fi
}

# ---- one release's files in $1 (dir): check them, print the accepted debs ----
check_release() {
  local dir=$1 allowed=$2 label=$3 f name pkg arch listed n=0
  [ -f "$dir/SHA256SUMS" ] || die "$label: no SHA256SUMS"
  # no path components in SHA256SUMS names
  if awk 'NF >= 2 { n = $2; sub(/^\*/, "", n); if (n ~ /\//) bad = 1 } END { exit !bad }' "$dir/SHA256SUMS"; then
    die "$label: SHA256SUMS names a path"
  fi
  for f in "$dir"/*.deb; do
    [ -e "$f" ] || break
    name=${f##*/}
    [[ $name =~ $re_deb ]] || die "$label: odd file name: $name"
    listed=$(awk -v n="$name" '{ m = $2; sub(/^\*/, "", m); if (m == n) c++ } END { print c + 0 }' "$dir/SHA256SUMS")
    [ "$listed" -eq 1 ] || die "$label: $name is not listed exactly once in SHA256SUMS"
    n=$((n + 1))
  done
  [ $n -gt 0 ] || die "$label: no .deb"
  (cd "$dir" && sha256sum --check --ignore-missing --quiet SHA256SUMS >/dev/null) \
    || die "$label: checksum mismatch"
  for f in "$dir"/*.deb; do
    name=${f##*/}
    pkg=$(dpkg-deb -f "$f" Package) || die "$label: $name is not a readable .deb"
    case " $allowed " in
      *" $pkg "*) ;;
      *) die "$label: $name is package '$pkg', not on this source's list ($allowed)" ;;
    esac
    arch=$(dpkg-deb -f "$f" Architecture)
    [ "$arch" = amd64 ] || die "$label: $name has architecture '$arch', not amd64"
    for fld in Section Priority; do
      [ -n "$(dpkg-deb -f "$f" "$fld")" ] || die "$label: $name has no $fld field"
    done
  done
}

parse_sources

mkdir -p "$work/conf" "$work/rel"
cp "$root/conf/distributions.in" "$work/conf/distributions"
cp "$root/conf/options" "$work/conf/options"

total=0
for i in "${!repos[@]}"; do
  repo=${repos[i]}
  tags=()
  if [ -n "$from_dir" ]; then
    for d in "$from_dir/$repo"/*/; do
      [ -d "$d" ] || continue
      t=${d%/}; t=${t##*/}
      [ -e "$d/draft" ] || [ -e "$d/prerelease" ] || tags+=("$t")
    done
  else
    mapfile -t tags < <(gh release list --repo "$repo" --limit 1000 \
      --json tagName,isDraft,isPrerelease \
      --jq '.[] | select((.isDraft | not) and (.isPrerelease | not)) | .tagName') \
      || die "cannot list releases of $repo"
  fi
  valid=()
  for t in "${tags[@]}"; do
    if [[ $t =~ $re_tag ]]; then valid+=("$t"); else echo "publish: ignoring release $repo $t (not vX.Y.Z)"; fi
  done
  [ ${#valid[@]} -gt 0 ] || die "$repo: no usable release"
  mapfile -t sorted < <(printf '%s\n' "${valid[@]}" | sort -V)
  for t in "${sorted[@]}"; do
    label="$repo $t"
    d="$work/rel/$i/$t"
    mkdir -p "$d"
    if [ -n "$from_dir" ]; then
      cp "$from_dir/$repo/$t"/*.deb "$from_dir/$repo/$t/SHA256SUMS" "$d"/ 2>/dev/null \
        || die "$label: files missing"
    else
      gh release download "$t" --repo "$repo" --pattern '*.deb' --pattern SHA256SUMS --dir "$d" \
        || die "$label: download failed"
    fi
    check_release "$d" "${pkgs[i]}" "$label"
  done
  for t in "${sorted[@]}"; do
    for f in "$work/rel/$i/$t"/*.deb; do
      reprepro -b "$work" includedeb stable "$f" >/dev/null || die "reprepro refused $f"
      total=$((total + 1))
    done
  done
done

# ---- assemble out/ only now: everything above has passed ----
key=$work/key.gpg
gpg --batch --export > "$key"
[ -s "$key" ] || die "no public key to export"
[ -f "$work/dists/stable/InRelease" ] || die "no signed InRelease was made"

rm -rf "$out"
mkdir -p "$out"
cp -R "$work/dists" "$work/pool" "$out"/
cp "$key" "$out/key.gpg"
cp "$root/site/index.html" "$out/index.html"
echo "publish: $total package file(s) indexed into $out"
