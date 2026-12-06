#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/lint.py
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc Sources/UUDisplay/Config.swift tests/device-groups-main.swift -o "$TEST_DIR/device-group-tests"
"$TEST_DIR/device-group-tests"
swiftc Sources/UUDisplay/UUConnectionState.swift tests/connection-main.swift -o "$TEST_DIR/connection-tests"
"$TEST_DIR/connection-tests"
swiftc Sources/UUDisplay/Heartbeat.swift tests/heartbeat-main.swift -o "$TEST_DIR/heartbeat-tests"
"$TEST_DIR/heartbeat-tests"
swiftc Sources/UUDisplay/HeadlessController.swift tests/headless-main.swift -o "$TEST_DIR/headless-tests"
"$TEST_DIR/headless-tests"
swiftc Sources/UUDisplay/HeadlessHardware.swift tests/headless-hardware-main.swift -o "$TEST_DIR/headless-hardware-tests"
"$TEST_DIR/headless-hardware-tests"
swiftc Sources/UUDisplay/UUConnectionState.swift Sources/UUDisplay/ControllerReadTiming.swift Sources/UUDisplay/UUSessionPower.swift Sources/UUDisplay/UUMonitor.swift tests/monitor-main.swift -o "$TEST_DIR/monitor-tests"
"$TEST_DIR/monitor-tests"
swiftc Sources/UUDisplay/UUConnectionState.swift Sources/UUDisplay/ControllerReadTiming.swift Sources/UUDisplay/Config.swift Sources/UUDisplay/UUReader.swift tests/controller-reader-main.swift -o "$TEST_DIR/controller-reader-tests"
"$TEST_DIR/controller-reader-tests"
swiftc Sources/UUDisplay/OfflineDisplayRecovery.swift tests/offline-display-recovery-main.swift -o "$TEST_DIR/offline-display-recovery-tests"
"$TEST_DIR/offline-display-recovery-tests"
swiftc Sources/UUDisplay/VirtualDisplayIdentityPool.swift tests/identity-main.swift -o "$TEST_DIR/identity-tests"
"$TEST_DIR/identity-tests"
# 用模拟模块替换私有 API，测试实际 DisplayManager 执行器，不改变真实屏幕。
swiftc -emit-library -emit-module -module-name CGVirtualDisplayBridge tests/fixtures/CGVirtualDisplayBridge.swift -emit-module-path "$TEST_DIR/CGVirtualDisplayBridge.swiftmodule" -o "$TEST_DIR/libCGVirtualDisplayBridge.dylib"
swiftc -I "$TEST_DIR" -L "$TEST_DIR" -lCGVirtualDisplayBridge -Xlinker -rpath -Xlinker "$TEST_DIR" Sources/UUDisplay/Config.swift Sources/UUDisplay/VirtualDisplayIdentityPool.swift Sources/UUDisplay/DisplayManager.swift tests/display-main.swift -o "$TEST_DIR/display-tests"
"$TEST_DIR/display-tests"
swiftc Sources/UUDisplay/Config.swift Sources/UUDisplay/VirtualDisplayIdentityPool.swift Sources/UUDisplay/PhysicalDisplays.swift tests/display-config-main.swift -o "$TEST_DIR/display-config-tests"
"$TEST_DIR/display-config-tests"
swiftc Sources/UUDisplay/Config.swift Sources/UUDisplay/ControllerReadTiming.swift Sources/UUDisplay/AudioCaptureState.swift Sources/UUDisplay/AudioReconnectWindow.swift Sources/UUDisplay/AudioTestSoundPlayer.swift Sources/UUDisplay/AudioRecoveryGuideModel.swift Sources/UUDisplay/WatchdogRecoveryPolicy.swift Sources/UUDisplay/Coordinator.swift tests/audio-recovery-main.swift -o "$TEST_DIR/audio-recovery-tests"
"$TEST_DIR/audio-recovery-tests"
swiftc Sources/UUDisplay/AudioCaptureState.swift Sources/UUDisplay/AudioCaptureMonitor.swift tests/audio-capture-main.swift -o "$TEST_DIR/audio-capture-tests"
"$TEST_DIR/audio-capture-tests"
python3 tests/reconnect-audio.py
python3 tests/colorsync-maintenance.py
python3 tests/lint.py
python3 tests/agent-eval-hook.py
