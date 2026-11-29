import io
from pathlib import Path
from threading import get_ident

import pytest
from botocore.exceptions import ClientError

from app.storage import LocalStorage, S3Storage

@pytest.mark.asyncio
async def test_local_storage_reads_original_after_reopening(tmp_path):
    original = b"Pump P-205B maintenance record"
    uri = await LocalStorage(str(tmp_path)).store("document-id", "..", original)
    assert Path(uri.removeprefix("local://")) == tmp_path / "document-id" / "uploaded-document"
    assert await LocalStorage(str(tmp_path)).read(uri) == original


def test_duplicate_insert_race_returns_existing_document(client, tmp_path, monkeypatch):
    payload = b"Pump P-205B failed from bearing wear and needs replacement."
    original = client.post("/api/documents/upload", files={"file": ("original.txt", payload, "text/plain")}).json()
    repository = client.app.state.repository
    real_lookup = repository.find_duplicate
    lookups = 0

    async def delayed_lookup(content_hash):
        nonlocal lookups
        lookups += 1
        return None if lookups == 1 else await real_lookup(content_hash)

    monkeypatch.setattr(repository, "find_duplicate", delayed_lookup)
    duplicate = client.post("/api/documents/upload", files={"file": ("redundant.txt", payload, "text/plain")})
    assert duplicate.status_code == 200, duplicate.text
    assert duplicate.json()["status"] == "duplicate"
    assert duplicate.json()["duplicate_of"] == original["id"]
    assert [path.name for path in (tmp_path / "storage").rglob("*.txt")] == ["original.txt"]


@pytest.mark.asyncio
async def test_s3_calls_are_off_loop_and_missing_objects_are_distinct(monkeypatch):
    caller_thread = get_ident()
    stream = io.BytesIO(b"original document")

    class S3Fixture:
        def put_object(self, *, Bucket, Key, Body):
            assert get_ident() != caller_thread
            assert (Bucket, Key, Body) == ("mantra-test", "documents/id/sample.txt", b"original document")

        def get_object(self, *, Bucket, Key):
            assert get_ident() != caller_thread
            if Key == "missing":
                raise ClientError({"Error": {"Code": "NoSuchKey"}}, "GetObject")
            if Key == "denied":
                raise ClientError({"Error": {"Code": "AccessDenied"}}, "GetObject")
            return {"Body": stream}

    monkeypatch.setattr("boto3.client", lambda service: S3Fixture())
    storage = S3Storage("mantra-test", "documents")
    uri = await storage.store("id", "sample.txt", b"original document")
    assert await storage.read(uri) == b"original document"
    assert stream.closed
    with pytest.raises(FileNotFoundError):
        await storage.read("s3://mantra-test/missing")
    with pytest.raises(ClientError):
        await storage.read("s3://mantra-test/denied")
