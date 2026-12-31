import SwiftUI

extension View {
    func atlasPanel() -> some View {
        self.background(Color(red: 0.055, green: 0.076, blue: 0.14).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }
}
