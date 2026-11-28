"""The installed package: its public names, versions, exceptions, the bundled
module, and the README examples, which must run and type-check under
`mypy --strict`."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

import pytest
from helpers import MODULE, ROOT, sha256

import roc_pdf as pdf
from roc_pdf import _generated

README = ROOT / "python" / "README.md"


def test_public_names() -> None:
    assert len(pdf.__all__) == len(set(pdf.__all__))
    handwritten = set(pdf.__all__) - set(_generated.__all__)
    assert not handwritten & set(_generated.__all__)
    assert all(hasattr(pdf, name) for name in pdf.__all__)


def test_the_generated_module_is_the_committed_one() -> None:
    installed = Path(_generated.__file__).read_bytes()
    assert installed == (ROOT / "python" / "src" / "roc_pdf" / "_generated.py").read_bytes()


def test_versions() -> None:
    pins = json.loads((ROOT / "pins.json").read_text(encoding="utf-8"))
    versions = pdf.versions()
    assert versions.roc_pdf == pins["roc_pdf"]["version"]
    assert versions.roc == pins["roc"]["nightly"]
    assert versions.abi == pdf.ABI_VERSION == 4
    assert versions.package == json.loads((ROOT / "npm" / "package.json").read_text(encoding="utf-8"))["version"]
    bundled = Path(pdf.__file__).with_name("roc_pdf.wasm").read_bytes()
    assert versions.module_sha256 == sha256(bundled) == sha256(MODULE.read_bytes())


def test_exceptions() -> None:
    for kind in (pdf.PdfDiagnosticsError, pdf.PdfLimitError, pdf.PdfInternalError):
        assert issubclass(kind, pdf.PdfError) and issubclass(kind, Exception)
    with pytest.raises(pdf.PdfDiagnosticsError) as raised:
        pdf.render_json('{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[],"extra":1}}')
    error = raised.value
    assert error.error == "invalid_request" and error.truncated is False and error.trap is None
    (diagnostic,) = error.diagnostics
    assert isinstance(diagnostic, pdf.Diagnostic)
    assert (diagnostic.code, diagnostic.feature, diagnostic.path) == ("invalid_request", "wire.unknown_field", "/document/extra")
    assert str(error).startswith("invalid_request: ") and "(wire.unknown_field) at /document/extra" in str(error)


def readme_examples() -> list[str]:
    return re.findall(r"```python\n(.*?)```", README.read_text(encoding="utf-8"), re.DOTALL)


# The files the README's examples read, by name, from the repository root;
# the same as npm/test/readme.mjs's EXAMPLE_FILES.
EXAMPLE_FILES = {
    "photo.jpg": "corpus/images/resources/drying-yard.jpg",
    "PublicSans-Regular.ttf": "corpus/coverage-blocks/resources/PublicSans-Regular.ttf",
    "PublicSans-Bold.ttf": "corpus/coverage-blocks/resources/PublicSans-Bold.ttf",
    "invoice.xml": "corpus/invoice-with-data/resources/invoice.xml",
}


def test_readme_examples_run(tmp_path: Path) -> None:
    """Each example runs as a script beside the files the examples read.
    Every PDF it writes must be a PDF, and an example that names a `.pdf`
    file must write a new one."""
    examples = readme_examples()
    assert examples
    work = tmp_path / "work"
    work.mkdir()
    for name, path in EXAMPLE_FILES.items():
        (work / name).write_bytes((ROOT / path).read_bytes())
    for index, code in enumerate(examples):
        script = tmp_path / f"example_{index}.py"
        script.write_text(code, encoding="utf-8")
        before = set(work.glob("*.pdf"))
        result = subprocess.run([sys.executable, str(script)], cwd=work, capture_output=True, text=True)
        assert result.returncode == 0, f"README example {index}:\n{code}\n{result.stderr}"
        written = set(work.glob("*.pdf")) - before
        assert all(path.read_bytes().startswith(b"%PDF-") for path in written), f"README example {index} wrote a file that is not a PDF"
        assert written or '.pdf"' not in code, f"README example {index} names a PDF but wrote none:\n{code}"


def mypy(path: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-m", "mypy", "--strict", "--no-incremental", "--python-version", "3.11", str(path)],
        capture_output=True,
        text=True,
    )


def test_readme_examples_type_check(tmp_path: Path) -> None:
    for index, code in enumerate(readme_examples()):
        script = tmp_path / f"example_{index}.py"
        script.write_text(code, encoding="utf-8")
        result = mypy(script)
        assert result.returncode == 0, f"README example {index}:\n{code}\n{result.stdout}"


def test_the_type_checker_sees_the_wire_types(tmp_path: Path) -> None:
    """A wrong field type, a wrong literal and an unknown render option are
    type errors, so the generated annotations reach callers."""
    script = tmp_path / "wrong.py"
    script.write_text(
        "import roc_pdf as pdf\n"
        'pdf.heading(level="1", text="h")\n'
        'pdf.Column(align="middle", width="content")\n'
        'pdf.render(pdf.Document(language="en", title="t", contents=[]), profle="archive")\n',
        encoding="utf-8",
    )
    output = mypy(script).stdout
    assert 'Argument "level" to "heading" has incompatible type "str"; expected "int"' in output
    assert 'Argument "align" to "Column" has incompatible type' in output
    assert '"profle"' in output
