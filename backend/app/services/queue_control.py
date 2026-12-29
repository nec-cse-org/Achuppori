"""Administrator decisions about print jobs: cancel before printing, or settle an unconfirmed print."""
import logging
from datetime import datetime, timezone
from app.db.models.order import Order, OrderStatus
from app.db.models.print_job import PrintJob, PrintJobStatus
from app.db.models.otp import OTP
from app.db.models.payment import Payment, PaymentStatus
from app.services.audit_service import audit_service
from app.services.refund_service import refund_service
from app.services.printer_availability import recent
from app.utils.errors import AppException
from app.utils.state_machine import validate_job_transition, validate_order_transition

UNCONFIRMED = ("SUBMISSION_UNKNOWN", "STATUS_UNKNOWN")


def needs_decision(db, job):
    """A started print that no station can finish: outcome unknown, or the station is gone."""
    if job.status != PrintJobStatus.PRINTING:
        return False
    if job.error_code in UNCONFIRMED:
        return True
    from app.db.models.print_server import PrintServer
    server = db.get(PrintServer, job.server_id)
    return not server or not recent(server.last_heartbeat)


def resolve_unconfirmed_job(db, job_id, printed, admin):
    """Close a print after staff checked the printer: completed, or failed with a full refund."""
    candidate = db.get(PrintJob, job_id)
    if not candidate:
        raise AppException(404, "NOT_FOUND", "Print job not found.")
    from app.services.payment_service import payment_service
    order = payment_service.lock_order(db, candidate.order_id)
    job = db.query(PrintJob).filter_by(id=job_id).with_for_update().populate_existing().one()
    if not needs_decision(db, job):
        raise AppException(409, "PRINT_NOT_UNCONFIRMED", "This print does not need a decision. Refresh its status.")
    now = datetime.now(timezone.utc)
    job_status, order_status = ((PrintJobStatus.COMPLETED, OrderStatus.COMPLETED) if printed
                                else (PrintJobStatus.FINAL_FAILED, OrderStatus.FAILED))
    validate_job_transition(job.status, job_status)
    validate_order_transition(order.status, order_status)
    audit_service.log(db, action="UNCONFIRMED_PRINT_RESOLVED", user_id=admin.id, entity_type="PrintJob",
                      entity_id=job.id, meta_data={"order_id": order.id, "printed": printed,
                                                   "error_code": job.error_code, "cups_job_id": job.cups_job_id})
    job.status, job.completed_at, job.updated_at = job_status, now, now
    order.status, order.updated_at = order_status, now
    if printed:
        job.error_code = job.error_message = None
        from app.db.models.document import Document
        from app.services.document_retention import release_after_print
        release_after_print(db.get(Document, order.document_id), now, db=db, order_id=order.id)
    else:
        job.error_code, job.error_message = "NOT_PRINTED", "Staff confirmed that this order did not print."
        payment = db.query(Payment).filter_by(order_id=order.id).first()
        if payment and payment.status == PaymentStatus.CAPTURED:
            # The worker submits the refund after this commit.
            refund_service.request_refund(db, order.id, "Staff confirmed that the order did not print")
    db.commit()
    try:
        from app.services.email_service import email_service
        email_service.notify_order_status(db, order, order.status, extra_info={"error_message": job.error_message})
    except Exception:
        logging.getLogger(__name__).warning("Status email deferred for job %s", job.id)
    return {"status": job.status.value, "jobId": job.id}


def cancel_queued_job(db, job_id, admin):
    candidate = db.get(PrintJob, job_id)
    if not candidate:
        raise AppException(404, "NOT_FOUND", "Print job not found.")
    from app.services.payment_service import payment_service
    order = payment_service.lock_order(db, candidate.order_id)
    job = db.query(PrintJob).filter_by(id=job_id).with_for_update().populate_existing().one()
    if job.status == PrintJobStatus.CANCELLED:
        # Repair cancellations made by older releases without a refund intent.
        payment = db.query(Payment).filter_by(order_id=order.id).first()
        if payment and payment.status == PaymentStatus.CAPTURED:
            refund_service.request_refund(db, order.id, "Administrator cancelled queued job")
            db.commit()
        return {"status": "CANCELLED", "jobId": job.id}
    if (job.status not in (PrintJobStatus.QUEUED, PrintJobStatus.RELEASED) or job.cups_job_id
            or order.status not in (OrderStatus.CREATED, OrderStatus.PAID, OrderStatus.JOB_QUEUED, OrderStatus.WAITING_FOR_OTP, OrderStatus.RELEASED)):
        raise AppException(409, "JOB_ALREADY_STARTED", "The station has already claimed this job. Check the printer queue before stopping it.")
    now = datetime.now(timezone.utc)
    for otp in db.query(OTP).filter_by(order_id=order.id, active=True).all():
        otp.active = False
    cfg = dict(order.print_settings or {})
    for value in cfg.get("printer_otps", {}).values():
        if isinstance(value, dict):
            value["active"] = False
    order.print_settings = cfg
    job.status = PrintJobStatus.CANCELLED
    job.error_code = "ADMIN_CANCELLED"
    job.error_message = "Cancelled by administrator before station submission."
    job.completed_at = now
    job.updated_at = now
    order.status = OrderStatus.CANCELLED
    order.updated_at = now
    audit_service.log(db, action="QUEUED_JOB_CANCELLED", user_id=admin.id, entity_type="PrintJob", entity_id=job.id)
    payment = db.query(Payment).filter_by(order_id=order.id).first()
    if payment and payment.status == PaymentStatus.CAPTURED:
        refund_service.request_refund(db, order.id, "Administrator cancelled queued job")
    # Cancellation, revoked release codes and the refund intent commit together.
    # The worker submits the request using its persisted idempotency key.
    db.commit()
    return {"status": "CANCELLED", "jobId": job.id}
