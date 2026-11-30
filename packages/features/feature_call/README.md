# feature_call

휴대폰 통화 앱을 재현한 화면과 시연 상대 화면 패키지입니다 (기획서 3절, 5.3, 8절).

- **통화 화면 (`CallSheet`)**: 발신, 수신, 통화 중, 종료 화면을 표시합니다.
- **WebRTC 음성 연결 (`rtc_session.dart`)**: `flutter_webrtc`로 외부 STUN·TURN 없이(`iceServers: []`) 음성(`{'audio': true, 'video': false}`)만 연결하며, 연결 신호(offer / answer / ICE)는 `/api/v1/ws`로 주고받습니다.
- **실시간 음성 인식 (`local_call_analyzer.dart`, `local_speech_engine.dart`, `local_vad_worker.dart`, `whisper_api_client.dart`, `local_keyword_detector.dart`, `local_stt_model_store.dart`)**: 우리 백엔드 서버로는 음성을 일절 보내지 않습니다. Android 네이티브 `WebRtcAudioTap.kt`가 WebRTC 재생(상대방)·녹음(내 목소리) 스트림을 마이크 충돌 없이 16kHz 모노 PCM16LE로 직접 분기하고, 앱 수명 동안 상주하는 단일 Isolate(`PersistentSpeechIsolate`)의 `Silero VAD INT8`(212 KB)가 실제 발화 구간만 잘라내 클라이언트 기기에서 직접 Whisper API(`openai/whisper-large-v3-turbo`)로 전사합니다. 오프라인·네트워크 오류·API 키 미설정 시에는 기기 내 공식 한국어 로컬 모델(`SenseVoice 2024-07-17 INT8`)로 즉시 자동 대체합니다.
- **키워드 트리거 기반 서버 대화 정밀 검사**: 일반 대화는 기기 안에서만 처리하고 서버로 보내지 않으며, 보이스피싱 의심 키워드가 감지된 순간에만 최근 대화 문맥(`conversation`, 메모리 전용·통화 종료 시 삭제)을 `POST /api/v1/calls/{id}/transcript`로 전송해 서버의 규칙 + KorCCVi RAG + OpenRouter LLM 정밀 판정을 받습니다. 로컬 분석 초기화가 실패해도 통화는 끊기지 않고 `"음성 분석을 쓸 수 없어요"`를 표시합니다.
- **통화 중 경고**: 사기 징후가 감지되면 깜박이지 않는 큰 경고 카드와 쉬운 설명 한 줄, 진동·경고음(3초 미만, 한 번), `[통화 끊기]` 버튼을 표시합니다.
- **시연 상대 화면 (`CounterpartSheet`)**: 은행 기능이 없는 시연 전용 화면으로, 시연 문자 보내기(사칭·정상), 걸려 온 전화 받기, 통화 대본 표시와 `"음성인식 없이 문장을 보냅니다"` 대본 문장 보내기를 제공합니다.
