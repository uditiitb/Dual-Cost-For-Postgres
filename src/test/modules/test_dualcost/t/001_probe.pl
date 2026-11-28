
# Copyright (c) 2026, PostgreSQL Global Development Group

# Accuracy of the DualCost buffer-residency probe (BufferResidencySample),
# checked against pg_buffercache at controlled residency levels.  A server
# restart empties shared_buffers; pg_prewarm loads chosen blocks.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->append_conf(
	'postgresql.conf', qq(
shared_buffers = 128MB
autovacuum = off
));
$node->start;

$node->safe_psql(
	'postgres', q(
CREATE EXTENSION test_dualcost;
CREATE EXTENSION pg_buffercache;
CREATE EXTENSION pg_prewarm;
-- two uncompressed 3000-byte rows per page: 4000 rows = 2000 pages
CREATE TABLE t (id int, pad text);
ALTER TABLE t ALTER COLUMN pad SET STORAGE PLAIN;
INSERT INTO t SELECT g, repeat('x', 3000) FROM generate_series(1, 4000) g;
CHECKPOINT;
));

my $nblocks =
  $node->safe_psql('postgres', "SELECT pg_relation_size('t') / 8192");
cmp_ok($nblocks, '>=', 1900, "test table has about 2000 pages ($nblocks)");

# Exact resident fraction of t's main fork, from pg_buffercache.
sub truth
{
	return $node->safe_psql(
		'postgres', q(
SELECT count(*)::float8 / (pg_relation_size('t') / 8192)
FROM pg_buffercache
WHERE relfilenode = pg_relation_filenode('t') AND relforknumber = 0
  AND reldatabase = (SELECT oid FROM pg_database
                     WHERE datname = current_database())));
}

# Returns (estimate, lower_bound) for the given sample size.
sub probe
{
	my ($n) = @_;
	my $r = $node->safe_psql('postgres',
		"SELECT estimate, lower_bound FROM dualcost_probe('t', $n)");
	return split(/\|/, $r);
}

# Checks one residency level: exact mode equals the truth, sampled mode is
# close to it, and the lower bound never exceeds the estimate.
sub check_level
{
	my ($label) = @_;
	my $t = truth();
	my ($ex_est, $ex_lo) = probe(100000);
	cmp_ok(abs($ex_est - $t), '<', 1e-9, "$label: exact probe = truth ($t)");
	cmp_ok(abs($ex_lo - $ex_est), '<', 1e-9,
		"$label: exact lower bound = estimate");

	my ($est, $lo) = probe(512);
	cmp_ok(abs($est - $t), '<=', 0.1,
		"$label: sampled estimate $est within 0.1 of truth $t");
	cmp_ok($lo, '<=', $est, "$label: lower bound $lo <= estimate $est");
	return ($t, $est, $lo);
}

# 1. Cold: nothing of t is cached after a restart.
$node->restart;
my ($est, $lo) = probe(64);
is($est, '0', 'cold: estimate is 0');
is($lo, '0', 'cold: lower bound is 0');
check_level('cold');

# 2. First half read by a TID range scan.
$node->restart;
$node->safe_psql(
	'postgres', q(
SET enable_seqscan = off;
SELECT count(*) FROM t WHERE ctid < '(1000,0)';
));
my ($t) = check_level('half');
cmp_ok(abs($t - 0.5), '<', 0.02, "half: truth is about 0.5 ($t)");

# 3. About 90% of blocks prewarmed at random.
$node->restart;
$node->safe_psql(
	'postgres', q(
SELECT setseed(0.42);
SELECT count(pg_prewarm('t', 'buffer', 'main', b, b))
FROM generate_series(0, pg_relation_size('t') / 8192 - 1) b
WHERE random() < 0.9;
));
($t) = check_level('ninety');
cmp_ok(abs($t - 0.9), '<', 0.05, "ninety: truth is about 0.9 ($t)");

# 4. Fully cached.
$node->safe_psql('postgres', 'SELECT count(*) FROM t');
check_level('full');
($est, $lo) = probe(256);
is($est, '1', 'full: estimate is 1');
cmp_ok($lo, '>', 0.9, "full: lower bound $lo > 0.9");

# 5. The lower bound stays in [0, estimate] over many calls, at a level
# where sampling noise is largest.
$node->restart;
$node->safe_psql(
	'postgres', q(
SET enable_seqscan = off;
SELECT count(*) FROM t WHERE ctid < '(1000,0)';
));
my $bad = $node->safe_psql(
	'postgres', q(
SELECT count(*) FROM generate_series(1, 300) i,
     LATERAL dualcost_probe('t', 64) p
WHERE p.lower_bound > p.estimate OR p.lower_bound < 0 OR p.estimate > 1));
is($bad, '0', 'lower bound never exceeds estimate over 300 calls');

# 6. Small relation: all blocks probed, so the result is exact.
$node->safe_psql('postgres',
	'CREATE TABLE small AS SELECT g FROM generate_series(1, 1000) g');
($est, $lo) = split(/\|/,
	$node->safe_psql('postgres',
		"SELECT estimate, lower_bound FROM dualcost_probe('small', 256)"));
is($est, '1', 'small table just written: exact estimate is 1');
is($lo, '1', 'small table just written: exact lower bound is 1');

# 7. Empty relation counts as fully cached; bad input is rejected.
$node->safe_psql('postgres', 'CREATE TABLE empty (a int)');
is( $node->safe_psql(
		'postgres', "SELECT estimate FROM dualcost_probe('empty', 16)"),
	'1',
	'empty table: estimate is 1');
my ($ret, $stdout, $stderr) =
  $node->psql('postgres', "SELECT dualcost_probe('t', 0)");
like($stderr, qr/must be positive/, 'nsamples = 0 is rejected');

$node->stop;
done_testing();
