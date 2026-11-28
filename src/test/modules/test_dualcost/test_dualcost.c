/*--------------------------------------------------------------------------
 *
 * test_dualcost.c
 *		SQL access to the DualCost buffer-residency probe, for testing.
 *
 * Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * IDENTIFICATION
 *		src/test/modules/test_dualcost/test_dualcost.c
 *
 * -------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/relation.h"
#include "fmgr.h"
#include "funcapi.h"
#include "storage/bufmgr.h"
#include "utils/rel.h"

PG_MODULE_MAGIC;

/*
 * dualcost_probe(rel regclass, nsamples int, OUT estimate float8,
 *				  OUT lower_bound float8)
 *
 * Runs BufferResidencySample() on the main fork of rel.  If nsamples is at
 * least the number of blocks, every block is probed and both outputs are the
 * exact resident fraction.
 */
PG_FUNCTION_INFO_V1(dualcost_probe);
Datum
dualcost_probe(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	int32		nsamples = PG_GETARG_INT32(1);
	Relation	rel;
	BlockNumber nblocks;
	double		est;
	double		lo;
	TupleDesc	tupdesc;
	Datum		values[2];
	bool		nulls[2] = {false, false};

	if (nsamples < 1)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("number of samples must be positive")));

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	rel = relation_open(relid, AccessShareLock);
	if (RelationUsesLocalBuffers(rel))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot probe a relation that uses local buffers")));
	if (!RELKIND_HAS_STORAGE(rel->rd_rel->relkind))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("relation \"%s\" has no storage",
						RelationGetRelationName(rel))));

	nblocks = RelationGetNumberOfBlocks(rel);
	est = BufferResidencySample(rel->rd_locator, MAIN_FORKNUM, nblocks,
								nsamples, &lo);
	relation_close(rel, AccessShareLock);

	values[0] = Float8GetDatum(est);
	values[1] = Float8GetDatum(lo);
	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}
