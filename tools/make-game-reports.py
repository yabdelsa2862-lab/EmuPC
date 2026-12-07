#!/usr/bin/env python3
"""Writes docs/reports.json from the repository's "game-report" issues.

Each issue comes from .github/ISSUE_TEMPLATE/game-report.yml (EmuPC's "Report how
it runs" button fills it in). Reports are grouped by game name; the Games page and
the app show the counts per result, the devices and the newest EmuPC version.
Issues labelled "invalid" or "spam" are left out, so a maintainer can drop one.
Only the form's fields are kept: no account names, and notes are cut short.
"""
import json
import os
import re
import sys
import urllib.request
from collections import Counter, defaultdict
from datetime import datetime, timezone

REPO = os.environ.get("GITHUB_REPOSITORY", "yabdelsa2862-lab/EmuPC")
OUT = os.path.join(os.path.dirname(__file__), "..", "docs", "reports.json")
RESULTS = ["Plays well", "Plays, with problems", "Starts, but isn't playable", "Doesn't start"]
SKIP_LABELS = {"invalid", "spam", "duplicate"}


def fetch_issues():
    token = os.environ.get("GITHUB_TOKEN", "")
    issues, page = [], 1
    while page <= 50:
        url = f"https://api.github.com/repos/{REPO}/issues?labels=game-report&state=all&per_page=100&page={page}"
        req = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "emupc-reports"})
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        with urllib.request.urlopen(req, timeout=60) as r:
            batch = json.load(r)
        if not batch:
            break
        issues += [i for i in batch if "pull_request" not in i]
        page += 1
    return issues


def fields(body):
    """The issue form's sections: '### Label' then the value."""
    out, current = {}, None
    for line in (body or "").replace("\r\n", "\n").split("\n"):
        m = re.match(r"^###\s+(.+?)\s*$", line)
        if m:
            current = m.group(1).strip().lower()
            out[current] = []
        elif current is not None:
            out[current].append(line)
    return {k: "\n".join(v).strip() for k, v in out.items()}


def clean(text, limit):
    text = (text or "").strip()
    if text in ("_No response_", "None"):
        return ""
    text = re.sub(r"\s+", " ", text)
    return text[:limit]


def key(name):
    return re.sub(r"[^a-z0-9]+", " ", name.lower()).strip()


def main():
    issues = fetch_issues()
    games = defaultdict(lambda: {"names": Counter(), "results": Counter(), "devices": [], "stores": Counter(),
                                 "version": "", "versionKey": (), "issues": [], "notes": []})
    used = 0
    for issue in issues:
        labels = {l["name"].lower() for l in issue.get("labels", [])}
        if labels & SKIP_LABELS:
            continue
        f = fields(issue.get("body"))
        name = clean(f.get("game"), 80)
        result = clean(f.get("result"), 40)
        if not name or result not in RESULTS:
            continue
        g = games[key(name)]
        g["names"][name] += 1
        g["results"][result] += 1
        device = clean(f.get("device"), 60)
        if device and device not in g["devices"]:
            g["devices"].append(device)
        store = clean(f.get("store"), 30)
        if store:
            g["stores"][store] += 1
        version = clean(f.get("emupc version"), 20)
        vkey = tuple(int(p) for p in re.findall(r"\d+", version)[:4])
        if vkey and vkey > g["versionKey"]:
            g["versionKey"], g["version"] = vkey, version
        g["issues"].append({"number": issue["number"], "result": result, "created": issue["created_at"][:10]})
        note = clean(f.get("notes"), 200)
        if note:
            g["notes"].append({"number": issue["number"], "text": note})
        used += 1

    out = []
    for g in games.values():
        g["issues"].sort(key=lambda i: i["number"], reverse=True)
        g["notes"].sort(key=lambda n: n["number"], reverse=True)
        out.append({
            "game": g["names"].most_common(1)[0][0],
            "reports": sum(g["results"].values()),
            "results": {r: g["results"][r] for r in RESULTS if g["results"][r]},
            "devices": g["devices"][:8],
            "stores": [s for s, _ in g["stores"].most_common(3)],
            "latestVersion": g["version"],
            "issues": g["issues"][:5],
            "notes": g["notes"][:3],
        })
    out.sort(key=lambda g: (-g["reports"], g["game"].lower()))
    doc = {"updated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "reports": used, "games": out}
    # Keep the file unchanged when only the time would change (no empty commits).
    try:
        with open(OUT) as fh:
            old = json.load(fh)
        if {k: v for k, v in old.items() if k != "updated"} == {k: v for k, v in doc.items() if k != "updated"}:
            print("No change.")
            return
    except (OSError, ValueError):
        pass
    with open(OUT, "w") as fh:
        json.dump(doc, fh, indent=1, ensure_ascii=False)
        fh.write("\n")
    print(f"{used} reports, {len(out)} games")


if __name__ == "__main__":
    sys.exit(main())
