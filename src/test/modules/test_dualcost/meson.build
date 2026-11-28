# Copyright (c) 2026, PostgreSQL Global Development Group

test_dualcost_sources = files(
  'test_dualcost.c',
)

if host_system == 'windows'
  test_dualcost_sources += rc_lib_gen.process(win32ver_rc, extra_args: [
    '--NAME', 'test_dualcost',
    '--FILEDESC', 'test_dualcost - test code for the DualCost residency probe',])
endif

test_dualcost = shared_module('test_dualcost',
  test_dualcost_sources,
  kwargs: pg_test_mod_args,
)
test_install_libs += test_dualcost

test_install_data += files(
  'test_dualcost.control',
  'test_dualcost--1.0.sql',
)

tests += {
  'name': 'test_dualcost',
  'sd': meson.current_source_dir(),
  'bd': meson.current_build_dir(),
  'tap': {
    'tests': [
      't/001_probe.pl',
      't/002_coldcost.pl',
    ],
  },
}
