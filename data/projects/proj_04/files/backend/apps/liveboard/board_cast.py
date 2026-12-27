from __future__ import annotations

import json
import select
import time
from typing import Iterator

from django.db import connection
from django.http import HttpRequest, StreamingHttpResponse
from django.utils import timezone
from django.views import View

from apps.scheduling.models import SurgicalCase

# Clinic corporate proxies silently drop idle HTTP streams around 30-45s.
SSE_KEEPALIVE_INTERVAL_SEC = 15
SSE_RETRY_MS = 4000


class BoardCastStreamView(View):
    """Pipes PostgreSQL LISTEN/NOTIFY updates to hallway OR wallboard TVs over SSE."""

    def get(self, request: HttpRequest, center_id: str) -> StreamingHttpResponse:
        channel = f"board_cast_{center_id.replace('-', '')}"
        response = StreamingHttpResponse(
            self._event_stream(center_id=center_id, channel=channel),
            content_type="text/event-stream",
        )
        response["Cache-Control"] = "no-cache, no-transform"
        response["X-Accel-Buffering"] = "no"
        return response

    def _initial_snapshot(self, center_id: str) -> list[dict]:
        today = timezone.localdate()
        cases = (
            SurgicalCase.objects.filter(center_id=center_id, scheduled_start__date=today)
            .exclude(status="CANCELLED")
            .select_related("room", "template")
            .order_by("room__room_code", "board_sequence", "scheduled_start")
        )
        return [
            {
                "case_id": str(c.id),
                "room_code": c.room.room_code,
                "procedure": c.template.name,
                "status": c.status,
                "anesthesia_hold": c.anesthesia_hold,
                "scheduled_start": c.scheduled_start.isoformat(),
                "estimated_duration_min": c.estimated_duration_min,
            }
            for c in cases
        ]

    def _event_stream(self, center_id: str, channel: str) -> Iterator[str]:
        yield f"retry: {SSE_RETRY_MS}\n\n"
        snapshot_json = json.dumps({"cases": self._initial_snapshot(center_id)})
        yield f"event: snapshot\ndata: {snapshot_json}\n\n"

        connection.ensure_connection()
        pg_conn = connection.connection
        pg_conn.set_isolation_level(0)
        with pg_conn.cursor() as cur:
            cur.execute(f"LISTEN {channel};")

        last_ping = time.monotonic()
        try:
            while True:
                readable, _, _ = select.select([pg_conn], [], [], SSE_KEEPALIVE_INTERVAL_SEC)
                if not readable:
                    last_ping = time.monotonic()
                    yield f": keepalive {int(last_ping)}\n\n"
                    continue

                pg_conn.poll()
                while pg_conn.notifies:
                    notify = pg_conn.notifies.pop(0)
                    yield f"event: case_update\ndata: {notify.payload}\n\n"
                    last_ping = time.monotonic()

                if time.monotonic() - last_ping >= SSE_KEEPALIVE_INTERVAL_SEC:
                    last_ping = time.monotonic()
                    yield f": keepalive {int(last_ping)}\n\n"
        finally:
            try:
                with pg_conn.cursor() as cur:
                    cur.execute(f"UNLISTEN {channel};")
            except Exception:
                pass
