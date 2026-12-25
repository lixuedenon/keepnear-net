# p2p/licences.py
"""The licence texts of every library in keepnear-p2p (argument: the target it
is built for; none: Windows)."""
import json, pathlib, subprocess, sys

sys.stdout.reconfigure(encoding="utf-8")
m = json.loads(subprocess.run(
    ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", sys.argv[1] if len(sys.argv) > 1 else "x86_64-pc-windows-msvc"],
    cwd=pathlib.Path(__file__).parent, capture_output=True, check=True).stdout)
print("keepnear-p2p is built from these libraries:\n")
seen = {}
for p in sorted(m["packages"], key=lambda p: p["name"]):
    if p["name"] == "keepnear-p2p":
        continue
    print(f"{p['name']} {p['version']} - {p['license'] or 'see its files'} - {p['repository'] or ''}")
    for f in sorted(pathlib.Path(p["manifest_path"]).parent.iterdir()):
        if f.is_file() and f.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE")):
            seen.setdefault(f.read_text(encoding="utf-8", errors="replace").strip(), []).append(p["name"])
for text, names in seen.items():
    print("\n" + "=" * 70 + "\n" + ", ".join(names) + "\n\n" + text)
