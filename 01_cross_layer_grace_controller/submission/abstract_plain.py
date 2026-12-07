"""Print the abstract of paper/main.tex as plain text for the Wiley form, with its word count."""
import re
from pathlib import Path

tex = (Path(__file__).resolve().parent.parent / "paper" / "main.tex").read_text()
m = re.search(r"\\abstract\[Abstract\]\{%\n(.*?)\}\n\n\\keywords", tex, re.S)
a = m.group(1)
a = re.sub(r"\\emph\{([^}]*)\}", r"\1", a)
a = a.replace("\\,", " ").replace("\\%", "%").replace("~", " ").replace("--", " to ")
a = re.sub(r"-\n", "- ", a)          # "three-\nto fourfold" keeps its hyphen
a = re.sub(r"\s+", " ", a).strip()
assert "\\" not in a and "{" not in a, a
print(a)
print(f"\n[{len(a.split())} words]")
