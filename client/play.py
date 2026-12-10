"""The game client. All it does: read a key, send "SELECT oqw.play(game, direction)", print the answer.

    python -m client.play                 a new game with a random cave
    python -m client.play --seed 7        the cave number 7 (the same for everybody)
    python -m client.play --bot           let the program play, to watch
    python -m client.play --watch KEY     watch somebody else's game live (they give you their watch key)

Keys: W A S D or the arrow keys to walk, walk into a monster to hit it, space to wait, Q to quit.
The connection comes from the environment variable OQW_DSN.
"""
from __future__ import annotations

import argparse
import os
import random
import sys
import time

import psycopg

from . import bot

DSN = os.environ.get("OQW_DSN", "host=127.0.0.1 port=5544 dbname=world user=postgres password=cave")
KEYS = {"w": "n", "s": "s", "a": "w", "d": "e", " ": ".", "H": "n", "P": "s", "K": "w", "M": "e", "A": "n", "B": "s", "D": "w", "C": "e"}


def read_key() -> str:
    """One key press, without waiting for Enter."""
    if os.name == "nt":
        import msvcrt

        key = msvcrt.getwch()
        return msvcrt.getwch() if key in ("\x00", "\xe0") else key.lower()
    import termios
    import tty

    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        key = sys.stdin.read(1)
        if key == "\x1b":
            return sys.stdin.read(2)[-1]
        return key.lower()
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)


def show(screen: str) -> None:
    sys.stdout.write("\x1b[H\x1b[2J" + screen + "\n")
    sys.stdout.flush()


def watch(key: str) -> None:
    with psycopg.connect(DSN, autocommit=True) as connection:
        connection.execute(f'LISTEN "oqw_{key}"')
        print("Waiting for the next turn of that game. Ctrl+C to stop.")
        for notice in connection.notifies():
            show(notice.payload)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seed", type=int, default=random.randrange(1, 1_000_000))
    parser.add_argument("--bot", action="store_true")
    parser.add_argument("--watch", metavar="KEY")
    args = parser.parse_args()
    if args.watch:
        return watch(args.watch)

    with psycopg.connect(DSN, autocommit=True) as connection:
        game = connection.execute("SELECT oqw.start(%s)", (args.seed,)).fetchone()[0]
        key = connection.execute("SELECT watch_key FROM oqw.game WHERE id = %s", (game,)).fetchone()[0]
        screen = connection.execute("SELECT oqw.look(%s)", (game,)).fetchone()[0]
        if args.bot:
            def slowly(s: str) -> None:
                show(s)
                time.sleep(0.05)

            screen = bot.play(connection, game, on_screen=slowly)
        else:
            while "[DEAD]" not in screen and "[WON]" not in screen:
                show(screen + f"\n\nCave {args.seed}. Friends can watch with: python -m client.play --watch {key}")
                pressed = read_key()
                if pressed in ("q", "\x03"):
                    break
                if pressed in KEYS:
                    screen = connection.execute("SELECT oqw.play(%s, %s)", (game, KEYS[pressed])).fetchone()[0]
        show(screen)
        print("\nHall of fame")
        for row in connection.execute("SELECT * FROM oqw.hall LIMIT 10"):
            print("  {:<12} {:<8} depth {}  kills {:<3} turns {}".format(*row))


if __name__ == "__main__":
    main()
