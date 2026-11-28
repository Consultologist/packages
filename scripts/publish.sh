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

# ---- helper: debfield VAR FILE FIELD (dies naming the file if dpkg-deb fails) ----
debfield() {
  local dfv_
  dfv_=$(dpkg-deb -f "$2" "$3") || die "dpkg-deb cannot read ${2##*/}"
  printf -v "$1" '%s' "$dfv_"
}

# ---- one release's files in $1 (dir) of tag $4: check them or die ----
re_sum='^[0-9a-f]{64}\ [\ \*][^/[:space:]]+$'
check_release() {
  local dir=$1 allowed=$2 label=$3 tag=$4 f name line hash own pkg arch ver fld v n=0
  local -A sums=()
  [ -f "$dir/SHA256SUMS" ] || die "$label: no SHA256SUMS"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ $re_sum ]] || die "$label: malformed SHA256SUMS line"
    name=${line:66}
    [ -z "${sums[$name]+x}" ] || die "$label: $name is listed twice in SHA256SUMS"
    sums[$name]=${line:0:64}
  done < "$dir/SHA256SUMS"
  for f in "$dir"/*.deb; do
    [ -e "$f" ] || break
    name=${f##*/}
    [[ $name =~ $re_deb ]] || die "$label: odd file name: $name"
    [ -n "${sums[$name]+x}" ] || die "$label: $name is not listed in SHA256SUMS"
    hash=$(sha256sum "$f") || die "$label: cannot hash $name"
    own=${hash%% *}
    [ "$own" = "${sums[$name]}" ] || die "$label: checksum mismatch for $name"
    n=$((n + 1))
  done
  [ $n -gt 0 ] || die "$label: no .deb"
  for f in "$dir"/*.deb; do
    name=${f##*/}
    debfield pkg "$f" Package
    case " $allowed " in
      *" $pkg "*) ;;
      *) die "$label: $name is package '$pkg', not on this source's list ($allowed)" ;;
    esac
    debfield arch "$f" Architecture
    [ "$arch" = amd64 ] || die "$label: $name has architecture '$arch', not amd64"
    debfield ver "$f" Version
    [[ $ver == "${tag#v}" || $ver == "${tag#v}"-* ]] || die "$label: $name has Version '$ver', not the tag's ${tag#v}"
    for fld in Section Priority; do
      debfield v "$f" "$fld"
      [ -n "$v" ] || die "$label: $name has no $fld field"
    done
  done
}

parse_sources

# one package name may be on only one source's list
all_pkgs=""
for i in "${!repos[@]}"; do
  for p in ${pkgs[i]}; do
    case " $all_pkgs " in *" $p "*) die "sources.toml: package $p is on two sources' lists" ;; esac
    all_pkgs="$all_pkgs $p"
  done
done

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
    listing=$(gh release list --repo "$repo" --limit 1000 \
      --json tagName,isDraft,isPrerelease \
      --jq '.[] | select((.isDraft | not) and (.isPrerelease | not)) | .tagName') \
      || die "cannot list releases of $repo"
    [ -z "$listing" ] || mapfile -t tags <<< "$listing"
  fi
  valid=()
  for t in "${tags[@]}"; do
    if [[ $t =~ $re_tag ]]; then valid+=("$t"); else echo "publish: ignoring release $repo $t (not vX.Y.Z)"; fi
  done
  if [ ${#valid[@]} -eq 0 ]; then
    echo "publish: $repo has no usable release yet; skipped"
    continue
  fi
  t=$(printf '%s\n' "${valid[@]}" | sort -V | tail -n 1)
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
  check_release "$d" "${pkgs[i]}" "$label" "$t"
  for f in "$d"/*.deb; do
    reprepro -b "$work" includedeb stable "$f" >/dev/null || die "reprepro refused ${f##*/}"
    total=$((total + 1))
  done
done

[ "$total" -gt 0 ] || die "no source yielded any package; nothing to publish"

# defence in depth: every package in the built index is on a list
packages_file=$work/dists/stable/main/binary-amd64/Packages
[ -f "$packages_file" ] || die "no Packages index was made"
while IFS= read -r p; do
  case " $all_pkgs " in *" $p "*) ;; *) die "index holds package '$p', which is on no list" ;; esac
done < <(awk '/^Package: / { print $2 }' "$packages_file")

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
