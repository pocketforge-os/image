#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dockerfile="$root/build/Dockerfile.pf"
tmpdir=$(mktemp -d)
trap 'find "$tmpdir" -mindepth 1 -delete; rmdir "$tmpdir"' EXIT
fixture="$tmpdir/install-mesa-buildenv.sh"

cat >"$fixture" <<'EOF'
#!/usr/bin/env bash
if [[ ${MESA_UBUNTU_SNAPSHOT:-none} == none ]]; then
  rm -f /etc/apt/apt.conf.d/50mesa-snapshot
else
  printf 'snapshot configured\n'
fi

llvm_key=$(mktemp)
trap 'rm -f -- "${llvm_key}"' EXIT

if [[ -e /etc/apt/preferences.d/50mesa-snapshot ]]; then
  rm -f /etc/apt/preferences.d/50mesa-snapshot
fi
EOF

# The apt.llvm.org scheme rewrite (CVE-2026-109518) is checked separately below: it follows
# the stage's apt transport (http to the apt cache while proxied, https otherwise).
# shellcheck disable=SC2016 # Literal shell variable in the Dockerfile text.
llvm_https='s#http://apt.llvm.org/#${pf_apt_scheme}://apt.llvm.org/#'
transform=$(
  grep 'sed -i .* /usr/local/src/install-mesa-buildenv\.sh$' "$dockerfile" |
    grep -vF "$llvm_https" |
    sed -n "s/^[[:space:]]*sed -i '\([^']*\)' \/usr\/local\/src\/install-mesa-buildenv\.sh$/\1/p"
)

if [[ -z $transform || $transform == *$'\n'* ]]; then
  printf 'FAIL: expected exactly one install-mesa-buildenv.sh sed transform\n' >&2
  exit 1
fi

sed -i "$transform" "$fixture"
bash -n "$fixture"

if grep -q "^trap 'rm -f -- " "$fixture"; then
  printf 'FAIL: LLVM key EXIT trap survived transform\n' >&2
  exit 1
fi

grep -q '^  rm -f /etc/apt/apt.conf.d/50mesa-snapshot$' "$fixture"
grep -q '^  rm -f /etc/apt/preferences.d/50mesa-snapshot$' "$fixture"

printf 'PASS: Dockerfile preserves conditional cleanup bodies and strips only the LLVM key EXIT trap\n'

grep -Fqx "sed -i \"$llvm_https\" /usr/local/src/install-mesa-buildenv.sh" "$dockerfile" || {
  printf 'FAIL: gpu-um-toolchain must rewrite apt.llvm.org per the apt transport in install-mesa-buildenv.sh\n' >&2
  exit 1
}
for pf_apt_scheme in http https; do
  llvm_fixture="$tmpdir/llvm-source-$pf_apt_scheme.sh"
  # shellcheck disable=SC2016 # The upstream installer's literal shell variable.
  printf '%s\n' \
    'deb [signed-by=/etc/apt/keyrings/apt.llvm.org.gpg] http://apt.llvm.org/${ubuntu_codename}/ llvm-toolchain-${ubuntu_codename}-20 main' \
    >"$llvm_fixture"
  # Evaluate the Dockerfile's expression exactly as the stage's shell does.
  llvm_expression=$(eval "printf '%s' \"$llvm_https\"")
  sed -i "$llvm_expression" "$llvm_fixture"
  # shellcheck disable=SC2016 # Match the literal shell variable.
  grep -Fq " $pf_apt_scheme://apt.llvm.org/"'${ubuntu_codename}/ ' "$llvm_fixture"
  if [ "$pf_apt_scheme" = https ] && grep -Fq 'http://' "$llvm_fixture"; then
    printf 'FAIL: apt.llvm.org source stayed plain http after the https transform\n' >&2
    exit 1
  fi
done
printf 'PASS: Dockerfile serves the apt.llvm.org source over the selected apt transport (https direct, http to the cache)\n'

python3 "$root/build/tests/test_gpu_um_toolchain_drift.py"

python3 "$root/build/tests/test_gpu_um_toolchain_drift.py" --self-test || {
  printf 'FAIL: gpu-um toolchain guard self-test failed (hostile inputs not rejected)\n' >&2
  exit 1
}
printf 'PASS: gpu-um toolchain guard self-test rejected all hostile inputs\n'

missing_installed_repro="$tmpdir/gpu-um-missing-installed-repro.Dockerfile"
sed '/^COPY --from=gpu-um-build \/src\/installed-cross-build-sha256.txt \/installed-cross-build-sha256.txt$/d' \
  "$dockerfile" >"$missing_installed_repro"
gpu_um_missing_installed_repro="$tmpdir/gpu-um-missing-installed-repro.log"
if python3 "$root/build/tests/test_gpu_um_toolchain_drift.py" \
  --dockerfile "$missing_installed_repro" >"$gpu_um_missing_installed_repro" 2>&1; then
  printf '%s\n' 'FAIL: GPU-UM drift guard accepted a missing installed-output evidence export' >&2
  exit 1
fi
grep -Fq "FAIL: installed output evidence export: expected 'present', got 'missing'" \
  "$gpu_um_missing_installed_repro"
printf '%s\n' 'PASS: gpu-um recipe guard rejects a missing installed-output evidence export'

# PIN-2 (tsp-hqm1p.182.948.2): the gpu-um toolchain is keyed on the producer recipe's
# CONTENT. The stale and decoy controls are content-keyed: no gpu-um commit sha appears here.
python3 "$root/build/tests/test_gpu_um_recipe_guard.py" 2>&1 | tail -n 3
gpu_um_drift="$root/build/tests/test_gpu_um_toolchain_drift.py"
gpu_um_fixture="$root/build/tests/fixtures/gpu-um-toolchain.Dockerfile"
recipe_arg_line=$(grep -E '^ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=[0-9a-f]{64}$' "$dockerfile")
recipe_sha=${recipe_arg_line#*=}
[ "$(grep -cE '^[[:space:]]*ARG[[:space:]]+PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256([=[:space:]]|$)' "$dockerfile")" = 1 ] || {
  printf 'FAIL: Dockerfile.pf must carry exactly one ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256 line\n' >&2
  exit 1
}
[ "$(sha256sum "$gpu_um_fixture" | cut -d ' ' -f 1)" = "$recipe_sha" ] || {
  printf 'FAIL: gpu-um toolchain fixture sha256 differs from the Dockerfile.pf ARG\n' >&2
  exit 1
}

# 1. A fixture whose sha256 differs from the ARG (the producer recipe moved).
stale_fixture="$tmpdir/gpu-um-stale-fixture.Dockerfile"
{ cat "$gpu_um_fixture"; printf '# producer recipe drift\n'; } >"$stale_fixture"
stale_fixture_sha=$(sha256sum "$stale_fixture" | cut -d ' ' -f 1)
gpu_um_stale="$tmpdir/gpu-um-stale-fixture.log"
if python3 "$gpu_um_drift" --fixture "$stale_fixture" >"$gpu_um_stale" 2>&1; then
  printf 'FAIL: gpu-um toolchain guard accepted a fixture whose sha256 differs from the ARG\n' >&2
  exit 1
fi
grep -Fx \
  "FAIL: fixture sha256 vs ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256: expected '$recipe_sha', got '$stale_fixture_sha'" \
  "$gpu_um_stale" >/dev/null
printf 'PASS: gpu-um toolchain guard rejects a fixture whose sha256 differs from the ARG\n'

# 2. Decoy: a second ARG line (same or other value) makes the mirrored identity ambiguous.
decoy_dockerfile="$tmpdir/gpu-um-decoy.Dockerfile"
{
  printf 'ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=%s\n' "$stale_fixture_sha"
  cat "$dockerfile"
} >"$decoy_dockerfile"
decoy_log="$tmpdir/gpu-um-decoy.log"
if python3 "$gpu_um_drift" --dockerfile "$decoy_dockerfile" >"$decoy_log" 2>&1; then
  printf 'FAIL: gpu-um toolchain guard accepted two PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256 ARG lines\n' >&2
  exit 1
fi
grep -Fq "expected exactly one ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256 line, found 2 (ambiguous)" "$decoy_log"
printf 'PASS: gpu-um toolchain guard rejects two recipe ARG lines\n'

# 3. A changed load-bearing toolchain line (the Mesa buildenv sed strip).
changed_dockerfile="$tmpdir/gpu-um-changed-line.Dockerfile"
sed "s|^sed -i '/^trap .rm -f -- /d' /usr/local/src/install-mesa-buildenv.sh$|sed -i '/^trap /d' /usr/local/src/install-mesa-buildenv.sh|" \
  "$dockerfile" >"$changed_dockerfile"
! cmp -s "$dockerfile" "$changed_dockerfile" || {
  printf 'FAIL: load-bearing toolchain mutation did not apply\n' >&2
  exit 1
}
changed_log="$tmpdir/gpu-um-changed-line.log"
if python3 "$gpu_um_drift" --dockerfile "$changed_dockerfile" >"$changed_log" 2>&1; then
  printf 'FAIL: gpu-um toolchain guard accepted a changed load-bearing toolchain line\n' >&2
  exit 1
fi
grep -Fq "FAIL: sed strip expression:" "$changed_log"
printf 'PASS: gpu-um toolchain guard rejects a changed load-bearing toolchain line\n'

# 4. Negative control: run the gpu-um-recipe-guard stage's own RUN heredoc in a temp
# WORKDIR, against the matching recipe (passes) and a mutated one (FATAL).
guard_script="$tmpdir/gpu-um-recipe-guard.sh"
awk '/^FROM .* AS gpu-um-recipe-guard$/ { in_stage = 1; next }
     in_stage && /^FROM / { exit }
     in_stage && /^GPUUMRECIPEGUARD$/ { exit }
     in_stage && body { print }
     in_stage && /^RUN <<.GPUUMRECIPEGUARD.$/ { body = 1 }' "$dockerfile" >"$guard_script"
grep -Fq 'FATAL: gpu-um toolchain recipe drift' "$guard_script" || {
  printf 'FAIL: gpu-um-recipe-guard RUN heredoc not found in Dockerfile.pf\n' >&2
  exit 1
}
mkdir "$tmpdir/guard-good" "$tmpdir/guard-bad"
cp "$gpu_um_fixture" "$tmpdir/guard-good/Dockerfile.ge8300-mesa-cross"
cp "$stale_fixture" "$tmpdir/guard-bad/Dockerfile.ge8300-mesa-cross"
(cd "$tmpdir/guard-good" && env -i PATH="$PATH" PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256="$recipe_sha" \
  /bin/sh "$guard_script") >"$tmpdir/guard-good.log" 2>&1 || {
  cat "$tmpdir/guard-good.log" >&2
  printf 'FAIL: gpu-um-recipe-guard RUN rejected the matching recipe\n' >&2
  exit 1
}
grep -Fx "gpu-um-toolchain recipe sha256=$recipe_sha" "$tmpdir/guard-good.log" >/dev/null
if (cd "$tmpdir/guard-bad" && env -i PATH="$PATH" PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256="$recipe_sha" \
  /bin/sh "$guard_script") >"$tmpdir/guard-bad.log" 2>&1; then
  printf 'FAIL: gpu-um-recipe-guard RUN accepted a mutated recipe\n' >&2
  exit 1
fi
grep -Fx \
  "FATAL: gpu-um toolchain recipe drift: vendored=$recipe_sha source=$stale_fixture_sha; re-vendor build/Dockerfile.pf" \
  "$tmpdir/guard-bad.log" >/dev/null
printf 'PASS: gpu-um-recipe-guard RUN passes on the recipe and FATALs on a mutated one\n'

# 5. No gpu-um commit sha (a standalone 40-hex run) in the gpu-um toolchain tests.
if grep -nwE '[0-9a-f]{40}' "$gpu_um_drift" "$gpu_um_fixture" "${BASH_SOURCE[0]}"; then
  printf 'FAIL: gpu-um toolchain tests still carry a commit sha\n' >&2
  exit 1
fi
printf 'PASS: gpu-um toolchain tests carry no gpu-um commit sha\n'

# bd tsp-0df0a59562b2cb408557: symlink at the fixture path — read_text() follows symlinks,
# which would let a PR replace the fixture with attacker-controlled content.
symlink_fixture="$tmpdir/gpu-um-symlink-fixture.Dockerfile"
ln -s "$gpu_um_fixture" "$symlink_fixture"
symlink_log="$tmpdir/gpu-um-symlink.log"
if python3 "$gpu_um_drift" --fixture "$symlink_fixture" >"$symlink_log" 2>&1; then
  printf 'FAIL: gpu-um toolchain guard accepted a symlink fixture\n' >&2
  exit 1
fi
grep -Fq "is a symlink" "$symlink_log"
printf 'PASS: gpu-um toolchain guard rejects a symlink fixture\n'
