# 작업 흐름

[English](../en/workflows.md) · [README](../../README.ko.md) · [시작하기](getting-started.md) · [설정](configuration.md) · [문제 해결](troubleshooting.md)

초기화를 마친 뒤 사용하는 작업 흐름입니다. 예시는 프로젝트 루트의 `ctx.sh`와 `source: sample-context/AGENT_RULES.md`를 기준으로 합니다. `scripts/`에 설치했다면 `bash scripts/ctx.sh`를 사용하고, `source`를 바꿨다면 아래 컨텍스트 경로를 해당 파일의 상위 디렉터리로 바꾸세요.

## 인수인계 문서 진단하기

초기화된 프로젝트에서 인계 전에 실행합니다.

```bash
bash ctx.sh doctor
bash ctx.sh doctor --json
bash ctx.sh doctor --help
```

진단의 범위는 `scope: handoff`, `sourceScope: plan`입니다. `MASTER_PLAN.md`의 제약 조건/Constraints, 현재 상태/Current State, 다음 행동/Next Actions, 검증/Verification, 미검증/Unverified H2를 기존 인수인계 파서로 검사합니다. JSON은 `schemaVersion: 1`, `snapshotId`, `collectedAt`, `sections`, `warnings`, `grantsAuthority: false`를 제공합니다.

| 결과 | 조치 |
| --- | --- |
| `missing` | 안내된 H2를 확인하고 실제 내용을 적습니다. 빈 본문·주석 안내만 있으면 미기록입니다. 검증하지 않았다면 그 사실을 명시합니다. |
| `ambiguous` | 제목·목록·코드·주석 경계를 확인합니다. 들여쓰기 없는 지원 H2를 사용합니다. |
| `headingCount > 1` | 빈 본문·주석만 있는 제목도 포함해 반복 구역을 검토합니다. 진단기는 합치거나 삭제하지 않습니다. `blockCount`는 실제 본문 블록 수입니다. |
| 최상위 `documented` | 다섯 필수 구역의 본문이 기재되고 구조 경고가 없습니다. 문서 내용의 정확성·최신성·테스트 성공·작업 승인 판정은 아닙니다. |
| 최상위 `needs_attention` | 누락 또는 구조 경고가 있습니다. 각 `nextAction`과 경고를 확인합니다. |

출처는 실제 본문이 있는 경우 첫 블록의 파일 해시·행 범위만 제공합니다. 누락/모호 항목에는 출처를 만들지 않습니다. 전체 본문과 반복 블록은 원문 또는 `handoff --json`에서 확인하세요. 일반 자리표시자나 자연어의 진위를 자동 판별하지 않습니다.

기존 계획은 필요한 H2를 사람이 추가·정리하세요. 기존 내용·결정·제약을 보존하고, 규칙상 구조 변경 승인이 필요하면 확인합니다. `init`/`sync`를 실행해도 기존 계획이 새 템플릿으로 업그레이드되지는 않습니다.

진단 완료는 누락이 있어도 종료 0이며 자동화에서는 JSON `status`를 읽습니다. 설정과 `MASTER_PLAN.md`를 합계 20 MiB 한도에서 읽습니다. 잘못된 인자, 계획·설정 손상, 안전하지 않은 경로, 미완료 archive는 종료 1과 stderr로 보고합니다. Archive는 여러 파일을 옮기는 동안 계획 파일도 수정할 수 있습니다.

로그 읽기와 쓰기 잠금을 건너뜁니다. 파일을 생성하거나 수정하지 않으며 브라우저·모델을 호출하지 않습니다. [계획 기록](#record-plan-head)이 있을 때만 읽기 전용 Git 조회로 그 이후 추가된 커밋을 알려 줍니다. 설정과 Python이 없는 환경에서도 `doctor --help`는 동작합니다.

<a id="record-plan-head"></a>
## 계획을 기록한 시점의 Git HEAD 남기기

`MASTER_PLAN.md`를 편집한 뒤 `Last Updated`를 직접 작성하고 그때 사용한 체크아웃의 HEAD를 남기세요. 계획을 프로젝트 Git 이력에 포함한다면 해당 커밋을 만든 뒤 기록하세요.

```bash
bash ctx.sh plan record
bash ctx.sh handoff --limit 0 --json
```

`plan record`는 일반 계획 파일과 커밋이 있는 Git 체크아웃을 사용합니다. 컨텍스트 디렉터리의 `plan-record.json`에 전체 HEAD, UTC 기록 시각, 계획의 SHA-256을 저장합니다. 비공개 컨텍스트와 함께 로컬에 두세요. 이 메타데이터를 프로젝트 Git에 커밋하면 HEAD가 이동해 다음 비교에서 차이가 표시됩니다.

Markdown, JSON, HTML 인수인계에서 현재 `git.head`와 기록 당시 `git.planRecord.recordedHead`를 비교할 수 있습니다. `headComparison`은 `same`(동일), `different`(변경), `unavailable`(비교 불가), `format_mismatch`(해시 형식 다름)를 표시합니다. `planStatus`는 계획 파일의 내용이 기록과 `match`(일치), `changed`(변경), `missing`(파일 없음)인지 따로 표시합니다. 커밋 ID와 파일 내용의 비교이므로 실제 작업 상태는 계획의 검증 항목과 현재 체크아웃에서 확인하세요. 기록은 서명되지 않은 로컬 메타데이터입니다.

두 커밋이 다르면 `handoff`, `doctor`, HTML 인수인계의 맨 위에 안내가 나오고 `plan_outdated` 경고가 추가됩니다. `planRecord.commitsAhead`는 현재 체크아웃에만 있는 커밋 수, `commitsBehind`는 기록한 쪽에만 있는 커밋 수입니다. rebase 등으로 기록한 커밋을 찾을 수 없으면 둘 다 `null`입니다. 안내는 새 커밋이 쌓인 경우, 이전 커밋을 보고 있는 경우, 이력이 갈라진 경우를 구분합니다. `status`는 바뀌지 않습니다. `complete`와 `documented`는 섹션이 채워졌는지를 뜻합니다. 계획을 확인한 뒤 `plan record`를 다시 실행하면 경고가 사라집니다. 계획 기록이 없으면 이 경고도 나오지 않습니다.

`plan-record.json`이 없거나 손상됐으면 `missing` 또는 `invalid`로 표시하고 계획 섹션은 계속 제공합니다. 기록 파일의 해시는 문서 스냅샷 ID와 별도로 표시합니다. 미완료 archive 작업 때문에 기록이 중단되면 [archive 복구 안내](troubleshooting.md)에 따라 해결한 뒤 재시도하세요.

## 작업 세션 시작하기

“검토만 수행”, “이 파일만 수정”처럼 구체적인 작업과 허용 범위를 에이전트에 전달합니다. 작업에 필요한 방식으로 컨텍스트를 조회하세요.

- **이전 작업을 이어갈 때** `bash ctx.sh handoff --limit 0`으로 기록된 제약, 상태, 다음 행동, 검증 내역을 확인합니다. 인수인계가 불완전하거나 조회에 실패하면 `sample-context/MASTER_PLAN.md`의 관련 섹션을 읽습니다. 기록된 상태가 다음 행동에 영향을 주면 현재 체크아웃에서 확인합니다.
- **이전 결정이나 변경 내역을 찾을 때** `bash ctx.sh search --query "timeout cache"`로 검색하고 결과가 가리키는 원문을 읽습니다.
- **독립적인 새 작업을 시작할 때** 사용자 요청과 작업에 필요한 프로젝트 파일을 기준으로 진행합니다.

설치나 규칙 링크를 확인할 때는 `bash ctx.sh status`를 사용합니다.

## 허가된 변경 수행 후 작업 단위 마무리하기

허가된 작업 안에서 상태, 다음 행동, 검증 내역이 바뀌면 `MASTER_PLAN.md`의 해당 섹션을 갱신합니다. 결정, 범위, 우선순위, 계획 구조, 백로그를 변경할 때는 이미 허가받은 범위인지 확인하고, 필요하면 사용자에게 먼저 묻습니다. 기존 ADR과 충돌하면 결정을 변경하기 전에 사용자와 충돌을 해결합니다.

다음 세션에서 작업 결과를 알아야 하는 경우 아래 절차로 기록합니다.

1. 실제 diff를 검토하고 관련 검증을 실행합니다. 구현, 검증, 커밋, 병합 여부를 구분해서 설명합니다.
2. 허가된 컨텍스트 변경을 반영합니다.
3. 실제 변경, 검증 결과, 남은 문제, 관련 파일을 정확하게 기록합니다.

   ```bash
   bash ctx.sh log \
     --summary "설정 안내 수정; 링크 검증 통과; 남은 문제 없음" \
     --files "README.md,docs/en/getting-started.md" \
     --type docs
   bash ctx.sh timeline --limit 1 --json
   ```

4. `log`가 성공 종료했는지 확인하고, 다시 읽은 결과에 **자신의** 요약·파일·유형이 있는지 확인합니다. 다른 작성자가 더 최신 행을 추가했다면 조회 범위를 늘려 자신의 기록을 찾습니다.

   ```bash
   bash ctx.sh timeline --limit 20 --json
   ```

`timeline.jsonl` 파일이나 관계없는 행이 존재하는 것만으로는 이 작업의 기록 성공을 검증할 수 없습니다. 기록 또는 다시 읽기가 실패하면 실패·미검증 상태로 보고합니다. 행 저장 이후 다른 단계에서 실패할 수 있으므로 재시도 전에 기존 기록을 찾으세요. CLI를 우회하려고 JSONL을 직접 수정하지 않습니다. [저장 및 기록 오류 해결](troubleshooting.md)을 참고하세요.

읽기 전용 검토에는 컨텍스트 수정이나 작업 로그가 필요하지 않습니다. 사용자가 지정한 기록 금지와 수정 허용 파일 범위를 따릅니다.

### log 옵션

`record`는 `log`의 별칭입니다.

| 옵션 | 의미 |
| --- | --- |
| `--summary`, `-s` | 필수 작업 설명이며 비어 있으면 안 됩니다. 공백을 포함한 문장은 따옴표로 감쌉니다. |
| `--title`, `-t` | 선택 제목. 기본값은 요약 첫 줄의 최대 80자입니다. |
| `--files`, `-f` | `src/app.kt,README.md`처럼 쉼표로 구분한 경로. 작업과 실제로 관련된 파일을 지정합니다. |
| `--commit`, `-c` | 명시적인 커밋 참조. 기록한 작업을 정확하게 나타내는 경우에만 지정합니다. |
| `--type` | 분류 이름. 기본값은 `work`이며 `docs`, `release` 등을 사용할 수 있습니다. |

`--commit`이 없으면 Git이 변경을 감지할 때 `uncommitted`를 기록하고, 그렇지 않으면 가능한 경우 현재 짧은 커밋 해시를 사용합니다. `--files`가 없으면 해당 커밋이나 작업 트리에서 경로를 추출합니다. 이는 메타데이터 기본값이므로 관련 경로를 명시하면 기록을 더 정확하게 남길 수 있습니다. 로그 기록은 프로젝트 커밋을 만들지 않습니다.

자동 추출한 경로는 Git 표시용 이스케이프 대신 유니코드, 공백, 줄바꿈, 따옴표, 역슬래시를 그대로 보존합니다. 작업 트리의 rename·copy는 대상 경로를 기록합니다. `status.showUntrackedFiles` 기본 설정이 미추적 파일을 숨겨도 미추적 디렉터리를 개별 파일 경로로 펼치며, 실행 중 사용하는 잠금 파일은 제외합니다. Git 상태나 커밋 파일 조회가 실패하면 행을 추가하기 전에 로그 기록을 중단합니다. Git 저장소 밖에서도 작업 로그는 기록할 수 있습니다.

`--files`를 명시해도 커밋 참조는 기록 전에 확인하며, 잘못된 참조는 행을 추가하지 않고 실패합니다. 변경 없는 프로젝트나 명시한 커밋의 파일명은 확인된 전체 해시에서 읽으므로, 동시에 HEAD가 이동해도 다른 커밋의 파일 목록이 섞이지 않습니다. 최초 커밋이 아직 없는 저장소는 계속 `uncommitted`로 기록합니다.

## 최근 작업 찾기와 Git 이력 가져오기

```bash
bash ctx.sh timeline
bash ctx.sh timeline --limit 5 --json
bash ctx.sh timeline --commit abc123 --limit 20
```

`timeline`은 활성 `work-log/timeline.jsonl`에서 마지막에 저장된 행부터 읽습니다. 월별 보관 파일은 검색하지 않습니다.

| 옵션 | 의미 |
| --- | --- |
| `--limit`, `-n` | 표시할 행 수. 기본값 `20`. 양의 정수를 사용합니다. |
| `--commit`, `-c` | `commit` 또는 `fullCommit`의 접두사로 필터링합니다. |
| `--json` | 선택된 행을 JSON 배열로 출력합니다. 로그 파일이 없으면 대신 안내 메시지를 출력합니다. |

기존 프로젝트의 Git 이력을 활성 로그에 가져오려면 다음을 실행합니다.

```bash
bash ctx.sh backfill --limit 30
bash ctx.sh timeline --limit 5 --json
```

`timeline`은 손상·비객체 JSONL을 실제 행 번호와 stderr 오류로 알립니다. JSON 출력은 원래 필드 값을 보존합니다. 텍스트에서는 비문자열 값을 JSON 표기로 표시하고 커밋 필터는 문자열 필드만 비교합니다.

`backfill`은 Git의 커밋 메시지, 날짜, 파일명을 가져옵니다. 커밋하지 않은 작업이나 Git에 남기지 않은 검증 결과는 복원하지 못합니다.

파일 경로와 커밋 필드는 NUL 구분자로 읽으므로 특수 파일명이나 `__CTX_FILES__`·`__CTX_COMMIT_START__` 같은 메시지 내용이 레코드를 나누거나 잘라내지 않습니다. 빈 커밋은 빈 파일 목록을 유지합니다. 수집한 파일 목록에서 컨텍스트 경로를 제외하며 컨텍스트 전용 커밋도 빈 파일 목록으로 보존합니다.

| 옵션 | 의미 |
| --- | --- |
| `--limit`, `-n` | 확인할 최근 Git 커밋 수. 기본값 `30`. |
| `--all` | 제한 대신 전체 Git 이력을 확인합니다. 사용 전에 가져올 양을 고려합니다. |
| `--type` | 가져온 기록에 적용할 분류. 기본값 `work`. |

Git 커밋이 없으면 가져올 내용이 없다고 안내합니다. 활성 로그 또는 legacy 보관함을 포함한 모든 `archive/timeline-*.jsonl`의 `commit`·`fullCommit`에 기록된 커밋은 건너뜁니다. legacy 해시만 있는 참조는 Git 한 번의 배치 조회로 확인하므로 `core.abbrev`가 바뀌어도 재수입하지 않습니다. 참조가 모호하면 중단하므로 레코드를 보존하고 전체 커밋 ID를 확인한 뒤 재시도하세요. 보관 후 backfill을 반복해도 해당 커밋은 보관함에 남습니다. 보관 JSONL이 잘못되었으면 활성 로그를 다시 쓰기 전에 중단합니다. 기존 작업 단위 레코드와 보관된 반복 레코드는 보존합니다. 도입 상황에 맞는 제한을 선택하고 결과를 확인하세요.

## 오프라인 컨텍스트 스냅샷 열람하기

초기화 후 서버, 패키지 설치, 네트워크 연결 없이 HTML 한 파일을 생성합니다.

```bash
bash ctx.sh view
bash ctx.sh view --open
bash ctx.sh view --output reports/context-view.html
bash ctx.sh view --help
```

기본 출력은 `<context>/generated/view.html`입니다. `--open`은 저장 후 Python의 기본 브라우저 실행기를 사용하며, 생략하면 출력 경로만 안내합니다. `--output`은 프로젝트 루트 기준이며 프로젝트 내부 절대 경로도 허용하고 `.html` 확장자가 필요합니다. 실제 목적지가 프로젝트 안에 있어야 합니다. `scripts/` 설치에서는 `bash scripts/ctx.sh view --open`을 사용합니다.

첫 화면은 계획의 `Current State` / `현재 상태`, `Next Actions` / `다음 행동` 구역, 최근 작업, 생성 시점 Git 정보를 보여 줍니다. 없는 섹션은 임의 요약 없이 누락을 표시합니다. 출처 라벨로 문서 기재, 기록 당시 로그, Git 조회를 구분합니다. 이 checkout에서 커밋 객체를 찾았다는 사실은 작업 완료, 현재 브랜치 포함, 배포, 현재 테스트 성공을 증명하지 않습니다. `pending`, `uncommitted`, 누락 참조는 미확인 상태로 남습니다.

경고는 기본적으로 접혀 있으며 펼치면 한 번에 50개씩 확인할 수 있습니다.

제목·요약·기록된 파일명을 검색하고 유형, 브라우저 현지 날짜, 정확한 파일 경로로 좁힙니다. 파일을 누르면 원래 문자열로 정확히 필터링합니다. 검색은 유니코드를 정규화하지만 정확한 파일 경로의 동일성은 바꾸지 않습니다. 날짜 필터가 켜져 있으면 시간대를 확인할 수 없는 기록을 제외하고 안내합니다. 결과는 50건씩 표시하며 상세에 원문과 출처 파일·행이 나옵니다. 필터와 선택은 URL hash에 저장하므로 해당 화면을 북마크할 수 있습니다.

문서 화면은 존재하는 계획, 결정, 백로그, 다이제스트, 완료 작업, 폐기된 결정을 보여 줍니다. Markdown은 안전한 일부 문법만 지원하며 raw HTML, 이미지, 미지원 문법은 텍스트로 남깁니다. 확인된 문서 링크는 내부 이동으로 처리하고, 안전한 HTTP(S) 링크는 직접 눌러야 열립니다.

허용된 컨텍스트 Markdown과 활성 로그, legacy를 포함한 `archive/timeline-*.jsonl`만 읽고 반복 발생과 원문 객체를 보존합니다. 프로젝트 소스나 `generate` 수집 패턴은 읽지 않습니다. 입력 상한은 **`ctx.config.json` 설정을 포함한 입력 합계 20 MiB, 작업 기록 20,000건**입니다. 상한 초과, 잘못된 UTF-8/JSONL, 객체가 아닌 행, 안전하지 않은 입력 경로, 미완료 archive가 있으면 중단하고 기존 HTML을 보존합니다. 없는 문서·로그는 정상적인 빈 상태입니다. Git 부재·조회 실패는 표시하고 문서 열람은 계속 제공합니다.

원본 편집 후 명령을 다시 실행하세요. 브라우저 새로고침은 Markdown·JSONL·Git을 다시 수집하지 않습니다. 생성 시각과 경과 시간은 저장된 스냅샷의 시각이며 원본 변경 감지가 아닙니다. 수집 시 공통 잠금을 최대 30초 기다리며 `work-log/.ctx.lock`과 부모 디렉터리를 만들 수 있습니다. 원본 편집, archive 복구, 로그 추가, 훅·설정·`.gitignore` 변경은 하지 않습니다.

첫 줄이 `<!-- ctx-kit-viewer:1 -->`인 링크 수 1의 일반 출력 파일만 교체합니다. 최종 symlink, 다른 파일 유형, hardlink, 원본·설정·스크립트 충돌은 거부합니다. 부모 symlink는 실제 목적지가 프로젝트 안일 때만 허용합니다. 새 HTML은 소유자만 읽고 쓸 수 있으며 교체 시 기존 권한을 유지합니다. 사용자 보고서는 다른 이름을 선택해 보존하세요. `--force`는 없습니다. 동시 변경 감지 시 교체를 중단하지만 출력 작성자를 완전히 직렬화하지는 않습니다.

안내된 파일을 열어 생성 시각, 문서 구역, 기록 수를 확인하세요. 전체 기록에는 비공개 내용이 있을 수 있으며 자동 마스킹을 보장하지 않습니다. 공유와 Git 추적을 직접 검토하세요. 실패하면 [뷰어 문제 해결](troubleshooting.md#view가-실패하거나-스냅샷이-오래되었을-때)을 참고하세요.

## 통합 검색과 근거 있는 인수인계

초기화된 프로젝트에서 다음 명령을 실행합니다. `scripts/` 설치는 `bash scripts/ctx.sh`를 사용하세요.

```bash
bash ctx.sh search --query "timeout cache" --scope all --limit 20
bash ctx.sh search --query "한글.kt" --scope logs --json
bash ctx.sh handoff
bash ctx.sh handoff --query "timeout cache" --limit 5 --max-chars 20000 --json
bash ctx.sh search --help
bash ctx.sh handoff --help
```

검색은 허용된 6개 Markdown의 본문·경로와 활성/보관 JSONL의 title·summary·files를 함께 찾습니다. 범위는 `all`(기본), `documents`, `logs`이고 문서 하나 또는 로그 한 발생 안에서 키워드를 모두 포함해야 합니다. 제목 4점·파일/문서 경로 2점·본문/요약 1점을 검색어마다 합산합니다. 문서는 경로를 제목 점수로 중복 계산하지 않습니다. 동점은 문서 고정 순서, 로그 UTC 내림차순/시각 미확인 마지막/경로/행 순서입니다. 같은 내용의 기록도 합치지 않습니다.

NFC 정규화와 ASCII A–Z 대소문자만 통일합니다. ASCII 공백으로 나누며 NBSP·전각 공백·U+2028은 구분자가 아닙니다. 원시 검색어 최대 256 Unicode code points, 중복어 제거 전 최대 16개, limit 1~50(기본 20)입니다. Python 3.7과 최신 브라우저 사이 Unicode 11 이후 추가 문자의 NFC 일치는 보장하지 않습니다. `--query=--flag`처럼 등호 형식으로 옵션 모양의 문자열을 찾을 수 있습니다. 중복 옵션·빈 검색어·알 수 없는 옵션은 오류입니다.

결과의 `source`는 수집 당시 파일 SHA-256과 **LF 기준 1부터 시작하는 줄 범위**입니다. 문서 본문이 일치하면 첫 일치 행, 경로만 일치하면 줄 범위 null입니다. 로그는 JSONL 원본 행을 가리킵니다. `snapshotId`는 입력 manifest의 식별값이며 생성 시각·검색어·출력 경로와 무관합니다. ref는 이 스냅샷 안에서만 쓰는 불투명 문자열입니다. 파일 변경 후 다시 생성하고 원문과 hash를 확인하세요. 결과는 현재 상태의 진실이나 영구 링크가 아닙니다.

`view`를 다시 생성하면 **통합 검색**과 **인수인계** 탭을 사용할 수 있습니다. 검색은 50건씩 표시하고 한글 조합 입력이 끝난 뒤 적용합니다. 문서 결과는 일치 행 앞의 제목으로 이동하므로 정확한 행 스크롤은 아닙니다. 로그 결과는 기존 상세로 이동하며 타임라인 필터를 해제합니다. 뒤로가기로 검색과 이전 필터 상태를 복원합니다. 검색어/범위/페이지는 hash의 sq/ss/sp에 보관합니다.

인수인계는 MASTER_PLAN.md에 명시된 다음 **들여쓰기 없는 ATX H2** 본문을 순서대로 인용합니다. 제목은 아래 한영 이름만 허용하며 대소문자는 ASCII 기준입니다.

| 순서 | 허용 제목 |
| --- | --- |
| 1 | `## Constraints` / `## 제약 조건` |
| 2 | `## Current State` / `## 현재 상태` |
| 3 | `## Next Actions` / `## 다음 행동` |
| 4 | `## Verification` / `## 검증` |
| 5 | `## Unverified` / `## 미검증` |

내용은 사용자가 원문을 확인해 기재합니다. 도구가 기존 계획이나 템플릿을 수정하지 않습니다. 반복 제목의 본문은 모두 보존하며 빈/누락/구조 모호 섹션은 missing/ambiguous입니다. 코드 펜스·주석·인용·목록의 가짜 제목을 승격하지 않고, 필수 블록 안의 들여쓴 제목·setext·미종결 주석은 해당 블록을 모호한 것으로 제외합니다. 모든 자연어 제약을 자동 추출하거나 결정 문서 전문을 인수인계에 포함하는 기능은 아닙니다.

`complete`는 필수 섹션이 **기재됐다는 뜻**입니다. 로그의 성공 보고는 당시 보고로 남고 현재 검증으로 승격하지 않습니다. `grantsAuthority=false`이며 기록은 테스트 성공·변경 허가·커밋/배포 승인을 부여하지 않습니다. Git은 별도 관측 시각의 branch/head/status/변경 수만 표시합니다. 미기록은 해당 사항이 없다는 뜻이 아닙니다.

추가 로그는 기본 5개(limit 0~50)이며 query가 있으면 logs 검색 순서, 없으면 UTC 순서입니다. 원래 recordText·큰 정수 자릿수·반복 발생을 보존합니다. 기본 예산은 **최종 출력 전체 12,000 Unicode code points**(마지막 LF·안내·출처·경고 포함), 허용 범위 1,000~100,000입니다. Markdown과 JSON의 실제 출력 크기를 따로 셉니다. JSON은 ASCII escape 때문에 한글 한 글자가 6자가 될 수 있습니다. 필수 부분만으로 초과하면 stdout 없이 종료 1, stderr에 필요한 크기를 표시합니다. 추가 로그는 순서를 유지한 접두 부분만 온전히 포함하며 첫 초과에서 멈춥니다. 뒤의 짧은 로그를 끌어올리지 않습니다. available = selected + omittedByLimit + omittedByBudget입니다.

JSON은 원래 값을 보존합니다. Markdown은 CRLF를 LF로 표시하고 원래 백슬래시를 두 번, 제어문자·bidi·surrogate를 보이는 escape로 표시합니다. `displayStats`는 최종 선택된 원문 필드의 CRLF·백슬래시·기타 제어문자 수이며 JSON escape 횟수와 다릅니다. 경고는 코드별 건수와 그룹당 최대 2개·160자 예시를 표시합니다.

HTML 인수인계는 생성 시 같은 Python builder의 기본 본문을 표시합니다. 기본 예산 초과는 해당 탭만 안내하고 뷰어는 생성합니다. 복사 버튼을 눌렀을 때만 클립보드를 사용하며 거부/미지원 시 텍스트를 선택해 ⌘C/Ctrl+C를 안내합니다. HTML에서는 재선정하지 않습니다. CLI에서 예산·query·limit을 조절하세요.

`--query` 없이 `handoff --limit 0`을 실행하면 설정과 `MASTER_PLAN.md`만 읽고 Git 상태는 별도로 관측합니다. 손상되거나 크기 제한을 넘은 보관 로그가 있어도 필수 본문을 조회할 수 있습니다. JSON의 `sourceScope: plan`은 계획 범위를 표시하고, `selection.logsRead: false`이면 0으로 표시된 선정 건수는 이번 조회의 범위를 뜻합니다. 같은 입력에서 계획 스냅샷 ID는 `doctor`와 같습니다. 전체 스냅샷과는 범위를 맞춰 비교하세요. 계획이 변경 중일 수 있는 미완료 archive는 필수 인수인계도 중단합니다.

검색, HTML 뷰어, `--query` 또는 양수 `--limit`의 인수인계는 전체 reader의 20 MiB/20,000건, UTF-8/JSONL, 안전 경로, 미완료 archive, 잠금 검사를 사용합니다. 잠금이 `work-log/.ctx.lock`과 부모 디렉터리를 만들 수 있습니다. 오류 시 종료 1이며 부분 결과를 출력하지 않습니다. 검색은 Git을 호출하지 않습니다. 전체 HTML이나 인수인계를 공유하기 전에 비공개 기록을 확인하세요.


Git 관측은 신뢰하는 저장소에서 사용하세요. ctx는 Git 소유권 검사 우회를 추가하지 않으며 실패 시 unavailable로 표시합니다. fsmonitor는 차단하지만, `git status`가 저장소·전역 설정의 clean/process 필터(예: Git LFS)를 실행할 수 있어 외부 필터의 파일 쓰기·기타 부수효과까지 막지는 않습니다. `search`는 Git을 호출하지 않습니다. 원문 직접 쓰기 금지와 외부 Git 필터의 무실행 보장은 다릅니다. [Git 필터](https://git-scm.com/docs/gitattributes#_filter), [소유권 검사](https://git-scm.com/docs/git-config#Documentation/git-config.txt-safedirectory)를 참고하세요.

검색 결과의 긴 제목은 최대 160자 미리보기로 표시하며 원래 제목은 JSON·상세 화면에 보존합니다. CLI 텍스트 검색의 제목·스니펫은 LF/TAB/U+2028/U+2029를 보이는 escape로 표시해 한 줄을 유지합니다. 인수인계에서 미종결 펜스가 영향을 주는 필수 블록은 ambiguous로 제외합니다. 목록 안 펜스 등 지원이 모호한 구조는 원문을 확인하세요. 인라인 코드 안의 주석 표시는 실제 HTML 주석으로 취급하지 않습니다. 경고 total은 코드별 발생 건수의 합이며, bidi는 두 경고 코드에 속할 수 있고 같은 문자가 서로 다른 선택 필드에 있으면 각각 집계됩니다.

<a id="session-hooks"></a>
## 세션 시작 시 인수인계 전달하기

세션 훅을 설치하면 따로 요청하지 않아도 에이전트가 기록된 계획을 받습니다.

```bash
bash ctx.sh session install
bash ctx.sh session status
```

`install`은 `ctx.config.json`에서 활성화한 지원 에이전트마다 `SessionStart` 훅을 하나씩 추가합니다. Claude Code는 `.claude/settings.json`, Codex는 `.codex/hooks.json`, Antigravity는 `.agents/hooks.json`을 사용합니다. `session install claude`처럼 직접 지정할 수도 있습니다. 다른 훅과 설정은 유지하지만 JSON은 두 칸 들여쓰기로 다시 정리됩니다. JSON이 잘못되었거나 설정 파일이 심볼릭 링크이면 변경하지 않고 오류를 알립니다.

- **훅 파일을 커밋하세요.** `ctx.sh`, `ctx.config.json`과 함께 커밋해야 새 worktree와 팀원에게도 적용됩니다. ctx-kit이나 컨텍스트가 없는 체크아웃에서는 아무 내용도 추가하지 않습니다.
- **Claude Code:** 프로젝트 루트에서 시작하세요. 상위 폴더의 `.claude/settings.json`은 읽지 않습니다.
- **Codex:** `/hooks`를 열어 훅을 신뢰하도록 승인하세요. 승인 전에는 새 훅이나 바뀐 훅을 실행하지 않으며, 프로젝트 훅은 신뢰한 프로젝트에서만 불러옵니다.
- **Antigravity:** 앱에서는 폴더를 신뢰한 뒤에만 프로젝트 훅이 실행됩니다. 훅은 새 대화를 시작할 때 한 번 실행됩니다.
- **Cursor:** 서드파티 가져오기 설정으로 `.claude/settings.json`의 Claude 훅을 불러올 수 있습니다. ctx-kit은 Cursor 훅 파일을 만들지 않습니다.

Claude Code와 Codex에서는 세션을 시작하거나 재개할 때, 대화를 비우거나 압축할 때 훅이 실행됩니다. Antigravity에는 재개나 압축에 해당하는 훅 이벤트가 없으므로, 그때는 에이전트에 `bash ctx.sh handoff --limit 0` 실행을 요청하세요. 전달 내용은 `MASTER_PLAN.md`의 인수인계 섹션 다섯 개를 인용하고, 기록되지 않은 섹션과 `plan record` 이후의 커밋 수를 알려 줍니다. 계획 부분은 약 6,000자로 제한하며, 긴 섹션은 줄이고 원문 위치를 표시합니다. 전달될 내용은 다음 명령으로 미리 볼 수 있습니다.

```bash
bash ctx.sh session start
```

[연결된 worktree](#linked-worktrees)에서는 깨진 규칙 링크도 복구합니다. 에이전트가 복구 전에 규칙을 찾았을 수 있으므로, 그 첫 세션에는 규칙도 약 3,000자까지 함께 전달합니다.

계획 내용은 에이전트 대화와 저장된 대화 기록에 포함되므로 비밀정보를 적지 마세요. ctx-kit에 문제가 생기면 에이전트에 텍스트로 알리고 세션은 계속 진행합니다.

ctx-kit 항목만 제거하려면 `bash ctx.sh session uninstall`을 실행하세요. 다른 내용이 없던 설정 파일은 삭제됩니다.

<a id="linked-worktrees"></a>
## 연결된 worktree에서 컨텍스트 공유하기

`git worktree add`로 만든 worktree에는 Git에서 제외한 파일이 없습니다. worktree에 초기화된 자체 컨텍스트가 없으면 ctx-kit은 메인 체크아웃의 컨텍스트를 사용합니다. 조회와 `log`·`backfill`·`archive`·`plan record`·post-commit 기록이 모두 그곳에 저장되므로 worktree를 지워도 남습니다. 기록의 브랜치와 커밋은 작성한 worktree의 값입니다. 각 worktree에서 CLI를 쓸 수 있도록 `ctx.sh`와 `ctx.config.json`은 Git으로 추적하세요.

생성된 규칙 링크를 Git으로 추적한다면 새 worktree에서는 링크가 깨진 상태입니다. [세션 훅](#session-hooks)을 커밋해 두었다면 에이전트가 시작할 때 복구됩니다. 훅이 없다면 에이전트를 시작하기 전에 그 worktree에서 한 번 실행하세요.

```bash
bash ctx.sh sync
```

`sync`는 컨텍스트 디렉터리를 메인 체크아웃으로 연결합니다. 그 링크가 아직 제외되지 않았다면 저장소의 `info/exclude`에 추가하며, 이 파일은 모든 체크아웃에 적용됩니다. worktree를 지우면 링크만 삭제됩니다.

- **별도 컨텍스트:** worktree 안에서 `bash ctx.sh init`을 실행합니다. 이 기록은 worktree와 함께 삭제됩니다. Git으로 추적하는 컨텍스트도 해당 브랜치의 것을 사용합니다.
- **복사한 컨텍스트:** 복사본은 별도 컨텍스트로 취급합니다. `.worktreeinclude`에 컨텍스트 디렉터리를 넣지 마세요.
- **남아 있는 이전 로그:** 이전 버전은 worktree 안에 `work-log/`를 남길 수 있었습니다. 새 기록은 메인 체크아웃에 저장하며 이전 파일은 합치지 않습니다. 파일이 남아 있는 동안 명령을 실행하면 stderr로 경고합니다. worktree를 지우기 전에 필요한 기록을 보존하세요. 그 디렉터리를 옮기기 전에는 `sync`가 중단됩니다.
- **하나의 계획 공유:** 병렬 세션이 같은 `MASTER_PLAN.md`를 편집합니다. 쓰기 잠금은 ctx-kit 명령만 보호하며 직접 편집은 보호하지 않습니다.
- **메인 체크아웃이 없는 경우:** bare 저장소의 worktree나 메인 체크아웃에 컨텍스트가 없는 경우에는 공유할 수 없습니다. `log`·`backfill`·`archive`는 유실될 기록을 저장하지 않고 오류로 중단합니다.
- **새 클론과 클라우드 세션:** Git에서 제외한 컨텍스트는 클론에 포함되지 않으므로 이 기능으로 해결되지 않습니다.

## 활성 컨텍스트를 작게 유지하기

계획과 결정을 먼저 검토하고, 완료·폐기된 내용을 활성 컨텍스트에서 빼도 될 때 보관합니다.

```bash
bash ctx.sh archive --keep 30
bash ctx.sh timeline --limit 5 --json
```

| 옵션 | 의미 |
| --- | --- |
| `--keep`, `-k` | 활성 타임라인 끝에 남길 행 수. 기본값 `30`, 0 이상의 정수여야 합니다. `0`이면 모든 활성 행을 이동합니다. |
| `--no-tasks` | `MASTER_PLAN.md`의 완료 작업 줄을 그대로 둡니다. |
| `--no-logs` | 활성 타임라인 행을 그대로 둡니다. |
| `--no-decisions` | `decisions.md`의 ADR 구역을 그대로 둡니다. |

예를 들어 오래된 활성 로그만 보관하려면 다음을 실행합니다.

```bash
bash ctx.sh archive --keep 20 --no-tasks --no-decisions
```

기본 동작은 다음 내용을 이동합니다.

- `-` 또는 `*`와 `[x]` 또는 `[X]`로 시작하는 완료 체크박스 **줄**을 `archive/completed-tasks.md`로 이동합니다. 중첩된 작업 블록 전체나 주변 설명까지 이동하지는 않습니다. 실행 후 들여쓴 설명과 하위 작업을 검토하세요.
- 폐기된 ADR 구역을 `archive/decisions-deprecated.md`로 이동합니다. `## ADR-001 로컬 저장소 사용`처럼 인식 가능한 2~4단계 ADR 제목과 `Status: Deprecated` 또는 `상태: 폐기됨` 같은 상태 표기를 사용합니다. `Superseded`, `Obsolete`, `Cancelled`, `대체됨`도 인식하며 영어는 대소문자를 구분하지 않습니다. 파서는 구역 안의 텍스트에서 상태를 찾으므로 임의 제목이나 사용자 정의 상태 형식은 감지되지 않을 수 있습니다.
- 오래된 타임라인 행을 `archive/timeline-YYYY-MM.jsonl`로 이동합니다. 날짜 접두사를 인식하지 못한 행은 `timeline-legacy.jsonl`로 이동합니다. 기존 ID와 개별 레거시 행의 발생 횟수를 보존하며, 보관 과정에서 중복을 제거하지 않습니다.

월별 보관 로그가 있으면 `work-log/timeline-digest.md`를 생성합니다. 각 기록의 날짜, 제목, 해당하는 커밋 참조를 월별로 나열한 파일입니다. AI가 내용을 해석해 작성하는 요약이 아니라 일정한 규칙으로 만든 색인입니다. 다이제스트와 내보내기로 읽을 분량을 줄일 수 있지만 고정된 토큰 절감률은 보장하지 않습니다.

명령 실행 후 남아 있는 계획과 ADR, 관련 보관 파일, 다이제스트를 확인하세요. `--no-logs`를 사용해도 기존 월별 보관함에서 다이제스트를 다시 생성할 수 있습니다. 컨텍스트 디렉터리에 별도 Git 저장소가 있으면 `archive`는 로컬 스냅샷도 시도합니다. 보관 파일을 변경한 뒤 Git 사용자 정보나 커밋 오류가 발생할 수 있습니다.

### 중단된 쓰기와 동시 작업

CLI 저장 작업은 배타적인 `work-log/.ctx.lock`을 사용하며 최대 30초 기다립니다. 대상 파일을 바꾸기 전에 교체 파일을 준비합니다. 컨텍스트의 로컬 Git 스냅샷 작업도 같은 잠금을 사용합니다. 다른 도구의 임의 수동 편집까지 조율하지는 않습니다.

보관 작업은 내부 `work-log/.ctx-archive-transaction.json` 저널에 예정된 파일 교체를 기록합니다. 중단 후 다음 저장 작업이 남은 교체를 완료하려고 시도합니다. 대상 파일이 해당 트랜잭션 외부에서 바뀌었다면 덮어쓰지 않고 복구를 중단합니다. 저널과 파일을 보존하고 [문제 해결](troubleshooting.md)을 따르세요. 저널을 삭제하거나 `log`를 무작정 반복하지 않습니다. 읽기 전용인 `timeline`과 `export`는 이 복구를 수행하지 않습니다.

## 웹 LLM에 선택한 컨텍스트 공유하기

```bash
bash ctx.sh export
bash ctx.sh export --all
```

외부 서비스에 붙여넣기 전에 출력을 검토하세요. 기본 내보내기는 존재하는 `MASTER_PLAN.md`, `decisions.md`, `backlog.md`, 다이제스트, 최근 활성 타임라인 10개 행의 표시 내용을 포함합니다. `AGENT_RULES.md`와 생성한 소스 묶음은 포함하지 않습니다.

`--all`은 `archive/completed-tasks.md`, `archive/decisions-deprecated.md`, legacy 레코드를 포함한 모든 `archive/timeline-*.jsonl`을 추가합니다. 타임라인 파일은 파일명 순서대로 이름이 표시된 JSONL 블록으로 출력합니다. 전체 레코드의 요약·파일 목록·메타데이터와 반복 횟수를 보존합니다. 공유 전에 민감한 상세와 출력 분량을 확인하세요. 기본 내보내기에서는 이 월별 상세를 제외합니다.

내보내기에는 터미널 안내와 ANSI 색상 이스케이프가 포함되며 `--plain` 옵션은 없습니다. 파일로 리다이렉트해도 해당 바이트가 남습니다. 최근 타임라인 표시 오류나 보관 JSONL의 읽기·검증 오류가 있으면 “Export complete.”를 출력하지 않고 0이 아닌 코드로 종료합니다. 오류 전에 출력된 내용은 불완전할 수 있으므로 버리고, 표시된 원본 문제를 해결한 뒤 재시도하세요. 내보내기는 읽기 전용이며 쓰기 잠금을 만들거나 대기 중인 아카이브 트랜잭션을 복구하지 않습니다.

## 검토한 소스 파일을 LLM용으로 모으기

나머지 설정을 유지하면서 `ctx.config.json`의 `generate.project` 구역을 수정합니다. 직접 검토한 파일의 명시적인 허용 목록으로 시작하세요.

```json
{
  "generate": {
    "project": {
      "output": "sample-context/generated/project-raw.md",
      "collect": [
        "README.md",
        "docs/architecture.md"
      ]
    }
  }
}
```

두 파일이 모두 존재하는 상태에서 실행합니다.

```bash
bash ctx.sh generate project
```

터미널 출력에는 다음 내용이 포함됩니다. 여기서는 색상 형식을 생략했습니다.

```text
[ctx generate project]

  + README.md
  + docs/architecture.md

  ✓ 2 file(s) collected → sample-context/generated/project-raw.md
  Open and paste into your LLM.
```

공유 전에 `sample-context/generated/project-raw.md`를 열고 `## [README.md]`, `## [docs/architecture.md]` 구역과 내용을 확인합니다. 이 명령은 일치한 파일을 제목과 함께 이어 붙이며 내용을 요약하지 않습니다. 경로 기준은 프로젝트 루트이고 재귀 glob 패턴도 지원합니다. 패턴이 겹치면 같은 파일이 여러 번 들어갈 수 있습니다.

쓰기 전에 입력 패턴을 확정합니다. 출력과 그 심볼릭 링크·하드 링크 별칭은 제외하고 나머지 일치 파일을 수집합니다. 지정한 유형이나 출력 경로가 없으면 오류입니다. 남은 입력이 없으면 stderr에 오류를 출력하고 0이 아닌 종료 코드를 반환하며, 기존 출력을 변경하거나 새 출력을 만들지 않습니다.

수집 성공 시 출력을 원자적으로 교체하며 기존 파일 권한을 유지합니다. 교체 전에 오류가 발생하면 이 실행은 출력을 변경하지 않습니다. 교체 직전 출력의 변경을 감지해도 중단하지만, 다른 작성자의 동시 쓰기를 잠그지는 않습니다. 최종 출력이 끊어진 링크를 포함한 심볼릭 링크이거나 디렉터리·FIFO 등 일반 파일이 아닌 항목이면, 해당 항목과 연결 대상을 변경하지 않고 거부합니다. [문제 해결](troubleshooting.md#generate가-실패하거나-export가-불완전할-때)을 참고하세요.

수집 시 `.gitignore`를 필터로 사용하지 않으며 비밀값이나 바이너리를 검사하지 않습니다. 특히 정확한 경로를 넓은 glob으로 바꾸기 전에 패턴과 출력을 직접 검토하세요. 출력 제외는 다른 비공개 파일을 걸러내거나 겹치는 패턴의 중복을 제거하지 않습니다.

## 로컬 Git 스냅샷과 성공 커밋 로그 사용하기

훅 설치는 `.gitignore`, `ctx.config.json`, Git이 실제 사용하는 경로의 `pre-commit`·`post-commit`, 컨텍스트 디렉터리를 변경합니다. 로컬 스냅샷에는 Git 작성자 정보가 필요합니다. 설치 전에 작성자 정보와 훅 경로를 확인하세요.

```bash
git var GIT_AUTHOR_IDENT
bash ctx.sh hook status
bash ctx.sh hook install
bash ctx.sh hook status
```

사용자 정보 확인에 실패하면 먼저 평소 사용하는 프로젝트 또는 전역 Git 사용자 정보를 설정합니다. 프로젝트에만 설정한 사용자 정보는 독립적인 컨텍스트 저장소에 자동으로 적용되지 않습니다. [Git 사용자 정보 문제 해결](troubleshooting.md)을 참고하세요.

설치는 컨텍스트 디렉터리에 독립적인 Git 저장소를 초기화하고, 필요하면 컨텍스트 ignore 규칙을 추가하고, `git_sync.enabled`를 활성화하고, pre-commit·post-commit wrapper를 설치합니다. `auto_log` 키가 없을 때만 기본값 `true`를 넣으며 기존 `false`는 유지합니다. `hook status`로 실제 설정을 확인하세요.

새 ignore 규칙은 프로젝트 루트에 고정하고 패턴 문자를 이스케이프하여 설정한 디렉터리를 문자 그대로 일치시킵니다. 이름에 `%`, 역슬래시, `*`, `?`, 대괄호, `#`, `!`, 공백, 유니코드, 작은따옴표가 있어도 서식 지시자나 더 넓은 패턴으로 해석하지 않습니다. 설치는 새 규칙을 Git으로 검증한 뒤 진행합니다. Git 제외 검사 오류나 CR/LF 줄바꿈이 있는 컨텍스트 경로는 연동 활성화 전에 설치를 중단합니다. 기존 `.gitignore`·`.git/info/exclude` 규칙은 보존하며, 이미 제외된 디렉터리에는 새 규칙을 추가하지 않습니다. 이전 설치에서 생긴 과도하거나 잘못된 규칙은 직접 검토하세요.

기존 훅은 같은 디렉터리의 `pre-commit.ctx-kit-original`과 `post-commit.ctx-kit-original`에 내용·권한·심볼릭 링크를 보존하여 보관합니다. pre-commit wrapper는 실행 가능한 원본을 같은 작업 디렉터리·인자·입력으로 먼저 실행합니다. 원본의 실패는 커밋을 차단합니다. ctx의 pre-commit 처리는 post-commit 미설치 안내만 출력하고 성공합니다. 이전 버전 wrapper의 바이트도 관리 대상으로 인식합니다.

post-commit wrapper는 원본 post-commit을 실행하기 전에 HEAD의 전체 커밋 ID를 확보합니다. 원본에 인자·입력을 전달하고, 원본이 실패해도 ctx 기록을 시도한 뒤 원본 종료값을 반환합니다. 이 시점에는 프로젝트 커밋이 이미 생성돼 있습니다.

`git_sync.enabled`와 `auto_log`가 모두 `true`이면 post-commit은 확보한 커밋 객체의 ID·작성자 날짜·제목·본문·파일명을 `backfill`과 같은 builder로 기록합니다. 파일 목록에서는 설정한 컨텍스트 경로를 문자 그대로 제외하며 강제로 추적한 경로에도 적용합니다. 빈 커밋과 컨텍스트 전용 커밋은 빈 파일 목록으로 기록합니다. 메시지 안의 비공개 내용도 직접 검토해야 합니다. 제목·본문은 기존 backfill 규칙으로 조합하며 바깥쪽 공백을 정리합니다. `branch`·`dirty`는 post-commit 시점의 프로젝트 관측값이며 `--only`·부분 스테이징 이후 남은 변경과 이미 추적 중인 컨텍스트 파일의 변경도 포함합니다. backfill의 빈 branch·`dirty: false`는 과거 커밋의 기본값입니다. `createdAt`은 작성자 날짜라 amend 후에도 과거 시각일 수 있습니다.

두 기계 writer는 공통 잠금 안에서 archive 복구를 먼저 수행하고 활성·보관 로그의 커밋 참조를 검사합니다. 어느 행이든 같은 커밋을 나타내면 기계 기록을 추가하지 않습니다. 명시적 `log`는 같은 커밋의 여러 작업 단위를 기록할 수 있습니다. 기존 `pending`은 성공 여부가 확인되지 않은 과거 시도의 관측값으로 보존합니다.

기록 뒤 독립 컨텍스트 Git 저장소에 스냅샷을 만듭니다. 프로젝트의 Git 환경변수를 제거하고 컨텍스트 snapshot의 재귀적인 ctx 기록을 억제합니다. 로그 쓰기나 snapshot이 실패하면 stderr에 원인과 `backfill` 복구 명령을 표시합니다. 프로젝트 커밋은 생성된 상태입니다. 원인을 해결한 뒤 `backfill`로 누락된 기록을 복구하고, 남은 컨텍스트 변경은 이후 정상 훅이나 컨텍스트 저장소의 기존 작업 방식으로 snapshot을 만듭니다.

`git merge`가 자동으로 만드는 병합은 별도 훅을 사용하므로 `backfill`로 보완합니다. `merge --no-commit` 뒤의 `git commit`은 post-commit을 사용하며 `--no-verify`도 post-commit을 허용합니다. 연결된 worktree와 사용자 지정 경로의 조건은 [훅 문제 해결](troubleshooting.md)을 확인하세요.


ctx-kit wrapper를 제거하고 Git 동기화를 비활성화하려면 다음을 실행합니다.

```bash
bash ctx.sh hook uninstall
bash ctx.sh hook status
```

제거하면 보관한 원본 훅의 내용, 권한, 심볼릭 링크를 그대로 복원하며, 원본이 없었다면 wrapper를 삭제합니다. 컨텍스트 이력, ignore 규칙, 독립적인 컨텍스트 저장소는 유지합니다. 설치와 제거 시 wrapper 수정, 백업 충돌, 필수 백업 누락이 감지되면 진행하지 않습니다. 해당 파일을 보존하고 표시된 오류를 확인한 뒤 재시도하세요.

두 작업 모두 설정을 [원자적으로 교체](configuration.md#설정-저장)합니다. 설정 쓰기나 교체에 실패하면 기존 JSON은 보존하지만, 앞서 변경한 훅·ignore 규칙·컨텍스트 저장소는 되돌리지 않습니다. 재시도 전에 `ctx.config.json`과 `bash ctx.sh hook status`를 확인하세요. 제거 중 실패했다면 원본 훅이 이미 복원됐거나 wrapper가 삭제됐을 수 있습니다.

## 기존 설치 업그레이드하기

Git 연동을 쓰던 설치는 `ctx.sh` 교체 후 `bash ctx.sh hook install`을 실행합니다. `bash ctx.sh hook status`로 두 훅을 확인하고 `bash ctx.sh backfill --limit 30`으로 전환 중 누락된 기록을 복구합니다. 30개보다 오래된 누락은 `--all`로 수집합니다. 스크립트만 교체하면 기존 pre-commit wrapper는 남고, post-commit 설치까지 자동 기록과 자동 컨텍스트 snapshot 모두 대기 상태입니다.

사용자 정의 규칙을 포함해 기존 설정과 컨텍스트의 복구 가능한 사본을 확보합니다. 검토한 저장소 리비전에서 새 `ctx.sh`를 받아 기존 위치의 스크립트를 교체합니다. `ctx.config.json`과 `source`로 선택한 디렉터리는 보존합니다.

짧아진 기본 규칙을 적용하려면 해당 리비전 루트의 `AGENT_RULES.md`를 현재 설정된 원본 파일과 비교하세요. 기존의 시작 시 일괄 읽기 절차를 필요할 때 조회하는 안내로 바꾸고, 시작·종료 고정 응답은 삭제합니다. 프로젝트별 규칙은 보존하세요. `sample-context/` 참조를 실제 설정 디렉터리에 맞추고, 해당하면 `bash ctx.sh` 예시를 `bash scripts/ctx.sh`로 바꾸세요. `init`을 다시 실행해도 기존 규칙의 내용은 보존됩니다.

결과를 확인합니다.

```bash
bash ctx.sh version
bash ctx.sh sync
bash ctx.sh status
bash ctx.sh timeline --limit 5 --json
bash ctx.sh hook status
```

기존 에이전트 지침을 덮어쓰지 말고 링크 충돌을 해결하세요. [설정](configuration.md)과 [문제 해결](troubleshooting.md)을 참고하세요. 활성화한 기능에 맞는 검증만 실행한 뒤, 허용된 경우 일반적인 마무리 절차로 업그레이드와 검증 결과를 기록합니다.
