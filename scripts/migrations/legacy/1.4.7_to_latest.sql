-- Do not use for releases with the metadatadb-migrate schema migration step:
-- that step refuses a database without schema_migrations, so recreate PoC
-- databases.
--
-- 1.4.7_to_latest.sql — additive global delta beyond 1.4.7-alpha.
--
-- Target: instances that already reached the prior latest (1.4.7-alpha) and no longer
--       re-run the 1.4.5-1.4.6 / 1.4.0-1.4.4 scripts. Beyond the created_shard_list
--       delta + Step 6 (shard_id, row_idx) index those two scripts added in PART A, it
--       also carries the index_operations.orphaned_blob_paths column +
--       (operation_type, state) index that update added, and the shards.row_add_count
--       column single-insert immediate search added.
--
-- created_shard_list: 머지 destination shardID들의 JSON []string. shaper blob
-- 쓰기 BEFORE에 기록되는 intent-first 앵커로, 크래시 후 살아남은 비-빈 값은
-- pending shards 행이 끝내 INSERT되지 못한 고아 blob을 가리킨다(기동 reclaim
-- 스윕이 회수). '' = dispatch 진행 중 아님.
--
-- 멱등: ADD COLUMN IF NOT EXISTS / CREATE INDEX ... IF NOT EXISTS. 재실행해도 no-op.
-- 신규 install은 initSchema의 CreateTable(&TaskQueue{}) / createShardMapTable이
-- 모델·코드에서 자동 생성하므로 본 스크립트가 필요 없다.
-- orphaned_blob_paths: JSON []string of blobs the update swap TX orphaned, written
-- atomically with the commit. A non-empty value = a committed swap's post-commit
-- reclaim is incomplete (sweepOrphanedUpdateBlobs clears it after reclaim). '' = none.
--
-- shards.row_add_count: single-row unzip+append count. Caps the append
-- path at the EVI accumulator's RLWE degree (1024), and > 0 marks the shard as an
-- appended raw shard that merge cutover treats as an overlap buffer. Merge-grown
-- shards keep the 0 default, so no backfill.
BEGIN;
ALTER TABLE task_queue ADD COLUMN IF NOT EXISTS created_shard_list text DEFAULT '';
-- operation_type: mutation that spawned the merge task (INSERT/DELETE/UPDATE).
-- Nullable; NULL rows fall back to the TargetShardID heuristic on recovery.
ALTER TABLE task_queue ADD COLUMN IF NOT EXISTS operation_type text;
ALTER TABLE index_operations ADD COLUMN IF NOT EXISTS orphaned_blob_paths text DEFAULT '';
ALTER TABLE shards ADD COLUMN IF NOT EXISTS row_add_count bigint NOT NULL DEFAULT 0;
ALTER TABLE shards ADD COLUMN IF NOT EXISTS is_frozen boolean NOT NULL DEFAULT false;
-- Backfill: the old freeze mechanism set row_add_count = MaxRowAddCount
-- (ceiling 1024). Without this, previously frozen shards would pass the
-- new is_frozen=false filter and re-enter the append target pool.
UPDATE shards SET is_frozen = true
 WHERE is_raw = true AND row_add_count >= 1024 AND is_frozen = false;

CREATE TABLE IF NOT EXISTS centroid_orders (
    index_id   BIGINT      PRIMARY KEY,
    slot_order BYTEA       NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    CONSTRAINT fk_centroid_orders_index
        FOREIGN KEY (index_id) REFERENCES indexes (index_id)
        ON UPDATE CASCADE ON DELETE CASCADE
);

-- Retrieval mode and labels of an index (hybrid retrieval). An existing index
-- is a vector index without labels, which the defaults give it.
ALTER TABLE indexes ADD COLUMN IF NOT EXISTS retrieval_mode VARCHAR(10) NOT NULL DEFAULT 'vector';
ALTER TABLE indexes ADD COLUMN IF NOT EXISTS tokenizer_label VARCHAR(256) NOT NULL DEFAULT '';
ALTER TABLE indexes ADD COLUMN IF NOT EXISTS embedding_label VARCHAR(256) NOT NULL DEFAULT '';
-- BM25 statistics of a hybrid index (hybrid design §4.4). A vector index and
-- every existing index keep 0.
ALTER TABLE indexes ADD COLUMN IF NOT EXISTS fts_n_live BIGINT NOT NULL DEFAULT 0;
ALTER TABLE indexes ADD COLUMN IF NOT EXISTS fts_sum_doc_len BIGINT NOT NULL DEFAULT 0;

-- rekey_checkpoints: the objects an index rekey sent to shaper (replica, before
-- sending) and has rewritten in place onto the new key (done), so a rekey
-- re-issued after a restart skips the done ones and resends the rest to the
-- same replica. Rows go with the commit.
CREATE TABLE IF NOT EXISTS rekey_checkpoints (
    request_id text        NOT NULL,
    object_key text        NOT NULL,
    replica    text        NOT NULL DEFAULT '',
    done       boolean     NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL,
    PRIMARY KEY (request_id, object_key)
);

-- rekey_run: the key rekey in progress, at most one (slot is always 1), from its
-- start until its old key retires. Until it ends, a rekey of any other key pair
-- is refused, so A→B finishes before B→C starts.
CREATE TABLE IF NOT EXISTS rekey_run (
    slot       integer     NOT NULL PRIMARY KEY,
    old_key_id text        NOT NULL,
    new_key_id text        NOT NULL,
    request_id text        NOT NULL,
    skip_fhe       boolean DEFAULT false NOT NULL,
    rekey_metadata boolean DEFAULT false NOT NULL,
    created_at timestamptz NOT NULL
);
-- A rekey_run made by an earlier script lacks the rekey choices.
ALTER TABLE rekey_run ADD COLUMN IF NOT EXISTS skip_fhe boolean DEFAULT false NOT NULL;
ALTER TABLE rekey_run ADD COLUMN IF NOT EXISTS rekey_metadata boolean DEFAULT false NOT NULL;
COMMIT;

-- Step 6: full (shard_id, row_idx) index on every existing item_shard_map (search
-- hot-path resolution; see 1.4.0-1.4.6 Step 6). CONCURRENTLY → runs OUTSIDE the tx
-- above, idempotent via IF NOT EXISTS. INVALID-index recovery: see runbook §1-1.
SELECT format(
    'CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_%s_shard_row ON %I (shard_id, row_idx)',
    tablename, tablename)
FROM pg_tables
WHERE schemaname = 'public' AND tablename LIKE '%\_item\_shard\_map'
\gexec

-- (operation_type, state) composite index on index_operations: the update
-- reconciliation/backstop sweeps scan by this pair. Name matches the GORM tag so
-- fresh-install (initSchema) and upgrade converge. CONCURRENTLY → outside a tx.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_index_operations_type_state
    ON index_operations (operation_type, state);
