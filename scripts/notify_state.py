"""
notify_state.py
===============
日次サマリーの送信記録（data/notify_state.json）。同じ日の自動実行が2通目を送らないようにする。

起動元は2つある（GitHubの定時実行と、PCのタスクスケジューラ scripts/trigger_daily.ps1）。
定時実行は数時間遅れる・起動しないことがあるため両方を残し、この記録で重複を防ぐ。

- 「日」は JST 06:00 で区切る。深夜まで遅れた定時実行は前日分として扱う
  （区切りが 00:00 だと、深夜の実行が当日分を送ったことになり、朝の通知が出なくなる）
- 抑止するのは自動実行の日次サマリーと取得エラー通知だけ。手動実行は必ず送る。
  Tier到達通知はこの記録を見ない（重複は triggered.json で防ぐ）
- 記録するのは、日次サマリーの送信に成功したときだけ
"""

import json
from datetime import datetime, timedelta
from pathlib import Path

STATE_PATH = Path(__file__).parent.parent / "data" / "notify_state.json"
KEY_SUMMARY = "daily_summary"
DAY_START_HOUR = 6                 # 日の区切り（JST）
AUTO_ENV = "BASELINE_AUTO"         # monitor.yml が自動実行のときに "true" を設定する


def notify_day(now_jst: datetime) -> str:
    """通知の「日」（YYYY-MM-DD）。JSTの時刻を渡す。06:00より前は前日。"""
    return (now_jst - timedelta(hours=DAY_START_HOUR)).date().isoformat()


def is_auto_run(env) -> bool:
    """GitHubの定時実行、またはPCのタスクからの起動か。"""
    return str(env.get(AUTO_ENV, "")).strip().lower() == "true"


def load_state(path: Path = STATE_PATH) -> dict:
    """送信記録を読む。ファイルがない・壊れている場合は空（＝未送信として送る）。"""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def already_sent(state: dict, day: str) -> bool:
    return state.get(KEY_SUMMARY) == day


def record_sent(day: str, path: Path = STATE_PATH) -> None:
    """日次サマリーを送った日を記録する。"""
    state = load_state(path)
    state[KEY_SUMMARY] = day
    path.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
