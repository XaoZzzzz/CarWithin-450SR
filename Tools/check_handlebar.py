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
trial = bridge.split("func startTrial()", 1)[1].split("func refreshIfRunning", 1)[0]
assert "guard running, !assisted, !interrupted, hasNonBikeStereo" in trial
assert "onTrack" not in trial and "trialVolume?.invalidate()" in trial
assert "trialToken == token" in trial and "self.routeID == self.trialOutput" in trial
assert "guard running, assisted" in bridge and "self.epoch == current" in bridge
ui = (app / "ReceiverViewController.swift").read_text(encoding="utf-8")
handler = ui.split("bridge.onTrack =", 1)[1].split("@objc private func", 1)[0]
assert handler.count("receiver.press(") == 1
assert "receiver.press(track == .previous ? .previous : .next)" in handler
assert "pressMediaKey(" not in ui
print("Native-mode source checks passed")
