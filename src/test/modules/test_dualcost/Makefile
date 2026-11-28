# src/test/modules/test_dualcost/Makefile

MODULE_big = test_dualcost
OBJS = \
	$(WIN32RES) \
	test_dualcost.o
PGFILEDESC = "test_dualcost - test code for the DualCost residency probe"

EXTENSION = test_dualcost
DATA = test_dualcost--1.0.sql

EXTRA_INSTALL = contrib/pg_buffercache contrib/pg_prewarm
TAP_TESTS = 1

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_dualcost
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
