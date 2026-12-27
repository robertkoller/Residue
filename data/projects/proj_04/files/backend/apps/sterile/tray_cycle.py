from __future__ import annotations

from datetime import datetime, timedelta

from django.db import connection, transaction
from django.utils import timezone

from apps.scheduling.models import SurgicalCase
from apps.sterile.models import InstrumentTray, TrayCycle

DECONTAM_BUFFER_MIN = 15


class TrayConflictError(Exception):
    pass


class TrayCycleScheduler:
    @transaction.atomic
    def reserve_trays_for_case(self, case: SurgicalCase, tray_codes: list[str]) -> list[TrayCycle]:
        if not tray_codes:
            return []

        trays = list(
            InstrumentTray.objects.select_for_update()
            .filter(center=case.center, tray_code__in=tray_codes, active=True)
        )
        found_codes = {t.tray_code for t in trays}
        missing = set(tray_codes) - found_codes
        if missing:
            raise TrayConflictError(f"Missing active trays for center: {sorted(missing)}")

        case_start = case.scheduled_start
        case_end = case_start + timedelta(minutes=case.estimated_duration_min)
        created_cycles: list[TrayCycle] = []

        for tray in trays:
            ready_at = case_end + timedelta(minutes=DECONTAM_BUFFER_MIN + tray.autoclave_cooldown_min)
            overlapping = (
                TrayCycle.objects.filter(
                    tray=tray,
                    reserved_start__lt=ready_at,
                    sterilize_ready_at__gt=case_start,
                )
                .exclude(case=case)
                .select_related("case")
                .first()
            )
            if overlapping:
                raise TrayConflictError(
                    f"Tray {tray.tray_code} busy until {overlapping.sterilize_ready_at.isoformat()} "
                    f"(case {overlapping.case_id})"
                )

            cycle, _ = TrayCycle.objects.update_or_create(
                tray=tray,
                case=case,
                defaults={
                    "room": case.room,
                    "reserved_start": case_start,
                    "sterilize_ready_at": ready_at,
                    "cycle_status": "RESERVED",
                },
            )
            created_cycles.append(cycle)
        return created_cycles

    def find_next_available_slot(
        self, tray: InstrumentTray, after_dt: datetime, duration_min: int
    ) -> datetime:
        needed_span = timedelta(minutes=duration_min + DECONTAM_BUFFER_MIN + tray.autoclave_cooldown_min)
        cursor = after_dt
        upcoming = (
            TrayCycle.objects.filter(tray=tray, sterilize_ready_at__gt=after_dt)
            .order_by("reserved_start")
            .values_list("reserved_start", "sterilize_ready_at")
        )
        for res_start, ready_at in upcoming:
            if cursor + needed_span <= res_start:
                return cursor
            if ready_at > cursor:
                cursor = ready_at
        return cursor

    @transaction.atomic
    def mark_tray_sterilized(self, cycle_id: str) -> TrayCycle:
        cycle = TrayCycle.objects.select_for_update().select_related("case").get(pk=cycle_id)
        cycle.cycle_status = "READY"
        cycle.sterilize_ready_at = timezone.now()
        cycle.save(update_fields=["cycle_status", "sterilize_ready_at"])

        channel = f"board_cast_{str(cycle.case.center_id).replace('-', '')}"
        with connection.cursor() as cur:
            cur.execute(
                "SELECT pg_notify(%s, %s)",
                [channel, f'{{"event":"tray_ready","tray_id":"{cycle.tray_id}","case_id":"{cycle.case_id}"}}'],
            )
        return cycle
