import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

try:
    from tests import helpers  # noqa: F401  （リポジトリのルートから実行したとき）
except ImportError:
    import helpers  # noqa: F401  （tests/ を起点に実行したとき）

import monitor
import notify_state as ns

JST = timezone(timedelta(hours=9))
ROOT = Path(__file__).resolve().parent.parent


def at(day: int, hour: int, minute: int = 0) -> datetime:
    return datetime(2026, 12, day, hour, minute, tzinfo=JST)


class NotifyDayTest(unittest.TestCase):
    def test_day_changes_at_6am_jst(self):
        self.assertEqual(ns.notify_day(at(4, 5, 59)), "2026-12-03")   # 深夜まで遅れた実行は前日分
        self.assertEqual(ns.notify_day(at(4, 6, 0)), "2026-12-04")
        self.assertEqual(ns.notify_day(at(4, 6, 37)), "2026-12-04")
        self.assertEqual(ns.notify_day(at(4, 23, 59)), "2026-12-04")


class AutoRunTest(unittest.TestCase):
    def test_only_true_means_auto(self):
        self.assertTrue(ns.is_auto_run({"BASELINE_AUTO": "true"}))
        for env in ({}, {"BASELINE_AUTO": "false"}, {"BASELINE_AUTO": ""}):
            self.assertFalse(ns.is_auto_run(env))   # 手動実行・ローカル実行は必ず送る


class StateFileTest(unittest.TestCase):
    def test_record_then_already_sent(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "notify_state.json"
            self.assertFalse(ns.already_sent(ns.load_state(path), "2026-12-04"))   # ファイルがない＝未送信
            ns.record_sent("2026-12-04", path)
            self.assertTrue(ns.already_sent(ns.load_state(path), "2026-12-04"))
            self.assertFalse(ns.already_sent(ns.load_state(path), "2026-12-07"))

    def test_broken_file_is_treated_as_not_sent(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "notify_state.json"
            for broken in ("{", "[]"):
                path.write_text(broken, encoding="utf-8")
                self.assertEqual(ns.load_state(path), {})


class MonitorWiringTest(unittest.TestCase):
    """monitor.main() の通知と保存の分岐。取得・保存・送信はすべて差し替える（外部通信もファイル書き込みもしない）。"""

    def run_main(self, dry_run: bool = False, auto: bool = False, state: dict | None = None, send_ok: bool = True) -> dict:
        class FixedDatetime(datetime):
            @classmethod
            def now(cls, tz=None):
                return at(3, 9, 0)   # 2026-12-03（木）09:00 JST

        settings = helpers.load_settings()
        navs = {f["id"]: {"value": 10000.0, "as_of": "2026-12-02"} for f in settings["funds"]}
        names = ["sync_github_workflow", "save_peak", "save_triggered", "append_history", "generate", "record_sent",
                 "notify_daily_summary", "notify_tier_reached", "notify_fetch_error"]
        mocks = {n: mock.patch.object(monitor, n).start() for n in names}
        mock.patch.object(monitor, "datetime", FixedDatetime).start()
        mock.patch.object(monitor, "fetch_all_nav_quotes", return_value=navs).start()
        mock.patch.object(monitor, "fetch_market", return_value={}).start()
        mock.patch.object(monitor, "fetch_stocks", return_value=({}, {})).start()
        mock.patch.object(monitor, "load_state", return_value=state or {}).start()
        mock.patch.dict(os.environ, {"BASELINE_AUTO": "true" if auto else "false"}).start()
        self.addCleanup(mock.patch.stopall)
        mocks["notify_daily_summary"].return_value = send_ok
        monitor.main(dry_run=dry_run)
        return mocks

    def test_dry_run_does_not_mark_tiers_as_notified(self):
        m = self.run_main(dry_run=True)
        m["save_triggered"].assert_not_called()      # 通知していないTierを通知済みにしない
        m["notify_daily_summary"].assert_not_called()
        m["notify_tier_reached"].assert_not_called()
        m["record_sent"].assert_not_called()

    def test_manual_run_sends_even_if_already_sent(self):
        m = self.run_main(state={"daily_summary": "2026-12-03"})
        m["notify_daily_summary"].assert_called_once()
        m["record_sent"].assert_called_once_with("2026-12-03")
        m["save_triggered"].assert_called_once()

    def test_auto_run_skips_a_second_summary_and_error_notice(self):
        m = self.run_main(auto=True, state={"daily_summary": "2026-12-03"})
        m["notify_daily_summary"].assert_not_called()
        m["notify_fetch_error"].assert_not_called()   # 米国株を空にしているので、取得失敗はある
        m["record_sent"].assert_not_called()

    def test_failed_send_is_not_recorded(self):
        m = self.run_main(auto=True, send_ok=False)
        m["notify_daily_summary"].assert_called_once()
        m["notify_fetch_error"].assert_called_once()
        m["record_sent"].assert_not_called()


class WorkflowTest(unittest.TestCase):
    """monitor.yml が送信記録の仕組みに必要な設定を持つこと。"""

    def setUp(self):
        self.yml = (ROOT / ".github" / "workflows" / "monitor.yml").read_text(encoding="utf-8")

    def test_state_file_is_committed_and_exists(self):
        add_line = next(ln for ln in self.yml.splitlines() if ln.strip().startswith("git add "))
        self.assertIn("data/notify_state.json", add_line)
        self.assertTrue(ns.STATE_PATH.exists())          # ないと git add が失敗する

    def test_runs_are_serialized_and_read_the_latest_branch(self):
        self.assertIn("concurrency:", self.yml)
        self.assertIn("cancel-in-progress: false", self.yml)
        self.assertIn("ref: ${{ github.ref_name }}", self.yml)

    def test_schedule_and_pc_trigger_are_marked_auto(self):
        self.assertIn("github.event_name == 'schedule' || github.event.inputs.source == 'auto'", self.yml)
        script = (ROOT / "scripts" / "trigger_daily.ps1").read_text(encoding="utf-8")
        self.assertIn("source=auto", script)


if __name__ == "__main__":
    unittest.main()
