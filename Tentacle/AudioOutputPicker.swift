import SwiftUI
import AVKit

/// Let the system discover and select audio routes, including compatible Sonos speakers.
struct AudioOutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .secondaryLabel
        picker.activeTintColor = .systemMint
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) { }
}
