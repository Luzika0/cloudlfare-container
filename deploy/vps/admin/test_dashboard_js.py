#!/usr/bin/env python3
"""Extract and syntax-check the inline dashboard JavaScript with Node.js."""
import pathlib
import subprocess
import tempfile
from html.parser import HTMLParser

ROOT = pathlib.Path(__file__).resolve().parent

class Scripts(HTMLParser):
    def __init__(self):
        super().__init__()
        self.inline = []
        self.capture = False
        self.current = []

    def handle_starttag(self, tag, attrs):
        if tag.lower() == "script":
            self.capture = not any(key.lower() == "src" for key, _ in attrs)
            self.current = []

    def handle_data(self, data):
        if self.capture:
            self.current.append(data)

    def handle_endtag(self, tag):
        if tag.lower() == "script" and self.capture:
            self.inline.append("".join(self.current))
            self.capture = False
            self.current = []

parser = Scripts()
parser.feed((ROOT / "index.html").read_text(encoding="utf-8"))
if not parser.inline:
    raise SystemExit("No inline dashboard script found")
with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
    handle.write("\n".join(parser.inline))
    filename = handle.name
try:
    subprocess.run(["node", "--check", filename], check=True)
    subprocess.run(["node", str(ROOT / "test_dashboard_behavior.cjs"), filename], check=True)
finally:
    pathlib.Path(filename).unlink(missing_ok=True)
print("VPS dashboard JavaScript syntax passed")
