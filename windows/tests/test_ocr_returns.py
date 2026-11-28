"""Synthetic OCR provision and the current user's fixed return slot."""

import base64
import hashlib
import json
import os
import subprocess
import sys
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from threading import Event, Thread

import pytest

from gaocaozuo.errors import AppError
from gaocaozuo.ocr_provider import OcrProvider

pytestmark = pytest.mark.skipif(os.name != "nt", reason="requires Windows return-directory handles")

SOURCE = "com.gaoseries.GaoWenJian"
RESEARCH = "com.academic-achievement.manager"
TARGET = "com.gaoseries.GaoCaoZuo"


class Clock:
    now = datetime(2026, 11, 27, 12, tzinfo=timezone.utc)

    def __call__(self):
        return self.now


class SyntheticOcr:
    def __init__(self, failure=False):
        self.calls = 0
        self.failure = failure

    def recognize_paths(self, paths, languages, *, names, retain_rasters):
        self.calls += 1
        if self.failure:
            raise AppError("synthetic OCR failure", "fixture")
        attachment, = paths
        assert names == ["scan.png"]
        return {"id": "fixture", "status": "completed", "sources": [{
            "sha256": digest(attachment.read_bytes()),
            "pages": [{"page": 1, "status": "completed", "lines": ["sample"], "error": None}],
        }]}

    def source_export(self, identifier, format, index):
        assert (identifier, format, index) == ("fixture", "text", 0)
        return b"synthetic recognized text"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def stamp(value):
    return value.strftime("%Y-%m-%dT%H:%M:%SZ")


def fixture(tmp_path, *, sender=SOURCE, uppercase=False, failure=False):
    clock = Clock()
    recognizer = SyntheticOcr(failure)
    root = tmp_path / "LocalAppData" / "GaoSeries" / "GaoAction" / "OcrReturns-v1"
    private_store = tmp_path / "provider"
    provider = OcrProvider(private_store, clock=clock, session_factory=lambda: recognizer, return_root=root)
    source = tmp_path / "incoming.gaoaction"
    item = b"synthetic source image"
    (source / "payload").mkdir(parents=True)
    (source / "payload" / "scan.png").write_bytes(item)
    identifier = str(uuid.uuid4())
    expires = stamp(clock.now + timedelta(seconds=120))
    request = {"schemaVersion": 1, "kind": "request", "requestID": identifier.upper() if uppercase else identifier,
               "action": "ocr.files", "sourceBundleID": sender, "targetBundleID": TARGET,
               "createdAt": stamp(clock.now), "expiresAt": expires, "nonce": base64.b64encode(b"n" * 32).decode(),
               "parameters": {"outputs": ["text"]}, "references": [], "items": [{"relativePath": "scan.png",
               "uti": "public.png", "id": "original-1", "byteCount": len(item), "sha256": digest(item)}]}
    # Deliberate whitespace makes this distinguishable from hashes of parsed/reserialized JSON.
    raw = json.dumps(request, indent=3).encode() + b"\r\n  "
    (source / "manifest.json").write_bytes(raw)
    ticket = {"schemaVersion": 1, "requestID": identifier, "action": "ocr.files", "sourceBundleID": sender,
              "targetBundleID": TARGET, "requestManifestSHA256": digest(raw), "expiresAt": expires}
    return provider, clock, recognizer, source, root / identifier, ticket, request


def write_ticket(slot, ticket):
    slot.mkdir(parents=True, exist_ok=True)
    (slot / "request.json").write_bytes(json.dumps(ticket).encode())


def test_completed_job_releases_only_staged_input_and_keeps_retryable_outputs(tmp_path):
    provider, clock, recognizer, source, slot, ticket, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    original = source / "payload" / "scan.png"
    expected = original.read_bytes()
    provider.receive(source)
    assert (folder / "input-1.bin").read_bytes() == expected
    assert provider.approve(identifier, True)["status"] == "completed"
    assert not (folder / "input-1.bin").exists()
    assert original.read_bytes() == expected
    assert (folder / "outputs" / "OCR-1.txt").is_file()
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    write_ticket(slot, ticket)
    assert restarted.return_result(identifier)["autoReturn"]["status"] == "published"
    published = (slot / "result.gaoaction" / "manifest.json").read_bytes()
    clock.now += timedelta(seconds=120)
    assert restarted.return_result(identifier)["autoReturn"]["status"] == "published"
    assert (slot / "result.gaoaction" / "manifest.json").read_bytes() == published
    manual_ids = set()
    for _ in range(2):
        exported = restarted.export_result(identifier, tmp_path / "manual", True)
        assert exported["status"] == "completed"
        path = Path(exported["path"])
        result = json.loads((path / "manifest.json").read_bytes())
        manual_ids.add(result["requestID"])
        assert result["inReplyTo"] == identifier
        assert (path / "payload" / "OCR-1.txt").read_bytes() == (folder / "outputs" / "OCR-1.txt").read_bytes()
    assert len(manual_ids) == 2 and len(restarted.jobs()) == 1
    assert set(path.name for path in folder.iterdir()) == {"journal.json", "outputs"}
    assert recognizer.calls == 1


def test_pending_job_cancel_preserves_receipt_and_rejects_changed_duplicate(tmp_path):
    from gaocaozuo.app import App
    from gaocaozuo.web import dispatch

    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    write_ticket(slot, ticket)
    app = App(provider.root.parent)
    app.ocr_provider = provider
    assert app.activate({"package": str(source)})["review"]["status"] == "pending"
    with pytest.raises(AppError) as caught:
        dispatch(app, "/api/ocr-provider/cancel", {"requestID": identifier, "confirm": False})
    assert caught.value.code == "unauthorized"
    assert (folder / "input-1.bin").is_file()
    assert dispatch(app, "/api/ocr-provider/cancel", {"requestID": identifier, "confirm": True})["status"] == "cancelled"
    assert app.incoming_ocr_request["status"] == "cancelled"
    assert provider.receive(source)["status"] == "cancelled"
    assert provider.approve(identifier, True)["status"] == "cancelled"
    assert not (folder / "input-1.bin").exists() and recognizer.calls == 0
    assert provider._record(folder)["releasedInputIndexes"] == [0]
    assert (source / "payload" / "scan.png").is_file() and (slot / "request.json").is_file()
    original_manifest = source / "manifest.json"
    original_manifest.write_bytes(original_manifest.read_bytes() + b" ")
    with pytest.raises(AppError) as caught:
        provider.receive(source)
    assert caught.value.code == "conflict"


def test_only_unapproved_jobs_expire_at_the_transport_deadline(tmp_path):
    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    folder = provider.root / request["requestID"]
    provider.receive(source)
    clock.now += timedelta(seconds=119)
    assert provider.jobs()[0]["status"] == "pending" and (folder / "input-1.bin").is_file()
    clock.now += timedelta(seconds=1)
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    assert restarted.jobs()[0]["status"] == "expired"
    assert restarted._record(folder)["status"] == "cancelled"
    assert not (folder / "input-1.bin").exists() and recognizer.calls == 0
    assert not slot.exists() and (source / "payload" / "scan.png").is_file()


def test_failed_terminal_journal_write_leaves_input_and_reservation_is_released(tmp_path, monkeypatch):
    provider, _, recognizer, source, _, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    provider.receive(source)
    with monkeypatch.context() as patch:
        def fail_write(*_):
            raise AppError("synthetic journal save failure", "fixture")

        patch.setattr(provider, "_write_record", fail_write)
        with pytest.raises(AppError, match="synthetic journal"):
            provider.cancel(identifier, True)
        assert (folder / "input-1.bin").is_file() and provider._record(folder)["status"] == "pending"
    assert provider.cancel(identifier, True)["status"] == "cancelled"
    assert not (folder / "input-1.bin").exists() and recognizer.calls == 0


def test_restart_finishes_input_release_once_retained_outputs_are_verified(tmp_path, monkeypatch):
    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    provider.receive(source)
    with monkeypatch.context() as patch:
        def fail_release(*_):
            raise PermissionError("synthetic sharing failure")

        patch.setattr(provider, "_release_input", fail_release)
        assert provider.approve(identifier, True)["status"] == "completed"
    original_size = (folder / "input-1.bin").stat().st_size
    assert provider._record(folder)["inputBytes"] == original_size
    assert provider._record(folder).get("releasedInputIndexes") is None
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    output = folder / "outputs" / "OCR-1.txt"
    good_output = output.read_bytes()
    output.write_bytes(b"changed retained result")
    assert restarted.jobs()[0]["status"] == "completed" and (folder / "input-1.bin").is_file()
    output.write_bytes(good_output)
    assert restarted.jobs()[0]["status"] == "completed" and not (folder / "input-1.bin").exists()
    assert restarted._record(folder)["releasedInputIndexes"] == [0] and recognizer.calls == 1


def test_retained_outputs_remain_pinned_through_input_release(tmp_path, monkeypatch):
    provider, _, _, source, _, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    output = folder / "outputs" / "OCR-1.txt"
    release = provider._release_input

    def compete(path, item):
        with pytest.raises(PermissionError):
            output.write_bytes(b"concurrent modification")
        with pytest.raises(PermissionError):
            output.rename(output.with_suffix(".moved"))
        release(path, item)

    monkeypatch.setattr(provider, "_release_input", compete)
    provider.receive(source)
    assert provider.approve(identifier, True)["status"] == "completed"
    assert not (folder / "input-1.bin").exists()
    assert output.read_bytes() == b"synthetic recognized text"


def test_partial_input_release_uses_only_confirmed_remaining_budget(tmp_path, monkeypatch):
    from gaocaozuo import ocr_provider

    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    _, _, _, next_source, _, _, next_request = fixture(tmp_path / "next")
    second = b"synthetic second input"
    (source / "payload" / "second.png").write_bytes(second)
    request["items"].append({"relativePath": "second.png", "uti": "public.png", "id": "original-2",
                             "byteCount": len(second), "sha256": digest(second)})
    (source / "manifest.json").write_bytes(json.dumps(request).encode())
    provider.receive(source)
    identifier = request["requestID"]
    folder = provider.root / identifier
    blocked = folder / "input-2.bin"
    # The held file refuses Windows DELETE access until the reader closes it.
    with ocr_provider._open_windows_file(blocked):
        assert provider.cancel(identifier, True)["status"] == "cancelled"
        record = provider._record(folder)
        assert record["releasedInputIndexes"] == [0]
        assert not (folder / "input-1.bin").exists() and blocked.is_file()
        monkeypatch.setattr(ocr_provider, "MAX_STORE_BYTES", len(second) + next_request["items"][0]["byteCount"])
        assert provider.receive(next_source)["status"] == "pending"
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    assert {row["status"] for row in restarted.jobs()} == {"cancelled", "pending"}
    assert not blocked.exists() and restarted._record(folder)["releasedInputIndexes"] == [0, 1]
    assert recognizer.calls == 0


def test_restart_checkpoints_release_after_deletion_and_journal_write_failure(tmp_path, monkeypatch):
    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    provider.receive(source)
    write = provider._write_record

    def fail_checkpoint(path, record):
        if "releasedInputIndexes" in record:
            raise AppError("synthetic release checkpoint save failure", "fixture")
        write(path, record)

    monkeypatch.setattr(provider, "_write_record", fail_checkpoint)
    assert provider.cancel(identifier, True)["status"] == "cancelled"
    assert not (folder / "input-1.bin").exists()
    record = provider._record(folder)
    assert record["status"] == "cancelled" and record.get("releasedInputIndexes") is None
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    assert restarted.jobs()[0]["status"] == "cancelled"
    assert restarted._record(folder)["releasedInputIndexes"] == [0]
    assert recognizer.calls == 0


def test_cancel_never_removes_replaced_input_or_an_untracked_file(tmp_path):
    provider, _, recognizer, source, _, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    provider.receive(source)
    (folder / "input-1.bin").write_bytes(b"not the original staged copy")
    (folder / "input-2.bin").write_bytes(b"not in this journal")
    assert provider.cancel(identifier, True)["status"] == "cancelled"
    assert provider._record(folder).get("releasedInputIndexes") is None
    assert (folder / "input-1.bin").read_bytes() == b"not the original staged copy"
    assert (folder / "input-2.bin").read_bytes() == b"not in this journal"
    assert recognizer.calls == 0


def test_running_approval_cannot_lose_its_input_to_cancel_or_expiry(tmp_path):
    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    entered, resume = Event(), Event()
    replies = []
    recognize = recognizer.recognize_paths

    def paused_recognition(*args, **kwargs):
        entered.set()
        assert resume.wait(10)
        return recognize(*args, **kwargs)

    recognizer.recognize_paths = paused_recognition
    provider.receive(source)
    worker = Thread(target=lambda: replies.append(provider.approve(identifier, True)))
    worker.start()
    try:
        assert entered.wait(10)
        clock.now += timedelta(seconds=120)
        other = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
        assert other.jobs()[0]["status"] == "interrupted"
        with pytest.raises(AppError) as caught:
            other.cancel(identifier, True)
        assert caught.value.code == "busy"
        assert (folder / "input-1.bin").is_file()
    finally:
        resume.set()
        worker.join(10)
    assert [reply["status"] for reply in replies] == ["completed"]
    assert not (folder / "input-1.bin").exists()
    assert recognizer.calls == 1


def test_crashed_process_releases_native_reservation_and_preserves_interrupted_input(tmp_path):
    provider, clock, recognizer, source, slot, _, request = fixture(tmp_path)
    identifier = request["requestID"]
    folder = provider.root / identifier
    provider.receive(source)
    script = """\
import os, sys
from pathlib import Path
from gaocaozuo.ocr_provider import OcrProvider, _reserve
folder = Path(sys.argv[1])
provider = OcrProvider(folder.parent.parent)
with _reserve(folder, 'approval.lock'):
    record = provider._record(folder)
    record['status'] = 'executing'
    provider._write_record(folder, record)
    os._exit(7)
"""
    module_root = str(Path(__file__).resolve().parents[1] / "src")
    ended = subprocess.run([sys.executable, "-B", "-c", script, str(folder)],
                           env={**os.environ, "PYTHONPATH": module_root}, capture_output=True, timeout=10, check=False)
    assert ended.returncode == 7, ended.stderr
    assert not (folder / "approval.lock").exists()
    clock.now += timedelta(seconds=120)
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    assert restarted.jobs()[0]["status"] == "interrupted"
    assert restarted.cancel(identifier, True)["status"] == "interrupted"
    assert (folder / "input-1.bin").is_file() and recognizer.calls == 0


def test_released_inputs_stop_using_quota_without_removing_receipts_or_results(tmp_path, monkeypatch):
    from gaocaozuo import ocr_provider

    provider, _, recognizer, source, _, _, request = fixture(tmp_path)
    _, _, _, next_source, _, _, next_request = fixture(tmp_path / "next")
    monkeypatch.setattr(ocr_provider, "MAX_PENDING", 1)
    output = recognizer.source_export("fixture", "text", 0)
    monkeypatch.setattr(ocr_provider, "MAX_STORE_BYTES", len(output) + next_request["items"][0]["byteCount"])
    provider.receive(source)
    with pytest.raises(AppError, match="交接任务的上限"):
        provider.receive(next_source)
    assert provider.approve(request["requestID"], True)["status"] == "completed"
    assert provider.receive(next_source)["status"] == "pending"
    assert {job["status"] for job in provider.jobs()} == {"completed", "pending"}
    assert (provider.root / request["requestID"] / "outputs" / "OCR-1.txt").read_bytes() == output


@pytest.mark.parametrize("sender", [SOURCE, RESEARCH])
def test_exact_ticket_publishes_once_after_review_and_validates_existing_payload(tmp_path, sender):
    provider, clock, recognizer, source, slot, ticket, request = fixture(tmp_path, sender=sender)
    write_ticket(slot, ticket)
    identifier = request["requestID"]
    assert provider.receive(source)["autoReturn"] == {"targetBundleID": sender, "status": "ready"}
    assert provider.return_result(identifier)["status"] == "pending"
    assert recognizer.calls == 0 and not (slot / "result.gaoaction").exists()
    with pytest.raises(AppError, match="确认识别"):
        provider.approve(identifier, False)

    assert provider.approve(identifier, True)["autoReturn"]["status"] == "published"
    result = slot / "result.gaoaction"
    raw = (result / "manifest.json").read_bytes()
    manifest = json.loads(raw)
    assert manifest["inReplyTo"] == identifier and manifest["targetBundleID"] == sender
    assert manifest["sourceBundleID"] == TARGET and manifest["action"] == "ocr.files"
    assert manifest["provenance"]["requestManifestSHA256"] == ticket["requestManifestSHA256"]
    source = manifest["provenance"]["sources"][0]
    assert source["sourceSHA256"] == request["items"][0]["sha256"] and source["pages"][0]["pageNumber"] == 1
    original = (result / "payload" / "OCR-1.txt").read_bytes()
    assert digest(original) == manifest["items"][0]["sha256"]
    restarted = OcrProvider(provider.root.parent, clock=clock, session_factory=lambda: recognizer, return_root=slot.parent)
    assert restarted.return_result(identifier)["autoReturn"]["status"] == "published"
    assert (result / "manifest.json").read_bytes() == raw and recognizer.calls == 1

    (result / "payload" / "OCR-1.txt").write_bytes(b"untrusted replacement")
    assert restarted.return_result(identifier)["autoReturn"]["status"] == "unavailable"
    assert (result / "manifest.json").read_bytes() == raw
    assert (result / "payload" / "OCR-1.txt").read_bytes() == b"untrusted replacement"
    assert recognizer.calls == 1


@pytest.mark.parametrize(("key", "value"), [
    ("schemaVersion", True), ("requestID", "other"), ("action", "text.replace"),
    ("sourceBundleID", RESEARCH), ("targetBundleID", SOURCE), ("requestManifestSHA256", "0" * 64),
    ("expiresAt", "2026-11-27T12:03:00Z"), ("path", "C:/external"),
])
def test_ticket_fields_are_exact_and_retry_uses_retained_result(tmp_path, key, value):
    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path)
    write_ticket(slot, {**ticket, key: value})
    identifier = request["requestID"]
    assert provider.receive(source)["autoReturn"]["status"] == "unavailable"
    completed = provider.approve(identifier, True)
    assert completed["status"] == "completed" and completed["autoReturn"]["status"] == "unavailable"
    assert {path.name for path in slot.iterdir()} == {"request.json"}
    manual = provider.export_result(identifier, tmp_path / "manual", True)
    assert manual["status"] == "completed"
    write_ticket(slot, ticket)
    assert provider.return_result(identifier)["autoReturn"]["status"] == "published"
    assert recognizer.calls == 1


def test_ticket_expiry_after_ocr_preserves_manual_output(tmp_path):
    provider, clock, recognizer, source, slot, ticket, request = fixture(tmp_path)
    write_ticket(slot, ticket)
    approve = recognizer.recognize_paths

    def recognize(*args, **kwargs):
        doc = approve(*args, **kwargs)
        clock.now += timedelta(seconds=120)
        return doc

    recognizer.recognize_paths = recognize
    provider.receive(source)
    completed = provider.approve(request["requestID"], True)
    assert completed["status"] == "completed" and completed["autoReturn"]["status"] == "expired"
    assert not (slot / "result.gaoaction").exists()
    assert provider.export_result(request["requestID"], tmp_path / "manual", True)["status"] == "completed"


def test_ticket_expiry_while_staging_refuses_atomic_publish(tmp_path, monkeypatch):
    provider, clock, recognizer, source, slot, ticket, request = fixture(tmp_path)
    write_ticket(slot, ticket)
    write = provider._write_package

    def finish_staging(*args, **kwargs):
        write(*args, **kwargs)
        clock.now += timedelta(seconds=120)

    monkeypatch.setattr(provider, "_write_package", finish_staging)
    provider.receive(source)
    completed = provider.approve(request["requestID"], True)
    assert completed["status"] == "completed" and completed["autoReturn"]["status"] == "expired"
    assert {path.name for path in slot.iterdir()} == {"request.json"} and recognizer.calls == 1


def test_publish_never_overwrites_unrelated_existing_destination(tmp_path):
    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path)
    write_ticket(slot, ticket)
    destination = slot / "result.gaoaction"
    destination.mkdir()
    existing = destination / "manifest.json"
    existing.write_bytes(b"unrelated result")
    provider.receive(source)
    assert provider.approve(request["requestID"], True)["autoReturn"]["status"] == "unavailable"
    assert provider.return_result(request["requestID"])["autoReturn"]["status"] == "unavailable"
    assert existing.read_bytes() == b"unrelated result" and recognizer.calls == 1


def test_noncanonical_directory_spelling_is_not_an_alias_for_automatic_return(tmp_path):
    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path)
    uppercase = slot.with_name(slot.name.upper())
    write_ticket(uppercase, ticket)
    assert provider.receive(source)["autoReturn"]["status"] == "unavailable"
    assert provider.approve(request["requestID"], True)["autoReturn"]["status"] == "unavailable"
    assert {path.name for path in uppercase.iterdir()} == {"request.json"} and recognizer.calls == 1


def test_junction_in_fixed_path_never_receives_ocr_data(tmp_path):
    from _winapi import CreateJunction

    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path)
    outside = tmp_path / "outside"
    write_ticket(outside, ticket)
    slot.parent.mkdir(parents=True)
    try:
        CreateJunction(str(outside), str(slot))
    except PermissionError:
        pytest.skip("The Windows sandbox does not allow creation of test junctions.")
    identifier = request["requestID"]
    assert provider.receive(source)["autoReturn"]["status"] == "unavailable"
    assert provider.approve(identifier, True)["autoReturn"]["status"] == "unavailable"
    assert {path.name for path in outside.iterdir()} == {"request.json"} and recognizer.calls == 1


@pytest.mark.parametrize("changes", [{"sender": "com.example.old"}, {"uppercase": True}, {"failure": True}])
def test_legacy_or_failed_ocr_is_only_manually_exportable(tmp_path, changes):
    provider, _, recognizer, source, slot, ticket, request = fixture(tmp_path, **changes)
    write_ticket(slot, ticket)
    identifier = request["requestID"]
    provider.receive(source)
    completed = provider.approve(identifier, True)
    assert completed["autoReturn"]["status"] == "notEligible"
    assert not (slot / "result.gaoaction").exists()
    assert provider.export_result(identifier, tmp_path / "manual", True)["status"] == completed["status"]
    assert (provider.root / str(uuid.UUID(identifier)) / "input-1.bin").exists() is bool(changes.get("failure"))
    assert recognizer.calls == 1
