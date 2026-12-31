import time
from typing import Generator
from app.config.database import SessionLocal

SETTINGS_SECONDS = 5
_settings_due = 0.0


def get_db() -> Generator:
    global _settings_due
    db = SessionLocal()
    try:
        # Saving settings reloads them at once; this only picks up changes made elsewhere.
        if time.monotonic() >= _settings_due:
            from app.services.settings_service import load_platform_settings
            load_platform_settings(db)
            # A request can wait for a thread before its next step. Ending the transaction
            # returns the connection, so waiting requests cannot use up the pool.
            db.commit()
            _settings_due = time.monotonic() + SETTINGS_SECONDS
        yield db
    finally:
        db.close()
