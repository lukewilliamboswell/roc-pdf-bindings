#!/usr/bin/env python3
"""Run the repository's tests.

    python3 scripts/test.py                    # every suite
    python3 scripts/test.py --suite roc        # one suite (repeatable)
    python3 scripts/test.py --update-hashes    # with the native suite: rewrite expected.sha256

Suites:

- roc:    `roc test` on the glue spec and the shim app, `roc check` on every
          Roc entry point, and `regenerate.py --check`.
- native: build native/main.roc, render every corpus document directly
          through the `Pdf` facade, and compare with corpus/*/expected.sha256.
- node:   render the corpus, the acceptance cases (corpus/acceptances.json),
          the rejection cases and the limit cases (corpus/limits.json)
          through the raw module ABI from Node (scripts/raw_render.mjs),
          then the raw ABI test (scripts/raw_abi.mjs): protocol violations,
          trap kinds, and 1,000 renders of one instance.
- python: the same corpus, acceptance, rejection and limit cases from Python with
          wasmtime (scripts/raw_render.py), using this interpreter, validating
          every diagnostics response against the generated JSON Schema, then
          the raw ABI test (scripts/raw_abi.py).
- schema: validates the generated JSON Schema with the off-the-shelf
          `jsonschema` package, then checks that it accepts every corpus
          request and agrees with the decoder on the rejection cases (see
          SCHEMA_VERDICTS).
- coverage: every tag of every wire union, and every optional field, in
          the generated JSON Schema appears in a corpus document, acceptance
          case or rejection case, and each limit has an exhausting case and an
          override in corpus/limits.json (scripts/wire_coverage.py).
- fuzz:   the short deterministic run of both fuzz targets through the raw
          module from Python (fuzz/fuzz.py), after rendering every corpus
          document on one instance with nothing live after each reset.
- pypkg:  the Python package: builds the wheel around `--module` with
          python/build_wheel.py (or takes `--wheel`), checks its files,
          installs it into a scratch directory and runs python/tests
          (pytest) against it with this interpreter: the corpus, rejection
          and limit cases, instances, threads, the compilation cache, the
          wrapper's validation, and `mypy --strict` on the package and the
          README examples. Needs pins.json's `python_tools`.
- host:   the raw ABI test from Node and Python on the safety-checked
          build (`--debug-dir`, default build/debug/, written by
          `scripts/build.py --debug-host`), whose rp_reset traps on a live
          allocation, and on its probe app (a Roc crash, dbg, expect).
- npm:    builds the npm package (npm/scripts/build.mjs) around `--module`,
          type-checks its README examples and type tests under strict
          (npm/test/types.mjs), runs the README examples on Node
          (npm/test/examples.mjs), checks the `npm pack` file list and renders
          through an installed tarball (npm/test/pack.mjs), then runs
          npm/test/suite.mjs (the corpus, acceptance, rejection and limit
          cases through the package, its own validation, and instance reuse
          and replacement) on each `--npm-runtime`: node, deno, bun and
          chrome (headless, through npm/test/browser.mjs). Without
          `--npm-runtime` it runs node and every other runtime it finds, and
          names those it skips. Runs `npm ci` in npm/ when node_modules is
          missing or older than package-lock.json.

The node, python, npm and fuzz suites test `--module` (default
dist/roc_pdf.wasm), which scripts/build.py produces; no suite builds a
module. The python, schema, fuzz and host suites need `wasmtime` and
`jsonschema` (pins.json) in this interpreter.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import wire_coverage
import regenerate
from toolchain import PINS, ROOT, Failure, check_roc_clean, log, main_guard, roc, run, sha256_file, tool

SUITES = ["roc", "native", "node", "python", "schema", "coverage", "fuzz", "host", "npm", "pypkg"]
NPM_RUNTIMES = ["node", "deno", "bun", "chrome"]
NPM = ROOT / "npm"
# Renders of one instance in the raw ABI reuse test.
ABI_RENDERS = 1000
CORPUS = ROOT / "corpus"
SCHEMA = ROOT / "schema" / "roc-pdf.schema.json"

# What the JSON Schema says about a rejection case, by the decoder's
# `wire.*` feature: "rejects" (the schema expresses the rule), "accepts" (the
# rule needs the module: resources, package diagnostics), or "unchecked" (the
# input is not JSON a validator can see, or the verdict depends on more than
# the rule). A feature outside `wire.*` is a package diagnostic: "accepts". A
# case can override its feature's verdict with a "schema" key. A new `wire.*`
# feature must be added here.
SCHEMA_VERDICTS = {
    "wire.unknown_field": "rejects",
    "wire.wrong_type": "rejects",
    "wire.missing_field": "rejects",
    "wire.unknown_tag": "rejects",
    "wire.number_out_of_range": "rejects",
    "wire.unreferenced_resource": "accepts",
    "wire.missing_resource": "accepts",
    # Checked by ToDocument.roc against the resource table and options.fonts,
    # or a count the schema does not express.
    "wire.duplicate_resource": "accepts",
    "wire.unknown_face": "accepts",
    "wire.duplicate_font_name": "accepts",
    "wire.font_policy": "accepts",
    "wire.keep_with_next_contents": "accepts",
    # The module accepts one schema version; the schema types `schema` as U32.
    "wire.unsupported_schema": "unchecked",
    "wire.invalid_json": "unchecked",
    # The schema does not bound nesting; the parser stops before the decoder.
    "wire.max_json_depth": "unchecked",
    # Python's json module keeps the last duplicate silently.
    "wire.duplicate_key": "unchecked",
}

# `roc test` on an app also runs the expects of every module it imports.
ROC_TESTS = ["glue/BindingsGlue.roc", "shim/app/main.roc"]
ROC_CHECKS = ["shim/app/main.roc", "shim/probe/main.roc", "native/main.roc", "shim/platform/main.roc", "shim/platform/schema-root.roc"]


def rejection_cases() -> list[dict]:
    return json.loads((CORPUS / "rejections.json").read_text(encoding="utf-8"))


def request_bytes(case: dict) -> bytes:
    """A case's request: `request` as UTF-8 text, or `request_base64` for
    bytes that are not UTF-8 text."""
    if "request_base64" in case:
        return base64.b64decode(case["request_base64"])
    return case["request"].encode("utf-8")


def corpus_entries() -> list[Path]:
    return sorted(path.parent for path in CORPUS.glob("*/request.json"))


def expected_hash(entry: Path) -> str:
    return (entry / "expected.sha256").read_text(encoding="utf-8").split()[0]


def entry_resources(entry: Path) -> dict[str, str]:
    """A corpus entry's resource table: every file in its resources/, by name."""
    resources_dir = entry / "resources"
    return {path.name: str(path) for path in sorted(resources_dir.iterdir())} if resources_dir.is_dir() else {}


def entry_limits(entry: Path) -> dict[str, int]:
    """The rp_render limits a corpus entry renders under: its limits.json, or
    every default."""
    path = entry / "limits.json"
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


def suite_roc() -> None:
    roc_path = roc()
    for module in ROC_TESTS:
        result = run([roc_path, "test", module], capture=True)
        if not re.search(r"All \(\d+\) tests passed", result.stdout):
            raise Failure(f"roc test {module} did not pass every test")
    for module in ROC_CHECKS:
        check_roc_clean(run([roc_path, "check", module], capture=True).stdout, f"roc check {module}")
    regenerate.main(["--check"])


def suite_native(update: bool) -> None:
    roc_path = roc()
    binary = ROOT / "build" / "native-render"
    binary.parent.mkdir(parents=True, exist_ok=True)
    result = run([roc_path, "build", "--opt=speed", f"--output={binary}", "native/main.roc"], capture=True)
    check_roc_clean(result.stdout, "roc build native/main.roc")
    with tempfile.TemporaryDirectory(prefix="roc-pdf-native-") as temp:
        run([str(binary), temp])
        for entry in corpus_entries():
            pdf = Path(temp) / f"{entry.name}.pdf"
            if not pdf.exists():
                raise Failure(f"native/main.roc does not render corpus entry {entry.name}")
            digest = sha256_file(pdf)
            if update:
                (entry / "expected.sha256").write_text(f"{digest}\n", encoding="utf-8")
                log(f"native {entry.name}: wrote {digest}")
            elif digest != expected_hash(entry):
                raise Failure(f"native {entry.name}: sha256 {digest}, expected {expected_hash(entry)}")
            else:
                log(f"native {entry.name}: {pdf.stat().st_size} bytes, sha256 {digest}")


# Exit codes of the raw harnesses: a PDF, diagnostics, a memory-cap trap, any
# other trap.
PDF, DIAGNOSTICS, CAP_TRAP, OTHER_TRAP = 0, 3, 4, 5


def raw_render(
    command: list[str],
    module: Path,
    request: Path,
    output: Path,
    resources: dict[str, str],
    limits: dict[str, int] | None = None,
) -> int:
    """Render through a raw harness. A resource value is a file path or
    `zeros:N`. Returns PDF, DIAGNOSTICS, CAP_TRAP or OTHER_TRAP."""
    limit_args = [arg for name, value in (limits or {}).items() for arg in ("--limit", f"{name}={value}")]
    args = command + [str(module), str(request), str(output)] + limit_args + [f"{name}={source}" for name, source in resources.items()]
    result = subprocess.run(args, cwd=ROOT, text=True, capture_output=True)
    sys.stderr.write(result.stderr)
    if result.returncode not in (PDF, DIAGNOSTICS, CAP_TRAP, OTHER_TRAP):
        raise Failure(f"{' '.join(command)} failed on {request.name} with exit code {result.returncode}")
    return result.returncode


def limit_request(spec: dict) -> bytes:
    """The request JSON of a limit case: the skeleton, optionally followed by
    whitespace; a corpus entry's request; or a minimal document whose title
    is a generated value."""
    if spec["base"] == "corpus":
        return (CORPUS / spec["entry"] / "request.json").read_bytes()
    if spec["base"] == "skeleton":
        return (CORPUS / "skeleton" / "request.json").read_bytes() + b" " * spec.get("trailing_spaces", 0)
    title = spec["title"]
    if "nested_arrays" in title:
        value = "[" * title["nested_arrays"] + "]" * title["nested_arrays"]
    else:
        value = "[" + ",".join(["0"] * title["zeros"]) + "]"
    return ('{"schema":1,"options":{},"document":{"language":"en","title":' + value + ',"contents":[]}}').encode()


def suite_limits(name: str, command: list[str], module: Path, out_dir: Path, responses=None) -> None:
    """Each case of corpus/limits.json: one exhausts a limit's default, one
    succeeds past it with an override, and one exhausts a lower override."""
    for index, case in enumerate(json.loads((CORPUS / "limits.json").read_text(encoding="utf-8"))):
        request = out_dir / f"limit-{index}.json"
        request.write_bytes(limit_request(case["request"]))
        spec = case.get("resources", {"count": 0})
        resources = {f"r{number}": f"zeros:{spec['bytes_each']}" for number in range(spec["count"])}
        output = out_dir / f"limit-{index}.out"
        status = raw_render(command, module, request, output, resources, case.get("limits"))
        expected = case["expect"]
        if expected == "trap":
            if status != CAP_TRAP:
                raise Failure(f"{name} limit '{case['name']}': exit {status}, expected a memory-cap trap")
        elif expected == "skeleton" or (isinstance(expected, dict) and "pdf" in expected):
            entry = CORPUS / (expected["pdf"] if isinstance(expected, dict) else "skeleton")
            if status != PDF or sha256_file(output) != expected_hash(entry):
                raise Failure(f"{name} limit '{case['name']}': exit {status}, expected the {entry.name} PDF")
        else:
            if status != DIAGNOSTICS:
                raise Failure(f"{name} limit '{case['name']}': exit {status}, expected diagnostics")
            response = json.loads(output.read_text(encoding="utf-8"))
            if responses is not None:
                errors = schema_errors(responses, response)
                if errors:
                    raise Failure(f"{name} limit '{case['name']}': the response does not match the schema: {errors[0]}")
            first = response["diagnostics"][0]
            # The path is compared only where the case gives one.
            actual = (response["error"], first.get("feature"), first.get("path") if "path" in expected else None)
            wanted = (expected["error"], expected["feature"], expected.get("path"))
            if actual != wanted:
                raise Failure(f"{name} limit '{case['name']}': got {actual}, expected {wanted}")
        log(f"{name} limit '{case['name']}'")
        request.unlink()


def schema_validators():
    """The request validator (the schema root) and the response validator,
    from scripts/wire_schema.py."""
    import wire_schema

    schema = wire_schema.load()
    return wire_schema.request_validator(schema), wire_schema.response_validator(schema)


def schema_errors(validator, document) -> list[str]:
    return [f"{'/' + '/'.join(map(str, error.absolute_path))}: {error.message}" for error in validator.iter_errors(document)]


def with_unknown_key(document):
    """Yields (JSON Pointer, copy of `document` with one extra key in the object at that pointer)."""
    pointers = []

    def walk(node, pointer):
        if isinstance(node, dict):
            pointers.append(pointer)
            for key, child in node.items():
                walk(child, f"{pointer}/{key}")
        elif isinstance(node, list):
            for index, child in enumerate(node):
                walk(child, f"{pointer}/{index}")

    walk(document, "")
    for pointer in pointers:
        mutated = json.loads(json.dumps(document))
        target = mutated
        for part in pointer.split("/")[1:]:
            target = target[int(part)] if isinstance(target, list) else target[part]
        target["__unknown__"] = 1
        yield pointer, mutated


def suite_schema() -> None:
    check_package("jsonschema")
    requests, _ = schema_validators()
    for entry in corpus_entries():
        errors = schema_errors(requests, json.loads((entry / "request.json").read_text(encoding="utf-8")))
        if errors:
            raise Failure(f"schema rejects corpus request {entry.name}: {errors[0]}")
        # Every object is closed: an extra key anywhere must be rejected.
        objects = 0
        for pointer, mutated in with_unknown_key(json.loads((entry / "request.json").read_text(encoding="utf-8"))):
            if not schema_errors(requests, mutated):
                raise Failure(f"schema accepts corpus request {entry.name} with an unknown key at {pointer or '/'}")
            objects += 1
        log(f"schema {entry.name}: valid; an unknown key is rejected in each of its {objects} objects")

    for case in json.loads((CORPUS / "acceptances.json").read_text(encoding="utf-8")):
        errors = schema_errors(requests, json.loads(case["request"]))
        if errors:
            raise Failure(f"schema rejects acceptance '{case['name']}': {errors[0]}")
        log(f"schema acceptance '{case['name']}': valid")

    for case in rejection_cases():
        feature = case["feature"]
        if "schema" in case:
            verdict = case["schema"]
        elif feature.startswith("wire."):
            if feature not in SCHEMA_VERDICTS:
                raise Failure(f"rejection '{case['name']}': add {feature} to SCHEMA_VERDICTS in scripts/test.py")
            verdict = SCHEMA_VERDICTS[feature]
        else:
            verdict = "accepts"
        if verdict == "unchecked":
            log(f"schema rejection '{case['name']}': {feature} is not checked by the schema")
            continue
        errors = schema_errors(requests, json.loads(request_bytes(case)))
        if verdict == "rejects" and not errors:
            raise Failure(f"schema accepts rejection '{case['name']}' ({feature})")
        if verdict == "accepts" and errors:
            raise Failure(f"schema rejects '{case['name']}', which only the module rejects ({feature}): {errors[0]}")
        log(f"schema rejection '{case['name']}': {verdict}" + (f" ({errors[0]})" if errors else ""))


def suite_runtime(name: str, command: list[str], module: Path, responses=None) -> None:
    if not module.exists():
        raise Failure(f"{module} does not exist; run scripts/build.py first")
    with tempfile.TemporaryDirectory(prefix=f"roc-pdf-{name}-") as temp:
        out_dir = Path(temp)
        for entry in corpus_entries():
            output = out_dir / f"{entry.name}.pdf"
            status = raw_render(command, module, entry / "request.json", output, entry_resources(entry), entry_limits(entry))
            if status != PDF:
                raise Failure(f"{name} {entry.name}: rejected: {output.read_text(encoding='utf-8')}")
            digest = sha256_file(output)
            if digest != expected_hash(entry):
                raise Failure(f"{name} {entry.name}: sha256 {digest}, expected {expected_hash(entry)}")
            log(f"{name} {entry.name}: sha256 {digest} matches native")

        # Acceptance cases are requests written differently from a corpus
        # entry's (the skeleton's unless `pdf` names another) that must
        # render exactly that entry's PDF.
        for index, case in enumerate(json.loads((CORPUS / "acceptances.json").read_text(encoding="utf-8"))):
            request = out_dir / f"acceptance-{index}.json"
            request.write_text(case["request"], encoding="utf-8")
            output = out_dir / f"acceptance-{index}.pdf"
            status = raw_render(command, module, request, output, {})
            entry = case.get("pdf", "skeleton")
            if status != PDF or sha256_file(output) != expected_hash(CORPUS / entry):
                detail = output.read_text(encoding="utf-8") if status == DIAGNOSTICS else f"exit {status}"
                raise Failure(f"{name} acceptance '{case['name']}': expected the {entry} PDF, got {detail}")
            log(f"{name} acceptance '{case['name']}'")

        for index, case in enumerate(rejection_cases()):
            request = out_dir / f"rejection-{index}.json"
            request.write_bytes(request_bytes(case))
            resources = {}
            for resource_name, encoded in case.get("resources", {}).items():
                path = out_dir / f"rejection-{index}-{resource_name}"
                path.write_bytes(base64.b64decode(encoded))
                resources[resource_name] = str(path)
            output = out_dir / f"rejection-{index}.out"
            if raw_render(command, module, request, output, resources) != DIAGNOSTICS:
                raise Failure(f"{name} rejection '{case['name']}': rendered a PDF")
            response = json.loads(output.read_text(encoding="utf-8"))
            if responses is not None:
                errors = schema_errors(responses, response)
                if errors:
                    raise Failure(f"{name} rejection '{case['name']}': the response does not match the schema: {errors[0]}")
            first = response["diagnostics"][0]
            # A case without "path" asserts there is none; "offset" is
            # compared where the case gives one.
            actual = (response["error"], first.get("feature"), first.get("path"), first.get("offset") if "offset" in case else None)
            expected = (case["error"], case["feature"], case.get("path"), case.get("offset"))
            if actual != expected:
                raise Failure(f"{name} rejection '{case['name']}': got {actual}, expected {expected}")
            log(f"{name} rejection '{case['name']}': {case['feature']}")

        suite_limits(name, command, module, out_dir, responses)


def suite_abi(name: str, command: list[str], module: Path, renders: int, probe: Path | None = None) -> None:
    """The raw ABI test (scripts/raw_abi.*): render, diagnostics, every
    protocol violation and trap kind, and `renders` renders of one instance
    with nothing live after each rp_reset and linear memory settled."""
    for path in [module] + ([probe] if probe else []):
        if not path.exists():
            raise Failure(f"{path} does not exist; run scripts/build.py" + (" --debug-host" if probe else "") + " first")
    args = command + ["--module", str(module), "--skeleton", str(CORPUS / "skeleton"), "--renders", str(renders)]
    if probe:
        args += ["--probe", str(probe)]
    summary = json.loads([line for line in run(args, capture=True).stdout.splitlines() if line.startswith("{")][-1])
    if summary["renders"] != renders or summary["live_after_every_reset"] != 0:
        raise Failure(f"{name} abi: reuse summary {summary}")
    log(f"{name} abi {module.relative_to(ROOT) if module.is_relative_to(ROOT) else module}: {json.dumps(summary)}")


def npm_runtimes_found(node: str) -> list[str]:
    """node, and each other npm runtime this machine has."""
    found = ["node"]
    for runtime in ("deno", "bun"):
        if os.environ.get(runtime.upper()) or shutil.which(runtime):
            found.append(runtime)
        else:
            log(f"npm: skipping {runtime}: not on PATH (set {runtime.upper()} or pass --npm-runtime {runtime})")
    chrome = subprocess.run([node, "test/browser.mjs", "--find-chrome"], cwd=NPM, text=True, capture_output=True)
    if chrome.returncode == 0:
        found.append("chrome")
    else:
        log(f"npm: skipping chrome: {chrome.stderr.strip()}")
    return found


def suite_npm(module: Path, runtimes: list[str] | None) -> None:
    if not module.exists():
        raise Failure(f"{module} does not exist; run scripts/build.py first")
    node = tool("NODE", "node")
    npm = tool("NPM", "npm")
    installed = NPM / "node_modules" / ".package-lock.json"
    if not installed.exists() or installed.stat().st_mtime < (NPM / "package-lock.json").stat().st_mtime:
        run([npm, "ci", "--ignore-scripts", "--no-audit", "--no-fund"], cwd=NPM)
    run([node, "scripts/build.mjs", "--module", str(module)], cwd=NPM)
    run([node, "test/types.mjs"], cwd=NPM)
    run([node, "test/examples.mjs"], cwd=NPM)
    run([node, "test/pack.mjs"], cwd=NPM)
    commands = {
        "node": lambda: [node, "test/node.mjs"],
        "deno": lambda: [tool("DENO", "deno"), "run", "--allow-read", "test/node.mjs"],
        "bun": lambda: [tool("BUN", "bun"), "test/node.mjs"],
        "chrome": lambda: [node, "test/browser.mjs"],
    }
    selected = runtimes or npm_runtimes_found(node)
    for runtime in selected:
        run(commands[runtime](), cwd=NPM)
    log(f"npm: passed on {', '.join(selected)}")


def version_tuple(text: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r"\d+", text)[:3])


def check_package(name: str) -> None:
    """Fails unless the Python package `name` is installed in the range pins.json gives."""
    from importlib.metadata import PackageNotFoundError, version

    try:
        installed = version(name)
    except PackageNotFoundError as error:
        raise Failure(f"this suite needs {name} ({PINS[name]}) in {sys.executable}: {error}")
    bounds = dict(re.findall(r"(>=|<)([\d.]+)", PINS[name]))
    if not (version_tuple(bounds[">="]) <= version_tuple(installed) < version_tuple(bounds["<"])):
        raise Failure(f"{name} {installed} is outside the pinned range {PINS[name]}")


def check_tool(name: str) -> None:
    """Fails unless the Python tool `name` is installed at the exact version
    pins.json's `python_tools` gives."""
    from importlib.metadata import PackageNotFoundError, version

    pinned = PINS["python_tools"][name].removeprefix("==")
    try:
        installed = version(name)
    except PackageNotFoundError as error:
        raise Failure(f"this suite needs {name}=={pinned} in {sys.executable}: {error}")
    if installed != pinned:
        raise Failure(f"{name} {installed} is installed; pins.json pins {pinned}")


def suite_pypkg(module: Path, wheel: Path | None) -> None:
    """Builds (or takes) the wheel, checks its files, installs it into a
    scratch directory and runs python/tests against the installed copy."""
    check_package("wasmtime")
    for name in PINS["python_tools"]:
        check_tool(name)
    sys.path.insert(0, str(ROOT / "python"))
    import build_wheel

    if not module.exists():
        raise Failure(f"{module} does not exist; run scripts/build.py first")
    if wheel is None:
        wheel = build_wheel.build(module, ROOT / "build" / "python" / "dist")
    else:
        names = build_wheel.check_wheel(wheel, module)
        log(f"{wheel.name}: {wheel.stat().st_size} bytes, {len(names)} files")
    with tempfile.TemporaryDirectory(prefix="roc-pdf-pypkg-") as temp:
        site = Path(temp) / "site"
        run([sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--no-deps", "--no-index", "--target", str(site), str(wheel)])
        env = dict(os.environ, PYTHONPATH=str(site), ROC_PDF_TEST_MODULE=str(module))
        env.pop("ROC_PDF_COMPILATION_CACHE", None)
        for args in (
            [sys.executable, "-m", "mypy", "--strict", "--no-incremental", "--python-version", "3.11", "-p", "roc_pdf"],
            [sys.executable, "-m", "pytest", "python/tests", "-q", "-rs"],
        ):
            log(" ".join(args))
            if subprocess.run(args, cwd=ROOT, env=env).returncode != 0:
                raise Failure(f"pypkg: {' '.join(args[2:4])} failed against {wheel.name}")
    log(f"pypkg: {wheel.name} passed on Python {sys.version.split()[0]}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--suite", action="append", choices=SUITES, help="run only this suite (repeatable)")
    parser.add_argument("--module", type=Path, default=ROOT / "dist" / "roc_pdf.wasm", help="module for the node, python and npm suites")
    parser.add_argument("--npm-runtime", action="append", choices=NPM_RUNTIMES, help="npm suite: run on this runtime (repeatable; default: node and every other one found)")
    parser.add_argument("--debug-dir", type=Path, default=ROOT / "build" / "debug", help="host suite: where build.py --debug-host wrote its modules")
    parser.add_argument("--renders", type=int, default=ABI_RENDERS, help="renders of one instance in the reuse test")
    parser.add_argument("--update-hashes", action="store_true", help="native suite: rewrite corpus/*/expected.sha256")
    parser.add_argument("--wheel", type=Path, help="pypkg suite: test this wheel instead of building one around --module")
    args = parser.parse_args(argv)
    suites = args.suite or SUITES
    module = args.module.resolve()

    for suite in suites:
        log(f"suite {suite}")
        if suite == "roc":
            suite_roc()
        elif suite == "native":
            suite_native(args.update_hashes)
        elif suite == "node":
            node = tool("NODE", "node")
            suite_runtime("node", [node, "scripts/raw_render.mjs"], module)
            suite_abi("node", [node, "scripts/raw_abi.mjs"], module, args.renders)
        elif suite == "python":
            check_package("wasmtime")
            check_package("jsonschema")
            _, responses = schema_validators()
            suite_runtime("python", [sys.executable, "scripts/raw_render.py"], module, responses)
            suite_abi("python", [sys.executable, "scripts/raw_abi.py"], module, args.renders)
        elif suite == "pypkg":
            suite_pypkg(module, args.wheel.resolve() if args.wheel else None)
        elif suite == "host":
            check_package("wasmtime")
            debug_module = args.debug_dir.resolve() / "roc_pdf.wasm"
            probe = args.debug_dir.resolve() / "probe.wasm"
            suite_abi("node", [tool("NODE", "node"), "scripts/raw_abi.mjs"], debug_module, args.renders, probe)
            suite_abi("python", [sys.executable, "scripts/raw_abi.py"], debug_module, args.renders, probe)
        elif suite == "schema":
            suite_schema()
        elif suite == "coverage":
            wire_coverage.check()
        elif suite == "fuzz":
            check_package("wasmtime")
            check_package("jsonschema")
            if not module.exists():
                raise Failure(f"{module} does not exist; run scripts/build.py first")
            run([sys.executable, "fuzz/fuzz.py", "--ci", "--module", str(module)])
        elif suite == "npm":
            suite_npm(module, args.npm_runtime)
    log(f"passed: {', '.join(suites)}")
    return 0


if __name__ == "__main__":
    main_guard(main)
