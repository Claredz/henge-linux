// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GameController
import UIKit

/// Bridges physical USB / Bluetooth keyboards (`GCKeyboard`) and mice (`GCMouse`)
/// directly to the Linux guest HID pipeline so hardware peripherals work immediately
/// without enabling the on-screen software keyboard or relying on UIKit focus.
@MainActor
final class HardwareInputManager: ObservableObject {
    static let shared = HardwareInputManager()

    @Published private(set) var isHardwareKeyboardConnected: Bool = false
    @Published private(set) var isHardwareMouseConnected: Bool = false

    /// True while the VM Display tab is active and no modal/screen-saver owns input.
    var isDisplaySessionActive: Bool = false {
        didSet {
            if !isDisplaySessionActive && oldValue {
                releaseAllHardwareInputs()
            }
        }
    }

    var onActivity: (() -> Void)?
    var onRelativePointerMove: ((Double, Double) -> Void)?
    var onHardwareMouseButtonsChanged: ((UInt8) -> Void)?
    var onHardwareMouseWheel: ((Int8) -> Void)?
    var onHardwareKeyTyped: (() -> Void)?
    var onToggleImmersiveFullscreen: (() -> Void)?
    var onCancelScrollInertia: (() -> Void)?

    private var pressedKeyUsages: Set<UInt8> = []
    private var hardwareButtonMask: UInt8 = 0
    private var lastAbsolutePointerTimestamp: CFTimeInterval = 0
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// Current physical mouse/trackpad button bitmask (bit0=L, bit1=R, bit2=M).
    var currentHardwareButtonMask: UInt8 {
        hardwareButtonMask
    }

    /// Marks that UIKit hover / indirect-pointer events are supplying exact 1:1
    /// absolute iPadOS cursor coordinates on the Metal canvas so relative GCMouse
    /// deltas do not diverge from the visible iPadOS pointer.
    func recordAbsolutePointerActivity() {
        lastAbsolutePointerTimestamp = CACurrentMediaTime()
    }

    /// Returns true when `GCKeyboard` is actively capturing Display keystrokes,
    /// allowing `MetalDisplaySurfaceView` to suppress duplicate UIKit `pressesBegan`.
    var isCapturingDisplayKeyboard: Bool {
        isDisplaySessionActive && isHardwareKeyboardConnected
    }

    /// Returns true when `GCMouse` is actively capturing Display mouse input,
    /// avoiding duplicate UIKit hover/scroll events.
    var isCapturingDisplayMouse: Bool {
        isDisplaySessionActive && isHardwareMouseConnected
    }

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: .GCKeyboardDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshConnectedDevices()
            }
        })
        observers.append(nc.addObserver(
            forName: .GCKeyboardDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseHeldKeys()
                self?.refreshConnectedDevices()
            }
        })
        observers.append(nc.addObserver(
            forName: .GCMouseDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshConnectedDevices()
            }
        })
        observers.append(nc.addObserver(
            forName: .GCMouseDidBecomeCurrent,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshConnectedDevices()
            }
        })
        observers.append(nc.addObserver(
            forName: .GCMouseDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseHeldMouseButtons()
                self?.refreshConnectedDevices()
            }
        })
        refreshConnectedDevices()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func refreshConnectedDevices() {
        if let keyboard = GCKeyboard.coalesced {
            keyboard.handlerQueue = .main
            if !isHardwareKeyboardConnected {
                isHardwareKeyboardConnected = true
            }
            keyboard.keyboardInput?.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
                let raw = keyCode.rawValue
                MainActor.assumeIsolated {
                    self?.handleKeyChanged(rawUsage: raw, pressed: pressed)
                }
            }
        } else if isHardwareKeyboardConnected {
            isHardwareKeyboardConnected = false
        }

        var mice = GCMouse.mice()
        if let current = GCMouse.current, !mice.contains(where: { $0 === current }) {
            mice.append(current)
        }
        let hasMouse = !mice.isEmpty
        if isHardwareMouseConnected != hasMouse {
            isHardwareMouseConnected = hasMouse
        }
        for mouse in mice {
            mouse.handlerQueue = .main
            guard let mouseInput = mouse.mouseInput else { continue }
            mouseInput.mouseMovedHandler = { [weak self] _, deltaX, deltaY in
                MainActor.assumeIsolated {
                    self?.handleMouseMoved(deltaX: deltaX, deltaY: deltaY)
                }
            }
            mouseInput.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    self?.handleMouseButton(mask: 1, pressed: pressed)
                }
            }
            mouseInput.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    self?.handleMouseButton(mask: 2, pressed: pressed)
                }
            }
            mouseInput.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    self?.handleMouseButton(mask: 4, pressed: pressed)
                }
            }
            // Do NOT hook mouseInput.scroll on iPadOS: GCMouseInput.scroll fires
            // corrupted horizontal runaway spikes and inverted initial-frame pulses
            // on Apple Magic Keyboard trackpads. All trackpad & wheel scrolling is
            // handled cleanly by UIKit UIPanGestureRecognizer (allowedScrollTypesMask = .all).
            mouseInput.scroll.valueChangedHandler = nil
        }
    }

    func releaseAllHardwareInputs() {
        releaseHeldKeys()
        releaseHeldMouseButtons()
    }

    private func releaseHeldKeys() {
        guard !pressedKeyUsages.isEmpty else { return }
        let held = pressedKeyUsages
        pressedKeyUsages.removeAll()
        for usage in held {
            HengeVMBridge.shared.sendHidKeyUsage(usage, pressed: false)
        }
    }

    private func releaseHeldMouseButtons() {
        guard hardwareButtonMask != 0 else { return }
        hardwareButtonMask = 0
        onHardwareMouseButtonsChanged?(0)
    }

    private func handleKeyChanged(rawUsage: Int, pressed: Bool) {
        guard isDisplaySessionActive else { return }
        guard rawUsage >= 0x04 && rawUsage <= 0xE7 else { return }
        let usage = UInt8(rawUsage)
        onActivity?()
        if pressed {
            // Host shortcut: Ctrl + Option + F toggles immersive fullscreen without leaking 'F' to guest.
            let ctrlHeld = pressedKeyUsages.contains(0xE0) || pressedKeyUsages.contains(0xE4)
            let altHeld = pressedKeyUsages.contains(0xE2) || pressedKeyUsages.contains(0xE6)
            let shiftHeld = pressedKeyUsages.contains(0xE1) || pressedKeyUsages.contains(0xE5)
            let guiHeld = pressedKeyUsages.contains(0xE3) || pressedKeyUsages.contains(0xE7)
            if usage == 0x09 && ctrlHeld && altHeld && !shiftHeld && !guiHeld {
                releaseHeldKeys()
                onToggleImmersiveFullscreen?()
                return
            }
            if usage < 0xE0 {
                onCancelScrollInertia?()
            }
            pressedKeyUsages.insert(usage)
            HengeVMBridge.shared.sendHidKeyUsage(usage, pressed: true)
            if usage < 0xE0 {
                onHardwareKeyTyped?()
            }
        } else {
            pressedKeyUsages.remove(usage)
            HengeVMBridge.shared.sendHidKeyUsage(usage, pressed: false)
        }
    }

    private func handleMouseMoved(deltaX: Float, deltaY: Float) {
        guard isDisplaySessionActive else { return }
        if deltaX == 0 && deltaY == 0 { return }
        onActivity?()
        // When UIKit hover / indirect pointer is actively reporting exact 1:1
        // absolute iPadOS cursor coordinates on the canvas, suppress GCMouse
        // relative delta integration so the guest cursor stays pixel-locked to
        // the iPadOS pointer without acceleration drift.
        if (CACurrentMediaTime() - lastAbsolutePointerTimestamp) < 0.35 {
            return
        }
        var fbW: UInt32 = 0
        var fbH: UInt32 = 0
        hengelinux_get_presented_fb_size(&fbW, &fbH)
        let w = Double(fbW >= 4 ? fbW : 1024)
        let h = Double(fbH >= 4 ? fbH : 768)
        // GCMouse uses Cartesian Y (+up); guest display normalized Y increases downward.
        let dx = Double(deltaX) / w
        let dy = -Double(deltaY) / h
        onRelativePointerMove?(dx, dy)
    }

    private func handleMouseButton(mask: UInt8, pressed: Bool) {
        guard isDisplaySessionActive else { return }
        onActivity?()
        if pressed {
            onCancelScrollInertia?()
        }
        let nextMask: UInt8 = pressed ? (hardwareButtonMask | mask) : (hardwareButtonMask & ~mask)
        guard nextMask != hardwareButtonMask else { return }
        hardwareButtonMask = nextMask
        onHardwareMouseButtonsChanged?(nextMask)
    }
}
