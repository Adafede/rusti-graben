"""Unit and seeded-DAG property tests for .mk/meta.py."""

from __future__ import annotations

import contextlib
import io
import json
import os
import random
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", ".mk"))
import meta as mk_meta  # noqa: E402


def _make_pkg(
    root: str,
    rel_dir: str,
    name: str,
    *,
    version: str = "0.1.0",
    kinds: list[str] | None = None,
    deps: list[tuple[str, str | None]] | None = None,
    rust_version: str | None = "1.100.0",
    license_id: str | None = "MIT",
    publish: list[str] | None = None,
) -> dict[str, object]:
    pkg_dir = os.path.join(root, rel_dir) if rel_dir != "." else root
    return {
        "id": f"path+file://{pkg_dir}#{name}@{version}",
        "name": name,
        "version": version,
        "manifest_path": os.path.join(pkg_dir, "Cargo.toml"),
        "rust_version": rust_version,
        "license": license_id,
        "publish": publish,
        "targets": [{"kind": kinds if kinds is not None else ["lib"]}],
        "dependencies": [
            {"name": dep_name, "path": dep_path, "source": None if dep_path else "registry"}
            for dep_name, dep_path in (deps or [])
        ],
    }


def _sample_workspace(root: str) -> dict[str, object]:
    core_dir = os.path.join(root, "crates", "core")
    mid_dir = os.path.join(root, "crates", "mid")
    pkgs = [
        _make_pkg(root, "crates/core", "core-x", version="0.1.0", kinds=["lib"], license_id="Apache-2.0"),
        _make_pkg(
            root,
            "crates/mid",
            "mid-x",
            version="0.2.0",
            kinds=["rlib"],
            deps=[("core-x", core_dir)],
            license_id="MIT",
        ),
        _make_pkg(
            root,
            "crates/cli",
            "cli-x",
            version="1.0.0",
            kinds=["bin"],
            deps=[("mid-x", mid_dir)],
            publish=[],
            license_id=None,
        ),
    ]
    return {
        "workspace_members": [pkg["id"] for pkg in pkgs],
        "packages": pkgs,
    }


class TestMetadataQueries(unittest.TestCase):
    def test_workspace_queries_and_sorting(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            ws = _sample_workspace(root)
            self.assertEqual(mk_meta.package_names(ws), ["cli-x", "core-x", "mid-x"])
            self.assertEqual(len(mk_meta.manifest_paths(ws)), 3)
            self.assertTrue(mk_meta.has_lib_target(ws))
            self.assertEqual(mk_meta.first_msrv(ws), "1.100.0")
            self.assertEqual(mk_meta.first_license(ws), "Apache-2.0")
            self.assertTrue(mk_meta.has_stable_version(ws))
            self.assertTrue(mk_meta.has_publishable_package(ws))

    def test_bin_only_pre_1_unpublishable(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            pkg = _make_pkg(
                root,
                ".",
                "only-bin",
                version="0.3.0",
                kinds=["bin"],
                rust_version=None,
                license_id=None,
                publish=[],
            )
            ws = {"workspace_members": [pkg["id"]], "packages": [pkg]}
            self.assertFalse(mk_meta.has_lib_target(ws))
            self.assertEqual(mk_meta.first_msrv(ws), "")
            self.assertEqual(mk_meta.first_license(ws), "")
            self.assertFalse(mk_meta.has_stable_version(ws))
            self.assertFalse(mk_meta.has_publishable_package(ws))

    def test_lib_kinds_include_proc_macro_and_cdylib(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            for kind in ("proc-macro", "cdylib", "dylib", "staticlib"):
                pkg = _make_pkg(root, ".", f"k-{kind}", kinds=[kind])
                ws = {"workspace_members": [pkg["id"]], "packages": [pkg]}
                self.assertTrue(mk_meta.has_lib_target(ws), f"expected {kind} to count as lib")

    def test_version_and_publish_edge_cases(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            empty_ver = _make_pkg(root, ".", "empty-ver", version="")
            custom_pub = _make_pkg(root, ".", "custom-pub", version="0.1.0", publish=["internal"])
            ws_empty = {"workspace_members": [empty_ver["id"]], "packages": [empty_ver]}
            ws_pub = {"workspace_members": [custom_pub["id"]], "packages": [custom_pub]}
            self.assertFalse(mk_meta.has_stable_version(ws_empty))
            self.assertTrue(mk_meta.has_publishable_package(ws_pub))


class TestPackageGraphScoping(unittest.TestCase):
    def test_changed_packages_nested_longest_prefix(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            outer = _make_pkg(root, ".", "outer")
            inner = _make_pkg(root, "crates/inner", "inner")
            ws = {"workspace_members": [outer["id"], inner["id"]], "packages": [outer, inner]}
            self.assertEqual(
                mk_meta.changed_rust_packages(ws, root, ["crates/inner/src/lib.rs"]),
                ["inner"],
            )
            self.assertEqual(
                mk_meta.changed_rust_packages(ws, root, ["src/lib.rs"]),
                ["outer"],
            )
            self.assertEqual(mk_meta.changed_rust_packages(ws, root, []), [])

    def test_affected_transitive_reverse_deps(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            ws = _sample_workspace(root)
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/core/src/lib.rs"]),
                ["cli-x", "core-x", "mid-x"],
            )
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/mid/tests/smoke.rs"]),
                ["cli-x", "mid-x"],
            )
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/cli/src/main.rs"]),
                ["cli-x"],
            )

    def test_affected_triggers_and_ignores(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            ws = _sample_workspace(root)
            for trigger in (
                "Cargo.toml",
                "mk",
                ".mk/core.sh",
                "mk.local",
                "clippy.toml",
                ".cargo/config.toml",
            ):
                self.assertEqual(
                    mk_meta.affected_packages(ws, root, root, [trigger]),
                    ["cli-x", "core-x", "mid-x"],
                    f"root trigger {trigger} must affect whole workspace",
                )
            self.assertEqual(mk_meta.affected_packages(ws, root, root, []), [])
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/core/docs/notes.md"]),
                [],
            )
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/cli/data/masses.csv"]),
                ["cli-x"],
            )
            self.assertEqual(
                mk_meta.affected_packages(ws, root, root, ["crates/core/README.md"]),
                ["cli-x", "core-x", "mid-x"],
            )

    def test_changed_outside_packages_and_pathless_workspace_dep(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            ws = _sample_workspace(root)
            self.assertEqual(mk_meta.changed_rust_packages(ws, root, ["scripts/other.rs"]), [])

            base_pkg = _make_pkg(root, "crates/base", "base-x")
            user_pkg = _make_pkg(root, "crates/user", "user-x")
            user_pkg["dependencies"] = [
                {"name": "base-x", "path": None, "source": None},
                {"name": "serde", "path": None, "source": "registry"},
            ]
            ws_pathless = {
                "workspace_members": [base_pkg["id"], user_pkg["id"]],
                "packages": [base_pkg, user_pkg],
            }
            self.assertEqual(
                mk_meta.affected_packages(ws_pathless, root, root, ["crates/base/src/lib.rs"]),
                ["base-x", "user-x"],
            )

    def test_seeded_dag_closure_property(self) -> None:
        rng = random.Random(20261124)
        for trial in range(50):
            with tempfile.TemporaryDirectory() as root:
                count = rng.randint(2, 8)
                pkgs = []
                edges: dict[str, set[str]] = {}
                for i in range(count):
                    name = f"pkg-{i}"
                    deps = []
                    for j in range(i):
                        if rng.random() < 0.4:
                            deps.append((f"pkg-{j}", os.path.join(root, "crates", f"pkg-{j}")))
                            edges.setdefault(f"pkg-{j}", set()).add(name)
                    pkgs.append(_make_pkg(root, f"crates/{name}", name, deps=deps))
                ws = {"workspace_members": [p["id"] for p in pkgs], "packages": pkgs}
                touched = rng.sample([f"pkg-{i}" for i in range(count)], rng.randint(1, count))
                files = [f"crates/{name}/src/lib.rs" for name in touched]
                changed = set(mk_meta.changed_rust_packages(ws, root, files))
                affected = set(mk_meta.affected_packages(ws, root, root, files))
                self.assertEqual(changed, set(touched), f"trial {trial}")
                self.assertTrue(changed.issubset(affected), f"trial {trial}")
                for pkg in list(affected):
                    self.assertTrue(
                        edges.get(pkg, set()).issubset(affected),
                        f"trial {trial}: reverse dep of {pkg} missing",
                    )


class TestShardPlanner(unittest.TestCase):
    def test_compute_shards_boundaries(self) -> None:
        self.assertEqual(mk_meta.compute_shards(0, 150, 4), 0)
        self.assertEqual(mk_meta.compute_shards(1, 150, 4), 1)
        self.assertEqual(mk_meta.compute_shards(5, 2, 4), 3)
        self.assertEqual(mk_meta.compute_shards(5, 1, 2), 2)
        with self.assertRaises(ValueError):
            mk_meta.compute_shards(-1, 10, 2)
        with self.assertRaises(ValueError):
            mk_meta.compute_shards(5, 0, 2)
        with self.assertRaises(ValueError):
            mk_meta.compute_shards(5, 10, 0)

    def test_format_plan_json(self) -> None:
        raw = mk_meta.format_plan_json("full", 5, 1, ["sample-bin", "sample-lib"])
        self.assertEqual(raw, '{"mode":"full","mutants":5,"shards":1,"packages":["sample-bin","sample-lib"]}')
        self.assertEqual(json.loads(raw)["mutants"], 5)

    def test_main_shards_value_errors_return_1(self) -> None:
        for args in (["shards", "-1", "10", "2"], ["shards", "bad", "10", "2"]):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                rc = mk_meta.main(args)
            self.assertEqual(rc, 1)
            self.assertIn("ERROR:", stderr.getvalue())


class TestCliDispatch(unittest.TestCase):
    def _run_main(
        self,
        args: list[str],
        ws: dict[str, object] | None = None,
        stdin_text: str = "",
    ) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
            mock.patch.object(sys, "stdin", io.StringIO(stdin_text)),
        ):
            if ws is None:
                rc = mk_meta.main(args)
            else:
                with mock.patch.object(mk_meta, "_load_cargo_metadata", return_value=ws):
                    rc = mk_meta.main(args)
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_main_metadata_and_graph_subcommands(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            ws = _sample_workspace(root)
            rc, out, _ = self._run_main(["packages"], ws)
            self.assertEqual((rc, out.splitlines()), (0, ["cli-x", "core-x", "mid-x"]))

            rc, out, _ = self._run_main(["manifests", "--locked"], ws)
            self.assertEqual(rc, 0)
            self.assertEqual(len(out.splitlines()), 3)

            rc, _, _ = self._run_main(["has-lib"], ws)
            self.assertEqual(rc, 0)
            rc, out, _ = self._run_main(["msrv"], ws)
            self.assertEqual((rc, out.strip()), (0, "1.100.0"))
            rc, out, _ = self._run_main(["license"], ws)
            self.assertEqual((rc, out.strip()), (0, "Apache-2.0"))
            rc, _, _ = self._run_main(["has-stable-version"], ws)
            self.assertEqual(rc, 0)
            rc, _, _ = self._run_main(["has-publishable"], ws)
            self.assertEqual(rc, 0)

            rc, out, _ = self._run_main(["changed", root], ws, "crates/core/src/lib.rs\n")
            self.assertEqual((rc, out.splitlines()), (0, ["core-x"]))
            rc, out, _ = self._run_main(["affected", root, root], ws, "crates/core/src/lib.rs\n")
            self.assertEqual((rc, out.splitlines()), (0, ["cli-x", "core-x", "mid-x"]))

            bin_only = _make_pkg(root, ".", "b", version="0.1.0", kinds=["bin"], rust_version=None, license_id=None, publish=[])
            ws_bin = {"workspace_members": [bin_only["id"]], "packages": [bin_only]}
            self.assertEqual(self._run_main(["has-lib"], ws_bin)[0], 1)
            self.assertEqual(self._run_main(["msrv"], ws_bin)[:2], (0, ""))
            self.assertEqual(self._run_main(["has-stable-version"], ws_bin)[0], 1)
            self.assertEqual(self._run_main(["has-publishable"], ws_bin)[0], 1)

    def test_main_plan_and_error_paths(self) -> None:
        rc, out, _ = self._run_main(["plan-json", "diff", "2", "1", "sample-lib"])
        self.assertEqual((rc, out.strip()), (0, '{"mode":"diff","mutants":2,"shards":1,"packages":["sample-lib"]}'))

        rc, out, _ = self._run_main(["shards", "5", "2", "4"])
        self.assertEqual((rc, out.strip()), (0, "3"))

        rc, _, err = self._run_main([])
        self.assertEqual(rc, 1)
        self.assertIn("usage:", err)

        rc, _, err = self._run_main(["unknown-cmd"], {"workspace_members": [], "packages": []})
        self.assertEqual(rc, 1)
        self.assertIn("unknown or malformed subcommand", err)


if __name__ == "__main__":
    unittest.main()
