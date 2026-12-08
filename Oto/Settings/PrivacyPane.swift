//
//  PrivacyPane.swift
//  Oto
//
//  What Oto stores and the system permissions behind dictation. This is the
//  one place permissions are listed (Dictation no longer repeats them).
//  Statuses render from the hoisted model (loaded once per window open);
//  only the fast grant-flow refresh runs on appear.
//

import SwiftUI

struct PrivacyPane: View {
    let uiState: SettingsUIState

    var body: some View {
        OtoPaneForm {
            // No "Privacy" header — the sidebar already says it.
            Section("Permissions") {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(red: 0.50, green: 0.51, blue: 0.54))
                        Image(systemName: "mic")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
                    MicStatusRow(uiState: uiState, title: "Microphone")
                }
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(red: 0.14, green: 0.49, blue: 0.92))
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
                    AccessibilityRow(uiState: uiState)
                }
                OtoPanelNote("Oto stores what you choose: rules, snippets, and transcripts only if you enable history. Never audio or other apps' content.")
            }
            .task {
                // Slow state is hoisted (loaded once per window open) — keep
                // only the fast grant-flow refresh on appear.
                uiState.refreshPermissions()
            }
        }
    }
}
