"""Check or format Sig sources with the pinned tools in the quality shell."""

import argparse
import contextlib
import decimal
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TREES = ("apps", "benchmarks", "docs", "examples", "nix", "src", "tests", "tools")
SKIP = {"build", "node_modules", "__pycache__", "target"}
SUFFIX = {
    ".odin": "odin",
    ".lua": "lua",
    ".py": "python",
    ".nix": "nix",
    ".sh": "bash",
    ".md": "markdown",
    ".json": "json",
}
SPECIAL = {
    "README.md": "markdown",
    "THIRD_PARTY.md": "markdown",
    "AGENTS.md": "markdown",
    ".envrc": "bash",
    "justfile": "just",
    "flake.nix": "nix",
    "flake.lock": "json",
    ".prettierrc.json": "json",
    ".markdownlint.json": "json",
}
STYLE = (".editorconfig", ".stylua.toml", ".prettierrc.json", ".markdownlint.json", "ruff.toml")
LANGUAGES = (*SUFFIX.values(), "yaml", "just")


def sources():
    # Actionlint checks workflow YAML specifically. Keep other hidden trees
    # and non-workflow YAML outside its scope.
    workflows = Path(".github/workflows")
    if workflows.is_dir() and not workflows.parent.is_symlink() and not workflows.is_symlink():
        for path in sorted(workflows.iterdir()):
            if path.suffix in (".yaml", ".yml") and not path.is_symlink() and path.is_file():
                yield path, "yaml"
    for name, language in SPECIAL.items():
        path = Path(name)
        if path.is_file() and not path.is_symlink():
            yield path, language
    for tree in TREES:
        if Path(tree).is_symlink():
            continue
        for parent, dirs, names in os.walk(tree):
            dirs[:] = sorted(
                d
                for d in dirs
                if d not in SKIP
                and not d.startswith(".")
                and not d.endswith((".dSYM", ".sigproj", ".sigtemplate"))
            )
            for name in sorted(names):
                path = Path(parent, name)
                if path.suffix in SUFFIX and path.is_file() and not path.is_symlink():
                    yield path, SUFFIX[path.suffix]


def run(*args, text=None):
    result = subprocess.run(
        args,
        input=text,
        capture_output=True,
        text=True,
        timeout=90,
        env=dict(os.environ, RUFF_NO_CACHE="true", RAYON_NUM_THREADS="2", NO_COLOR="1"),
    )
    if result.returncode:
        # Keep format failures and compiler errors useful even on a large tree.
        lines = (result.stderr + result.stdout).splitlines()
        for line in lines[:30]:
            print(line.replace(str(Path.cwd()) + "/", "")[:300], file=sys.stderr)
        if len(lines) > 30:
            print(f"... {len(lines) - 30} more lines", file=sys.stderr)
        raise ValueError(f"{args[0]} failed ({result.returncode})")
    return result.stdout


def unique(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError(f"duplicate JSON field {name!r}")
        result[name] = value
    return result


def invalid_number(token):
    raise ValueError(f"invalid JSON number {token}")


def parse_json(data):
    return json.loads(
        data.decode("utf-8"),
        object_pairs_hook=unique,
        parse_constant=invalid_number,
        parse_float=decimal.Decimal,
    )


def lint(language, paths):
    if language == "odin":
        for package in sorted({p.parent for p in paths}):
            flags = ["-vet", "-thread-count:2"]
            if package.parts[0] in ("src", "tests"):
                flags.append("-no-entry-point")
            if package == Path("tests/files"):
                flags.append("-target:windows_amd64")
            if package.name == "audiounit" and sys.platform != "darwin":
                flags.append("-target:darwin_arm64")
            run("odin", "check", package, *flags)
        run(sys.executable, "tools/boundaries.py")
    elif language == "lua":
        run("luacheck", "--no-default-config", "--config", ".luacheckrc", "--codes", *paths)
    elif language == "python":
        run("ruff", "check", "--config", "ruff.toml", "--output-format", "concise", *paths)
    elif language == "nix":
        run("deadnix", "--fail", *paths)
        for path in paths:
            run("statix", "check", path)
    elif language == "bash":
        run("shellcheck", "-s", "bash", *paths)
    elif language == "markdown":
        run("markdownlint-cli2", *(f":{p}" for p in paths))
    elif language == "yaml":
        run("actionlint", *paths)
    elif language == "json":
        for path in paths:
            try:
                parse_json(path.read_bytes())
            except ValueError as error:
                raise ValueError(f"{path}: {error}") from error
    elif language == "just":
        # Parse without running recipes. Lint the literal Bash scripts that
        # just itself identified, independent of their indentation.
        recipes = json.loads(run("just", "--dump", "--dump-format", "json"))["recipes"]
        for name, recipe in recipes.items():
            body = recipe["body"]
            if recipe["shebang"] and body[0][0].endswith("bash"):
                if not all(len(line) == 1 and isinstance(line[0], str) for line in body):
                    raise ValueError(f"{name}: cannot lint a Bash script with just interpolation")
                script = "\n".join(line[0] for line in body) + "\n"
                run("shellcheck", "-s", "bash", "-", text=script)


def format_files(language, paths):
    if language == "odin":
        run("odinfmt", "-path:.", "-w")
    elif language == "lua":
        run("stylua", "--config-path", ".stylua.toml", "--verify", *paths)
    elif language == "python":
        run(
            "ruff",
            "check",
            "--config",
            "ruff.toml",
            "--fix-only",
            "--select",
            "I",
            *paths,
        )
        run("ruff", "format", "--config", "ruff.toml", *paths)
    elif language == "nix":
        run("nixfmt", "--verify", *paths)
    elif language == "bash":
        run("shfmt", "-ln", "bash", "-i", "2", "-w", *paths)
    elif language == "markdown":
        # Preserve deliberate prose wrapping, musical examples and code fences.
        run("markdownlint-cli2", "--fix", *(f":{p}" for p in paths))
    elif language in ("json", "yaml"):
        targets = [p for p in paths if p.name != "flake.lock"]
        run("prettier", "--config", ".prettierrc.json", "--write", *targets)
    elif language == "just":
        run("just", "--unstable", "--fmt")


def snapshot(stage, selected):
    # Include all language inputs for #load, dependency checks and package
    # resolution. No server, compiler or formatter traverses a live checkout.
    originals = {}
    for name in (*STYLE, ".luacheckrc"):
        if Path(name).is_symlink():
            raise ValueError(f"unexpected linked tool configuration {name}")
        shutil.copyfile(name, stage / name)
    for path, language in sources():
        target = stage / path
        target.parent.mkdir(parents=True, exist_ok=True)
        data = path.read_bytes()
        target.write_bytes(data)
        if language in selected:
            selected[language].append(path)
            originals[path] = data
    return originals


def formatting(selected, originals, fix):
    # odinfmt has no check mode. Compare the resulting bytes in the same
    # disposable tree for every formatter, including safe import sorting.
    for language, paths in selected.items():
        format_files(language, paths)
    changes = {}
    for path, before in originals.items():
        after = path.read_bytes()
        if before == after:
            continue
        if not after.strip() and before.strip():
            raise ValueError(f"formatter emptied {path}")
        if path.suffix == ".json" and parse_json(before) != parse_json(after):
            raise ValueError(f"formatter changed JSON values in {path}")
        changes[path] = after
    if not changes:
        print(f"Format clean · {len(originals)} files")
        return True
    for path in list(changes)[:16]:
        print(f"  {path}")
    if not fix:
        print(f"{len(changes)} files need formatting. Run the fix action to apply.")
        return False
    for path in changes:
        dst = ROOT / path
        if dst.resolve() != dst or dst.read_bytes() != originals[path]:
            raise ValueError(f"{path} changed during formatting; retry")
    for path, data in changes.items():
        dst = ROOT / path
        with tempfile.NamedTemporaryFile(dir=dst.parent, delete=False) as f:
            temp = Path(f.name)
            try:
                f.write(data)
                f.close()
                shutil.copymode(dst, temp)
                temp.replace(dst)
            finally:
                temp.unlink(missing_ok=True)
    print(f"Formatted {len(changes)} files")
    return True


def check(action, selected, originals):
    failures = []
    if action in ("lint", "check"):
        for language, paths in selected.items():
            try:
                lint(language, paths)
                print(f"Lint {language} · {len(paths)} files", flush=True)
            except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
                failures.append(f"{language}: {exc}")
    if action != "lint" and not formatting(selected, originals, action == "fix"):
        failures.append("formatting")
    if failures:
        raise SystemExit("Checks failed · " + " · ".join(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("lint", "fmt-check", "check", "fix"))
    parser.add_argument("languages", nargs="*", choices=LANGUAGES)
    args = parser.parse_args()
    os.chdir(ROOT)
    selected = {language: [] for language in args.languages or LANGUAGES}
    try:
        with tempfile.TemporaryDirectory(prefix="sig-quality-") as tmp:
            stage = Path(tmp).resolve()
            originals = snapshot(stage, selected)
            for language, paths in selected.items():
                if not paths:
                    raise ValueError(f"no {language} sources found")
            with contextlib.chdir(stage):
                check(args.action, selected, originals)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        raise SystemExit(f"Quality checks failed · {exc}") from None


if __name__ == "__main__":
    main()
