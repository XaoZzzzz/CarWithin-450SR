"""Static policy guard for the 450SR module. Run alongside the Swift behavior tests."""
from pathlib import Path

app = Path(__file__).resolve().parents[1] / "App"
bridge = (app / "HandlebarMediaBridge.swift").read_text(encoding="utf-8")
files = [app / name for name in ("HandlebarGesture.swift", "AudioRouteSnapshot.swift", "HandlebarAudioPolicy.swift")]
module = bridge + "".join(path.read_text(encoding="utf-8") for path in files)
for token in (
    "setCategory(", "setActive(", "setPreferredInput(", "overrideOutputAudioPort(",
    "MPRemoteCommandCenter", "MPVolumeView", "isOtherAudioPlaying", "MediaRemote",
    "handlebarEnabled", "handlebarRouteRestore", "handlebarBlockEnt",
    "handlebarLongPressSkip", ".hookSwitch", ".playPause", ".pause(", ".play(",
):
    assert token not in module, f"Unexpected control or legacy preference: {token}"
assert 'bool(forKey: "handlebarAssistV5")' in bridge
assert bridge.index("guard assisted else") < bridge.index("volume = session.observe(")
assert "SinglePressTrial" not in module and "startTrial" not in module
assert bridge.count("session.observe(") == 1
assert "guard running, assisted" in bridge and "self.epoch == current" in bridge
ui = (app / "ReceiverViewController.swift").read_text(encoding="utf-8")
handler = ui.split("bridge.onTrack =", 1)[1].split("@objc private func", 1)[0]
assert handler.count("receiver.press(") == 1
assert "receiver.press(track == .previous ? .previous : .next)" in handler
assert "pressMediaKey(" not in ui and "trialStatus" not in ui
assert "开始 15 秒检测" not in ui
assert "dashboardConnection.shouldStop(" in ui and "dashboardConnection.manualStop()" in ui
assert "guard recovery.mayRecover(" in (app / "BackgroundKeepAlive.swift").read_text(encoding="utf-8")
print("Native-mode source checks passed")
