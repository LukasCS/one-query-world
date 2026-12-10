-- One-Query World: a roguelike whose rules live in the database.
-- This file: the tables. 02_world.sql: the rules. 03_security.sql: who may see what.

CREATE SCHEMA oqw;

-- One row per game. The player is the database role that started it.
CREATE TABLE oqw.game (
    id      serial PRIMARY KEY,
    owner   name NOT NULL DEFAULT current_user,
    seed    int  NOT NULL,
    depth   int  NOT NULL DEFAULT 1,
    x       int,
    y       int,
    sx      int,                       -- the stairs down
    sy      int,
    hp      int  NOT NULL DEFAULT 30,
    max_hp  int  NOT NULL DEFAULT 30,
    kills   int  NOT NULL DEFAULT 0,
    turn    int  NOT NULL DEFAULT 0,
    status  text NOT NULL DEFAULT 'playing' CHECK (status IN ('playing', 'dead', 'won')),
    message text NOT NULL DEFAULT '',
    watch_key text NOT NULL DEFAULT md5(gen_random_uuid()::text)   -- the name of the channel on which turns are announced
);

-- The map of the level a game is on: 40 by 20 tiles.
CREATE TABLE oqw.tile (
    game  int NOT NULL REFERENCES oqw.game ON DELETE CASCADE,
    x     int NOT NULL,
    y     int NOT NULL,
    wall  boolean NOT NULL,
    seen  boolean NOT NULL DEFAULT false,   -- the player has seen this tile at some time
    PRIMARY KEY (game, x, y)
);

CREATE TABLE oqw.monster (
    id   serial PRIMARY KEY,
    game int NOT NULL REFERENCES oqw.game ON DELETE CASCADE,
    -- The number of the monster on its level, 1, 2, 3 ... The dice use it. They must not use id: that number
    -- depends on how many monsters this database has ever made, and the same seed would play differently.
    n    int NOT NULL,
    x    int NOT NULL,
    y    int NOT NULL,
    hp   int NOT NULL,
    kind char(1) NOT NULL CHECK (kind IN ('r', 'g', 'T')),
    -- Two monsters can never stand on one tile. The check waits until the end of the statement.
    CONSTRAINT one_monster_per_tile UNIQUE (game, x, y) DEFERRABLE INITIALLY DEFERRED
);
