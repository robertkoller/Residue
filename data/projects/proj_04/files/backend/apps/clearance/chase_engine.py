from __future__ import annotations

import logging
import uuid
from datetime import timedelta
from typing import Iterable

from celery import shared_task
from django.conf import settings
from django.db import transaction
from django.template.loader import render_to_string
from django.utils import timezone
from weasyprint import HTML

from apps.clearance.models import ChaseBillingEvent, ClearanceRequirement, FaxPacket
from apps.scheduling.models import SurgicalCase

logger = logging.getLogger(__name__)

# Cardiologist forms often have faint handwritten checkmarks; below this we route to nurse triage.
FAX_OCR_CARDIO_CONFIDENCE_FLOOR = 0.86
FAX_OCR_DEFAULT_CONFIDENCE_FLOOR = 0.72
CHASE_COOLDOWN_HOURS = 18


class ClearanceChase:
    def __init__(self, fax_gateway):
        self.fax_gateway = fax_gateway

    def build_fax_packet_pdf(self, case: SurgicalCase, requirements: Iterable[ClearanceRequirement]) -> bytes:
        context = {
            "center": case.center,
            "case": case,
            "requirements": list(requirements),
            "generated_at": timezone.now(),
        }
        html_str = render_to_string("clearance/fax_packet_cover.html", context)
        return HTML(string=html_str).write_pdf()

    @transaction.atomic
    def dispatch_case_packet(self, case: SurgicalCase, req_ids: list[uuid.UUID]) -> FaxPacket | None:
        if not case.center.fax_chase_enabled:
            logger.info("Skipping outbound fax chase for center=%s (add-on disabled)", case.center_id)
            return None

        reqs = list(
            ClearanceRequirement.objects.select_for_update()
            .filter(id__in=req_ids, case=case, status__in=["MISSING", "CHASED"])
        )
        if not reqs:
            return None

        target_fax = next((r.provider_fax for r in reqs if r.provider_fax), "")
        if not target_fax:
            logger.warning("No provider_fax on requirements for case=%s", case.id)
            return None

        pdf_bytes = self.build_fax_packet_pdf(case, reqs)
        external_sid = self.fax_gateway.send_pdf(to_number=target_fax, pdf_bytes=pdf_bytes)

        packet = FaxPacket.objects.create(
            center=case.center,
            case=case,
            recipient_fax=target_fax,
            external_sid=external_sid,
            page_count=max(1, len(reqs) + 1),
        )
        now = timezone.now()
        for req in reqs:
            req.status = "CHASED"
            req.fax_packet_id = packet.id
            req.last_chased_at = now
            req.chase_attempts += 1
            req.save(update_fields=["status", "fax_packet_id", "last_chased_at", "chase_attempts"])

        # Per-case flat fee billed once when automated fax chasing is triggered for a case
        ChaseBillingEvent.objects.get_or_create(
            center=case.center,
            case=case,
            defaults={"fee_cents": case.center.per_case_chase_fee_cents, "first_packet": packet},
        )
        return packet

    def triage_inbound_ocr(self, requirement: ClearanceRequirement, confidence: float, detected_checked: bool) -> str:
        floor = (
            FAX_OCR_CARDIO_CONFIDENCE_FLOOR
            if requirement.req_type == "CARDIAC"
            else FAX_OCR_DEFAULT_CONFIDENCE_FLOOR
        )
        requirement.ocr_confidence = round(confidence, 3)
        if not detected_checked or confidence < floor:
            requirement.status = "NEEDS_TRIAGE"
            requirement.needs_manual_triage = True
        else:
            requirement.status = "SATISFIED"
            requirement.needs_manual_triage = False
            requirement.satisfied_at = timezone.now()
        requirement.save(update_fields=["ocr_confidence", "status", "needs_manual_triage", "satisfied_at"])
        return requirement.status

    def ingest_hl7_oru_result(self, case_id: uuid.UUID, obx_panel_code: str, abnormal_flag: str) -> bool:
        if not getattr(settings, "FF_HL7_LAB_AUTO_SATISFY", False):
            logger.debug("HL7 auto-satisfy disabled; ignoring ORU panel=%s for case=%s", obx_panel_code, case_id)
            return False
        # TODO(batten-hl7): map LOINC/OBX codes to LAB_PANEL vs CARDIAC and attach parsed PDF report
        raise NotImplementedError("HL7 ORU ingestion is staged behind FF_HL7_LAB_AUTO_SATISFY")


@shared_task(bind=True, max_retries=2)
def run_clearance_chase_batch(self) -> int:
    cutoff = timezone.now() - timedelta(hours=CHASE_COOLDOWN_HOURS)
    horizon = timezone.now() + timedelta(days=5)
    pending_cases = (
        SurgicalCase.objects.select_related("center")
        .filter(center__fax_chase_enabled=True, scheduled_start__lte=horizon, status="PENDING_CLEARANCE")
        .distinct()
    )
    dispatched = 0
    from apps.clearance.gateways import get_fax_gateway

    engine = ClearanceChase(fax_gateway=get_fax_gateway())
    for case in pending_cases:
        due_ids = list(
            case.clearance_requirements.filter(status__in=["MISSING", "CHASED"])
            .exclude(last_chased_at__gte=cutoff)
            .values_list("id", flat=True)
        )
        if due_ids and engine.dispatch_case_packet(case, due_ids):
            dispatched += 1
    return dispatched
