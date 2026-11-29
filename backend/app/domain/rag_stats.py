"""공공데이터포털(data.go.kr) 경찰청 공식 통계 파서 및 스미싱·보이스피싱 유형 지식 카드 생성기.

다운로드한 4종의 공식 CSV(CP949/UTF-8)를 구조화된 통계 요약과
RAG 검색용 한국어 지식 문서로 변환합니다.
"""

from __future__ import annotations

import csv
from pathlib import Path
from typing import Any

# 한국 보이스피싱·스미싱 유형 분류 체계 (금융감독원·경찰청 분류 기준)
CATEGORY_LABELS: dict[str, str] = {
    "impersonation_prosecutor": "기관사칭형 (검찰·경찰·수사기관)",
    "impersonation_fss": "기관사칭형 (금융감독원·금융당국)",
    "loan_fraud": "대출사기형 (저금리·대환·정부지원)",
    "smishing_malware": "스미싱·악성앱·원격제어 연계형",
    "messenger_family": "메신저·지인사칭형",
    "voice_phishing_general": "기타 전화금융사기",
    "normal": "정상 대화·안내",
}

# 한국어 보이스피싱·스미싱 주요 수법별 대응 수칙
RECOMMENDED_ACTIONS: dict[str, list[str]] = {
    "impersonation_prosecutor": [
        "검찰·경찰은 전화나 문자로 구속영장·출석요구서 확인이나 계좌 이체를 절대 요구하지 않습니다.",
        "즉시 통화를 끊고 해당 기관의 공식 대표번호(112, 검찰청 1301)로 직접 사실 여부를 확인하세요.",
        "가족이나 보호자에게 바로 알리고, 의심 계좌로 송금하거나 적금을 해지하지 마세요.",
    ],
    "impersonation_fss": [
        "금융감독원은 '안전계좌'로 자금을 옮기거나 적금 만기 전 해지를 절대 요구하지 않습니다.",
        "즉시 통화를 중단하고 금융감독원 공식 번호(1332)나 거래 은행 고객센터에 직접 확인하세요.",
        "이미 개인정보나 계좌 정보를 알려줬다면 즉시 SOS 계좌 동결 및 지급정지(112)를 진행하세요.",
    ],
    "loan_fraud": [
        "저금리 대환·정부지원 대출을 명목으로 기존 대출 선상환, 팀장 개인계좌 입금, 수수료 예치를 요구하면 100% 사기입니다.",
        "신용평점 상향을 위한 편법 거래나 거래실적 쌓기 요구에 절대 응하지 마세요.",
        "대출은 반드시 거래 은행 공식 앱이나 영업점 창구에서 직접 상담하세요.",
    ],
    "smishing_malware": [
        "문자 속 출처 불명의 인터넷 주소(URL)는 절대 누르지 말고, 안내된 앱(APK·원격제어 앱)을 설치하지 마세요.",
        "이미 링크를 눌렀거나 앱을 설치했다면 비행기 탑승 모드로 전환하고 다른 전화기로 112·금융사 신고 후 기기를 초기화하세요.",
        "해외결제·택배·환급금 문자는 문자 안 전화번호가 아닌 카드사·택배사 공식 번호로 확인하세요.",
    ],
    "messenger_family": [
        "가족·지인이 '휴대폰 고장·액정 파손'을 이유로 대리 결제, 상품권 구매, 원격 앱 설치, 신분증 사진을 요구하면 반드시 기존 번호로 직접 통화해 확인하세요.",
        "신분증 사진·계좌 비밀번호·인증번호는 가족이라도 문자나 메신저로 보내지 마세요.",
    ],
    "voice_phishing_general": [
        "비밀로 하라고 강요하거나 지금 당장 처리하라고 재촉하면 보이스피싱 가능성이 매우 높습니다.",
        "통화를 끊고 보호자 또는 경찰청(112)·금융감독원(1332)에 먼저 확인하세요.",
    ],
    "normal": [
        "사기 의심 징후가 발견되지 않은 일반 연락입니다.",
        "다만 낯선 링크나 금전 요구가 뒤따른다면 언제든 보호자와 상의해 주세요.",
    ],
}


def read_csv_auto(path: Path) -> list[dict[str, str]]:
    """CP949 / EUC-KR / UTF-8-SIG 인코딩을 자동 감지해 CSV를 딕셔너리 목록으로 읽습니다."""
    for enc in ("utf-8-sig", "cp949", "euc-kr", "utf-8"):
        try:
            with path.open("r", encoding=enc, newline="") as f:
                return list(csv.DictReader(f))
        except UnicodeDecodeError:
            continue
    raise ValueError(f"CSV 파일 인코딩을 해석할 수 없습니다: {path}")


def _to_int(val: Any) -> int:
    s = str(val or "").replace(",", "").strip()
    try:
        return int(float(s))
    except ValueError:
        return 0


def load_official_statistics(data_go_kr_dir: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """공공데이터포털 CSV 4종을 읽어 구조화 통계 딕셔너리와 RAG 지식 문서를 반환합니다."""
    stats: dict[str, Any] = {
        "voice_phishing_yearly": [],
        "info_theft_yearly": [],
        "regional_damage_eok": [],
        "jeonbuk_monthly_2025": [],
        "highlights": {},
        "sources": [],
    }
    docs: list[dict[str, Any]] = []

    if not data_go_kr_dir.is_dir():
        return stats, docs

    # 1. 경찰청_보이스피싱 현황 (15063815)
    vp_path = data_go_kr_dir / "npa_voice_phishing_stats_15063815.csv"
    if vp_path.is_file():
        rows = read_csv_auto(vp_path)
        yearly = []
        for r in rows:
            year = (r.get("구분") or "").strip()
            imp_cnt = _to_int(r.get("기관사칭형_발생건수"))
            imp_dmg = _to_int(r.get("기관사칭형_피해액_억원"))
            imp_arr = _to_int(r.get("기관사칭형_검거인원"))
            loan_cnt = _to_int(r.get("대출사기형_발생건수"))
            loan_dmg = _to_int(r.get("대출사기형_피해액_억원"))
            loan_arr = _to_int(r.get("대출사기형_검거인원"))
            yearly.append(
                {
                    "year": year,
                    "impersonation_cases": imp_cnt,
                    "impersonation_damage_eok": imp_dmg,
                    "impersonation_arrests": imp_arr,
                    "loan_fraud_cases": loan_cnt,
                    "loan_fraud_damage_eok": loan_dmg,
                    "loan_fraud_arrests": loan_arr,
                    "total_cases": imp_cnt + loan_cnt,
                    "total_damage_eok": imp_dmg + loan_dmg,
                }
            )
        stats["voice_phishing_yearly"] = yearly
        stats["sources"].append(
            {
                "id": "15063815",
                "name": "경찰청_보이스피싱 현황",
                "file": vp_path.name,
                "rows": len(yearly),
            }
        )
        if yearly:
            latest = yearly[-1]
            prev = yearly[-2] if len(yearly) >= 2 else latest
            imp_avg_man = int(round(latest["impersonation_damage_eok"] * 10000 / max(1, latest["impersonation_cases"])))
            loan_avg_man = int(round(latest["loan_fraud_damage_eok"] * 10000 / max(1, latest["loan_fraud_cases"])))
            stats["highlights"]["latest_year"] = latest["year"]
            stats["highlights"]["total_cases_latest"] = latest["total_cases"]
            stats["highlights"]["total_damage_eok_latest"] = latest["total_damage_eok"]
            stats["highlights"]["impersonation_cases_latest"] = latest["impersonation_cases"]
            stats["highlights"]["impersonation_damage_eok_latest"] = latest["impersonation_damage_eok"]
            stats["highlights"]["loan_fraud_cases_latest"] = latest["loan_fraud_cases"]
            stats["highlights"]["loan_fraud_damage_eok_latest"] = latest["loan_fraud_damage_eok"]
            stats["highlights"]["impersonation_avg_damage_manwon"] = imp_avg_man
            stats["highlights"]["loan_fraud_avg_damage_manwon"] = loan_avg_man

            docs.append(
                {
                    "doc_id": "stat_npa_vishing_impersonation",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "impersonation_prosecutor",
                    "channel": "both",
                    "source": "경찰청 공식 통계 (data.go.kr #15063815)",
                    "split": "reference",
                    "title": f"{latest['year']}년 경찰청 기관사칭형 보이스피싱 공식 통계",
                    "text": (
                        f"경찰청 공식 통계에 따르면 {latest['year']}년 기관사칭형 보이스피싱(검찰·경찰·금융감독원·법원·국세청 사칭)은 "
                        f"총 {latest['impersonation_cases']:,}건 발생했고 피해액은 {latest['impersonation_damage_eok']:,}억 원에 달합니다. "
                        f"전년({prev['year']}년 {prev['impersonation_damage_eok']:,}억 원) 대비 크게 증가했으며, "
                        f"사건 1건당 평균 피해액이 약 {imp_avg_man:,}만 원으로 적금·예금 해지 및 고액 이체 피해가 집중됩니다. "
                        f"검거 인원은 {latest['impersonation_arrests']:,}명입니다."
                    ),
                }
            )
            docs.append(
                {
                    "doc_id": "stat_npa_vishing_loan",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "loan_fraud",
                    "channel": "both",
                    "source": "경찰청 공식 통계 (data.go.kr #15063815)",
                    "split": "reference",
                    "title": f"{latest['year']}년 경찰청 대출사기형 보이스피싱 공식 통계",
                    "text": (
                        f"경찰청 공식 통계에 따르면 {latest['year']}년 대출사기형 보이스피싱(저금리 대환대출·정부지원·신용평점 상향 빙자)은 "
                        f"총 {latest['loan_fraud_cases']:,}건 발생했고 피해액은 {latest['loan_fraud_damage_eok']:,}억 원(건당 평균 약 {loan_avg_man:,}만 원)입니다. "
                        f"전체 보이스피싱은 {latest['total_cases']:,}건, 총 피해액 {latest['total_damage_eok']:,}억 원으로 집계되었습니다."
                    ),
                }
            )

    # 2. 경찰청_정보탈취 연계형 범죄 현황 (15158413)
    it_path = data_go_kr_dir / "npa_info_theft_crime_stats_15158413.csv"
    if it_path.is_file():
        rows = read_csv_auto(it_path)
        by_year: dict[str, dict[str, Any]] = {}
        for r in rows:
            yr = (r.get("연도") or "").strip()
            kind = (r.get("구분") or "").strip()
            entry = by_year.setdefault(yr, {"year": yr})
            prefix = "cases" if "발생" in kind else "arrests"
            entry[f"messenger_{prefix}"] = _to_int(r.get("메신저피싱"))
            entry[f"smishing_{prefix}"] = _to_int(r.get("스미싱"))
            entry[f"bodycam_{prefix}"] = _to_int(r.get("몸캠피싱"))
            entry[f"other_{prefix}"] = _to_int(r.get("정보탈취_기타"))
        info_list = sorted(by_year.values(), key=lambda x: x["year"])
        stats["info_theft_yearly"] = info_list
        stats["sources"].append(
            {
                "id": "15158413",
                "name": "경찰청_정보탈취 연계형 범죄 현황",
                "file": it_path.name,
                "rows": len(rows),
            }
        )
        if info_list:
            latest = info_list[-1]
            prev = info_list[-2] if len(info_list) >= 2 else latest
            stats["highlights"]["smishing_cases_latest"] = latest.get("smishing_cases", 0)
            stats["highlights"]["messenger_cases_latest"] = latest.get("messenger_cases", 0)
            docs.append(
                {
                    "doc_id": "stat_npa_smishing",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "smishing_malware",
                    "channel": "sms",
                    "source": "경찰청 공식 통계 (data.go.kr #15158413)",
                    "split": "reference",
                    "title": f"{latest['year']}년 경찰청 스미싱·악성링크 정보탈취 범죄 통계",
                    "text": (
                        f"경찰청 정보탈취 연계형 범죄 공식 통계에 따르면 스미싱(악성 URL·앱 설치 유도 문자 사기)은 "
                        f"{prev['year']}년 {prev.get('smishing_cases', 0):,}건, {latest['year']}년 {latest.get('smishing_cases', 0):,}건이 발생했습니다. "
                        f"기타 정보탈취 범죄도 {latest.get('other_cases', 0):,}건 발생했으며, 문자 속 출처 불명 링크 클릭 후 악성 앱 설치로 "
                        f"전화 가로채기·금융정보 탈취로 이어지는 복합 피해가 빈번합니다."
                    ),
                }
            )
            docs.append(
                {
                    "doc_id": "stat_npa_messenger_phishing",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "messenger_family",
                    "channel": "sms",
                    "source": "경찰청 공식 통계 (data.go.kr #15158413)",
                    "split": "reference",
                    "title": f"{latest['year']}년 경찰청 메신저피싱 공식 통계",
                    "text": (
                        f"경찰청 공식 통계에 따르면 가족·지인을 사칭하는 메신저피싱은 "
                        f"{prev['year']}년 {prev.get('messenger_cases', 0):,}건에서 {latest['year']}년 {latest.get('messenger_cases', 0):,}건으로 증가했습니다. "
                        f"주로 휴대폰 액정 파손·수리·인증 요청을 빙자해 원격제어 앱 설치나 신분증·계좌 정보 전송을 요구합니다."
                    ),
                }
            )

    # 3. 경찰청_전화금융사기 시도청별 피해금액 현황 (15157710)
    reg_path = data_go_kr_dir / "npa_regional_damage_stats_15157710.csv"
    if reg_path.is_file():
        rows = read_csv_auto(reg_path)
        regions = []
        for r in rows:
            regions.append(
                {
                    "region": (r.get("시도청") or "").strip(),
                    "y2023": _to_int(r.get("2023년")),
                    "y2024": _to_int(r.get("2024년")),
                    "y2025": _to_int(r.get("2025년")),
                }
            )
        regions.sort(key=lambda x: x["y2025"], reverse=True)
        stats["regional_damage_eok"] = regions
        stats["sources"].append(
            {
                "id": "15157710",
                "name": "경찰청_전화금융사기 시도청별 피해금액 현황",
                "file": reg_path.name,
                "rows": len(regions),
            }
        )
        if regions:
            top5 = ", ".join(f"{x['region']} {x['y2025']:,}억 원" for x in regions[:5])
            total_25 = sum(x["y2025"] for x in regions)
            total_24 = sum(x["y2024"] for x in regions)
            total_23 = sum(x["y2023"] for x in regions)
            docs.append(
                {
                    "doc_id": "stat_npa_regional_damage",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "voice_phishing_general",
                    "channel": "both",
                    "source": "경찰청 공식 통계 (data.go.kr #15157710)",
                    "split": "reference",
                    "title": "2023~2025년 시도청별 보이스피싱 피해금액 현황",
                    "text": (
                        f"경찰청 시도청별 보이스피싱 피해금액 통계에 따르면 전국 총 피해액은 "
                        f"2023년 {total_23:,}억 원 → 2024년 {total_24:,}억 원 → 2025년 {total_25:,}억 원으로 급증했습니다. "
                        f"2025년 상위 피해 지역은 {top5} 순이며, 전국 모든 시도에서 보이스피싱 피해가 증가 추세입니다."
                    ),
                }
            )

    # 4. 전북경찰청_연도별 보이스피싱 현황 (15160051)
    jb_path = data_go_kr_dir / "jb_police_yearly_vishing_stats_15160051.csv"
    if jb_path.is_file():
        rows = read_csv_auto(jb_path)
        monthly = []
        for r in rows:
            monthly.append(
                {
                    "month": (r.get("구분") or "").strip(),
                    "total_cases": _to_int(r.get("발생 계")),
                    "impersonation_cases": _to_int(r.get("기관사칭형 발생")),
                    "loan_fraud_cases": _to_int(r.get("대출사기형 발생")),
                    "messenger_cases": _to_int(r.get("메신저피싱 발생")),
                    "bodycam_cases": _to_int(r.get("몸캠피싱 발생")),
                    "arrests": _to_int(r.get("검거 계")),
                }
            )
        stats["jeonbuk_monthly_2025"] = monthly
        stats["sources"].append(
            {
                "id": "15160051",
                "name": "전북경찰청_연도별 보이스피싱 현황",
                "file": jb_path.name,
                "rows": len(monthly),
            }
        )
        if monthly:
            tot = sum(m["total_cases"] for m in monthly)
            imp = sum(m["impersonation_cases"] for m in monthly)
            loan = sum(m["loan_fraud_cases"] for m in monthly)
            msg = sum(m["messenger_cases"] for m in monthly)
            docs.append(
                {
                    "doc_id": "stat_jb_monthly_2025",
                    "doc_type": "official_stat",
                    "label": -1,
                    "category": "voice_phishing_general",
                    "channel": "both",
                    "source": "전북경찰청 공식 통계 (data.go.kr #15160051)",
                    "split": "reference",
                    "title": "2025년 월별 피싱 유형 발생 비중 (전북경찰청)",
                    "text": (
                        f"전북경찰청 2025년 월별 피싱 현황에 따르면 연간 총 {tot:,}건 중 "
                        f"기관사칭형 {imp:,}건, 대출사기형 {loan:,}건, 메신저피싱 {msg:,}건이 연중 꾸준히 발생했습니다. "
                        f"기관사칭형과 대출사기형 전화 사기뿐 아니라 메신저·문자 연계 사기가 결합해 피해를 유발합니다."
                    ),
                }
            )

    return stats, docs


def build_smishing_playbook_docs() -> list[dict[str, Any]]:
    """스미싱 및 다채널(문자→전화→금융행동) 피싱 수법 지식 카드를 생성합니다."""
    return [
        {
            "doc_id": "playbook_smishing_agency",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "impersonation_prosecutor",
            "channel": "sms",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "공공·수사기관 사칭 스미싱 (검찰 출석요구서·법원 등기·대포통장)",
            "text": (
                "서울중앙지검, 검찰청, 경찰청, 사이버수사대, 법원 등기, 국세청, 국민건강보험공단을 사칭해 "
                "대포통장 개설, 명의도용 사건 접수, 사건번호, 구속영장, 출석요구서, 압류 결정문, 미수령 환급금 조회를 "
                "안내하며 출처 불명 URL 링크 클릭이나 담당 수사관·조사관 번호로 전화하도록 유도하는 대표적 스미싱 수법입니다."
            ),
        },
        {
            "doc_id": "playbook_smishing_overseas_delivery",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "smishing_malware",
            "channel": "sms",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "해외결제·택배·관세청 통관 보류 사칭 스미싱 (전화 유도형)",
            "text": (
                "[국외발신] 또는 [국제발신], 070 번호로 해외결제·해외직구 승인완료, 본인이 아닐 경우 즉시 신고 바랍니다, "
                "택배 주소지 불명 배송 보류, 우체국 등기 반송, 관세청 통관 보류 개인통관번호 확인 문자를 보내 "
                "가짜 고객센터 전화번호로 전화를 걸게 하거나 악성 링크(URL) 클릭 및 원격제어·보안 앱 설치를 유도합니다."
            ),
        },
        {
            "doc_id": "playbook_smishing_family_messenger",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "messenger_family",
            "channel": "sms",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "가족·자녀 사칭 폰 고장·액정 파손 스미싱/메신저피싱",
            "text": (
                "엄마·아빠 나 폰이 고장나서 액정 파손 수리 맡겼어, 임시 번호야, 급하게 본인 확인이나 보험 청구가 필요해 "
                "라며 원격제어 앱(팀뷰어 등) 설치 링크를 보내거나 신분증 사진, 계좌번호, 비밀번호, 상품권 핀번호를 요구하는 "
                "가족·지인 사칭 메신저피싱 및 스미싱 수법입니다."
            ),
        },
        {
            "doc_id": "playbook_fss_safe_account",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "impersonation_fss",
            "channel": "both",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "금융감독원 사칭 적금 해지·안전계좌 이체·비밀 강요 수법",
            "text": (
                "금융감독원 민원실·자산보호팀 조사관을 사칭해 명의도용·대포통장 연루로 계좌동결 및 지급정지가 예정되었다고 "
                "협박하며 노후 적금·정기예금을 만기 전 중도해지하고 국가안전계좌·보호계좌로 전액 이체 또는 현금 인출을 요구합니다. "
                "수사 기밀이라며 가족이나 은행 창구 직원에게 절대 말하지 말고 인테리어 비용 등으로 둘러대라고 강요합니다."
            ),
        },
        {
            "doc_id": "playbook_loan_repayment_fraud",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "loan_fraud",
            "channel": "both",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "정부지원 저금리 대환대출·신용평점 상향·법무사 선상환 사기",
            "text": (
                "서민금융진흥원, 정부지원 저금리 대환대출, 햇살론, 시중은행·캐피탈·저축은행 담당자 또는 법무사를 사칭해 "
                "대출 승인을 위해 신용등급·신용평점 상향, 기존 대출 상환, 팀장 개인계좌 입금, 거래실적 예치금, "
                "기존 적금 해지나 카카오톡·문자로 보낸 대출 신청 앱 설치를 요구하는 전형적인 대출사기형 보이스피싱입니다."
            ),
        },
        {
            "doc_id": "playbook_remote_app_intercept",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "smishing_malware",
            "channel": "both",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "악성 보안앱·원격제어 앱 설치 및 전화 가로채기 수법",
            "text": (
                "계정 명의도용이나 악성코드 감염 점검, 본인 확인, 대출 약정서 작성을 핑계로 문자나 카카오톡 링크를 눌러 "
                "보안 앱·원격제어 앱(APK)을 설치하게 한 뒤, 피해자가 112·금감원·은행에 확인 전화를 걸어도 사기범에게 연결되게 "
                "전화를 가로채고 금융 앱을 원격 조작해 자금을 편취하는 고위험 수법입니다."
            ),
        },
        {
            "doc_id": "playbook_smishing_tax_health",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "smishing_malware",
            "channel": "sms",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "국세청·건강보험공단 환급금·과태료·교통범칙금 사칭 스미싱",
            "text": (
                "국세청 미수령 환급금 지급 안내, 국민건강보험공단 본인부담금·장기요양 환급금 조회 및 계좌 등록, "
                "교통법규 위반 과태료·범칙금 조회, 쓰레기 무단투기 과태료 고지서 확인을 사칭해 "
                "출처 불명의 인터넷 주소(URL)를 누르거나 개인정보·계좌번호를 입력하도록 유도하는 공공기관 사칭 스미싱입니다."
            ),
        },
        {
            "doc_id": "playbook_smishing_obituary_wedding",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "smishing_malware",
            "channel": "sms",
            "source": "금융감독원·경찰청 피싱 수법 지식베이스",
            "split": "reference",
            "title": "모바일 부고장·청첩장·지인 경조사 사칭 악성링크 스미싱",
            "text": (
                "지인이나 동창을 사칭해 모바일 부고장, 장례식장 위치 안내, 모바일 청첩장 확인 문자를 보내며 "
                "단축 URL 링크를 클릭하게 해 악성 APK 앱을 설치시키고 주소록 탈취·소액결제·2차 스미싱 유포를 노리는 수법입니다."
            ),
        },
        {
            "doc_id": "playbook_call_bank_branch_evasion",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "impersonation_prosecutor",
            "channel": "call",
            "source": "금융감독원 실제 제보 수법 지식베이스",
            "split": "reference",
            "title": "은행 창구 직원 의심 회피·인테리어 비용 거짓 답변 및 통화 유지 강요",
            "text": (
                "은행 창구에 가서 고액 현금을 인출하거나 적금을 해지할 때 은행 직원이 사용처를 물으면 "
                "'인테리어 비용', '자녀 결혼 자금', '전세 보증금'이라고 둘러대라고 지시하고, "
                "불량 은행 직원이 연루되어 있으니 절대 수사 사실을 말하지 말고 전화를 끊지 않은 상태로 조용한 곳으로 이동하라는 전형적 보이스피싱 수법입니다."
            ),
        },
        {
            "doc_id": "playbook_call_team_leader_account",
            "doc_type": "phishing_playbook",
            "label": 1,
            "category": "loan_fraud",
            "channel": "call",
            "source": "금융감독원 실제 제보 수법 지식베이스",
            "split": "reference",
            "title": "대출 담당자·법무사 사칭 팀장 개인계좌 선입금 및 전산이관 사기",
            "text": (
                "시중은행·캐피탈·저축은행 대리·과장·법무사를 사칭해 기존 대출 상환, 신용평점 상향, 부정대납 해결, "
                "전산이관, 상환능력 확인용 20% 예치금을 명목으로 팀장 개인실명계좌나 가상계좌로 먼저 송금하도록 요구하는 대출빙자형 보이스피싱입니다."
            ),
        },
    ]
