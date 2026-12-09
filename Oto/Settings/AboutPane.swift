//
//  AboutPane.swift
//  Oto
//
//  Identity lives on its own destination, as it does in Firstlight: General
//  stays about behavior, and the one place that answers "what is this app,
//  and which build am I running?" is here.
//

import AppKit
import SwiftUI

struct AboutPane: View {
    let updater: AppUpdater

    var body: some View {
        OtoPaneForm {
            // Radian-style borderless hero directly on the canvas.
            VStack(spacing: 4) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                    .padding(.bottom, 6)
                Text("Oto")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text("Press a shortcut, speak, release. The text lands where you were working.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .accessibilityElement(children: .combine)

            Section {
                LabeledContent("Version", value: Self.versionNumber)
                LabeledContent("Bundle identifier", value: Bundle.main.bundleIdentifier ?? "—")
            }

            Section {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(red: 0.14, green: 0.49, blue: 0.92))
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)

                    Text("Updates")
                    Spacer()
                    Button(updater.buttonTitle) {
                        updater.checkForUpdates()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!updater.canCheckForUpdates)
                }
            }

            Section("Support") {
                if let source = Self.sourceURL {
                    Link(destination: source) {
                        HStack {
                            Text("Source & Releases")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                if let report = Self.reportURL {
                    Link(destination: report) {
                        HStack {
                            Text("Report a Problem")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                OtoPanelNote("Crashes write a small local report in Application Support/Oto/Crashes. Nothing is uploaded unless you attach it yourself.")
            }

            Text("© 2026 Daniel Girma. All rights reserved.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)
                .listRowBackground(Color.clear)
        }
    }

    private static var versionNumber: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private static var versionLine: String {
        "Version \(versionNumber)"
    }

    private static var sourceURL: URL? {
        URL(string: "https://github.com/dan-squared/Oto")
    }

    /// Prefilled, honest issue: version and OS only. The person chooses
    /// whether to attach the local crash report — we never read it into a URL.
    private static var reportURL: URL? {
        var components = URLComponents(string: "https://github.com/dan-squared/Oto/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "title", value: "Oto issue: "),
            URLQueryItem(name: "body", value: """
            App: \(versionLine)
            macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)

            What happened?
            Steps to reproduce?

            If Oto crashed, attach the newest .txt from:
            ~/Library/Application Support/Oto/Crashes/
            """),
        ]
        return components?.url
    }
}
