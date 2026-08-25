//
//  SampledColor.swift
//  snap
//

import AppKit
import Foundation

nonisolated enum ColorCopyFormat: String, CaseIterable, Identifiable, Sendable {
    case hex
    case rgb
    case hsl
    case lch

    static let defaultValue: Self = .hex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hex: return "HEX"
        case .rgb: return "RGB"
        case .hsl: return "HSL"
        case .lch: return "LCH"
        }
    }
}

nonisolated enum ColorPillDisplayDuration: Int, CaseIterable, Identifiable, Sendable {
    case threeQuartersSecond = 750
    case oneSecond = 1_000
    case oneAndHalfSeconds = 1_500
    case twoSeconds = 2_000
    case threeSeconds = 3_000
    case fiveSeconds = 5_000

    static let defaultValue: Self = .oneAndHalfSeconds

    var id: Int { rawValue }
    var duration: Duration { .milliseconds(rawValue) }

    var displayName: String {
        switch self {
        case .threeQuartersSecond: return "0.75 seconds"
        case .oneSecond: return "1 second"
        case .oneAndHalfSeconds: return "1.5 seconds (default)"
        case .twoSeconds: return "2 seconds"
        case .threeSeconds: return "3 seconds"
        case .fiveSeconds: return "5 seconds"
        }
    }
}

nonisolated struct SampledColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    private let lchRed: Double
    private let lchGreen: Double
    private let lchBlue: Double

    init(red: Double, green: Double, blue: Double) {
        let red = Self.clamped(red)
        let green = Self.clamped(green)
        let blue = Self.clamped(blue)
        self.init(
            red: red,
            green: green,
            blue: blue,
            lchRed: red,
            lchGreen: green,
            lchBlue: blue
        )
    }

    @MainActor
    init?(nsColor: NSColor) {
        guard let color = nsColor.usingColorSpace(.extendedSRGB) else { return nil }
        let red = Double(color.redComponent)
        let green = Double(color.greenComponent)
        let blue = Double(color.blueComponent)
        self.init(
            red: red,
            green: green,
            blue: blue,
            lchRed: red,
            lchGreen: green,
            lchBlue: blue
        )
    }

    private init(
        red: Double,
        green: Double,
        blue: Double,
        lchRed: Double,
        lchGreen: Double,
        lchBlue: Double
    ) {
        self.red = Self.clamped(red)
        self.green = Self.clamped(green)
        self.blue = Self.clamped(blue)
        self.lchRed = lchRed
        self.lchGreen = lchGreen
        self.lchBlue = lchBlue
    }

    var hexString: String {
        String(
            format: "#%02X%02X%02X",
            redByte,
            greenByte,
            blueByte
        )
    }

    func copyString(for format: ColorCopyFormat) -> String {
        switch format {
        case .hex:
            return hexString
        case .rgb:
            return "rgb(\(redByte), \(greenByte), \(blueByte))"
        case .hsl:
            let hsl = hslComponents
            return Self.formatted(
                "hsl(%.1f %.1f%% %.1f%%)",
                hsl.hue,
                hsl.saturation,
                hsl.lightness
            )
        case .lch:
            let lch = lchComponents
            return Self.formatted(
                "lch(%.1f%% %.1f %.1f)",
                lch.lightness,
                lch.chroma,
                lch.hue
            )
        }
    }

    private var redByte: Int { Int((red * 255).rounded()) }
    private var greenByte: Int { Int((green * 255).rounded()) }
    private var blueByte: Int { Int((blue * 255).rounded()) }

    private var hslComponents: (hue: Double, saturation: Double, lightness: Double) {
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let delta = maximum - minimum
        let lightness = (maximum + minimum) / 2
        guard delta > 0 else { return (0, 0, lightness * 100) }

        let saturation = delta / (1 - abs(2 * lightness - 1))
        let hueSector: Double
        if maximum == red {
            hueSector = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
        } else if maximum == green {
            hueSector = (blue - red) / delta + 2
        } else {
            hueSector = (red - green) / delta + 4
        }
        let hue = (hueSector * 60 + 360).truncatingRemainder(dividingBy: 360)
        return (hue, saturation * 100, lightness * 100)
    }

    /// CSS LCH uses CIE Lab with a D50 white point.
    private var lchComponents: (lightness: Double, chroma: Double, hue: Double) {
        let linearRed = Self.linearized(lchRed)
        let linearGreen = Self.linearized(lchGreen)
        let linearBlue = Self.linearized(lchBlue)

        // CSS Color 4 reference conversion: linear sRGB to D65 XYZ.
        let x65 = (506_752.0 / 1_228_815.0) * linearRed
            + (87_881.0 / 245_763.0) * linearGreen
            + (12_673.0 / 70_218.0) * linearBlue
        let y65 = (87_098.0 / 409_605.0) * linearRed
            + (175_762.0 / 245_763.0) * linearGreen
            + (12_673.0 / 175_545.0) * linearBlue
        let z65 = (7_918.0 / 409_605.0) * linearRed
            + (87_881.0 / 737_289.0) * linearGreen
            + (1_001_167.0 / 1_053_270.0) * linearBlue

        // Bradford-adapt XYZ from D65 to D50.
        let x50 = 1.0479297925449969 * x65
            + 0.022946870601609652 * y65
            - 0.05019226628920524 * z65
        let y50 = 0.02962780877005599 * x65
            + 0.9904344267538799 * y65
            - 0.017073799063418826 * z65
        let z50 = -0.009243040646204504 * x65
            + 0.015055191490298152 * y65
            + 0.7518742814281371 * z65

        let d50X = 0.3457 / 0.3585
        let d50Z = (1 - 0.3457 - 0.3585) / 0.3585
        let fx = Self.labTransform(x50 / d50X)
        let fy = Self.labTransform(y50)
        let fz = Self.labTransform(z50 / d50Z)
        let lightness = max(0, min(100, 116 * fy - 16))
        let a = 500 * (fx - fy)
        let b = 200 * (fy - fz)
        let chroma = hypot(a, b)
        guard chroma > 0.0015 else { return (lightness, 0, 0) }
        let hue = (atan2(b, a) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        return (lightness, chroma, hue)
    }

    private static func clamped(_ component: Double) -> Double {
        min(1, max(0, component))
    }

    private static func linearized(_ component: Double) -> Double {
        let magnitude = abs(component)
        guard magnitude > 0.04045 else { return component / 12.92 }
        let sign = component < 0 ? -1.0 : 1.0
        return sign * pow((magnitude + 0.055) / 1.055, 2.4)
    }

    private static func labTransform(_ component: Double) -> Double {
        let epsilon = 216.0 / 24_389.0
        let kappa = 24_389.0 / 27.0
        return component > epsilon
            ? pow(component, 1.0 / 3.0)
            : (kappa * component + 16) / 116
    }

    private static func formatted(_ format: String, _ values: CVarArg...) -> String {
        String(
            format: format,
            locale: Locale(identifier: "en_US_POSIX"),
            arguments: values
        )
    }
}
