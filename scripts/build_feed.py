#!/usr/bin/env python3
"""
Builds a curated, balanced pool of long-form articles for Morning Substack Feed
(designed for KOReader on Kindle + optional static web preview on GitHub Pages).

Uses only Python standard library so GitHub Actions runs cleanly with zero installs.
"""
from __future__ import annotations

import datetime as dt
import email.utils
import gzip
import html
import json
import math
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
SOURCES_PATH = ROOT / "sources.json"
OUT_DIR = ROOT / "docs"
FEED_JSON_PATH = OUT_DIR / "feed.json"
INDEX_HTML_PATH = OUT_DIR / "index.html"

NOW = dt.datetime.now(dt.timezone.utc)


def clean_text(raw: str | None, max_len: int = 240) -> str:
    if not raw:
        return ""
    text = html.unescape(raw)
    text = re.sub(r"<script[^>]*>.*?</script>", " ", text, flags=re.S | re.I)
    text = re.sub(r"<style[^>]*>.*?</style>", " ", text, flags=re.S | re.I)
    text = re.sub(r"<[^>]+>", " ", text)
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > max_len:
        cut = text[:max_len].rsplit(" ", 1)[0]
        return cut.rstrip(".,;:") + "…"
    return text


def parse_date(raw: str | None) -> dt.datetime | None:
    if not raw:
        return None
    s = raw.strip()
    try:
        iso = s.replace("Z", "+00:00")
        d = dt.datetime.fromisoformat(iso)
        if d.tzinfo is None:
            d = d.replace(tzinfo=dt.timezone.utc)
        return d.astimezone(dt.timezone.utc)
    except Exception:
        pass
    try:
        d = email.utils.parsedate_to_datetime(s)
        if d.tzinfo is None:
            d = d.replace(tzinfo=dt.timezone.utc)
        return d.astimezone(dt.timezone.utc)
    except Exception:
        return None


_HOST_SEMS: dict[str, threading.Semaphore] = {}
_HOST_LOCK = threading.Lock()


def _host_semaphore(url: str) -> threading.Semaphore:
    host = urllib.parse.urlparse(url).netloc.lower()
    if host.endswith("substack.com"):
        key, limit = "substack.com", 2
    elif host == "hn.algolia.com":
        key, limit = "hn.algolia.com", 2
    else:
        key, limit = host, 4
    with _HOST_LOCK:
        sem = _HOST_SEMS.get(key)
        if sem is None:
            sem = threading.Semaphore(limit)
            _HOST_SEMS[key] = sem
        return sem


def http_get(url: str, ua: str, timeout: int = 8) -> bytes:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": ua,
            "Accept": "application/json, application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.8",
            "Accept-Encoding": "gzip",
            "Accept-Language": "es-MX,es;q=0.9,en;q=0.8",
        },
    )
    with _host_semaphore(url):
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            if resp.headers.get("Content-Encoding", "").lower() == "gzip":
                return gzip.decompress(raw)
            return raw


def domain_of(url: str) -> str:
    try:
        host = urllib.parse.urlparse(url).netloc.lower()
        return host[4:] if host.startswith("www.") else host
    except Exception:
        return ""


def is_blocked(url: str, blocked: set[str]) -> bool:
    dom = domain_of(url)
    if not dom:
        return True
    for b in blocked:
        if dom == b or dom.endswith("." + b):
            return True
    return False


def estimate_reading_min(wordcount: int | None) -> int:
    if not wordcount or wordcount <= 0:
        return 7
    return max(2, round(wordcount / 220))


def freshness_label(age_hours: float) -> str:
    if age_hours < 24:
        return "Hoy"
    days = int(age_hours // 24)
    if days == 1:
        return "1d"
    if days < 14:
        return f"{days}d"
    if days < 60:
        weeks = max(2, days // 7)
        return f"{weeks}sem"
    months = max(2, days // 30)
    return f"{months}mes"


def fetch_substack(src: dict[str, Any], settings: dict[str, Any]) -> list[dict[str, Any]]:
    base = src["base_url"].rstrip("/")
    ua = settings["user_agent"]
    min_words = int(settings.get("min_wordcount_substack", 350))
    max_age_days = int(settings.get("max_age_days", 45))
    items: list[dict[str, Any]] = []

    # Fetch recent posts first, then a small top slice so we get both fresh + popular
    endpoints = [
        f"{base}/api/v1/archive?sort=new&limit=8",
        f"{base}/api/v1/archive?sort=top&limit=6",
    ]
    seen_slugs: set[str] = set()
    for ep in endpoints:
        try:
            data = json.loads(http_get(ep, ua).decode("utf-8", errors="replace"))
        except urllib.error.HTTPError as e:
            print(f"[warn] substack {src['id']} HTTP {e.code}", file=sys.stderr)
            break
        except Exception as e:
            print(f"[warn] substack {src['id']} err: {e}", file=sys.stderr)
            break

        posts = data.get("posts", data) if isinstance(data, dict) else data
        if not isinstance(posts, list):
            continue

        for p in posts:
            slug = str(p.get("slug") or "")
            if not slug or slug in seen_slugs:
                continue
            seen_slugs.add(slug)

            # Skip paywalled posts
            audience = str(p.get("audience") or "everyone").lower()
            if audience not in ("everyone", "free", ""):
                continue

            # Skip podcasts/video-only threads without substantial text
            ptype = str(p.get("type") or "newsletter").lower()
            if ptype in ("thread", "podcast", "video"):
                continue

            wordcount = p.get("wordcount")
            if isinstance(wordcount, (int, float)) and wordcount < min_words:
                continue

            pub_date = parse_date(p.get("post_date"))
            if not pub_date:
                continue
            age_hours = max(0.0, (NOW - pub_date).total_seconds() / 3600.0)
            if age_hours > max_age_days * 24:
                continue

            url = str(p.get("canonical_url") or f"{base}/p/{slug}")
            title = clean_text(p.get("title"), 140)
            if not title:
                continue
            summary = clean_text(p.get("subtitle") or p.get("description") or p.get("truncated_body_text"), 240)
            likes = int(p.get("reaction_count") or 0)
            comments = int(p.get("comment_count") or 0)
            read_min = estimate_reading_min(int(wordcount) if isinstance(wordcount, (int, float)) else None)

            # Substack cover image optimized for Kindle Basic 3 (600px eco JPEG)
            cover = str(p.get("cover_image") or "")
            if "substackcdn.com" in cover:
                cover = cover.replace("f_auto", "f_jpg").replace("q_auto:good", "q_auto:eco")
                cover = re.sub(r"w_\d+", lambda m: "w_600" if int(m.group(0)[2:]) > 600 else m.group(0), cover)

            # Score normalized fairly so Spanish / niche gems compete with giant EN Substacks
            eng_score = math.log10(1 + likes + comments * 2.0) * 18.0
            # Freshness boost: strong bonus within 72h, gentle decay afterward
            if age_hours <= 36:
                fresh_score = 32.0
            elif age_hours <= 72:
                fresh_score = 22.0
            elif age_hours <= 7 * 24:
                fresh_score = 14.0
            elif age_hours <= 21 * 24:
                fresh_score = 7.0
            else:
                fresh_score = 2.0
            length_bonus = 6.0 if (isinstance(wordcount, (int, float)) and 800 <= wordcount <= 4500) else 2.0
            lang_bonus = 10.0 if src["lang"] == "es" else 0.0
            score = (eng_score + fresh_score + length_bonus + lang_bonus) * float(src.get("weight", 1.0))

            metric_label = f"♥ {likes}" if likes > 0 else "★ Top"
            items.append({
                "id": f"sub-{src['id']}-{slug}",
                "title": title,
                "summary": summary,
                "url": url,
                "source": src["name"],
                "author": src.get("author", src["name"]),
                "source_type": "substack",
                "substack_base": base,
                "substack_slug": slug,
                "pillar": src["pillar"],
                "topic": src["topic"],
                "lang": src["lang"],
                "published_at": pub_date.isoformat().replace("+00:00", "Z"),
                "age_hours": round(age_hours, 1),
                "freshness": freshness_label(age_hours),
                "is_fresh": age_hours <= float(settings.get("fresh_hours", 72)),
                "read_min": read_min,
                "wordcount": int(wordcount) if isinstance(wordcount, (int, float)) else None,
                "likes": likes,
                "comments": comments,
                "points": None,
                "metric": metric_label,
                "cover_image": cover or None,
                "score": round(score, 2),
            })
        time.sleep(0.2)

    # Keep only top 3 per publication to guarantee diversity
    items.sort(key=lambda x: x["score"], reverse=True)
    return items[:3]


def fetch_rss(src: dict[str, Any], settings: dict[str, Any], blocked: set[str]) -> list[dict[str, Any]]:
    ua = settings["user_agent"]
    max_age_days = int(settings.get("max_age_days", 45))
    items: list[dict[str, Any]] = []
    try:
        xml_bytes = http_get(src["url"], ua)
        root = ET.fromstring(xml_bytes)
    except Exception as e:
        print(f"[warn] rss {src['id']} err: {e}", file=sys.stderr)
        return []

    def local(tag: str) -> str:
        return tag.split("}", 1)[-1] if "}" in tag else tag

    entries = []
    for elem in root.iter():
        if local(elem.tag) in ("item", "entry"):
            entries.append(elem)

    for idx, entry in enumerate(entries[:12]):
        title = ""
        link = ""
        desc = ""
        pub_raw = ""
        for child in entry:
            t = local(child.tag)
            if t == "title" and not title:
                title = clean_text("".join(child.itertext()), 140)
            elif t == "link" and not link:
                href = child.attrib.get("href")
                rel = child.attrib.get("rel", "alternate")
                if href and rel == "alternate":
                    link = href.strip()
                elif not href and child.text:
                    link = child.text.strip()
            elif t in ("description", "summary", "content", "encoded") and len("".join(child.itertext())) > len(desc):
                desc = "".join(child.itertext())
            elif t in ("pubDate", "published", "updated", "date") and not pub_raw:
                pub_raw = (child.text or "").strip()

        if not title or not link or is_blocked(link, blocked):
            continue
        # Skip short news briefs / galleries
        summary = clean_text(desc, 240)
        word_est = len(clean_text(desc, 15000).split())
        if word_est < 25 and not summary:
            continue

        pub_date = parse_date(pub_raw) or NOW
        age_hours = max(0.0, (NOW - pub_date).total_seconds() / 3600.0)
        if age_hours > max_age_days * 24:
            continue

        fresh_score = 28.0 if age_hours <= 36 else (20.0 if age_hours <= 72 else (13.0 if age_hours <= 7 * 24 else 5.0))
        position_bonus = max(0.0, 10.0 - idx * 1.2)
        lang_bonus = 9.0 if src["lang"] == "es" else 0.0
        score = (fresh_score + position_bonus + 8.0 + lang_bonus) * float(src.get("weight", 1.0))

        items.append({
            "id": f"rss-{src['id']}-{abs(hash(link)) % 10_000_000}",
            "title": title,
            "summary": summary,
            "url": link,
            "source": src["name"],
            "author": src["name"],
            "source_type": "rss",
            "pillar": src["pillar"],
            "topic": src["topic"],
            "lang": src["lang"],
            "published_at": pub_date.isoformat().replace("+00:00", "Z"),
            "age_hours": round(age_hours, 1),
            "freshness": freshness_label(age_hours),
            "is_fresh": age_hours <= float(settings.get("fresh_hours", 72)),
            "read_min": estimate_reading_min(max(word_est, 900)),
            "wordcount": word_est if word_est > 200 else None,
            "likes": None,
            "comments": None,
            "points": None,
            "metric": "★ Edit",
            "cover_image": None,
            "score": round(score, 2),
        })

    items.sort(key=lambda x: x["score"], reverse=True)
    return items[:2]


def fetch_substack_discover(qcfg: dict[str, Any], settings: dict[str, Any]) -> list[dict[str, Any]]:
    ua = settings["user_agent"]
    min_words = int(settings.get("min_wordcount_substack", 350))
    min_likes = int(qcfg.get("min_likes", 50))
    lang = qcfg.get("lang", "en")
    query = urllib.parse.quote(qcfg["query"])
    url = f"https://substack.com/api/v1/post/search?query={query}&includePlatformResults=true"
    if lang == "es":
        url += "&language=es"

    items: list[dict[str, Any]] = []
    try:
        data = json.loads(http_get(url, ua, timeout=14).decode("utf-8", errors="replace"))
    except urllib.error.HTTPError as e:
        print(f"[warn] discover '{qcfg['query']}' ({lang}) HTTP {e.code}", file=sys.stderr)
        return []
    except Exception as e:
        print(f"[warn] discover '{qcfg['query']}' ({lang}) err: {e}", file=sys.stderr)
        return []

    pub_map: dict[Any, dict[str, Any]] = {}
    for pub in data.get("publications", []) or []:
        if isinstance(pub, dict) and pub.get("id") is not None:
            pub_map[pub["id"]] = pub

    for p in data.get("results", []) or []:
        if not isinstance(p, dict):
            continue
        # Respect free / non-paywalled only
        audience = str(p.get("audience") or "everyone").lower()
        if audience not in ("everyone", "free", ""):
            continue
        ptype = str(p.get("type") or "newsletter").lower()
        if ptype in ("thread", "podcast", "video"):
            continue
        # Language guard
        post_lang = str(p.get("language") or "").lower()
        if lang == "es" and post_lang and not post_lang.startswith("es"):
            continue
        if lang == "en" and post_lang and not post_lang.startswith("en"):
            continue

        wordcount = p.get("wordcount")
        if isinstance(wordcount, (int, float)) and wordcount < min_words:
            continue
        likes = int(p.get("reaction_count") or 0)
        if likes < min_likes:
            continue
        comments = int(p.get("comment_count") or 0)
        restacks = int(p.get("restacks") or 0)

        pub_date = parse_date(p.get("post_date"))
        if not pub_date:
            continue
        age_hours = max(0.0, (NOW - pub_date).total_seconds() / 3600.0)
        # Allow evergreen bangers up to ~18 months for Substack discovery
        if age_hours > 540 * 24:
            continue

        slug = str(p.get("slug") or "")
        canon = str(p.get("canonical_url") or "")
        if not slug or not canon:
            continue
        parsed = urllib.parse.urlparse(canon)
        base_url = f"{parsed.scheme}://{parsed.netloc}" if parsed.scheme and parsed.netloc else ""

        pub = pub_map.get(p.get("publication_id"), {})
        pub_name = clean_text(pub.get("name"), 48) or domain_of(canon)
        bylines = p.get("publishedBylines") or []
        author = clean_text(bylines[0].get("name"), 48) if (bylines and isinstance(bylines[0], dict)) else pub_name
        title = clean_text(p.get("title"), 140)
        if not title or is_low_signal_title(title):
            continue
        # Skip super generic single-word/all-caps archive titles
        if title.strip().upper() in ("ARCHIVE", "ABOUT", "INDEX"):
            continue
        summary = clean_text(p.get("subtitle") or p.get("description") or p.get("truncated_body_text"), 240)
        read_min = estimate_reading_min(int(wordcount) if isinstance(wordcount, (int, float)) else None)

        cover = str(p.get("cover_image") or "")
        if "substackcdn.com" in cover:
            cover = cover.replace("f_auto", "f_jpg").replace("q_auto:good", "q_auto:eco")
            cover = re.sub(r"w_\d+", lambda m: "w_600" if int(m.group(0)[2:]) > 600 else m.group(0), cover)

        eng_score = math.log10(1 + likes + comments * 2.0 + restacks * 3.0) * 20.0
        if age_hours <= 36:
            fresh_score = 26.0
        elif age_hours <= 7 * 24:
            fresh_score = 18.0
        elif age_hours <= 45 * 24:
            fresh_score = 12.0
        elif age_hours <= 180 * 24:
            fresh_score = 7.0
        else:
            fresh_score = 3.0
        lang_bonus = 14.0 if lang == "es" else 0.0
        length_bonus = 5.0 if (isinstance(wordcount, (int, float)) and 900 <= wordcount <= 5000) else 2.0
        score = eng_score + fresh_score + lang_bonus + length_bonus

        metric_label = f"♥ {likes}"
        items.append({
            "id": f"disc-{p.get('id') or slug}",
            "title": title,
            "summary": summary,
            "url": canon,
            "source": pub_name,
            "author": author,
            "source_type": "substack",
            "discovered": True,
            "substack_base": base_url,
            "substack_slug": slug,
            "pillar": qcfg["pillar"],
            "topic": qcfg["topic"],
            "lang": lang,
            "published_at": pub_date.isoformat().replace("+00:00", "Z"),
            "age_hours": round(age_hours, 1),
            "freshness": freshness_label(age_hours),
            "is_fresh": age_hours <= float(settings.get("fresh_hours", 72)),
            "read_min": read_min,
            "wordcount": int(wordcount) if isinstance(wordcount, (int, float)) else None,
            "likes": likes,
            "comments": comments,
            "restacks": restacks,
            "points": None,
            "metric": metric_label,
            "cover_image": cover or None,
            "score": round(score, 2),
        })

    items.sort(key=lambda x: x["score"], reverse=True)
    return items[:3]


def fetch_hn(qcfg: dict[str, Any], settings: dict[str, Any], blocked: set[str]) -> list[dict[str, Any]]:
    ua = settings["user_agent"]
    since_ts = int((NOW - dt.timedelta(days=10)).timestamp())
    query = urllib.parse.quote(qcfg["query"])
    min_pts = int(qcfg.get("min_points", 80))
    url = (
        f"https://hn.algolia.com/api/v1/search?"
        f"query={query}&tags=story&"
        f"numericFilters=points>{min_pts},created_at_i>{since_ts}&hitsPerPage=12"
    )
    items: list[dict[str, Any]] = []
    try:
        data = json.loads(http_get(url, ua, timeout=14).decode("utf-8", errors="replace"))
    except Exception as e:
        print(f"[warn] hn '{qcfg['query']}' err: {e}", file=sys.stderr)
        return []

    for h in data.get("hits", []):
        story_url = h.get("url")
        if not story_url or is_blocked(story_url, blocked):
            continue
        title = clean_text(h.get("title"), 140)
        if not title or title.lower().startswith(("show hn:", "ask hn:", "launch hn:")):
            continue
        pts = int(h.get("points") or 0)
        comments = int(h.get("num_comments") or 0)
        pub_date = parse_date(h.get("created_at"))
        if not pub_date:
            continue
        age_hours = max(0.0, (NOW - pub_date).total_seconds() / 3600.0)
        # Reject PDFs / images
        lower_u = story_url.lower().split("?")[0]
        if lower_u.endswith((".pdf", ".png", ".jpg", ".jpeg", ".gif", ".mp4", ".zip")):
            continue

        eng_score = math.log10(1 + pts + comments) * 20.0
        fresh_score = 26.0 if age_hours <= 36 else (18.0 if age_hours <= 72 else 10.0)
        score = eng_score + fresh_score
        dom = domain_of(story_url)

        items.append({
            "id": f"hn-{h.get('objectID')}",
            "title": title,
            "summary": f"Trending en Hacker News ({pts} pts · {comments} comentarios) desde {dom}.",
            "url": story_url,
            "source": dom or "Hacker News",
            "author": dom or "Hacker News",
            "source_type": "hn",
            "pillar": qcfg["pillar"],
            "topic": qcfg["topic"],
            "lang": "en",
            "published_at": pub_date.isoformat().replace("+00:00", "Z"),
            "age_hours": round(age_hours, 1),
            "freshness": freshness_label(age_hours),
            "is_fresh": age_hours <= float(settings.get("fresh_hours", 72)),
            "read_min": 8,
            "wordcount": None,
            "likes": None,
            "comments": comments,
            "points": pts,
            "metric": f"🔥 {pts}",
            "cover_image": None,
            "score": round(score, 2),
        })

    items.sort(key=lambda x: x["score"], reverse=True)
    return items[:3]


SKIP_TITLE_PATTERNS = (
    "i want your feedback",
    "premium tools free",
    "black friday",
    "cyber monday",
    "open thread",
    "ama:",
    "we're hiring",
    "office hours",
)


def is_low_signal_title(title: str) -> bool:
    low = title.lower()
    return any(pat in low for pat in SKIP_TITLE_PATTERNS)


def build_balanced_pool(candidates: list[dict[str, Any]], pool_size: int = 30, batch_size: int = 5) -> list[dict[str, Any]]:
    # Deduplicate by canonical URL and drop promo/meta posts
    seen_urls: set[str] = set()
    unique: list[dict[str, Any]] = []
    for c in sorted(candidates, key=lambda x: x["score"], reverse=True):
        if is_low_signal_title(c.get("title", "")):
            continue
        norm_url = c["url"].split("?")[0].rstrip("/").lower()
        if norm_url in seen_urls:
            continue
        seen_urls.add(norm_url)
        unique.append(c)

    used_ids: set[str] = set()
    source_counts: dict[str, int] = {}
    pool: list[dict[str, Any]] = []
    num_batches = max(1, math.ceil(pool_size / batch_size))

    def pick_one(predicate, batch_sources: set[str]) -> dict[str, Any] | None:
        # Pass 0: unseen source globally; Pass 1: source seen <= 1 globally & not in this batch; Pass 2: anything
        for pass_num in (0, 1, 2):
            for item in unique:
                if item["id"] in used_ids:
                    continue
                if pass_num == 0 and (item["source"] in batch_sources or source_counts.get(item["source"], 0) >= 1):
                    continue
                if pass_num == 1 and (item["source"] in batch_sources or source_counts.get(item["source"], 0) >= 2):
                    continue
                if predicate(item):
                    return item
        return None

    def mark_used(item: dict[str, Any], batch: list[dict[str, Any]], batch_sources: set[str]) -> None:
        batch.append(item)
        used_ids.add(item["id"])
        batch_sources.add(item["source"])
        source_counts[item["source"]] = source_counts.get(item["source"], 0) + 1

    for b in range(num_batches):
        batch: list[dict[str, Any]] = []
        batch_sources: set[str] = set()
        # Alternate 3/2 and 2/3 split across pillars for exact 50/50 balance
        want_ai = 3 if (b % 2 == 0) else 2
        want_creative = batch_size - want_ai

        # Ensure 1 Spanish item + balanced pillars (adjust pillar count accordingly)
        es_item = pick_one(lambda x: x["lang"] == "es" and x["is_fresh"], batch_sources) or pick_one(
            lambda x: x["lang"] == "es", batch_sources
        )
        if es_item:
            mark_used(es_item, batch, batch_sources)
            if es_item["pillar"] == "ai_tech_ui":
                want_ai = max(0, want_ai - 1)
            else:
                want_creative = max(0, want_creative - 1)

        # Ensure at least 1 fresh item in batch if none yet
        if not any(x["is_fresh"] for x in batch):
            fresh_item = pick_one(
                lambda x: x["is_fresh"] and x["pillar"] == ("ai_tech_ui" if want_ai >= want_creative else "creative_biz"),
                batch_sources,
            ) or pick_one(lambda x: x["is_fresh"], batch_sources)
            if fresh_item:
                mark_used(fresh_item, batch, batch_sources)
                if fresh_item["pillar"] == "ai_tech_ui":
                    want_ai = max(0, want_ai - 1)
                else:
                    want_creative = max(0, want_creative - 1)

        # Prefer at least 1 Substack discovery (new creator / high likes) in every batch
        disc_item = pick_one(lambda x: x.get("discovered") is True, batch_sources)
        if disc_item and len(batch) < batch_size:
            mark_used(disc_item, batch, batch_sources)
            if disc_item["pillar"] == "ai_tech_ui":
                want_ai = max(0, want_ai - 1)
            else:
                want_creative = max(0, want_creative - 1)

        # Prefer at least 1 Hacker News / high-engagement item in first batch
        if b == 0 and not any(x["source_type"] == "hn" for x in batch):
            hn_item = pick_one(lambda x: x["source_type"] == "hn", batch_sources)
            if hn_item and len(batch) < batch_size:
                mark_used(hn_item, batch, batch_sources)
                if hn_item["pillar"] == "ai_tech_ui":
                    want_ai = max(0, want_ai - 1)
                else:
                    want_creative = max(0, want_creative - 1)

        for _ in range(want_ai):
            if len(batch) >= batch_size:
                break
            item = pick_one(lambda x: x["pillar"] == "ai_tech_ui", batch_sources)
            if item:
                mark_used(item, batch, batch_sources)

        for _ in range(want_creative):
            if len(batch) >= batch_size:
                break
            item = pick_one(lambda x: x["pillar"] == "creative_biz", batch_sources)
            if item:
                mark_used(item, batch, batch_sources)

        # Top up if needed
        while len(batch) < batch_size:
            item = pick_one(lambda _x: True, batch_sources)
            if not item:
                break
            mark_used(item, batch, batch_sources)

        pool.extend(batch)
        if len(pool) >= pool_size:
            break

    return pool[:pool_size]


def render_preview_html(feed: dict[str, Any]) -> str:
    rows = []
    for i, item in enumerate(feed["items"][:5], 1):
        lang_tag = item["lang"].upper()
        title = html.escape(item["title"])
        source = html.escape(item["source"])
        topic = html.escape(item["topic"])
        summary = html.escape(item["summary"])
        metric = html.escape(item["metric"])
        url = html.escape(item["url"])
        fresh = html.escape(item["freshness"])
        rows.append(
            f"""<article class="card">
  <div class="meta"><span>#{i} · [{lang_tag}] {topic}</span><span>{metric} · {fresh} · {item['read_min']} min</span></div>
  <h2><a href="{url}" target="_blank" rel="noopener">{title}</a></h2>
  <p class="source">{source}</p>
  <p class="summary">{summary}</p>
</article>"""
        )
    gen = html.escape(feed["generated_at"][:16].replace("T", " ") + " UTC")
    cards_html = "\n".join(rows)
    return f"""<!doctype html>
<html lang="es">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>Morning Substack Feed</title>
  <style>
    :root {{ color-scheme: light; font-family: Georgia, "Times New Roman", serif; }}
    body {{ max-width: 680px; margin: 2rem auto; padding: 0 1.2rem; color: #161616; background: #faf8f4; line-height: 1.5; }}
    header {{ border-bottom: 2px solid #161616; padding-bottom: 0.75rem; margin-bottom: 1.5rem; }}
    h1 {{ margin: 0; font-size: 1.8rem; letter-spacing: -0.02em; }}
    .sub {{ margin: 0.25rem 0 0; font-family: system-ui, sans-serif; font-size: 0.85rem; color: #555; }}
    .card {{ padding: 1rem 0; border-bottom: 1px solid #ddd6ca; }}
    .meta {{ display: flex; justify-content: space-between; font-family: system-ui, sans-serif; font-size: 0.78rem; color: #666; text-transform: uppercase; letter-spacing: 0.04em; }}
    h2 {{ margin: 0.35rem 0 0.2rem; font-size: 1.25rem; line-height: 1.3; }}
    h2 a {{ color: inherit; text-decoration: none; }}
    h2 a:hover {{ text-decoration: underline; }}
    .source {{ margin: 0; font-family: system-ui, sans-serif; font-size: 0.85rem; font-weight: 600; color: #333; }}
    .summary {{ margin: 0.45rem 0 0; font-size: 0.96rem; color: #3a3a3a; }}
    footer {{ margin-top: 2rem; font-family: system-ui, sans-serif; font-size: 0.8rem; color: #666; }}
  </style>
</head>
<body>
  <header>
    <h1>Morning Substack Feed</h1>
    <p class="sub">Top 5 del día · Pool de {len(feed['items'])} artículos · Actualizado: {gen} · <a href="feed.json">feed.json</a></p>
  </header>
  {cards_html}
  <footer>Hecho para leer en Kindle (KOReader) sin ruido ni reels.</footer>
</body>
</html>
"""


def main() -> int:
    t0 = time.monotonic()
    config = json.loads(SOURCES_PATH.read_text(encoding="utf-8"))
    settings = config.get("settings", {})
    blocked = set(d.lower() for d in config.get("blocked_domains", []))

    candidates: list[dict[str, Any]] = []
    tasks = []
    with ThreadPoolExecutor(max_workers=10) as pool_exec:
        for src in config.get("substacks", []):
            tasks.append(("sub:" + src["id"], pool_exec.submit(fetch_substack, src, settings)))
        for src in config.get("rss_feeds", []):
            tasks.append(("rss:" + src["id"], pool_exec.submit(fetch_rss, src, settings, blocked)))
        for q in config.get("substack_discover", []):
            tasks.append((f"disc:{q['query'][:18]}({q['lang']})", pool_exec.submit(fetch_substack_discover, q, settings)))
        for q in config.get("hn_queries", []):
            tasks.append((f"hn:{q['query'][:18]}", pool_exec.submit(fetch_hn, q, settings, blocked)))

        future_to_label = {fut: label for label, fut in tasks}
        for fut in as_completed(future_to_label):
            label = future_to_label[fut]
            try:
                found = fut.result()
                candidates.extend(found)
                print(f"  {label:28s} -> {len(found)}")
            except Exception as e:
                print(f"[warn] {label} failed: {e}", file=sys.stderr)

    pool = build_balanced_pool(
        candidates,
        pool_size=int(settings.get("pool_size", 30)),
        batch_size=int(settings.get("batch_size", 5)),
    )

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    feed = {
        "name": "Morning Substack Feed",
        "version": 1,
        "generated_at": NOW.isoformat().replace("+00:00", "Z"),
        "batch_size": int(settings.get("batch_size", 5)),
        "total_candidates": len(candidates),
        "items": pool,
    }
    # Minified JSON saves ~35% bandwidth and speeds up Kindle decoding
    FEED_JSON_PATH.write_text(json.dumps(feed, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    INDEX_HTML_PATH.write_text(render_preview_html(feed), encoding="utf-8")

    elapsed = time.monotonic() - t0
    ai_cnt = sum(1 for x in pool if x["pillar"] == "ai_tech_ui")
    cr_cnt = sum(1 for x in pool if x["pillar"] == "creative_biz")
    es_cnt = sum(1 for x in pool if x["lang"] == "es")
    en_cnt = sum(1 for x in pool if x["lang"] == "en")
    fr_cnt = sum(1 for x in pool if x["is_fresh"])
    size_kb = FEED_JSON_PATH.stat().st_size / 1024.0
    print(f"\nDone in {elapsed:.1f}s! Pool={len(pool)} (AI/Tech/UI={ai_cnt}, Creative/Biz={cr_cnt} | ES={es_cnt}, EN={en_cnt} | Fresh={fr_cnt}) | {size_kb:.1f} KB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
