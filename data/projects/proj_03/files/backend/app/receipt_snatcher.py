import io
import re
from typing import Dict, List, Optional

import pytesseract
from PIL import Image, ImageFilter, ImageOps

OCR_CONFIDENCE_THRESHOLD = 62.0
MONEY_PATTERN = re.compile(r"\$?\s*(\d{1,4}[.,]\d{2})")
TOTAL_LINE_PATTERN = re.compile(r"(TOTAL|AMOUNT\s+DUE|BALANCE\s+DUE|SUBTOTAL)\D{0,12}(\d{1,4}[.,]\d{2})", re.I)
DATE_PATTERN = re.compile(r"(\d{2}/\d{2}/\d{2,4}|\d{4}-\d{2}-\d{2})")


def _preprocess_receipt(image_bytes: bytes) -> Image.Image:
    img = Image.open(io.BytesIO(image_bytes)).convert("L")
    # Crumpled thermal pharmacy receipts benefit from upscaling and local contrast boost.
    if img.width < 1000:
        scale = 2
        img = img.resize((img.width * scale, img.height * scale), Image.Resampling.BICUBIC)
    img = ImageOps.autocontrast(img, cutoff=2)
    img = img.filter(ImageFilter.SHARPEN)
    return img


def _parse_cents(raw_amount: str) -> int:
    normalized = raw_amount.replace(",", ".").strip()
    try:
        return int(round(float(normalized) * 100))
    except ValueError:
        return 0


def extract_receipt_fields(image_bytes: bytes) -> Dict[str, object]:
    img = _preprocess_receipt(image_bytes)
    ocr_data = pytesseract.image_to_data(img, config="--psm 6", output_type=pytesseract.Output.DICT)
    raw_text = pytesseract.image_to_string(img, config="--psm 6")

    confidences = [float(c) for c in ocr_data.get("conf", []) if str(c).isdigit() and int(c) >= 0]
    avg_conf = round(sum(confidences) / len(confidences), 1) if confidences else 0.0

    lines = [ln.strip() for ln in raw_text.splitlines() if ln.strip()]
    merchant_name = lines[0][:64] if lines else "Unknown Merchant"

    total_cents = 0
    total_match = TOTAL_LINE_PATTERN.search(raw_text)
    if total_match:
        total_cents = _parse_cents(total_match.group(2))
    else:
        # Fallback for faded thermal ink or handwritten home-aide invoices: pick largest dollar figure.
        amounts = [_parse_cents(m) for m in MONEY_PATTERN.findall(raw_text)]
        total_cents = max(amounts) if amounts else 0

    date_match = DATE_PATTERN.search(raw_text)
    incurred_date: Optional[str] = date_match.group(1) if date_match else None

    line_items: List[dict] = []
    for idx, line in enumerate(lines[1:25]):
        m = MONEY_PATTERN.search(line)
        if m and "total" not in line.lower():
            cents = _parse_cents(m.group(1))
            if cents > 0:
                desc = MONEY_PATTERN.sub("", line).strip(" -:")
                line_items.append({"description": desc[:80] or "Item", "amount_cents": cents, "ocr_line_index": idx})

    # Force manual verification in Android UI when thermal/handwritten confidence is low.
    needs_manual_review = avg_conf < OCR_CONFIDENCE_THRESHOLD or total_cents == 0

    return {
        "merchant_name": merchant_name,
        "total_cents": total_cents,
        "incurred_date": incurred_date,
        "ocr_confidence": avg_conf,
        "needs_manual_review": needs_manual_review,
        "ocr_raw_text": raw_text[:2000],
        "line_items": line_items,
    }


def parse_forwarded_utility_email(subject: str, body_text: str) -> Dict[str, object]:
    # TODO(roadmap): Detect recurring parent_bills from forwarded electric/water statement emails.
    return {
        "detected": False,
        "vendor_name": subject[:60],
        "amount_cents": 0,
        "source": "email_forward_stub",
    }
