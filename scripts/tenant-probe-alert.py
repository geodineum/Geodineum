#!/usr/bin/python3 -I
"""The tenant probe's mail body: the attempts that were not refused, grouped by what got through, each with its sites.
   tenant-probe-alert.py <checks> <record path> <site ids...> -- <failed lines...>"""
import re
import sys


def body(checks, path, sites, failed):
    groups = {}
    for f in failed:
        site = next((s for s in sorted(sites, key=len, reverse=True) if f.startswith(s + " ") or f.startswith(s + ":")), "")
        what = f[len(site):].lstrip(" :") if site else f
        what = re.sub(r"\{[A-Za-z0-9_]+\}", "{another site}", what)[:160]
        what = re.sub(r"^-> ", "reaching ", what)
        groups.setdefault(what, []).append(site or "?")
    out = ["Every night each site tries to read or change every other site's data, and every attempt must be refused. "
           f"{len(failed)} of {checks} attempts were NOT refused, so one site may be able to reach another's data.",
           "", "What got through, and for which sites:"]
    for what, ss in sorted(groups.items(), key=lambda x: (-len(x[1]), x[0])):
        out += [f"- {what}", f"    {len(ss)} site{'s' if len(ss) != 1 else ''}: {', '.join(sorted(set(ss)))}"]
    out += ["", f"The full record: {path}. The daily report repeats this until the check passes."]
    return "\n".join(out)


if __name__ == "__main__":
    a = sys.argv[1:]
    cut = a.index("--")
    print(body(a[0], a[1], a[2:cut], a[cut + 1:]))
