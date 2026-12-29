"""Two-sided photos share sheets, photos are sized for paper, and refunds follow the same layout."""
import io

import pytest
from PIL import Image
from pypdf import PdfReader

from app.db.models.order import Order
from app.db.models.document import Document
from app.db.models.printer import Printer
from app.services.job_service import JobService
from app.services.storage_service import storage_service
from app.utils.document_inspector import merge
from tests.conftest import create_sample_pdf

DUPLEX = "two-sided-long-edge"


def photo(size=(300, 400), colour="red", mode="RGB", fmt="JPEG", **save):
    buf = io.BytesIO()
    Image.new(mode, size, colour).save(buf, format=fmt, **save)
    return buf.getvalue()


def upload(client, content, name, mime):
    response = client.post("/api/documents/upload", files={"file": (name, content, mime)})
    assert response.status_code == 201, response.text
    return response.json()["documentId"]


def place(client, db, station, files, **common):
    """files: ('photo'|pdf page count, settings). Returns the order and what each printed side holds."""
    db.get(Printer, "TEST-PRINTER-0").supports_duplex = True
    db.commit()
    items = []
    for kind, settings in files:
        doc = (upload(client, photo(), "p.jpg", "image/jpeg") if kind == "photo"
               else upload(client, create_sample_pdf(kind), "f.pdf", "application/pdf"))
        items.append({"documentId": doc, "settings": {**common, **settings}})
    response = client.post("/api/orders", json={"printServerId": station.id, "items": items})
    assert response.status_code in (200, 201), response.text
    order = db.get(Order, response.json()["id"])
    path = storage_service.resolve_storage_key(db.get(Document, order.document_id).storage_key)
    return order, ["I" if "/XObject" in (page.get("/Resources") or {}) else "." for page in PdfReader(path).pages]


P2, P1 = ("photo", {"sides": DUPLEX}), ("photo", {})
P2x2 = ("photo", {"sides": DUPLEX, "copies": 2})


@pytest.mark.parametrize("files,sides", [
    ([P2] * 2, "II"),
    ([P2] * 3, "III"),
    ([P2] * 4, "IIII"),
    ([P2x2] * 3, "III.III"),            # Each set is complete and starts on its own sheet.
    ([P2, P2x2], "I.I.I"),              # Different copy counts cannot share sheets.
    ([P2x2, P2], "I.I.I"),
    ([P1] * 3, "III"),                  # A single-sided order needs no blanks.
    ([P2, P2, P1], "III."),             # A single-sided photo keeps an empty back.
    ([P1, P2, P2], "I.II"),
    ([P2, (3, {"sides": DUPLEX}), P2, P2], "I....." + "II"),  # A PDF starts and ends on its own sheet.
    ([(1, {"sides": DUPLEX}), (1, {"sides": DUPLEX})], "..."),
])
def test_layout_and_refunds_agree(client, db_session, test_print_server, files, sides):
    order, printed = place(client, db_session, test_print_server, files)
    assert "".join(printed) == sides
    assert order.print_settings["output_pages"] == len(sides)
    # The refund mapping must follow every side: nothing at zero, everything at the end, never backwards.
    progress = [JobService.billable_progress(order, count) for count in range(len(sides) + 1)]
    assert {total for _, total in progress} == {order.total_pages}
    delivered = [done for done, _ in progress]
    assert delivered[0] == 0 and delivered[-1] == order.total_pages
    assert all(0 <= after - before <= 1 for before, after in zip(delivered, delivered[1:]))
    if any(kind != "photo" for kind, _ in files) or order.print_settings["sides"] == "one-sided":
        return
    assert [after - before for before, after in zip(delivered, delivered[1:])] == [int(s == "I") for s in sides]


def test_price_does_not_change_with_layout(client, db_session, test_print_server):
    duplex, _ = place(client, db_session, test_print_server, [P2] * 3)
    simplex, _ = place(client, db_session, test_print_server, [P1] * 3)
    assert duplex.amount == simplex.amount and duplex.total_pages == simplex.total_pages == 3


def test_orders_paid_before_the_change_keep_their_refund_layout():
    item = {"pages": 1, "copies": 1, "sides": DUPLEX}
    order = Order(amount=3, total_pages=3, copies=1,
                  print_settings={"output_pages": 5, "sides": DUPLEX, "items": [item] * 3})
    assert [JobService.billable_progress(order, n)[0] for n in range(6)] == [0, 1, 1, 2, 2, 3]


def merged(tmp_path, content, name="p.jpg", orientation="portrait", paper="A4"):
    source = tmp_path / name
    source.write_bytes(content)
    merge([dict(path=str(source), pages=[1], copies=1, sides="one-sided", orientation=orientation,
                paper_size=paper, is_image=True)], str(tmp_path / "out.pdf"))
    page, = PdfReader(tmp_path / "out.pdf").pages
    return page, page.images[0].image.convert("RGB")


@pytest.mark.parametrize("size", [(4000, 3000), (3000, 4000), (50, 60), (4000, 40), (2000, 2000)])
@pytest.mark.parametrize("orientation", ["portrait", "landscape"])
@pytest.mark.parametrize("paper,box", [("A4", (595.5, 841.7)), ("Letter", (612, 792)), ("Legal", (612, 1008))])
def test_photo_fills_the_chosen_paper(tmp_path, size, orientation, paper, box):
    page, image = merged(tmp_path, photo(size), orientation=orientation, paper=paper)
    if orientation == "landscape":
        box = box[::-1]
    # The page is exactly the paper; the photo is fitted and centred on it.
    assert (float(page.mediabox.width), float(page.mediabox.height)) == pytest.approx(box, abs=0.5)
    scale, _, _, _, x, y = [float(v) for v in page.get_contents().operations[1][0]]
    width, height = scale * image.width, scale * image.height
    assert max(width / box[0], height / box[1]) == pytest.approx(1, abs=0.002)
    assert (2 * x + width, 2 * y + height) == pytest.approx(box, abs=0.5)
    assert max(image.size) <= max(box) / 72 * 300 + 2
    if max(size) < 1000:
        assert sorted(image.size) == sorted(size)  # Small photos are never blown up.
    assert max(image.size) / min(image.size) == pytest.approx(max(size) / min(size), rel=0.05)


def test_phone_rotation_tag_prints_upright(tmp_path):
    raw = Image.new("RGB", (400, 300), "white")
    raw.paste("red", (0, 0, 100, 300))  # Tag 6: the stored left edge is the top of the photo.
    exif = Image.Exif()
    exif[0x0112] = 6
    buf = io.BytesIO()
    raw.save(buf, format="JPEG", exif=exif)
    _, image = merged(tmp_path, buf.getvalue())
    assert image.width < image.height
    top, bottom = image.getpixel((image.width // 2, 5)), image.getpixel((image.width // 2, image.height - 5))
    assert top[1] < 80 and bottom[1] > 200


@pytest.mark.parametrize("mode,colour", [("RGBA", (0, 0, 0, 0)), ("LA", (0, 0))])
def test_transparent_background_prints_white(tmp_path, mode, colour):
    _, image = merged(tmp_path, photo(mode=mode, colour=colour, fmt="PNG"), "p.png")
    assert min(image.getpixel((10, 10))) > 250


@pytest.mark.parametrize("mode,colour", [("1", 1), ("L", 255), ("P", 0), ("I;16", 65535), ("CMYK", (0, 0, 0, 0))])
def test_every_accepted_colour_mode_prints(tmp_path, mode, colour):
    name, fmt = ("p.jpg", "JPEG") if mode == "CMYK" else ("p.png", "PNG")
    page, _ = merged(tmp_path, photo((2500, 3000), colour, mode, fmt), name)
    assert float(page.mediabox.width) < 597


def test_damaged_rotation_tag_does_not_stop_the_print(tmp_path):
    page, _ = merged(tmp_path, photo(exif=b"Exif\x00\x00garbage-not-tiff"))
    assert float(page.mediabox.height) < 843


def rulebook(items):
    """What each printed side must hold, written from the printing rules and not from merge()."""
    sides, previous = [], None
    two_sided_order = any(i["sides"] != "one-sided" for i in items)
    runs = []
    for item in items:
        joins = (previous and item["photo_sequence"] and previous["photo_sequence"]
                 and item["sides"] == previous["sides"] != "one-sided" and item["copies"] == previous["copies"])
        runs[-1].append(item) if joins else runs.append([item])
        previous = item
    for run in runs:
        for _ in range(run[0]["copies"]):
            if two_sided_order and len(sides) % 2:
                sides.append(None)
            for item in run:
                for number in item["pages"]:
                    sides.append((item["id"], number))
                    if two_sided_order and item["sides"] == "one-sided":
                        sides.append(None)
    return sides


def test_random_mixes_of_photos_scans_and_pdfs_follow_the_rules(tmp_path):
    """Every page prints once per copy, in order, on the right side, and refunds match."""
    import random
    from pypdf import PdfWriter
    rng = random.Random(20261230)

    def grey(level):  # Each page is one flat grey, so its content names it.
        return photo((60, 80), (level, level, level), fmt="PNG")

    pictures, level_of = [], {}
    for n in range(6):
        path = tmp_path / f"photo{n}.png"
        level_of[(f"photo{n}", 1)] = 10 * (n + 1)
        path.write_bytes(grey(10 * (n + 1)))
        pictures.append((f"photo{n}", path, 1))
    papers = []
    for n, count in enumerate([1, 2, 3, 4]):
        writer = PdfWriter()
        for number in range(1, count + 1):
            level_of[(f"pdf{n}", number)] = 80 + 40 * n + 10 * number
            buf = io.BytesIO()
            Image.new("RGB", (60, 80), (80 + 40 * n + 10 * number,) * 3).save(buf, "PDF")
            writer.append(buf)
        path = tmp_path / f"pdf{n}.pdf"
        writer.write(path)
        papers.append((f"pdf{n}", path, count))
    assert len(set(level_of.values())) == len(level_of)

    out = tmp_path / "order.pdf"
    for _ in range(250):
        binding = rng.choice([DUPLEX, "two-sided-short-edge"])
        items = []
        for _ in range(rng.randint(2, 10)):
            kind = rng.choice(["photo", "scan", "pdf"])
            name, path, count = rng.choice(pictures if kind == "photo" else papers)
            items.append(dict(id=name, path=str(path), is_image=kind == "photo", photo_sequence=kind != "pdf",
                              pages=sorted(rng.sample(range(1, count + 1), rng.randint(1, count))),
                              copies=rng.choice([1, 1, 1, 2, 3]), sides=rng.choice(["one-sided", binding, binding]),
                              orientation=rng.choice(["portrait", "landscape"]), paper_size="A4"))
        expected = rulebook(items)
        assert merge(items, str(out)) == len(expected)
        printed = [round(sum(p.images[0].image.convert("L").resize((1, 1)).getdata())) if p.images else None
                   for p in PdfReader(out).pages]
        wanted = [level_of[side] if side else None for side in expected]
        assert all((a is None) == (b is None) and (a is None or abs(a - b) <= 3)
                   for a, b in zip(printed, wanted)), (items, printed, wanted)
        total = sum(len(i["pages"]) * i["copies"] for i in items)
        saved = [{k: i[k] for k in ("photo_sequence", "copies", "sides")} | {"pages": len(i["pages"])} for i in items]
        order = Order(total_pages=total, copies=1, print_settings={"output_pages": len(expected), "items": saved})
        for count in range(len(expected) + 1):
            assert JobService.billable_progress(order, count) == (sum(s is not None for s in expected[:count]), total)


def test_many_copies_of_one_photo_store_it_once(tmp_path):
    source = tmp_path / "noise.jpg"
    Image.effect_noise((1500, 2000), 90).convert("RGB").save(source, quality=92)
    item = dict(path=str(source), pages=[1], sides=DUPLEX, orientation="portrait", paper_size="A4", is_image=True)
    merge([dict(item, copies=1)], str(tmp_path / "one.pdf"))
    assert merge([dict(item, copies=100)], str(tmp_path / "many.pdf")) == 199
    assert (tmp_path / "many.pdf").stat().st_size < 2 * (tmp_path / "one.pdf").stat().st_size


def test_admin_sheet_count_matches_the_printed_file():
    from app.db.models.print_job import PrintJob, PrintJobStatus
    from app.services.report_service import ReportService
    job = PrintJob(id="J", order_id="O", server_id="S", status=PrintJobStatus.COMPLETED)

    def sheets(pages, copies, **settings):
        order = Order(id="O", total_pages=pages, copies=copies, amount=1, print_settings=settings)
        return ReportService._format_job_detail(job, order, None, None, None, None).total_sheets

    assert sheets(3, 2) == 6
    assert sheets(3, 2, sides=DUPLEX) == 4
    assert sheets(3, 1, sides=DUPLEX, output_pages=5, items=[{"pages": 1}] * 3) == 3
    assert sheets(3, 1, output_pages=3, items=[{"pages": 1}] * 3) == 3


def test_sideways_photo_and_sideways_scan_turn_the_same_way(tmp_path):
    """They can share a sheet, so one must not be upside down against the other."""
    raw = Image.new("RGB", (400, 300), "white")
    raw.paste("black", (0, 0, 100, 300))
    raw.save(tmp_path / "p.png")
    raw.save(tmp_path / "scan.pdf")
    common = dict(pages=[1], copies=1, sides=DUPLEX, orientation="portrait", paper_size="A4", photo_sequence=True)
    merge([dict(common, path=str(tmp_path / "p.png"), is_image=True),
           dict(common, path=str(tmp_path / "scan.pdf"), is_image=False)], str(tmp_path / "out.pdf"))
    photo_side, scan_side = PdfReader(tmp_path / "out.pdf").pages
    # The dark left edge is turned to the top on both.
    turned = photo_side.images[0].image.convert("L")
    assert photo_side.rotation == 0 and turned.getpixel((150, 10)) < 60 < 200 < turned.getpixel((150, turned.height - 10))
    assert scan_side.rotation == 90
