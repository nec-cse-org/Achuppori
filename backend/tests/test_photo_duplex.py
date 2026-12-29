from io import BytesIO

import pytest
from PIL import Image
from pypdf import PdfReader

from app.db.models.order import Order
from app.db.models.printer import Printer
from app.services.job_service import JobService
from app.utils.document_inspector import merge
from tests.conftest import create_sample_pdf


@pytest.mark.parametrize("count", [2, 3, 4])
def test_photos_fill_both_sides_in_capture_order(tmp_path, count):
    items = []
    for i in range(count):
        path = tmp_path / f"{i}.jpg"
        Image.new("RGB", (40, 60), (40 * i, 0, 0)).save(path)
        items.append(dict(path=path, is_image=True, copies=2, orientation="portrait",
                          sides="two-sided-short-edge"))

    output = tmp_path / "merged.pdf"
    assert merge(items, output) == 2 * count + count % 2
    colors = []
    for page in PdfReader(output).pages:
        assert (round(page.mediabox.width), round(page.mediabox.height)) == (595, 842)
        if not page.images:
            colors.append(None)
        else:
            colors.append(round(page.images[0].image.getpixel((0, 0))[0] / 40))
    sequence = list(range(count))
    assert colors == sequence + [None] * (count % 2) + sequence


def test_scans_and_images_share_sheets_but_uploaded_pdfs_start_fresh(client, test_print_server, db_session):
    db_session.get(Printer, "TEST-PRINTER-0").supports_duplex = True
    db_session.commit()
    photo = BytesIO()
    Image.new("RGB", (100, 150), "blue").save(photo, "JPEG")
    items = []
    for kind in ["scan", "image", "scan", "pdf", "scan", "scan"]:
        file = ("photo.jpg", photo.getvalue(), "image/jpeg") if kind == "image" else (
            "file.pdf", create_sample_pdf(1), "application/pdf")
        response = client.post("/api/documents/upload", files={"file": file})
        assert response.status_code == 201, response.text
        items.append({"documentId": response.json()["documentId"],
                      "sourceCategory": "scan" if kind == "scan" else "upload",
                      "settings": {"sides": "two-sided-long-edge"}})
    result = client.post("/api/orders", json={"printServerId": test_print_server.id, "items": items})
    assert result.is_success, result.text
    order = db_session.get(Order, result.json()["id"])
    assert order.total_pages == 6
    assert order.print_settings["output_pages"] == 8
    # Scan, photo, scan, blank, PDF, blank, scan, scan.
    assert [JobService.billable_progress(order, i) for i in range(9)] == [
        (n, 6) for n in [0, 1, 2, 3, 3, 4, 4, 5, 6]
    ]
    assert JobService.refund_amount(order, 2) == order.amount * 4 / 6


def test_existing_scans_keep_original_refund_layout():
    # Previously merged files still contain blank backs between scans.
    scan = dict(source_category="scan", pages=1, copies=1, sides="two-sided-long-edge")
    order = Order(amount=6, print_settings={"output_pages": 3, "items": [scan, scan]})
    assert JobService.refund_amount(order, 2) == 3


def test_simplex_and_copy_count_changes_end_a_photo_sequence():
    photo = dict(photo_sequence=True, pages=1, copies=1, sides="two-sided-long-edge")
    items = [photo, dict(photo, copies=2), dict(photo, sides="one-sided"), photo, photo]
    order = Order(print_settings={"output_pages": 10, "items": items})
    assert [JobService.billable_progress(order, i) for i in range(11)] == [
        (n, 6) for n in [0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 6]
    ]
