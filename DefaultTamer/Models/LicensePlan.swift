//
//  LicensePlan.swift
//  Default Tamer
//
//  License plan model.
//

import Foundation

enum LicensePlan: String, Codable, Equatable {
    case free
    case plus

    /// User-visible name. "plus" is branded as "Power" in the UI.
    var displayName: String {
        switch self {
        case .free: return "Free"
        case .plus: return "Power"
        }
    }

    var isPaid: Bool { self == .plus }

    init(slug: String?) {
        switch slug {
        case "power-1", "power-2", "power-3":
            self = .plus
        default:
            self = .free
        }
    }
}

/// Features that are gated behind the Power plan.
/// Values must match the feature slugs configured in NubeAuth plan settings.
enum LicenseFeature: String, Codable, CaseIterable {
    case privateBrowsing = "private_browsing"
    case chromeProfiles  = "chrome_profiles"
    case shortcutRules   = "shortcut_rules"
}

/// The validated license state returned by the licensing backend.
struct LicenseStatus: Codable, Equatable {
    let licenseId: String
    let plan: LicensePlan
    let features: [String]

    /// Whether a specific feature is enabled for this license.
    func has(_ feature: LicenseFeature) -> Bool {
        features.contains(feature.rawValue)
    }
}
