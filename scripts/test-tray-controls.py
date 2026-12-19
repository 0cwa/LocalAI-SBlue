"""Exercise the actual tray actions without starting a service or showing a tray."""
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

os.environ["QT_QPA_PLATFORM"] = "offscreen"
directory = Path(__file__).resolve().parents[1] / "localai-tray"
sys.path.insert(0, str(directory))
module = runpy.run_path(str(directory / "localai-tray.py"))
app = module["QApplication"]([])


class Tray(module["LocalAITray"]):
    def show(self):
        pass


with patch.object(module["QProcess"], "start") as launch:
    tray = Tray(app, True)
    controller = tray._controller
    tray.refresh()
    assert controller._timer.interval() == 15_000
    tray._stop_action.trigger()
    tray._stop_action.trigger()
    assert launch.call_count == 1
    controller._finish(True, {"endpoint": "https://localhost", "backend": "inactive"}, "")
    assert launch.call_count == 2 and launch.call_args.args[-1] == ["stop"]
    assert controller._timer.interval() == 120_000
    controller._finish(True, None, "")
    assert launch.call_args.args[-1][0] == "status"
    controller._finish(False, None, "")
    assert not controller.busy
    tray._start_action.trigger()
    assert launch.call_args.args[-1] == ["start"]
    assert controller._timer.interval() == 120_000
    controller._finish(True, None, "")
    tray._quit_stop_action.trigger()
    controller._finish(False, None, "")
    assert launch.call_args.args[-1] == ["stop"]
    with patch.object(app, "quit") as quit_app, patch.object(tray, "_show_error"):
        controller._finish(False, None, "failed")
        quit_app.assert_not_called()
        tray.stop_service()
        controller._finish(True, None, "")
        quit_app.assert_not_called()

    assert not tray._rocm_action.isEnabled()
    for state, command in (("off", "rocm-on"), ("on", "rocm-off")):
        controller._finish(True, {"endpoint": "https://localhost", "rocm_access": state}, "")
        assert tray._rocm_action.isEnabled()
        tray._rocm_action.trigger()
        assert launch.call_args.args[-1] == [command]
        assert not tray._rocm_action.isEnabled()
        controller._finish(True, None, "")

print("Tray control tests passed")
