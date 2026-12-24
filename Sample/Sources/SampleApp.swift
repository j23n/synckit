import SwiftUI
import SyncKit
import SyncKitUI

/// Two made-up devices in one window, which sync through a folder, so that
/// every step can be tried alone. With `-picture <name>`, one screen with
/// made-up content (`SyncPicture`).
@main
struct SampleApp: App {
    var body: some Scene {
        WindowGroup {
            if let picture = UserDefaults.standard.string(forKey: "picture").flatMap(SyncPicture.init) {
                picture.view(app: .sample, icon: .sampleIcon).tint(.sample)
                    #if os(macOS)
                    // The window may stay behind others, and still looks as if it were in front.
                    .environment(\.controlActiveState, .key)
                    .onAppear { NSApplication.shared.activate() }
                    #endif
            } else {
                Devices().tint(.sample)
            }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 760)
        #endif
    }
}

extension SyncAppInfo {
    static let sample = SyncAppInfo(name: "Songbook", tagline: "Your own songs, on your own devices", content: "music", isPlural: false)
}

extension Color { static let sample = Color(red: 0.75, green: 0.22, blue: 0.17) }

extension Image {
    /// Drawn here, so that the sample needs no files.
    @MainActor static var sampleIcon: Image {
        let icon = ZStack {
            Color.sample
            Image(systemName: "music.note").font(.system(size: 120, weight: .semibold)).foregroundStyle(.white)
        }
        .frame(width: 224, height: 224)
        return ImageRenderer(content: icon).cgImage.map { Image(decorative: $0, scale: 1) } ?? Image(systemName: "music.note")
    }
}

private struct Devices: View {
    @State private var devices: [Device] = []

    var body: some View {
        Group {
            #if os(macOS)
            HStack(spacing: 0) {
                ForEach(devices) { device in
                    DeviceScreen(device: device).frame(maxWidth: .infinity, maxHeight: .infinity)
                    if device.id != devices.last?.id { Divider() }
                }
            }
            #else
            TabView { ForEach(devices) { device in Tab(device.id, systemImage: "iphone") { DeviceScreen(device: device) } } }
            #endif
        }
        .task {
            guard devices.isEmpty else { return }
            let place = FileManager.default.temporaryDirectory.appending(path: "Sample-\(UUID().uuidString)")
            devices = ["One", "Two"].compactMap { try? Device($0, in: place) }
        }
    }
}

private struct DeviceScreen: View {
    let device: Device
    @State private var hasBegun = false
    @State private var showsSync = false

    var body: some View {
        Group {
            if hasBegun || device.model.isOn { library } else {
                SyncWelcomeView(model: device.model, icon: .sampleIcon) { hasBegun = true }
            }
        }
        .task {
            await device.model.start()
            device.model.setActive(true)
        }
    }

    private var library: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SyncProgressView(model: device.model)
                    SyncOfferView(model: device.model)
                    ForEach(device.songs.titles, id: \.self) { Text($0) }
                    Button("Add a Song") { device.addSong() }.disabled(device.model.isGettingLibrary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .navigationTitle(device.id)
            .toolbar {
                Button("Sync", systemImage: "arrow.triangle.2.circlepath") { showsSync = true }.badge(device.model.badge)
            }
            .sheet(isPresented: $showsSync) {
                NavigationStack { SyncView(model: device.model).toolbar { Button("Done") { showsSync = false } } }
                    #if os(macOS)
                    .frame(width: 520, height: 640)
                    #endif
            }
        }
    }
}
