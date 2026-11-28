--
-- DualCost: cache-aware choice between scan paths
--
-- Residency is forced with dualcost_force_resid so that results never depend
-- on what happens to be in the buffer cache.
--

SELECT setseed(0.42);
CREATE TABLE dc_t (id int, a int, pad text) WITH (autovacuum_enabled = off);
INSERT INTO dc_t
  SELECT g, (random() * 1000000)::int, repeat('x', 100)
  FROM generate_series(1, 200000) g;
CREATE INDEX dc_t_a ON dc_t (a);
-- statistics target 10000 samples 3M rows > 200k: ANALYZE reads every row,
-- so the estimates (and the test output) are deterministic
ALTER TABLE dc_t ALTER COLUMN a SET STATISTICS 10000;
VACUUM ANALYZE dc_t;
SET max_parallel_workers_per_gather = 0;

-- Returns the scan node chosen for the test query at forced residency r.
CREATE FUNCTION dc_scan(r float8) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  ln text;
BEGIN
  EXECUTE format('SET dualcost_force_resid = %s', r);
  FOR ln IN EXECUTE 'EXPLAIN (COSTS OFF) SELECT * FROM dc_t
                     WHERE a BETWEEN 1000 AND 2000 ORDER BY a'
  LOOP
    IF ln ~ ' Scan' THEN
      RETURN btrim(substring(ln FROM '([A-Za-z ]+Scan)'));
    END IF;
  END LOOP;
  RETURN NULL;
END $$;

--
-- 1. Default cost settings: stock already picks a bitmap heap scan, which
-- is safe when cold, so DualCost keeps it at any residency.
--
SET enable_dualcost = off;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;
SET enable_dualcost = on;
SET dualcost_force_resid = 0.0;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;

--
-- 2. random_page_cost = 1.1 (common SSD tuning): stock picks the plain
-- index scan, which avoids the Sort but reads heap pages one at a time --
-- fast when cached, very slow when cold.
--
SET random_page_cost = 1.1;
SET enable_dualcost = off;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;

-- Fully cached: identical to stock.
SET enable_dualcost = on;
SET dualcost_force_resid = 1.0;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;

-- Cold: the bitmap heap scan (prefetching) plus a Sort wins; the Sort path
-- carries the cold cost up to the final choice.
SET dualcost_force_resid = 0.0;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;

-- The same through a projection.
EXPLAIN (COSTS OFF)
SELECT id + 1 FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;

-- A disabled path is never chosen, however cold the table.
SET enable_bitmapscan = off;
EXPLAIN (COSTS OFF)
SELECT * FROM dc_t WHERE a BETWEEN 1000 AND 2000 ORDER BY a;
RESET enable_bitmapscan;

--
-- 3. Hysteresis (Schmitt trigger).  A small cold page cost puts the
-- breakeven between the index scan and bitmap scan + Sort near r = 0.85,
-- with a 0.5% band; dualcost_min_ratio = 1 keeps both paths.
--
SET dualcost_cold_page_cost = 0.17;
SET dualcost_min_ratio = 1.0;
SET dualcost_hysteresis = 0.005;
-- Going up from cold, the bitmap scan is kept just above the breakeven
-- (0.87) and given up only when the index scan is clearly better (0.95);
-- coming back down, the index scan is kept just below it (0.84).
SELECT r, dc_scan(r) AS hysteresis_on
FROM unnest(ARRAY[0.5, 0.87, 0.95, 0.84, 0.5]) AS r;

-- Without hysteresis the plan flips at the breakeven both ways.
SET dualcost_hysteresis = 0;
SELECT r, dc_scan(r) AS hysteresis_off
FROM unnest(ARRAY[0.5, 0.87, 0.95, 0.84, 0.5]) AS r;

--
-- 4. Small tables are not cold-costed and keep the stock plan.
--
RESET dualcost_cold_page_cost;
RESET dualcost_min_ratio;
SET dualcost_force_resid = 0.0;
CREATE TABLE dc_small AS SELECT g AS a FROM generate_series(1, 1000) g;
CREATE INDEX ON dc_small (a);
ANALYZE dc_small;
EXPLAIN (COSTS OFF) SELECT * FROM dc_small WHERE a < 10;

RESET ALL;
DROP FUNCTION dc_scan(float8);
DROP TABLE dc_t, dc_small;
