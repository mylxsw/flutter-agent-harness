"""Build and verify the standalone harness release assets."""
import argparse
import gzip
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent
REPOSITORY = "https://github.com/mylxsw/flutter-agent-harness"
TARGETS = ("macos-arm64", "macos-x64", "linux-x64", "linux-arm64", "windows-x64")
INSTALLERS = ("install.sh", "install.ps1")


def asset_name(target):
    extension = "zip" if target.startswith("windows-") else "tar.gz"
    return f"harness-{target}.{extension}"


def executable_name(target):
    return "harness.exe" if target.startswith("windows-") else "harness"


def version(tag):
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?", tag):
        raise ValueError("Expected a tag like v0.5.0 or v0.5.0-rc.1.")
    return tag[1:]


def pack(binary, target, output):
    output.mkdir(parents=True, exist_ok=True)
    name = executable_name(target)
    asset = output / asset_name(target)
    if name.endswith(".exe"):
        with zipfile.ZipFile(asset, "w") as archive:
            archive.writestr(name, binary.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
    else:
        with asset.open("wb") as destination, gzip.GzipFile(
            fileobj=destination, filename="", mode="wb", mtime=0
        ) as compressed, tarfile.open(fileobj=compressed, mode="w") as archive:
            entry = tarfile.TarInfo(name)
            entry.size = binary.stat().st_size
            entry.mode = 0o755
            with binary.open("rb") as source:
                archive.addfile(entry, source)
    return asset


def build(target, tag, output):
    expected_version = version(tag)
    sdk = subprocess.run(
        ["dart", "--version"], cwd=ROOT, check=True, capture_output=True, text=True
    )
    if f'"{target.replace("-", "_")}"' not in sdk.stdout + sdk.stderr:
        raise ValueError(f"Expected a native Dart SDK for {target}.")

    with tempfile.TemporaryDirectory(prefix="harness-release-") as temporary:
        binary = Path(temporary) / executable_name(target)
        subprocess.run(
            ["dart", "compile", "exe", f"-DHARNESS_VERSION={expected_version}",
             "packages/harness_cli/bin/harness.dart", "-o", str(binary)],
            cwd=ROOT, check=True,
        )
        smoke = subprocess.run(
            [str(binary), "--version"], check=True, capture_output=True, text=True
        )
        if smoke.stdout.strip() != f"harness {expected_version}":
            raise ValueError("Compiled version differs from the tag.")
        asset = pack(binary, target, output)
        verify_archive(asset, target)
        print(asset)


def verify_archive(asset, target):
    expected = executable_name(target)
    if expected.endswith(".exe"):
        with zipfile.ZipFile(asset) as archive:
            if (archive.namelist() != [expected] or
                    not archive.getinfo(expected).file_size or archive.testzip() is not None):
                raise ValueError(f"Invalid archive: {asset.name}")
    else:
        with tarfile.open(asset, "r:gz") as archive:
            entries = archive.getmembers()
            if (len(entries) != 1 or entries[0].name != expected or
                    not entries[0].isfile() or not entries[0].size or
                    entries[0].mode != 0o755):
                raise ValueError(f"Invalid archive: {asset.name}")


def formula(tag, digests):
    lines = [
        "class Harness < Formula",
        '  desc "Terminal coding agent for Flutter Agent Harness"',
        f'  homepage "{REPOSITORY}"',
        f'  version "{version(tag)}"',
        '  license "MIT"',
    ]
    for os_name in ("macos", "linux"):
        lines.extend(["", f"  on_{os_name} do"])
        for arch, target_arch in (("arm", "arm64"), ("intel", "x64")):
            asset = asset_name(f"{os_name}-{target_arch}")
            lines.extend([
                f"    on_{arch} do",
                f'      url "{REPOSITORY}/releases/download/{tag}/{asset}"',
                f'      sha256 "{digests[asset]}"',
                "    end",
            ])
        lines.append("  end")
    lines.extend([
        "", "  def install", '    bin.install "harness"', "  end", "",
        "  test do", '    assert_equal "harness #{version}", shell_output("#{bin}/harness --version").strip',
        "  end", "end", "",
    ])
    return "\n".join(lines)


def release_files(tag, output):
    version(tag)
    for target in TARGETS:
        verify_archive(output / asset_name(target), target)
    digests = {}
    for name in sorted([*(asset_name(target) for target in TARGETS), *INSTALLERS]):
        with (output / name).open("rb") as asset:
            digest = hashlib.sha256()
            for chunk in iter(lambda: asset.read(1024 * 1024), b""):
                digest.update(chunk)
            digests[name] = digest.hexdigest()
    tap_formula = formula(tag, digests)
    digests["harness.rb"] = hashlib.sha256(tap_formula.encode("utf-8")).hexdigest()
    return {
        "SHA256SUMS": "".join(f"{value}  {name}\n" for name, value in sorted(digests.items())),
        "harness.rb": tap_formula,
    }


def prepare(tag, output):
    version(tag)
    for name in INSTALLERS:
        shutil.copyfile(ROOT / "tool" / name, output / name)
    for name, contents in release_files(tag, output).items():
        (output / name).write_bytes(contents.encode("utf-8"))


def verify(tag, output):
    for name, contents in release_files(tag, output).items():
        if (output / name).read_bytes() != contents.encode("utf-8"):
            raise ValueError(f"Verification failed for {name}.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("build", "prepare", "verify"))
    parser.add_argument("--tag", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--target", choices=TARGETS)
    args = parser.parse_args()
    if (args.command == "build") != (args.target is not None):
        parser.error("--target is required for build only")
    try:
        if args.command == "build":
            build(args.target, args.tag, args.output)
        elif args.command == "prepare":
            prepare(args.tag, args.output)
        else:
            verify(args.tag, args.output)
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
