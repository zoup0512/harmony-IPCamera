"""Small helper: verified UI navigation on Harmony device via hdc + uitest."""
import json
import subprocess
import sys
import time

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

HDC = r"C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
TARGET = "192.168.110.123:43013"
TMP = "//data/local/tmp/layout.json"


def run(args):
    return subprocess.run([HDC, "-t", TARGET] + args, capture_output=True, text=True,
                          timeout=30).stdout


def dump(path=r"E:\workspace\_all\IPCamera\harmony-IPCamera\docs\ui\fullrun\_nav.json"):
    run(["shell", "uitest dumpLayout -p /data/local/tmp/layout.json"])
    run(["file", "recv", TMP, path])
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def nodes(d, out=None):
    if out is None:
        out = []
    a = d.get("attributes", {})
    out.append(a)
    for c in d.get("children", []):
        nodes(c, out)
    return out


def center(bounds):
    import re
    if isinstance(bounds, (list, tuple)):
        x1, y1, x2, y2 = bounds
    else:
        x1, y1, x2, y2 = [int(v) for v in re.findall(r"\d+", str(bounds))]
    return (x1 + x2) // 2, (y1 + y2) // 2


def find(d, text, exact=False):
    for a in nodes(d):
        t = a.get("text", "")
        if (t == text) if exact else (text in t):
            if a.get("bounds"):
                return a
    return None


def click_text(text, exact=False, tries=2):
    """Click a node containing text; returns True if clicked."""
    for _ in range(tries):
        d = dump()
        a = find(d, text, exact)
        if a:
            x, y = center(a["bounds"])
            run(["shell", "uitest uiInput click %d %d" % (x, y)])
            time.sleep(1.5)
            return True
        time.sleep(0.5)
    return False


def click(x, y):
    run(["shell", "uitest uiInput click %d %d" % (x, y)])
    time.sleep(1.5)


def back():
    run(["shell", "uitest uiInput keyEvent 2"])
    time.sleep(1.5)


def texts(d):
    return [(a.get("text", ""), a.get("bounds")) for a in nodes(d) if a.get("text")]


def shot(path):
    run(["shell", "snapshot_display -f /data/local/tmp/_shot.jpeg"])
    run(["file", "recv", "//data/local/tmp/_shot.jpeg", path])


def current_texts():
    return texts(dump())


if __name__ == "__main__":
    for t, b in current_texts():
        print(repr(t)[:44], b)
