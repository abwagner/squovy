import SwiftUI
import UIKit

enum KeyboardViewport {
    /// Only reserve overlap the parent has not already removed from its viewport.
    static func bottomOverlap(viewport: CGRect, keyboard: CGRect) -> CGFloat {
        guard !viewport.isEmpty, !keyboard.isEmpty, keyboard.maxY >= viewport.maxY - 1 else { return 0 }
        let covered = viewport.intersection(keyboard)
        return covered.isNull ? 0 : covered.height
    }
}

private struct KeyboardBoundaryReader: UIViewRepresentable {
    var changed: (CGFloat) -> Void
    func makeUIView(context: Context) -> BoundaryView { BoundaryView() }
    func updateUIView(_ view: BoundaryView, context: Context) { view.changed = changed; view.setNeedsLayout() }

    final class BoundaryView: UIView {
        var changed: ((CGFloat) -> Void)?
        private var lastReported: CGFloat?
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            keyboardLayoutGuide.usesBottomSafeArea = false
            keyboardLayoutGuide.followsUndockedKeyboard = false
            // Make UIKit lay us out whenever its keyboard guide moves, including interactive dismissal.
            let marker = UIView()
            marker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(marker)
            NSLayoutConstraint.activate([
                marker.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
                marker.leadingAnchor.constraint(equalTo: leadingAnchor),
                marker.widthAnchor.constraint(equalToConstant: 0),
                marker.heightAnchor.constraint(equalToConstant: 0)
            ])
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() {
            super.layoutSubviews()
            let overlap = KeyboardViewport.bottomOverlap(viewport: bounds, keyboard: keyboardLayoutGuide.layoutFrame)
            guard lastReported != overlap else { return }
            lastReported = overlap
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastReported == overlap else { return }
                self.changed?(overlap)
            }
        }
    }
}

private struct KeyboardSafeScrolling: ViewModifier {
    @State private var overlap: CGFloat = 0
    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content
                .scrollDismissesKeyboard(.interactively)
                .frame(width: geometry.size.width, height: max(0, geometry.size.height - overlap), alignment: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(KeyboardBoundaryReader { overlap = $0 })
        }
    }
}

extension View {
    func keyboardSafeScrolling() -> some View { modifier(KeyboardSafeScrolling()) }
}
