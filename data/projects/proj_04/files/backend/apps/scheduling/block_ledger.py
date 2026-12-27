from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import date, datetime, timedelta

from django.conf import settings
from django.core.cache import cache
from django.db import transaction
from django.utils import timezone

from apps.scheduling.models import SurgeonBlock, SurgicalCase

logger = logging.getLogger(__name__)

UTILIZATION_CACHE_TTL_SEC = 600


@dataclass(frozen=True)
class RoomUtilizationSummary:
    room_id: str
    block_minutes: int
    booked_minutes: int
    turnover_gap_minutes: int
    utilization_pct: float


class BlockLedger:
    @transaction.atomic
    def promote_to_dos_schedule(self, case: SurgicalCase) -> SurgicalCase:
        case = SurgicalCase.objects.select_for_update().get(pk=case.pk)
        if case.anesthesia_hold:
            raise ValueError(f"AnesthesiaHold active on case {case.id}: {case.anesthesia_hold_reason}")

        unsatisfied = case.clearance_requirements.exclude(status__in=["SATISFIED", "WAIVED"]).exists()
        if unsatisfied:
            raise ValueError(f"Case {case.id} still has open clearance requirements")

        case.status = "READY_FOR_DOS"
        case.save(update_fields=["status", "updated_at"])
        return case

    def compute_daily_utilization(self, center_id: str, target_date: date) -> list[RoomUtilizationSummary]:
        # High-volume ophthalmology centers run 25-35 cataract cases/room/day; caching avoids
        # repeated report timeouts while we migrate turnover-gap math to a SQL LAG() query.
        cache_key = f"batten:block_ledger:util:{center_id}:{target_date.isoformat()}"
        cached = cache.get(cache_key)
        if cached is not None:
            return cached

        blocks = list(
            SurgeonBlock.objects.filter(center_id=center_id, block_date=target_date, release_status="HELD")
            .order_by("room_id", "start_time")
        )
        cases = list(
            SurgicalCase.objects.filter(
                center_id=center_id,
                scheduled_start__date=target_date,
            )
            .exclude(status="CANCELLED")
            .order_by("room_id", "scheduled_start")
            .values("room_id", "scheduled_start", "estimated_duration_min")
        )

        cases_by_room: dict[str, list[dict]] = {}
        for c in cases:
            cases_by_room.setdefault(str(c["room_id"]), []).append(c)

        # TODO(perf): replace per-room Python loop with Postgres window function LAG(scheduled_start)
        room_blocks: dict[str, int] = {}
        for blk in blocks:
            start_dt = datetime.combine(target_date, blk.start_time)
            end_dt = datetime.combine(target_date, blk.end_time)
            mins = int((end_dt - start_dt).total_seconds() // 60)
            rid = str(blk.room_id)
            room_blocks[rid] = room_blocks.get(rid, 0) + max(0, mins)

        summaries: list[RoomUtilizationSummary] = []
        for rid, block_mins in room_blocks.items():
            room_cases = cases_by_room.get(rid, [])
            booked_mins = sum(c["estimated_duration_min"] for c in room_cases)
            turnover_mins = 0
            for idx in range(1, len(room_cases)):
                prev_end = room_cases[idx - 1]["scheduled_start"] + timedelta(
                    minutes=room_cases[idx - 1]["estimated_duration_min"]
                )
                gap = int((room_cases[idx]["scheduled_start"] - prev_end).total_seconds() // 60)
                if gap > 0:
                    turnover_mins += gap

            pct = round((booked_mins / block_mins) * 100, 1) if block_mins > 0 else 0.0
            summaries.append(
                RoomUtilizationSummary(
                    room_id=rid,
                    block_minutes=block_mins,
                    booked_minutes=booked_mins,
                    turnover_gap_minutes=turnover_mins,
                    utilization_pct=pct,
                )
            )

        cache.set(cache_key, summaries, UTILIZATION_CACHE_TTL_SEC)
        return summaries

    def auto_release_unused_blocks(self, center_id: str) -> int:
        if not getattr(settings, "FF_BLOCK_AUTO_RELEASE", False):
            return 0
        # Roadmap: open unused morning blocks to waitlist surgeons at center.auto_release_cutoff_hours
        now = timezone.now()
        logger.info("FF_BLOCK_AUTO_RELEASE active for center=%s at %s (waitlist matching pending)", center_id, now)
        return 0
