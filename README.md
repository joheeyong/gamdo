# 감도 (GAMDO)

**사진 감각 코칭 앱** — AI 기반 사진 분석, 스타일 프로파일링, 사진 변형

1인 브랜딩 시대에 사진의 톤앤매너가 중요해졌으나 체계적으로 배울 기회가 부족합니다. 감도(GAMDO)는 Instagram 계정을 연동해 개인 스타일을 AI로 프로파일링하고, 사진을 업로드하면 색감·구도·분위기 분석 + 자동/수동 보정까지 제공합니다.

## 주요 기능

- **Instagram 연동** — OAuth 로그인, 피드/스토리 분석으로 개인 스타일 프로파일 생성
- **AI 사진 분석** — 색감(팔레트·색온도·채도), 구도(삼분법·균형점수), 톤 리포트
- **사진 변형** — 18+ 슬라이더(밝기, 대비, 색온도, 톤커브, HSL 등) + AI 자동 변형
- **얼굴/체형 보정** — 얼굴 슬림, 턱선, 눈 확대, 다리 늘리기, 어깨/허리 조절
- **결과 다듬기** — "좀 더 밝게"처럼 말로 요청하면 AI가 보정 값을 고쳐 원본에서 다시 그림. 되돌리기 지원, 다듬은 값은 기록에 저장
- **일괄 변형** — 다수 사진 선택 후 스타일 일괄 적용, 비교 프리뷰
- **스타일 학습** — 사용자 슬라이더 피드백을 Firebase에 저장, 점진적 개인화
- **촬영/보정 팁** — AI 기반 개인화 코칭 가이드
- **분석 히스토리** — 스타일별 필터링 (9개 카테고리), 점수 표시
- **다크 모드** — 라이트/다크 테마 지원
- **다국어** — 한국어/영어 지원

## 기술 스택

| 항목 | 선택 |
|------|------|
| Framework | Flutter 3.41.6 / Dart 3.11.4 |
| 상태관리 | Riverpod + code generation |
| 라우팅 | GoRouter |
| 로컬 DB | Drift (SQLite) |
| 원격 DB | Firebase Realtime Database |
| HTTP | Dio (인터셉터, CancelToken) |
| 인증 | Instagram OAuth 2.0 (flutter_web_auth_2) |
| 모델 | Freezed + json_serializable |
| 이미지 | image_picker + flutter_image_compress + gal |
| 차트 | fl_chart |
| 폰트 | Pretendard (9 weights) |

## 아키텍처

```
                   ┌─────────────────────┐
                   │   Anthropic API     │
                   │  (Claude Vision)    │
                   └────────▲────────────┘
                            │
[Flutter App] ──HTTPS──▶ [Agent 서버] ──HTTPS──▶ [Instagram Graph API]
                        (프록시)        │
                            │           ▼
                            │    ┌──────────────┐
                            │    │ Firebase RTDB │
                            │    │ (스타일/피드백) │
                            │    └──────────────┘
                            ▼
                  사진 분석 · 변형 · 프로파일링
```

API 키를 앱에 직접 포함하지 않고, Agent 서버를 프록시로 사용하여 서버 사이드에서 API 키를 주입합니다.

## 프로젝트 구조

```
lib/
├── main.dart
├── app.dart
├── core/
│   ├── constants/          # API URL, 분석 프롬프트, Instagram 상수
│   ├── theme/              # AppTheme, AppColors (라이트/다크)
│   ├── network/            # Dio 클라이언트, AuthInterceptor
│   ├── services/           # Firebase, Instagram, Image, Database, Storage
│   ├── router/             # GoRouter (ShellRoute + 10개 라우트)
│   ├── providers/          # 테마, 인증 프로바이더
│   └── extensions/         # Context, Color 확장
├── features/
│   ├── auth/               # Instagram OAuth 로그인
│   ├── onboarding/         # 스플래시, 온보딩 (3페이지)
│   ├── home/               # 홈 피드, 프로필 카드, 분석 진행 배너
│   ├── photo_upload/       # 갤러리/카메라 선택, 미리보기
│   ├── analysis/           # AI 분석, 변형(단일/일괄), 결과 시각화
│   ├── history/            # 분석 기록, 스타일 필터링
│   └── settings/           # 다크모드, 얼굴보정 토글, Instagram 계정 관리
├── l10n/                   # 한국어/영어 지역화
└── firebase_options.dart   # Firebase 설정
```

## 화면 구성

| 화면 | 경로 | 설명 |
|------|------|------|
| Splash | `/` | 앱 로고, 온보딩/인증 여부 체크 |
| Onboarding | `/onboarding` | 앱 소개 3페이지 |
| Instagram Login | `/instagram-login` | OAuth 로그인 |
| Home | `/home` | 프로필 카드, 최근 분석 목록 |
| History | `/history` | 분석 기록, 스타일 필터 (9개) |
| Settings | `/settings` | 다크모드, 보정 토글, 계정 관리 |
| Photo Upload | `/photo-upload` | 갤러리/카메라, 미리보기 |
| Analysis Result | `/analysis-result` | 색감/구도/톤 분석 + 팁 |
| Transform | `/transform` | 18+ 슬라이더 수동/자동 변형, 결과 다듬기(말로 요청) |
| Batch Transform | `/batch-transform` | 다수 사진 일괄 변형 |

## 이미지 파이프라인

1. `image_picker`로 이미지 선택 (최대 1568px)
2. `flutter_image_compress`로 JPEG 85% 품질 압축
3. 5MB 초과 시 800px / 60% 품질로 재압축
4. 슬라이더 조작 시 800px / 70% 프리뷰 모드 (800ms 디바운스)
5. Base64 인코딩 → Agent 서버 → Claude Vision API

### 보정 요청 처리 규칙

- 새 사진 분석·기록 열기를 시작하면 진행 중인 자동 분석·다듬기·보정 적용 요청을 모두 취소한다.
  취소와 엇갈려 늦게 도착한 응답은 버린다 (이전 사진 결과가 새 사진 화면을 덮어쓰지 않게).
- `TransformNotifier.applyManual`은 `ManualApplyResult`(`applied` / `failed` / `superseded`)를 돌려준다.
  다듬기·되돌리기는 `applied`일 때만 기록에 값을 저장하고, `failed`면 이전 값으로 되돌린다.

## 인증과 로그

- 앱은 Agent 서버에 `Authorization: Bearer <세션 토큰>`을 보낸다 (`AuthInterceptor`).
  서버 규칙은 `gamdo-agent/README.md`의 '인증' 참고 — 대표 사진 조회와 스타일 분석은 세션이 필수다.
- 세션이 없으면 요청을 보내기 전에 먼저 받는다 (`SessionService.ensureSession`). Instagram을
  연결했으면 사용자 세션(`/api/session`), 연결하지 않았으면 게스트 세션(`/api/session/guest`)이다.
  받지 못하면 30초 동안은 다시 시도하지 않고 세션 없이 보낸다 (인증을 강제하지 않는 서버용).
- 서버가 요청 횟수 제한(429 `rate_limited`)으로 거절하면 서버가 보낸 문장
  ("… 12분 후 다시 시도해 주세요")을 그대로 보여 준다 (`ApiException.userMessage`).

## 기기에 남는 기록

분석 기록은 기기의 Drift DB(`gamdo.db`)와 `Documents/photos`의 원본·썸네일 파일이다.
기록마다 만든 계정(`ownerId`, Instagram user_id)을 남긴다 — 연결 없이 만든 기록은 null이다.
정리는 `LocalRecordsService`가 한다.

- **Instagram 연결 해제** — 서버·Firebase 데이터와 함께 기기의 기록·사진을 모두 지운다.
  서버가 응답하지 않아도 기기 쪽은 지운다. 갤러리에 저장한 사진은 앱 밖이라 남는다.
- **연결** — 연결 전에 만든 기록(주인 없음)은 그 계정 것이 된다. 다른 계정의 기록이 남아
  있으면(토큰 만료로 끊긴 뒤 다른 계정으로 연결) 지운다.
- **토큰 만료로 연결이 끊긴 경우** — 기록을 지우지 않는다. 같은 계정으로 다시 연결하면 그대로 보인다.
- 네트워크 로그(Dio `LogInterceptor`)는 **디버그 빌드에서만** 켜지고, 요청 주소와 오류만 남긴다.
  헤더(세션 토큰)와 본문(사진 base64, Instagram 토큰)은 남기지 않으며, 주소에 실린
  `access_token=` 같은 값은 `redactTokens`로 `***` 처리한다 (`lib/core/network/api_client.dart`).

## 시작하기

### 사전 요구사항

- Flutter 3.x 이상 / Dart 3.x 이상
- Xcode (iOS) / Android Studio (Android)
- Firebase 프로젝트 (`gamdo-app-2026`)
- Instagram 앱 (Meta Developer Console)

### 설치 및 실행

```bash
# 의존성 설치
flutter pub get

# 코드 생성 (Freezed, Drift, Riverpod)
dart run build_runner build

# 실행
flutter run
```

### 앱 설정

1. 앱 실행 → Instagram 계정 로그인
2. 설정 탭에서 프록시 서버 URL 확인 (기본: Agent 서버)
3. Instagram 피드 분석 → 자동 스타일 프로파일 생성

### 테스트 배포 (Firebase App Distribution)

```bash
# Ad Hoc IPA 빌드
flutter build ipa --release --export-method ad-hoc

# Firebase App Distribution에 업로드
firebase appdistribution:distribute build/ios/ipa/gamdo.ipa \
  --app 1:792581850707:ios:7714430c86e615c6f3e8a6 \
  --groups "testers" \
  --release-notes "테스트 빌드"
```

## Firebase 구조

```
gamdo-app-2026-default-rtdb
└── users/
    └── {userId}/
        ├── styleProfile/       # 스타일 프로파일 (primaryStyle, colorPreference 등)
        │   └── targetParams/   # 학습된 변형 파라미터
        └── feedback/
            └── {timestamp}/    # 슬라이더 피드백 델타값
```

## 라이선스

이 프로젝트는 비공개입니다.
