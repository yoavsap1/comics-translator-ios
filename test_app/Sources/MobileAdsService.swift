import SwiftUI
import GoogleMobileAds
import UserMessagingPlatform

private enum Units {
    #if ADMOB_PRODUCTION && !targetEnvironment(simulator)
    static let banner = "ca-app-pub-3940256099942544/2435281174"
    static let translation = "ca-app-pub-3940256099942544/4411468910"
    #else
    static let banner = "ca-app-pub-3940256099942544/2435281174"
    static let translation = "ca-app-pub-3940256099942544/4411468910"
    #endif
}

@MainActor
final class MobileAdsService: NSObject, ObservableObject, FullScreenContentDelegate {
    static let shared = MobileAdsService()
    @Published private(set) var enabled = false
    @Published private(set) var privacyRequired = false
    @Published var privacyError: String?
    private var started = false
    private var sdkStarted = false
    private var consentRevision = 0
    private var configuring = false
    private var loading = false
    private var pending: InterstitialAd?
    private var loadedAt = Date.distantPast
    private var dismissal: CheckedContinuation<Void, Never>?

    func configure() async {
        guard !started else { return }
        started = true
        configuring = true
        defer { configuring = false }
        do {
            try await ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters())
            try await ConsentForm.loadAndPresentIfRequired(from: nil)
        } catch {
            print("Ad consent update failed: \(error.localizedDescription)")
        }
        await applyConsent()
    }

    func privacyOptions() async {
        guard !configuring, dismissal == nil else { return }
        configuring = true
        defer { configuring = false }
        privacyError = nil
        consentRevision += 1
        enabled = false
        pending = nil
        do {
            try await ConsentForm.presentPrivacyOptionsForm(from: nil)
        } catch {
            privacyError = error.localizedDescription
        }
        await applyConsent()
    }

    private func applyConsent() async {
        privacyRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        guard ConsentInformation.shared.canRequestAds else { return }
        if !sdkStarted {
            let config = MobileAds.shared.requestConfiguration
            config.publisherPrivacyPersonalizationState = .disabled
            config.setPublisherFirstPartyIDEnabled(false)
            await MobileAds.shared.start()
            sdkStarted = true
        }
        enabled = true
        preload()
    }

    func preload() {
        guard enabled, !loading, pending == nil || Date().timeIntervalSince(loadedAt) > 3300 else { return }
        loading = true
        let revision = consentRevision
        pending = nil
        Task {
            defer {
                loading = false
                if revision != consentRevision { preload() }
            }
            do {
                let ad = try await InterstitialAd.load(with: Units.translation, request: Request())
                guard enabled, revision == consentRevision else { return }
                pending = ad
                loadedAt = Date()
            } catch {
                print("Translation ad unavailable: \(error.localizedDescription)")
            }
        }
    }

    func presentForTranslation(cancelled: () -> Bool) async {
        // Present once at the transition into processing, never over the results.
        preload()
        let deadline = ContinuousClock.now + .seconds(2)
        while (configuring || loading) && pending == nil && ContinuousClock.now < deadline {
            guard !cancelled(), !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !cancelled(), !Task.isCancelled else { return }
        guard enabled, let ad = pending, dismissal == nil,
              UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(loadedAt) < 3600 else { return }
        // Translation is itself presented in a SwiftUI fullScreenCover.
        guard var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        guard presenter.viewIfLoaded?.window != nil, !presenter.isBeingDismissed else { return }
        pending = nil
        do {
            try ad.canPresent(from: presenter)
        } catch {
            print("Translation ad cannot present: \(error.localizedDescription)")
            preload()
            return
        }
        ad.fullScreenContentDelegate = self
        await withCheckedContinuation { continuation in
            dismissal = continuation
            ad.present(from: presenter)
        }
        withExtendedLifetime(ad) {}
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        finishPresentation()
    }

    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        print("Translation ad failed: \(error.localizedDescription)")
        finishPresentation()
    }

    private func finishPresentation() {
        dismissal?.resume()
        dismissal = nil
        preload()
    }
}

struct AdBanner: View {
    var atScreenTop = false
    @ObservedObject private var ads = MobileAdsService.shared
    @State private var width: CGFloat = 0

    var body: some View {
        if ads.enabled {
            let size = largeAnchoredAdaptiveBanner(width: max(320, width))
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: width >= 320 ? size.size.height : 0)
                .onGeometryChange(for: CGFloat.self) { min(728, floor($0.size.width)) } action: { width = $0 }
                .overlay {
                    if width >= 320 {
                        GoogleBanner(size: size)
                            .frame(width: width, height: size.size.height)
                            .id(size.size.debugDescription)
                    }
                }
                .background {
                    if atScreenTop {
                        Color(uiColor: .systemBackground).ignoresSafeArea(.container, edges: .top)
                    }
                }
                .padding(.top, atScreenTop ? 0 : 12)
                .padding(.bottom, 12)
        }
    }
}

private struct GoogleBanner: UIViewRepresentable {
    let size: AdSize
    func makeUIView(context: Context) -> BannerView {
        let banner = BannerView(adSize: size)
        banner.adUnitID = Units.banner
        banner.load(Request())
        return banner
    }
    func updateUIView(_ uiView: BannerView, context: Context) {}
}
