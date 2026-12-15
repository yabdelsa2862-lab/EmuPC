#!/usr/bin/env python3
"""Write docs/source.json, the AltStore / SideStore source for EmuPC.

It lists every published (not draft, not pre-release) GitHub release from 2.0.2 on
that has an .ipa, newest first. Run by .github/workflows/altstore-source.yml whenever
a release is published or edited; run by hand with GITHUB_TOKEN set (or gh logged in).
"""
import json, os, re, subprocess, sys, urllib.request

REPO = "yabdelsa2862-lab/EmuPC"
SITE = "https://yabdelsa2862-lab.github.io/EmuPC"
BUNDLE = "io.github.emupc.EmuPC"
FIRST = (2, 0, 2)  # older releases used other bundle IDs and setups
TINT = "#AF52DE"
OUT = os.path.join(os.path.dirname(__file__), "..", "docs", "source.json")


def releases():
    token = os.environ.get("GITHUB_TOKEN")
    if not token:
        try:
            token = subprocess.run(["gh", "auth", "token"], capture_output=True, text=True).stdout.strip()
        except FileNotFoundError:
            token = ""
    req = urllib.request.Request(f"https://api.github.com/repos/{REPO}/releases?per_page=100",
                                 headers={"Accept": "application/vnd.github+json",
                                          **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req) as r:
        return json.load(r)


def plain(md):
    """Release notes as plain text: AltStore shows the description as is."""
    md = re.sub(r"\*\*(.+?)\*\*", r"\1", md or "")
    md = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", md)
    md = re.sub(r"`([^`]+)`", r"\1", md)
    md = re.sub(r"^#+\s*", "", md, flags=re.M)
    md = re.sub(r"^- ", "• ", md, flags=re.M)
    return md.strip()


NEWS_SHOTS = ["home-touch.jpg", "store-touch.jpg", "game-sheet.jpg", "auto-controller.jpg", "ets2-drive.jpg", "home.jpg"]


def highlights(md, n=3):
    """The bold lead-ins of the release's bullet points, e.g. "Balatro and other LÖVE games"."""
    bold = re.findall(r"^\s*[-*]\s*\*\*(.+?)\*\*", md or "", flags=re.M)
    if bold:
        return " · ".join(plain(b).rstrip(":.") for b in bold[:n])
    first = next((l for l in plain(md).splitlines() if l.strip() and not l.startswith("EmuPC")), "")
    return first[:180]


def news_items(rels):
    items = []
    picked = [r for r in rels if not r["draft"] and "-" not in r["tag_name"]
              and version_tuple(r["tag_name"]) >= FIRST]
    picked.sort(key=lambda r: r["published_at"], reverse=True)
    for i, r in enumerate(picked[:5]):
        ver = r["tag_name"].lstrip("v")
        beta = r["prerelease"]
        item = {
            "title": f"EmuPC {ver} beta: help test" if beta else f"EmuPC {ver} is out",
            "identifier": f"release-{r['tag_name']}",
            "caption": (("Beta, install the IPA from GitHub over your current EmuPC. " if beta else "")
                        + highlights(r.get("body")))[:240],
            "date": r["published_at"][:10],
            "tintColor": "#FF9F0A" if beta else TINT,
            "imageURL": f"{SITE}/screenshots/{NEWS_SHOTS[i % len(NEWS_SHOTS)]}{SHOTS_V}",
            "url": r["html_url"],
            "notify": False,
        }
        if not beta:
            item["appID"] = BUNDLE
        items.append(item)
    items.append({
        "title": "New to EmuPC? Start here",
        "identifier": "start-here",
        "caption": "Install, turn on JIT, sign in to your stores and play. The setup guide walks you through it.",
        "date": "2026-11-30",
        "tintColor": TINT,
        "imageURL": f"{SITE}/screenshots/library.jpg{SHOTS_V}",
        "url": f"{SITE}/setup.html",
        "notify": False,
    })
    return items


def version_tuple(tag):
    nums = re.findall(r"\d+", tag.split("-")[0])
    return tuple(int(n) for n in nums[:3]) + (0,) * (3 - len(nums[:3]))


ALL = releases()
versions = []
for rel in ALL:
    if rel["draft"] or rel["prerelease"]:
        continue
    tag = rel["tag_name"]
    if "-" in tag or version_tuple(tag) < FIRST:
        continue
    ipa = next((a for a in rel["assets"] if a["name"].lower().endswith(".ipa")), None)
    if not ipa:
        continue
    v = {
        "version": tag.lstrip("v"),
        "date": rel["published_at"],
        "localizedDescription": plain(rel["body"]),
        "downloadURL": ipa["browser_download_url"],
        "size": ipa["size"],
        "minOSVersion": "17.0",
    }
    if (ipa.get("digest") or "").startswith("sha256:"):
        v["sha256"] = ipa["digest"][7:]
    versions.append(v)

versions.sort(key=lambda v: version_tuple(v["version"]), reverse=True)
if not versions:
    sys.exit("No release from 2.0.2 on with an .ipa; source.json left as it was.")

shots = ["home-touch.jpg", "library.jpg", "store-touch.jpg", "game-sheet.jpg", "auto-controller.jpg", "ets2-drive.jpg", "home.jpg"]
SHOTS_V = "?v=7"  # bump when a screenshot changes: AltStore caches images by URL
source = {
    "name": "EmuPC",
    "identifier": "io.github.emupc.source",
    "subtitle": "Windows PC games on iPhone and iPad.",
    "description": "The official EmuPC source. Add it once and AltStore or SideStore keeps EmuPC up to date.",
    "iconURL": f"{SITE}/assets/icon.png",
    "headerURL": f"{SITE}/assets/banner.png",
    "website": SITE + "/",
    "tintColor": TINT,
    "featuredApps": [BUNDLE],
    "apps": [{
        "name": "EmuPC",
        "bundleIdentifier": BUNDLE,
        "developerName": "EmuPC",
        "subtitle": "Play the Windows games you own.",
        "localizedDescription": (
            "EmuPC runs real Windows games on iPhone and iPad. Sign in to Steam, GOG, Epic, EA or "
            "itch.io, download a game you own, and play it with a controller, touch, or keyboard and mouse.\n\n"
            "• All your stores in one library, with a will-it-run estimate for every game\n"
            "• Steam achievements, DLC, Workshop, Cloud saves, friends and invites\n"
            "• Auto-fit: games closed by iOS for memory come back lighter\n"
            "• One-tap touch controls built from each game's own key bindings\n"
            "• Instant replay, a second phone as trackpad, play on a TV\n\n"
            "EmuPC needs JIT (StikDebug or the built-in helper). It is free and open source (GPL-3.0), "
            "built on Madeira by Will Faust, FEX-Emu, Wine and DXMT."),
        "iconURL": f"{SITE}/assets/icon.png",
        "tintColor": TINT,
        "category": "games",
        "screenshots": [f"{SITE}/screenshots/{s}{SHOTS_V}" for s in shots],
        "versions": versions,
        "appPermissions": {
            "entitlements": [
                "com.apple.developer.kernel.extended-virtual-addressing",
                "com.apple.developer.kernel.increased-debugging-memory-limit",
                "com.apple.developer.kernel.increased-memory-limit",
                "com.apple.security.application-groups",
                "get-task-allow",
            ],
            "privacy": {
                "NSBluetoothAlwaysUsageDescription": "EmuPC uses Bluetooth to connect to wireless game controllers such as the Steam Controller.",
                "NSLocalNetworkUsageDescription": "EmuPC uses the local network to pair with this device for JIT, to download Steam games from a PC on this network, and to let other phones on your Wi-Fi join as controllers.",
                "NSMicrophoneUsageDescription": "EmuPC passes your microphone to games that use it, for voice chat. It is only used while a game is listening.",
                "NSPhotoLibraryAddUsageDescription": "EmuPC saves your instant replay clips to Photos.",
                "NSAppleMusicUsageDescription": "EmuPC shows the song playing in Apple Music in the guide, so you can control your music without leaving your game.",
            },
        },
    }],
    "news": news_items(ALL),
}

with open(OUT, "w") as f:
    json.dump(source, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(f"Wrote {os.path.normpath(OUT)} with {len(versions)} version(s): {', '.join(v['version'] for v in versions)}")
