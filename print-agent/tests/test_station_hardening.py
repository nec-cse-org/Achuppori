from unittest.mock import Mock

import pytest

from app.config import config
from app.main import listen_host
from app.services.backend_client import BackendClient
from app.utils.errors import BackendCommunicationException, OTPReleaseException


@pytest.mark.parametrize("path", ["/health", "/kiosk", "/local/status", "/kiosk/qr-status"])
def test_production_is_loopback_only(monkeypatch, agent_client, path):
    monkeypatch.setattr(config, "ENVIRONMENT", "production")
    monkeypatch.setenv("HOST", "0.0.0.0")
    assert listen_host() == "127.0.0.1"
    assert agent_client.get(path, environ_overrides={"REMOTE_ADDR": "192.0.2.2"}).status_code == 403
    assert agent_client.get(path, headers={"Host": "untrusted.invalid"}).status_code == 403
    assert agent_client.get(path, base_url="http://127.0.0.1:5001").status_code == 200


def test_agent_never_forwards_claims_or_otp_to_redirects():
    client = BackendClient()
    client.session = Mock()
    client.session.post.return_value.status_code = 307
    client.session.get.return_value.status_code = 302
    with pytest.raises(BackendCommunicationException):
        client.poll_jobs()
    assert client.claim_job("sample", "test") is None
    with pytest.raises(OTPReleaseException):
        client.release_job("000000")
    assert not client._deliver_status("sample", {"status": "PRINTING"})
    for call in [*client.session.post.call_args_list, *client.session.get.call_args_list]:
        assert call.kwargs["allow_redirects"] is False


def test_production_never_uses_or_deletes_development_files(tmp_path, monkeypatch):
    from app.services import file_service
    from app.services.backend_client import backend_client
    from app.utils.errors import StorageException
    monkeypatch.setattr(config, "ENVIRONMENT", "production")
    monkeypatch.setattr(file_service, "__file__", str(tmp_path / "print-agent/app/services/file_service.py"))
    monkeypatch.setattr(backend_client, "download_file", Mock(return_value=False))
    shared = tmp_path / "storage/document.pdf"
    shared.parent.mkdir()
    shared.write_bytes(b"fixture")
    service = file_service.FileService(tmp_path / "spool")
    with pytest.raises(StorageException):
        service.resolve_and_verify_file("document.pdf")
    service.cleanup_file(shared)
    assert shared.exists()


def test_download_rejects_redirect_and_cleans_partial_file(tmp_path, monkeypatch):
    client = BackendClient()
    client.session = Mock()
    monkeypatch.setattr(config, "MIN_FREE_DISK_MB", 0)
    resp = client.session.get.return_value
    resp.status_code = 307
    dest = tmp_path / "document.pdf"
    assert not client.download_file("document.pdf", dest)
    assert client.session.get.call_args.kwargs["allow_redirects"] is False
    resp.status_code = 200
    resp.iter_content.side_effect = OSError()
    assert not client.download_file("document.pdf", dest)
    assert not dest.exists() and not list(tmp_path.glob("*.part"))
    assert resp.close.call_count == 2
