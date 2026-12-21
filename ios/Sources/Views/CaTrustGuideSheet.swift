import SwiftUI
import UIKit

struct CaTrustGuideSheet: View {
    @ObservedObject var sessionState: OtaSessionState
    @EnvironmentObject private var otaManager: OtaInstallManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var stepBadgeDiameter: CGFloat = 26
    @State private var copiedFingerprint: Bool = false

    private var caDownloadDisplayUrl: String {
        sessionState.activeSession?.caUrl ?? L10n.tr("ca_guide.step1.local_url_fallback")
    }

    private func formattedFingerprintLines(_ raw: String) -> String {
        let parts = raw.split(separator: ":")
        guard parts.count > 12 else { return raw }
        let mid = parts.count / 2
        let firstHalf = parts.prefix(mid).joined(separator: ":")
        let secondHalf = parts.dropFirst(mid).joined(separator: ":")
        return "\(firstHalf)\n\(secondHalf)"
    }

    var body: some View {
        AdaptiveNavigationContainer {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.tr("ca_guide.header_title"), systemImage: "lock.shield.fill")
                            .font(.title3.weight(.bold))
                            .foregroundColor(.accentColor)

                        Text(L10n.tr("ca_guide.header_subtitle"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    if let fp = sessionState.activeSession?.caFingerprint, !fp.isEmpty {
                        let displayFingerprint = formattedFingerprintLines(fp)
                        let prefersSingleLine = !displayFingerprint.contains("\n") && !dynamicTypeSize.isAccessibilitySize
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.tr("ca_guide.fingerprint_label"))
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Button {
                                UIPasteboard.general.string = fp
                                copiedFingerprint = true
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    Text(displayFingerprint)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundColor(.primary)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(prefersSingleLine ? 1 : nil)
                                        .minimumScaleFactor(prefersSingleLine ? 0.85 : 1.0)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                        .font(.caption)
                                        .foregroundColor(copiedFingerprint ? .green : .secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .adaptiveCardSurface(cornerRadius: 12)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    stepCard(
                        number: "1",
                        title: L10n.tr("ca_guide.step1.title"),
                        detail: L10n.fmt("ca_guide.step1.detail", caDownloadDisplayUrl)
                    ) {
                        Button {
                            otaManager.downloadCaProfileInSafari()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "safari.fill")
                                Text(L10n.tr("ca_guide.step1.button"))
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1.0 : 0.80)
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.regular)
                    }

                    stepCard(
                        number: "2",
                        title: L10n.tr("ca_guide.step2.title"),
                        detail: L10n.tr("ca_guide.step2.detail")
                    ) {
                        EmptyView()
                    }

                    stepCard(
                        number: "3",
                        title: L10n.tr("ca_guide.step3.title"),
                        detail: L10n.tr("ca_guide.step3.detail")
                    ) {
                        EmptyView()
                    }

                    VStack(spacing: 10) {
                        Button {
                            Task {
                                await otaManager.verifyCaTrustAndProceed()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if otaManager.isCheckingTrust {
                                    ProgressView()
                                        .padding(.trailing, 4)
                                } else {
                                    Image(systemName: "checkmark.shield.fill")
                                }
                                Text(L10n.tr("ca_guide.verify_button"))
                                    .fontWeight(.semibold)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1.0 : 0.80)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .tint(.green)
                        .disabled(otaManager.isCheckingTrust)

                        Text(L10n.tr("ca_guide.auto_verify_hint"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 4)
                }
                .padding(18)
                .readableContentWidth(maxWidth: 680)
            }
            .navigationTitle(L10n.tr("ca_guide.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("ca_guide.later_button")) {
                        dismiss()
                    }
                }
            }
        }
    }

    private func stepCard<ActionContent: View>(
        number: String,
        title: String,
        detail: String,
        @ViewBuilder action: () -> ActionContent
    ) -> some View {
        let badgeSize = min(stepBadgeDiameter, 40)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(number)
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.white)
                    .frame(width: badgeSize, height: badgeSize)
                    .background(Circle().fill(Color.accentColor))

                Text(title)
                    .font(.headline)
            }

            Text(detail)
                .font(.subheadline)
                .foregroundColor(.secondary)

            action()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .adaptiveCardSurface(cornerRadius: 14)
    }
}
