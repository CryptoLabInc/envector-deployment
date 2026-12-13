# metadatadb 스키마 마이그레이션

스키마 마이그레이션을 도입한 릴리스부터 metadatadb의 공통 테이블은 서비스 이미지에 들어 있는 SQL 마이그레이션 파일로 정의하고, 적용한 버전을 DB의 `schema_migrations`에 남긴다. backend와 orchestrator는 DB의 버전이 자기 이미지의 마지막 파일과 같을 때만 기동한다.

> For 1.6.5, use a fresh database and bucket even if an older database reports version 000001. Keep automatic migration enabled on GCP Marketplace. Disable it in self-managed Helm only after a Job or DBA has applied the schema.

## 적용 방법

배포할 릴리스의 backend 이미지로 `migrate` 명령을 서비스보다 먼저 한 번 돌린다. 이미지에 들어 있는 파일을 적용하고 끝나므로, 적용한 스키마와 서비스 버전이 어긋나지 않는다.

```bash
/envector-backend migrate
```

- 연결은 서비스와 같은 환경변수(`ENVECTOR_DB_URL` 등)로 하고, 적용할 스키마는 `ENVECTOR_DB_SCHEMA`다.
- 적용했거나 이미 최신이면 종료 코드 0, 실패하면 1이다.
- 여러 곳에서 함께 돌려도 한 곳만 적용한다. 잠금이 세션 잠금이므로 커넥션 풀러를 거치지 않는 직접 연결로 돌린다.

변경 관리 절차 때문에 도구를 돌릴 수 없어 DBA가 `psql`로 적용해야 하면, 마이그레이션 파일과 버전 기록 스크립트를 릴리스 산출물로 받는다. 이 산출물은 이후 릴리스에서 제공하며, 그 전에 필요하면 CryptoLab에 요청한다.

## 이전 릴리스의 DB

스키마 마이그레이션 전 릴리스(PoC)로 만든 DB는 업그레이드하지 않고 새로 만든다. 그런 DB에서는 `migrate`가 `database has the tables but no schema version`으로 실패한다. [`legacy/`](legacy/)는 그 전 릴리스끼리 올리던 스크립트다.
