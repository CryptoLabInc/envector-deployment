"""Verify an enVector Standalone deployment with a fixed similarity-search sample."""

import argparse
import hashlib
import json
import os
from pathlib import Path

INDEX_NAME = "standalone_demo"
DESCRIPTION = "enVector Standalone sample v1"
DIMENSION = 512
LABELS = ["Water leak coverage", "Fire damage coverage", "Travel cancellation coverage"]
QUESTION = "A pipe leaked in my apartment. Am I covered?"
EXPECTED = LABELS[0]
TIMEOUT = 120.0


def env_flag(name, default):
    value = os.getenv(name)
    if value is None:
        return default
    if value.lower() in {"1", "true", "yes"}:
        return True
    if value.lower() in {"0", "false", "no"}:
        return False
    raise ValueError(f"{name} must be true or false")


def token_from_file(name):
    filename = os.getenv(name)
    if not filename:
        return None
    token = Path(filename).expanduser().read_text(encoding="utf-8").strip()
    if not token:
        raise ValueError(f"{name} points to an empty token file")
    return token


def has_key_bundle(key_path, key_id):
    bundle = key_path / key_id
    required = ("EncKey.clke", "EvalKey.clke", "SecKey.clke", "MetadataKey.clke")
    return all((bundle / name).is_file() for name in required)


def is_loopback(address):
    host = address.rsplit(":", 1)[0].strip("[]").lower()
    return host in {"127.0.0.1", "::1", "localhost"}


def sample_vectors():
    vectors = [[0.0] * DIMENSION for _ in LABELS]
    for axis, vector in enumerate(vectors):
        vector[axis] = 1.0
    query = [0.8, 0.6] + [0.0] * (DIMENSION - 2)
    return vectors, query


def index_summary(client):
    from pyenvector import NotFoundError

    try:
        return client.get_index_summary(INDEX_NAME)
    except NotFoundError:
        return None


def seed_index(client, key_id):
    import pyenvector as ev

    summary = index_summary(client)
    if summary is None:
        index = client.create_index(INDEX_NAME, DIMENSION, description=DESCRIPTION)
        count = 0
    else:
        if (
            summary["description"] != DESCRIPTION
            or summary["key_id"] != key_id
            or summary["dim"] != DIMENSION
            or summary["index_encryption"] != "cipher"
            or summary["query_encryption"] != "plain"
            or summary["metadata_encryption"] is not True
        ):
            raise RuntimeError(f"{INDEX_NAME} exists with different settings; use a separate evaluation deployment")
        index = ev.Index(INDEX_NAME)
        count = summary["row_count"]

    if count == len(LABELS):
        client.load_index(INDEX_NAME)
    elif count == 0:
        vectors, _ = sample_vectors()
        request_ids = []
        item_ids = index.insert(
            vectors, metadata=LABELS, request_ids=request_ids, await_completion=True, timeout_s=TIMEOUT
        )
        if len(item_ids) != len(LABELS) or not request_ids:
            raise RuntimeError("The server did not confirm insertion of all sample rows")
        for request_id in request_ids:
            client.indexer.wait_for_insert_searchable(INDEX_NAME, request_id, timeout_s=TIMEOUT)
    else:
        raise RuntimeError(f"{INDEX_NAME} has an unexpected row count ({count}); inspect the sample index before retrying")


def search_index():
    from pyenvector import Index

    index = Index(INDEX_NAME)
    _, query = sample_vectors()
    results = index.search(query, top_k=3, output_fields=["metadata"])
    hit = results[0][0] if results and results[0] else None
    if not hit or hit["metadata"] != EXPECTED:
        actual = hit["metadata"] if hit else "no results"
        raise RuntimeError(f"Expected {EXPECTED!r}, received {actual!r}")
    return {
        "query": QUESTION,
        "match": hit["metadata"],
        "score": float(hit["score"]),
        "index_vectors": "ciphertext",
        "query_vector": "plaintext",
    }


def verify_status(address, secure, token=None):
    import grpc
    from pyenvector.proto_gen.v2.common.type_pb2 import ReturnCode
    from pyenvector.proto_gen.v2.endpoint.endpoint_api_pb2_grpc import EndpointServiceStub
    from pyenvector.proto_gen.v2.endpoint.endpoint_message_pb2 import GetIndexSummaryRequest

    channel = (
        grpc.secure_channel(address, grpc.ssl_channel_credentials())
        if secure
        else grpc.insecure_channel(address)
    )
    with channel:
        stub = EndpointServiceStub(channel)
        operation = "PersistBatch" if token else "GetIndexSummary"
        expected = grpc.StatusCode.PERMISSION_DENIED if token else grpc.StatusCode.UNAUTHENTICATED
        try:
            if token:
                no_rows = iter(())
                response = stub.PersistBatch(no_rows, metadata=(("authorization", f"Bearer {token}"),), timeout=10)
            else:
                response = stub.GetIndexSummary(GetIndexSummaryRequest(index_name=INDEX_NAME), timeout=10)
        except grpc.RpcError as exc:
            if exc.code() == expected:
                return {"operation": operation, "grpc_status": exc.code().name}
            raise RuntimeError(f"{operation}: expected {expected.name}, received {exc.code().name}") from None
        # Standalone can report a denial in the response header even when gRPC succeeds.
        expected_code = ReturnCode.PermissionDenied if token else ReturnCode.AuthenticationError
        code = response.header.return_code
        if code != expected_code:
            raise RuntimeError(f"{operation}: expected {expected.name}, received gRPC OK with return_code={code}")
        return {"operation": operation, "return_code": ReturnCode.Name(code)}


def run(command):
    os.environ.setdefault("EVI_ALLOW_PAGEABLE_SECRET_KEY", "1")
    address = os.getenv("ENVECTOR_ADDRESS", "127.0.0.1:50050")
    secure = env_flag("ENVECTOR_TLS", False)
    if not secure and not is_loopback(address):
        raise ValueError("Use ENVECTOR_TLS=true for a non-loopback enVector address")
    if command == "verify-unauthenticated":
        return verify_status(address, secure)

    from pyenvector.client.client import EnvectorClient

    token = token_from_file("ENVECTOR_ACCESS_TOKEN_FILE")
    kms_address = os.getenv("ENVECTOR_KMS_ADDRESS") or None
    kms_secure = True
    kms_token = None
    key_id = os.getenv("ENVECTOR_DEMO_KEY_ID", "standalone_demo_key")
    writes = command in {"local", "seed"}
    key_path = None
    team = command not in {"local", "verify-persisted"}
    if team and not token:
        raise ValueError("Team commands require ENVECTOR_ACCESS_TOKEN_FILE")
    if kms_address:
        kms_secure = env_flag("ENVECTOR_KMS_TLS", True)
        if not kms_secure and not is_loopback(kms_address):
            raise ValueError("Environment requires KMS TLS for a non-loopback address")
        kms_token = token_from_file("ENVECTOR_KMS_ACCESS_TOKEN_FILE")
    elif team:
        path = os.getenv("ENVECTOR_KEY_PATH")
        key_path = Path(path).expanduser() if path else None
        if key_path is None or not key_path.is_dir():
            raise ValueError("Set ENVECTOR_KEY_PATH to an existing directory for the shared Team keys")
        if not writes and not has_key_bundle(key_path, key_id):
            raise ValueError(f"Set ENVECTOR_KEY_PATH to the directory containing the key bundle for {key_id!r}")
    else:
        if not is_loopback(address):
            raise ValueError("Use a loopback address for the local sample key")
        key_path = Path(os.getenv("ENVECTOR_DEMO_KEY_PATH", ".envector-demo-keys")).expanduser()
        key_path.mkdir(mode=0o700, parents=True, exist_ok=True)

    check_registration = command == "seed" and not kms_address and not has_key_bundle(key_path, key_id)
    client = EnvectorClient().init(
        address=address,
        access_token=token,
        secure=secure,
        key_path=str(key_path) if key_path is not None else None,
        key_id=key_id,
        preset="ip3",
        eval_mode="mms32",
        index_encryption="cipher",
        query_encryption="plain",
        metadata_encryption=True,
        auto_key_setup=writes and not check_registration,
        kms_address=kms_address,
        kms_secure=kms_secure,
        kms_ca_cert=os.getenv("ENVECTOR_KMS_CA_FILE"),
        kms_access_token=kms_token,
    )
    try:
        expected_version = os.getenv("ENVECTOR_EXPECTED_VERSION")
        if expected_version:
            version = client.indexer.get_server_version()
            if version != expected_version:
                raise RuntimeError(f"Expected server version {expected_version!r}, received {version!r}")
        if writes:
            if check_registration:
                if key_id not in client.get_key_list():
                    client.generate_and_register_key()
                if not has_key_bundle(key_path, key_id):
                    raise ValueError(
                        f"Key {key_id!r} is already registered; copy the original bundle into ENVECTOR_KEY_PATH/{key_id}"
                    )
            if not kms_address:
                server_hash = client.get_key_info(key_id).get("sha256sum")
                if not server_hash:
                    raise ValueError(f"The server has no SHA-256 for key {key_id!r}; it cannot confirm {key_path / key_id}")
                if server_hash != hashlib.sha256(client.index_config.eval_key).hexdigest():
                    raise ValueError(
                        f"Key {key_id!r} on the server differs from {key_path / key_id}; copy the original bundle there"
                    )
            if check_registration:
                client.load_key()
            seed_index(client, key_id)
        elif command == "verify-persisted":
            summary = index_summary(client)
            if summary is None or summary["row_count"] != len(LABELS):
                count = summary["row_count"] if summary is not None else "missing"
                raise RuntimeError(f"Expected {len(LABELS)} persisted rows in {INDEX_NAME}; found {count}")
            client.load_index(INDEX_NAME)
        else:
            summary = index_summary(client)
            if summary is None:
                raise RuntimeError(f"Index {INDEX_NAME!r} is missing; run seed first")
            if summary["key_id"] != key_id:
                raise RuntimeError(f"Set ENVECTOR_DEMO_KEY_ID to {summary['key_id']!r} to match {INDEX_NAME}")
        result = search_index()
        if command == "verify-readonly":
            result["write_check"] = verify_status(address, secure, token)
        return result
    finally:
        client.disconnect()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command", choices=["local", "seed", "search", "verify-persisted", "verify-readonly", "verify-unauthenticated"]
    )
    args = parser.parse_args()
    from pyenvector import EnvectorError

    try:
        print(json.dumps(run(args.command), ensure_ascii=False))
    except (OSError, RuntimeError, ValueError, EnvectorError) as exc:
        parser.exit(1, f"Deployment verification failed: {exc}\n")


if __name__ == "__main__":
    main()
