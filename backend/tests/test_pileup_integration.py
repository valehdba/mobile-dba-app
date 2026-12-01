"""Opt-in integration test: needs a real PostgreSQL 14+ and libpq env vars (PGHOST, PGUSER, ...).

    MOBILE_DBA_PILEUP=1 PGHOST=... PGUSER=... .venv/bin/python -m pytest tests/test_pileup_integration.py -s

Skipped by default so a plain `pytest` never touches a database. See scripts/pileup_test.py.
"""
import os
import sys
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(
    os.environ.get("MOBILE_DBA_PILEUP") != "1", reason="set MOBILE_DBA_PILEUP=1 to run against a real PostgreSQL"
)


def test_pileup_lock_tree_matches_real_postgres():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
    import pileup_test

    assert pileup_test.main(["--yes"]) == 0
