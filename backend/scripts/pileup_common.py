"""Shared by pileup_test.py (PostgreSQL) and pileup_oracle_test.py (Oracle).

Both build the same pile-up and verify the same tree, so the checking lives here:

    S1 holds K1                    <- root blocker
    |- S2 holds K2, waits for K1
    |   `- S3 waits for K2
    `- S4 waits for K1

A "pile" object supplies: .ids (name -> session id string), .build(timeout), .release().
"""
from __future__ import annotations

import argparse
import os
import sys
import time
from collections.abc import Callable

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))  # make `app` importable


class Failure(Exception):
    """A check did not hold."""


def log(msg: str) -> None:
    print(msg, flush=True)


def wait_until(predicate: Callable[[], bool], timeout: float, what: str) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.2)
    raise Failure(f"timed out after {timeout:.0f}s waiting for: {what}")


# ---- tree helpers (work on the gateway's JSON shape, from either source) ----------------------


def node_id(node: dict) -> str:
    return str(node["session"]["id"])


def subshape(node: dict) -> dict:
    return {node_id(c): subshape(c) for c in node["children"]}


def all_ids(nodes: list[dict]) -> set[str]:
    out: set[str] = set()
    for n in nodes:
        out.add(node_id(n))
        out |= all_ids(n["children"])
    return out


def render(node: dict, names: dict[str, str], depth: int = 0) -> str:
    sid = node_id(node)
    label = names.get(sid, "other")
    line = f"{'    ' * depth}{'|- ' if depth else ''}{label} id={sid} waiting_below={node['descendants']}"
    return "\n".join([line] + [render(c, names, depth + 1) for c in node["children"]])


def expected_shape(ids: dict[str, str]) -> dict:
    return {ids["S1"]: {ids["S2"]: {ids["S3"]: {}}, ids["S4"]: {}}}


def check_tree(label: str, tree: list[dict], ids: dict[str, str]) -> None:
    names = {sid: n for n, sid in ids.items()}
    roots = [n for n in tree if node_id(n) == ids["S1"]]
    if not roots:
        raise Failure(f"{label}: S1 (id {ids['S1']}) is not a root of the lock tree")
    root = roots[0]
    log(f"  {label} tree:\n" + "\n".join("    " + ln for ln in render(root, names).splitlines()))

    problems: list[str] = []
    got = {node_id(root): subshape(root)}
    if got != expected_shape(ids):
        problems.append(f"shape differs; expected {expected_shape(ids)}, got {got}")
    if root["descendants"] != 3:
        problems.append(f"root.descendants is {root['descendants']}, expected 3")
    kids = [node_id(c) for c in root["children"]]
    if kids != [ids["S2"], ids["S4"]]:
        problems.append(f"children order {kids}, expected larger subtree (S2) first, then S4")
    by_id = {node_id(c): c for c in root["children"]}
    s2 = by_id.get(ids["S2"])
    if s2 and s2["descendants"] != 1:
        problems.append(f"S2.descendants is {s2['descendants']}, expected 1")
    if s2 and s2["children"]:
        s3 = s2["children"][0]["session"]
        if s3["blocked_by"] != [ids["S2"]]:
            problems.append(f"S3.blocked_by is {s3['blocked_by']}, expected ['{ids['S2']}']")
    if root["session"]["blocked_by"]:
        problems.append(f"root blocker S1 reports blocked_by={root['session']['blocked_by']}")
    if problems:
        raise Failure(f"{label}: " + "; ".join(problems))
    log(f"  PASS  {label}")


def tree_gateway(url: str, target: str, token: str) -> list[dict]:
    import httpx

    r = httpx.get(
        f"{url.rstrip('/')}/api/targets/{target}/lock-tree",
        headers={"Authorization": f"Bearer {token}"},
        timeout=20,
    )
    if r.status_code != 200:
        raise Failure(f"gateway returned HTTP {r.status_code}: {r.text[:200]}")
    return r.json()


# ---- CLI plumbing and the scenario runner -----------------------------------------------------


def add_common_args(ap: argparse.ArgumentParser) -> None:
    ap.add_argument("--dry-run", action="store_true", help="connect and report the plan; create nothing")
    ap.add_argument("--yes", action="store_true", help="skip the confirmation prompt (needed when not on a TTY)")
    ap.add_argument("--gateway-url", help="also verify GET /lock-tree on this gateway (must watch the same server)")
    ap.add_argument("--target", help="gateway target id for that server (required with --gateway-url)")
    ap.add_argument("--timeout", type=float, default=15, help="seconds to wait for each step (default 15)")


def gateway_token(args: argparse.Namespace) -> str:
    token = os.environ.get("MOBILE_DBA_TOKEN", "")
    if args.gateway_url and not (args.target and token):
        raise Failure("--gateway-url needs --target and the MOBILE_DBA_TOKEN environment variable")
    return token


def confirm_or_stop(args: argparse.Namespace, question: str) -> int | None:
    """Returns an exit code if the run should stop here, or None to proceed."""
    if args.dry_run:
        log("Dry run: nothing created.")
        return 0
    if not args.yes:
        if not sys.stdin.isatty():
            log("Not a terminal: pass --yes to confirm.")
            return 2
        if input(f"{question} [y/N] ").strip().lower() != "y":
            log("Aborted.")
            return 2
    return None


def run_scenario(pile, fetch_direct: Callable[[], list[dict]], args: argparse.Namespace, token: str) -> int:
    failures: list[str] = []
    steps: list[tuple[str, Callable[[], list[dict]]]] = [("direct", fetch_direct)]
    if args.gateway_url:
        steps.append(("gateway", lambda: tree_gateway(args.gateway_url, args.target, token)))

    try:
        log("Building pile-up ...")
        try:
            pile.build(args.timeout)
        except Exception as exc:  # Failure or a driver error: setup problem, not a test verdict
            log(f"  FAIL  setup: {exc}")
            return 2
        log("  " + ", ".join(f"{n}={sid}" for n, sid in pile.ids.items()))
        for label, fetch in steps:
            try:
                check_tree(label, fetch(), pile.ids)
            except Failure as exc:
                log(f"  FAIL  {exc}")
                failures.append(label)
    finally:
        log("Releasing pile-up ...")
        pile.release()

    gone = set(pile.ids.values())  # always verify resolution, even after a failed check
    for label, fetch in steps:
        try:
            left = gone & all_ids(fetch())
        except Failure as exc:
            log(f"  FAIL  resolved/{label}: {exc}")
            failures.append(f"resolved/{label}")
            continue
        if left:
            log(f"  FAIL  resolved/{label}: test sessions still in the tree: {sorted(left)}")
            failures.append(f"resolved/{label}")
        else:
            log(f"  PASS  resolved/{label} (tree no longer contains the test sessions)")

    if failures:
        log(f"FAILED: {', '.join(failures)}")
        return 1
    log("ALL CHECKS PASSED")
    return 0
