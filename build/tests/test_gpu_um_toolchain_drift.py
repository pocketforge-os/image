#!/usr/bin/env python3
"""Guard the vendored gpu-um-toolchain against the producer recipe, keyed on CONTENT.

PIN-2 (tsp-hqm1p.182.948.2): Dockerfile.pf's gpu-um-toolchain stage is vendored from
gpu-um-tsp docker/Dockerfile.ge8300-mesa-cross. The image names that recipe by its
sha256, not by a gpu-um-tsp commit:

  - build/Dockerfile.pf declares exactly one
    `ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=<64 lowercase hex>` (platform.lock mirrors
    that line, expected_matches = 1);
  - build/tests/fixtures/gpu-um-toolchain.Dockerfile is the producer file verbatim, and
    its sha256 must equal the ARG default;
  - the load-bearing toolchain-stage lines (base image, installer sed strip, apt.llvm.org
    transport rewrite, apt packages, MESA_* ENV, arm64 sources stanza) must still match
    the fixture's `toolchain` stage, with only the reviewed deviations below;
  - the `gpu-um-recipe-guard` stage copies the recipe from the gpu-um-src context and
    fails the build with `FATAL: gpu-um toolchain recipe drift` when its sha256 differs
    from the ARG, and gpu-um-toolchain depends on it. `--self-test` executes that stage's
    RUN against a matching and a mutated recipe (the negative control).

Re-vendoring: when the producer recipe changes, copy it verbatim over the fixture, bump
the ARG to its sha256, and re-align the toolchain stage until this test passes.

The commit-sha annotation guards (decoy comments, comment vs build arg) are gone with the
annotation; the one-ARG-line check replaces them. Symlink/FIFO paths stay rejected.
"""

from __future__ import annotations

import argparse
import hashlib
import itertools
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_DOCKERFILE = ROOT / "build/Dockerfile.pf"
DEFAULT_FIXTURE = ROOT / "build/tests/fixtures/gpu-um-toolchain.Dockerfile"
RECIPE_ARG = "PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256"
RECIPE_ARG_LINE = re.compile(rf"^ARG {RECIPE_ARG}=([0-9a-f]{{64}})$")
ANY_RECIPE_ARG_LINE = re.compile(rf"(?m)^\s*ARG\s+{RECIPE_ARG}\b.*$")
GUARD_STAGE = "gpu-um-recipe-guard"
GUARD_HEREDOC = "GPUUMRECIPEGUARD"
GUARD_RECIPE = "Dockerfile.ge8300-mesa-cross"
GUARD_FATAL = "FATAL: gpu-um toolchain recipe drift"
GUARD_DEPENDENCY = re.compile(rf"(?m)^COPY --from={re.escape(GUARD_STAGE)} \S+ \S+$")
GUARD_SOURCE_COPY = re.compile(
    r"(?m)^COPY --from=gpu-um-src docker/Dockerfile\.ge8300-mesa-cross "
    rf"\./{re.escape(GUARD_RECIPE)}$"
)

ARM64_DESTINATION = "/etc/apt/sources.list.d/ubuntu-arm64.sources"
# CVE-2026-109518 (bd tsp-hqm1p.143): reviewed downstream deviations from the pinned
# upstream recipe, kept until gpu-um-tsp carries them. apt.llvm.org and ports.ubuntu.com
# follow the stage's apt transport: ${pf_apt_scheme} is http to the NAS apt-cacher-ng while
# http_proxy is set and https otherwise (the same selection as pf-build-base). The live
# stage must carry exactly these, nothing looser; tests/test-apt-cache-transport.py
# executes the selection in both modes.
LLVM_HTTPS_REWRITE = "s#http://apt.llvm.org/#${pf_apt_scheme}://apt.llvm.org/#"
REVIEWED_HTTPS_STANZA = {
    "URIs: http://ports.ubuntu.com/ubuntu-ports": "URIs: ${pf_apt_scheme}://ports.ubuntu.com/ubuntu-ports",
}

INSTALLED_REPRO_CONTRACT = {
    "first-pass install": (
        'DESTDIR=/instroot-first SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" '
        'meson install -C "${build_dir}" --no-rebuild --skip-subprojects'
    ),
    "second-pass install": (
        'DESTDIR=/instroot SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" '
        'meson install -C "${build_dir}" --no-rebuild --skip-subprojects'
    ),
    "first installed Gallium capture": (
        "cp /instroot-first/usr/local/lib/libgallium_dri.so "
        "/first-installed-gallium.so"
    ),
    "first installed Vulkan capture": (
        "cp /instroot-first/usr/local/lib/libvulkan_powervr_mesa.so "
        "/first-installed-vulkan.so"
    ),
    "installed Vulkan comparison": (
        "cmp /first-installed-vulkan.so "
        "/instroot/usr/local/lib/libvulkan_powervr_mesa.so"
    ),
    "installed Gallium comparison": (
        "cmp /first-installed-gallium.so "
        "/instroot/usr/local/lib/libgallium_dri.so"
    ),
    "installed output digest": (
        "sha256sum /first-installed-vulkan.so "
        "/instroot/usr/local/lib/libvulkan_powervr_mesa.so "
        "/first-installed-gallium.so "
        "/instroot/usr/local/lib/libgallium_dri.so "
        ">/src/installed-cross-build-sha256.txt"
    ),
    "installed output evidence export": (
        "COPY --from=gpu-um-build /src/installed-cross-build-sha256.txt "
        "/installed-cross-build-sha256.txt"
    ),
}


def stage(text: str, alias: str) -> str:
    match = re.search(
        rf"(?ms)^FROM [^\n]+ AS {re.escape(alias)}\n(.*?)(?=^FROM |\Z)", text
    )
    if not match:
        raise ValueError(f"stage {alias!r} not found")
    return match.group(0)


def base_image(text: str) -> str:
    match = re.search(r"(?m)^FROM\s+(\S+)\s+AS\s+\S+", text)
    if not match:
        raise ValueError("base image line not found")
    return match.group(1)


def logical_lines(text: str) -> list[str]:
    lines: list[str] = []
    current = ""
    for raw in text.splitlines():
        stripped = raw.strip()
        if not current and (not stripped or stripped.startswith("#")):
            continue
        current += (" " if current else "") + stripped.removesuffix("\\").rstrip()
        if not stripped.endswith("\\"):
            lines.append(current)
            current = ""
    if current:
        lines.append(current)
    return lines


def mesa_env(text: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in logical_lines(text):
        if not line.startswith("ENV "):
            continue
        for assignment in line.removeprefix("ENV ").split():
            if assignment.startswith("MESA_"):
                name, separator, value = assignment.partition("=")
                if not separator:
                    raise ValueError(f"unsupported ENV MESA_* form: {line}")
                values[name] = value
    return values


def sed_strip(text: str) -> str:
    matches = [
        match
        for match in re.findall(
            r"sed -i\s+(['\"])(.*?)\1\s+/usr/local/src/install-mesa-buildenv\.sh", text
        )
        if match[1] != LLVM_HTTPS_REWRITE
    ]
    if len(matches) != 1:
        raise ValueError(f"expected one Mesa buildenv sed strip, found {len(matches)}")
    return matches[0][1]


def arm64_stanza(text: str) -> list[str]:
    blocks = [line for line in logical_lines(text) if f">{ARM64_DESTINATION}" in line]
    if len(blocks) != 1:
        raise ValueError(f"expected one arm64 sources stanza, found {len(blocks)}")
    values = [
        single or double
        for single, double in re.findall(r"'([^']+)'|\"([^\"]+)\"", blocks[0])
    ]
    try:
        first = values.index("Types: deb")
        last = next(i for i in range(first, len(values)) if values[i].startswith("Signed-By:"))
    except (ValueError, StopIteration) as error:
        raise ValueError("arm64 sources stanza boundaries not found") from error
    return values[first : last + 1]


def installed_packages(text: str) -> list[str]:
    match = re.search(
        r"apt-get install -y --no-install-recommends\s+"
        r"(.*?)\n\s*(?:&&\s+)?dpkg-query -W",
        text,
        re.DOTALL,
    )
    if not match:
        raise ValueError("toolchain apt package list not found")
    return sorted(
        token
        for token in match.group(1).replace("\\\n", " ").split()
        if token not in {"&&", "\\"}
    )


def validate_path_is_regular_file(path: Path, label: str) -> None:
    """Reject symlinks, FIFOs, devices, and other non-regular files.
    
    On shared CI, a PR could replace the fixture or dockerfile with a symlink
    pointing outside the repo. read_text() follows symlinks, which would bypass
    the guard. This validation ensures both paths are regular files in the repo.
    """
    if not path.exists():
        raise ValueError(f"{label} does not exist: {path}")
    if path.is_symlink():
        raise ValueError(f"{label} is a symlink (rejected for hermetic validation): {path}")
    if not path.is_file():
        raise ValueError(f"{label} is not a regular file: {path}")



def normalized_commands(text: str) -> str:
    return " ".join(text.replace("\\\n", " ").split())



def recipe_arg(text: str) -> str:
    """The single `ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=<64hex>` default."""
    lines = [match.group(0) for match in ANY_RECIPE_ARG_LINE.finditer(text)]
    if len(lines) != 1:
        raise ValueError(
            f"expected exactly one ARG {RECIPE_ARG} line, found {len(lines)} (ambiguous)"
        )
    match = RECIPE_ARG_LINE.match(lines[0])
    if not match:
        raise ValueError(f"ARG {RECIPE_ARG} line is not '={{64 lowercase hex}}': {lines[0]!r}")
    return match.group(1)


def guard_script(text: str) -> str:
    """The guard stage's RUN heredoc body, exactly as BuildKit would run it."""
    body = stage(text, GUARD_STAGE)
    match = re.search(rf"(?ms)^RUN <<'{GUARD_HEREDOC}'\n(.*?)^{GUARD_HEREDOC}$", body)
    if not match:
        raise ValueError(f"{GUARD_STAGE}: RUN <<'{GUARD_HEREDOC}' heredoc not found")
    return match.group(1)


def run_guard(script: str, recipe: bytes, vendored: str) -> subprocess.CompletedProcess:
    """Execute the guard RUN in a temp WORKDIR holding `recipe` (no network, no docker)."""
    with tempfile.TemporaryDirectory(prefix="pf-gpu-um-recipe-guard-") as workdir:
        Path(workdir, GUARD_RECIPE).write_bytes(recipe)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), RECIPE_ARG: vendored}
        return subprocess.run(
            ["/bin/sh", "-c", script], cwd=workdir, env=env,
            capture_output=True, text=True, timeout=30, check=False,
        )


def check(dockerfile: Path, fixture: Path) -> list[str]:
    """Every failure, as `name: expected X, got Y` lines (empty list == PASS)."""
    try:
        validate_path_is_regular_file(dockerfile, "dockerfile")
        validate_path_is_regular_file(fixture, "fixture")
        dockerfile_text = dockerfile.read_text()
        fixture_bytes = fixture.read_bytes()
        fixture_text = fixture_bytes.decode()
        vendored = recipe_arg(dockerfile_text)
        actual = stage(dockerfile_text, "gpu-um-toolchain")
        guard = stage(dockerfile_text, GUARD_STAGE)
        guard_script(dockerfile_text)
        expected = stage(fixture_text, "toolchain")
        checks = [
            ("fixture sha256 vs ARG " + RECIPE_ARG, vendored,
             hashlib.sha256(fixture_bytes).hexdigest()),
            ("recipe guard copies the producer recipe from gpu-um-src", 1,
             len(GUARD_SOURCE_COPY.findall(guard))),
            ("recipe guard FATAL message", True, GUARD_FATAL in guard),
            ("gpu-um-toolchain depends on the recipe guard", 1,
             len(GUARD_DEPENDENCY.findall(actual))),
            ("base image", base_image(expected), base_image(actual)),
            ("sed strip expression", sed_strip(expected), sed_strip(actual)),
            (
                "apt.llvm.org https rewrite",
                1,
                actual.count(f'sed -i "{LLVM_HTTPS_REWRITE}" /usr/local/src/install-mesa-buildenv.sh'),
            ),
            (
                "upstream toolchain apt packages missing",
                [],
                sorted(set(installed_packages(expected)) - set(installed_packages(actual))),
            ),
        ]
        expected_env = mesa_env(expected)
        actual_env = mesa_env(actual)
        expected_stanza = [REVIEWED_HTTPS_STANZA.get(line, line) for line in arm64_stanza(expected)]
        actual_stanza = arm64_stanza(actual)
        normalized_dockerfile = normalized_commands(dockerfile_text)
    except (OSError, UnicodeDecodeError, ValueError) as error:
        return [str(error)]

    failures = [
        f"{name}: expected {wanted!r}, got {got!r}"
        for name, wanted, got in checks
        if wanted != got
    ]
    for name in sorted(expected_env.keys() | actual_env.keys()):
        wanted = expected_env.get(name, "<missing>")
        got = actual_env.get(name, "<missing>")
        if wanted != got:
            failures.append(f"ENV {name}: expected {wanted!r}, got {got!r}")
    for name, command in INSTALLED_REPRO_CONTRACT.items():
        if command not in normalized_dockerfile:
            failures.append(f"{name}: expected 'present', got 'missing'")
    for line_number, (wanted, got) in enumerate(
        itertools.zip_longest(expected_stanza, actual_stanza, fillvalue="<missing>"), 1
    ):
        if wanted != got:
            failures.append(f"arm64 stanza line {line_number}: expected {wanted!r}, got {got!r}")
    return failures


def self_test() -> int:
    """Hermetic red-first controls: each hostile input must be rejected, the real one passes.

    PIN-2 list: (1) a fixture whose sha256 differs from the ARG; (2) two ARG lines;
    (3) a changed load-bearing toolchain line; (4) the guard RUN executed against a
    matching recipe (passes) and a mutated one (FATAL); (5) no 40-hex commit sha in the
    gpu-um toolchain tests. Plus symlink / FIFO fixtures and a dropped guard dependency.
    """
    failed = False

    def expect(label: str, ok: bool, detail: str) -> None:
        nonlocal failed
        print(f"SELF-TEST {'PASS' if ok else 'FAIL'}: {label}: {detail}")
        failed = failed or not ok

    def expect_rejected(label: str, failures: list[str], needle: str) -> None:
        hit = [line for line in failures if needle in line]
        expect(label, bool(hit), hit[0] if hit else f"not rejected (got {failures!r})")

    dockerfile_text = DEFAULT_DOCKERFILE.read_text()
    fixture_bytes = DEFAULT_FIXTURE.read_bytes()
    real = check(DEFAULT_DOCKERFILE, DEFAULT_FIXTURE)
    expect("real Dockerfile.pf + fixture accepted", real == [], repr(real) if real else "ok")

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)

        def write(name: str, data: str | bytes) -> Path:
            path = tmp / name
            if isinstance(data, bytes):
                path.write_bytes(data)
            else:
                path.write_text(data)
            return path

        # (1) The fixture is not the recipe the ARG names.
        mismatched = write("mismatched-fixture.Dockerfile", fixture_bytes + b"# drift\n")
        expect_rejected("(1) fixture sha256 differs from the ARG",
                        check(DEFAULT_DOCKERFILE, mismatched), "fixture sha256 vs ARG")

        # (2) A second ARG line makes the mirrored value ambiguous, even with the same value.
        arg_line = ANY_RECIPE_ARG_LINE.search(dockerfile_text).group(0)
        two_args = write("two-args.Dockerfile", f"{arg_line}\n" + dockerfile_text)
        expect_rejected("(2) two ARG lines", check(two_args, DEFAULT_FIXTURE),
                        "expected exactly one ARG")
        bare_extra = write("bare-arg.Dockerfile",
                           dockerfile_text.replace(arg_line, f"{arg_line}\nARG {RECIPE_ARG}", 1))
        expect_rejected("(2b) an extra bare ARG line", check(bare_extra, DEFAULT_FIXTURE),
                        "expected exactly one ARG")

        # (3) A changed load-bearing toolchain line.
        toolchain = stage(dockerfile_text, "gpu-um-toolchain")
        package = "  libdrm-dev:arm64 \\\n"  # in the producer's apt set
        if package not in toolchain:
            expect("(3) load-bearing mutation target present", False, f"{package.strip()} not found")
        else:
            changed = write("changed-line.Dockerfile", dockerfile_text.replace(
                toolchain, toolchain.replace(package, "  libdrm2:arm64 \\\n", 1), 1))
            expect_rejected("(3) changed load-bearing toolchain line (apt package)",
                            check(changed, DEFAULT_FIXTURE), "apt packages missing")
        changed_base = write("changed-base.Dockerfile", dockerfile_text.replace(
            toolchain, re.sub(r"^FROM \S+ AS", "FROM ubuntu:24.04 AS", toolchain, count=1), 1))
        expect_rejected("(3b) changed load-bearing toolchain line (base image)",
                        check(changed_base, DEFAULT_FIXTURE), "base image")

        # The toolchain stage no longer waits for the guard.
        undepended = write("no-guard-dependency.Dockerfile", GUARD_DEPENDENCY.sub(
            "# guard dependency removed", dockerfile_text, count=1))
        expect_rejected("toolchain stage without the guard dependency",
                        check(undepended, DEFAULT_FIXTURE), "depends on the recipe guard")

        # Symlink / FIFO fixture paths.
        target = write("attacker.Dockerfile", fixture_bytes)
        link = tmp / "symlink-fixture.Dockerfile"
        link.symlink_to(target)
        expect_rejected("symlink fixture", check(DEFAULT_DOCKERFILE, link), "is a symlink")
        fifo = tmp / "fifo-fixture.Dockerfile"
        try:
            os.mkfifo(fifo)
        except OSError as error:
            print(f"SELF-TEST SKIP: could not create FIFO: {error}")
        else:
            expect_rejected("FIFO fixture", check(DEFAULT_DOCKERFILE, fifo), "not a regular file")

    # (4) Negative control: execute the guard stage's own RUN.
    script = guard_script(dockerfile_text)
    vendored = recipe_arg(dockerfile_text)
    good = run_guard(script, fixture_bytes, vendored)
    expect("(4a) guard RUN passes on the matching recipe",
           good.returncode == 0 and f"recipe sha256={vendored}" in good.stdout,
           f"rc={good.returncode} {good.stdout.strip()!r}")
    mutated_bytes = fixture_bytes.replace(b"llvm", b"LLVM", 1)
    mutated_sha = hashlib.sha256(mutated_bytes).hexdigest()
    bad = run_guard(script, mutated_bytes, vendored)
    wanted = (f"{GUARD_FATAL}: vendored={vendored} source={mutated_sha}; "
              "re-vendor build/Dockerfile.pf")
    expect("(4b) guard RUN fails on a mutated recipe",
           mutated_sha != vendored and bad.returncode != 0 and wanted in bad.stderr,
           f"rc={bad.returncode} {bad.stderr.strip()!r}")
    empty = run_guard(script, fixture_bytes, "")
    expect("(4c) guard RUN fails with an empty ARG",
           empty.returncode != 0 and GUARD_FATAL in empty.stderr,
           f"rc={empty.returncode} {empty.stderr.strip()!r}")

    # (5) No gpu-um commit sha in the gpu-um toolchain tests (a 40-hex run on its own).
    for path in (Path(__file__).resolve(), DEFAULT_FIXTURE):
        shas = sorted(set(re.findall(r"\b[0-9a-f]{40}\b", path.read_text())))
        expect(f"(5) no 40-hex commit sha in {path.name}", shas == [],
               repr(shas) if shas else "none")

    if failed:
        print("SELF-TEST: some hostile inputs were accepted (false trust)")
        return 1
    print("SELF-TEST: all hostile inputs rejected; guard RUN passes on the recipe and fails on drift")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dockerfile", type=Path, default=DEFAULT_DOCKERFILE)
    parser.add_argument("--fixture", type=Path, default=DEFAULT_FIXTURE)
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run the hermetic red-first controls (hostile inputs + guard RUN negative control)",
    )
    args = parser.parse_args()
    if args.self_test:
        return self_test()

    failures = check(args.dockerfile, args.fixture)
    for line in failures:
        print(f"FAIL: {line}", file=sys.stderr)
    if failures:
        return 1
    vendored = recipe_arg(args.dockerfile.read_text())
    print(
        "PASS: gpu-um-toolchain matches the producer recipe "
        f"sha256={vendored} (fixture, single ARG, recipe guard, load-bearing lines)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
