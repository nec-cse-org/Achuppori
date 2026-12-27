"""Report recovery using the existing heartbeat and an optional station mail relay."""
import json
import os
import uuid
import smtplib
import ssl
import threading
import time
from email.message import EmailMessage

from app.config import config
from app.utils.logging import agent_logger


def _send_notice(queue):
    # Mail delivery must never delay polling or expose relay credentials in logs.
    try:
        message = EmailMessage()
        message["From"] = os.environ["RECOVERY_MAIL_FROM"]
        message["To"] = os.environ["RECOVERY_MAIL_TO"]
        message["Subject"] = "Achuppori printer recovery"
        message.set_content(f"Station {config.AGENT_ID} reported that the paper jam cleared on {queue}.")
        with smtplib.SMTP(os.environ["RECOVERY_SMTP_HOST"],
                          int(os.getenv("RECOVERY_SMTP_PORT", "587")), timeout=8) as relay:
            relay.starttls(context=ssl.create_default_context())
            if os.getenv("RECOVERY_SMTP_USER"):
                relay.login(os.environ["RECOVERY_SMTP_USER"], os.environ["RECOVERY_SMTP_PASSWORD"])
            relay.send_message(message)
        return True
    except (OSError, ValueError, KeyError, smtplib.SMTPException) as exc:
        agent_logger.warning("Recovery email failed for %s (%s)", queue, type(exc).__name__)
    return False


class JamRecovery:
    def __init__(self, journal):
        self._journal = journal
        self._lock = threading.Lock()
        self._worker = None
        self._recent = {}

    def annotate(self, printers):
        """Persist fault transitions before dispatch. A restart retries unsent notices."""
        now = time.monotonic()
        mail = bool(os.getenv("RECOVERY_SMTP_HOST"))
        with self._lock, self._journal.connect() as db:
            self._recent = {key: end for key, end in self._recent.items() if end > now}
            for row in printers:
                if row.get("status") == "DISCOVERED":
                    continue
                queue = row["cups_printer_name"]
                key = json.dumps([queue, row.get("device_uri")])
                detail = row.get("diagnostic") or ""
                if row.get("status") not in ("READY", "BUSY"):
                    self._recent.pop(key, None)
                    if "paper-jam" in detail.split("; "):
                        db.execute("""INSERT INTO jam_state VALUES (?, 1, NULL, ?)
                                      ON CONFLICT(device) DO UPDATE SET jammed=1, notice=NULL,
                                      observed=excluded.observed WHERE jammed=0""", (key, time.time()))
                    continue
                if db.execute("SELECT 1 FROM jam_state WHERE device=? AND jammed=1", (key,)).fetchone():
                    if mail:
                        db.execute("UPDATE jam_state SET jammed=0, notice=?, observed=? WHERE device=?",
                                   (uuid.uuid4().hex, time.time(), key))
                    else:
                        db.execute("DELETE FROM jam_state WHERE device=?", (key,))
                    self._recent[key] = now + 300
                    agent_logger.info("Paper path cleared on %s", queue)
                if key in self._recent:
                    row["diagnostic"] = "; ".join(filter(None, (detail, "Paper path cleared")))
            db.commit()
            if mail and (self._worker is None or not self._worker.is_alive()):
                pending = db.execute("SELECT device, notice FROM jam_state WHERE notice IS NOT NULL "
                                     "AND observed <= ? ORDER BY observed LIMIT 1", (time.time(),)).fetchone()
                if pending:
                    self._worker = threading.Thread(target=self._deliver, args=pending, daemon=True)
                    self._worker.start()

    def _deliver(self, device, notice):
        # One bounded worker. Never acknowledge a newer recovery after a slow send.
        sent = _send_notice(json.loads(device)[0])
        with self._journal.connect() as db:
            if sent:
                db.execute("DELETE FROM jam_state WHERE device=? AND notice=?", (device, notice))
            else:
                db.execute("UPDATE jam_state SET observed=? WHERE device=? AND notice=?",
                           (time.time() + 60, device, notice))
