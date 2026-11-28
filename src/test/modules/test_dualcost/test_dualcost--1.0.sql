/* src/test/modules/test_dualcost/test_dualcost--1.0.sql */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION test_dualcost" to load this file. \quit

CREATE FUNCTION dualcost_probe(rel regclass, nsamples int,
							   OUT estimate float8, OUT lower_bound float8)
RETURNS record
AS 'MODULE_PATHNAME'
LANGUAGE C STRICT VOLATILE;
