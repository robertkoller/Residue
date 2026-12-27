import sqlite3
from collections import defaultdict
from typing import Dict, List
from urllib.parse import urlencode

FEATURE_P2P_DEEPLINKS = False


def _load_category_splits(conn: sqlite3.Connection, circle_id: str) -> Dict[str, Dict[str, int]]:
    members = conn.execute(
        "SELECT id, default_split_bps FROM circle_members WHERE circle_id = ? ORDER BY role DESC, id ASC",
        (circle_id,),
    ).fetchall()
    default_map = {m["id"]: m["default_split_bps"] for m in members}

    overrides = conn.execute(
        """
        SELECT category, member_id, split_bps
        FROM split_overrides
        WHERE circle_id = ?
        ORDER BY effective_from ASC
        """,
        (circle_id,),
    ).fetchall()

    by_category: Dict[str, Dict[str, int]] = defaultdict(lambda: dict(default_map))
    for row in overrides:
        by_category[row["category"]][row["member_id"]] = row["split_bps"]
    return by_category


def compute_monthly_settlements(conn: sqlite3.Connection, circle_id: str, billing_month: str) -> List[dict]:
    members = conn.execute(
        "SELECT id, display_name, venmo_handle, zelle_contact FROM circle_members WHERE circle_id = ?",
        (circle_id,),
    ).fetchall()
    if not members:
        return []

    member_info = {m["id"]: dict(m) for m in members}
    ordered_ids = [m["id"] for m in members]
    category_splits = _load_category_splits(conn, circle_id)

    expenses = conn.execute(
        """
        SELECT paid_by_member_id, category, total_cents
        FROM expenses
        WHERE circle_id = ? AND substr(incurred_date, 1, 7) = ?
        """,
        (circle_id, billing_month),
    ).fetchall()

    paid_totals: Dict[str, int] = defaultdict(int)
    owed_totals: Dict[str, int] = defaultdict(int)

    for exp in expenses:
        total = exp["total_cents"]
        paid_totals[exp["paid_by_member_id"]] += total
        splits = category_splits.get(exp["category"], category_splits["default"])
        allocated = 0
        for mid in ordered_ids:
            bps = splits.get(mid, 0)
            share = (total * bps) // 10000
            owed_totals[mid] += share
            allocated += share
        remainder = total - allocated
        if remainder > 0:
            owed_totals[ordered_ids[0]] += remainder

    # Positive net means sibling is owed money; negative means sibling owes the circle.
    net_balances = {mid: paid_totals[mid] - owed_totals[mid] for mid in ordered_ids}
    creditors = [[mid, bal] for mid, bal in net_balances.items() if bal > 0]
    debtors = [[mid, -bal] for mid, bal in net_balances.items() if bal < 0]
    creditors.sort(key=lambda x: x[1], reverse=True)
    debtors.sort(key=lambda x: x[1], reverse=True)

    transfers = []
    i, j = 0, 0
    while i < len(debtors) and j < len(creditors):
        d_id, d_amt = debtors[i]
        c_id, c_amt = creditors[j]
        transfer_cents = min(d_amt, c_amt)
        if transfer_cents > 0:
            c_info = member_info[c_id]
            transfers.append({
                "from_member_id": d_id,
                "from_name": member_info[d_id]["display_name"],
                "to_member_id": c_id,
                "to_name": c_info["display_name"],
                "amount_cents": transfer_cents,
                "venmo_uri": build_p2p_payment_uri(
                    "venmo", c_info.get("venmo_handle"), transfer_cents, f"PorchTally {billing_month}"
                ),
            })
        debtors[i][1] -= transfer_cents
        creditors[j][1] -= transfer_cents
        if debtors[i][1] == 0:
            i += 1
        if creditors[j][1] == 0:
            j += 1
    return transfers


def build_p2p_payment_uri(method: str, handle: str, amount_cents: int, note: str) -> str:
    if not FEATURE_P2P_DEEPLINKS or not handle:
        return ""
    dollars = f"{amount_cents / 100:.2f}"
    if method == "venmo":
        query = urlencode({"txn": "pay", "recipients": handle.lstrip("@"), "amount": dollars, "note": note})
        return f"venmo://paycharge?{query}"
    # TODO(roadmap): Zelle has no universal deep-link URI across local credit unions; return copyable token.
    return ""
