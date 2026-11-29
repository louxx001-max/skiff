"""Builds Sources/blocklist.json (WebKit content rules) from Peter Lowe's ad-server list
plus the domain rules in EasyPrivacy (analytics and tracking)."""
import json, re, sys, urllib.request

def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 (skiff blocklist builder)"})
    return urllib.request.urlopen(req, timeout=30).read().decode()

EASYPRIVACY = "https://easylist.to/easylist/easyprivacy.txt"
LIST = "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=nohtml&showintro=0&mimetype=plaintext"
EXTRA = """doubleclick.net googlesyndication.com googleadservices.com adservice.google.com
amazon-adsystem.com taboola.com outbrain.com criteo.com criteo.net adnxs.com popads.net
popcash.net propellerads.com exoclick.com adsterra.com onclickads.net mgid.com revcontent.com
adform.net pubmatic.com rubiconproject.com openx.net moatads.com scorecardresearch.com""".split()
# Common ad containers hidden on every page so blocked ads don't leave empty boxes.
HIDE = ", ".join([
    "ins.adsbygoogle", ".adsbygoogle", "[id^='google_ads_iframe']", "[id^='div-gpt-ad']",
    "[data-ad-slot]", "amp-ad", "amp-embed[type='taboola']", ".trc_related_container", ".OUTBRAIN",
])

hosts = set(EXTRA)
try:
    text = fetch(LIST)
    hosts |= {h.strip().lower() for h in text.splitlines() if re.fullmatch(r"[a-z0-9.-]+", h.strip().lower())}
except Exception as e:
    print("warning: list download failed, using built-in domains only:", e, file=sys.stderr)

# EasyPrivacy: only plain "||domain^" and "||domain^$third-party" lines; path and
# cosmetic rules need a full ABP engine.
third_party = set()
try:
    text = fetch(EASYPRIVACY)
    for line in text.splitlines():
        m = re.fullmatch(r"\|\|([a-z0-9.-]+\.[a-z]{2,})\^(\$third-party)?", line.strip())
        if m:
            (third_party if m.group(2) else hosts).add(m.group(1))
except Exception as e:
    print("warning: EasyPrivacy download failed:", e, file=sys.stderr)
third_party -= hosts

def rule(host, extra=None):
    trigger = {"url-filter": r"^[^:]+://+([^:/]+\.)?" + host.replace(".", r"\.") + "[:/]"}
    trigger.update(extra or {})
    return {"trigger": trigger, "action": {"type": "block"}}

rules = [rule(h) for h in sorted(hosts)]
rules += [rule(h, {"load-type": ["third-party"]}) for h in sorted(third_party)]
rules.append({"trigger": {"url-filter": ".*"}, "action": {"type": "css-display-none", "selector": HIDE}})
json.dump(rules, open(sys.argv[1], "w"))
print(f"{len(hosts)} blocked domains, {len(third_party)} blocked as third-party")
