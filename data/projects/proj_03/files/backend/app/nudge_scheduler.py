import sqlite3
import uuid
from datetime import datetime, timedelta, timezone
from typing import List

NUDGE_COOLDOWN_HOURS = 72
FREE_TIER_MAX_BILL_REMINDERS = 2


def _recently_nudged(conn: sqlite3.Connection, member_id: str, settlement_id: str) -> bool:
    cutoff = (datetime.now(timezone.utc) - timedelta(hours=NUDGE_COOLDOWN_HOURS)).strftime("%Y-%m-%dT%H:%M:%SZ")
    row = conn.execute(
        """
        SELECT id FROM nudge_logs
        WHERE member_id = ? AND settlement_id = ? AND sent_at >= ?
        LIMIT 1
        """,
        (member_id, settlement_id, cutoff),
    ).fetchone()
    return row is not None


def _pick_channel_for_sibling(member_row: sqlite3.Row) -> str:
    # Out-of-state siblings often ignore app install invites; fall back to SMS/email.
    if member_row["app_installed"]:
        return "push"
    if member_row["phone_e164"]:
        return "sms"
    return "email"


def dispatch_settlement_nudges(conn: sqlite3.Connection, circle_id: str, billing_month: str) -> int:
    settlements = conn.execute(
        """
        SELECT ms.id, ms.from_member_id, ms.amount_cents, cm.app_installed, cm.phone_e164, cm.email
        FROM monthly_settlements ms
        JOIN circle_members cm ON cm.id = ms.from_member_id
        WHERE ms.circle_id = ? AND ms.billing_month = ? AND ms.status IN ('pending', 'nudged')
        """,
        (circle_id, billing_month),
    ).fetchall()

    dispatched = 0
    for row in settlements:
        if _recently_nudged(conn, row["from_member_id"], row["id"]):
            continue
        channel = _pick_channel_for_sibling(row)
        conn.execute(
            """
            INSERT INTO nudge_logs (id, settlement_id, member_id, channel, delivery_status)
            VALUES (?, ?, ?, ?, 'queued')
            """,
            (str(uuid.uuid4()), row["id"], row["from_member_id"], channel),
        )
        conn.execute(
            "UPDATE monthly_settlements SET status = 'nudged' WHERE id = ?",
            (row["id"],),
        )
        dispatched += 1
    return dispatched


def collect_due_parent_bill_reminders(conn: sqlite3.Connection, as_of_date: str) -> List[dict]:
    rows = conn.execute(
        """
        SELECT pb.id AS bill_id, pb.circle_id, pb.vendor_name, pb.next_due_date,
               cc.plan_tier, cc.care_lead_member_id
        FROM parent_bills pb
        JOIN care_circles cc ON cc.id = pb.circle_id
        WHERE pb.reminder_enabled = 1 AND pb.next_due_date <= ?
        ORDER BY pb.next_due_date ASC
        """,
        (as_of_date,),
    ).fetchall()

    per_circle_count = {}
    reminders = []
    for row in rows:
        cid = row["circle_id"]
        count = per_circle_count.get(cid, 0)
        if row["plan_tier"] == "free" and count >= FREE_TIER_MAX_BILL_REMINDERS:
            continue
        per_circle_count[cid] = count + 1
        reminders.append(dict(row))
    return reminders
