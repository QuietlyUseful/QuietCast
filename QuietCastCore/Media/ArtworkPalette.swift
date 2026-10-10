import Foundation

/// A colour taken from a cover, safe to put a screen on.
///
/// The player and the collection header used a fixed wash per media kind, so
/// every album in the library sat on the same pale blue — Pocahontas's orange
/// cover included. Apple Music and Spotify both ground those screens in the
/// artwork, and it is most of why their now-playing screen feels like it
/// belongs to the record.
///
/// **The naive version of this feature is a legibility bug.** Take the dominant
/// colour, put it behind the screen, and a cover with a bright yellow gives you
/// white text on yellow. So what is extracted here is deliberately *not* a
/// colour: it is a **hue and a bounded saturation**. The lightness is supplied
/// by the app for the current appearance, and it is a constant. That is what
/// guarantees the text contrast is the same over every cover in the library,
/// whatever the cover is.
///
/// The reduction lives in Core, and only the pixel reading is in the app target
/// — the usual split, and it is what lets the interesting half be tested
/// without rendering anything.
public struct ArtworkPalette: Hashable, Sendable {

    /// 0…1 around the colour wheel.
    public let hue: Double
    /// 0…1, already bounded by `maximumSaturation` — a neon cover must not
    /// produce a neon screen.
    public let saturation: Double

    public init(hue: Double, saturation: Double) {
        self.hue = hue.truncatingRemainder(dividingBy: 1).magnitude
        self.saturation = Swift.min(Swift.max(saturation, 0), Self.maximumSaturation)
    }

    /// One sampled pixel, 0…1 per channel.
    public struct Sample: Hashable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    // MARK: - Tuning

    /// Above this a ground competes with the content in front of it.
    public static let maximumSaturation: Double = 0.55
    /// Below this a pixel's hue is not meaningful — greys, near-whites and
    /// near-blacks all report *some* hue and it is noise.
    static let minimumUsableSaturation: Double = 0.18
    /// Only a *lower* bound. An upper one of 0.95 looks reasonable and is a bug:
    /// it excludes every fully saturated primary, because pure red is
    /// brightness 1.0 — so the brightest, most obviously coloured covers in a
    /// library were the ones that got no palette at all. Near-white is already
    /// excluded by `minimumUsableSaturation`, which is the correct gate for it;
    /// brightness only needs to keep out near-black, whose hue is noise.
    static let usableBrightness: ClosedRange<Double> = 0.12...1.0
    /// Enough bins to keep red and orange apart, few enough that a gradient
    /// across one cover still lands mostly in one.
    static let bins = 24
    /// A cover has to be *mostly* coloured to colour a screen. Below this the
    /// caller falls back to the per-kind wash, which is the right answer for a
    /// black-and-white photograph.
    static let minimumColouredFraction: Double = 0.08

    // MARK: - Extraction

    /// The dominant hue of a cover, or `nil` when it does not have one.
    ///
    /// `nil` is a real answer and callers must honour it: a greyscale sleeve, a
    /// plain white classical cover, or the placeholder drawn when there is no
    /// artwork at all. Inventing a hue for those produces a faint wrong tint
    /// that looks like a rendering fault.
    public static func extract(from samples: [Sample]) -> ArtworkPalette? {
        guard !samples.isEmpty else { return nil }

        var weights = [Double](repeating: 0, count: bins)
        var coloured = 0

        for sample in samples {
            let hsb = sample.hsb
            guard hsb.saturation >= minimumUsableSaturation,
                  usableBrightness.contains(hsb.brightness)
            else { continue }

            coloured += 1
            // Weighted towards saturated, mid-bright pixels: those are what a
            // person would name as "the colour of the cover".
            //
            // Saturation is **squared**, and that is what makes this work
            // rather than merely run. Weighted linearly, a large dim sleeve at
            // 0.44 saturation outvoted a vivid subject at 0.9 simply by
            // covering three times the area — so the ground came out
            // near-grey, which is indistinguishable from the feature being
            // off. Squaring is the difference between "mostly dark blue with
            // an orange sun on it" resolving to grey and resolving to orange.
            let weight = hsb.saturation * hsb.saturation * (1 - abs(hsb.brightness - 0.6))
            let bin = Swift.min(bins - 1, Int(hsb.hue * Double(bins)))
            weights[bin] += weight
        }

        guard Double(coloured) / Double(samples.count) >= minimumColouredFraction,
              let winner = weights.indices.max(by: { weights[$0] < weights[$1] }),
              weights[winner] > 0
        else { return nil }

        // Averaged across the winning bin and its neighbours, as unit vectors.
        //
        // Vectors rather than numbers because hue wraps: the mean of 0.02 and
        // 0.98 is 0.0 — the red they both nearly are — and not 0.5, which is
        // cyan. Neighbours are included because a bin edge falling through the
        // middle of one cover's red would otherwise snap the whole screen to
        // whichever side won by a pixel.
        var x = 0.0
        var y = 0.0
        var total = 0.0
        for offset in -1...1 {
            let bin = (winner + offset + bins) % bins
            let weight = weights[bin]
            guard weight > 0 else { continue }
            let angle = (Double(bin) + 0.5) / Double(bins) * 2 * .pi
            x += cos(angle) * weight
            y += sin(angle) * weight
            total += weight
        }
        guard total > 0 else { return nil }

        var hue = atan2(y, x) / (2 * .pi)
        if hue < 0 { hue += 1 }

        // Saturation from how strongly the cover voted, not from the single
        // most saturated pixel in it — one neon sticker on a muted sleeve must
        // not colour the screen.
        let strength = total / Double(coloured)
        return ArtworkPalette(hue: hue, saturation: strength * 1.4)
    }
}

extension ArtworkPalette.Sample {
    /// Hue, saturation and brightness, 0…1.
    var hsb: (hue: Double, saturation: Double, brightness: Double) {
        let maximum = Swift.max(red, green, blue)
        let minimum = Swift.min(red, green, blue)
        let delta = maximum - minimum

        guard delta > 0 else { return (0, 0, maximum) }

        let hue: Double
        switch maximum {
        case red: hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
        case green: hue = (blue - red) / delta + 2
        default: hue = (red - green) / delta + 4
        }

        var normalised = hue / 6
        if normalised < 0 { normalised += 1 }
        return (normalised, maximum > 0 ? delta / maximum : 0, maximum)
    }
}
