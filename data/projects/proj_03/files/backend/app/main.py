import os
import random
import sqlite3
import time
import uuid
from contextlib import contextmanager
from typing import List, Optional

from fastapi import FastAPI, File, HTTPException, UploadFile
from pydantic import BaseModel, Field

from .evenup_engine import compute_monthly_settlements
from .nudge_scheduler import dispatch_settlement_nudges
from .receipt_snatcher import extract_receipt_fields

DB_PATH = os.getenv("PORCHTALLY_DB_PATH", "/data/porchtally.db")
FREE_TIER_MONTHLY_RECEIPT_LIMIT = 15
ENABLE_READONLY_WEB_SUMMARY = os.getenv("PT_READONLY_SUMMARY", "0") == "1"

app = FastAPI(title="PorchTally API", version="0.4.2")


@contextmanager
def get_db():
    conn = sqlite3.connect(DB_PATH, timeout=8.0, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA busy_timeout=8000;")
    conn.execute("PRAGMA foreign_keys=ON;")
    try:
        yield conn
    finally:
        conn.close()


def run_with_sqlite_retry(fn, max_attempts: int = 5):
    # Sunday 7-9pm batch grocery receipt syncs trigger SQLite write-lock contention.
    # Retry with jittered backoff before surfacing 503 to Android LocalSyncRepository.
    for attempt in range(max_attempts):
        try:
            return fn()
        except sqlite3.OperationalError as exc:
            if "locked" not in str(exc).lower() or attempt == max_attempts - 1:
                raise
            time.sleep(0.08 * (2 ** attempt) + random.uniform(0.01, 0.06))


class ExpenseSyncItem(BaseModel):
    client_sync_id: str
    paid_by_member_id: str
    parent_bill_id: Optional[str] = None
    merchant_name: str
    category: str
    total_cents: int = Field(ge=0)
    incurred_date: str
    ocr_raw_text: Optional[str] = None
    ocr_confidence: Optional[float] = None
    needs_manual_review: bool = False


class BatchSyncRequest(BaseModel):
    expenses: List[ExpenseSyncItem]


@app.get("/health")
def healthcheck():
    with get_db() as conn:
        conn.execute("SELECT 1").fetchone()
    return {"status": "ok", "readonly_summary_enabled": ENABLE_READONLY_WEB_SUMMARY}


@app.post("/v1/circles/{circle_id}/sync/expenses")
def sync_expenses(circle_id: str, payload: BatchSyncRequest):
    def _write():
        with get_db() as conn:
            circle = conn.execute(
                "SELECT id, plan_tier, receipt_quota_used FROM care_circles WHERE id = ?",
                (circle_id,),
            ).fetchone()
            if not circle:
                raise HTTPException(status_code=404, detail="care_circle not found")

            conn.execute("BEGIN IMMEDIATE")
            inserted_ids = []
            quota_used = circle["receipt_quota_used"]
            for item in payload.expenses:
                existing = conn.execute(
                    "SELECT id FROM expenses WHERE client_sync_id = ?",
                    (item.client_sync_id,),
                ).fetchone()
                if existing:
                    inserted_ids.append(existing["id"])
                    continue
                if circle["plan_tier"] == "free" and quota_used >= FREE_TIER_MONTHLY_RECEIPT_LIMIT:
                    conn.execute("ROLLBACK")
                    raise HTTPException(
                        status_code=402,
                        detail="Free tier receipt limit reached; care lead must upgrade to Family Pass",
                    )
                expense_id = str(uuid.uuid4())
                conn.execute(
                    """
                    INSERT INTO expenses (
                        id, circle_id, paid_by_member_id, parent_bill_id, merchant_name,
                        category, total_cents, incurred_date, ocr_raw_text, ocr_confidence,
                        needs_manual_review, client_sync_id
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        expense_id,
                        circle_id,
                        item.paid_by_member_id,
                        item.parent_bill_id,
                        item.merchant_name,
                        item.category,
                        item.total_cents,
                        item.incurred_date,
                        item.ocr_raw_text,
                        item.ocr_confidence,
                        1 if item.needs_manual_review else 0,
                        item.client_sync_id,
                    ),
                )
                quota_used += 1
                inserted_ids.append(expense_id)
            conn.execute(
                "UPDATE care_circles SET receipt_quota_used = ? WHERE id = ?",
                (quota_used, circle_id),
            )
            conn.execute("COMMIT")
            return {"synced_ids": inserted_ids, "quota_used": quota_used}

    try:
        return run_with_sqlite_retry(_write)
    except sqlite3.OperationalError:
        raise HTTPException(status_code=503, detail="Database busy, retry sync")


@app.post("/v1/circles/{circle_id}/receipts/scan")
async def scan_receipt(circle_id: str, file: UploadFile = File(...)):
    raw_bytes = await file.read()
    if len(raw_bytes) > 8 * 1024 * 1024:
        raise HTTPException(status_code=413, detail="Receipt image too large")
    return extract_receipt_fields(raw_bytes)


@app.get("/v1/circles/{circle_id}/ledger/{billing_month}")
def get_circle_ledger(circle_id: str, billing_month: str):
    with get_db() as conn:
        expenses = conn.execute(
            """
            SELECT id, paid_by_member_id, merchant_name, category, total_cents,
                   incurred_date, needs_manual_review
            FROM expenses
            WHERE circle_id = ? AND substr(incurred_date, 1, 7) = ?
            ORDER BY incurred_date DESC
            """,
            (circle_id, billing_month),
        ).fetchall()
        bills = conn.execute(
            """
            SELECT id, vendor_name, category, typical_amount_cents, next_due_date, autopay_by_parent
            FROM parent_bills WHERE circle_id = ? ORDER BY next_due_date ASC
            """,
            (circle_id,),
        ).fetchall()
        settlements = compute_monthly_settlements(conn, circle_id, billing_month)
        return {
            "circle_id": circle_id,
            "billing_month": billing_month,
            "expenses": [dict(r) for r in expenses],
            "parent_bills": [dict(r) for r in bills],
            "settlements": settlements,
        }


@app.post("/v1/circles/{circle_id}/settlements/{billing_month}/nudge")
def nudge_siblings(circle_id: str, billing_month: str):
    with get_db() as conn:
        sent = dispatch_settlement_nudges(conn, circle_id, billing_month)
    return {"nudges_dispatched": sent}


@app.get("/v1/share/{share_token}")
def readonly_web_summary(share_token: str):
    if not ENABLE_READONLY_WEB_SUMMARY:
        raise HTTPException(status_code=501, detail="Read-only web summary not enabled")
    # TODO(roadmap): Validate signed token for CPA / aging parent view without app install.
    return {"token": share_token, "status": "stub_preview", "totals_by_category": {}}
