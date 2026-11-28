#!/usr/bin/env python3
"""PIN-2 (tsp-hqm1p.182.948.2): the image keys its vendored gpu-um toolchain on
the producer recipe's CONTENT (sha256), not on a gpu-um-tsp commit sha.

Design: mission-control runs/pin-chain-mechanical-design-20261127.md D1 layer 3
and PIN-2. After this change:
- build/Dockerfile.pf declares exactly one
  `ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=<64 lowercase hex>`, equal to the
  sha256 of gpu-um-tsp docker/Dockerfile.ge8300-mesa-cross (d92f04dd...);
- a `gpu-um-recipe-guard` stage copies that recipe from the gpu-um-src context
  and fails with `FATAL: gpu-um toolchain recipe drift` on a mismatch, and the
  gpu-um-toolchain stage depends on it;
- the fixture is the verbatim producer file
  build/tests/fixtures/gpu-um-toolchain.Dockerfile (no sha in its name);
- no gpu-um-tsp commit sha remains in Dockerfile.pf's toolchain annotation or
  in the gpu-um toolchain tests.
"""
import hashlib
import pathlib
import re
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
DOCKERFILE = ROOT / "build" / "Dockerfile.pf"
FIXTURES = ROOT / "build" / "tests" / "fixtures"
FIXTURE = FIXTURES / "gpu-um-toolchain.Dockerfile"
DRIFT_TEST = ROOT / "build" / "tests" / "test_gpu_um_toolchain_drift.py"
TRANSFORMS_TEST = ROOT / "tests" / "test-dockerfile-pf-transforms.sh"
# sha256 of gpu-um-tsp docker/Dockerfile.ge8300-mesa-cross at 874354c9 and
# dfdb19f1 (unchanged since 11-19).
RECIPE_SHA256 = "d92f04dd59ec602bd3b29e90da5fa01f28b97a5c42e4c639fe76d8b990a86663"
ARG_RE = re.compile(r"^ARG PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=([0-9a-f]{64})$")
# The commit shas this guard replaces: the live pin and the transforms decoy.
OLD_COMMIT_LITERALS = ("dfdb19f14d045381e94f94f6bcfa11bfd43ef41d",
                       "87ad73611a548e1805f0c21ed083915d79e34c09")


def _stages(text):
    """{stage name: body text} for each `FROM ... AS <name>` stage."""
    out = {}
    parts = re.split(r"(?m)^FROM\s", text)
    for part in parts[1:]:
        first = part.split("\n", 1)[0]
        m = re.search(r"\bAS\s+(\S+)\s*$", first, re.IGNORECASE)
        if m:
            out[m.group(1)] = part
    return out


class GpuUmRecipeGuard(unittest.TestCase):
    def setUp(self):
        self.text = DOCKERFILE.read_text()

    def test_exactly_one_recipe_arg_with_the_recipe_sha256(self):
        lines = [l for l in self.text.splitlines()
                 if "PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256=" in l and l.lstrip().startswith("ARG")]
        self.assertEqual(len(lines), 1, lines)
        m = ARG_RE.match(lines[0].strip())
        self.assertIsNotNone(m, lines[0])
        self.assertEqual(m.group(1), RECIPE_SHA256)

    def test_fixture_is_the_verbatim_recipe(self):
        self.assertTrue(FIXTURE.is_file() and not FIXTURE.is_symlink(), FIXTURE)
        self.assertEqual(hashlib.sha256(FIXTURE.read_bytes()).hexdigest(), RECIPE_SHA256)
        named = sorted(p.name for p in FIXTURES.glob("gpu-um-toolchain-*.Dockerfile"))
        self.assertEqual(named, [], "sha-named gpu-um toolchain fixtures must be gone")

    def test_guard_stage_checks_the_recipe_and_feeds_the_toolchain(self):
        stages = _stages(self.text)
        self.assertIn("gpu-um-recipe-guard", stages)
        guard = stages["gpu-um-recipe-guard"]
        self.assertRegex(guard, r"COPY --from=gpu-um-src docker/Dockerfile\.ge8300-mesa-cross\b")
        self.assertIn("PF_GPU_UM_TOOLCHAIN_RECIPE_SHA256", guard)
        self.assertIn("FATAL: gpu-um toolchain recipe drift", guard)
        self.assertIn("gpu-um-toolchain", stages)
        self.assertIn("--from=gpu-um-recipe-guard", stages["gpu-um-toolchain"],
                      "the toolchain stage must depend on the guard stage")

    def test_no_gpu_um_commit_sha_annotation_or_test_literal(self):
        self.assertNotRegex(self.text, r"ge8300-mesa-cross at [0-9a-f]{40}")
        for path in (DRIFT_TEST, TRANSFORMS_TEST, FIXTURE):
            if not path.is_file():
                continue
            body = path.read_text()
            for literal in OLD_COMMIT_LITERALS:
                with self.subTest(path=path.name, literal=literal[:8]):
                    self.assertNotIn(literal, body)
        for path in (DRIFT_TEST, FIXTURE):
            if not path.is_file():
                continue
            shas = set(re.findall(r"\b[0-9a-f]{40}\b", path.read_text()))
            shas -= {"deadbeef" * 5}
            with self.subTest(path=path.name):
                self.assertEqual(shas, set(), "no gpu-um commit sha in the toolchain tests")


if __name__ == "__main__":
    sys.exit(unittest.main())
