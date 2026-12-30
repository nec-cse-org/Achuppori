"""A browser can outlive the guest session it refers to (30-day expiry, sign-out in
another tab, a cleared table or cookie). That must never lock a customer out."""
import pytest

from app.config.security import hash_token
from app.db.models.revoked_session import RevokedSession
from app.db.models.security_state import GuestSession
from tests.conftest import create_sample_pdf, customer_token, sign_out

ORIGIN = {"Origin": "https://nec.edu.in"}
GUEST = "sess_browser_cookie_reference"


def upload(client, headers=None):
    return client.post("/api/documents/upload", headers=headers or {},
                       files={"file": ("a.pdf", create_sample_pdf(1), "application/pdf")})


def end_guest(db_session, token, how):
    record = db_session.get(GuestSession, hash_token(token))
    if how == "deleted":
        db_session.delete(record)
    elif how == "expired":
        record.expires_at = record.created_at
    else:
        db_session.add(RevokedSession(token_hash=hash_token(token)))
    db_session.commit()


@pytest.mark.parametrize("how", ["deleted", "expired", "revoked"])
def test_signed_in_customer_is_not_blocked_by_a_dead_guest_session(client, db_session, how):
    end_guest(db_session, client.headers["X-Customer-Session"], how)
    assert upload(client).status_code == 201
    assert client.get("/api/orders").status_code == 200


@pytest.mark.parametrize("how", ["deleted", "expired", "revoked"])
def test_dead_guest_session_grants_nothing_on_its_own(client, db_session, how):
    guest = {"Authorization": "Bearer " + client.headers["X-Customer-Session"]}
    document = upload(client, guest).json()["documentId"]
    sign_out(client)
    assert client.get(f"/api/documents/{document}", headers=guest).status_code == 200
    end_guest(db_session, client.headers["X-Customer-Session"], how)
    assert client.get(f"/api/documents/{document}", headers=guest).status_code == 401
    # Nor may an account reach guest records through the dead session it still carries.
    account = {"Authorization": "Bearer " + customer_token(db_session, "other@nec.edu.in")}
    assert client.get(f"/api/documents/{document}", headers=account).status_code == 404


def test_signed_out_account_stays_out_whatever_guest_session_it_carries(client, db_session):
    token = client.headers["Authorization"][7:]
    end_guest(db_session, client.headers["X-Customer-Session"], "deleted")
    db_session.add(RevokedSession(token_hash=hash_token(token)))
    db_session.commit()
    assert client.get("/api/orders").status_code == 401


def test_ordering_as_a_live_guest_asks_for_an_account(client, test_print_server):
    sign_out(client)
    response = client.post("/api/orders", json={})
    assert (response.status_code, response.json()["error"]) == (401, "UNAUTHENTICATED")


def test_browser_with_a_lost_guest_cookie_can_start_again(client):
    sign_out(client)
    client.headers.pop("X-Customer-Session")
    marker = {**ORIGIN, "Authorization": "Bearer " + GUEST, "X-Customer-Session": GUEST}
    lost = upload(client, marker)
    assert (lost.status_code, lost.json()["error"]) == (401, "SESSION_EXPIRED")
    client.base_url = "https://testserver"
    assert client.post("/api/sessions", headers=ORIGIN).json()["token"] == GUEST
    assert upload(client, marker).status_code == 201


def start(client, saved):
    """What an app holding a session from before cookies sends."""
    client.base_url = "https://testserver"
    return client.post("/api/sessions?migrate=true", headers={**ORIGIN, "X-Customer-Session": saved})


@pytest.mark.parametrize("how", ["deleted", "expired", "revoked", "malformed"])
def test_a_dead_saved_session_is_replaced_when_starting_one(client, db_session, how):
    old = client.headers["X-Customer-Session"]
    guest = {"Authorization": "Bearer " + old, "X-Customer-Session": old}
    document = upload(client, guest).json()["documentId"]
    sign_out(client)
    client.headers.pop("X-Customer-Session")
    if how == "malformed":
        old = "undefined"
    else:
        end_guest(db_session, old, how)
    response = start(client, old)
    assert response.status_code == 201, response.text
    assert client.cookies["achuppori_guest"] not in (old, "")
    marker = {**ORIGIN, "Authorization": "Bearer " + GUEST, "X-Customer-Session": GUEST}
    assert upload(client, marker).status_code == 201
    # The new session never inherits what the ended one owned.
    assert client.get(f"/api/documents/{document}", headers=marker).status_code == 404


def test_a_live_saved_session_keeps_its_files_when_moved_to_a_cookie(client):
    old = client.headers["X-Customer-Session"]
    document = upload(client, {"Authorization": "Bearer " + old, "X-Customer-Session": old}).json()["documentId"]
    sign_out(client)
    client.headers.pop("X-Customer-Session")
    assert start(client, old).status_code == 201
    assert client.cookies["achuppori_guest"] == old
    marker = {**ORIGIN, "Authorization": "Bearer " + GUEST, "X-Customer-Session": GUEST}
    assert client.get(f"/api/documents/{document}", headers=marker).status_code == 200
