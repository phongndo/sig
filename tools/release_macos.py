"""Build and verify a relocatable ad hoc signed Apple Silicon release."""

import json
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

from bundle import bundle

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/macos-release"

# A new library in the closure must have its attribution reviewed before packaging.
NOTICES = {
    "brotli": ["LICENSE"],
    "bzip2": ["LICENSE"],
    "freetype": ["LICENSE.TXT", "docs/FTL.TXT"],
    "gettext": ["gettext-runtime/intl/COPYING.LIB", "gettext-runtime/intl/AUTHORS"],
    "glib": ["LICENSES/LGPL-2.1-or-later.txt"],
    "graphite2": ["COPYING", "LICENSE"],
    "harfbuzz": ["COPYING"],
    "inter": ["LICENSE.txt"],
    "libpng": ["LICENSE"],
    "lua5_4": ["src/lua.h"],
    "pcre2": ["LICENCE.md", "deps/sljit/LICENSE"],
    "plutosvg": ["LICENSE"],
    "plutovg": ["LICENSE", "source/FTL.TXT"],
    "sdl3": ["LICENSE.txt"],
    "sdl3-ttf": ["LICENSE.txt"],
    "zlib": ["LICENSE"],
}


def pinned_sources():
    # Include the Nix patches used for the two dynamically linked LGPL libraries.
    expr = """
    let
      pkgs = (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.aarch64-darwin;
      names = builtins.fromJSON ''%s'';
      metadata = pkgs.lib.genAttrs names (name: let p = pkgs.${name}; in {
        inherit (p) version;
        url = if p.src.url or "" == "" then builtins.head p.src.urls else p.src.url;
        outputs = map (output: toString p.${output}) p.outputs;
      });
    in pkgs.linkFarm "sig-macos-sources" ((pkgs.lib.genAttrs names (name: pkgs.${name}.src)) // {
      manifest = pkgs.writeText "manifest.json"
        (builtins.unsafeDiscardStringContext (builtins.toJSON metadata));
      nixpkgs-license = pkgs.path + "/COPYING";
      glib-nix = dirOf (builtins.head pkgs.glib.patches);
      gettext-nix = dirOf (builtins.head pkgs.gettext.patches);
      glib-patch = pkgs.lib.last pkgs.glib.patches;
    })
    """ % json.dumps(list(NOTICES))
    path = subprocess.check_output(
        ["nix", "build", "--impure", "--no-link", "--print-out-paths", "--expr", expr],
        cwd=ROOT,
        text=True,
    )
    return Path(path.strip())


def notices(resources, sources, packages):
    for file in ("LICENSE", "THIRD_PARTY.md", "docs/macos.md"):
        shutil.copyfile(ROOT / file, resources / Path(file).name)
    shutil.copyfile(sources / "inter/Inter.ttc", resources / "Inter.ttc")
    licenses = resources / "licenses"
    licenses.mkdir()
    rev = json.loads((ROOT / "flake.lock").read_text())["nodes"]["nixpkgs"]["locked"]["rev"]
    links = [f"Build recipes: https://github.com/NixOS/nixpkgs/tree/{rev}", ""]
    for name, files in NOTICES.items():
        meta = packages[name]
        url = meta["url"]
        for mirror, host in {
            "gnome": "download.gnome.org",
            "gnu": "ftp.gnu.org/gnu",
            "savannah": "download.savannah.gnu.org/releases",
            "sourceforge": "downloads.sourceforge.net/project",
        }.items():
            url = url.replace(f"mirror://{mirror}/", f"https://{host}/")
        links.append(f"{name} {meta['version']}  {url}")
        src = sources / name
        target = licenses / name
        target.mkdir()
        if src.is_dir():
            for file in files:
                shutil.copyfile(src / file, target / Path(file).name)
        else:
            with tarfile.open(src, "r|*") as archive:
                for member in archive:
                    file = member.name.partition("/")[2]
                    if file in files and member.isfile():
                        data = archive.extractfile(member).read()
                        if file == "src/lua.h":
                            data = (
                                data[data.rindex(b"* Copyright (C)") :].split(b"\n**********")[0]
                                + b"\n"
                            )
                            file = "LICENSE"
                        (target / Path(file).name).write_bytes(data)
        if len(list(target.iterdir())) != len(files):
            raise ValueError(f"Missing upstream notices in {name}")
    (licenses / "sources.txt").write_text("\n".join(links) + "\n")


def relocate(contents, packages):
    owners = {path: name for name, p in packages.items() for path in p["outputs"]}
    frameworks = contents / "Frameworks"
    frameworks.mkdir()
    binaries = contents / "MacOS"
    pending = list(binaries.iterdir())
    copied = {}
    while pending:
        path = pending.pop()
        is_lib = path.parent == frameworks
        changes = ["-id", f"@loader_path/{path.name}"] if is_lib else []
        deps = subprocess.check_output(["/usr/bin/otool", "-L", path], text=True)
        for line in deps.splitlines()[1:]:
            dep = line.strip().split(" (")[0]
            if dep.startswith(("/usr/lib/", "/System/Library/")):
                continue
            source = Path(dep)
            if source == copied.get(path.name):  # LC_ID_DYLIB
                continue
            if source.name == "libiconv.2.dylib":
                # Use Apple's system iconv with its own conversion tables.
                changes.extend(["-change", dep, "/usr/lib/libiconv.2.dylib"])
                continue
            if str(source.parent.parent) not in owners or source.suffix != ".dylib":
                raise ValueError(f"Unexpected dependency of {path.name}: {dep}")
            target = frameworks / source.name
            if target.name not in copied:
                copied[target.name] = source
                shutil.copyfile(source, target)
                target.chmod(0o755)
                pending.append(target)
            elif copied[target.name] != source:
                raise ValueError(f"Conflicting libraries named {target.name}")
            prefix = "@loader_path/" if is_lib else "@loader_path/../Frameworks/"
            changes.extend(["-change", dep, prefix + target.name])
        subprocess.run(["/usr/bin/install_name_tool", *changes, path], check=True)
        if is_lib:
            # These compiled-in fallback directories are separate from dyld load commands.
            # Preserve C string offsets and reject all unrecognized references in postflight.
            origin = copied[path.name].parent.parent
            if owners[str(origin)] in {"lua5_4", "gettext", "glib"}:
                prefix = bytes(origin)
                pattern = re.escape(prefix) + rb"/(?:share/locale|share/lua|lib(?=/lua|\0))[^\0]*"
                data = re.sub(
                    pattern,
                    lambda m, old=prefix: m[0].replace(old, b"/usr").ljust(len(m[0]), b"\0"),
                    path.read_bytes(),
                )
                path.write_bytes(data)
    for item in [*frameworks.iterdir(), binaries / "sig", contents.parent]:
        subprocess.run(
            ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", item], check=True
        )


def archive(folder, name):
    dest = folder.parent / f"{name}.zip"
    subprocess.run(
        [
            "/usr/bin/ditto",
            "-c",
            "-k",
            "--norsrc",
            "--noextattr",
            "--noacl",
            "--keepParent",
            folder,
            dest,
        ],
        check=True,
    )
    return dest


def release(work):
    for app, name in (("cli", "sig"), ("desktop", "sig-editor")):
        subprocess.run(
            [
                "odin",
                "build",
                f"apps/{app}",
                "-o:speed",
                "-source-code-locations:filename",
                f"-out:{work / name}",
            ],
            cwd=ROOT,
            check=True,
        )
    app = work / "Sig.app"
    version = bundle(work / "sig-editor", app)
    name = f"Sig-{version}-macos-arm64"
    sources = pinned_sources()
    packages = json.loads((sources / "manifest").read_text())
    notices(app / "Contents/Resources", sources, packages)
    relocate(app / "Contents", packages)
    binary = archive(app, name)

    source_dir = work / f"{name}-sources"
    source_dir.mkdir()
    for lib in ("glib", "gettext"):
        src = (sources / lib).resolve()
        shutil.copyfile(src, source_dir / src.name.split("-", 1)[1])
        shutil.copytree(sources / (lib + "-nix"), source_dir / (lib + "-nix"))
    patch = (sources / "glib-patch").resolve()
    shutil.copyfile(patch, source_dir / patch.name.split("-", 1)[1])
    for file in (
        "flake.lock",
        "LICENSE",
        "docs/macos.md",
        "tools/bundle.py",
        "tools/release_macos.py",
    ):
        shutil.copyfile(ROOT / file, source_dir / Path(file).name)
    shutil.copyfile(sources / "nixpkgs-license", source_dir / "NIXPKGS-LICENSE")
    source = archive(source_dir, source_dir.name)
    subprocess.run([sys.executable, ROOT / "tests/macos_release.py", binary, source], check=True)
    for artifact in (binary, source):
        print(artifact.replace(OUT / artifact.name))


if __name__ == "__main__":
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        sys.exit("Build on an Apple Silicon Mac with the pinned development shell.")
    OUT.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=OUT) as scratch:
        release(Path(scratch))
