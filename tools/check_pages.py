"""Checks the browser page in docs/ (PostgreSQL in the tab with PGlite) in Chrome or Chromium.

    python tools/check_pages.py                         serve docs/ here and check it
    python tools/check_pages.py --url https://...       check the published page
    python tools/check_pages.py --compare DSN           also play the same caves with client/bot.py against a real
                                                        PostgreSQL and require the same last screens
    python tools/check_pages.py --shots DIR             save screenshots

It copies sql/ into docs/sql/ first: the page runs those files unchanged.
"""
from __future__ import annotations

import argparse
import functools
import http.server
import shutil
import sys
import threading
from pathlib import Path

from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
SEEDS = (1, 2, 3, 4, 5, 6)


def serve() -> tuple[str, http.server.ThreadingHTTPServer]:
    target = ROOT / "docs" / "sql"
    target.mkdir(exist_ok=True)
    for f in (ROOT / "sql").glob("*.sql"):
        shutil.copyfile(f, target / f.name)
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(ROOT / "docs"))
    handler.log_message = lambda *a: None
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_address[1]}/", server


def real_screens(dsn: str) -> dict[int, str]:
    import psycopg

    sys.path.insert(0, str(ROOT))
    from client import bot

    out = {}
    with psycopg.connect(dsn, autocommit=True) as connection:
        for seed in SEEDS:
            game = connection.execute("SELECT oqw.start(%s)", (seed,)).fetchone()[0]
            out[seed] = bot.play(connection, game)
    return out


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url")
    parser.add_argument("--compare", metavar="DSN")
    parser.add_argument("--shots", type=Path)
    parser.add_argument("--channel", default=None, help="chrome to use the installed Chrome")
    args = parser.parse_args()
    url = args.url
    server = None
    if not url:
        url, server = serve()
    failures = []

    def check(ok: bool, what: str) -> None:
        print(("ok   " if ok else "FAIL ") + what)
        if not ok:
            failures.append(what)

    with sync_playwright() as p:
        browser = p.chromium.launch(channel=args.channel) if args.channel else p.chromium.launch()
        page = browser.new_page(viewport={"width": 1280, "height": 900})
        errors = []
        page.on("console", lambda m: errors.append(m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: errors.append(str(e)))
        response = page.goto(url)
        check(response is not None and response.status == 200, f"page answers 200 ({url})")
        page.wait_for_function("window.oqwReady === true", timeout=120_000)
        check("PostgreSQL 17" in page.inner_text("#status"), "PostgreSQL 17 started in the tab: " + page.inner_text("#status"))
        page.wait_for_function("document.querySelector('#screen').textContent.includes('Turn 0')", timeout=30_000)
        before = page.inner_text("#screen")
        check("@" in before and "Depth 1/3" in before, "the first screen of cave 7 is drawn by SQL")
        page.focus("#screen")
        for key in "dddsssaaawww":
            page.keyboard.press(key)
            page.wait_for_timeout(150)
        page.wait_for_timeout(500)
        after = page.inner_text("#screen")
        check(after != before and "Turn 0 " not in after, "key presses change the screen: " + after.split("\n")[20])
        check(page.evaluate("Number(document.querySelector('#notes').textContent)") > 0, "LISTEN received the turns")
        if args.shots:
            args.shots.mkdir(parents=True, exist_ok=True)
            page.screenshot(path=str(args.shots / "play.png"))
        buttons = page.locator("#cheats button")
        for i in range(buttons.count()):
            buttons.nth(i).click()
            page.wait_for_function(f"document.querySelectorAll('#cheats > div')[{i}].querySelector('.ok, .no')", timeout=30_000)
        page.wait_for_function("[...document.querySelectorAll('#cheats .ok')].length >= 8", timeout=30_000)
        refused = page.locator("#cheats .ok").count()
        worked = page.locator("#cheats .no").count()
        check(refused == 8 and worked == 0, f"8 cheats refused by the database ({refused} refused, {worked} let through)")
        check("permission denied" in page.inner_text("#cheats"), "the refusals say permission denied")
        if args.shots:
            page.locator("aside").screenshot(path=str(args.shots / "cheats.png"))
        page.fill("#seed", "1")
        page.click("#bot")
        page.wait_for_function("document.querySelector('#screen').textContent.match(/\\[(WON|DEAD)\\]/)", timeout=180_000)
        page.evaluate("window.scrollTo(0, 0)")
        page.wait_for_timeout(300)
        if args.shots:
            page.screenshot(path=str(args.shots / "bot.png"))
        screens = {seed: page.evaluate("s => window.oqwBotGame(s)", seed) for seed in SEEDS}
        ends = {seed: s.split("\n")[20].split()[-1] for seed, s in screens.items()}
        print("     the bot in the tab:", ends)
        check(all("[" in e for e in ends.values()), "the bot plays six caves to an end in the tab")
        if args.compare:
            real = real_screens(args.compare)
            same = [seed for seed in SEEDS if real[seed] == screens[seed]]
            check(len(same) == len(SEEDS), f"same last screens as a real PostgreSQL for caves {list(SEEDS)}: {len(same)} of {len(SEEDS)}")
        check(not errors, "no console errors" + ("" if not errors else ": " + " | ".join(errors[:3])))
        browser.close()
    if server:
        server.shutdown()
    print(f"{len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
