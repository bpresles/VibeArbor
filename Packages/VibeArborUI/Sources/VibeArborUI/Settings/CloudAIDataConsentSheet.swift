import Foundation
import SwiftUI
import VibeArborContracts

/// Descriptor for a third-party cloud AI data-sharing consent prompt.
public struct CloudAIConsentRequest: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let providerName: String
    public let host: String
    public let featureDescription: String
    public let dataSummary: String

    public init(
        id: UUID = UUID(),
        providerName: String,
        host: String,
        featureDescription: String,
        dataSummary: String
    ) {
        self.id = id
        self.providerName = providerName
        self.host = host
        self.featureDescription = featureDescription
        self.dataSummary = dataSummary
    }
}

/// Consent sheet displayed before sending code or prompts to a third-party cloud AI host.
public struct CloudAIDataConsentSheet: View {
    private let request: CloudAIConsentRequest
    private let onAllow: @MainActor () -> Void
    private let onCancel: @MainActor () -> Void

    public init(
        request: CloudAIConsentRequest,
        onAllow: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.request = request
        self.onAllow = onAllow
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised.shield.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Third-Party AI Data Sharing")
                                .font(.title3.weight(.semibold))
                            Text(request.featureDescription)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    detailCard(
                        icon: "doc.text",
                        title: "Data Sent",
                        body: request.dataSummary
                    )

                    detailCard(
                        icon: "network",
                        title: "Third-Party Recipient",
                        body: "\(request.providerName) (\(request.host)) — sent directly from your iPad using your own API key; VibeArbor collects zero data and operates no proxy servers."
                    )

                    detailCard(
                        icon: "slider.horizontal.3",
                        title: "Your Control",
                        body: "Review your provider's privacy policy before continuing. You can revoke permission anytime in Settings → Oh My Pi → Third-Party AI Data Sharing, or use a local LAN model so data never leaves your network."
                    )

                    VStack(spacing: 10) {
                        Button {
                            onAllow()
                        } label: {
                            Text("Allow for \(request.host)")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier(VibeArborAccessibilityID.AIConsent.allowButton)

                        Button(role: .cancel) {
                            onCancel()
                        } label: {
                            Text("Cancel")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityIdentifier(VibeArborAccessibilityID.AIConsent.cancelButton)
                    }
                    .padding(.top, 4)
                }
                .padding(20)
            }
            .navigationTitle("AI Data Permission")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(VibeArborAccessibilityID.AIConsent.sheet)
        }
    }

    private func detailCard(icon: String, title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
            Text(body)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            Color.secondary.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}
