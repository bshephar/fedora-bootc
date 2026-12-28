import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "builder", Path(__file__).resolve().parents[1] / "build.py"
)
builder = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(builder)


class SourcesTests(unittest.TestCase):
    def test_sha512_manifest_and_empty_manifest(self):
        digest = "a" * 128
        self.assertEqual(
            list(builder.source_entries(f"SHA512 (driver.run) = {digest}\n")),
            [("driver.run", digest)],
        )
        self.assertEqual(list(builder.source_entries("\n")), [])

    def test_invalid_manifest(self):
        for line in (
            "SHA512 (../driver.run) = " + "a" * 128,
            "SHA512 (..) = " + "a" * 128,
            "MD5 (driver.run) = 1234",
            "garbage",
        ):
            with self.subTest(line=line), self.assertRaises(ValueError):
                list(builder.source_entries(line))

    def test_cached_source_checked_without_network(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "archive"
            path.write_bytes(b"source archive")
            with patch.object(builder.urllib.request, "urlopen") as network:
                builder.fetch_source("pkg", "archive", builder.checksum(path), path)
                network.assert_not_called()
                with self.assertRaises(ValueError):
                    builder.fetch_source("pkg", "archive", "0" * 128, path)

    def test_failed_download_is_not_published(self):
        import io

        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "archive"
            with patch.object(
                builder.urllib.request, "urlopen", return_value=io.BytesIO(b"bad")
            ):
                with self.assertRaises(ValueError):
                    builder.fetch_source("pkg", "archive", "0" * 128, path)
            self.assertFalse(path.exists())
            self.assertFalse(path.with_suffix(".part").exists())


class BuildTests(unittest.TestCase):
    def test_manifest(self):
        manifest = json.loads((builder.HERE / "packages.json").read_text())
        self.assertEqual(manifest["packages"][-1]["name"], "nvidia-kmod")
        for package in manifest["packages"]:
            self.assertRegex(package["commit"], r"^[0-9a-f]{40}$")
        multilib = [p["name"] for p in manifest["packages"] if "i686" in p["arches"]]
        self.assertEqual(multilib, ["xorg-x11-drv-nvidia"])

    def test_image_and_builder_defaults_match_manifest(self):
        manifest = json.loads((builder.HERE / "packages.json").read_text())
        image = (builder.HERE.parent / "Containerfile").read_text()
        self.assertIn(f"ARG NVIDIA_VERSION={manifest['version']}\n", image)
        self.assertIn(
            f"ARG NVIDIA_OPEN_COMMIT={manifest['open_kernel_modules']['commit']}\n",
            image,
        )
        self.assertIn(f"ARG FEDORA_MAJOR_VERSION={manifest['fedora']}\n", image)
        self.assertIn(
            f"FROM registry.fedoraproject.org/fedora:{manifest['fedora']}\n",
            (builder.HERE / "Containerfile").read_text(),
        )

    def test_mock_configs(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(
            Path, "is_file", return_value=True
        ):
            for arch, config_arch in (("x86_64", "x86_64"), ("i686", "i386")):
                text = builder.mock_config(44, arch, Path(temp)).read_text()
                self.assertIn(f"nonfree-44-{config_arch}.cfg", text)
                self.assertEqual("kmodtool" in text, arch == "x86_64")

    def test_missing_mock_config(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(
            Path, "is_file", return_value=False
        ):
            with self.assertRaises(ValueError):
                builder.mock_config(44, "i686", Path(temp))

    def test_orchestration_and_output_checks(self):
        """Exercise both architecture chains and the final repository without Mock."""
        manifest = json.loads((builder.HERE / "packages.json").read_text())
        commands = []

        def fake_run(*args, **kwargs):
            args = list(map(str, args))
            commands.append(args)
            if "--buildsrpm" in args:
                result = Path(args[args.index("--resultdir") + 1])
                (result / f"{result.name}.src.rpm").write_bytes(b"srpm")
            if "--chain" in args:
                root = Path(args[args.index("--localrepo") + 1])
                root.mkdir()
                arch = args[args.index("--target") + 1]
                names = ["xorg-x11-drv-nvidia-libs", "xorg-x11-drv-nvidia-cuda-libs"]
                if arch == "x86_64":
                    names += [
                        "akmod-nvidia",
                        "nvidia-modprobe",
                        "nvidia-persistenced",
                        "nvidia-settings",
                        "xorg-x11-drv-nvidia",
                        "xorg-x11-drv-nvidia-kmodsrc",
                        "xorg-x11-drv-nvidia-cuda",
                    ]
                for name in names:
                    (root / f"{name}.{arch}.rpm").write_bytes(b"rpm")

        def fake_output(*args):
            if "%{VERSION}" in args:
                return manifest["version"]
            return Path(args[-1]).name.removesuffix(".rpm").replace(".", " ")

        with tempfile.TemporaryDirectory() as temp, patch.object(
            builder, "run", side_effect=fake_run
        ), patch.object(builder, "output", side_effect=fake_output), patch.object(
            Path, "is_file", return_value=True
        ):
            archive = Path(temp) / "open.tar.gz"
            archive.write_bytes(b"full Git archive")
            manifest["open_kernel_modules"]["archive_sha512"] = builder.checksum(
                archive
            )
            with patch.object(
                builder, "stage_git_kmod", return_value=Path(temp) / "git-kmod"
            ):
                result = builder.build(
                    manifest,
                    Path(temp),
                    Path(temp) / "sources",
                    Path(temp) / "open.tar.gz",
                )
            self.assertEqual(
                json.loads((result / "repo/open-kernel-build.json").read_text()),
                manifest,
            )
            self.assertEqual(
                (result / "repo/open-gpu-kernel-modules.tar.gz").read_bytes(),
                archive.read_bytes(),
            )
            self.assertEqual(len(list((result / "repo").glob("*.rpm"))), 11)
            self.assertEqual(len((result / "SHA512SUMS").read_text().splitlines()), 11)
        chains = [c for c in commands if "--chain" in c]
        self.assertEqual(len(chains), 2)
        self.assertEqual(chains[0][-1].split("/")[-1], "nvidia-kmod.src.rpm")
        self.assertEqual(chains[1][-1].split("/")[-1], "xorg-x11-drv-nvidia.src.rpm")
        self.assertEqual(commands[-1][0], "createrepo_c")

    def test_build_failure_stops_before_repository(self):
        import subprocess

        manifest = json.loads((builder.HERE / "packages.json").read_text())
        with tempfile.TemporaryDirectory() as temp, patch.object(
            Path, "is_file", return_value=True
        ), patch.object(
            builder, "run", side_effect=subprocess.CalledProcessError(1, "mock")
        ) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                with patch.object(
                    builder, "stage_git_kmod", return_value=Path(temp) / "git-kmod"
                ):
                    builder.build(
                        manifest,
                        Path(temp),
                        Path(temp) / "sources",
                        Path(temp) / "open.tar.gz",
                    )
            self.assertEqual(run.call_count, 1)
            self.assertFalse(list(Path(temp).rglob("repo")))


class OpenSourceTests(unittest.TestCase):
    def test_fetch_does_not_touch_operator_checkout(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            repo = root / "operator"
            repo.mkdir()
            (repo / "version.mk").write_text("local conflicted work\n")
            work = root / "work"
            work.mkdir()

            def fake_run(*args):
                if "archive" in args:
                    (work / "open-gpu-kernel-modules.tar.gz").write_bytes(b"archive")

            manifest = {
                "version": "615.78.08",
                "open_kernel_modules": {"repository": "https://upstream.example/repo"},
            }
            with patch.object(
                builder, "run", side_effect=fake_run
            ) as run, patch.object(
                builder, "output", side_effect=["a" * 40, "NVIDIA_VERSION = 615.78.08"]
            ):
                archive = builder.prepare_open_source(manifest, work, repo, "main")
            self.assertEqual(
                (repo / "version.mk").read_text(), "local conflicted work\n"
            )
            self.assertEqual(
                manifest["open_kernel_modules"]["archive_sha512"],
                builder.checksum(archive),
            )
            calls = [list(c.args) for c in run.call_args_list]
            self.assertIn("--reference-if-able", calls[0])
            self.assertIn("--dissociate", calls[0])
            self.assertEqual(
                calls[1][-3:], ["fetch", "https://upstream.example/repo", "main"]
            )
            self.assertTrue(all("checkout" not in c and "pull" not in c for c in calls))
            with patch.object(builder, "run"), patch.object(
                builder, "output", side_effect=["a" * 40, "NVIDIA_VERSION = wrong"]
            ):
                with self.assertRaisesRegex(ValueError, "does not match userspace"):
                    builder.prepare_open_source(manifest, work, repo, "main")

    def test_staging_retains_only_open_patch_and_leaves_checkout_clean(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "sources/nvidia-kmod"
            source.mkdir(parents=True)
            spec = (Path(__file__).parent / "fixtures/nvidia-kmod.spec").read_text()
            (source / "nvidia-kmod.spec").write_text(spec)
            patch_text = "diff -uNrp a/kernel/file b/kernel/file\nclosed\ndiff -uNrp a/kernel-open/file b/kernel-open/file\nopen\n"
            (source / "set_driver_defaults.patch").write_text(patch_text)
            archive = root / "source.tar.gz"
            archive.write_bytes(b"archive")
            manifest = {"open_kernel_modules": {"commit": "a" * 40}}
            staged = builder.stage_git_kmod(
                root / "sources", root / "result", archive, manifest
            )
            self.assertEqual((source / "nvidia-kmod.spec").read_text(), spec)
            self.assertEqual(
                (source / "set_driver_defaults.patch").read_text(), patch_text
            )
            self.assertEqual(
                (staged / "set_driver_defaults.patch").read_text(),
                "diff -uNrp a/kernel-open/file b/kernel-open/file\nopen\n",
            )
            self.assertEqual(
                (staged / "open-gpu-kernel-modules.tar.gz").read_bytes(), b"archive"
            )

    def test_spec_uses_full_source_and_no_installer_objects(self):
        spec = (Path(__file__).parent / "fixtures/nvidia-kmod.spec").read_text()
        adapted = builder.git_kmod_spec(spec, "a" * 40)
        self.assertIn("1.gitaaaaaaaaaaaa", adapted)
        self.assertIn("gcc-c++", adapted)
        self.assertIn("        modules\n", adapted)
        self.assertIn("/kernel-open/nvidia*.ko", adapted)
        self.assertIn("test ! -e source/kernel-open/nvidia/nv-kernel.o_binary", adapted)
        self.assertNotIn("cp -a kernel", adapted)
        self.assertNotIn("xorg-x11-drv-nvidia-kmodsrc =", adapted)
        self.assertNotIn("Runtime detection", adapted)
        with self.assertRaises(ValueError):
            builder.git_kmod_spec(
                spec.replace("        module\n", " changed\n"), "a" * 40
            )


if __name__ == "__main__":
    unittest.main()
