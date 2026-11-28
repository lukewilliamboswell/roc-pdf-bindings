#!/usr/bin/env python3
"""Install the release artifacts on a clean machine and follow the guides.

    python3 scripts/fresh_install_check.py --tarball roc-pdf-0.1.0.tgz --wheel roc_pdf-0.1.0-py3-none-any.whl

In a new scratch directory outside the repository (`--work` to choose it):

- npm: an empty project (`"type": "module"`) runs `npm install <tarball>`
  and nothing else, then runs the first example of the guide's "A first
  document" and "Images, fonts and other resources" sections, read from the
  README inside the installed package, with `node <example>.ts`.
- Python: a new virtual environment runs `pip install <wheel>`, which
  fetches wasmtime from PyPI, then runs the same two sections of the guide,
  read from the installed distribution's metadata, with `python -I`.

The examples run with the scratch directory as their working directory and
with NODE_PATH and PYTHONPATH unset, so nothing resolves from this
repository. The only files copied in are the photograph and fonts the
images section asks the reader to supply (from corpus/). Each example must
exit 0 and write the PDF it names, and the two packages must write the
same bytes for each section. `--record` writes the result as JSON.
Needs Node 22.18 or later (TypeScript run directly) and npm.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from toolchain import Failure, log, main_guard, sha256_file  # noqa: E402

# The files the images section asks the reader to supply.
SUPPLIED = {
    "photo.jpg": "corpus/images/resources/drying-yard.jpg",
    "PublicSans-Regular.ttf": "corpus/coverage-blocks/resources/PublicSans-Regular.ttf",
    "PublicSans-Bold.ttf": "corpus/coverage-blocks/resources/PublicSans-Bold.ttf",
}

# The guide sections a new user follows, and the name each example is saved as.
SECTIONS = {"A first document": "first", "Images, fonts and other resources": "images"}


def section_example(markdown: str, heading: str, language: str) -> str:
    """The first ```<language> block of the `## <heading>` section."""
    match = re.search(rf"^## {re.escape(heading)}\n(.*?)(?=^## |\Z)", markdown, re.MULTILINE | re.DOTALL)
    if match is None:
        raise Failure(f"the guide has no section '{heading}'")
    block = re.search(rf"^```{language}\n(.*?)^```$", match.group(1), re.MULTILINE | re.DOTALL)
    if block is None:
        raise Failure(f"the guide's section '{heading}' has no ```{language} example")
    return block.group(1)


def clean_env() -> dict[str, str]:
    env = {key: value for key, value in os.environ.items() if key not in ("NODE_PATH", "PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV")}
    env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
    return env


def run(command: list[str], cwd: Path, capture: bool = False) -> str:
    log(f"{' '.join(command)}  (in {cwd})")
    shell = platform.system() == "Windows" and Path(command[0]).stem in ("npm", "npx")
    result = subprocess.run(command, cwd=cwd, env=clean_env(), text=True, capture_output=True, shell=shell)
    if result.returncode != 0:
        sys.stderr.write(result.stdout + result.stderr)
        raise Failure(f"{command[0]} exited {result.returncode}")
    return result.stdout if capture else ""


def check_pdf(path: Path) -> dict:
    if not path.exists():
        raise Failure(f"{path.name} was not written")
    data = path.read_bytes()
    if not data.startswith(b"%PDF-") or b"%%EOF" not in data[-64:]:
        raise Failure(f"{path.name} is not a complete PDF")
    log(f"{path.name}: {len(data)} bytes, sha256 {sha256_file(path)}")
    return {"file": path.name, "bytes": len(data), "sha256": sha256_file(path)}


def supply(directory: Path) -> None:
    for name, source in SUPPLIED.items():
        shutil.copyfile(ROOT / source, directory / name)


def node_command(node: str, cwd: Path) -> list[str]:
    """Node with TypeScript type stripping, which Node 22.18 and later do by default."""
    features = run([node, "-p", "process.features.typescript ?? ''"], cwd, capture=True).strip()
    if features in ("strip", "transform"):
        return [node]
    version = run([node, "--version"], cwd, capture=True).strip()
    major, minor = (int(part) for part in version.lstrip("v").split(".")[:2])
    if (major, minor) >= (22, 6):
        return [node, "--experimental-strip-types"]
    raise Failure(f"node {version} cannot run TypeScript; the guide needs Node 22.18 or later")


def check_npm(tarball: Path, work: Path, node: str, npm: str) -> dict:
    project = work / "npm-project"
    project.mkdir()
    (project / "package.json").write_text(json.dumps({"name": "fresh-check", "version": "1.0.0", "private": True, "type": "module"}), encoding="utf-8")
    run([npm, "install", "--no-audit", "--no-fund", str(tarball)], project)
    installed = project / "node_modules" / "roc-pdf"
    manifest = json.loads((installed / "package.json").read_text(encoding="utf-8"))
    others = sorted(path.name for path in (project / "node_modules").iterdir() if path.name not in ("roc-pdf", ".package-lock.json"))
    if others:
        raise Failure(f"npm install {tarball.name} installed more than the package: {others}")
    guide = (installed / "README.md").read_text(encoding="utf-8")
    supply(project)
    command = node_command(node, project)
    pdfs = []
    for heading, name in SECTIONS.items():
        (project / f"{name}.ts").write_text(section_example(guide, heading, "ts"), encoding="utf-8")
        run(command + [f"{name}.ts"], project)
        pdfs.append(check_pdf(project / f"{name}.pdf"))
    versions = json.loads(run([node, "--input-type=module", "-e", 'import { versions } from "roc-pdf"; console.log(JSON.stringify(versions()))'], project, capture=True))
    return {"package": f"{manifest['name']}@{manifest['version']}", "node": run([node, "--version"], project, capture=True).strip(), "versions": versions, "pdfs": pdfs}


def check_python(wheel: Path, work: Path, python: str) -> dict:
    environment = work / "venv"
    run([python, "-m", "venv", str(environment)], work)
    venv_python = environment / ("Scripts/python.exe" if platform.system() == "Windows" else "bin/python")
    run([str(venv_python), "-m", "pip", "install", "--quiet", str(wheel)], work)
    project = work / "python-project"
    project.mkdir()
    guide = run([str(venv_python), "-I", "-c", "import importlib.metadata as m; print(m.metadata('roc-pdf').get_payload(), end='')"], project, capture=True)
    supply(project)
    pdfs = []
    for heading, name in SECTIONS.items():
        (project / f"{name}.py").write_text(section_example(guide, heading, "python"), encoding="utf-8")
        run([str(venv_python), "-I", f"{name}.py"], project)
        pdfs.append(check_pdf(project / f"{name}.pdf"))
    report = json.loads(
        run(
            [str(venv_python), "-I", "-c", "import dataclasses, importlib.metadata, json, roc_pdf; print(json.dumps({'versions': dataclasses.asdict(roc_pdf.versions()), 'location': roc_pdf.__file__, 'wasmtime': importlib.metadata.version('wasmtime')}))"],
            project,
            capture=True,
        )
    )
    if Path(report["location"]).resolve().is_relative_to(ROOT):
        raise Failure(f"roc_pdf was imported from the repository ({report['location']})")
    version = run([str(venv_python), "-I", "-c", "import sys; print(sys.version.split()[0])"], project, capture=True).strip()
    return {"wheel": wheel.name, "python": version, "wasmtime": report["wasmtime"], "versions": report["versions"], "pdfs": pdfs}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tarball", type=Path, required=True, help="the npm package tarball")
    parser.add_argument("--wheel", type=Path, required=True, help="the Python wheel")
    parser.add_argument("--work", type=Path, help="an empty scratch directory outside the repository (default: a new temporary one)")
    parser.add_argument("--python", default=sys.executable, help="the interpreter to make the virtual environment with")
    parser.add_argument("--node", default=shutil.which("node") or "node")
    parser.add_argument("--npm", default=shutil.which("npm") or "npm")
    parser.add_argument("--record", type=Path, help="write the result as JSON")
    parser.add_argument("--keep", action="store_true", help="keep the scratch directory")
    args = parser.parse_args(argv)

    tarball, wheel = args.tarball.resolve(), args.wheel.resolve()
    for path in (tarball, wheel):
        if not path.is_file():
            raise Failure(f"{path} does not exist")
    work = (args.work or Path(tempfile.mkdtemp(prefix="roc-pdf-fresh-"))).resolve()
    work.mkdir(parents=True, exist_ok=True)
    if work.is_relative_to(ROOT):
        raise Failure(f"{work} is inside the repository; choose a scratch directory outside it")
    if any(work.iterdir()):
        raise Failure(f"{work} is not empty")
    try:
        result = {
            "tarball": {"file": tarball.name, "sha256": sha256_file(tarball)},
            "wheel": {"file": wheel.name, "sha256": sha256_file(wheel)},
            "platform": f"{platform.system()} {platform.machine()}",
            "npm": check_npm(tarball, work, args.node, args.npm),
            "python": check_python(wheel, work, args.python),
        }
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
    # The same document gives the same bytes from either package.
    for npm_pdf, python_pdf in zip(result["npm"]["pdfs"], result["python"]["pdfs"]):
        if npm_pdf["sha256"] != python_pdf["sha256"]:
            raise Failure(f"{npm_pdf['file']} differs between the npm and Python packages")
    text = json.dumps(result, indent=2)
    if args.record:
        args.record.write_text(text + "\n", encoding="utf-8")
    print(text)
    log("fresh install check passed: both guides' first-document and images steps rendered PDFs from the installed artifacts")
    return 0


if __name__ == "__main__":
    main_guard(main)
