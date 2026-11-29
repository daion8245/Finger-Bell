# FingerBell 보이스피싱·스미싱 LLM RAG 데이터셋 안내

이 폴더에는 `phishing_dataset_links.csv`의 10개 출처에서 내려받은 원천 데이터(`raw/`, Git 미추적)와
빌드된 하이브리드 RAG 인덱스(`index/phishing_rag_index.joblib`, Git 미추적)가 저장됩니다.

## 데이터 출처 및 라이선스

1. **숭실대 KorCCVi** (`raw/korccvi/`)
   - `KorCCVi_v2_multimodal_calls.csv` (1,417건: 금감원 사기 706 + AI Hub 정상 711)
   - `df_data_vishing.csv` (사기 통화 695건)
   - `KorCCVi_v2.1.csv` (2,927건: 사기 695 / 정상 2,232)
   - `KorCCViD_v1.3.csv` (730건: 사기 121 / 정상 609)
   - `fss_source_file_mapping.csv` (금감원 원본 사례명 매핑 712건)
   - `transcripts/{vishing,non_vishing}/*.json` (화자 분리·구간 타임스탬프 전사 JSON 1,417개)
   - 이용조건: 재허가 불가 — 사기 통화는 금융감독원 보이스피싱 지킴이, 정상 통화는 AI Hub 이용조건을 따르며 저장소에 재배포하지 않습니다.

2. **공공데이터포털 경찰청 공식 통계** (`raw/data_go_kr/`)
   - `npa_voice_phishing_stats_15063815.csv` (경찰청 보이스피싱 현황 2016~2025)
   - `npa_info_theft_crime_stats_15158413.csv` (경찰청 정보탈취 연계형 범죄 현황 2018~2025: 스미싱·메신저피싱·몸캠피싱)
   - `jb_police_yearly_vishing_stats_15160051.csv` (전북경찰청 2025년 월별 보이스피싱 현황)
   - `npa_regional_damage_stats_15157710.csv` (경찰청 18개 시도청별 피해금액 현황 2023~2025)
   - 이용조건: 공공누리/이용허락범위 제한 없음.

## RAG 인덱스 재구축

```powershell
cd backend
.\.venv\Scripts\python.exe scripts/build_rag_index.py
```
