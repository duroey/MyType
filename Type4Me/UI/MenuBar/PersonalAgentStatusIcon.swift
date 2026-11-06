import AppKit

/// Shares the companion's actual artwork across every state of the fallback menu item.
@MainActor
enum PersonalAgentStatusIcon {
    private static let lightImage = makeImage(appearance: .aqua)
    private static let darkImage = makeImage(appearance: .darkAqua)

    /// Returns a cached color image with outlines suited to the native menu appearance.
    ///
    /// Args:
    ///   dark: Whether the menu item currently uses the dark system appearance.
    /// Returns:
    ///   The same puppy identity, independently of inbox membership or capture state.
    static func image(dark: Bool) -> NSImage {
        dark ? darkImage : lightImage
    }

    /// Renders the existing static vector companion without starting any capture devices.
    ///
    /// Args:
    ///   appearance: Native appearance used to choose readable fur outlines.
    /// Returns:
    ///   An original-color, resolution-independent menu image retaining the white markings.
    private static func makeImage(appearance: NSAppearance.Name) -> NSImage {
        let size = CameraCompanionPuppyStyle.menuBarSize
        let puppy = CameraCompanionPuppyView()
        puppy.frame = NSRect(origin: .zero, size: size)
        puppy.appearance = NSAppearance(named: appearance)
        puppy.configure(presentation: .standby, language: .en, compact: false,
                        scale: CameraCompanionPuppyStyle.minimumBackingScale,
                        reduceMotion: true, acknowledge: false, stopMotion: true)
        puppy.setVisible(true, animated: false)
        puppy.layoutSubtreeIfNeeded()
        let drawing = puppy.layer
        let image = NSImage(size: size, flipped: false) { _ in
            guard let drawing, let context = NSGraphicsContext.current?.cgContext else { return false }
            drawing.render(in: context)
            return true
        }
        image.isTemplate = false
        return image
    }
}
