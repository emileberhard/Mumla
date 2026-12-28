import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
CODEX_LIMIT = 32 * 1024
DOCUMENTS = [ROOT / "AGENTS.md", ROOT / "README.md", *sorted((ROOT / "docs").rglob("*.md"))]


def anchors(document):
    headings = re.findall(r"^#+ (.+)$", document.read_text(), re.MULTILINE)
    return {re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-") for heading in headings}


def test_codex_reads_the_whole_agent_context():
    assert len((ROOT / "AGENTS.md").read_bytes()) <= CODEX_LIMIT


@pytest.mark.parametrize("document", DOCUMENTS, ids=lambda path: str(path.relative_to(ROOT)))
def test_relative_links_resolve(document):
    for path, anchor in re.findall(r"\]\((?!\w+:)([^)#\s]*)(?:#([^)\s]+))?\)", document.read_text()):
        target = (document.parent / path).resolve() if path else document
        assert target.exists(), path
        assert not anchor or anchor in anchors(target), f"{path}#{anchor}"


def test_documented_recipes_exist():
    justfile = (ROOT / "justfile").read_text()
    recipes = set(re.findall(r"^([a-z][a-z0-9-]*)(?=[ :])", justfile, re.MULTILINE))
    named = {name for document in DOCUMENTS for name in re.findall(r"`just ([a-z][a-z0-9-]*)(?=[ `])", document.read_text())}
    assert named <= recipes, named - recipes
