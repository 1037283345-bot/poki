import SwiftUI

struct LiveCallComposer: View {
    let voice: VoiceModel
    @Binding var input: String
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Type in this call", text: $input, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("voice.text")
                Button {
                    let message = input
                    sending = true
                    failure = nil
                    Task { @MainActor in
                        defer { sending = false }
                        do {
                            try await voice.sendTypedTurn(message)
                            if input == message { input = "" }
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.body.bold())
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Tint.blue, in: .circle)
                }
                .accessibilityLabel("Send")
                .accessibilityIdentifier("voice.text.send")
                .disabled(sending || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .glassSurface(in: RoundedRectangle(cornerRadius: 24, style: .continuous), fallback: .bar)
            if let failure {
                Text(verbatim: failure).font(.allo(.footnote)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
        }
    }
}
