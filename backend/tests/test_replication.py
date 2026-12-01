from app.db.replication import assess_replica, assess_slot, assess_standby, build_status, fmt_bytes

MiB, GiB = 2**20, 2**30


def replica(**kw):
    base = {"name": "standby1", "client": "10.0.0.2", "state": "streaming", "sync_state": "async",
            "sent_lag_bytes": 0, "write_lag_bytes": 0, "flush_lag_bytes": 0, "replay_lag_bytes": 0,
            "write_lag_seconds": 0.001, "flush_lag_seconds": 0.002, "replay_lag_seconds": 0.003}
    return {**base, **kw}


def slot(**kw):
    return {**{"slot_name": "s1", "slot_type": "physical", "active": True, "retained_bytes": 16 * MiB,
               "wal_status": "reserved", "safe_wal_size": None}, **kw}


def standby(**kw):
    return {**{"receiver_status": "streaming", "sender_host": "10.0.0.1", "replay_lag_seconds": 0.0,
               "last_replay_age_seconds": 3.0, "replay_backlog_bytes": 0, "replay_paused": False}, **kw}


def test_healthy_replica_is_ok():
    assert assess_replica(replica()) == ("ok", [])


def test_replica_lag_thresholds_by_seconds_and_bytes():
    assert assess_replica(replica(replay_lag_seconds=15))[0] == "warning"
    assert assess_replica(replica(replay_lag_seconds=75))[0] == "critical"
    assert assess_replica(replica(replay_lag_bytes=150 * MiB))[0] == "warning"
    sev, issues = assess_replica(replica(replay_lag_bytes=2 * GiB, replay_lag_seconds=75))
    assert sev == "critical" and "replay lag 1m 15s" in issues and "2.0 GiB behind" in issues


def test_replica_not_streaming_and_null_lags():
    sev, issues = assess_replica(replica(state="catchup"))
    assert sev == "warning" and "catchup" in issues[0]
    nulls = replica(write_lag_seconds=None, flush_lag_seconds=None, replay_lag_seconds=None)  # idle primary reports NULLs
    assert assess_replica(nulls) == ("ok", [])


def test_slot_rules():
    assert assess_slot(slot()) == ("ok", [])
    assert assess_slot(slot(active=False))[0] == "warning"  # inactive but small
    sev, issues = assess_slot(slot(active=False, retained_bytes=2 * GiB))
    assert sev == "critical" and "inactive" in issues[0] and "2.0 GiB" in issues[1]
    assert assess_slot(slot(retained_bytes=2 * GiB))[0] == "warning"  # active and big: watch it
    assert assess_slot(slot(retained_bytes=11 * GiB))[0] == "critical"
    assert assess_slot(slot(wal_status="lost"))[0] == "critical"
    assert assess_slot(slot(wal_status="unreserved"))[0] == "warning"
    assert assess_slot(slot(retained_bytes=None))[0] == "ok"  # brand-new slot, no restart_lsn yet


def test_standby_rules():
    assert assess_standby(standby()) == ("ok", [])
    assert assess_standby(standby(receiver_status=None))[0] == "warning"
    assert assess_standby(standby(replay_paused=True)) == ("warning", ["replay is paused"])
    assert assess_standby(standby(replay_lag_seconds=90))[0] == "critical"
    assert assess_standby(standby(replay_backlog_bytes=200 * MiB))[0] == "warning"


def test_build_status_orders_worst_first_and_rolls_up_severity():
    st = build_status(
        "primary",
        [replica(name="ok"), replica(name="bad", replay_lag_seconds=120, replay_lag_bytes=GiB)],
        [slot(slot_name="fine"), slot(slot_name="hoarder", active=False, retained_bytes=5 * GiB)],
        None,
    )
    assert st.role == "primary" and st.severity == "critical" and st.standby is None
    assert [r.name for r in st.replicas] == ["bad", "ok"]
    assert [s.slot_name for s in st.slots] == ["hoarder", "fine"]


def test_build_status_standby_and_all_ok():
    st = build_status("standby", [], [], standby())
    assert st.role == "standby" and st.severity == "ok" and st.standby.receiver_status == "streaming"
    assert build_status("primary", [], [], None).severity == "ok"  # no standbys at all is not an error


def test_fmt_bytes():
    assert (fmt_bytes(512), fmt_bytes(2048), fmt_bytes(150 * MiB), fmt_bytes(3 * GiB)) == ("512 B", "2.0 KiB", "150.0 MiB", "3.0 GiB")
