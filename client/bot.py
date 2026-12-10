"""A player that is a program. It sees only what a person sees, the screen text, and decides from that.

Used by the tests (a whole game from the first step to the end) and by `python -m client.play --bot` to watch.
"""
from __future__ import annotations

from collections import deque

STEPS = {"n": (0, -1), "s": (0, 1), "w": (-1, 0), "e": (1, 0)}
MONSTERS = "rgT"


def parse(screen: str) -> tuple[list[str], str]:
    """Splits a screen into the 20 map lines and the status line."""
    lines = screen.split("\n")
    return lines[:20], lines[20]


def choose(screen: str) -> str:
    """The next move: fight what stands next to you, else walk to the stairs, else to the nearest unknown place."""
    rows, _status = parse(screen)
    at = next((x, y) for y, row in enumerate(rows) for x, ch in enumerate(row) if ch == "@")

    def cell(x: int, y: int) -> str:
        return rows[y][x] if 0 <= y < len(rows) and 0 <= x < len(rows[y]) else "#"

    for move, (dx, dy) in STEPS.items():
        if cell(at[0] + dx, at[1] + dy) in MONSTERS:
            return move

    # Breadth-first search over the tiles the player knows. The first move of the shortest way is remembered.
    first: dict[tuple[int, int], str] = {at: "."}
    queue = deque([at])
    frontier = None
    while queue:
        x, y = queue.popleft()
        if cell(x, y) == ">":
            return first[(x, y)]
        if frontier is None and (x, y) != at and any(cell(x + dx, y + dy) == " " for dx, dy in STEPS.values()):
            frontier = first[(x, y)]
        for move, (dx, dy) in STEPS.items():
            nxt = (x + dx, y + dy)
            if nxt not in first and cell(*nxt) in ".,>":
                first[nxt] = first[(x, y)] if (x, y) != at else move
                queue.append(nxt)
    return frontier or "."


def play(connection, game: int, limit: int = 3000, on_screen=None) -> str:
    """Plays a game to its end. Gives back the last screen."""
    screen = connection.execute("SELECT oqw.look(%s)", (game,)).fetchone()[0]
    for _ in range(limit):
        if "[DEAD]" in screen or "[WON]" in screen:
            break
        screen = connection.execute("SELECT oqw.play(%s, %s)", (game, choose(screen))).fetchone()[0]
        if on_screen:
            on_screen(screen)
    return screen
