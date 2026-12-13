import Observation
import SwiftUI
import UIKit

/// Local privacy signal only. It is not proof of every screenshot and is not sent to a peer.
struct PrivacyEvent: Codable, Identifiable {
    enum Kind: String, Codable { case screenshotDetected }
    let id: UUID
    let kind: Kind
    let timestamp: Date
    let conversationID: UUID?
}

struct ScreenshotMonitor {
    func event(enabled: Bool, conversationID: UUID?) -> PrivacyEvent? {
        guard enabled else { return nil }
        return PrivacyEvent(id: UUID(), kind: .screenshotDetected, timestamp: .now,
                            conversationID: conversationID)
    }
}

struct ScreenCaptureMonitor {
    /// iOS reports screen recording, mirroring and AirPlay capture through this signal.
    func isCaptured() -> Bool { UIScreen.main.isCaptured }
}

struct BackgroundPrivacyManager {
    func shouldHide(scenePhase: ScenePhase, enabled: Bool, sensitiveConversationVisible: Bool) -> Bool {
        scenePhase != .active && (enabled || sensitiveConversationVisible)
    }
}

@MainActor @Observable
final class PrivacyShieldManager {
    private(set) var isCaptured = false
    private(set) var screenshotCount = 0
    private(set) var latestEvent: PrivacyEvent?
    private(set) var scenePhase: ScenePhase = .active
    private(set) var visibleSensitiveConversationID: UUID?
    private let screenshots = ScreenshotMonitor()
    private let capture = ScreenCaptureMonitor()
    private let background = BackgroundPrivacyManager()

    func screenshotObserved(enabled: Bool) {
        screenshotCount += 1
        latestEvent = screenshots.event(enabled: enabled, conversationID: visibleSensitiveConversationID)
    }

    func refreshCaptureState() { isCaptured = capture.isCaptured() }
    func setScenePhase(_ phase: ScenePhase) { scenePhase = phase; if phase == .active { refreshCaptureState() } }
    func setVisibleConversation(_ id: UUID?, protected: Bool) {
        visibleSensitiveConversationID = protected ? id : nil
    }

    func shouldMask(captureProtection: Bool, backgroundEnabled: Bool) -> Bool {
        (captureProtection && isCaptured) || background.shouldHide(scenePhase: scenePhase,
            enabled: backgroundEnabled, sensitiveConversationVisible: visibleSensitiveConversationID != nil)
    }

    func hidesContent(using preferences: PrivacyPreferences) -> Bool {
        shouldMask(captureProtection: preferences.effectiveScreenCaptureProtection || visibleSensitiveConversationID != nil,
                   backgroundEnabled: preferences.effectiveBackgroundHide)
    }

    func allowsNotificationPreview(for conversation: Conversation, preferences: PrivacyPreferences) -> Bool {
        conversation.requiresPrivacyShield != true && conversation.requiresUnlock != true &&
        preferences.effectiveMessagePreviews
    }
}

// A presented sheet is above the presenting view's overlay. Each presentation
// needs the same privacy boundary, including VoiceOver and touch handling.
private struct ShieldedPresentation: ViewModifier {
    @Environment(PrivacyShieldManager.self) private var shield
    @Environment(SecurityManager.self) private var security

    func body(content: Content) -> some View {
        let hidden = shield.hidesContent(using: security.preferences) || security.phase != .unlocked
        content
            .accessibilityHidden(hidden)
            .allowsHitTesting(!hidden)
            .overlay {
                if hidden {
                    ContentUnavailableView("内容已隐藏", systemImage: "eye.slash")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                }
            }
    }
}

extension View {
    func protectedSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                       @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().modifier(ShieldedPresentation()) }
    }

    func protectedSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                                          @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(item: item, onDismiss: onDismiss) { content($0).modifier(ShieldedPresentation()) }
    }
}
