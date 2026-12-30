import SwiftUI

/// What kind of file a name stands for, in words for a row: "PDF".
enum FileKind {
    static func name(of file: String?) -> String? {
        guard let ext = file.map({ ($0 as NSString).pathExtension }), !ext.isEmpty else { return nil }
        return ext.count <= 5 ? ext.uppercased() : nil
    }
}

extension RGBColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, opacity: alpha)
    }
}
