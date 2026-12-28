"""Offline regression checks for the experimental image wiring."""

import pathlib
import re
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class ImageTests(unittest.TestCase):
    def test_default_is_fedora_workstation(self):
        stages = re.findall(r"^FROM (.+)$", (ROOT / "Containerfile").read_text(), re.M)
        self.assertEqual(stages[-1], "workstation-base AS workstation")
        self.assertIn("workstation-base AS linux-next", stages)

    def test_script_syntax(self):
        subprocess.run(
            ["bash", "-n", str(ROOT / "linux-next/build-in-image.sh")], check=True
        )
        subprocess.run(
            ["bash", "-n", str(ROOT / "linux-next/build-image.sh")], check=True
        )

    def test_secure_boot_and_patch_checks_remain(self):
        script = (ROOT / "linux-next/build-in-image.sh").read_text()
        for required in (
            "--enable MODULE_SIG_FORCE",
            "--enable LOCK_DOWN_KERNEL_FORCE_INTEGRITY",
            "--set-str SYSTEM_TRUSTED_KEYS certs/test-mok.pem",
            "sbsign --key",
            "sbverify --cert",
            "scripts/sign-file",
            "--fuzz=0",
            "archive_sha512",
            "NVIDIA_LINUX_NEXT_PATCH_SHA256",
            "find \"$moddir\" -type f -name '*.ko' -print0",
        ):
            self.assertIn(required, script)
        self.assertNotIn("IGNORE_CC_MISMATCH", script)

    def test_dmabuf_aliases_are_not_under_obsolete_header_guard(self):
        patch = (ROOT / "nvidia-linux-next-compat.patch").read_text()
        section = patch.split("+++ b/kernel-open/common/inc/nv-linux.h\n", 1)[1].split(
            "diff --git", 1
        )[0]
        self.assertIn(" #include <linux/dma-buf.h>\n+#endif\n+\n+/*", section)
        self.assertEqual(
            patch.count("+NV_CONFTEST_TYPE_COMPILE_TESTS += dma_buf_map_sgt"), 2
        )

    def test_standalone_modeset_has_probe(self):
        patch = (ROOT / "nvidia-linux-next-compat.patch").read_text()
        section = patch.split(
            "diff --git a/kernel-open/nvidia-modeset/nvidia-modeset.Kbuild", 1
        )[1].split("diff --git", 1)[0]
        self.assertIn(
            "+NV_CONFTEST_TYPE_COMPILE_TESTS += proc_ops_has_proc_write_buf", section
        )


if __name__ == "__main__":
    unittest.main()
