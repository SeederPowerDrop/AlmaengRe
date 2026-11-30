# 알맹Re 1.4 (빌드 142)

많은 사진을 고르고 정리하는 흐름을 다듬고, RAW 탐색과 트랙패드 조작을 개선했습니다. macOS 14 이상에서 사용하는 Apple Silicon·Intel 공용 Universal 2 배포본입니다.

## 탐색과 정렬

- 정렬 메뉴의 중복 하위 단계를 정리했습니다. 분류 ON/OFF는 정렬·필터 영역에서 간격을 두어 배치했습니다.
- 몽땅보기에서 정렬을 바꾸면 선택한 파일의 새 위치로 화면이 따라갑니다.
- 폴더별 마지막 정렬을 기억합니다. 형식·상세 검색·분류 필터의 폴더별 복원은 설정에서 선택할 수 있습니다.
- 몽땅보기에서 Space를 누르면 선택 파일을 단일 뷰어로 엽니다. 더블클릭 동작은 뷰어 열기 또는 집중보기로 설정할 수 있습니다.
- 여러 파일을 선택하면 하단에 여러 장 보기·이름 변경·복사·분류 등의 작업 메뉴가 나타납니다.

## 공유, 내보내기와 파일 정리

- 상단의 표준 macOS 공유 아이콘에서 원본 파일을 공유할 수 있습니다. AirDrop 등 제공되는 항목은 macOS와 설치된 공유 확장에 따라 달라집니다. 다른 앱으로 열기를 통해 Lightroom 같은 설치된 앱으로도 연결할 수 있습니다.
- 원형 화살표 아이콘의 **변환·내보내기**는 기존 이미지 형식·크기·압축 내보내기와 영상·움짤의 프레임/구간 내보내기를 연결합니다. 공유와 형식 변환을 구분했습니다.
- 복사·이동 전 선택한 파일을 갤러리·목록·상세 보기로 확인할 수 있습니다. 이름·날짜·용량·형식으로 정렬하고 파일 정보도 열 수 있습니다. 미리보기 정렬은 실제 작업 대상이나 충돌 처리 계획을 바꾸지 않습니다.
- 삭제 확인을 한 번으로 정리했습니다. 확인창의 **이번 실행 동안 다시 묻지 않기**를 선택하면 앱을 종료할 때까지 확인을 생략합니다. 다시 실행하면 확인이 복구되며 파일은 휴지통으로 이동합니다.
- 단일 멀티미디어 뷰어의 하단 조작부를 줄이고 반복되는 조작 안내 문구를 정리했습니다.

## 이미지 표시와 트랙패드

- 세로·가로 사진을 번갈아 넘길 때 이전 사진 비율로 잠깐 압축되어 보이는 현상을 수정했습니다. 로딩 중에도 이미지의 가로세로 비율을 유지합니다.
- 단일 보기에서 두 손가락을 위로 쓸면 EXIF 정보를 열고, 정보가 열린 상태에서 아래로 쓸면 닫습니다. 확대 이미지 이동과 스크롤 관성으로 오작동하지 않도록 처리했습니다. 정보가 닫힌 상태의 아래 쓸기에는 새 동작을 지정하지 않았습니다.
- 단일·다중보기에서 두 손가락으로 두 번 탭하는 macOS 스마트 확대/축소 동작은 확대와 이동을 초기화해 이미지 맞춤으로 돌아옵니다. 선택·페이지·프레임 배치는 유지합니다. 두 손가락 한 번 탭의 기존 보조 클릭은 유지합니다.

## RAW 탐색과 자원 사용

- 큰 RAW/DNG를 넘길 때 미리보기와 이미 읽은 결과를 재사용하고 중복 로딩을 줄였습니다. 기존 RAW·HDR 표시와 원본·내보내기 품질은 유지합니다.
- Swift와 Rust 사이 자원 정책 전달에 형식이 정해진 C 인터페이스를 사용해 반복 JSON 처리와 불필요한 저장장치 정책 계산을 줄였습니다. 시스템 부하·메모리 압박에 따른 자동 조절은 유지합니다.
- 일반적인 캐시 예산 축소에서는 예산 안에 들어오는 HDR 표시 결과를 재사용하고, 심각한 메모리 압박에는 해제합니다. 캐시 크기만 늘리는 방식은 사용하지 않았습니다.

## 검증 범위

- macOS 15.7.5, Apple M3에서 주요 기능 릴리스 테스트 **91개**, Rust 엔진 테스트 **33개**가 통과했습니다. 수동 실행용 Rust 성능 시험 1개는 기본 시험에서 제외됩니다.
- 앞선 동일 앱 코드의 개발 검증에서 단일·다중보기 제스처, 세로·가로 RAW 전환, 복사·이동 대상 보존과 파일 이름 충돌 처리, 10개 언어의 번역 및 120개 레이아웃 렌더를 확인했습니다. 다중보기 이미지 맞춤은 2·4·10장 및 사진·영상 혼합 페이지에서 검사했습니다.
- 실제 DNG 716개를 선택한 복사·이동 미리보기의 초기 화면에서 썸네일 5개, 약 1.33MB 캐시 사용을 확인했습니다. 이 결과는 초기 표시 검사이며 전체 스크롤 성능이나 앱 전체 메모리 사용량을 뜻하지 않습니다.
- 별도 자원 정책 구성요소 시험의 처리 시간 감소를 앱 전체 속도 향상률로 해석하지 않습니다. 장시간 부하·모든 RAW 기종·모든 공유 확장은 이번 간단 점검의 범위에 포함하지 않았습니다.
- Universal 2의 양쪽 아키텍처 빌드와 ZIP 압축 해제·서명, DMG 읽기 전용 마운트·설치 링크를 검사했습니다. 실제 앱 실행 검증은 Apple Silicon에서 수행하며 Intel 실기기 검증은 수행하지 않았습니다.
- 최종 설치본의 버전·실행 프로세스·번들 경로·실행 파일 해시를 확인했고 기존 설정과 저장한 작업 상태를 보존했습니다. 최종 창 자동 관찰은 도구의 창 탐지 오류로 완료하지 못했습니다. 자세한 결과는 [배포 검증 기록](validation/1.4-release.json)에 남겼습니다.
- 기존 사용설명서·PDF·스크린샷은 사용자 요청에 따라 이전 판을 보존합니다. 이번 변경 사항은 이 릴리스 노트에 정리했습니다.

## 설치

DMG를 열어 **알맹Re.app**을 **Applications**로 옮기거나 ZIP을 풀어 설치합니다. 기존 앱을 종료하고 교체하면 기존 설정과 저장한 작업 상태를 이어서 사용할 수 있습니다. 배포본은 ad-hoc 서명이며 Developer ID 서명·공증은 되어 있지 않아 macOS가 첫 실행을 제한할 수 있습니다. 첨부한 `SHA256SUMS.txt`로 다운로드 파일을 확인할 수 있습니다.

## English

AlmaengRe 1.4 improves folder-specific sorting, selection actions in the overview, native macOS sharing, and access to existing conversion/export tools. Preview selected files as a gallery, list, or sortable details before copying or moving them. Trash confirmation can be skipped for the current app session and returns after relaunch.

RAW navigation reuses previews and avoids repeated resource-policy work without reducing original or export quality. Portrait/landscape transitions retain their aspect ratio. Swipe up with two fingers in the single viewer to show EXIF, and swipe down to dismiss it. A two-finger double tap restores image fit in both single and multi-image views, preserving the current selection and layout.

The release targets macOS 14 or later on Apple Silicon and Intel (Universal 2). The focused release smoke check passed 91 Swift tests and 33 Rust tests on an M3 Mac. Actual application launch checks were performed on Apple Silicon; Intel hardware and long-duration load were not tested for this release. Sharing destinations depend on installed macOS services/extensions. The app is ad-hoc signed, without Developer ID signing or notarization. Existing manuals remain an earlier edition.
