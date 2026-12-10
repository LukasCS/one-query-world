-- Who may see and do what. Players are database roles, and the database itself keeps their games apart and
-- keeps them from cheating. None of this is in the client: a player with psql and bad intentions gets no further
-- than a player with the game client.

CREATE ROLE player NOLOGIN;
GRANT USAGE ON SCHEMA oqw TO player;

-- 1. Row level security: a player sees only the games that carry the name of their own role.
--    There is no "WHERE owner = ..." in a query that somebody could forget.
ALTER TABLE oqw.game ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_games ON oqw.game USING (owner = current_user);

-- 2. Column rights: even of their own game a player may read only what is on the screen anyway.
--    Not the seed (it would tell every future dice roll) and not the place of the stairs.
GRANT SELECT (id, owner, depth, hp, max_hp, kills, turn, status, message, watch_key) ON oqw.game TO player;
GRANT DELETE ON oqw.game TO player;

-- 3. No rights at all on the map and the monsters. A player who could read oqw.tile would see through walls.
--    (Nothing is granted on oqw.tile and oqw.monster, so there is nothing to write here.)

-- 4. The rules run with the rights of their owner (SECURITY DEFINER), so they may write what players may not.
--    Row level security does not apply to the owner of a table, therefore every door first checks that the game
--    belongs to the caller. session_user is the role that logged in; inside a SECURITY DEFINER function
--    current_user would be the owner of the function.
CREATE FUNCTION oqw.assert_mine(g int) RETURNS void LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM oqw.game WHERE id = g AND owner = session_user) THEN
        RAISE EXCEPTION 'There is no game % for player %', g, session_user USING ERRCODE = 'insufficient_privilege';
    END IF;
END
$$;

-- The three doors for players. search_path is fixed so that a player cannot slip an own function named like
-- one of ours in front of it.
-- jit = off: with many games in the tables the planner's cost estimate crosses the threshold of the JIT compiler,
-- and every turn then spent 30 ms compiling queries that run in 2 ms (measured: a turn 60 ms with JIT, 8 ms without).
CREATE FUNCTION oqw.start(seed int) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = oqw, pg_temp SET jit = off AS $$
DECLARE
    g int;
BEGIN
    g := oqw.new_game(seed);
    UPDATE oqw.game SET owner = session_user WHERE id = g;
    RETURN g;
END
$$;

CREATE FUNCTION oqw.play(g int, dir text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = oqw, pg_temp SET jit = off AS $$
BEGIN
    PERFORM oqw.assert_mine(g);
    RETURN oqw.move(g, dir);
END
$$;

CREATE FUNCTION oqw.look(g int) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = oqw, pg_temp SET jit = off AS $$
BEGIN
    PERFORM oqw.assert_mine(g);
    RETURN oqw.render(g);
END
$$;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA oqw FROM PUBLIC;
GRANT EXECUTE ON FUNCTION oqw.start(int), oqw.play(int, text), oqw.look(int) TO player;

-- 5. The hall of fame is public on purpose. A view runs with the rights of its owner, so it shows the games of
--    everybody, but only these five columns of them.
CREATE VIEW oqw.hall AS
    SELECT owner AS player, status, depth, kills, turn
    FROM oqw.game
    ORDER BY (status = 'won') DESC, depth DESC, kills DESC, turn;
GRANT SELECT ON oqw.hall TO player;

-- 6. Watching. Every turn is announced with NOTIFY on a channel named after the watch key of the game, 32 random
--    characters. Any role may LISTEN to any channel in PostgreSQL, so the name of the channel is the key:
--    a player gives it to the friends who may watch.
