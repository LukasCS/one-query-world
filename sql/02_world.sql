-- The rules of the world. Every rule is SQL: the client only sends "move north" and prints what comes back.

-- A random number between 0 and 1 that depends only on its arguments. The same seed always builds the same
-- dungeon and rolls the same dice, on every computer, which random() cannot promise.
CREATE FUNCTION oqw.rnd(seed int, a int, b int DEFAULT 0, c int DEFAULT 0) RETURNS float8
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT (('x' || substr(md5(seed || ':' || a || ':' || b || ':' || c), 1, 8))::bit(32)::bigint & 2147483647) / 2147483648.0
$$;

CREATE FUNCTION oqw.monster_name(kind char) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE kind WHEN 'r' THEN 'rat' WHEN 'g' THEN 'goblin' ELSE 'troll' END
$$;

-- Pathfinding. How many steps is every tile away from (fx, fy), walking around walls?
-- A recursive query: start with the one tile at distance 0, then again and again add the free neighbours of
-- what was found in the round before. Monsters smell the player up to `far` steps away.
-- The map is read from the table once, as an array with one true/false per tile (tile x, y is element
-- y * 40 + x + 1; the border is always rock, so a step never leaves the map). An earlier version joined the
-- table in every round. That was fast until PostgreSQL analysed the table: a game created after that has an id
-- the statistics do not know, the planner expected 1 tile instead of 800, chose a plan that read all tiles of
-- the game in every round, and a turn went from 8 ms to 600 ms.
CREATE FUNCTION oqw.distances(g int, fx int, fy int, far int DEFAULT 12)
RETURNS TABLE (x int, y int, d int) LANGUAGE sql STABLE AS $$
    WITH RECURSIVE map AS MATERIALIZED (
        SELECT array_agg(NOT t.wall ORDER BY t.y, t.x) AS open FROM oqw.tile t WHERE t.game = g
    ),
    walk (x, y, d) AS (
        SELECT fx, fy, 0
        UNION
        SELECT w.x + step.dx, w.y + step.dy, w.d + 1
        FROM walk w
        CROSS JOIN map
        CROSS JOIN (VALUES (1, 0), (-1, 0), (0, 1), (0, -1)) AS step (dx, dy)
        WHERE w.d < far AND map.open[(w.y + step.dy) * 40 + w.x + step.dx + 1]
    )
    SELECT walk.x, walk.y, min(walk.d) FROM walk GROUP BY walk.x, walk.y
$$;

-- Field of view. A tile is visible when it is at most 8 tiles away and no wall stands on the straight line
-- between the player and the tile. The line is walked with generate_series, one sample per step.
-- The tiles near the player are read from the table once (MATERIALIZED); every sample on every line is then
-- looked up in that small set. An earlier version asked the table again for each of the about 190 lines, and
-- got slower the more old row versions the table held.
CREATE FUNCTION oqw.visible(g int) RETURNS TABLE (x int, y int) LANGUAGE sql STABLE AS $$
    WITH near AS MATERIALIZED (
        SELECT t.x, t.y, t.wall, p.x AS px, p.y AS py, greatest(abs(t.x - p.x), abs(t.y - p.y)) AS steps
        FROM oqw.game p
        JOIN oqw.tile t ON t.game = p.id
        WHERE p.id = g
          AND (t.x - p.x) * (t.x - p.x) + (t.y - p.y) * (t.y - p.y) <= 64
    ),
    sample AS MATERIALIZED (
        SELECT a.x, a.y,
               a.px + round((a.x - a.px) * s.i::numeric / a.steps)::int AS sx,
               a.py + round((a.y - a.py) * s.i::numeric / a.steps)::int AS sy
        FROM near a
        CROSS JOIN LATERAL generate_series(1, a.steps - 1) AS s (i)
    ),
    blocked AS MATERIALIZED (
        SELECT DISTINCT sample.x, sample.y
        FROM sample
        JOIN near w ON w.x = sample.sx AND w.y = sample.sy
        WHERE w.wall
    )
    SELECT near.x, near.y
    FROM near
    LEFT JOIN blocked ON blocked.x = near.x AND blocked.y = near.y
    WHERE blocked.x IS NULL
$$;

-- The whole screen as one text, from one query.
-- @ you   # rock   . floor you see   , floor you remember   > stairs   r g T monsters you see
CREATE FUNCTION oqw.render(g int) RETURNS text LANGUAGE sql STABLE AS $$
    -- MATERIALIZED: the visible tiles are computed once and then joined, whatever the planner believes
    -- about the size of the tables.
    WITH p AS MATERIALIZED (SELECT * FROM oqw.game WHERE id = g),
    vis AS MATERIALIZED (SELECT v.x, v.y FROM oqw.visible(g) v),
    cell AS (
        SELECT t.x, t.y,
               CASE WHEN t.x = p.x AND t.y = p.y THEN '@'
                    WHEN m.kind IS NOT NULL AND vis.x IS NOT NULL THEN m.kind::text
                    WHEN NOT t.seen AND vis.x IS NULL THEN ' '
                    WHEN t.x = p.sx AND t.y = p.sy THEN '>'
                    WHEN t.wall THEN '#'
                    WHEN vis.x IS NOT NULL THEN '.'
                    ELSE ','
               END AS ch
        FROM p
        JOIN oqw.tile t ON t.game = p.id
        LEFT JOIN vis ON vis.x = t.x AND vis.y = t.y
        LEFT JOIN oqw.monster m ON m.game = p.id AND m.x = t.x AND m.y = t.y
    ),
    line AS (SELECT cell.y, string_agg(cell.ch, '' ORDER BY cell.x) AS txt FROM cell GROUP BY cell.y)
    SELECT (SELECT string_agg(line.txt, E'\n' ORDER BY line.y) FROM line)
           || E'\n' || format('Depth %s/3   HP %s/%s   Kills %s   Turn %s   %s', p.depth, greatest(p.hp, 0), p.max_hp, p.kills, p.turn,
                              CASE p.status WHEN 'dead' THEN '[DEAD]' WHEN 'won' THEN '[WON]' ELSE '' END)
           || E'\n' || p.message
    FROM p
$$;

-- Builds the level a game is on: a cave, the player, the stairs and the monsters.
CREATE FUNCTION oqw.build_level(g int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_seed  int;
    v_depth int;
    attempt int := 0;
    px      int;
    py      int;
    floors  int;
BEGIN
    SELECT seed, depth INTO v_seed, v_depth FROM oqw.game WHERE id = g;
    LOOP
        attempt := attempt + 1;
        DELETE FROM oqw.monster WHERE game = g;
        DELETE FROM oqw.tile WHERE game = g;

        -- 1. Noise: 42 % of the tiles are rock, and so is the border.
        INSERT INTO oqw.tile (game, x, y, wall)
        SELECT g, gx, gy, gx IN (0, 39) OR gy IN (0, 19) OR oqw.rnd(v_seed, v_depth * 100 + attempt, gx, gy) < 0.42
        FROM generate_series(0, 39) AS gx, generate_series(0, 19) AS gy;

        -- 2. Four rounds of smoothing turn the noise into caves: a tile becomes rock when 5 or more of the 9
        --    tiles around it are rock. One UPDATE changes all 800 tiles at once, each from the state before.
        FOR round IN 1..4 LOOP
            -- The count is computed once (MATERIALIZED) and the neighbours are found by equality on the primary
            -- key. An earlier version joined with BETWEEN inside a subquery; with empty table statistics the
            -- planner ran that subquery again for every tile and one level took minutes instead of 30 ms.
            WITH n AS MATERIALIZED (
                SELECT a.x, a.y, 9 - count(b.x) FILTER (WHERE NOT b.wall) AS walls
                FROM oqw.tile a
                CROSS JOIN generate_series(-1, 1) AS ox
                CROSS JOIN generate_series(-1, 1) AS oy
                LEFT JOIN oqw.tile b ON b.game = g AND b.x = a.x + ox AND b.y = a.y + oy
                WHERE a.game = g
                GROUP BY a.x, a.y
            )
            UPDATE oqw.tile t SET wall = n.walls >= 5
            FROM n
            WHERE t.game = g AND t.x = n.x AND t.y = n.y;
        END LOOP;

        -- 3. The player starts on the floor tile nearest to the left middle.
        SELECT t.x, t.y INTO px, py FROM oqw.tile t WHERE t.game = g AND NOT t.wall ORDER BY abs(t.x - 6) + abs(t.y - 10), t.x, t.y LIMIT 1;

        IF px IS NOT NULL THEN
            -- 4. Flood fill from the player. Caves that cannot be reached are filled with rock, so that the
            --    stairs and every monster can always be reached.
            WITH RECURSIVE map AS MATERIALIZED (
                SELECT array_agg(NOT t.wall ORDER BY t.y, t.x) AS open FROM oqw.tile t WHERE t.game = g
            ),
            reach (x, y) AS (
                SELECT px, py
                UNION
                SELECT r.x + step.dx, r.y + step.dy
                FROM reach r
                CROSS JOIN map
                CROSS JOIN (VALUES (1, 0), (-1, 0), (0, 1), (0, -1)) AS step (dx, dy)
                WHERE map.open[(r.y + step.dy) * 40 + r.x + step.dx + 1]
            )
            UPDATE oqw.tile t SET wall = true
            WHERE t.game = g AND NOT t.wall
              AND t.y * 40 + t.x <> ALL (ARRAY(SELECT r.y * 40 + r.x FROM reach r));
            SELECT count(*) INTO floors FROM oqw.tile t WHERE t.game = g AND NOT t.wall;
        END IF;

        -- A cave that came out too small is thrown away and built again from other noise.
        EXIT WHEN floors >= 220;
        IF attempt >= 40 THEN
            RAISE EXCEPTION 'No playable cave for seed % at depth %', v_seed, v_depth;
        END IF;
    END LOOP;

    -- 5. The stairs: the floor tile farthest from the player.
    UPDATE oqw.game SET x = px, y = py, sx = far.x, sy = far.y
    FROM (SELECT t.x, t.y FROM oqw.tile t WHERE t.game = g AND NOT t.wall ORDER BY abs(t.x - px) + abs(t.y - py) DESC, t.x, t.y LIMIT 1) far
    WHERE id = g;

    -- 6. Monsters: more of them and stronger ones on deeper levels, never close to the start.
    INSERT INTO oqw.monster (game, n, x, y, kind, hp)
    SELECT g, pick.n, pick.x, pick.y, k.kind, CASE k.kind WHEN 'r' THEN 3 WHEN 'g' THEN 6 ELSE 12 END
    FROM (SELECT t.x, t.y,
                 row_number() OVER (ORDER BY oqw.rnd(v_seed, v_depth, t.x, t.y + 1000)) AS n,
                 oqw.rnd(v_seed, v_depth, t.x + 1000, t.y) AS roll
          FROM oqw.tile t
          JOIN oqw.game p ON p.id = t.game
          WHERE t.game = g AND NOT t.wall AND abs(t.x - px) + abs(t.y - py) > 8 AND (t.x, t.y) <> (p.sx, p.sy)) pick
    CROSS JOIN LATERAL (SELECT CASE WHEN pick.roll < 0.6 - v_depth * 0.1 THEN 'r'
                                    WHEN pick.roll < 0.95 - v_depth * 0.05 THEN 'g'
                                    ELSE 'T' END AS kind) k
    WHERE pick.n <= 3 + v_depth * 2;

    UPDATE oqw.tile t SET seen = true
    WHERE t.game = g AND t.y * 40 + t.x = ANY (ARRAY(SELECT v.y * 40 + v.x FROM oqw.visible(g) v));
END
$$;

CREATE FUNCTION oqw.new_game(seed int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    g int;
BEGIN
    INSERT INTO oqw.game (seed, message) VALUES (seed, 'You wake up in a cave. Find the stairs (>) three times to get out.') RETURNING id INTO g;
    PERFORM oqw.build_level(g);
    RETURN g;
END
$$;

-- One turn. dir is n, s, e, w or '.' (wait). Gives back the new screen.
CREATE FUNCTION oqw.move(g int, dir text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    p      oqw.game%ROWTYPE;
    dx     int := 0;
    dy     int := 0;
    tx     int;
    ty     int;
    foe    oqw.monster%ROWTYPE;
    m      record;
    best   record;
    hit    int;
    note   text := '';
    scent  int[];
    screen text;
BEGIN
    -- FOR UPDATE: two clients that send a move for the same game at the same moment take turns.
    SELECT * INTO p FROM oqw.game WHERE id = g FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'There is no game % for player %', g, current_user;
    END IF;
    IF p.status <> 'playing' THEN
        RETURN oqw.render(g);
    END IF;

    CASE lower(dir)
        WHEN 'n' THEN dy := -1;
        WHEN 's' THEN dy := 1;
        WHEN 'w' THEN dx := -1;
        WHEN 'e' THEN dx := 1;
        WHEN '.' THEN NULL;
        ELSE RAISE EXCEPTION 'Unknown direction "%". Use n, s, e, w or . to wait', dir;
    END CASE;
    tx := p.x + dx;
    ty := p.y + dy;

    -- Walking into rock costs no turn.
    IF EXISTS (SELECT 1 FROM oqw.tile t WHERE t.game = g AND t.x = tx AND t.y = ty AND t.wall) THEN
        UPDATE oqw.game SET message = 'The rock does not move.' WHERE id = g;
        RETURN oqw.render(g);
    END IF;

    SELECT * INTO foe FROM oqw.monster mo WHERE mo.game = g AND mo.x = tx AND mo.y = ty;
    IF FOUND THEN
        -- Walking into a monster is an attack.
        hit := 3 + floor(oqw.rnd(p.seed, p.turn, 1) * 3)::int;
        IF foe.hp <= hit THEN
            DELETE FROM oqw.monster WHERE id = foe.id;
            p.kills := p.kills + 1;
            note := format('You kill the %s.', oqw.monster_name(foe.kind));
        ELSE
            UPDATE oqw.monster SET hp = hp - hit WHERE id = foe.id;
            note := format('You hit the %s for %s.', oqw.monster_name(foe.kind), hit);
        END IF;
    ELSE
        p.x := tx;
        p.y := ty;
    END IF;

    IF p.x = p.sx AND p.y = p.sy THEN
        IF p.depth >= 3 THEN
            p.status := 'won';
            note := 'You climb out into the daylight. You win.';
        ELSE
            UPDATE oqw.game SET depth = depth + 1, kills = p.kills, hp = least(max_hp, p.hp + 10) WHERE id = g;
            PERFORM oqw.build_level(g);
            SELECT * INTO p FROM oqw.game WHERE id = g;
            note := 'You go down the stairs. The air gets colder.';
        END IF;
    ELSE
        -- The monsters' turn. First the scent map: the distance of every tile to the player, as an array with
        -- one number per tile (tile x, y is element y * 40 + x + 1). It lives only for this turn, so a turn
        -- changes a handful of rows. An earlier version wrote it into a column of oqw.tile, which left about
        -- 1,600 dead row versions behind in every turn.
        SELECT array_agg(s.d ORDER BY cell.i) INTO scent
        FROM generate_series(0, 799) AS cell (i)
        LEFT JOIN oqw.distances(g, p.x, p.y) s ON s.y * 40 + s.x = cell.i;

        -- Monsters move one after the other, nearest first, so that two never want the same tile.
        FOR m IN
            SELECT mo.id, mo.n, mo.x, mo.y, mo.kind, scent[mo.y * 40 + mo.x + 1] AS here
            FROM oqw.monster mo
            WHERE mo.game = g AND scent[mo.y * 40 + mo.x + 1] IS NOT NULL
            ORDER BY scent[mo.y * 40 + mo.x + 1], mo.n
        LOOP
            IF m.here = 1 THEN
                hit := CASE m.kind WHEN 'r' THEN 1 WHEN 'g' THEN 2 ELSE 3 END
                       + CASE WHEN oqw.rnd(p.seed, p.turn, m.n) < 0.3 THEN 1 ELSE 0 END;
                p.hp := p.hp - hit;
                note := note || format(' The %s hits you for %s.', oqw.monster_name(m.kind), hit);
            ELSE
                -- One step downhill on the scent map, onto a tile no other monster stands on.
                SELECT m.x + step.dx AS x, m.y + step.dy AS y INTO best
                FROM (VALUES (1, 0), (-1, 0), (0, 1), (0, -1)) AS step (dx, dy)
                WHERE scent[(m.y + step.dy) * 40 + m.x + step.dx + 1] < m.here
                  AND NOT EXISTS (SELECT 1 FROM oqw.monster o WHERE o.game = g AND o.x = m.x + step.dx AND o.y = m.y + step.dy)
                ORDER BY scent[(m.y + step.dy) * 40 + m.x + step.dx + 1], oqw.rnd(p.seed, p.turn, m.n, step.dx * 10 + step.dy)
                LIMIT 1;
                IF FOUND THEN
                    UPDATE oqw.monster SET x = best.x, y = best.y WHERE id = m.id;
                END IF;
            END IF;
        END LOOP;

        -- A quiet moment heals: 1 point every fourth turn in which nothing hit you.
        IF note NOT LIKE '%hits you%' AND p.turn % 4 = 3 THEN
            p.hp := least(p.max_hp, p.hp + 1);
        END IF;

        IF p.hp <= 0 AND p.status = 'playing' THEN
            p.status := 'dead';
            note := note || ' You die.';
        END IF;
    END IF;

    UPDATE oqw.game
    SET x = p.x, y = p.y, hp = p.hp, kills = p.kills, status = p.status, turn = turn + 1, message = trim(note)
    WHERE id = g;
    -- ARRAY(...) makes the visible tiles one value that is computed once, before the tiles are read.
    UPDATE oqw.tile t SET seen = true
    WHERE t.game = g AND NOT t.seen AND t.y * 40 + t.x = ANY (ARRAY(SELECT v.y * 40 + v.x FROM oqw.visible(g) v));

    screen := oqw.render(g);
    -- Everybody who listens on this channel gets the new screen when the turn is committed.
    PERFORM pg_notify('oqw_' || p.watch_key, screen);
    RETURN screen;
END
$$;
