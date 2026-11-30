/// 통화 중 로컬 온디바이스 음성인식 결과에서 보이스피싱 의심 키워드를 즉시 탐지하고,
/// 키워드가 감지됐을 때만 최근 대화 문맥을 서버 정밀 검사(RAG+LLM)로 넘기는 게이트.
///
/// 모든 대화 원문은 메모리에서만 임시 보관하며, 통화 종료 시 즉시 삭제합니다(기획서 5.1).
library;

/// 로컬 키워드 감지기(띄어쓰기 변화와 구어체 오인식에 강인하게 매칭).
class CallKeywordDetector {
  /// 보이스피싱·대출사기·기관사칭·원격앱 유도 핵심 트리거 키워드(공백 제거 기준 매칭).
  static const List<String> triggerKeywords = <String>[
    // 1. 공공·수사·금융기관 사칭
    '금융감독원',
    '금융당국',
    '금감원',
    '검찰청',
    '검찰',
    '중앙지검',
    '지검',
    '경찰청',
    '경찰서',
    '사이버수사',
    '금융범죄',
    '수사관',
    '조사관',
    '검사입니다',
    '법원',
    '국세청',
    '관세청',
    '건강보험',
    '서민금융',
    '금융위원회',
    '민원실',
    // 2. 범죄 연루·압박·위협
    '대포통장',
    '통장개설',
    '통장이개설',
    '명의도용',
    '범죄연루',
    '사건접수',
    '사건이접수',
    '사건번호',
    '구속영장',
    '체포영장',
    '영장',
    '피의자',
    '계좌동결',
    '지급정지',
    '압류',
    '체납',
    '고소',
    '기소',
    // 3. 안전계좌·이체·송금 유도
    '안전계좌',
    '보호계좌',
    '지정계좌',
    '가상계좌',
    '국가안전',
    '자금보호',
    '안전하게보관',
    '계좌번호',
    '전액이체',
    '계좌이체',
    '송금',
    '입금',
    '이체하',
    '보내시',
    '옮기시',
    // 4. 적금·예금 해지·인출·현금 전달·대출 사기
    '적금',
    '예금',
    '만기전',
    '중도해지',
    '해지',
    '전액인출',
    '현금인출',
    '현금으로',
    '현금전달',
    '현금봉투',
    '퀵기사',
    '퀵서비스',
    '상품권',
    '기프트카드',
    '대환대출',
    '저금리',
    '대출',
    '카드론',
    '신용등급',
    '신용평점',
    '선상환',
    '보증금',
    '수수료',
    // 5. 원격제어 앱·개인정보·비밀 강요
    '원격제어',
    '원격앱',
    '팀뷰어',
    '보안앱',
    '앱설치',
    '앱을설치',
    '링크',
    '인증번호',
    '비밀번호',
    '보안카드',
    '신분증',
    '주민등록',
    '비밀로',
    '말하지마',
    '말하지말',
    '알리지마',
    '알리지말',
    '수사기밀',
    '보안유지',
    '발설',
    '끊지마',
    '조용한곳',
    '둘러대',
  ];

  static final RegExp _whitespace = RegExp(r'\s+');

  /// 텍스트에서 매칭된 트리거 키워드 목록을 중복 없이 돌려줍니다.
  static List<String> detect(String text) {
    final compact = text.replaceAll(_whitespace, '').toLowerCase();
    if (compact.isEmpty) return const <String>[];
    final hits = <String>[];
    for (final kw in triggerKeywords) {
      if (compact.contains(kw)) {
        hits.add(kw);
      }
    }
    return hits;
  }
}

/// 진행 중인 통화의 전체 대화 내역(메모리 전용, 통화 종료 시 즉시 삭제).
///
/// 2단계 메인 AI(GPT-6.2 Sol + RAG)가 통화 시작부터 현재까지의 전체 맥락으로
/// 보이스피싱과 친구 간 장난을 구분할 수 있도록 통화 전체 턴을 메모리에 유지합니다.
class LocalConversationBuffer {
  final int maxTurns;
  final int maxChars;
  final List<({String speaker, String text})> _turns = [];

  LocalConversationBuffer({this.maxTurns = 500, this.maxChars = 30000});

  void addFinal({required String speaker, required String text}) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    if (_turns.isNotEmpty && _turns.last.speaker == speaker && _turns.last.text == clean) {
      return;
    }
    _turns.add((speaker: speaker, text: clean));
    if (_turns.length > maxTurns) {
      _turns.removeRange(0, _turns.length - maxTurns);
    }
  }

  List<String> snapshot({String? pendingSpeaker, String? pendingText}) {
    final lines = <String>[
      for (final t in _turns) '${_label(t.speaker)}: ${t.text}',
    ];
    final cleanPending = (pendingText ?? '').trim();
    if (cleanPending.isNotEmpty && pendingSpeaker != null) {
      final line = '${_label(pendingSpeaker)}: $cleanPending';
      if (lines.isEmpty || lines.last != line) {
        lines.add(line);
      }
    }
    while (lines.length > 1 && lines.fold<int>(0, (sum, l) => sum + l.length) > maxChars) {
      lines.removeAt(0);
    }
    return lines;
  }

  static String _label(String speaker) => speaker == 'remote' ? '상대방' : '나';

  void clear() => _turns.clear();
}

/// 키워드 감지 후 서버로 보낼 대화 내용 검사 요청.
class ServerInspectionRequest {
  final String utteranceId;
  final String speaker;
  final String text;
  final List<String> conversation;
  final List<String> matchedKeywords;
  final bool isPartial;

  const ServerInspectionRequest({
    required this.utteranceId,
    required this.speaker,
    required this.text,
    required this.conversation,
    required this.matchedKeywords,
    required this.isPartial,
  });
}

/// 로컬 STT에서 인식되는 매 단어·발화 업데이트를 1차 AI+RAG(Flash 3.8 low + RAG)로 전달하는 게이트.
///
/// 고정 키워드 목록으로 필터링하지 않고 매 단어 변화마다 전체 통화 내역과 함께
/// 1차 AI 스크리닝을 요청해 예제에 없는 신종·우회 상황도 놓치지 않도록 합니다.
class LocalInspectionGate {
  final LocalConversationBuffer buffer;
  final Map<String, ({String text, int turnCount})> _lastSentByUtterance = {};

  LocalInspectionGate({LocalConversationBuffer? buffer})
      : buffer = buffer ?? LocalConversationBuffer();

  /// 발화(부분/확정)를 평가해 새로운 단어·내용 변화가 있으면 전체 통화 내역과 함께
  /// [ServerInspectionRequest]를 돌려줍니다. 완전히 중복된 업데이트만 생략합니다.
  ServerInspectionRequest? evaluate({
    required String speaker,
    required String utteranceId,
    required String text,
    required bool isPartial,
  }) {
    final clean = text.trim();
    if (clean.isEmpty) return null;

    // 기존 키워드 매칭은 필터가 아니라 서버 참고 메타데이터로만 수집합니다.
    final hits = CallKeywordDetector.detect(clean);
    final conversation = isPartial
        ? buffer.snapshot(pendingSpeaker: speaker, pendingText: clean)
        : () {
            buffer.addFinal(speaker: speaker, text: clean);
            return buffer.snapshot();
          }();

    final prev = _lastSentByUtterance[utteranceId];
    if (isPartial) {
      if (prev != null && prev.text == clean) return null;
      _lastSentByUtterance[utteranceId] = (text: clean, turnCount: conversation.length);
      return ServerInspectionRequest(
        utteranceId: utteranceId,
        speaker: speaker,
        text: clean,
        conversation: conversation,
        matchedKeywords: hits,
        isPartial: true,
      );
    }

    _lastSentByUtterance.remove(utteranceId);
    // 부분 단계에서 이미 동일한 문장과 동일한 대화 턴 수로 검사했으면 중복 호출만 생략합니다.
    if (prev != null && prev.text == clean && prev.turnCount == conversation.length) {
      return null;
    }

    return ServerInspectionRequest(
      utteranceId: utteranceId,
      speaker: speaker,
      text: clean,
      conversation: conversation,
      matchedKeywords: hits,
      isPartial: false,
    );
  }

  void clear() {
    buffer.clear();
    _lastSentByUtterance.clear();
  }
}
