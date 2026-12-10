"""Tests against the real database (start it with `docker compose up -d --wait`).

Two players, ana and beto, are made as database roles. The admin connection is used only to make them and to
look at tables that players may not read, in order to check the rules.
"""
import os
import time

import psycopg
import pytest
from psycopg import errors

from client import bot

HOST = os.environ.get("OQW_HOST", "host=127.0.0.1 port=5544 dbname=world")
ADMIN = f"{HOST} user=postgres password={os.environ.get('OQW_ADMIN_PASSWORD', 'cave')}"
# No statement of a player may take longer than this. A new level takes about 30 ms and a turn about 10 ms; a
# query plan that goes wrong (it happened: minutes for one level after the tables had been emptied) fails the tests.
SLOW_IS_AN_ERROR = "SET statement_timeout = '5s'"


@pytest.fixture(scope="session")
def admin():
    with psycopg.connect(ADMIN, autocommit=True) as connection:
        for name in ("ana", "beto"):
            connection.execute(f"DROP OWNED BY {name}") if connection.execute(
                "SELECT 1 FROM pg_roles WHERE rolname = %s", (name,)).fetchone() else None
            connection.execute(f"DROP ROLE IF EXISTS {name}")
            connection.execute(f"CREATE ROLE {name} LOGIN PASSWORD '{name}-test' IN ROLE player")
        connection.execute("TRUNCATE oqw.game CASCADE")
        yield connection


@pytest.fixture
def ana(admin):
    with psycopg.connect(f"{HOST} user=ana password=ana-test", autocommit=True) as connection:
        connection.execute(SLOW_IS_AN_ERROR)
        yield connection


@pytest.fixture
def beto(admin):
    with psycopg.connect(f"{HOST} user=beto password=beto-test", autocommit=True) as connection:
        connection.execute(SLOW_IS_AN_ERROR)
        yield connection


def one(connection, query, *args):
    return connection.execute(query, args).fetchone()[0]


def test_new_games_stay_fast_when_the_planner_knows_nothing_about_the_tables(admin, ana):
    # ANALYZE on empty tables writes "0 rows" into the statistics, the state in which the first version of the
    # cave smoothing took minutes. The 5 second limit of the player connection is the assertion.
    admin.execute("TRUNCATE oqw.game CASCADE")
    admin.execute("ANALYZE oqw.game, oqw.tile, oqw.monster")
    for seed in (7, 8, 9):
        game = one(ana, "SELECT oqw.start(%s)", seed)
        one(ana, "SELECT oqw.play(%s, '.')", game)


def test_turns_stay_fast_in_a_game_that_is_newer_than_the_statistics(admin, ana):
    # After ANALYZE the statistics know the games that exist. A game made later has an id they have never seen,
    # and the planner then expects 1 tile for it instead of 800. With the first version of the pathfinding and
    # of the "tiles you have seen" update, a turn in such a game took 600 ms instead of 8.
    for seed in (1, 2, 3):
        one(ana, "SELECT oqw.start(%s)", seed)
    admin.execute("ANALYZE oqw.game, oqw.tile, oqw.monster")
    game = one(ana, "SELECT oqw.start(4)")
    started = time.perf_counter()
    for direction in "nesw." * 6:
        one(ana, "SELECT oqw.play(%s, %s)", game, direction)
    per_turn = (time.perf_counter() - started) / 30 * 1000
    assert per_turn < 60, f"{per_turn:.0f} ms per turn"


def test_the_same_seed_builds_the_same_cave_for_everybody(ana, beto):
    first, second = one(ana, "SELECT oqw.start(7)"), one(beto, "SELECT oqw.start(7)")
    assert one(ana, "SELECT oqw.look(%s)", first) == one(beto, "SELECT oqw.look(%s)", second)
    other = one(ana, "SELECT oqw.start(8)")
    assert one(ana, "SELECT oqw.look(%s)", other) != one(ana, "SELECT oqw.look(%s)", first)


@pytest.mark.parametrize("seed", [1, 2, 3, 42, 2026])
def test_every_floor_tile_stairs_and_monster_can_be_reached(admin, ana, seed):
    game = one(ana, "SELECT oqw.start(%s)", seed)
    floors = one(admin, "SELECT count(*) FROM oqw.tile WHERE game = %s AND NOT wall", game)
    reached = one(admin, "SELECT count(*) FROM oqw.game p, oqw.distances(p.id, p.x, p.y, 1000) WHERE p.id = %s", game)
    assert floors == reached >= 220
    assert one(admin, "SELECT count(*) FROM oqw.game p JOIN oqw.tile t ON t.game = p.id AND t.x = p.sx AND t.y = p.sy AND NOT t.wall WHERE p.id = %s", game) == 1
    assert one(admin, "SELECT count(*) FROM oqw.monster m JOIN oqw.tile t USING (game, x, y) WHERE m.game = %s AND t.wall", game) == 0
    assert one(admin, "SELECT count(*) FROM oqw.monster WHERE game = %s", game) == 5


def test_walking_into_rock_costs_no_turn_and_a_step_costs_one(admin, ana):
    game = one(ana, "SELECT oqw.start(7)")
    x, y = admin.execute("SELECT x, y FROM oqw.game WHERE id = %s", (game,)).fetchone()
    free = {d: not one(admin, "SELECT wall FROM oqw.tile WHERE game = %s AND x = %s AND y = %s", game, x + dx, y + dy)
            for d, (dx, dy) in bot.STEPS.items()}
    blocked = next(d for d, is_free in free.items() if not is_free)
    assert "The rock does not move." in one(ana, "SELECT oqw.play(%s, %s)", game, blocked)
    assert one(ana, "SELECT turn FROM oqw.game WHERE id = %s", game) == 0
    one(ana, "SELECT oqw.play(%s, %s)", game, next(d for d, is_free in free.items() if is_free))
    assert one(ana, "SELECT turn FROM oqw.game WHERE id = %s", game) == 1
    assert admin.execute("SELECT x, y FROM oqw.game WHERE id = %s", (game,)).fetchone() != (x, y)


def test_an_unknown_direction_is_refused(ana):
    game = one(ana, "SELECT oqw.start(7)")
    with pytest.raises(errors.RaiseException, match="Unknown direction"):
        ana.execute("SELECT oqw.play(%s, 'up')", (game,))


def test_a_player_sees_only_their_own_games(ana, beto):
    hers, his = one(ana, "SELECT oqw.start(11)"), one(beto, "SELECT oqw.start(12)")
    assert {row[0] for row in ana.execute("SELECT DISTINCT owner FROM oqw.game")} == {"ana"}
    assert one(beto, "SELECT count(*) FROM oqw.game WHERE id = %s", hers) == 0
    assert one(beto, "SELECT count(*) FROM oqw.game WHERE id = %s", his) == 1


def test_a_player_cannot_play_look_at_or_delete_the_game_of_another(ana, beto):
    hers = one(ana, "SELECT oqw.start(11)")
    for query in ("SELECT oqw.play(%s, 'e')", "SELECT oqw.look(%s)"):
        with pytest.raises(errors.InsufficientPrivilege, match="no game"):
            beto.execute(query, (hers,))
    assert beto.execute("DELETE FROM oqw.game WHERE id = %s", (hers,)).rowcount == 0
    assert ana.execute("DELETE FROM oqw.game WHERE id = %s", (hers,)).rowcount == 1


@pytest.mark.parametrize("cheat", [
    "SELECT * FROM oqw.tile",                         # see through walls
    "SELECT * FROM oqw.monster",                      # see every monster
    "SELECT seed FROM oqw.game",                      # know the dice in advance
    "SELECT sx, sy FROM oqw.game",                    # know where the stairs are
    "UPDATE oqw.game SET hp = 999",                   # heal
    "UPDATE oqw.game SET status = 'won'",             # win
    "INSERT INTO oqw.game (seed, owner) VALUES (1, 'beto')",
    "SELECT oqw.move(1, 'e')",                        # go around the owner check
    "SELECT oqw.build_level(1)",
    "SELECT * FROM oqw.distances(1, 1, 1)",
])
def test_cheating_with_plain_sql_is_refused_by_the_database(ana, cheat):
    one(ana, "SELECT oqw.start(5)")
    with pytest.raises(errors.InsufficientPrivilege):
        ana.execute(cheat)


def test_the_hall_of_fame_shows_everybody_but_only_the_score(ana, beto):
    one(ana, "SELECT oqw.start(21)")
    one(beto, "SELECT oqw.start(22)")
    hall = ana.execute("SELECT * FROM oqw.hall")
    assert [column.name for column in hall.description] == ["player", "status", "depth", "kills", "turn"]
    assert {row[0] for row in hall} >= {"ana", "beto"}


def test_monsters_come_for_the_player_and_hurt(admin, ana):
    game = one(ana, "SELECT oqw.start(3)")
    nearest = ("SELECT min(s.d) FROM oqw.game p CROSS JOIN oqw.distances(p.id, p.x, p.y, 1000) s "
               "JOIN oqw.monster m ON m.game = p.id AND m.x = s.x AND m.y = s.y WHERE p.id = %s")
    one(ana, "SELECT oqw.play(%s, '.')", game)
    before = one(admin, nearest, game)
    for _ in range(40):
        screen = one(ana, "SELECT oqw.play(%s, '.')", game)
        if "hits you" in screen:
            break
    assert before is not None and before > 1
    assert "hits you" in screen
    assert one(ana, "SELECT hp FROM oqw.game WHERE id = %s", game) < 30


def test_two_monsters_never_stand_on_one_tile(admin, ana):
    game = one(ana, "SELECT oqw.start(3)")
    for _ in range(30):
        one(ana, "SELECT oqw.play(%s, '.')", game)
        assert one(admin, "SELECT count(*) - count(DISTINCT (x, y)) FROM oqw.monster WHERE game = %s", game) == 0


def test_every_turn_is_announced_on_the_watch_channel(ana, beto):
    game = one(ana, "SELECT oqw.start(7)")
    key = one(ana, "SELECT watch_key FROM oqw.game WHERE id = %s", game)
    beto.execute(f'LISTEN "oqw_{key}"')
    screen = one(ana, "SELECT oqw.play(%s, '.')", game)
    notices = list(beto.notifies(timeout=3, stop_after=1))
    assert len(notices) == 1 and notices[0].payload == screen


def test_the_bot_plays_whole_games_to_an_end_seeing_only_the_screen(admin, ana):
    results = {}
    for seed in (1, 2, 3, 4, 5, 6):
        game = one(ana, "SELECT oqw.start(%s)", seed)
        last = bot.play(ana, game)
        assert "[DEAD]" in last or "[WON]" in last, f"seed {seed} did not end:\n{last}"
        results[seed] = admin.execute("SELECT status, depth, kills, turn FROM oqw.game WHERE id = %s", (game,)).fetchone()
        # The player never ends inside rock.
        assert one(admin, "SELECT wall FROM oqw.game p JOIN oqw.tile t ON t.game = p.id AND t.x = p.x AND t.y = p.y WHERE p.id = %s", game) is False
    print(results)
    assert any(status == "won" for status, *_ in results.values()), results
    assert any(depth >= 2 for _, depth, *_ in results.values())


def test_the_same_seed_and_the_same_moves_give_the_same_game(ana, beto):
    # The dice depend on the seed, the turn and the number of the monster on its level, and on nothing else:
    # not on the clock, not on who plays, not on what the database did before.
    first, second = one(ana, "SELECT oqw.start(3)"), one(beto, "SELECT oqw.start(3)")
    assert bot.play(ana, first) == bot.play(beto, second)


def test_a_finished_game_does_not_move_any_more(ana):
    game = one(ana, "SELECT oqw.start(1)")
    last = bot.play(ana, game)
    turn = one(ana, "SELECT turn FROM oqw.game WHERE id = %s", game)
    assert one(ana, "SELECT oqw.play(%s, 'e')", game) == last
    assert one(ana, "SELECT turn FROM oqw.game WHERE id = %s", game) == turn
