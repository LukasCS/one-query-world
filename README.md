# One-Query World

**See it: https://lukascs.github.io/one-query-world/** (plays in your browser: the three SQL files of `sql/` run
unchanged in PostgreSQL 17.5 compiled to WebAssembly, [PGlite](https://pglite.dev) 0.4.6. No server.)

| The bot won cave 1, in the browser | Eight ways to cheat, refused by the database |
|---|---|
| ![won](docs/won.png) | ![cheats](docs/cheats.png) |

A roguelike whose rules are written in SQL. The client reads a key, sends one query and prints the answer:

```sql
SELECT oqw.play(42, 'n');   -- game 42, one step north
```

Everything else happens inside PostgreSQL: the cave is generated, the monsters find their way, the field of view
is computed, the screen is drawn, the other players are kept out, and whoever watches is told.

```
      .
   .......
 ..........g
 #...........
 #...........
 #............
 #............
 #............
 #....@........
 #............
 #............
 #............
 #...........
 #T..........
 ##.........
   ##...##
      #

Depth 2/3   HP 30/30   Kills 4   Turn 47
You go down the stairs. The air gets colder.
```

`@` you, `#` rock, `.` floor you see, `,` floor you remember, `>` stairs, `r g T` rat, goblin, troll.

## What is done in SQL

| Part of the game | How | Where |
|---|---|---|
| Cave generation | Random noise, then four rounds of a cellular automaton. Each round is one `UPDATE` of all 800 tiles from the state before | `oqw.build_level` |
| No unreachable caves | Flood fill with a recursive query from the player; what it does not reach is filled with rock | `oqw.build_level` |
| Pathfinding of the monsters | Breadth-first search as a recursive query gives the distance of every tile to the player; a monster steps to the neighbour with the smaller number | `oqw.distances`, `oqw.move` |
| Field of view | For every tile in range, the straight line to the player is sampled with `generate_series`; a wall on the line hides the tile | `oqw.visible` |
| The screen | Two nested `string_agg`: characters into lines, lines into the screen | `oqw.render` |
| Dice | A hash of (seed, turn, who), so the same seed gives the same cave and the same fights on every computer, whatever the database did before | `oqw.rnd` |
| Two monsters never share a tile | A `UNIQUE` constraint that is checked at the end of the statement (`DEFERRABLE`) | `01_tables.sql` |
| Two moves at the same moment | `SELECT ... FOR UPDATE` on the game row: they take turns | `oqw.move` |
| Watching a friend play | `pg_notify` sends every new screen to whoever does `LISTEN` on the watch key of the game | `oqw.move` |

## Players cannot cheat, and the database is what stops them

Players are database roles. A player with `psql` and bad intentions gets no further than a player with the
game client, because the rules are enforced where the data is (`sql/03_security.sql`):

- **Row level security.** `SELECT * FROM oqw.game` shows a player only their own games. There is no
  `WHERE owner = ...` in the code that somebody could forget.
- **Column rights.** Even of their own game a player cannot read the seed (it would tell every future dice roll)
  or the place of the stairs.
- **No rights on the map.** `SELECT * FROM oqw.tile` is refused: it would be a look through the walls.
- **Three doors.** Players may call `oqw.start`, `oqw.play` and `oqw.look` and nothing else. These run with the
  rights of their owner (`SECURITY DEFINER`, with a fixed `search_path`) and first check that the game belongs to
  the role that logged in.
- **A public hall of fame.** The view `oqw.hall` shows the games of everybody, but only player, status, depth,
  kills and turns.

`tests/test_world.py` tries ten ways to cheat with plain SQL (read the map, read the seed, `UPDATE ... SET hp =
999`, call the inner functions directly); the database refuses each one with "permission denied".

## Four bugs worth telling

All four were found by running the test suite more than once on the same database. Each time the first run was
green.

**1. A new game that never came back.** The first version of the cave smoothing counted the rock around a tile
with a join on `b.x BETWEEN a.x - 1 AND a.x + 1` inside a subquery. It took 30 ms. On tables that had just been
emptied and analysed, the statistics said "this table is empty", PostgreSQL chose to run the subquery again for
every one of the 800 tiles, and two database sessions sat at 200 % CPU. Now the count is computed once
(`WITH ... AS MATERIALIZED`) and neighbours are found by equality on the primary key.

**2. A turn of 8 ms that became 60 ms.** With some dozens of games in the tables, the planner's cost estimate
for the screen query crossed the threshold of the JIT compiler, and every turn spent 30 ms compiling a query
that runs in 2 ms. The three functions that players call have `SET jit = off`.

**3. A turn of 8 ms that became 600 ms.** After PostgreSQL analysed the tables by itself, every game made later
was slow. The statistics knew the game ids that existed at that moment; for a newer id the planner expected 1
tile instead of 800 and joined in the worst order: the pathfinding read all tiles of the game in every round,
and the "tiles you have seen" update computed the field of view 739 times. Found with `auto_explain` and
`log_nested_statements`, which shows the plan of every statement inside a function. The fix is to give the
planner nothing to guess: pathfinding, flood fill and field of view read the tiles of the game once, into an
array or a materialized set, and work on that.

**4. The same seed played two different games.** The dice of a monster were rolled from its `id`, a serial
number that depends on how many monsters the database has ever made. Monsters now carry their number on the
level (1, 2, 3 ...), and the dice use that.

What came out of it for the tests: every player connection has `statement_timeout = 5s`, so a slow plan fails
the suite instead of hanging it; one test builds games on tables that were emptied and analysed (bug 1); one
plays 30 turns in a game that is newer than the statistics and fails above 60 ms per turn (bug 3); one lets
two players play the same seed with the same moves and compares the last screen (bug 4).

A turn takes about 10 ms on a laptop, the first turn on a new level about 300 ms.

## Run it

Needs Docker and Python 3.11 or newer.

```sh
docker compose up -d --wait            # PostgreSQL 17 with the game installed, on 127.0.0.1:5544
python -m venv .venv
.venv/Scripts/pip install -r requirements-dev.txt     # on Linux or macOS: .venv/bin/pip
.venv/Scripts/python -m client.play                   # W A S D or arrows, space waits, Q quits
.venv/Scripts/python -m client.play --bot             # watch the program play
.venv/Scripts/python -m pytest                        # the tests
```

Or without any client, in `psql`:

```sql
SELECT oqw.start(7);          -- a new game in cave number 7; gives the game number
SELECT oqw.play(1, 'e');      -- n, s, e, w or . to wait
SELECT * FROM oqw.hall;
```

## How it is checked

29 tests in `tests/test_world.py` run against the real PostgreSQL in Docker, as two players (database roles `ana`
and `beto`) and one admin connection that is used only to check the rules:

- the same seed builds the same cave for everybody, and the same moves give the same game;
- every floor tile, the stairs and every monster can be reached (five seeds);
- walking into rock costs no turn; monsters come for the player, hurt, and never share a tile;
- a player sees, plays and deletes only their own games; ten ways to cheat with plain SQL are refused;
- every turn is announced on the watch channel (`LISTEN`);
- the three tests for the bugs above.

The bot in `client/bot.py` sees only the screen text, like a person, and plays whole games with it. In the tests
it plays six caves from the first step to the end; with the current rules it gets out of five of them.

The browser page (`docs/index.html`) is checked by `tools/check_pages.py` in Chromium, also in GitHub Actions: keys
change the screen, `LISTEN` gets every turn, eight cheats are refused, and the same bot (ported line for line to
JavaScript) plays caves 1 to 6 in the tab. In Actions the Python bot plays the same six caves against the real
PostgreSQL 17 in Docker, and the last screens must be the same.

## Files

| File | What is in it |
|---|---|
| `sql/01_tables.sql` | The three tables |
| `sql/02_world.sql` | The rules: about 300 lines of SQL and PL/pgSQL |
| `sql/03_security.sql` | Roles, row level security, column rights, the three doors |
| `client/play.py` | The client: keys in, one query out |
| `client/bot.py` | A player that is a program |
| `tests/test_world.py` | The tests, against the real database |
| `compose.yaml` | The database in Docker |

## License

MIT. See `LICENSE`.
