import SwiftUI

struct LiveVideoControls: View {
    @Bindable var video: LiveVideo
    @State private var choosing = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack {
            if let sharing = video.sharing {
                Label(sharing == .screen ? "Sharing phone steps" : "Sharing camera", systemImage: "video.fill")
                    .foregroundStyle(.red)
                Spacer()
                Button("Stop sharing") { video.stop() }
            } else {
                Button { choosing = true } label: {
                    Label("Share video", systemImage: "video")
                }
                .confirmationDialog("Share video", isPresented: $choosing, titleVisibility: .visible) {
                    Button("Share phone steps") { Task { await video.start(.screen) } }
                    Button("Share rear camera") { Task { await video.start(.camera) } }
                } message: {
                    Text("OpenAI will see the camera or new screen images from voice actions until you stop. Images may include private information and stay in the conversation. API video costs $0.07 per minute including audio.")
                }
            }
        }
        .font(.allo(.callout))
        .padding(.horizontal, 12)
        .buttonStyle(.bordered)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, video.sharing == .camera { video.stop() }
        }
        .onDisappear { video.stop() }
        .alert("Camera unavailable", isPresented: $video.cameraFailed) {
            Button("OK") {}
        } message: {
            Text("Check camera access in Settings. You can keep talking without video.")
        }
    }
}
