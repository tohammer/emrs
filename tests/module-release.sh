#!/usr/bin/env bash
# Tests the scripts of .github/workflows/module-release.yml. A called workflow
# has no files of emrs, so its scripts are inline; this runs the `run:` blocks
# taken from the YAML, with real cargo and jq and a fake gh. WORKFLOW names
# another copy of the file to test.
set -u
export LC_ALL=C
root=$(cd "$(dirname "$0")/.." && pwd)
workflow=${WORKFLOW:-$root/.github/workflows/module-release.yml}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0

fail() {
  echo "FAIL: $current: $*"
  failures=$((failures + 1))
}
check_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }
check_contains() { [[ "$1" == *"$2"* ]] || fail "$3: no '$2' in '$1'"; }

# The `run:` block of the step with this name.
step_script() {
  awk -v want="$1" '
    /^      - / { in_step = ($0 == "      - name: " want); block = 0; next }
    in_step && /^        run: \|/ { block = 1; next }
    block { if ($0 == "" || /^          /) print substr($0, 11); else block = 0 }
  ' "$workflow"
}

# The first value of `key:` under `with:` of a step that uses this action.
step_with() {
  awk -v action="uses: $1@" -v key="          $2: " '
    /^      - / { in_step = 0 }
    index($0, action) { in_step = 1 }
    in_step && index($0, key) == 1 { print substr($0, length(key) + 1); exit }
  ' "$workflow"
}

# Fill `${{ matrix.* }}` and `${{ needs.prepare.outputs.* }}` of a template.
render() { # template, matrix entry as JSON
  local text=$1 name value
  while [[ "$text" =~ \$\{\{\ (matrix|needs\.prepare\.outputs)\.([a-z0-9-]+)\ \}\} ]]; do
    name=${BASH_REMATCH[2]}
    if [ "${BASH_REMATCH[1]}" = matrix ]; then
      value=$(jq -r --arg k "$name" '.[$k] // ""' <<<"$2")
    else
      value=$(output "$name")
    fi
    text=${text//"${BASH_REMATCH[0]}"/$value}
  done
  printf '%s\n' "$text"
}

output() { sed -n "s/^$1=//p" "$tmp/outputs" | tail -n 1; }

# Run the two scripts of the prepare job as one call of the workflow would.
# Sets $status and $log; the outputs are read with `output`.
# Variables: PACKAGE, PACKAGES, PUBLISH, REF, DIR, PLATFORMS.
prepare() {
  : >"$tmp/outputs"
  local version_script matrix_script
  version_script=$(step_script "Read the module version")
  matrix_script=$(step_script "Compute the matrices")
  log=$(cd "${DIR:-$root}" &&
    PACKAGE=${PACKAGE:-} PACKAGES=${PACKAGES:-} PUBLISH=${PUBLISH:-false} \
      GITHUB_REF=${REF:-refs/heads/master} GITHUB_OUTPUT="$tmp/outputs" \
      bash -e -c "$version_script" 2>&1)
  status=$?
  [ "$status" -eq 0 ] || return 0
  log=$(MODULES=$(output modules) PLATFORMS=${PLATFORMS:-'["linux-x86_64", "windows-x86_64"]'} \
    EMACS_VERSIONS='["30.1", "31.1"]' GITHUB_OUTPUT="$tmp/outputs" \
    bash -e -c "$matrix_script" 2>&1)
  status=$?
}

matrix() { jq -r ".include[] | $2" <<<"$(output "$1")"; }
# The job names and artifact names of the last prepare.
job_names() { # job, name template
  local entry
  while IFS= read -r entry; do render "$2" "$entry"; done < <(jq -c '.include[]' <<<"$(output "$1")")
}
build_names() { job_names build "$(sed -n 's/^    name: \(Build .*\)/\1/p' "$workflow")"; }
test_names() { job_names test "$(sed -n 's/^    name: \(Test .*\)/\1/p' "$workflow")"; }
artifacts() { job_names build "$(step_with actions/upload-artifact name)"; }

expect_error() { # message parts...
  [ "$status" -ne 0 ] || fail "prepare succeeded"
  local part
  for part in "$@"; do check_contains "$log" "$part" "error"; done
}
expect_ok() { [ "$status" -eq 0 ] || fail "prepare failed: $log"; }

# A workspace with the module packages `name=version[=module name]`.
workspace() {
  local dir spec name version module members=()
  dir=$(mktemp -d "$tmp/ws.XXXXXX")
  for spec in "$@"; do
    IFS='=' read -r name version module <<<"$spec"
    mkdir -p "$dir/$name/src"
    : >"$dir/$name/src/lib.rs"
    printf '[package]\nname = "%s"\nversion = "%s"\nedition = "2021"\n' "$name" "$version" >"$dir/$name/Cargo.toml"
    if [ -n "$module" ]; then
      printf '[package.metadata.emacs-module]\nname = "%s"\n' "$module" >>"$dir/$name/Cargo.toml"
    fi
    members+=("\"$name\"")
  done
  (IFS=, && printf '[workspace]\nresolver = "2"\nmembers = [%s]\n' "${members[*]}") >"$dir/Cargo.toml"
  echo "$dir"
}

# --- prepare ---------------------------------------------------------------

current="single package"
PACKAGE=echo-rs prepare
expect_ok
check_eq "$(output version)" 0.1.0 version
check_eq "$(build_names)" $'Build linux-x86_64\nBuild windows-x86_64' "build job names"
check_eq "$(test_names | head -n 1)" "Test linux-x86_64 with Emacs 30.1" "test job name"
check_eq "$(matrix build .package)" $'echo-rs\necho-rs' "-p argument"
check_eq "$(matrix test '"\(.platform) \(.emacs)"')" \
  $'linux-x86_64 30.1\nlinux-x86_64 31.1\nwindows-x86_64 30.1' "test matrix"

current="neither input: the package in working-directory"
DIR="$root/examples/grep" prepare
expect_ok
check_eq "$(output version)" 0.1.0 version
check_eq "$(build_names | head -n 1)" "Build linux-x86_64" "build job name"
check_eq "$(jq -c '[.include[].package]' <<<"$(output build)")" '["",""]' "-p argument"
check_contains "$(artifacts)" grep-rs "artifact names"

current="neither input in a virtual workspace"
prepare
expect_error "set the input package"

current="two packages"
PACKAGES='["echo-rs", "grep-rs"]' prepare
expect_ok
check_eq "$(output version)" 0.1.0 version
check_eq "$(build_names)" "Build echo-rs linux-x86_64
Build echo-rs windows-x86_64
Build grep-rs linux-x86_64
Build grep-rs windows-x86_64" "build job names"
check_eq "$(test_names | wc -l | tr -d ' ')" 6 "number of test jobs"
check_eq "$(test_names | tail -n 1)" "Test grep-rs windows-x86_64 with Emacs 30.1" "test job name"
check_eq "$(matrix build .package | tr '\n' ' ')" "echo-rs echo-rs grep-rs grep-rs " "-p arguments"
check_eq "$(artifacts | sort -u | wc -l | tr -d ' ')" 4 "distinct artifact names"
check_eq "$(job_names test "$(step_with actions/download-artifact name)" | sort -u)" \
  "$(artifacts | sort)" "tests download what the builds upload"

current="one element in packages names jobs as package does"
PACKAGES='["echo-rs"]' prepare
expect_ok
check_eq "$(build_names | head -n 1)" "Build linux-x86_64" "build job name"

current="both inputs"
PACKAGE=echo-rs PACKAGES='["grep-rs"]' prepare
expect_error "package or packages"

current="unknown package"
PACKAGES='["echo-rs", "nope"]' prepare
expect_error "nope"
PACKAGE=nope prepare
expect_error "nope"

current="bad packages"
for bad in 'echo-rs' '"echo-rs"' '{"a":"echo-rs"}' '[]' '[""]' '["echo-rs", ""]' '["echo-rs", 1]' \
  '["echo-rs", "echo-rs"]' '["echo-rs"] ["grep-rs"]'; do
  PACKAGES=$bad prepare
  expect_error "packages must be"
done

current="differing versions"
dir=$(workspace one=1.2.0 two=1.3.0)
DIR=$dir PACKAGES='["one", "two"]' prepare
expect_error "one 1.2.0" "two 1.3.0"
DIR=$dir PACKAGES='["one", "two"]' PUBLISH=true REF=refs/tags/v1.2.0 prepare
expect_error "one 1.2.0" "two 1.3.0"

current="two packages with one module name"
dir=$(workspace one=1.0.0=same two=1.0.0=same)
DIR=$dir PACKAGES='["one", "two"]' prepare
expect_error "one" "two" "same"

current="publishing needs the tag"
PACKAGES='["echo-rs", "grep-rs"]' PUBLISH=true REF=refs/tags/v9.9.9 prepare
expect_error "v0.1.0" "v9.9.9"
PACKAGES='["echo-rs", "grep-rs"]' PUBLISH=true REF=refs/tags/v0.1.0 prepare
expect_ok

current="two calls in one run do not collide"
pattern=$(step_with actions/download-artifact pattern)
dir=$(workspace foo=1.0.0 foo-bar=1.0.0)
# Also the same package twice, as with another toolchain.
calls=(foo foo-bar foo)
all=() patterns=() own=()
for i in "${!calls[@]}"; do
  DIR=$dir PACKAGE=${calls[$i]} prepare
  expect_ok
  own[i]=$(artifacts)
  patterns[i]=$(render "$pattern" '{}')
  while IFS= read -r name; do all+=("$name"); done <<<"${own[i]}"
done
check_eq "$(printf '%s\n' "${all[@]}" | sort | uniq -d)" "" "names used twice"
for i in "${!calls[@]}"; do
  matched=$(for name in "${all[@]}"; do
    # shellcheck disable=SC2053 # a glob, as in download-artifact
    if [[ $name == ${patterns[i]} ]]; then echo "$name"; fi
  done)
  check_eq "$matched" "${own[i]}" "artifacts published by the call for ${calls[$i]}"
done
if grep -q '["\\:<>|*?/]' <<<"$(printf '%s\n' "${all[@]}")"; then fail "forbidden character in ${all[*]}"; fi

# --- publish ---------------------------------------------------------------

mkdir -p "$tmp/bin"
# A release is the directory $GH_STATE/<tag>: assets/, body, maybe draft and
# starter/, which names the assets of a failed upload.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "$*" >>"$GH_STATE.log"
[ "$1" = release ] || exit 1
command=$2
shift 2
if [ "$command" = list ]; then
  for r in "$GH_STATE"/*/; do
    [ -d "$r" ] && jq -n --arg t "$(basename "$r")" '{tagName: $t}'
  done | jq -s .
  exit 0
fi
tag=$1
shift
r=$GH_STATE/$tag
case $command in
  create)
    [ ! -e "$r" ]
    mkdir -p "$r/assets"
    while [ $# -gt 0 ]; do
      case $1 in
        --draft) touch "$r/draft" ;;
        --notes) printf '%s' "$2" >"$r/body"; shift ;;
      esac
      shift
    done ;;
  upload)
    [ -e "$r/draft" ] || { echo "release is immutable" >&2; exit 1; }
    while [ "$1" != -- ]; do shift; done
    shift
    cp -- "$@" "$r/assets/"
    for f in "$@"; do rm -f "$r/starter/$(basename "$f")"; done ;;
  view)
    assets=$(find "$r/assets" -type f -exec basename {} \; | while read -r f; do
      state=uploaded
      [ ! -e "$r/starter/$f" ] || state=starter
      jq -n --arg n "$f" --arg s "$state" '{name: $n, state: $s}'
    done | jq -s .)
    draft=false
    [ ! -e "$r/draft" ] || draft=true
    jq -n --argjson a "$assets" --argjson d "$draft" --rawfile b "$r/body" '{assets: $a, isDraft: $d, body: $b}' ;;
  download)
    [ -z "${GH_FAIL_DOWNLOAD:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    [[ "$*" == *"--pattern SHA256SUMS"* && "$*" == *"--output -"* ]]
    [ ! -e "$r/starter/SHA256SUMS" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$r/assets/SHA256SUMS" ;;
  edit)
    while [ $# -gt 0 ]; do
      case $1 in
        --draft=false) rm "$r/draft" ;;
        --notes) printf '%s' "$2" >"$r/body"; shift ;;
      esac
      shift
    done ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"

mark='<!-- emrs module-release: published when the files are uploaded -->'

new_releases() {
  releases=$(mktemp -d "$tmp/releases.XXXXXX")
}

# Put a release with these asset names there, listed in its SHA256SUMS.
existing_release() { # draft|published, body, files...
  local r=$releases/v1.0.0 state=$1
  mkdir -p "$r/assets"
  printf '%s' "$2" >"$r/body"
  [ "$state" != draft ] || touch "$r/draft"
  shift 2
  for f in "$@"; do echo old >"$r/assets/$f"; done
  if [ $# -gt 0 ]; then (cd "$r/assets" && sha256sum -- "$@" >SHA256SUMS); fi
}

# Add an asset that no SHA256SUMS lists, in this state.
add_asset() { # uploaded|starter, file
  local r=$releases/v1.0.0
  echo old >"$r/assets/$2"
  if [ "$1" = starter ]; then mkdir -p "$r/starter" && touch "$r/starter/$2"; fi
}

# Run the publish script over these files. Sets $status and $log.
publish() {
  local dist script f
  dist=$(mktemp -d "$tmp/dist.XXXXXX")
  for f in "$@"; do echo "new $f" >"$dist/$f"; done
  script=$(step_script "Upload to the release")
  : >"$releases.log"
  log=$(cd "$dist" && PATH="$tmp/bin:$PATH" GH_STATE="$releases" TAG=v1.0.0 GITHUB_REPOSITORY=o/r \
    bash -e -c "$script" 2>&1)
  status=$?
}

assets() { find "$releases/v1.0.0/assets" -type f -exec basename {} \; | sort | tr '\n' ' '; }
writes() { grep -cE '^release (create|upload|edit) ' "$releases.log" || true; }
files=(a-module-linux-x86_64.so b-module-linux-x86_64.so)

current="first publish"
new_releases
publish "${files[@]}"
check_eq "$status" 0 "status ($log)"
check_eq "$(assets)" "SHA256SUMS ${files[*]} " assets
check_eq "$(cd "$releases/v1.0.0/assets" && sha256sum -c SHA256SUMS >/dev/null 2>&1 && echo ok)" ok checksums
[ ! -e "$releases/v1.0.0/draft" ] || fail "release is still a draft"

current="rerun with the draft of the first run"
new_releases
existing_release draft "$mark" "${files[@]}"
publish "${files[@]}"
check_eq "$status" 0 "status ($log)"
[ ! -e "$releases/v1.0.0/draft" ] || fail "release is still a draft"
check_eq "$(grep -c old "$releases/v1.0.0/assets/${files[0]}")" 0 "replaced file"

current="rerun after a partial upload without SHA256SUMS"
new_releases
existing_release draft "$mark"
echo old >"$releases/v1.0.0/assets/${files[0]}"
publish "${files[@]}"
check_eq "$status" 0 "status ($log)"
check_eq "$(assets)" "SHA256SUMS ${files[*]} " assets

current="rerun after the upload of SHA256SUMS failed"
new_releases
existing_release draft "$mark" "${files[@]}"
add_asset starter SHA256SUMS
publish "${files[@]}"
check_eq "$status" 0 "status ($log)"
[ ! -e "$releases/v1.0.0/draft" ] || fail "release is still a draft"

current="module files of another call without SHA256SUMS"
for state in uploaded starter; do
  new_releases
  existing_release draft "$mark"
  add_asset "$state" a-module-linux-x86_64.so
  publish b-module-linux-x86_64.so
  [ "$status" -ne 0 ] || fail "$state: publish succeeded"
  check_contains "$log" a-module-linux-x86_64.so "$state: error"
  check_contains "$log" "delete the draft release" "$state: error"
  check_eq "$(writes)" 0 "$state: writing gh calls"
done

current="files the author attached"
new_releases
existing_release draft "by hand"
for f in manual.pdf emacs-module-docs.tar.gz a-module-macos-x86_64.dylib; do add_asset uploaded "$f"; done
publish "${files[@]}"
check_eq "$status" 0 "status ($log)"

current="SHA256SUMS with files of another call"
for state in draft published; do
  new_releases
  existing_release "$state" "$mark" a-module-linux-x86_64.so
  before=$(cat "$releases/v1.0.0/assets/SHA256SUMS")
  publish b-module-linux-x86_64.so
  [ "$status" -ne 0 ] || fail "$state: publish succeeded"
  check_contains "$log" a-module-linux-x86_64.so "$state: error"
  check_contains "$log" "packages" "$state: error"
  check_eq "$(writes)" 0 "$state: writing gh calls"
  check_eq "$(cat "$releases/v1.0.0/assets/SHA256SUMS")" "$before" "$state: SHA256SUMS"
done

current="a name that another listed name starts with is foreign"
new_releases
existing_release draft "$mark" a-module-linux-x86_64.so.sig
publish a-module-linux-x86_64.so
[ "$status" -ne 0 ] || fail "publish succeeded"
check_eq "$(writes)" 0 "writing gh calls"

current="SHA256SUMS cannot be read"
new_releases
existing_release draft "$mark" "${files[@]}"
GH_FAIL_DOWNLOAD=1 publish "${files[@]}"
[ "$status" -ne 0 ] || fail "publish succeeded"
check_eq "$(writes)" 0 "writing gh calls"

if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all module-release tests passed"
