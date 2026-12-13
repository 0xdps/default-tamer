//
//  LicensingView.swift
//  Default Tamer
//
//  Preferences tab for managing the Power plan license.
//

import SwiftUI

struct LicensingTab: View {
    @EnvironmentObject var licensing: LicensingManager
    @EnvironmentObject var appState: AppState
    @ObservedObject private var promoManager = PromoManager.shared
    @State private var showSignOutConfirmation = false

    // Promo code (auto-applied from deep links; no manual UI)
    @State private var promoCode = ""
    @State private var promoResult: PromoValidationResult?

    private var validatedPromoCode: String? {
        guard let result = promoResult, result.valid else { return nil }
        return promoCode.trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                statusSection
                    .padding(28)

                Divider()
                    .padding(.horizontal, 28)

                featuresSection
                    .padding(28)
            }
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .confirmationDialog("Sign out?", isPresented: $showSignOutConfirmation, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { licensing.signOut() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("You'll need to sign in again to access Power features on this device.")
        }
        // When the tab appears, fetch the latest promo immediately (bypasses the 24h
        // throttle so the tab always shows the current state) and apply any already-
        // published value in case the fetch completed before this view was created.
        .onAppear {
            applyActivePromoIfNeeded(promoManager.activePromo)
            promoManager.checkNow()
        }
        // Auto-fill + validate whenever PromoManager publishes a new active promo
        // (from the daily poll or a deep link tap).
        .onReceive(promoManager.$activePromo) { promo in
            applyActivePromoIfNeeded(promo)
        }
    }

    private func applyActivePromoIfNeeded(_ promo: PromoConfig?) {
        guard let code = promo?.code, !code.isEmpty else { return }
        let current = promoCode.trimmingCharacters(in: .whitespaces)
        guard current.isEmpty || current.lowercased() != code.lowercased() else { return }
        // Validate silently first — only show the promo in the UI if the server
        // confirms it's active. This avoids flashing an error for expired/inactive codes.
        Task {
            let result = await licensing.validatePromoCode(code)
            guard result.valid else { return }
            promoCode = code
            promoResult = result
        }
    }

    // MARK: - Status section

    @ViewBuilder
    private var statusSection: some View {
        if licensing.isValidating && licensing.status == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking license…")
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else if let status = licensing.status, status.plan.isPaid {
            VStack(alignment: .leading, spacing: 16) {
                activePlanSection
                activationStateCard
            }
        } else if licensing.status != nil {
            freePlanSection
        } else if case .serverUnreachable = licensing.activationState {
            serverUnreachableSection
        } else {
            notSignedInSection
        }
    }

    // Activation state supplemental card (shown below activePlanSection when relevant)
    @ViewBuilder
    private var activationStateCard: some View {
        switch licensing.activationState {
        case .overLimit(let used, let total):
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(used) of \(total) seats in use")
                        .font(.subheadline).fontWeight(.semibold)
                    Text("This device couldn't be activated. Free a seat from another device.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    NSWorkspace.shared.open(SeatAPIConstants.accountURL)
                } label: {
                    Text("Manage")
                        .font(.subheadline).fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .padding(14)
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.orange.opacity(0.25), lineWidth: 1)
            )

        case .machineChangeLimit:
            VStack(alignment: .leading, spacing: 6) {
                Text("Machine change limit reached")
                    .font(.subheadline).fontWeight(.semibold)
                Text("Your license has used all its machine changes. You can still use the Macs already assigned to it.")
                    .font(.caption).foregroundColor(.secondary)
                Button("Manage devices") {
                    NSWorkspace.shared.open(SeatAPIConstants.accountURL)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))

        case .deactivatedRemotely:
            HStack(spacing: 12) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("This device was deactivated")
                        .font(.subheadline).fontWeight(.semibold)
                    Text("Your license is active but this device was removed remotely.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    licensing.reactivateThisMac()
                } label: {
                    Text("Re-activate")
                        .font(.subheadline).fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .padding(14)
            .background(Color.red.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.red.opacity(0.25), lineWidth: 1)
            )

        default:
            EmptyView()
        }
    }

    // Active paid plan
    @ViewBuilder
    private var activePlanSection: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.orange.opacity(0.12))
                    .frame(width: 52, height: 52)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.orange)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Power Plan")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("ACTIVE")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                }
                Text("Lifetime license")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                // Seat usage badge
                switch licensing.activationState {
                case .activated(let used, let total):
                    Text("\(used) of \(total) seat\(total == 1 ? "" : "s") active")
                        .font(.caption)
                        .foregroundColor(.secondary)
                case .activating:
                    Text("Activating seat…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                default:
                    EmptyView()
                }
            }

            Spacer()

            HStack(spacing: 14) {
                Button {
                    licensing.validateNow()
                } label: {
                    if licensing.isValidating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(licensing.isValidating)
                .help("Refresh license status")

                Button {
                    showSignOutConfirmation = true
                } label: {
                    Text("Sign out")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Sign out of your Power plan account")
            }
        }
    }

    // Signed in but free
    private var freePlanSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let exhaustedMsg = licensing.retryExhaustedMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(exhaustedMsg)
                        .font(.caption)
                        .foregroundColor(.primary)
                }
                .padding(12)
                .background(Color.orange.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.orange.opacity(0.1))
                        .frame(width: 52, height: 52)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.orange)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Upgrade to Power")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("You're signed in — unlock all features below")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 10) {
                upgradeButton
            }

            HStack(spacing: 10) {
                Button {
                    licensing.validateNow()
                } label: {
                    Label("Restore", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help("Re-check for an existing license on your account")

                Spacer()

                Button {
                    showSignOutConfirmation = true
                } label: {
                    Text("Sign Out")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Server unreachable

    /// Shown when the licensing server cannot be reached and we have no cached
    /// license status — prevents the UI from misleadingly showing "not signed in"
    /// to users who have a stored session but are temporarily offline.
    private var serverUnreachableSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.orange.opacity(0.1))
                        .frame(width: 52, height: 52)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 22))
                        .opacity(0.4)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Power Plan")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("Unable to verify license — check your connection")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    licensing.validateNow()
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
    }

    // Not signed in
    private var notSignedInSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.orange.opacity(0.1))
                        .frame(width: 52, height: 52)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.orange)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Power Plan")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("Unlock advanced routing on this Mac")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 10) {
                upgradeButton
                Button {
                    licensing.startActivation(fallbackBrowserId: appState.settings.fallbackBrowserId)
                } label: {
                    Label("I already have Power", systemImage: "person.fill")
                }
                .buttonStyle(.bordered)
                .help("Sign in to activate your existing Power plan on this Mac")
            }
        }
    }

    // MARK: - Promo code

    /// Button that opens the pricing page (with active promo pre-applied if available).
    private var upgradeButton: some View {
        Button {
            licensing.startUpgrade(
                promoCode: validatedPromoCode,
                fallbackBrowserId: appState.settings.fallbackBrowserId
            )
        } label: {
            Label("Get Power Plan", systemImage: "bolt.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
    }

    // MARK: - Features grid

    /// Column count adapts to feature count:
    ///   2 features → 1 row  of 2  (2 cols)
    ///   3 features → 1 row  of 3  (3 cols)
    ///   4 features → 2 rows of 2  (2 cols)
    private var featureColumnCount: Int {
        switch LicenseFeature.allCases.count {
        case 3:  return 3
        default: return 2
        }
    }

    private var featuresSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What’s included")
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: featureColumnCount),
                spacing: 12
            ) {
                featureTile(
                    icon: "eye.slash",
                    title: "Private Browsing",
                    description: "Route links to private/incognito browser sessions.",
                    feature: .privateBrowsing
                )
                featureTile(
                    icon: "person.2",
                    title: "Chrome Profiles",
                    description: "Open links in a specific Chrome profile by name.",
                    feature: .chromeProfiles
                )
                featureTile(
                    icon: "keyboard",
                    title: "Keyboard Shortcuts",
                    description: "Trigger routing rules with a global hotkey.",
                    feature: .shortcutRules
                )
            }
        }
    }

    private func featureTile(icon: String, title: String, description: String, feature: LicenseFeature) -> some View {
        let unlocked = licensing.isEnabled(feature)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(unlocked ? .orange : .secondary)
                    .frame(width: 20)
                Spacer()
                if unlocked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                } else {
                    PlusFeatureBadge()
                }
            }

            Text(title)
                .font(.subheadline)
                .fontWeight(.medium)

            Spacer(minLength: 0)

            Text(description)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 110, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    unlocked ? Color.orange.opacity(0.35) : Color.primary.opacity(0.07),
                    lineWidth: unlocked ? 1.5 : 1
                )
        )
    }
}

