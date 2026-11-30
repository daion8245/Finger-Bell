"""핑거벨 핵심 업무 로직.

- 사건과 주의 모드 24시간 (기획서 5.1)
- AI FDS 위험 판정 (낮음 / 주의 / 위험) (기획서 5.5)
- 거래 30분 보류, 보호자 해제·연장, 본인 취소·재확인 (기획서 5.7)
- 원터치 SOS 계좌 동결, 아이 모드와 상황별 안심 모드 (기획서 5.9)

송금·결제·내역은 어르신·아이·보호자 본인 모두 같은 기능입니다. 보호자 본인 계좌는
확인해 줄 사람이 없으므로 AI 점검 결과만 보여 주고 바로 보내며, 보호 기능(주의 모드·보류·
SOS 동결·안심 모드·한도·보호자 요청)은 보호 대상 가족에게만 씁니다. 핑거벨 안의 계좌로 보낸 돈은
받는 계좌에 바로 들어갑니다.

요청마다 FamilyService를 하나 만들고, 작업이 끝나면 commit()으로 저장한 뒤
쌓인 실시간 이벤트를 보냅니다.
"""

from __future__ import annotations

import json
import re
import secrets
import threading
import uuid
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Callable

from sqlalchemy import delete, func, select, update
from sqlalchemy.orm import Session

from . import clock
from .config import Settings
from .domain.banking import (
    LOAN_PRODUCT,
    VALID_ACTION_KINDS,
    SavingsCancelCalculation,
    assess_caution_action_rules,
    build_risk_dict_from_verdict,
    calculate_loan_repayment,
    calculate_savings_cancellation,
    preset_question,
)
from .domain.call import CALL_SCRIPTS, CallVerdict, assess_call_rules
from .domain.catalog import BANKS, CATEGORIES, MERCHANTS, MODES, REQUEST_EMOJI, SOURCE_LABEL, Merchant, merchant
from .domain.fds import FdsEngine, RiskResult, Sample, TransferContext
from .domain.rag import empty_rag_result
from .domain.rag_stats import CATEGORY_LABELS, RECOMMENDED_ACTIONS
from .domain.sms import SMS_PRESETS, SmsVerdict, assess_sms_rules, extract_links, extract_phones, resolve_preset
from .events import EventHub
from .integrations import (
    Gateways,
    IntegrationRecord,
    MockCallScreenerGateway,
    OpenAiCallJudgeGateway,
    OpenRouterCallScreenerGateway,
    OpenRouterLlmGateway,
    _attach_rag_metadata,
)
from .models import (
    Account,
    Alert,
    ApprovalRequest,
    CallSession,
    Contact,
    Guardian,
    Incident,
    IncidentItem,
    IntegrationLog,
    LedgerEntry,
    Member,
    Notice,
    PairingCode,
    RiskAssessment,
    SmsMessage,
    UserFeedback,
)

MAX_LIST = 40
MAX_LEDGER = 60
MAX_AMOUNT = 100_000_000
HISTORY_DAYS = 180  # 신규 계좌 판단: 최근 6개월 송금 이력
AVERAGE_DAYS = 90  # 평균 송금액: 최근 3개월
SPLIT_WINDOW = timedelta(minutes=10)
HOLD_TYPES = {"transfer", "savings_cancel", "loan_apply"}
EXPIRING_TYPES = {"payment", "mode"}
ACTIVE_REQUEST_STATUSES = ("pending", "reconfirm")
ACTIVE_CALL_STATUSES = ("ringing", "active")
VALID_CALL_PARTICIPANTS = ("senior", "child", "guardian", "counterpart")
DONE_ALERT = {"blocked", "rejected", "frozen", "cancelled", "expired"}

# 진행 중인 통화의 전체 대화 내역을 메모리에서만 일시 보관합니다 (DB·로그 절대 저장 금지, 종료 시 즉시 삭제).
_CALL_BUFFER_LOCK = threading.Lock()
_CALL_TRANSCRIPT_BUFFERS: dict[str, list[str]] = {}
_CALL_TURN_IDS: dict[str, list[str | None]] = {}
_CALL_UTTERANCE_LAST_TEXT: dict[str, dict[str, str]] = {}
_CALL_WARNED_UTTERANCES: dict[str, set[str]] = {}
_MAX_CALL_BUFFER_TURNS = 500
_MAX_CALL_BUFFER_CHARS = 30000


def _compute_new_words_delta(prev_text: str, curr_text: str) -> str:
    prev = (prev_text or "").strip()
    curr = (curr_text or "").strip()
    if not curr:
        return ""
    if not prev:
        return curr
    if curr.startswith(prev):
        delta = curr[len(prev) :].strip()
        return delta or curr
    prev_tokens = prev.split()
    curr_tokens = curr.split()
    common = 0
    while common < len(prev_tokens) and common < len(curr_tokens) and prev_tokens[common] == curr_tokens[common]:
        common += 1
    if common > 0 and common < len(curr_tokens):
        return " ".join(curr_tokens[common:])
    return curr


def _format_turn_line(text: str, speaker: str | None = None) -> str:
    clean = (text or "").strip()
    if not clean:
        return ""
    if speaker == "remote":
        return f"상대방: {clean}"
    if speaker == "local":
        return f"나: {clean}"
    return clean


def _join_call_history(turns: list[str]) -> str:
    joined = "\n".join(turns).strip()
    if len(joined) > _MAX_CALL_BUFFER_CHARS:
        joined = joined[-_MAX_CALL_BUFFER_CHARS:]
    return joined


def _sync_call_history(
    call_id: str,
    clean_text: str,
    *,
    speaker: str | None = None,
    utterance_id: str | None = None,
    is_partial: bool = False,
    client_conversation: list[str] | None = None,
) -> tuple[str, list[str], str]:
    """진행 중인 통화의 전체 내역을 메모리 버퍼에 반영하고 (전체 전사문, 최근 6턴, 신규 단어)를 돌려줍니다."""
    with _CALL_BUFFER_LOCK:
        utt_map = _CALL_UTTERANCE_LAST_TEXT.setdefault(call_id, {})
        prev_utt = utt_map.get(utterance_id, "") if utterance_id else ""
        new_words = _compute_new_words_delta(prev_utt, clean_text)
        if utterance_id:
            if is_partial:
                utt_map[utterance_id] = clean_text
            else:
                utt_map.pop(utterance_id, None)

        if client_conversation:
            turns = [t.strip() for t in client_conversation if isinstance(t, str) and t.strip()]
            if len(turns) > _MAX_CALL_BUFFER_TURNS:
                turns = turns[-_MAX_CALL_BUFFER_TURNS:]
            _CALL_TRANSCRIPT_BUFFERS[call_id] = turns
            _CALL_TURN_IDS[call_id] = [None] * len(turns)
            return _join_call_history(turns), turns[-6:], new_words

        buf = _CALL_TRANSCRIPT_BUFFERS.setdefault(call_id, [])
        ids = _CALL_TURN_IDS.setdefault(call_id, [])
        line = _format_turn_line(clean_text, speaker)
        if line:
            replaced = False
            if utterance_id:
                for idx in range(len(ids) - 1, -1, -1):
                    if ids[idx] == utterance_id:
                        buf[idx] = line
                        replaced = True
                        break
            if not replaced and (not buf or buf[-1] != line):
                buf.append(line)
                ids.append(utterance_id)
            if len(buf) > _MAX_CALL_BUFFER_TURNS:
                del buf[:-_MAX_CALL_BUFFER_TURNS]
                del ids[:-_MAX_CALL_BUFFER_TURNS]
        return _join_call_history(buf), list(buf[-6:]), new_words


def _push_call_utterance(call_id: str, text: str, *, utterance_id: str | None = None) -> str:
    full, _, _ = _sync_call_history(call_id, text, utterance_id=utterance_id, is_partial=False)
    return full


def _peek_call_rolling(call_id: str, pending_text: str) -> str:
    with _CALL_BUFFER_LOCK:
        buf = list(_CALL_TRANSCRIPT_BUFFERS.get(call_id, ()))
    if pending_text and (not buf or buf[-1] != pending_text):
        buf.append(pending_text)
    if len(buf) > _MAX_CALL_BUFFER_TURNS:
        buf = buf[-_MAX_CALL_BUFFER_TURNS:]
    return _join_call_history(buf)


def _mark_utterance_warned(call_id: str, utterance_id: str) -> bool:
    with _CALL_BUFFER_LOCK:
        warned = _CALL_WARNED_UTTERANCES.setdefault(call_id, set())
        if utterance_id in warned:
            return False
        warned.add(utterance_id)
        return True


def clear_call_buffer(call_id: str | None) -> None:
    if not call_id:
        return
    with _CALL_BUFFER_LOCK:
        _CALL_TRANSCRIPT_BUFFERS.pop(call_id, None)
        _CALL_TURN_IDS.pop(call_id, None)
        _CALL_UTTERANCE_LAST_TEXT.pop(call_id, None)
        _CALL_WARNED_UTTERANCES.pop(call_id, None)


def clear_all_call_buffers() -> None:
    with _CALL_BUFFER_LOCK:
        _CALL_TRANSCRIPT_BUFFERS.clear()
        _CALL_TURN_IDS.clear()
        _CALL_UTTERANCE_LAST_TEXT.clear()
        _CALL_WARNED_UTTERANCES.clear()


class DomainError(Exception):
    def __init__(self, code: str, message: str, status: int = 400, **extra: Any) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status
        self.extra = extra


def uid(prefix: str) -> str:
    return f"{prefix}-{uuid.uuid4().hex[:12]}"


def digits_only(value: Any) -> str:
    return re.sub(r"\D", "", str(value or ""))


def mask_account(digits: str) -> str:
    d = digits_only(digits)
    return d if len(d) < 8 else f"{d[:3]}-••••-{d[-4:]}"


def won(n: int) -> str:
    return f"{int(n):,}원"


def iso(dt: datetime | None) -> str | None:
    return dt.isoformat() if dt else None


@dataclass(frozen=True)
class Recipient:
    name: str
    relation: str
    bank: str
    digits: str
    is_new: bool
    contact_id: str | None = None

    @property
    def number(self) -> str:
        return mask_account(self.digits)

    def to_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "relation": self.relation,
            "bank": self.bank,
            "number": self.number,
            "is_new": self.is_new,
            "contact_id": self.contact_id,
            "digits": self.digits,
        }

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> "Recipient":
        return cls(d["name"], d.get("relation", ""), d["bank"], d["digits"], bool(d.get("is_new")), d.get("contact_id"))


@dataclass(frozen=True)
class PaymentCheck:
    ok: bool
    code: str
    message: str = ""
    can_request: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {"ok": self.ok, "code": self.code, "message": self.message, "can_request": self.can_request}


class FamilyService:
    def __init__(
        self,
        session: Session,
        settings: Settings,
        fds: FdsEngine,
        gateways: Gateways,
        hub: EventHub | None = None,
        origin: str | None = None,
    ) -> None:
        self.s = session
        # 요청을 보낸 기기 식별자. 이벤트에 담아, 그 기기가 자기 이벤트를 구분하게 합니다.
        self.origin = origin
        self.settings = settings
        self.fds = fds
        self.gw = gateways
        self.hub = hub
        self.events: list[dict[str, Any]] = []

    # ------------------------------------------------------------------ 공통
    def commit(self) -> None:
        self.s.commit()
        if self.hub is not None and self.events:
            self.hub.publish(self.events)
        self.events = []

    def _emit(self, type_: str, message: str = "", **data: Any) -> None:
        self.events.append({"type": type_, "message": message, "origin": self.origin, **data})

    def _integrate(self, record: IntegrationRecord) -> None:
        self.s.add(
            IntegrationLog(
                id=uid("log"),
                at=clock.now(),
                channel=record.channel,
                action=record.action,
                target=record.target,
                message=record.message[:200],
                payload=record.payload,
            )
        )

    # ------------------------------------------------------------------ 조회
    def guardian(self) -> Guardian:
        g = self.s.scalars(select(Guardian).limit(1)).first()
        if g is None:
            raise DomainError("guardian", "등록된 보호자가 없어요.", 404)
        return g

    def member(self, member_id: str) -> Member:
        """계좌 주인 (보호 대상 가족 또는 보호자 본인)."""
        m = self.s.get(Member, member_id)
        if m is None:
            raise DomainError("member", f"알 수 없는 사용자예요: {member_id}", 404)
        return m

    def protected(self, member_id: str) -> Member:
        """보호 기능(SOS 동결·안심 모드·한도·보호자 요청)을 쓰는 가족."""
        m = self.member(member_id)
        if not m.supervised:
            raise DomainError("role", "보호자 본인 계좌에는 쓸 수 없는 기능이에요.")
        return m

    def members(self) -> list[Member]:
        """보호 대상 가족 (보호자 본인 계좌는 빼고)."""
        return list(self.s.scalars(select(Member).where(Member.role != "GUARDIAN").order_by(Member.role.desc())))

    def own_banking(self, g: Guardian) -> Member | None:
        return self.s.scalars(select(Member).where(Member.role == "GUARDIAN", Member.guardian_id == g.id)).first()

    @staticmethod
    def primary(m: Member) -> Account:
        return next((a for a in m.accounts if a.is_primary), m.accounts[0])

    def is_frozen(self, m: Member) -> bool:
        return m.frozen_until is not None and m.frozen_until > clock.now()

    def is_caution_mode(self, m: Member) -> bool:
        return m.caution_until is not None and m.caution_until > clock.now()

    def active_incident(self, member_id: str) -> Incident | None:
        return self.s.scalars(
            select(Incident)
            .where(Incident.member_id == member_id, Incident.status == "open")
            .order_by(Incident.started_at.desc())
            .limit(1)
            .execution_options(populate_existing=True)
        ).first()

    def pending(self, member_id: str | None = None) -> list[ApprovalRequest]:
        q = select(ApprovalRequest).where(ApprovalRequest.status.in_(ACTIVE_REQUEST_STATUSES))
        if member_id:
            q = q.where(ApprovalRequest.member_id == member_id)
        return list(self.s.scalars(q.order_by(ApprovalRequest.created_at.desc())))

    def has_pending(self, member_id: str, type_: str, match: Callable[[ApprovalRequest], bool] = lambda r: True) -> bool:
        return any(r.type == type_ and match(r) for r in self.pending(member_id))

    def spent_today(self, m: Member) -> int:
        total = self.s.scalar(
            select(func.coalesce(func.sum(LedgerEntry.amount), 0)).where(
                LedgerEntry.member_id == m.id,
                LedgerEntry.kind == "out",
                LedgerEntry.at >= clock.start_of_local_day(),
            )
        )
        return -int(total or 0)

    def avg_transfer(self, m: Member) -> int:
        since = clock.now() - timedelta(days=AVERAGE_DAYS)
        avg = self.s.scalar(
            select(func.avg(LedgerEntry.amount)).where(
                LedgerEntry.member_id == m.id,
                LedgerEntry.category == "transfer",
                LedgerEntry.kind == "out",
                LedgerEntry.at >= since,
            )
        )
        return int(round(-avg)) if avg else m.baseline_avg_transfer

    def is_new_recipient(self, m: Member, digits: str) -> bool:
        if any(c.account_digits == digits for c in m.contacts):
            return False
        since = clock.now() - timedelta(days=HISTORY_DAYS)
        sent = self.s.scalar(
            select(func.count()).select_from(LedgerEntry).where(
                LedgerEntry.member_id == m.id,
                LedgerEntry.category == "transfer",
                LedgerEntry.counterparty == digits,
                LedgerEntry.at >= since,
            )
        )
        return not sent

    def recent_attempts(self, m: Member) -> int:
        return int(
            self.s.scalar(
                select(func.count()).select_from(RiskAssessment).where(
                    RiskAssessment.member_id == m.id, RiskAssessment.at >= clock.now() - SPLIT_WINDOW
                )
            )
            or 0
        )

    def training_history(self, m: Member) -> tuple[list[Sample], tuple]:
        """최근 6개월 출금(송금·결제)을 시간순으로 모아 이상치 모델 학습 데이터로 만듭니다."""
        since = clock.now() - timedelta(days=HISTORY_DAYS)
        rows = list(
            self.s.scalars(
                select(LedgerEntry)
                .where(LedgerEntry.member_id == m.id, LedgerEntry.kind == "out", LedgerEntry.at >= since)
                .order_by(LedgerEntry.at)
            )
        )
        seen: set[str] = {c.account_digits for c in m.contacts}
        samples: list[Sample] = []
        recent: list[datetime] = []
        for r in rows:
            is_new = False
            if r.category == "transfer" and r.counterparty:
                is_new = r.counterparty not in seen
                seen.add(r.counterparty)
            recent = [t for t in recent if r.at - t <= SPLIT_WINDOW]
            samples.append(Sample(-r.amount, clock.local_hour(r.at), is_new, len(recent)))
            recent.append(r.at)
        fingerprint = (len(rows), rows[-1].id if rows else None)
        return samples, fingerprint

    # ------------------------------------------------------------------ 기록 헬퍼
    def _log(self, m: Member, **entry: Any) -> LedgerEntry:
        e = LedgerEntry(id=uid("t"), member_id=m.id, at=clock.now(), **entry)
        self.s.add(e)
        return e

    def _protect(self, m: Member, title: str, desc: str, tag: str, tone: str, emoji: str) -> None:
        self._log(m, kind="protect", title=title, desc=desc, tag=tag, tone=tone, emoji=emoji, amount=0, category="protect")

    def _alert(self, m: Member, title: str, status: str, emoji: str, amount: int = 0, request_id: str | None = None) -> None:
        if not m.supervised:  # 가족 알림은 보호 대상 가족의 일만 모읍니다
            return
        self.s.add(
            Alert(id=uid("a"), member_id=m.id, title=title, amount=amount, status=status, emoji=emoji, request_id=request_id, at=clock.now())
        )

    def _sync_alert(self, req: ApprovalRequest) -> None:
        for a in self.s.scalars(select(Alert).where(Alert.request_id == req.id)):
            a.status = req.status

    def _notice(self, m: Member, req: ApprovalRequest, reason: str = "") -> None:
        self.s.add(
            Notice(
                id=uid("n"),
                member_id=m.id,
                request_id=req.id,
                status=req.status,
                title=req.title,
                amount=req.amount,
                reason=reason,
                created_at=clock.now(),
            )
        )

    def _who(self, m: Member) -> str:
        return f"{m.relation_label} {m.name}님"

    # ------------------------------------------------------------------ 사건과 주의 모드 (기획서 5.1)
    def start_caution_mode(
        self,
        member_id: str,
        kind: str = "sign",
        summary: str = "",
        detail: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        m = self.protected(member_id)
        now = clock.now()
        until = now + timedelta(hours=self.settings.caution_mode_hours)
        self.s.flush()
        started = self.s.execute(
            update(Member)
            .where(Member.id == m.id, (Member.caution_until.is_(None)) | (Member.caution_until <= now))
            .values(caution_until=until)
        )
        already = not bool(started.rowcount)
        if already:
            self.s.execute(update(Member).where(Member.id == m.id).values(caution_until=until))
        self.s.refresh(m)

        inc = self.active_incident(m.id)
        if already and inc is not None:
            inc.expires_at = until
        else:
            if inc is not None:
                inc.status = "closed"
                inc.ended_at = now
                inc.ended_by = "system"
            inc = Incident(id=uid("inc"), member_id=m.id, status="open", started_at=now, expires_at=until)
            self.s.add(inc)
            self.s.flush()
            self._protect(
                m,
                "주의 모드 시작",
                summary or f"{self.settings.caution_mode_hours}시간 동안 금융 행동을 보호해요",
                "주의",
                "amber",
                "⚠️",
            )
            self._alert(m, "주의 모드 시작", "caution_mode", "⚠️")

        item_summary = summary or ("새 위험 징후 감지 · 주의 모드 연장" if already else "위험 징후 감지 · 주의 모드 시작")
        self._add_incident_item(inc, kind, item_summary, detail)
        self.s.refresh(inc)
        self._emit(
            "caution_mode",
            f"{self._who(m)} 주의 모드가 {'연장' if already else '시작'}됐어요",
            member_id=m.id,
            active=True,
            caution_until=iso(until),
            incident_id=inc.id,
        )
        return {
            "status": "SUCCESS",
            "caution_mode": True,
            "extended": already,
            "caution_until": iso(until),
            "incident": self._incident_dict(inc),
        }

    def record_incident_item(
        self,
        member_id: str,
        kind: str,
        summary: str,
        detail: dict[str, Any] | None = None,
    ) -> IncidentItem | None:
        m = self.protected(member_id)
        if not self.is_caution_mode(m):
            return None
        inc = self.active_incident(m.id)
        if inc is None:
            return None
        return self._add_incident_item(inc, kind, summary, detail)

    def _add_incident_item(
        self,
        inc: Incident,
        kind: str,
        summary: str,
        detail: dict[str, Any] | None = None,
    ) -> IncidentItem:
        item = IncidentItem(
            id=uid("ev"),
            incident_id=inc.id,
            member_id=inc.member_id,
            kind=kind,
            summary=summary[:200],
            detail=detail or {},
            at=clock.now(),
        )
        self.s.add(item)
        self.s.flush()
        return item

    def release_caution_mode(self, member_id: str, reason: str = "보호자 해제") -> dict[str, Any]:
        m = self.protected(member_id)
        if not self.is_caution_mode(m):
            raise DomainError("not-caution", "주의 모드 상태가 아니에요.")
        self._end_caution_mode(m, reason, by="guardian")
        return {"status": "SUCCESS", "caution_mode": False}

    def _end_caution_mode(self, m: Member, reason: str, by: str = "guardian", alert: bool = True) -> None:
        now = clock.now()
        m.caution_until = None
        inc = self.active_incident(m.id)
        if inc is not None:
            self._add_incident_item(inc, "guardian" if by == "guardian" else "caution_mode", f"주의 모드 해제 ({reason})")
            inc.status = "closed"
            inc.ended_at = now
            inc.ended_by = by
        self._protect(m, "주의 모드 해제", reason, "해제", "green", "🔓")
        if alert:
            self._alert(m, "주의 모드 해제", "ok", "🔓")
        self._emit("caution_mode", f"{self._who(m)} 주의 모드를 해제했어요 ({reason})", member_id=m.id, active=False)

    # ------------------------------------------------------------------ 문자 수신과 판정 (기획서 5.2, 5.5)
    def receive_sms(
        self,
        member_id: str = "senior",
        *,
        kind: str | None = None,
        sender_phone: str | None = None,
        sender_name: str | None = None,
        body: str | None = None,
    ) -> dict[str, Any]:
        m = self.member(member_id)
        clean_body = (body or "").strip()
        if not clean_body:
            existing_normal = int(
                self.s.scalar(
                    select(func.count())
                    .select_from(SmsMessage)
                    .where(SmsMessage.member_id == m.id, SmsMessage.level == "low")
                )
                or 0
            )
            preset = resolve_preset(kind, existing_normal)
            phone = (sender_phone or preset.sender_phone).strip()
            name = (sender_name if sender_name is not None else preset.sender_name).strip()
            clean_body = preset.body
        else:
            phone = (sender_phone or "010-0000-0000").strip()
            name = (sender_name or "").strip()

        first_pass = assess_sms_rules(phone, clean_body, sender_name=name)
        verdict, rec = self.gw.llm.judge_sms(phone, clean_body, first_pass)
        self._integrate(rec)

        links = extract_links(clean_body)
        phones = extract_phones(clean_body, phone)
        msg = SmsMessage(
            id=uid("sms"),
            member_id=m.id,
            sender_name=name,
            sender_phone=phone,
            body=clean_body,
            level=verdict.level,
            reasons=list(verdict.reasons),
            explanation=verdict.explanation,
            rule_level=verdict.rule_level,
            source=verdict.source,
            links=links,
            phones=phones,
            at=clock.now(),
        )
        self.s.add(msg)
        self.s.flush()

        sender_label = name or phone
        if verdict.level == "danger" and m.supervised:
            reason_summary = ", ".join(verdict.reasons[:2]) if verdict.reasons else verdict.explanation
            summary = f"위험 문자 수신 ({sender_label}) · {reason_summary}"[:200]
            self.start_caution_mode(
                m.id,
                kind="sms",
                summary=summary,
                detail={
                    "sms_id": msg.id,
                    "sender_phone": phone,
                    "sender_name": name,
                    "level": verdict.level,
                    "reasons": list(verdict.reasons),
                    "explanation": verdict.explanation,
                },
            )
            self._alert(m, f"위험 의심 문자 ({sender_label})", "danger", "⚠️")
            g = self.guardian()
            self._integrate(
                self.gw.push.send(
                    g.name,
                    f"위험 문자 경고 · {self._who(m)}",
                    f"{sender_label} · {verdict.explanation}",
                    {"type": "sms", "member_id": m.id, "sms_id": msg.id, "level": verdict.level},
                )
            )

        if verdict.level == "danger":
            toast_msg = f"위험 의심 문자가 도착했어요 ({sender_label})"
        elif verdict.level == "caution":
            toast_msg = f"확인이 필요한 문자가 도착했어요 ({sender_label})"
        else:
            toast_msg = f"{sender_label} 문자가 도착했어요"
        self._emit(
            "sms",
            toast_msg,
            member_id=m.id,
            sms_id=msg.id,
            level=verdict.level,
            sender_phone=phone,
            sender_name=name,
        )

        caution = self.is_caution_mode(m)
        return {
            "status": "received",
            "message": self._sms_dict(msg),
            "verdict": verdict.to_dict(),
            "caution_mode": caution,
            "caution_until": iso(m.caution_until) if caution else None,
        }

    def sms_list(self, member_id: str = "senior") -> dict[str, Any]:
        m = self.member(member_id)
        rows = list(
            self.s.scalars(
                select(SmsMessage)
                .where(SmsMessage.member_id == m.id)
                .order_by(SmsMessage.at.desc(), SmsMessage.id.desc())
                .limit(MAX_LIST)
            )
        )
        return {
            "member_id": m.id,
            "messages": [self._sms_dict(x) for x in rows],
            "conversations": self._sms_conversations(rows),
        }

    # ------------------------------------------------------------------ 통화 세션 · 연결 신호 · 통화 분석 (기획서 5.3, 5.5)
    def active_call(self) -> CallSession | None:
        return self.s.scalars(
            select(CallSession)
            .where(CallSession.status.in_(ACTIVE_CALL_STATUSES))
            .order_by(CallSession.created_at.desc())
            .limit(1)
            .execution_options(populate_existing=True)
        ).first()

    def call_scripts(self) -> dict[str, Any]:
        return {"scripts": [script.to_dict() for script in CALL_SCRIPTS.values()]}

    def call_state(self) -> dict[str, Any]:
        active = self.active_call()
        rows = list(self.s.scalars(select(CallSession).order_by(CallSession.created_at.desc()).limit(MAX_LIST)))
        return {
            "active_call": self._call_dict(active) if active else None,
            "calls": [self._call_dict(c) for c in rows],
            "scripts": [script.to_dict() for script in CALL_SCRIPTS.values()],
        }

    def _resolve_call_participants(self, caller_id: str | None, callee_id: str | None) -> tuple[str, str]:
        caller = (caller_id or "senior").strip().lower()
        if caller not in VALID_CALL_PARTICIPANTS:
            raise DomainError("participant", f"알 수 없는 통화 참가자예요: {caller_id}", 400)
        if callee_id and callee_id.strip():
            callee = callee_id.strip().lower()
        elif caller in ("guardian", "counterpart"):
            callee = "senior"
        else:
            callee = "counterpart"
        if callee not in VALID_CALL_PARTICIPANTS:
            raise DomainError("participant", f"알 수 없는 통화 참가자예요: {callee_id}", 400)
        if caller == callee:
            raise DomainError("participant", "같은 참가자끼리는 통화할 수 없어요.", 400)
        return caller, callee

    def _resolve_peer_info(
        self,
        caller: str,
        callee: str,
        peer_phone: str | None,
        peer_name: str | None,
    ) -> tuple[str, str]:
        phone = (peer_phone or "").strip()
        name = (peer_name or "").strip()
        participants = {caller, callee}
        if "guardian" in participants:
            g = self.guardian()
            other_id = callee if caller == "guardian" else caller
            if caller == "guardian" and other_id in ("senior", "child"):
                m = self.member(other_id)
                name = name or f"{m.relation_label} {m.name}"
                phone = phone or "앱 안 통화"
            else:
                name = name or f"보호자 {g.name}"
                phone = phone or g.phone
            return phone, name

        if phone and not name:
            sms_match = self.s.scalars(
                select(SmsMessage).where(SmsMessage.sender_phone == phone).order_by(SmsMessage.at.desc()).limit(1)
            ).first()
            if sms_match and sms_match.sender_name:
                name = sms_match.sender_name
            else:
                for preset in SMS_PRESETS.values():
                    if preset.sender_phone == phone:
                        name = preset.sender_name
                        break
                if not name:
                    for script in CALL_SCRIPTS.values():
                        if script.caller_phone == phone:
                            name = script.caller_name
                            break
        if not phone:
            phone = CALL_SCRIPTS["phishing"].caller_phone
        if not name:
            name = "시연 상대"
        return phone, name

    def start_call(
        self,
        caller_id: str = "senior",
        callee_id: str | None = None,
        *,
        peer_phone: str | None = None,
        peer_name: str | None = None,
    ) -> dict[str, Any]:
        caller, callee = self._resolve_call_participants(caller_id, callee_id)
        participants = {caller, callee}
        # 분석 대상: 어르신·아이와 시연 상대의 통화만 분석합니다. 보호자와 가족의 통화는 분석하지 않습니다 (기획서 5.3, 지시서 4번).
        analyzed = ("counterpart" in participants) and bool(participants & {"senior", "child"})
        member_id = "senior" if "senior" in participants else ("child" if "child" in participants else None)
        phone, name = self._resolve_peer_info(caller, callee, peer_phone, peer_name)

        now = clock.now()
        # 이미 열려 있던 통화 세션이 있으면 먼저 종료합니다
        for open_call in self.s.scalars(select(CallSession).where(CallSession.status.in_(ACTIVE_CALL_STATUSES))):
            open_call.status = "ended"
            open_call.ended_at = now
            clear_call_buffer(open_call.id)

        call = CallSession(
            id=uid("call"),
            caller_id=caller,
            callee_id=callee,
            member_id=member_id,
            peer_name=name,
            peer_phone=phone,
            status="ringing",
            analyzed=analyzed,
            warning_level="low",
            warning_reasons=[],
            warning_explanation="",
            created_at=now,
        )
        self.s.add(call)
        self.s.flush()

        self._emit(
            "call",
            f"{name} ({phone}) 통화 발신 중",
            call_id=call.id,
            status=call.status,
            caller_id=caller,
            callee_id=callee,
            member_id=member_id,
            analyzed=analyzed,
            peer_phone=phone,
            peer_name=name,
        )
        return {"status": call.status, "call": self._call_dict(call)}

    def _get_call(self, call_id: str | None = None, *, create_if_missing: bool = False) -> CallSession:
        if call_id and call_id != "active":
            call = self.s.get(CallSession, call_id)
            if call is None:
                raise DomainError("call-missing", f"통화를 찾을 수 없어요: {call_id}", 404)
            return call
        active = self.active_call()
        if active is not None:
            return active
        if create_if_missing:
            started = self.start_call("senior", "counterpart")
            call = self.s.get(CallSession, started["call"]["id"])
            assert call is not None
            return call
        raise DomainError("call-missing", "진행 중인 통화를 찾을 수 없어요.", 404)

    def answer_call(self, call_id: str | None = None) -> dict[str, Any]:
        call = self._get_call(call_id)
        if call.status == "ended":
            raise DomainError("call-ended", "이미 종료된 통화예요.", 409)
        now = clock.now()
        call.status = "active"
        call.answered_at = call.answered_at or now
        self.s.flush()
        self._emit(
            "call",
            "",
            call_id=call.id,
            status=call.status,
            caller_id=call.caller_id,
            callee_id=call.callee_id,
            member_id=call.member_id,
            analyzed=call.analyzed,
        )
        return {"status": call.status, "call": self._call_dict(call)}

    def end_call(self, call_id: str | None = None) -> dict[str, Any]:
        call = self._get_call(call_id)
        now = clock.now()
        call.status = "ended"
        call.ended_at = call.ended_at or now
        clear_call_buffer(call.id)
        self.s.flush()
        self._emit(
            "call",
            "",
            call_id=call.id,
            status=call.status,
            caller_id=call.caller_id,
            callee_id=call.callee_id,
            member_id=call.member_id,
            analyzed=call.analyzed,
        )
        return {"status": call.status, "call": self._call_dict(call)}

    def relay_call_signal(
        self,
        call_id: str | None,
        *,
        signal_type: str = "offer",
        from_id: str | None = None,
        to_id: str | None = None,
        data: Any = None,
        sdp: str | None = None,
        candidate: Any = None,
    ) -> dict[str, Any]:
        """WebRTC ready / offer / answer / ICE 신호를 해석하지 않고 /api/v1/ws로 전달합니다 (기획서 5.3)."""
        if signal_type not in ("ready", "offer", "answer", "ice"):
            raise DomainError("signal-type", "허용되지 않는 통화 연결 신호예요.", 400)
        active = self.active_call()
        resolved_call_id = call_id or (active.id if active else "")
        payload = data if data is not None else ({"sdp": sdp, "type": signal_type} if sdp is not None else candidate)
        self._emit(
            "rtc_signal",
            "",
            call_id=resolved_call_id,
            signal_type=signal_type,
            from_id=from_id,
            to_id=to_id,
            data=payload,
        )
        return {"status": "relayed", "call_id": resolved_call_id, "signal_type": signal_type}

    def analyze_call_audio(
        self,
        call_id: str | None = None,
        *,
        audio_base64: str = "",
        audio_format: str = "wav",
    ) -> dict[str, Any]:
        """4초 음성 조각을 받아 음성인식(STT) 게이트웨이로 전사한 뒤 분석합니다.

        음성과 전사문 원문은 판정이 끝나면 저장하지 않으며, 음성인식이 실패하거나 빈 결과여도 멈추지 않습니다.
        """
        call = self._get_call(call_id, create_if_missing=True)
        if call.status == "ended":
            raise DomainError("call-ended", "이미 종료된 통화예요.", 409)
        if call.status == "ringing":
            call.status = "active"
            call.answered_at = call.answered_at or clock.now()
            self.s.flush()

        # 보호자와 가족의 통화는 분석하지 않습니다 (음성인식도 호출하지 않음).
        if not call.analyzed:
            return self._ignored_call_result(call)

        text, stt_rec = self.gw.stt.transcribe(audio_base64, audio_format)
        self._integrate(stt_rec)
        clean_text = (text or "").strip()
        if not clean_text:
            m = self.member(call.member_id) if call.member_id else None
            caution = self.is_caution_mode(m) if m is not None else False
            return {
                "status": "empty",
                "analyzed": True,
                "transcribed": False,
                "call": self._call_dict(call),
                "verdict": CallVerdict(level="low", explanation="인식된 음성이 없어요.").to_dict(),
                "caution_mode": caution,
                "caution_until": iso(m.caution_until) if (m is not None and caution) else None,
            }
        return self._analyze_call_text(call, clean_text)

    def analyze_call_transcript(
        self,
        call_id: str | None = None,
        *,
        text: str = "",
        speaker: str | None = None,
        is_partial: bool = False,
        conversation: list[str] | None = None,
        matched_keywords: list[str] | None = None,
        utterance_id: str | None = None,
        emit_caption: bool = True,
    ) -> dict[str, Any]:
        """실시간 음성인식 단어·발화 또는 시연 대본 문장을 2단계 AI+RAG 통화 분석에 넣습니다.

        1단계: OpenRouter `google/gemini-3.8-flash` (low) + RAG로 매 단어·발화의 위험 표현(예제 외 신종 상황 포함)을 분석
        2단계: 1단계 경고가 올라오면 OpenAI `gpt-6.2-sol` (low) + RAG로 통화 시작부터 현재까지의 전체 내역을 분석해
               보이스피싱인지 친구끼리 하는 장난인지 최종 판정하고 위험(danger)일 때만 경고를 띄웁니다.
        전사문·대화 원문은 판정이 끝나면 DB/로그에 저장하지 않고 메모리 버퍼는 통화 종료 시 즉시 삭제합니다 (기획서 5.1).
        """
        call = self._get_call(call_id, create_if_missing=True)
        if call.status == "ended":
            raise DomainError("call-ended", "이미 종료된 통화예요.", 409)
        if call.status == "ringing":
            call.status = "active"
            call.answered_at = call.answered_at or clock.now()
            self.s.flush()

        if not call.analyzed:
            return self._ignored_call_result(call)

        clean_text = (text or "").strip()
        clean_turns = [t.strip() for t in (conversation or []) if isinstance(t, str) and t.strip()]
        if not clean_text and clean_turns:
            clean_text = clean_turns[-1]
        if not clean_text:
            m = self.member(call.member_id) if call.member_id else None
            caution = self.is_caution_mode(m) if m is not None else False
            return {
                "status": "empty",
                "analyzed": True,
                "call": self._call_dict(call),
                "verdict": CallVerdict(level="low", explanation="분석할 문장이 비어 있어요.").to_dict(),
                "caution_mode": caution,
                "caution_until": iso(m.caution_until) if (m is not None and caution) else None,
            }
        return self._analyze_call_text(
            call,
            clean_text,
            speaker=speaker,
            is_partial=is_partial,
            client_conversation=clean_turns or None,
            utterance_id=(utterance_id or "").strip() or None,
            emit_caption=emit_caption,
            matched_keywords=[k.strip() for k in (matched_keywords or []) if isinstance(k, str) and k.strip()],
        )

    def _ignored_call_result(self, call: CallSession) -> dict[str, Any]:
        m = self.member(call.member_id) if call.member_id else None
        caution = self.is_caution_mode(m) if m is not None else False
        return {
            "status": "ignored",
            "analyzed": False,
            "call": self._call_dict(call),
            "verdict": CallVerdict(level="low", explanation="보호자·가족 통화는 분석하지 않아요.").to_dict(),
            "caution_mode": caution,
            "caution_until": iso(m.caution_until) if (m is not None and caution) else None,
        }

    def _apply_call_verdict(
        self,
        call: CallSession,
        verdict: CallVerdict,
        *,
        utterance_id: str | None = None,
    ) -> bool:
        m = self.member(call.member_id) if call.member_id else None
        peer_label = call.peer_name or call.peer_phone or "시연 상대"

        if verdict.level == "danger":
            call.warning_level = "danger"
            call.warning_reasons = list(verdict.reasons)
            call.warning_explanation = verdict.explanation
            self.s.flush()

            should_notify = True if utterance_id is None else _mark_utterance_warned(call.id, utterance_id)
            if should_notify:
                if m is not None and m.supervised:
                    reason_summary = ", ".join(verdict.reasons[:2]) if verdict.reasons else verdict.explanation
                    summary = f"위험 통화 감지 ({peer_label}) · {reason_summary}"[:200]
                    self.start_caution_mode(
                        m.id,
                        kind="call",
                        summary=summary,
                        detail={
                            "call_id": call.id,
                            "peer_phone": call.peer_phone,
                            "peer_name": call.peer_name,
                            "level": verdict.level,
                            "reasons": list(verdict.reasons),
                            "explanation": verdict.explanation,
                        },
                    )
                    self._alert(m, f"보이스피싱 의심 통화 경고 ({peer_label})", "danger", "🚨")
                    g = self.guardian()
                    self._integrate(
                        self.gw.push.send(
                            g.name,
                            f"긴급 통화 경고 · {self._who(m)}",
                            verdict.explanation,
                            {"type": "call_warning", "member_id": m.id, "call_id": call.id, "level": verdict.level},
                        )
                    )

                self._emit(
                    "call_warning",
                    verdict.explanation,
                    member_id=m.id if m is not None else None,
                    call_id=call.id,
                    level=verdict.level,
                    reasons=list(verdict.reasons),
                    explanation=verdict.explanation,
                )
            return should_notify

        if verdict.level == "caution" and call.warning_level == "low":
            call.warning_level = "caution"
            call.warning_reasons = list(verdict.reasons)
            call.warning_explanation = verdict.explanation
            self.s.flush()
        return False

    def _fast_call_verdict(self, rolling_text: str) -> CallVerdict:
        """네트워크 호출 없이 규칙 1차 + 로컬 하이브리드 RAG로 수 밀리초 안에 즉시 위험도를 판정합니다."""
        first_pass = assess_call_rules(rolling_text)
        if first_pass.level == "danger" or self.gw.rag is None:
            return first_pass
        rag = self.gw.rag.retrieve_and_assess(rolling_text, channel="call", top_k=self.settings.rag_top_k)
        if not rag.index_ready:
            return first_pass
        return _attach_rag_metadata(
            replace(first_pass, rule_level=first_pass.level, source="rule", cached=False),
            rag,
            channel="call",
            upgrade_level=True,
            elevated_source="rag",
        )

    def prepare_call_audio_stream(self, call_id: str | None = None) -> dict[str, Any]:
        """실시간 오디오 스트림 WebSocket 연결 시 통화 세션과 분석 대상을 검증합니다."""
        call = self._get_call(call_id, create_if_missing=False)
        if call.status == "ended":
            raise DomainError("call-ended", "이미 종료된 통화예요.", 409)
        if not call.analyzed:
            return {"status": "ignored", "analyzed": False, "call_id": call.id}
        if call.status == "ringing":
            call.status = "active"
            call.answered_at = call.answered_at or clock.now()
            self.s.flush()
        return {"status": "ready", "analyzed": True, "call_id": call.id}

    def record_stt_integration(self, stt_rec: IntegrationRecord) -> None:
        self._integrate(stt_rec)

    def _has_two_stage_ai(self) -> bool:
        return (self.gw.call_judge is not None) or isinstance(self.gw.call_screener, OpenRouterCallScreenerGateway)

    def _run_two_stage_call_analysis(
        self,
        latest_text: str,
        full_transcript: str,
        *,
        recent_turns: list[str] | None = None,
        speaker: str | None = None,
        new_words: str | None = None,
    ) -> tuple[CallVerdict, dict[str, Any], bool]:
        """1단계(Flash 3.8 low + RAG) 위험 단어 스크리닝 → 위험 시 2단계(GPT-6.2 Sol low + RAG) 전체 통화 판정."""
        resolved_speaker = speaker or "remote"
        is_mock_screener = isinstance(self.gw.call_screener, MockCallScreenerGateway)
        stage1_rules = None if is_mock_screener else assess_call_rules(latest_text)
        screening, screen_rec = self.gw.call_screener.screen_utterance(
            latest_text,
            speaker=resolved_speaker,
            recent_context=recent_turns,
            new_words=new_words,
            first_pass=stage1_rules,
        )
        self._integrate(screen_rec)

        if not screening.escalate:
            rule_lvl = stage1_rules.level if stage1_rules is not None else assess_call_rules(latest_text).level
            safe_verdict = CallVerdict(
                level="low",
                reasons=[],
                explanation="사기 의심 징후가 없는 일반 통화예요.",
                rule_level=rule_lvl,
                source=screening.source,
                cached=screening.cached,
                rag_score=screening.rag_score,
            )
            return safe_verdict, screening.to_dict(), False

        # 2단계: 1단계 AI 경고를 받은 경우 전체 통화 내역(full_transcript)을 메인 AI + RAG로 정밀 분석합니다.
        full_first_pass = assess_call_rules(full_transcript)
        if self.gw.call_judge is not None:
            verdict, judge_rec = self.gw.call_judge.judge_call_full(
                full_transcript,
                screening=screening,
                first_pass=full_first_pass,
            )
        else:
            verdict, judge_rec = self.gw.llm.judge_call(full_transcript, full_first_pass)
        self._integrate(judge_rec)
        return verdict, screening.to_dict(), True

    def process_call_stream_caption(
        self,
        call_id: str,
        *,
        text: str,
        utterance_id: str,
        is_final: bool,
        stt_rec: IntegrationRecord | None = None,
    ) -> dict[str, Any]:
        """실시간 스트리밍 1단계: 자막 즉시 송출 + (모의 모드일 때 규칙/RAG 초고속 판정, 실 AI 모드일 때 2단계 AI 위임)."""
        call = self._get_call(call_id, create_if_missing=False)
        if call.status == "ended":
            return {"status": "ended", "analyzed": False, "call_id": call.id, "level": "low", "needs_llm": False}
        if not call.analyzed:
            return {"status": "ignored", "analyzed": False, "call_id": call.id, "level": "low", "needs_llm": False}
        if stt_rec is not None:
            self._integrate(stt_rec)

        clean_text = (text or "").strip()
        if not clean_text:
            return {"status": "empty", "analyzed": True, "call_id": call.id, "level": "low", "needs_llm": False}

        # 실시간 자막을 LLM 대기 없이 즉시 브로드캐스트합니다(원문은 저장하지 않음).
        self._emit(
            "call_caption",
            clean_text,
            call_id=call.id,
            utterance_id=utterance_id,
            partial=not is_final,
        )

        rolling_text = (
            _push_call_utterance(call.id, clean_text, utterance_id=utterance_id)
            if is_final
            else _peek_call_rolling(call.id, clean_text)
        )
        if self._has_two_stage_ai():
            # 실 AI 2단계 파이프라인이 켜져 있으면 장난 오탐 방지를 위해 규칙 단독 경고 대신 1차→2차 AI 정밀 판정에 맡깁니다.
            return {
                "status": "analyzed",
                "analyzed": True,
                "call_id": call.id,
                "utterance_id": utterance_id,
                "partial": not is_final,
                "level": call.warning_level,
                "explanation": call.warning_explanation or "실시간 AI 분석 중이에요.",
                "reasons": list(call.warning_reasons or []),
                "rolling_text": rolling_text,
                "needs_llm": True,
            }

        fast_verdict = self._fast_call_verdict(rolling_text)
        self._apply_call_verdict(call, fast_verdict, utterance_id=utterance_id)

        return {
            "status": "analyzed",
            "analyzed": True,
            "call_id": call.id,
            "utterance_id": utterance_id,
            "partial": not is_final,
            "level": fast_verdict.level,
            "explanation": fast_verdict.explanation,
            "reasons": list(fast_verdict.reasons),
            "rolling_text": rolling_text,
            "needs_llm": is_final,
        }

    def refine_call_stream_with_llm(
        self,
        call_id: str,
        *,
        rolling_text: str,
        utterance_id: str,
    ) -> dict[str, Any]:
        """실시간 스트리밍 2단계: 2단계 AI+RAG(또는 기존 LLM+RAG) 정밀 판정을 비동기로 수행합니다."""
        call = self._get_call(call_id, create_if_missing=False)
        if call.status == "ended" or not call.analyzed:
            return {"status": "skipped", "call_id": call.id, "level": "low"}
        clean_rolling = (rolling_text or "").strip()
        if not clean_rolling:
            return {"status": "empty", "call_id": call.id, "level": "low"}

        if self._has_two_stage_ai():
            lines = [ln.strip() for ln in clean_rolling.splitlines() if ln.strip()]
            latest = lines[-1] if lines else clean_rolling
            verdict, _, _ = self._run_two_stage_call_analysis(
                latest,
                clean_rolling,
                recent_turns=lines[-6:],
                speaker="remote",
            )
        else:
            first_pass = assess_call_rules(clean_rolling)
            verdict, llm_rec = self.gw.llm.judge_call(clean_rolling, first_pass)
            self._integrate(llm_rec)

        self._apply_call_verdict(call, verdict, utterance_id=utterance_id)
        return {
            "status": "refined",
            "call_id": call.id,
            "utterance_id": utterance_id,
            "level": verdict.level,
            "explanation": verdict.explanation,
            "reasons": list(verdict.reasons),
        }

    def _analyze_call_text(
        self,
        call: CallSession,
        clean_text: str,
        *,
        speaker: str | None = None,
        is_partial: bool = False,
        client_conversation: list[str] | None = None,
        utterance_id: str | None = None,
        emit_caption: bool = True,
        matched_keywords: list[str] | None = None,
    ) -> dict[str, Any]:
        # 전체 통화 내역(메모리 전용, 통화 종료 시 즉시 삭제)을 최신 상태로 갱신합니다.
        full_transcript, recent_turns, new_words = _sync_call_history(
            call.id,
            clean_text,
            speaker=speaker,
            utterance_id=utterance_id,
            is_partial=is_partial,
            client_conversation=client_conversation,
        )
        verdict, screening_dict, stage2_invoked = self._run_two_stage_call_analysis(
            clean_text,
            full_transcript,
            recent_turns=recent_turns,
            speaker=speaker,
            new_words=new_words,
        )

        self._apply_call_verdict(call, verdict, utterance_id=utterance_id)

        # 통화 화면 "실시간 자막"용으로 인식된 문장을 실시간 채널로만 흘려보내고 저장하지 않습니다 (경고 이벤트 뒤에 보냄).
        if emit_caption:
            self._emit("call_caption", clean_text, call_id=call.id)

        m = self.member(call.member_id) if call.member_id else None
        caution = self.is_caution_mode(m) if m is not None else False
        return {
            "status": "analyzed",
            "analyzed": True,
            "call": self._call_dict(call),
            "verdict": verdict.to_dict(),
            "screening": screening_dict,
            "stage2_invoked": stage2_invoked,
            "matched_keywords": matched_keywords or [],
            "caution_mode": caution,
            "caution_until": iso(m.caution_until) if (m is not None and caution) else None,
        }

    # ------------------------------------------------------------------ 송금 + AI FDS
    def resolve_recipient(self, m: Member, contact_id: str | None, new_account: dict[str, Any] | None) -> Recipient:
        if contact_id:
            c = next((c for c in m.contacts if c.id == contact_id), None)
            if c is None:
                raise DomainError("recipient", "받는 분을 찾을 수 없어요.")
            return Recipient(c.name, c.relation, c.bank, c.account_digits, False, c.id)
        if not new_account:
            raise DomainError("recipient", "받는 분을 선택해 주세요.")
        digits = digits_only(new_account.get("number"))
        name = str(new_account.get("name") or "").strip()
        bank = str(new_account.get("bank") or "").strip()
        if bank not in BANKS:
            raise DomainError("bank", "은행을 선택해 주세요.")
        if not 10 <= len(digits) <= 14:
            raise DomainError("account", "계좌번호는 숫자 10~14자리로 입력해 주세요.")
        if not name:
            raise DomainError("name", "받는 분 이름을 입력해 주세요.")
        known = next((c for c in m.contacts if c.account_digits == digits), None)
        if known:
            return Recipient(known.name, known.relation, known.bank, digits, False, known.id)
        return Recipient(name[:20], "새 계좌", bank, digits, self.is_new_recipient(m, digits))

    def _payee_account(self, digits: str) -> Account | None:
        payee = self.s.scalars(select(Account).where(Account.digits == digits)).first()
        if payee is not None and payee.status != "active":
            raise DomainError("cancelled", "해지된 계좌로는 보낼 수 없어요.")
        return payee

    def _validate_transfer(self, m: Member, draft: dict[str, Any]) -> tuple[Recipient, int]:
        if self.is_frozen(m):
            raise DomainError("frozen", "계좌가 동결되어 있어 보낼 수 없어요.")
        recipient = self.resolve_recipient(m, draft.get("contact_id"), draft.get("new_account"))
        if any(a.digits == recipient.digits for a in m.accounts):
            raise DomainError("recipient", "내 계좌로는 보낼 수 없어요.")
        self._payee_account(recipient.digits)
        amount = draft.get("amount")
        if not isinstance(amount, int) or isinstance(amount, bool) or amount <= 0:
            raise DomainError("amount", "1원 이상 금액을 입력해 주세요.")
        if amount > MAX_AMOUNT:
            raise DomainError("amount", f"한 번에 {won(MAX_AMOUNT)}까지 보낼 수 있어요.")
        if amount > self.primary(m).balance:
            raise DomainError("balance", "잔액보다 큰 금액은 보낼 수 없어요.")
        return recipient, amount

    def _risk(self, m: Member, recipient: Recipient, amount: int) -> RiskResult:
        ctx = TransferContext(
            amount=amount,
            is_new=recipient.is_new,
            hour=clock.local_hour(),
            avg_transfer=self.avg_transfer(m),
            spent_today=self.spent_today(m),
            daily_limit=m.daily_limit,
            approval_threshold=m.approval_threshold,
            recent_attempts=self.recent_attempts(m),
            sleep_guard=m.sleep_guard,
        )
        history, fingerprint = self.training_history(m)
        detector = self.fds.detector(m.id, history, fingerprint)
        risk = self.fds.assess(ctx, detector)
        if not m.supervised:
            # 보호자 본인은 확인해 줄 사람이 없으므로 위험도만 알려 주고 본인이 판단합니다
            risk = replace(risk, needs_approval=False)
        return risk

    def _incident_context(self, inc: Incident | None, *, trim_count: int = 0) -> list[dict[str, Any]]:
        if inc is None:
            return []
        items = inc.items[:-trim_count] if trim_count > 0 else inc.items
        return [{"kind": item.kind, "summary": item.summary, "at": iso(item.at)} for item in items]

    def _generate_question(self, m: Member, action_kind: str):
        inc = self.active_incident(m.id)
        ctx = self._incident_context(inc)
        fallback = preset_question(action_kind, ctx)
        question, rec = self.gw.llm.generate_question(action_kind, ctx, fallback)
        self._integrate(rec)
        return question

    def get_confirmation_question(self, member_id: str, action_kind: str, amount: int | None = None) -> dict[str, Any]:
        if action_kind not in VALID_ACTION_KINDS:
            raise DomainError("action", f"알 수 없는 금융 행동이에요: {action_kind}")
        m = self.member(member_id)
        caution = m.supervised and self.is_caution_mode(m)
        needs_q = caution
        if caution and action_kind == "transfer" and amount is not None:
            needs_q = amount > self.avg_transfer(m)
        if not needs_q:
            return {"needs_question": False, "caution_mode": caution, "question": None}
        q = self._generate_question(m, action_kind)
        return {"needs_question": True, "caution_mode": True, "question": q.to_dict()}

    def _judge_caution_action(
        self,
        m: Member,
        action_kind: str,
        action_summary: str,
        answer: str,
        *,
        fds_risk: RiskResult | None = None,
        confirmed: bool = False,
    ) -> tuple[SmsVerdict, int, bool]:
        clean_ans = (answer or "").strip()
        inc = self.active_incident(m.id)
        already_logged = (
            confirmed
            and inc is not None
            and len(inc.items) >= 3
            and inc.items[-3].kind == "action"
            and inc.items[-3].summary == action_summary
            and inc.items[-2].kind == "answer"
            and inc.items[-2].detail.get("action_kind") == action_kind
            and inc.items[-2].detail.get("answer") == clean_ans
            and inc.items[-1].kind == "judgment"
            and inc.items[-1].detail.get("action_kind") == action_kind
        )
        ctx = self._incident_context(inc, trim_count=3 if already_logged else 0)
        first_pass, score = assess_caution_action_rules(
            action_kind, action_summary, clean_ans, ctx, fds_risk=fds_risk
        )
        verdict, llm_rec = self.gw.llm.judge_incident(action_kind, action_summary, clean_ans, ctx, first_pass)
        self._integrate(llm_rec)

        caution_confirmed = already_logged and inc is not None and inc.items[-1].detail.get("level") == "caution"

        if not already_logged:
            self.record_incident_item(m.id, "action", action_summary, {"action_kind": action_kind})
            self.record_incident_item(
                m.id,
                "answer",
                f"확인 질문 응답: {clean_ans}",
                {"action_kind": action_kind, "answer": clean_ans},
            )
            self.record_incident_item(
                m.id,
                "judgment",
                f"{action_summary} 판정 {verdict.level} · {verdict.explanation}",
                {
                    "action_kind": action_kind,
                    "level": verdict.level,
                    "reasons": list(verdict.reasons),
                    "explanation": verdict.explanation,
                    "source": verdict.source,
                },
            )
        elif confirmed and verdict.level == "caution":
            self.record_incident_item(
                m.id,
                "action",
                f"본인이 경고를 확인하고 {action_summary} 진행",
                {"action_kind": action_kind, "confirmed": True},
            )
        return verdict, score, caution_confirmed

    def assess_transfer(self, member_id: str, draft: dict[str, Any]) -> dict[str, Any]:
        m = self.member(member_id)
        recipient, amount = self._validate_transfer(m, draft)
        risk = self._risk(m, recipient, amount)
        avg = self.avg_transfer(m)
        needs_question = m.supervised and self.is_caution_mode(m) and amount > avg
        return {
            "recipient": recipient.to_dict(),
            "amount": amount,
            "avg_transfer": avg,
            "needs_question": needs_question,
            "risk": risk.to_dict(),
        }

    def submit_transfer(self, member_id: str, draft: dict[str, Any], force_approval: bool = False) -> dict[str, Any]:
        m = self.member(member_id)
        recipient, amount = self._validate_transfer(m, draft)
        risk = self._risk(m, recipient, amount)
        confirmed = bool(draft.get("confirmed"))
        answer = str(draft.get("question_answer") or "").strip()

        is_monitored = m.supervised and self.is_caution_mode(m) and amount > self.avg_transfer(m)
        if is_monitored and not force_approval:
            if not answer:
                q = self._generate_question(m, "transfer")
                return {
                    "status": "question",
                    "amount": amount,
                    "recipient": recipient.to_dict(),
                    "question": q.to_dict(),
                    "caution_mode": True,
                }
            verdict, score, caution_confirmed = self._judge_caution_action(
                m,
                "transfer",
                f"{recipient.name}님께 {won(amount)} 송금 시도",
                answer,
                fds_risk=risk,
                confirmed=confirmed,
            )
            over_threshold = amount >= m.approval_threshold
            sleep_window = risk.sleep_window
            forced_hold = over_threshold or sleep_window
            needs_approval = (verdict.level == "danger") or forced_hold
            risk_dict = build_risk_dict_from_verdict(verdict, score, needs_approval=needs_approval, fds_risk=risk)
            if forced_hold:
                hold_reasons: list[str] = []
                if over_threshold:
                    hold_reasons.append(f"보호자 확인 금액({won(m.approval_threshold)}) 이상이라 보호자 확인이 필요해요")
                if sleep_window:
                    hold_reasons.append("수면 안심 시간(23:00~06:00)이라 보호자 확인이 필요해요")
                combined_reasons = list(risk_dict["reasons"])
                for hr in hold_reasons:
                    if hr not in combined_reasons:
                        combined_reasons.append(hr)
                risk_dict["reasons"] = combined_reasons
                risk_dict["signals"] = [
                    {"id": f"inc-{idx + 1}", "label": reason, "weight": 20}
                    for idx, reason in enumerate(combined_reasons)
                ]
                risk_dict["explanation"] = f"{' · '.join(hold_reasons)} · {verdict.explanation}"
            if verdict.level == "caution" and not needs_approval and not caution_confirmed:
                return {
                    "status": "caution",
                    "amount": amount,
                    "recipient": recipient.to_dict(),
                    "risk": risk_dict,
                    "verdict": verdict.to_dict(),
                }
            self.s.add(
                RiskAssessment(
                    id=uid("as"),
                    member_id=m.id,
                    at=clock.now(),
                    amount=amount,
                    recipient=recipient.name,
                    is_new=recipient.is_new,
                    score=risk_dict["score"],
                    level=risk_dict["level"],
                    signals=risk_dict["signals"],
                    needs_approval=needs_approval,
                    anomaly_score=risk.anomaly.decision if risk.anomaly else None,
                )
            )
            if needs_approval:
                req = self._create_request(
                    m,
                    "transfer",
                    {"recipient": recipient.to_dict()},
                    title=f"{recipient.name}님께 송금",
                    amount=amount,
                    detail=f"{recipient.bank} {recipient.number}" + (" · 처음 보내는 계좌" if recipient.is_new else ""),
                    risk=risk_dict,
                )
                return {"status": "pending", "request": self._request_dict(req), "risk": risk_dict, "verdict": verdict.to_dict()}
            self._do_transfer(m, recipient, amount)
            self._emit("transfer", f"{self._who(m)}이 {recipient.name}님께 {won(amount)}을 보냈어요", member_id=m.id)
            return {
                "status": "done",
                "amount": amount,
                "recipient": recipient.to_dict(),
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }

        # 주의(caution) 단계: 경고와 쉬운 설명을 보여 주고 본인이 확인하면 진행합니다 (기획서 5.5)
        if m.supervised and not risk.needs_approval and not force_approval and risk.level == "caution" and not confirmed:
            return {"status": "caution", "amount": amount, "recipient": recipient.to_dict(), "risk": risk.to_dict()}

        self.s.add(
            RiskAssessment(
                id=uid("as"),
                member_id=m.id,
                at=clock.now(),
                amount=amount,
                recipient=recipient.name,
                is_new=recipient.is_new,
                score=risk.score,
                level=risk.level,
                signals=risk.to_dict()["signals"],
                needs_approval=risk.needs_approval,
                anomaly_score=risk.anomaly.decision if risk.anomaly else None,
            )
        )

        if m.supervised and self.is_caution_mode(m):
            self.record_incident_item(
                m.id,
                "action",
                f"{recipient.name}님께 {won(amount)} 송금 시도",
                {"amount": amount, "recipient": recipient.to_dict()},
            )
            self.record_incident_item(
                m.id,
                "judgment",
                f"송금 판정 {risk.level} ({risk.score}점) · {risk.explanation}",
                risk.to_dict(),
            )

        if risk.needs_approval or force_approval:
            req = self._create_request(
                m,
                "transfer",
                {"recipient": recipient.to_dict()},
                title=f"{recipient.name}님께 송금",
                amount=amount,
                detail=f"{recipient.bank} {recipient.number}" + (" · 처음 보내는 계좌" if recipient.is_new else ""),
                risk=risk.to_dict(),
            )
            return {"status": "pending", "request": self._request_dict(req), "risk": risk.to_dict()}

        self._do_transfer(m, recipient, amount)
        self._emit("transfer", f"{self._who(m)}이 {recipient.name}님께 {won(amount)}을 보냈어요", member_id=m.id)
        return {"status": "done", "amount": amount, "recipient": recipient.to_dict(), "risk": risk.to_dict()}

    def _do_transfer(self, m: Member, recipient: Recipient, amount: int, alert: bool = True) -> None:
        acct = self.primary(m)
        payee = self._payee_account(recipient.digits)
        self._debit(acct, amount)
        if recipient.is_new and not any(c.account_digits == recipient.digits for c in m.contacts):
            m.contacts.append(
                Contact(
                    id=uid("c"),
                    name=recipient.name,
                    relation="최근 보냄",
                    bank=recipient.bank,
                    account_digits=recipient.digits,
                    sort_order=len(m.contacts),
                )
            )
        self._log(
            m,
            kind="out",
            title=f"{recipient.name}님께 송금",
            desc="송금",
            amount=-amount,
            emoji="💸",
            category="transfer",
            counterparty=recipient.digits,
        )
        self._integrate(self.gw.open_banking.transfer(m.name, acct.number, recipient.bank, recipient.number, amount))
        if alert:
            self._alert(m, f"{recipient.name}님께 송금", "ok", "💸", amount)
        if payee is not None:
            self._deposit(payee, m, amount)

    def _debit(self, acct: Account, amount: int) -> None:
        debited = self.s.execute(
            update(Account)
            .where(Account.id == acct.id, Account.withdrawal_blocked.is_(False), Account.balance >= amount)
            .values(balance=Account.balance - amount)
        )
        self.s.refresh(acct)
        if not debited.rowcount:
            if acct.withdrawal_blocked:
                raise DomainError("frozen", "출금이 정지된 계좌예요.")
            raise DomainError("balance", "잔액이 부족해요.")

    def _deposit(self, acct: Account, sender: Member, amount: int) -> None:
        """핑거벨 안의 계좌로 보낸 돈을 받는 사람 계좌에 넣습니다 (예: 보호자가 아이에게 보낸 용돈)."""
        if acct.status != "active":
            raise DomainError("cancelled", "해지된 계좌로는 입금할 수 없어요.")
        self.s.flush()
        credited = self.s.execute(
            update(Account)
            .where(Account.id == acct.id, Account.status == "active")
            .values(balance=Account.balance + amount)
        )
        if not credited.rowcount:
            raise DomainError("cancelled", "해지된 계좌로는 입금할 수 없어요.")
        self.s.refresh(acct)
        owner = acct.member
        self._log(
            owner,
            kind="in",
            title=f"{sender.name}님이 보냄",
            desc="입금",
            amount=amount,
            emoji="💌",
            category="deposit",
            counterparty=self.primary(sender).digits,
        )
        # 보호자가 받는 돈은 보낸 가족의 송금 알림으로 이미 알게 됩니다
        if owner.supervised:
            self._emit("deposit", f"{sender.name}님이 {won(amount)}을 보냈어요", member_id=owner.id)

    # ------------------------------------------------------------------ 적금·예금 만기 전 해지 & 대출 (기획서 5.4, 5.5, 5.6)
    def cancel_savings(
        self,
        member_id: str,
        account_id: str,
        *,
        question_answer: str | None = None,
        confirmed: bool = False,
    ) -> dict[str, Any]:
        m = self.member(member_id)
        acct = self.s.get(Account, account_id)
        if acct is None or acct.member_id != m.id:
            raise DomainError("account", "계좌를 찾을 수 없어요.", 404)
        if acct.kind not in ("SAVINGS", "DEPOSIT"):
            raise DomainError("account-kind", "입출금 계좌는 만기 전 해지 대상이 아니에요.")
        if acct.status != "active":
            raise DomainError("cancelled", "이미 해지된 계좌예요.", 409)
        if self.is_frozen(m) or acct.withdrawal_blocked:
            raise DomainError("frozen", "계좌가 동결되어 해지할 수 없어요.")

        calc = calculate_savings_cancellation(
            acct.balance,
            acct.interest_rate,
            acct.early_cancel_rate,
            accrued_interest=acct.accrued_interest,
        )
        if not (m.supervised and self.is_caution_mode(m)):
            self._do_cancel_savings(m, acct, calc)
            self._emit("savings_cancel", f"{self._who(m)}이 {acct.name}을 만기 전 해지했어요", member_id=m.id, account_id=acct.id)
            return {
                "status": "done",
                "account": self._account_dict(acct),
                "calculation": calc.to_dict(),
            }

        answer = (question_answer or "").strip()
        if not answer:
            q = self._generate_question(m, "savings_cancel")
            return {
                "status": "question",
                "account": self._account_dict(acct),
                "calculation": calc.to_dict(),
                "question": q.to_dict(),
                "caution_mode": True,
            }

        verdict, score, caution_confirmed = self._judge_caution_action(
            m,
            "savings_cancel",
            f"{acct.name} 만기 전 해지 시도 ({won(calc.payout_amount)})",
            answer,
            confirmed=confirmed,
        )
        needs_approval = verdict.level == "danger"
        risk_dict = build_risk_dict_from_verdict(verdict, score, needs_approval=needs_approval)
        if verdict.level == "caution" and not caution_confirmed:
            return {
                "status": "caution",
                "account": self._account_dict(acct),
                "calculation": calc.to_dict(),
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }
        if needs_approval:
            req = self._create_request(
                m,
                "savings_cancel",
                {"account_id": acct.id, "account_name": acct.name, "calculation": calc.to_dict()},
                title=f"{acct.name} 만기 전 해지",
                amount=calc.payout_amount,
                detail=f"원금 {won(calc.principal)} · 줄어드는 이자 {won(calc.reduced_interest)}",
                risk=risk_dict,
            )
            return {
                "status": "pending",
                "request": self._request_dict(req),
                "account": self._account_dict(acct),
                "calculation": calc.to_dict(),
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }

        self._do_cancel_savings(m, acct, calc)
        self._emit("savings_cancel", f"{self._who(m)}이 {acct.name}을 만기 전 해지했어요", member_id=m.id, account_id=acct.id)
        return {
            "status": "done",
            "account": self._account_dict(acct),
            "calculation": calc.to_dict(),
            "risk": risk_dict,
            "verdict": verdict.to_dict(),
        }

    def _do_cancel_savings(
        self,
        m: Member,
        acct: Account,
        calc: SavingsCancelCalculation,
        alert: bool = True,
    ) -> None:
        if acct.withdrawal_blocked:
            raise DomainError("frozen", "출금이 정지된 계좌예요.")
        self.s.flush()
        claimed = self.s.execute(
            update(Account)
            .where(
                Account.id == acct.id,
                Account.member_id == m.id,
                Account.kind.in_(("SAVINGS", "DEPOSIT")),
                Account.status == "active",
                Account.withdrawal_blocked.is_(False),
            )
            .values(balance=0, accrued_interest=0, status="cancelled")
        )
        if not claimed.rowcount:
            self.s.refresh(acct)
            if acct.withdrawal_blocked:
                raise DomainError("frozen", "출금이 정지된 계좌예요.")
            raise DomainError("cancelled", "이미 해지된 계좌예요.", 409)
        self.s.refresh(acct)

        to_acct = self.primary(m)
        self.s.execute(
            update(Account)
            .where(Account.id == to_acct.id)
            .values(balance=Account.balance + calc.payout_amount)
        )
        self.s.refresh(to_acct)
        self._log(
            m,
            kind="in",
            title=f"{acct.name} 만기 전 해지",
            desc=f"이자 {won(calc.reduced_interest)} 감소",
            amount=calc.payout_amount,
            emoji="🏦",
            category="deposit",
        )
        self._integrate(
            self.gw.open_banking.cancel_savings(
                m.name,
                acct.number,
                to_acct.number,
                calc.payout_amount,
                calc.reduced_interest,
            )
        )
        if alert:
            self._alert(m, f"{acct.name} 만기 전 해지", "ok", "🏦", calc.payout_amount)

    def loan_quote(self, amount: int) -> dict[str, Any]:
        if not isinstance(amount, int) or isinstance(amount, bool) or not LOAN_PRODUCT.min_amount <= amount <= LOAN_PRODUCT.max_limit:
            raise DomainError(
                "amount",
                f"대출 금액은 {won(LOAN_PRODUCT.min_amount)}~{won(LOAN_PRODUCT.max_limit)} 사이로 입력해 주세요.",
            )
        return {
            "product": LOAN_PRODUCT.to_dict(),
            "quote": calculate_loan_repayment(amount).to_dict(),
        }

    def check_loan_limit(
        self,
        member_id: str,
        *,
        question_answer: str | None = None,
        confirmed: bool = False,
    ) -> dict[str, Any]:
        m = self.member(member_id)
        sample_quote = calculate_loan_repayment(5_000_000).to_dict()
        if not (m.supervised and self.is_caution_mode(m)):
            return {
                "status": "done",
                "product": LOAN_PRODUCT.to_dict(),
                "max_limit": LOAN_PRODUCT.max_limit,
                "sample_quote": sample_quote,
            }

        answer = (question_answer or "").strip()
        if not answer:
            q = self._generate_question(m, "loan_limit")
            return {
                "status": "question",
                "product": LOAN_PRODUCT.to_dict(),
                "question": q.to_dict(),
                "caution_mode": True,
            }

        verdict, score, caution_confirmed = self._judge_caution_action(
            m,
            "loan_limit",
            f"{LOAN_PRODUCT.name} 한도 조회 시도",
            answer,
            confirmed=confirmed,
        )
        risk_dict = build_risk_dict_from_verdict(verdict, score, needs_approval=False)
        if verdict.level == "danger":
            # 한도 조회는 실행할 거래가 없으므로 보류하지 않고 경고와 보호자 알림만 합니다 (지시서 5번).
            self._alert(m, "주의 모드 중 대출 한도 조회 위험 감지", "danger", "🚨")
            g = self.guardian()
            self._integrate(
                self.gw.push.send(
                    g.name,
                    f"위험 경고 · {self._who(m)}",
                    f"주의 모드 중 대출 한도를 조회했어요 · {verdict.explanation}",
                    {"type": "loan_limit_warning", "member_id": m.id},
                )
            )
            self._emit(
                "loan_limit_warning",
                verdict.explanation,
                member_id=m.id,
                level=verdict.level,
                explanation=verdict.explanation,
            )
            return {
                "status": "danger",
                "held": False,
                "guardian_notified": True,
                "product": LOAN_PRODUCT.to_dict(),
                "max_limit": LOAN_PRODUCT.max_limit,
                "sample_quote": sample_quote,
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }
        if verdict.level == "caution" and not caution_confirmed:
            return {
                "status": "caution",
                "product": LOAN_PRODUCT.to_dict(),
                "max_limit": LOAN_PRODUCT.max_limit,
                "sample_quote": sample_quote,
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }
        return {
            "status": "done",
            "product": LOAN_PRODUCT.to_dict(),
            "max_limit": LOAN_PRODUCT.max_limit,
            "sample_quote": sample_quote,
            "risk": risk_dict,
            "verdict": verdict.to_dict(),
        }

    def apply_loan(
        self,
        member_id: str,
        amount: int,
        *,
        question_answer: str | None = None,
        confirmed: bool = False,
    ) -> dict[str, Any]:
        m = self.member(member_id)
        if self.is_frozen(m) or self.primary(m).withdrawal_blocked:
            raise DomainError("frozen", "계좌가 동결되어 대출을 신청할 수 없어요.")
        if not isinstance(amount, int) or isinstance(amount, bool) or not LOAN_PRODUCT.min_amount <= amount <= LOAN_PRODUCT.max_limit:
            raise DomainError(
                "amount",
                f"대출 금액은 {won(LOAN_PRODUCT.min_amount)}~{won(LOAN_PRODUCT.max_limit)} 사이로 입력해 주세요.",
            )
        quote = calculate_loan_repayment(amount)
        if not (m.supervised and self.is_caution_mode(m)):
            self._do_disburse_loan(m, amount)
            self._emit("loan_apply", f"{self._who(m)}이 {LOAN_PRODUCT.name} {won(amount)}을 신청했어요", member_id=m.id, amount=amount)
            return {
                "status": "done",
                "product": LOAN_PRODUCT.to_dict(),
                "quote": quote.to_dict(),
                "amount": amount,
            }

        answer = (question_answer or "").strip()
        if not answer:
            q = self._generate_question(m, "loan_apply")
            return {
                "status": "question",
                "product": LOAN_PRODUCT.to_dict(),
                "quote": quote.to_dict(),
                "amount": amount,
                "question": q.to_dict(),
                "caution_mode": True,
            }

        verdict, score, caution_confirmed = self._judge_caution_action(
            m,
            "loan_apply",
            f"{LOAN_PRODUCT.name} {won(amount)} 신청 시도",
            answer,
            confirmed=confirmed,
        )
        needs_approval = verdict.level == "danger"
        risk_dict = build_risk_dict_from_verdict(verdict, score, needs_approval=needs_approval)
        if verdict.level == "caution" and not caution_confirmed:
            return {
                "status": "caution",
                "product": LOAN_PRODUCT.to_dict(),
                "quote": quote.to_dict(),
                "amount": amount,
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }
        if needs_approval:
            req = self._create_request(
                m,
                "loan_apply",
                {"product_id": LOAN_PRODUCT.id, "product_name": LOAN_PRODUCT.name, "quote": quote.to_dict()},
                title=f"{LOAN_PRODUCT.name} 신청",
                amount=amount,
                detail=f"월 {won(quote.monthly_payment)} · {LOAN_PRODUCT.term_months}개월 · 총 이자 {won(quote.total_interest)}",
                risk=risk_dict,
            )
            return {
                "status": "pending",
                "request": self._request_dict(req),
                "product": LOAN_PRODUCT.to_dict(),
                "quote": quote.to_dict(),
                "amount": amount,
                "risk": risk_dict,
                "verdict": verdict.to_dict(),
            }

        self._do_disburse_loan(m, amount)
        self._emit("loan_apply", f"{self._who(m)}이 {LOAN_PRODUCT.name} {won(amount)}을 신청했어요", member_id=m.id, amount=amount)
        return {
            "status": "done",
            "product": LOAN_PRODUCT.to_dict(),
            "quote": quote.to_dict(),
            "amount": amount,
            "risk": risk_dict,
            "verdict": verdict.to_dict(),
        }

    def _do_disburse_loan(self, m: Member, amount: int, alert: bool = True) -> None:
        acct = self.primary(m)
        if acct.withdrawal_blocked:
            raise DomainError("frozen", "출금이 정지된 계좌예요.")
        quote = calculate_loan_repayment(amount)
        self.s.flush()
        credited = self.s.execute(
            update(Account)
            .where(Account.id == acct.id, Account.withdrawal_blocked.is_(False))
            .values(balance=Account.balance + amount)
        )
        if not credited.rowcount:
            raise DomainError("frozen", "출금이 정지된 계좌예요.")
        self.s.refresh(acct)
        self._log(
            m,
            kind="in",
            title=f"{LOAN_PRODUCT.name} 입금",
            desc=f"월 {won(quote.monthly_payment)} · {LOAN_PRODUCT.term_months}개월",
            amount=amount,
            emoji="💳",
            category="deposit",
        )
        self._integrate(self.gw.open_banking.disburse_loan(m.name, acct.number, LOAN_PRODUCT.name, amount))
        if alert:
            self._alert(m, f"{LOAN_PRODUCT.name} 실행", "ok", "💳", amount)

    # ------------------------------------------------------------------ 결제 + 상황별 안심 모드
    def check_payment(self, m: Member, mc: Merchant, spent_today: int | None = None) -> PaymentCheck:
        if self.is_frozen(m):
            return PaymentCheck(False, "frozen", "계좌가 동결되어 결제할 수 없어요.")
        mode = MODES[m.mode]
        if mode.allow is not None and mc.category not in mode.allow:
            label = CATEGORIES[mc.category].label
            return PaymentCheck(False, "mode", f"{mode.label}에서는 {label} 결제가 막혀 있어요.", True)
        if mc.amount > self.primary(m).balance:
            return PaymentCheck(False, "balance", "잔액이 부족해요.")
        spent = self.spent_today(m) if spent_today is None else spent_today
        if spent + mc.amount > m.daily_limit:
            return PaymentCheck(False, "limit", f"오늘 쓸 수 있는 한도({won(m.daily_limit)})를 넘어요.", m.supervised)
        if m.supervised and mc.amount >= m.approval_threshold:
            return PaymentCheck(False, "approval", f"{won(m.approval_threshold)} 이상은 보호자 확인이 필요해요.", True)
        return PaymentCheck(True, "ok")

    def _merchant(self, m: Member, merchant_id: str) -> Merchant:
        mc = merchant(m.id, merchant_id)
        if mc is None:
            raise DomainError("merchant", "결제처를 찾을 수 없어요.", 404)
        return mc

    def _lock_payment_account(self, member_id: str) -> None:
        primary_id = (
            select(Account.id)
            .where(Account.member_id == member_id)
            .order_by(Account.is_primary.desc(), Account.sort_order)
            .limit(1)
            .scalar_subquery()
        )
        # 결제 한도 확인 전에 쓰기 잠금을 잡고, 출금과 장부 기록을 함께 커밋합니다.
        self.s.execute(
            update(Account)
            .where(Account.id == primary_id)
            .values(balance=Account.balance)
            .execution_options(synchronize_session=False)
        )

    def pay(self, member_id: str, merchant_id: str) -> dict[str, Any]:
        self._lock_payment_account(member_id)
        m = self.member(member_id)
        mc = self._merchant(m, merchant_id)
        return self._pay(m, mc, self.check_payment(m, mc))

    def _pay(self, m: Member, mc: Merchant, check: PaymentCheck) -> dict[str, Any]:
        if check.ok:
            self._do_payment(m, mc)
            self._emit("payment", f"{self._who(m)}이 {mc.name}에서 {won(mc.amount)}을 결제했어요", member_id=m.id)
        elif check.code in ("mode", "frozen"):
            why = MODES[m.mode].label if check.code == "mode" else "SOS 동결"
            self._protect(m, f"{mc.name} 결제 차단", why, "차단", "amber", mc.emoji)
            self._alert(m, f"{mc.name} 결제 차단", "blocked", mc.emoji, mc.amount)
            self._emit("blocked", f"{self._who(m)}의 {mc.name} 결제를 {why}로 막았어요", member_id=m.id)
        return {**check.to_dict(), "merchant": self._merchant_dict(mc)}

    def request_payment(self, member_id: str, merchant_id: str) -> dict[str, Any]:
        self._lock_payment_account(member_id)
        m = self.protected(member_id)
        mc = self._merchant(m, merchant_id)
        check = self.check_payment(m, mc)
        if check.ok:
            return self._pay(m, mc, check)
        if not check.can_request:
            return {**check.to_dict(), "merchant": self._merchant_dict(mc)}
        if self.has_pending(m.id, "payment", lambda r: r.payload.get("merchant_id") == merchant_id):
            return {**PaymentCheck(False, "duplicate", "이미 보호자에게 요청했어요.").to_dict(), "merchant": self._merchant_dict(mc)}
        req = self._create_request(
            m,
            "payment",
            {"merchant_id": mc.id, "mcc": mc.mcc},
            title=f"{mc.name} 결제",
            amount=mc.amount,
            detail=f"{CATEGORIES[mc.category].label} · {check.message}",
        )
        return {"ok": True, "code": "pending", "status": "pending", "message": "", "can_request": False,
                "request": self._request_dict(req), "merchant": self._merchant_dict(mc)}

    def _do_payment(self, m: Member, mc: Merchant, alert: bool = True) -> None:
        self._debit(self.primary(m), mc.amount)
        self._log(m, kind="out", title=mc.name, desc=CATEGORIES[mc.category].label, amount=-mc.amount, emoji=mc.emoji, category="payment")
        if alert:
            self._alert(m, f"{mc.name} 결제", "ok", mc.emoji, mc.amount)

    # ------------------------------------------------------------------ SOS 계좌 동결
    def freeze(self, member_id: str, trigger_type: str, intensity: float | None = None) -> dict[str, Any]:
        m = self.protected(member_id)
        if trigger_type not in SOURCE_LABEL:
            raise DomainError("trigger", "알 수 없는 SOS 트리거예요.")
        g = self.guardian()
        if self.is_frozen(m):
            return self._freeze_result(m, already=True)

        now = clock.now()
        m.frozen_until = now + timedelta(hours=self.settings.freeze_hours)
        m.frozen_source = trigger_type
        for a in m.accounts:
            a.withdrawal_blocked = True
        how = SOURCE_LABEL[trigger_type]
        self._integrate(self.gw.open_banking.stop_withdrawals(m.name, self._accounts_payload(m), f"SOS {how}"))

        # 동결되면 기다리던 보류·결제 요청은 자동 취소
        for r in self.pending(m.id):
            if r.type in HOLD_TYPES or r.type == "payment":
                r.status = "cancelled"
                r.decided_at = now
                r.decided_by = "system"
                r.decision_reason = "SOS 동결"
                self._sync_alert(r)

        self._protect(m, "SOS 계좌 동결", f"{how} · {self.settings.freeze_hours}시간 출금 정지", "동결", "red", "🔒")
        self._alert(m, f"SOS 계좌 동결 ({how})", "frozen", "🔒")

        detail = f"{len(m.accounts)}개 계좌 출금 정지"
        if intensity:
            detail += f" · 센서 {intensity:.1f}g"
        if trigger_type == "GUARDIAN_REMOTE":
            self._integrate(self.gw.push.send(m.name, "보호자가 계좌를 잠갔어요", detail, {"type": "freeze", "member_id": m.id}))
        else:
            self._integrate(
                self.gw.push.send(g.name, f"긴급 SOS · {self._who(m)}", f"{how}로 {detail}", {"type": "freeze", "member_id": m.id})
            )
            self._integrate(
                self.gw.sms.send(g.phone, f"[핑거벨] 긴급 SOS 발생: {self._who(m)}의 계좌 {len(m.accounts)}개 출금이 동결되었습니다 ({how}).")
            )
        self._emit("freeze", f"{self._who(m)} 계좌를 동결했어요 ({how})", member_id=m.id, source=trigger_type)
        return self._freeze_result(m)

    def _freeze_result(self, m: Member, already: bool = False) -> dict[str, Any]:
        return {
            "status": "SUCCESS",
            "already_frozen": already,
            "frozen_accounts_count": sum(1 for a in m.accounts if a.withdrawal_blocked),
            "freeze_expires_at": iso(m.frozen_until),
            "guardian_notified": True,
        }

    @staticmethod
    def _accounts_payload(m: Member) -> list[dict[str, Any]]:
        return [{"bank": a.bank, "number": a.number, "name": a.name} for a in m.accounts]

    def request_unfreeze(self, member_id: str) -> dict[str, Any]:
        m = self.protected(member_id)
        if not self.is_frozen(m):
            raise DomainError("not-frozen", "동결된 계좌가 없어요.")
        if self.has_pending(m.id, "unfreeze"):
            raise DomainError("duplicate", "이미 해제를 요청했어요.")
        req = self._create_request(m, "unfreeze", {}, title="계좌 동결 해제", detail="본인이 동결 해제를 요청했어요")
        return {"status": "pending", "request": self._request_dict(req)}

    def unfreeze(self, member_id: str, reason: str = "보호자 해제") -> dict[str, Any]:
        m = self.protected(member_id)
        if not self.is_frozen(m):
            raise DomainError("not-frozen", "동결 상태가 아니에요.")
        self._unfreeze(m, reason)
        return {"status": "SUCCESS"}

    def _unfreeze(self, m: Member, reason: str, alert: bool = True) -> None:
        m.frozen_until = None
        m.frozen_source = None
        for a in m.accounts:
            a.withdrawal_blocked = False
        self._integrate(self.gw.open_banking.resume_withdrawals(m.name, self._accounts_payload(m), reason))
        for r in self.pending(m.id):
            if r.type == "unfreeze":
                r.status = "approved"
                r.decided_at = clock.now()
                r.decided_by = "system" if reason == "24시간 경과" else "guardian"
                self._sync_alert(r)
        self._protect(m, "계좌 동결 해제", reason, "해제", "green", "🔓")
        if alert:
            self._alert(m, "계좌 동결 해제", "ok", "🔓")
        self._emit("unfreeze", f"{self._who(m)} 계좌 동결을 풀었어요 ({reason})", member_id=m.id)

    # ------------------------------------------------------------------ 모드 · 한도
    def set_mode(self, member_id: str, mode_id: str, actor: str = "self") -> dict[str, Any]:
        m = self.protected(member_id)
        if mode_id not in MODES or mode_id not in m.allowed_modes:
            raise DomainError("mode", "사용할 수 없는 모드예요.")
        if m.mode == mode_id:
            return {"status": "same"}
        current, target = MODES[m.mode], MODES[mode_id]
        loosening = actor == "self" and m.require_approval_to_loosen and current.allow is not None and target.allow is None
        if loosening:
            if self.has_pending(m.id, "mode"):
                raise DomainError("duplicate", "이미 보호자에게 요청했어요.")
            req = self._create_request(
                m, "mode", {"mode": mode_id}, title=f"{target.label}로 변경", detail=f"{current.label} 해제를 요청했어요"
            )
            return {"status": "pending", "request": self._request_dict(req)}
        self._set_mode(m, mode_id, actor)
        return {"status": "done"}

    def _set_mode(self, m: Member, mode_id: str, actor: str, alert: bool = True) -> None:
        mode = MODES[mode_id]
        m.mode = mode_id
        self._protect(m, f"{mode.label} 시작", "보호자 설정" if actor == "guardian" else "직접 설정", "모드", "green", mode.icon)
        if alert:
            self._alert(m, f"{mode.label} 시작", "ok", mode.icon)
        self._emit("mode", f"{self._who(m)}: {mode.label}로 바뀌었어요", member_id=m.id)

    def set_daily_limit(self, member_id: str, value: int) -> dict[str, Any]:
        m = self.protected(member_id)
        if not m.limit_min <= value <= m.limit_max:
            raise DomainError("limit", f"{won(m.limit_min)}~{won(m.limit_max)} 사이로 정해 주세요.")
        m.daily_limit = int(value)
        self._emit("limit", f"{self._who(m)} 하루 한도가 {won(value)}으로 바뀌었어요", member_id=m.id)
        return {"status": "done", "daily_limit": m.daily_limit}

    def set_sleep_guard(self, member_id: str, enabled: bool) -> dict[str, Any]:
        m = self.protected(member_id)
        m.sleep_guard = bool(enabled)
        self._emit("sleep", "", member_id=m.id)
        return {"status": "done", "sleep_guard": m.sleep_guard}

    # ------------------------------------------------------------------ 거래 보류 · 보호자 확인 요청 (기획서 5.7)
    def _create_request(
        self,
        m: Member,
        type_: str,
        payload: dict[str, Any],
        *,
        title: str,
        amount: int = 0,
        detail: str = "",
        risk: dict[str, Any] | None = None,
    ) -> ApprovalRequest:
        if not m.supervised:
            raise DomainError("role", "보호자 본인 거래는 승인 요청 없이 진행돼요.")
        now = clock.now()
        g = self.guardian()
        is_hold = type_ in HOLD_TYPES
        if is_hold:
            expires_at = now + timedelta(seconds=self.settings.hold_seconds)
        elif type_ in EXPIRING_TYPES:
            expires_at = now + timedelta(seconds=self.settings.approval_timeout_seconds)
        else:
            expires_at = None
        req_payload = dict(payload)
        inc = self.active_incident(m.id) if (is_hold and self.is_caution_mode(m)) else None
        if inc is not None:
            req_payload["incident_id"] = inc.id
        req = ApprovalRequest(
            id=uid("req"),
            member_id=m.id,
            type=type_,
            title=title,
            amount=amount,
            detail=detail,
            payload=req_payload,
            risk=risk,
            status="pending",
            channel="앱 알림",
            created_at=now,
            expires_at=expires_at,
            push_sent_at=now,
        )
        self.s.add(req)
        self._alert(m, f"{title} 보류" if is_hold else f"{title} 확인 요청", "pending", REQUEST_EMOJI[type_], amount, req.id)
        if inc is not None:
            self._add_incident_item(
                inc,
                "hold",
                f"{title} {won(amount)} 보류",
                {"request_id": req.id, "amount": amount},
            )

        body = f"{self._who(m)} · {title}" + (f" {won(amount)}" if amount else "")
        if risk:
            reasons = ", ".join(s["label"] for s in risk["signals"][:3])
            body += f" · 위험도 {risk['score']}점" + (f" ({reasons})" if reasons else "")
        push_title = "거래 보류 알림" if is_hold else "보호자 확인 요청"
        self._integrate(self.gw.push.send(g.name, push_title, body, {"type": "request", "request_id": req.id}))
        self._emit("request", f"{self._who(m)}의 {title}이 보류됐어요" if is_hold else f"{self._who(m)}이 {title} 확인을 요청했어요", member_id=m.id, request_id=req.id)
        return req

    def _get_request(self, request_id: str) -> ApprovalRequest:
        req = self.s.get(ApprovalRequest, request_id)
        if req is None:
            raise DomainError("missing", "요청을 찾을 수 없어요.", 404)
        return req

    def _try_claim_request(
        self,
        request_id: str,
        to_status: str,
        from_statuses: tuple[str, ...] = ACTIVE_REQUEST_STATUSES,
        **values: Any,
    ) -> bool:
        self.s.flush()
        res = self.s.execute(
            update(ApprovalRequest)
            .where(ApprovalRequest.id == request_id, ApprovalRequest.status.in_(from_statuses))
            .values(status=to_status, **values)
        )
        return bool(res.rowcount)

    def _claim_request(
        self,
        request_id: str,
        to_status: str,
        from_statuses: tuple[str, ...] = ACTIVE_REQUEST_STATUSES,
        **values: Any,
    ) -> ApprovalRequest:
        req = self._get_request(request_id)
        if not self._try_claim_request(request_id, to_status, from_statuses, **values):
            self.s.refresh(req)
            raise DomainError("done", "이미 처리된 요청이에요.", 409, status_now=req.status)
        self.s.refresh(req)
        return req

    def decide(self, request_id: str, approve: bool, by: str = "guardian", reason: str | None = None) -> dict[str, Any]:
        req = self._claim_request(
            request_id,
            "approved" if approve else "rejected",
            decided_at=clock.now(),
            decided_by=by,
            decision_reason=reason,
        )
        m = self.member(req.member_id)

        message = ""
        if approve:
            ok, message = self._execute(req, m)
            if not ok:
                req.status = "failed"
                req.fail_reason = message
            elif req.type in HOLD_TYPES and self.is_caution_mode(m):
                self.record_incident_item(m.id, "guardian", f"보호자가 {req.title} 보류를 해제했어요", {"request_id": req.id})
        else:
            self._protect(m, f"{req.title} 거절", "보호자가 거절했어요", "거절", "red", "🛡️")
            if self.is_caution_mode(m):
                self.record_incident_item(m.id, "guardian", f"보호자가 {req.title}을 거절했어요", {"request_id": req.id})
        self._sync_alert(req)
        self._notice(m, req, req.fail_reason or "")

        is_hold = req.type in HOLD_TYPES
        verdict = {
            "approved": "보류를 해제했어요" if is_hold else "승인했어요",
            "rejected": "거절했어요",
            "failed": "처리하지 못했어요",
        }[req.status]
        self._integrate(self.gw.push.send(m.name, f"보호자가 {verdict}", req.title, {"type": "decision", "request_id": req.id}))
        self._emit("decision", f"보호자가 {req.title} 요청을 {verdict}", member_id=m.id, request_id=req.id, status=req.status)
        return {"status": req.status, "message": message, "request": self._request_dict(req)}

    def extend_hold(self, request_id: str, reason: str | None = None) -> dict[str, Any]:
        req = self._get_request(request_id)
        if req.type not in HOLD_TYPES:
            raise DomainError("type", "보류 연장을 할 수 없는 요청이에요.")
        now = clock.now()
        base = req.expires_at if (req.status == "pending" and req.expires_at is not None and req.expires_at > now) else now
        req = self._claim_request(
            request_id,
            "pending",
            expires_at=base + timedelta(seconds=self.settings.hold_seconds),
            reconfirm_until=None,
            decision_reason=reason,
        )
        m = self.member(req.member_id)
        self._sync_alert(req)

        minutes = max(1, self.settings.hold_seconds // 60)
        self._protect(m, f"{req.title} 보류 연장", f"보호자가 {minutes}분 연장했어요", "보류", "amber", "⏳")
        if self.is_caution_mode(m):
            self.record_incident_item(
                m.id,
                "guardian",
                f"보호자가 {req.title} 보류를 연장했어요",
                {"request_id": req.id, "expires_at": iso(req.expires_at)},
            )
        self._integrate(self.gw.push.send(m.name, "보호자가 보류를 연장했어요", req.title, {"type": "extend", "request_id": req.id}))
        self._emit("extend", f"보호자가 {req.title} 보류를 연장했어요", member_id=m.id, request_id=req.id, status="extended")
        return {"status": "extended", "message": "", "request": self._request_dict(req)}

    def cancel_request(self, request_id: str, member_id: str | None = None) -> dict[str, Any]:
        req = self._get_request(request_id)
        if member_id is not None and req.member_id != member_id:
            raise DomainError("forbidden", "본인 거래만 취소할 수 있어요.", 403)
        req = self._claim_request(
            request_id,
            "cancelled",
            decided_at=clock.now(),
            decided_by="self",
            decision_reason="본인 취소",
        )
        m = self.member(req.member_id)
        self._protect(m, f"{req.title} 취소", "본인이 취소했어요", "취소", "green", "↩️")
        if self.is_caution_mode(m):
            self.record_incident_item(m.id, "action", f"본인이 {req.title} 보류를 취소했어요", {"request_id": req.id})
        self._sync_alert(req)
        self._emit("cancelled", f"{self._who(m)}이 {req.title}을 취소했어요", member_id=m.id, request_id=req.id, status=req.status)
        return {"status": req.status, "message": "", "request": self._request_dict(req)}

    def reconfirm_hold(self, request_id: str, confirm: bool, member_id: str | None = None) -> dict[str, Any]:
        req = self._get_request(request_id)
        if member_id is not None and req.member_id != member_id:
            raise DomainError("forbidden", "본인 거래만 확인할 수 있어요.", 403)
        if req.status not in ACTIVE_REQUEST_STATUSES:
            raise DomainError("done", "이미 처리된 요청이에요.", 409, status_now=req.status)

        now = clock.now()
        deadline = req.reconfirm_until or (
            req.expires_at + timedelta(seconds=self.settings.reconfirm_seconds)
            if req.status == "pending" and req.expires_at is not None
            else None
        )
        if deadline is not None and now >= deadline:
            # 오류 응답은 저장되지 않으므로 여기서는 막기만 하고, 만료 처리는 타이머(tick)가 합니다.
            raise DomainError("done", "재확인 기한이 지나 진행할 수 없어요.", 409, status_now=req.status)

        if not confirm:
            return self.cancel_request(request_id, member_id)
        m = self.member(req.member_id)
        if m.role == "CHILD":
            raise DomainError("role", "아이의 보류는 본인 재확인으로 진행할 수 없어요. 보호자가 해제해야 실행돼요.")
        if req.status != "reconfirm":
            raise DomainError("not-reconfirm", "아직 보류 시간이 끝나지 않았어요.", 409, status_now=req.status)

        req = self._claim_request(
            request_id,
            "approved",
            from_statuses=("reconfirm",),
            decided_at=now,
            decided_by="self",
            decision_reason="본인 재확인",
        )
        ok, message = self._execute(req, m)
        if not ok:
            req.status = "failed"
            req.fail_reason = message
        self._sync_alert(req)
        self._notice(m, req, req.fail_reason or "")
        if self.is_caution_mode(m):
            self.record_incident_item(m.id, "action", f"본인이 재확인 후 {req.title} 진행", {"request_id": req.id})
        self._emit("decision", f"{self._who(m)}이 재확인 후 {req.title}을 진행했어요", member_id=m.id, request_id=req.id, status=req.status)
        return {"status": req.status, "message": message, "request": self._request_dict(req)}

    def _execute(self, req: ApprovalRequest, m: Member) -> tuple[bool, str]:
        if req.type == "transfer":
            if self.is_frozen(m):
                return False, "계좌가 동결되어 보내지 못했어요."
            if req.amount > self.primary(m).balance:
                return False, "잔액이 부족해 보내지 못했어요."
            try:
                with self.s.begin_nested():
                    self._do_transfer(m, Recipient.from_dict(req.payload["recipient"]), req.amount, alert=False)
            except DomainError as exc:
                return False, exc.message
            return True, ""
        if req.type == "savings_cancel":
            if self.is_frozen(m):
                return False, "계좌가 동결되어 해지하지 못했어요."
            acct = self.s.get(Account, req.payload.get("account_id", ""))
            if acct is None or acct.member_id != m.id:
                return False, "해지할 계좌를 찾을 수 없어요."
            if acct.status != "active":
                return False, "이미 해지된 계좌예요."
            if acct.withdrawal_blocked:
                return False, "출금이 정지된 계좌예요."
            calc = calculate_savings_cancellation(
                acct.balance,
                acct.interest_rate,
                acct.early_cancel_rate,
                accrued_interest=acct.accrued_interest,
            )
            try:
                self._do_cancel_savings(m, acct, calc, alert=False)
            except DomainError as exc:
                return False, exc.message
            return True, ""
        if req.type == "loan_apply":
            if self.is_frozen(m) or self.primary(m).withdrawal_blocked:
                return False, "계좌가 동결되어 대출을 실행하지 못했어요."
            amount = int(req.amount)
            if not LOAN_PRODUCT.min_amount <= amount <= LOAN_PRODUCT.max_limit:
                return False, "대출 한도를 벗어난 금액이에요."
            try:
                self._do_disburse_loan(m, amount, alert=False)
            except DomainError as exc:
                return False, exc.message
            return True, ""
        if req.type == "payment":
            mc = merchant(m.id, req.payload.get("merchant_id", ""))
            if mc is None:
                return False, "결제처를 찾을 수 없어요."
            if self.is_frozen(m):
                return False, "계좌가 동결되어 결제하지 못했어요."
            if mc.amount > self.primary(m).balance:
                return False, "잔액이 부족해 결제하지 못했어요."
            try:
                self._do_payment(m, mc, alert=False)
            except DomainError as exc:
                return False, exc.message
            return True, ""
        if req.type == "mode":
            self._set_mode(m, req.payload["mode"], "guardian", alert=False)
            return True, ""
        if req.type == "unfreeze":
            if self.is_frozen(m):
                self._unfreeze(m, "보호자 승인", alert=False)
            return True, ""
        return False, "알 수 없는 요청이에요."

    def dismiss_notice(self, member_id: str, notice_id: str) -> dict[str, Any]:
        self.member(member_id)
        self.s.execute(delete(Notice).where(Notice.id == notice_id, Notice.member_id == member_id))
        self._emit("notice", "", member_id=member_id)
        return {"status": "done"}

    # ------------------------------------------------------------------ 타이머 (스케줄러가 1초마다 호출)
    def tick(self) -> bool:
        now = clock.now()
        changed = False
        for m in self.members():
            if m.frozen_until is not None and m.frozen_until <= now:
                self._unfreeze(m, "24시간 경과")
                changed = True
            if m.caution_until is not None and m.caution_until <= now:
                self._end_caution_mode(m, "24시간 경과", by="system")
                changed = True
        for req in self.pending():
            if req.status == "pending" and req.expires_at is not None and now >= req.expires_at:
                if self._expire(req):
                    changed = True
            elif req.reconfirm_until is not None and now >= req.reconfirm_until:
                if self._expire_reconfirm(req):
                    changed = True
        return changed

    def _expire(self, req: ApprovalRequest) -> bool:
        now = clock.now()
        m = self.member(req.member_id)
        if req.type not in HOLD_TYPES:
            minutes = max(1, self.settings.approval_timeout_seconds // 60)
            reason = f"{minutes}분 안에 보호자 응답이 없어 자동으로 취소했어요"
            if not self._try_claim_request(
                req.id,
                "expired",
                from_statuses=("pending",),
                decided_at=now,
                decided_by="system",
                decision_reason=reason,
            ):
                return False
            self.s.refresh(req)
            self._protect(m, f"{req.title} 자동 취소", f"{minutes}분 안에 응답 없음", "취소", "red", "🛡️")
            self._sync_alert(req)
            self._notice(m, req, reason)
            self._emit("expired", f"{req.title} 요청이 시간 초과로 취소됐어요", member_id=m.id, request_id=req.id)
            return True

        base_expires = req.expires_at or now
        reconfirm_until = base_expires + timedelta(seconds=self.settings.reconfirm_seconds)
        if now >= reconfirm_until:
            return self._expire_reconfirm(req)
        if m.role == "CHILD":
            # 아이의 보류는 30분이 지나도 본인 재확인으로 진행할 수 없고 보호자가 해제해야 실행됩니다.
            if not self._try_claim_request(
                req.id,
                "pending",
                from_statuses=("pending",),
                expires_at=None,
                reconfirm_until=reconfirm_until,
            ):
                return False
            self.s.refresh(req)
            return True
        if not self._try_claim_request(
            req.id,
            "reconfirm",
            from_statuses=("pending",),
            expires_at=reconfirm_until,
            reconfirm_until=reconfirm_until,
        ):
            return False
        self.s.refresh(req)
        self._sync_alert(req)
        if self.is_caution_mode(m):
            self.record_incident_item(
                m.id,
                "hold",
                f"{req.title} 보류 만료 · 본인 재확인 대기",
                {"request_id": req.id},
            )
        self._integrate(
            self.gw.push.send(
                m.name,
                "보류 시간이 지났어요",
                f"{req.title} 내용을 다시 확인해 주세요",
                {"type": "reconfirm", "request_id": req.id},
            )
        )
        g = self.guardian()
        self._integrate(
            self.gw.push.send(
                g.name,
                f"본인 재확인 대기 · {self._who(m)}",
                f"{req.title} 보류 시간이 지나 본인 재확인을 기다리고 있어요",
                {"type": "reconfirm", "member_id": m.id, "request_id": req.id},
            )
        )
        self._emit(
            "reconfirm",
            f"{req.title} 보류 시간이 지나 본인 재확인을 기다리고 있어요",
            member_id=m.id,
            request_id=req.id,
        )
        return True

    def _expire_reconfirm(self, req: ApprovalRequest) -> bool:
        m = self.member(req.member_id)
        now = clock.now()
        hours = max(1, self.settings.reconfirm_seconds // 3600)
        reason = f"{hours}시간 동안 재확인이 없어 자동으로 취소했어요"
        if not self._try_claim_request(
            req.id,
            "expired",
            from_statuses=ACTIVE_REQUEST_STATUSES,
            decided_at=now,
            decided_by="system",
            decision_reason=reason,
        ):
            return False
        self.s.refresh(req)
        self._protect(m, f"{req.title} 자동 취소", f"{hours}시간 동안 재확인 없음", "취소", "red", "🛡️")
        if self.is_caution_mode(m):
            self.record_incident_item(
                m.id,
                "hold",
                f"{req.title} 재확인 기한 초과로 자동 취소",
                {"request_id": req.id},
            )
        self._sync_alert(req)
        self._notice(m, req, reason)
        self._emit("expired", f"{req.title} 보류가 시간 초과로 취소됐어요", member_id=m.id, request_id=req.id)
        return True

    # ------------------------------------------------------------------ 보호자 연결 · 동의 (기획서 5.8)
    def issue_pairing_code(self, member_id: str = "senior") -> dict[str, Any]:
        g = self.guardian()
        m = self.protected(member_id)
        now = clock.now()
        expires_at = now + timedelta(seconds=self.settings.pairing_code_seconds)
        code = ""
        for _ in range(20):
            candidate = f"{secrets.randbelow(900000) + 100000}"
            if self.s.get(PairingCode, candidate) is None:
                code = candidate
                break
        if not code:
            raise DomainError("pairing-code", "연결 코드를 만들지 못했어요. 다시 시도해 주세요.", 500)
        self.s.add(
            PairingCode(
                code=code,
                guardian_id=g.id,
                member_id=m.id,
                created_at=now,
                expires_at=expires_at,
            )
        )
        self.s.flush()
        return {
            "code": code,
            "qr_value": code,
            "guardian_id": g.id,
            "guardian_name": g.name,
            "member_id": m.id,
            "member_name": m.name,
            "expires_at": iso(expires_at),
            "expires_in_seconds": self.settings.pairing_code_seconds,
        }

    def connect_pairing(self, member_id: str, code: str, consented: bool) -> dict[str, Any]:
        m = self.protected(member_id)
        if not consented:
            raise DomainError("consent-required", "보호자 연결 안내에 동의해 주세요.")
        clean_code = (code or "").strip().upper()
        pc = self.s.get(PairingCode, clean_code)
        if pc is None or pc.member_id != m.id:
            raise DomainError("invalid-code", "연결 코드가 올바르지 않아요.")
        if pc.used_at is not None:
            raise DomainError("code-used", "이미 사용된 연결 코드예요.", 409)
        now = clock.now()
        if now >= pc.expires_at:
            raise DomainError("code-expired", "연결 코드의 유효 시간이 지났어요. 새 코드를 발급받아 주세요.")

        self.s.flush()
        claimed = self.s.execute(
            update(PairingCode)
            .where(
                PairingCode.code == clean_code,
                PairingCode.used_at.is_(None),
                PairingCode.expires_at > now,
            )
            .values(used_at=now)
        )
        if not claimed.rowcount:
            raise DomainError("code-expired", "연결 코드가 만료되었거나 이미 사용되었어요.", 409)

        m.guardian_id = pc.guardian_id
        m.paired_at = now
        m.consent_at = now
        g = self.guardian()
        self._protect(m, "보호자 연결", f"{g.name}님과 연결 및 동의 완료", "연결", "green", "🔗")
        self._emit(
            "pairing",
            f"{self._who(m)} 기기가 보호자와 연결되었어요",
            member_id=m.id,
            guardian_id=g.id,
            paired_at=iso(now),
            consent_at=iso(now),
        )
        return {
            "status": "connected",
            "member_id": m.id,
            "guardian_id": g.id,
            "guardian_name": g.name,
            "paired_at": iso(now),
            "consent_at": iso(now),
        }

    # ------------------------------------------------------------------ 스냅샷 (앱이 그리는 전체 상태)
    def snapshot(self) -> dict[str, Any]:
        g = self.guardian()
        members = self.members()
        own = self.own_banking(g)
        requests = list(self.s.scalars(select(ApprovalRequest).order_by(ApprovalRequest.created_at.desc()).limit(MAX_LIST)))
        alerts = list(self.s.scalars(select(Alert).order_by(Alert.at.desc()).limit(MAX_LIST)))
        incidents = list(self.s.scalars(select(Incident).order_by(Incident.started_at.desc()).limit(MAX_LIST)))
        active_call = self.active_call()
        calls = list(self.s.scalars(select(CallSession).order_by(CallSession.created_at.desc()).limit(MAX_LIST)))
        assessments = list(
            self.s.scalars(
                select(RiskAssessment)
                .where(RiskAssessment.member_id.in_([m.id for m in members]))
                .order_by(RiskAssessment.at.desc())
                .limit(MAX_LIST)
            )
        )
        today = clock.start_of_local_day()
        return {
            "server_time": iso(clock.now()),
            "config": {
                "hold_seconds": self.settings.hold_seconds,
                "reconfirm_seconds": self.settings.reconfirm_seconds,
                "approval_timeout_seconds": self.settings.approval_timeout_seconds,
                "caution_mode_hours": self.settings.caution_mode_hours,
                "freeze_hours": self.settings.freeze_hours,
            },
            # banking: 보호자 본인 계좌 (가족과 같은 모양 · 송금·결제·내역에 씀)
            "guardian": {
                "id": g.id,
                "name": g.name,
                "avatar": g.avatar,
                "phone": g.phone,
                "banking": self._member_dict(own) if own else None,
            },
            "members": [self._member_dict(m) for m in members],
            "requests": [self._request_dict(r) for r in requests],
            "incidents": [self._incident_dict(i) for i in incidents],
            "active_call": self._call_dict(active_call) if active_call else None,
            "calls": [self._call_dict(c) for c in calls],
            "alerts": [
                {
                    "id": a.id,
                    "member_id": a.member_id,
                    "title": a.title,
                    "amount": a.amount,
                    "status": a.status,
                    "emoji": a.emoji,
                    "request_id": a.request_id,
                    "at": iso(a.at),
                }
                for a in alerts
            ],
            "assessments": [
                {
                    "id": x.id,
                    "member_id": x.member_id,
                    "at": iso(x.at),
                    "amount": x.amount,
                    "recipient": x.recipient,
                    "is_new": x.is_new,
                    "score": x.score,
                    "level": x.level,
                    "signals": x.signals,
                }
                for x in assessments
            ],
            "stats": {
                "blocked_today": sum(1 for a in alerts if a.status in DONE_ALERT and a.at >= today),
                "risky_transfers": sum(1 for x in assessments if x.level != "safe"),
            },
            "catalog": {
                "modes": [
                    {
                        "id": md.id,
                        "label": md.label,
                        "short": md.short,
                        "icon": md.icon,
                        "desc": md.desc,
                        "schedule": md.schedule,
                        "allow": sorted(md.allow) if md.allow is not None else None,
                        "allowed_mcc": md.allowed_mcc,
                    }
                    for md in MODES.values()
                ],
                "categories": {c.id: {"label": c.label, "mcc": list(c.mcc)} for c in CATEGORIES.values()},
                "banks": BANKS,
                "sms_presets": [
                    {
                        "id": p.id,
                        "kind": p.kind,
                        "category": p.category,
                        "sender_name": p.sender_name,
                        "sender_phone": p.sender_phone,
                    }
                    for p in SMS_PRESETS.values()
                ],
                "call_scripts": [script.to_dict() for script in CALL_SCRIPTS.values()],
                "loan_product": LOAN_PRODUCT.to_dict(),
            },
        }

    def _member_dict(self, m: Member) -> dict[str, Any]:
        acct = self.primary(m)
        spent = self.spent_today(m)
        ledger = list(
            self.s.scalars(select(LedgerEntry).where(LedgerEntry.member_id == m.id).order_by(LedgerEntry.at.desc()).limit(MAX_LEDGER))
        )
        notices = list(self.s.scalars(select(Notice).where(Notice.member_id == m.id).order_by(Notice.created_at.desc())))
        sms_rows = list(
            self.s.scalars(
                select(SmsMessage)
                .where(SmsMessage.member_id == m.id)
                .order_by(SmsMessage.at.desc(), SmsMessage.id.desc())
                .limit(MAX_LIST)
            )
        )
        frozen = self.is_frozen(m)
        caution = self.is_caution_mode(m)
        inc = self.active_incident(m.id) if caution else None
        return {
            "id": m.id,
            "role": m.role,
            "name": m.name,
            "nickname": m.nickname,
            "relation_label": m.relation_label,
            "guardian_relation": m.guardian_relation,
            "avatar": m.avatar,
            "balance": acct.balance,
            "account": self._account_dict(acct),
            "accounts": [self._account_dict(a) for a in m.accounts],
            "spent_today": spent,
            "daily_limit": m.daily_limit,
            "limit_range": {"min": m.limit_min, "max": m.limit_max, "step": m.limit_step},
            "approval_threshold": m.approval_threshold,
            "avg_transfer": self.avg_transfer(m),
            "mode": m.mode,
            "modes": list(m.allowed_modes),
            "require_approval_to_loosen": m.require_approval_to_loosen,
            "sleep_guard": m.sleep_guard,
            "sleep_active": m.sleep_guard and clock.is_night(clock.local_hour()),
            "is_frozen": frozen,
            "frozen_until": iso(m.frozen_until) if frozen else None,
            "frozen_source": m.frozen_source if frozen else None,
            "caution_mode": caution,
            "caution_until": iso(m.caution_until) if caution else None,
            "paired_at": iso(m.paired_at),
            "consent_at": iso(m.consent_at),
            "active_incident": self._incident_dict(inc) if inc else None,
            "sms_messages": [self._sms_dict(x) for x in sms_rows],
            "sms_conversations": self._sms_conversations(sms_rows),
            "contacts": [
                {"id": c.id, "name": c.name, "relation": c.relation, "bank": c.bank, "number": mask_account(c.account_digits)}
                for c in m.contacts
            ],
            "ledger": [
                {
                    "id": e.id,
                    "kind": e.kind,
                    "title": e.title,
                    "desc": e.desc,
                    "amount": e.amount,
                    "emoji": e.emoji,
                    "tag": e.tag,
                    "tone": e.tone,
                    "category": e.category,
                    "at": iso(e.at),
                }
                for e in ledger
            ],
            "notices": [
                {
                    "id": n.id,
                    "request_id": n.request_id,
                    "status": n.status,
                    "title": n.title,
                    "amount": n.amount,
                    "reason": n.reason,
                    "created_at": iso(n.created_at),
                }
                for n in notices
            ],
            "merchants": [
                {**self._merchant_dict(mc), "check": self.check_payment(m, mc, spent).to_dict()} for mc in MERCHANTS.get(m.id, [])
            ],
        }

    @staticmethod
    def _sms_dict(msg: SmsMessage) -> dict[str, Any]:
        return {
            "id": msg.id,
            "member_id": msg.member_id,
            "sender_name": msg.sender_name,
            "sender_phone": msg.sender_phone,
            "body": msg.body,
            "level": msg.level,
            "reasons": list(msg.reasons or []),
            "explanation": msg.explanation,
            "rule_level": msg.rule_level,
            "source": msg.source,
            "links": list(msg.links or []),
            "phones": list(msg.phones or []),
            "at": iso(msg.at),
        }

    @classmethod
    def _sms_conversations(cls, rows_desc: list[SmsMessage]) -> list[dict[str, Any]]:
        grouped: dict[str, list[SmsMessage]] = {}
        for msg in rows_desc:
            grouped.setdefault(msg.sender_phone, []).append(msg)
        conversations: list[dict[str, Any]] = []
        for phone, msgs in grouped.items():
            latest = msgs[0]
            chronological = [cls._sms_dict(x) for x in reversed(msgs)]
            conversations.append(
                {
                    "sender_phone": phone,
                    "sender_name": latest.sender_name,
                    "last_message": cls._sms_dict(latest),
                    "danger_count": sum(1 for x in msgs if x.level == "danger"),
                    "messages": chronological,
                }
            )
        return conversations

    @staticmethod
    def _account_dict(a: Account) -> dict[str, Any]:
        preview = (
            calculate_savings_cancellation(
                a.balance,
                a.interest_rate,
                a.early_cancel_rate,
                accrued_interest=a.accrued_interest,
            ).to_dict()
            if a.kind in ("SAVINGS", "DEPOSIT") and a.status == "active"
            else None
        )
        return {
            "id": a.id,
            "name": a.name,
            "bank": a.bank,
            "number": a.number,
            "kind": a.kind,
            "balance": a.balance,
            "withdrawal_blocked": a.withdrawal_blocked,
            "interest_rate": a.interest_rate,
            "early_cancel_rate": a.early_cancel_rate,
            "maturity_date": iso(a.maturity_date),
            "accrued_interest": a.accrued_interest,
            "status": a.status,
            "early_cancel_preview": preview,
        }

    @staticmethod
    def _merchant_dict(mc: Merchant) -> dict[str, Any]:
        return {
            "id": mc.id,
            "name": mc.name,
            "category": mc.category,
            "category_label": CATEGORIES[mc.category].label,
            "mcc": mc.mcc,
            "amount": mc.amount,
            "emoji": mc.emoji,
        }

    @staticmethod
    def _request_dict(r: ApprovalRequest) -> dict[str, Any]:
        return {
            "id": r.id,
            "member_id": r.member_id,
            "type": r.type,
            "title": r.title,
            "amount": r.amount,
            "detail": r.detail,
            "risk": r.risk,
            "incident_id": (r.payload or {}).get("incident_id"),
            "status": r.status,
            "channel": r.channel,
            "created_at": iso(r.created_at),
            "expires_at": iso(r.expires_at),
            "reconfirm_until": iso(r.reconfirm_until),
            "decided_at": iso(r.decided_at),
            "decided_by": r.decided_by,
            "decision_reason": r.decision_reason,
            "fail_reason": r.fail_reason,
        }

    @staticmethod
    def _call_dict(c: CallSession) -> dict[str, Any]:
        return {
            "id": c.id,
            "caller_id": c.caller_id,
            "callee_id": c.callee_id,
            "member_id": c.member_id,
            "peer_name": c.peer_name,
            "peer_phone": c.peer_phone,
            "status": c.status,
            "analyzed": c.analyzed,
            "warning_level": c.warning_level,
            "warning_reasons": list(c.warning_reasons or []),
            "warning_explanation": c.warning_explanation,
            "created_at": iso(c.created_at),
            "answered_at": iso(c.answered_at),
            "ended_at": iso(c.ended_at),
        }

    @staticmethod
    def _incident_dict(inc: Incident) -> dict[str, Any]:
        return {
            "id": inc.id,
            "member_id": inc.member_id,
            "status": inc.status,
            "started_at": iso(inc.started_at),
            "expires_at": iso(inc.expires_at),
            "ended_at": iso(inc.ended_at),
            "ended_by": inc.ended_by,
            "items": [
                {
                    "id": item.id,
                    "kind": item.kind,
                    "summary": item.summary,
                    "detail": item.detail,
                    "at": iso(item.at),
                }
                for item in inc.items
            ],
        }

    def integration_logs(self, limit: int = 30) -> list[dict[str, Any]]:
        rows = self.s.scalars(select(IntegrationLog).order_by(IntegrationLog.at.desc()).limit(max(1, min(limit, 200))))
        return [
            {"id": r.id, "at": iso(r.at), "channel": r.channel, "action": r.action, "target": r.target, "message": r.message}
            for r in rows
        ]

    # ------------------------------------------------------------------ 불편한 점 보내기 (기획서 7.1 Ⅲ-③)
    def submit_feedback(self, member_id: str, category: str, message: str = "") -> dict[str, Any]:
        clean_category = (category or "").strip()
        if not clean_category:
            raise DomainError("category", "불편한 점 종류를 선택해 주세요.")
        clean_message = (message or "").strip()
        if len(clean_message) > 300:
            raise DomainError("message", "한 줄 의견은 300자 이내로 적어 주세요.")
        # 등록된 사용자이거나 guardian이면 통과, 알 수 없는 id면 오류
        self.member(member_id)
        row = UserFeedback(
            id=uid("fb"),
            member_id=member_id,
            category=clean_category[:40],
            message=clean_message,
            created_at=clock.now(),
        )
        self.s.add(row)
        self.s.flush()
        return {
            "status": "saved",
            "feedback": {
                "id": row.id,
                "member_id": row.member_id,
                "category": row.category,
                "message": row.message,
                "created_at": iso(row.created_at),
            },
        }

    # ------------------------------------------------------------------ 보이스피싱·스미싱 LLM RAG 탐지 시스템
    def analyze_phishing(
        self,
        text: str,
        *,
        channel: str = "auto",
        sender_phone: str = "",
        sender_name: str = "",
        top_k: int = 5,
        use_llm: bool = True,
    ) -> dict[str, Any]:
        """단독/통합 보이스피싱·스미싱 LLM RAG 분석을 수행하고 근거 사례·공식 통계·권고 조치를 반환합니다."""
        clean_text = (text or "").strip()
        if not clean_text:
            raise DomainError("empty-text", "분석할 통화 내용이나 문자 본문을 입력해 주세요.", 400)

        clean_phone = (sender_phone or "").strip()
        clean_name = (sender_name or "").strip()
        links = extract_links(clean_text)
        phones = extract_phones(clean_text, clean_phone)

        resolved_channel = (channel or "auto").strip().lower()
        if resolved_channel not in ("call", "sms"):
            is_sms = bool(clean_phone or clean_name or links or clean_text.startswith("["))
            resolved_channel = "sms" if is_sms else "call"

        if resolved_channel == "sms":
            first_pass = assess_sms_rules(clean_phone, clean_text, sender_name=clean_name)
        else:
            first_pass = assess_call_rules(clean_text)

        k = max(1, min(int(top_k or 5), 10))
        if self.gw.rag is not None:
            rag_res = self.gw.rag.retrieve_and_assess(
                clean_text,
                channel=resolved_channel,
                sender_phone=clean_phone,
                sender_name=clean_name,
                top_k=k,
            )
        else:
            rag_res = empty_rag_result(resolved_channel)

        llm_mode = "openrouter" if isinstance(self.gw.llm, OpenRouterLlmGateway) else "mock"
        screening_meta: dict[str, Any] | None = None
        stage2_invoked = False
        if use_llm:
            if resolved_channel == "sms":
                verdict, rec = self.gw.llm.judge_sms(clean_phone, clean_text, first_pass, rag_result=rag_res)
                self._integrate(rec)
            elif self._has_two_stage_ai():
                lines = [ln.strip() for ln in clean_text.splitlines() if ln.strip()]
                latest = lines[-1] if lines else clean_text
                verdict, screening_meta, stage2_invoked = self._run_two_stage_call_analysis(
                    latest,
                    clean_text,
                    recent_turns=lines[-6:],
                    speaker="remote",
                )
                llm_mode = "two_stage_ai_rag"
            else:
                verdict, rec = self.gw.llm.judge_call(clean_text, first_pass, rag_result=rag_res)
                self._integrate(rec)
        else:
            base = replace(first_pass, rule_level=first_pass.level, source="rule", cached=False)
            verdict = _attach_rag_metadata(
                base,
                rag_res if rag_res.index_ready else None,
                channel=resolved_channel,
                upgrade_level=True,
                elevated_source="rag",
            )
            llm_mode = "rag_only"

        # 최종 위험 점수(0~99) 산출: 최종 판정 단계와 RAG 점수를 일관성 있게 결합
        rag_score = rag_res.rag_score if rag_res.index_ready else 0
        if verdict.level == "danger":
            final_score = max(78, rag_score)
        elif verdict.level == "caution":
            final_score = max(48, min(74, rag_score if rag_score >= 45 else 56))
        else:
            final_score = min(28, rag_score)

        phishing_type = verdict.phishing_type or (rag_res.predicted_category if verdict.level != "low" else "normal")
        if verdict.level == "low":
            phishing_type = "normal"
        type_label = CATEGORY_LABELS.get(phishing_type, CATEGORY_LABELS["voice_phishing_general"])
        actions = list(RECOMMENDED_ACTIONS.get(phishing_type, RECOMMENDED_ACTIONS["voice_phishing_general"]))

        llm_meta: dict[str, Any] = {
            "model": getattr(self.gw.call_judge, "model", "")
            if (resolved_channel == "call" and self.gw.call_judge is not None)
            else getattr(self.gw.llm, "model", ""),
            "screener_model": getattr(self.gw.call_screener, "model", ""),
            "mode": llm_mode,
            "use_llm": bool(use_llm),
            "rag_augmented": bool(rag_res.index_ready),
        }
        if screening_meta is not None:
            llm_meta["stage1_screening"] = screening_meta
            llm_meta["stage2_invoked"] = stage2_invoked

        return {
            "channel": resolved_channel,
            "verdict": {
                **verdict.to_dict(),
                "risk_score": final_score,
                "phishing_type": phishing_type,
                "phishing_type_label": type_label,
                "recommended_actions": actions,
            },
            "rule_analysis": {
                "level": first_pass.level,
                "reasons": list(first_pass.reasons),
                "explanation": first_pass.explanation,
                "links": links,
                "phones": phones,
            },
            "rag_analysis": rag_res.to_dict(),
            "llm_meta": llm_meta,
        }

    def search_rag(
        self,
        query: str,
        *,
        top_k: int = 5,
        channel: str = "auto",
        include_normal: bool = False,
        include_stats: bool = True,
    ) -> dict[str, Any]:
        clean = (query or "").strip()
        if not clean:
            raise DomainError("empty-query", "검색할 문장이나 키워드를 입력해 주세요.", 400)
        if self.gw.rag is None:
            return {"query": clean, "ready": False, "cases": [], "stats": [], "normal": [], "latency_ms": 0.0}
        return self.gw.rag.search(
            clean,
            top_k=max(1, min(int(top_k or 5), 15)),
            channel=(channel or "auto").strip().lower(),
            include_normal=include_normal,
            include_stats=include_stats,
        )

    def rag_stats(self) -> dict[str, Any]:
        if self.gw.rag is None:
            return {"ready": False, "manifest": {}, "counts": {}, "official_stats": {}}
        return self.gw.rag.stats_summary()

    def rag_demo_samples(self) -> dict[str, Any]:
        samples_path = Path(self.settings.rag_index_path).resolve().parent / "demo_samples.json"
        if samples_path.is_file():
            try:
                items = json.loads(samples_path.read_text(encoding="utf-8"))
                return {"samples": items}
            except Exception:
                pass
        return {"samples": []}
