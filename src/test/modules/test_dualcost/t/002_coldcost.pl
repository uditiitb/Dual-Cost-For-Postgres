
# Copyright (c) 2026, PostgreSQL Global Development Group

# Phase 1 checks for DualCost cold costing of sequential, index and bitmap
# heap scans.  The census trace emitted by add_path at DEBUG1 is the
# observable: it shows every cold-costed candidate path before pruning.
#
#  - all three scan types get a cold cost above their hot cost;
#  - the seq-scan cold extra matches its formula exactly;
#  - on an uncorrelated layout, a plain index scan is riskier (larger
#    cold/hot ratio) than the bitmap scan for the same range;
#  - small tables, parameterized paths and temp tables are handled as
#    specified;
#  - dualcost_force_resid overrides the probe;
#  - with the table fully cached, turning the feature on changes no plan.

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
max_parallel_workers_per_gather = 0
));
$node->start;

$node->safe_psql(
	'postgres', q(
SELECT setseed(0.42);
CREATE TABLE t_rand AS
  SELECT g AS id, (random() * 1000000)::int AS a, repeat('x', 100) AS pad
  FROM generate_series(1, 200000) g;
CREATE TABLE t_corr AS
  SELECT g AS id, g * 5 AS a, repeat('x', 100) AS pad
  FROM generate_series(1, 200000) g;
CREATE INDEX t_rand_a ON t_rand (a);
CREATE INDEX t_corr_a ON t_corr (a);
CREATE TABLE small (id int, a int);
INSERT INTO small SELECT g, g FROM generate_series(1, 1000) g;
CREATE INDEX small_a ON small (a);
VACUUM ANALYZE t_rand, t_corr, small;
));

my $pages = $node->safe_psql('postgres',
	"SELECT relpages FROM pg_class WHERE relname = 't_rand'");
cmp_ok($pages, '>', 1000, "t_rand has $pages pages");

# Runs EXPLAIN with the feature on and returns the parsed census lines.
sub census
{
	my ($query, $settings) = @_;
	$settings //= '';
	my ($ret, $stdout, $stderr) = $node->psql(
		'postgres', qq(
SET enable_dualcost = on;
SET client_min_messages = debug1;
$settings
EXPLAIN (COSTS OFF) $query;
));
	is($ret, 0, "EXPLAIN ran: $query");
	my @rows;
	while ($stderr =~
		/dualcost: rel=(\d+) type=(\w+) index=(\d+) sorted=(\d) rows=(\S+) total=(\S+) cold=(\S+) resid_lo=(\S+)/g
	  )
	{
		push @rows,
		  {
			rel => $1,
			type => $2,
			index => $3,
			sorted => $4,
			rows => $5,
			total => $6,
			cold => $7,
			resid => $8
		  };
	}
	return @rows;
}

sub first_of
{
	my ($type, @rows) = @_;
	my @m = grep { $_->{type} eq $type } @rows;
	return $m[0];
}

my $range = 'SELECT * FROM t_rand WHERE a BETWEEN 1000 AND 31000';

# 1. All three scan types are cold-costed, cold > hot, resid forced.
my @c = census($range, 'SET dualcost_force_resid = 0.25;');
for my $type (qw(seq index bitmap))
{
	my $p = first_of($type, @c);
	ok(defined $p, "range query: $type path is cold-costed");
	next unless defined $p;
	cmp_ok($p->{cold}, '>', $p->{total}, "$type: cold $p->{cold} > hot $p->{total}");
	is($p->{resid}, '0.2500', "$type: forced residency is used");
}

# 2. Seq-scan cold extra = cold_page_cost * pages / seq_depth.
my $seq = first_of('seq', @c);
my $expect = 100.0 * $pages / 64;
cmp_ok(abs(($seq->{cold} - $seq->{total}) - $expect),
	'<', 0.02, "seq cold extra matches formula ($expect)");

# Changing the constants moves the cold cost as the formula says.
@c = census($range,
	'SET dualcost_cold_page_cost = 10; SET dualcost_seq_depth = 1;');
$seq = first_of('seq', @c);
cmp_ok(abs(($seq->{cold} - $seq->{total}) - 10.0 * $pages),
	'<', 0.02, 'seq cold extra follows dualcost_cold_page_cost/seq_depth');

# 3. Uncorrelated layout: plain index scan is riskier than bitmap scan.
@c = census($range);
my $idx = first_of('index', @c);
my $bmp = first_of('bitmap', @c);
my $r_idx = $idx->{cold} / $idx->{total};
my $r_bmp = $bmp->{cold} / $bmp->{total};
cmp_ok($r_idx, '>', $r_bmp,
	sprintf('t_rand: index cold/hot %.2f > bitmap cold/hot %.2f', $r_idx, $r_bmp));
cmp_ok($idx->{cold}, '>', $bmp->{cold}, 't_rand: index is worse than bitmap when cold');

# Raising the index overlap depth (as index prefetching would) cuts the
# index path's cold extra.
my @c2 = census($range, 'SET dualcost_index_depth = 16;');
my $idx2 = first_of('index', @c2);
cmp_ok($idx2->{cold} - $idx2->{total}, '<', ($idx->{cold} - $idx->{total}) / 4,
	'dualcost_index_depth = 16 shrinks index cold extra');

# 4. Correlated layout: index fetches are near-sequential, so the index
# path's cold/hot ratio is far smaller than on the random layout.
@c = census('SELECT * FROM t_corr WHERE a BETWEEN 1000 AND 151000');
my $cidx = first_of('index', @c);
ok(defined $cidx, 't_corr: index path is cold-costed');
cmp_ok($cidx->{cold} / $cidx->{total}, '<', $r_idx / 2,
	't_corr: index cold/hot ratio much smaller than on t_rand');

# 5. Tables below dualcost_min_pages get no cold cost; lowering the
# threshold turns it on.
@c = census('SELECT * FROM small WHERE a < 100');
is(scalar(@c), 0, 'small table: no cold cost by default');
@c = census('SELECT * FROM small WHERE a < 100', 'SET dualcost_min_pages = 0;');
ok(scalar(@c) > 0, 'small table: cold cost with dualcost_min_pages = 0');

# 6. Parameterized index paths (inner side of a nested loop) get no cold
# cost: every traced index path is unparameterized, so its row count is the
# full range estimate, never the per-loop estimate.
@c = census(
	'SELECT * FROM small s JOIN t_rand t ON t.a = s.a WHERE s.a < 50',
	'SET enable_hashjoin = off; SET enable_mergejoin = off;');
my @t_index =
  grep { $_->{type} eq 'index' && $_->{rows} < 100 } @c;
is(scalar(@t_index), 0, 'no cold cost on parameterized index paths');

# 7. The probe drives resid_lo when not forced: after a restart nothing is
# cached; after a full read everything is.
$node->restart;
@c = census($range);
$seq = first_of('seq', @c);
cmp_ok($seq->{resid}, '<', 0.05, "after restart: probed resid_lo $seq->{resid} ~ 0");
# (after VACUUM, count(*) would be an index-only scan and skip the heap)
$node->safe_psql('postgres',
	'SET enable_indexonlyscan = off; SET enable_bitmapscan = off; SELECT count(*) FROM t_rand'
);
@c = census($range);
$seq = first_of('seq', @c);
cmp_ok($seq->{resid}, '>', 0.9, "after full read: probed resid_lo $seq->{resid} > 0.9");

# 8. Temp tables use local buffers and are treated as fully cached.
my ($ret, $stdout, $stderr) = $node->psql(
	'postgres', q(
CREATE TEMP TABLE tmp AS SELECT g AS a, repeat('x', 100) AS pad
  FROM generate_series(1, 50000) g;
ANALYZE tmp;
SET enable_dualcost = on;
SET client_min_messages = debug1;
EXPLAIN (COSTS OFF) SELECT * FROM tmp WHERE a < 10;
));
like($stderr, qr/dualcost: .*type=seq .*resid_lo=1\.0000/,
	'temp table: resid_lo = 1');

# 9. With the table fully cached (residency 1) the feature changes no plan
# and no cost: the expected cost equals the hot cost, so DualCost picks what
# stock PostgreSQL picks.  (At lower residency Phase 2 may change plans;
# that is tested in src/test/regress/sql/dualcost.sql.)
my @queries = (
	$range,
	'SELECT * FROM t_rand WHERE a BETWEEN 1000 AND 31000 ORDER BY a',
	'SELECT * FROM t_rand WHERE a BETWEEN 1000 AND 1100',
	'SELECT a FROM t_rand WHERE a < 500000',
	'SELECT * FROM t_corr WHERE a BETWEEN 1000 AND 151000 ORDER BY a',
	'SELECT count(*) FROM t_rand t JOIN t_corr c ON t.a = c.a WHERE t.a < 1000');
for my $q (@queries)
{
	my $off = $node->safe_psql('postgres',
		"SET enable_dualcost = off; EXPLAIN (COSTS ON) $q");
	for my $r ('1.0')
	{
		my $on = $node->safe_psql('postgres',
			"SET enable_dualcost = on; SET dualcost_force_resid = $r; EXPLAIN (COSTS ON) $q"
		);
		is($on, $off, "plan and costs unchanged (resid $r): $q");
	}
}

$node->stop;
done_testing();
