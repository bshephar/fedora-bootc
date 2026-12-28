#!/usr/bin/env python3
"""Build the pinned RPM Fusion NVIDIA package set; never install on the host."""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOOKASIDE = "https://pkgs.rpmfusion.org/repo/pkgs/nonfree"


def run(*args, cwd=None):
    print("+", " ".join(map(str, args)), flush=True)
    subprocess.run(list(map(str, args)), cwd=cwd, check=True)


def output(*args):
    return subprocess.check_output(list(map(str, args)), text=True).strip()


def source_entries(text):
    """RPM Fusion's current BSD-style SHA512 sources manifest."""
    for line in text.splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r"SHA512 \(([^/\s]+)\) = ([0-9a-f]{128})", line)
        if not match or match[1] in (".", ".."):
            raise ValueError(f"Unsupported sources entry: {line}")
        yield match[1], match[2]


def checksum(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha512").hexdigest()


def fetch_source(package, filename, digest, destination):
    if destination.exists():
        if checksum(destination) != digest:
            raise ValueError(f"Checksum mismatch: {destination}; remove it and retry")
        return
    url = f"{LOOKASIDE}/{package}/{filename}/sha512/{digest}/{filename}"
    print(f"Downloading {url}", flush=True)
    temporary = destination.with_suffix(destination.suffix + ".part")
    try:
        with urllib.request.urlopen(url, timeout=120) as response, temporary.open(
            "wb"
        ) as stream:
            shutil.copyfileobj(response, stream)
        if checksum(temporary) != digest:
            raise ValueError(f"Checksum mismatch: {url}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def prepare(manifest, work):
    sources = work / "sources"
    sources.mkdir(parents=True, exist_ok=True)
    for package in manifest["packages"]:
        name, commit = package["name"], package["commit"]
        directory = sources / name
        if not directory.exists():
            run("git", "clone", f"https://github.com/rpmfusion/{name}.git", directory)
        # This explicitly supplied build workspace may be prepared by the host
        # user and consumed by root in Mock's builder. Trust only this checkout.
        git = ["git", "-c", f"safe.directory={directory}", "-C", directory]
        if output(*git, "status", "--porcelain", "--untracked-files=normal"):
            raise ValueError(f"Refusing to overwrite changes in {directory}")
        run(*git, "fetch", "origin", commit)
        run(*git, "checkout", "--detach", commit)
        if output(*git, "rev-parse", "HEAD") != commit:
            raise ValueError(f"Unexpected checkout: {directory}")
        spec = directory / f"{name}.spec"
        version = re.search(r"^Version:\s+(\S+)", spec.read_text(), re.MULTILINE)
        if not version or version[1] != manifest["version"]:
            raise ValueError(f"Version mismatch in {spec}")
        for filename, digest in source_entries((directory / "sources").read_text()):
            fetch_source(name, filename, digest, directory / filename)
    return sources


def prepare_open_source(manifest, work, local_repo, ref):
    """Reuse local Git objects, never the operator's index or working tree."""
    cache = work / "open-gpu-kernel-modules.git"
    upstream = manifest["open_kernel_modules"]["repository"]
    if not cache.exists():
        reference = (
            ["--reference-if-able", local_repo, "--dissociate"]
            if local_repo.is_dir()
            else []
        )
        run("git", "clone", "--bare", *reference, upstream, cache)
    # Always fetch the explicit NVIDIA URL, not the local checkout's fork remote.
    run("git", "--git-dir", cache, "fetch", upstream, ref)
    commit = output("git", "--git-dir", cache, "rev-parse", "FETCH_HEAD^{commit}")
    version_mk = output("git", "--git-dir", cache, "show", f"{commit}:version.mk")
    version = re.search(r"^NVIDIA_VERSION\s*=\s*(\S+)$", version_mk, re.MULTILINE)
    if not version or version[1] != manifest["version"]:
        raise ValueError(
            f"Upstream {commit} does not match userspace {manifest['version']}; "
            "update all packaging pins and Containerfile together, or use --open-ref pinned"
        )
    archive = work / "open-gpu-kernel-modules.tar.gz"
    run(
        "git",
        "--git-dir",
        cache,
        "archive",
        "--format=tar.gz",
        f"--output={archive}",
        commit,
    )
    manifest["open_kernel_modules"].update(
        commit=commit, archive_sha512=checksum(archive)
    )
    return archive


def git_kmod_spec(text, commit):
    """Adapt the reviewed RPM Fusion recipe; fail closed on upstream layout changes."""

    def replace(old, new):
        nonlocal text
        if text.count(old) != 1:
            raise ValueError(f"Unrecognized nvidia-kmod spec block: {old!r}")
        text = text.replace(old, new)

    replace("Release:       1%{?dist}", f"Release:       1.git{commit[:12]}%{{?dist}}")
    replace(
        "License:       Redistributable, no modification permitted",
        "License:       MIT AND GPL-2.0-only",
    )
    replace(
        "Source11:",
        "Source0:       open-gpu-kernel-modules.tar.gz\nSource1:       open-kernel-build.json\n\nSource11:",
    )
    replace(
        "%{_bindir}/lspci, %{_bindir}/pahole, xorg-x11-drv-nvidia-kmodsrc = %{epoch}:%{version}",
        "%{_bindir}/pahole, gcc, gcc-c++, make, binutils",
    )
    start = text.index("%setup -T -c\n")
    end = text.index("\n%build\n", start)
    text = text[:start] + """%setup -T -c
mkdir source
tar -xzf %{SOURCE0} -C source
# The full Git tree contains no installer-provided OS-agnostic object files.
test ! -e source/kernel-open/nvidia/nv-kernel.o_binary
test ! -e source/kernel-open/nvidia-modeset/nv-modeset-kernel.o_binary
pushd source
%patch -P0 -p1
popd
for kernel_version in %{?kernel_versions}; do
    cp -a source _kmod_build_${kernel_version%%___*}
done
""" + text[end:]
    replace("        module\n", "        modules\n")
    replace(
        "_kmod_build_${kernel_version%%___*}/nvidia*.ko",
        "_kmod_build_${kernel_version%%___*}/kernel-open/nvidia*.ko",
    )
    return text


def stage_git_kmod(sources, destination, archive, manifest):
    staged = destination / "git-kmod-sources"
    shutil.copytree(
        sources / "nvidia-kmod", staged, ignore=shutil.ignore_patterns(".git")
    )
    shutil.copy2(archive, staged / "open-gpu-kernel-modules.tar.gz")
    (staged / "open-kernel-build.json").write_text(
        json.dumps(manifest, indent=2) + "\n"
    )
    spec = staged / "nvidia-kmod.spec"
    spec.write_text(
        git_kmod_spec(spec.read_text(), manifest["open_kernel_modules"]["commit"])
    )
    # Retain the reviewed RPM Fusion open-module /var/tmp default, not its
    # proprietary-module hunks (there is no proprietary source tree here).
    patch_file = staged / "set_driver_defaults.patch"
    hunks = [
        h
        for h in patch_file.read_text().split("diff -uNrp ")[1:]
        if h.startswith("a/kernel-open/")
    ]
    if len(hunks) != 1:
        raise ValueError("Review changed RPM Fusion open-module defaults patch")
    patch_file.write_text("diff -uNrp " + hunks[0])
    return staged


def mock_config(fedora, arch, directory):
    # RPM Fusion calls the 32-bit configuration i386, but builds i686 RPMs.
    config_arch = "i386" if arch == "i686" else arch
    upstream = Path(f"/etc/mock/fedora+rpmfusion_nonfree-{fedora}-{config_arch}.cfg")
    if not upstream.is_file():
        raise ValueError(f"Missing {upstream}; install mock-rpmfusion-nonfree")
    config = directory / f"nvidia-f{fedora}-{arch}.cfg"
    config.write_text(
        f"include({str(upstream)!r})\n"
        # kmodtool is invoked while parsing nvidia-kmod.spec, even for -bs.
        + (
            "config_opts['chroot_additional_packages'] += ['kmodtool']\n"
            if arch == "x86_64"
            else ""
        )
    )
    return config


def build(manifest, work, sources, open_archive):
    # Unique results prevent Mock --chain's success markers from reusing stale RPMs.
    results = work / "results"
    results.mkdir(parents=True, exist_ok=True)
    destination = Path(
        tempfile.mkdtemp(
            prefix=f"f{manifest['fedora']}-{manifest['version']}-", dir=results
        )
    )
    (destination / "packages.json").write_text(json.dumps(manifest, indent=2) + "\n")
    configs = {
        arch: mock_config(manifest["fedora"], arch, destination)
        for arch in ("x86_64", "i686")
    }
    kmod_sources = stage_git_kmod(sources, destination, open_archive, manifest)
    srpms = {}
    for package in manifest["packages"]:
        name = package["name"]
        package_sources = kmod_sources if name == "nvidia-kmod" else sources / name
        result = destination / "srpms" / name
        result.mkdir(parents=True)
        run(
            "mock",
            "-r",
            configs["x86_64"],
            "--uniqueext",
            destination.name,
            "--buildsrpm",
            "--spec",
            package_sources / f"{name}.spec",
            "--sources",
            package_sources,
            "--resultdir",
            result,
        )
        candidates = list(result.glob("*.src.rpm"))
        if len(candidates) != 1:
            raise ValueError(f"Expected one SRPM in {result}, found {len(candidates)}")
        srpms[name] = candidates[0]
    # The order in packages.json puts kmodsrc before nvidia-kmod. Mock publishes
    # preceding builds in its local repository, satisfying the exact BuildRequires.
    for arch in ("x86_64", "i686"):
        run(
            "mock",
            "-r",
            configs[arch],
            "--arch",
            arch,
            "--target",
            arch,
            # There are no public RPM Fusion/Cisco i386 mirrors. This
            # repackaging build needs only Fedora's i686 Koji buildroot.
            *(
                [
                    "--disablerepo",
                    "rpmfusion-*",
                    "--disablerepo",
                    "fedora-cisco-openh264",
                ]
                if arch == "i686"
                else []
            ),
            "--chain",
            "--localrepo",
            destination / arch,
            *(srpms[p["name"]] for p in manifest["packages"] if arch in p["arches"]),
        )
    return publish(manifest, destination, open_archive)


def publish(manifest, destination, open_archive):
    """Validate and publish completed binary build results."""
    repo = destination / "repo"
    repo.mkdir()
    for arch in ("x86_64", "i686"):
        for rpm in sorted((destination / arch).rglob("*.rpm")):
            if (
                rpm.name.endswith((".src.rpm", ".nosrc.rpm"))
                or "-debuginfo-" in rpm.name
                or "-debugsource-" in rpm.name
            ):
                continue
            version = output("rpm", "-qp", "--qf", "%{VERSION}", rpm)
            if version != manifest["version"]:
                raise ValueError(f"Unexpected version in {rpm}: {version}")
            target = repo / rpm.name
            if target.exists() and checksum(target) != checksum(rpm):
                raise ValueError(f"Conflicting RPMs: {target} and {rpm}")
            shutil.copy2(rpm, target)
    # Fail closed if an architecture or part of the coupled driver set is absent.
    required = {
        ("akmod-nvidia", "x86_64"),
        ("nvidia-modprobe", "x86_64"),
        ("nvidia-persistenced", "x86_64"),
        ("nvidia-settings", "x86_64"),
        ("xorg-x11-drv-nvidia", "x86_64"),
        ("xorg-x11-drv-nvidia-kmodsrc", "x86_64"),
        ("xorg-x11-drv-nvidia-cuda", "x86_64"),
        *(
            (f"xorg-x11-drv-nvidia-{kind}", arch)
            for kind in ("libs", "cuda-libs")
            for arch in ("x86_64", "i686")
        ),
    }
    present = {
        tuple(output("rpm", "-qp", "--qf", "%{NAME} %{ARCH}", rpm).split())
        for rpm in repo.glob("*.rpm")
    }
    if missing := required - present:
        raise ValueError(f"Missing required RPMs: {sorted(missing)}")
    if checksum(open_archive) != manifest["open_kernel_modules"]["archive_sha512"]:
        raise ValueError("Full Git archive does not match build provenance")
    shutil.copy2(open_archive, repo / "open-gpu-kernel-modules.tar.gz")
    (repo / "open-kernel-build.json").write_text(json.dumps(manifest, indent=2) + "\n")
    run("createrepo_c", repo)
    with (destination / "SHA512SUMS").open("w") as stream:
        for rpm in sorted(repo.glob("*.rpm")):
            stream.write(f"{checksum(rpm)}  repo/{rpm.name}\n")
    print(f"\nRPM repository: {repo}\nLogs and SRPMs: {destination}")
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command", choices=("prepare", "build"), help="build also prepares sources"
    )
    parser.add_argument("--work-dir", type=Path, default=HERE / "work")
    parser.add_argument(
        "--open-repo",
        type=Path,
        default=Path.home() / "Code/open-gpu-kernel-modules",
        help="existing checkout used only as an object cache; never modified",
    )
    parser.add_argument(
        "--open-ref",
        default="main",
        help="upstream ref fetched each invocation; 'pinned' uses packages.json commit",
    )
    args = parser.parse_args()
    manifest = json.loads((HERE / "packages.json").read_text())
    tools = ["git"] + (
        ["mock", "rpm", "createrepo_c"] if args.command == "build" else []
    )
    for tool in tools:
        if not shutil.which(tool):
            parser.error(f"Missing {tool}; see README.md for builder prerequisites")
    work = args.work_dir.resolve()
    # Serialize prepare and build: cached checkouts and downloads are shared.
    import fcntl

    work.mkdir(parents=True, exist_ok=True)
    with (work / ".lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error(f"Another build is using {work}")
        ref = (
            manifest["open_kernel_modules"]["commit"]
            if args.open_ref == "pinned"
            else args.open_ref
        )
        archive = prepare_open_source(manifest, work, args.open_repo.resolve(), ref)
        sources = prepare(manifest, work)
        if args.command == "build":
            build(manifest, work, sources, archive)


if __name__ == "__main__":
    main()
