"""Opt-in integration test: needs a real Oracle database and ORACLE_USER / ORACLE_PASSWORD / ORACLE_DSN.

    MOBILE_DBA_PILEUP_ORACLE=1 ORACLE_USER=... ORACLE_PASSWORD=... ORACLE_DSN=host:1521/svc \
        .venv/bin/python -m pytest tests/test_pileup_oracle_integration.py -s

Skipped by default so a plain `pytest` never touches a database. See scripts/pileup_oracle_test.py.
"""
import os
import sys
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(
    os.environ.get("MOBILE_DBA_PILEUP_ORACLE") != "1",
    reason="set MOBILE_DBA_PILEUP_ORACLE=1 to run against a real Oracle database",
)


def test_pileup_lock_tree_matches_real_oracle():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
    import pileup_oracle_test

    assert pileup_oracle_test.main(["--yes"]) == 0
