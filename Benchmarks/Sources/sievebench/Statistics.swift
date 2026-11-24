import Foundation

/// Two-sided p-value of Welch's t-test (unequal variances) for a difference in means:
/// how likely a gap at least this large is if both samples came from the same distribution.
/// Needs at least two values in each sample.
func welchTTestPValue(_ a: [Double], _ b: [Double]) -> Double {
    precondition(a.count > 1 && b.count > 1, "Welch's t-test needs at least two values per sample")
    let (na, nb) = (Double(a.count), Double(b.count))
    let (va, vb) = (pow(standardDeviation(a), 2) / na, pow(standardDeviation(b), 2) / nb)
    let difference = mean(a) - mean(b)
    let variance = va + vb
    // No spread at all (e.g. identical runs): any difference is certain, none is no evidence.
    guard variance > 0 else { return difference == 0 ? 1 : 0 }
    let t = difference / variance.squareRoot()
    // Welch–Satterthwaite degrees of freedom.
    let df = variance * variance / (va * va / (na - 1) + vb * vb / (nb - 1))
    return studentTTwoSided(t: t, df: df)
}

/// P(|T| ≥ |t|) for Student's t distribution with `df` degrees of freedom.
func studentTTwoSided(t: Double, df: Double) -> Double {
    min(1, max(0, regularizedIncompleteBeta(x: df / (df + t * t), a: df / 2, b: 0.5)))
}

/// I_x(a, b), by the continued fraction in Numerical Recipes (§6.4).
func regularizedIncompleteBeta(x: Double, a: Double, b: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    let front = exp(lgamma(a + b) - lgamma(a) - lgamma(b) + a * log(x) + b * log(1 - x))
    // The continued fraction converges quickly only for x < (a + 1) / (a + b + 2).
    if x < (a + 1) / (a + b + 2) {
        return front * betaContinuedFraction(x: x, a: a, b: b) / a
    }
    return 1 - front * betaContinuedFraction(x: 1 - x, a: b, b: a) / b
}

private func betaContinuedFraction(x: Double, a: Double, b: Double) -> Double {
    let tiny = 1e-300
    var c = 1.0
    var d = 1 - (a + b) * x / (a + 1)
    if abs(d) < tiny { d = tiny }
    d = 1 / d
    var result = d
    for m in 1...300 {
        let m = Double(m)
        // Even step.
        var numerator = m * (b - m) * x / ((a + 2 * m - 1) * (a + 2 * m))
        d = 1 + numerator * d
        if abs(d) < tiny { d = tiny }
        c = 1 + numerator / c
        if abs(c) < tiny { c = tiny }
        d = 1 / d
        result *= d * c
        // Odd step.
        numerator = -(a + m) * (a + b + m) * x / ((a + 2 * m) * (a + 2 * m + 1))
        d = 1 + numerator * d
        if abs(d) < tiny { d = tiny }
        c = 1 + numerator / c
        if abs(c) < tiny { c = tiny }
        d = 1 / d
        let step = d * c
        result *= step
        if abs(step - 1) < 1e-12 { break }
    }
    return result
}

func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(values.count) }

/// Sample standard deviation (n − 1).
func standardDeviation(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let center = mean(values)
    return (values.reduce(0) { $0 + ($1 - center) * ($1 - center) } / Double(values.count - 1)).squareRoot()
}

/// The `p`th percentile, interpolating linearly between the closest ranks.
func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    let rank = p / 100 * Double(sorted.count - 1)
    let lower = Int(rank.rounded(.down)), upper = Int(rank.rounded(.up))
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
}
