import AuthenticationServices
import UIKit

/// Shows Tailscale's sign-in page in a system web authentication sheet.
///
/// The page has no address to call back: the caller watches the node and calls `dismiss()`
/// when it is running (docs/ARCHITECTURE.md, section 4.3).
@MainActor
final class WebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Outcome: CustomStringConvertible {
        case dismissedByApp, cancelledByUser, failed(String)

        var description: String {
            switch self {
            case .dismissedByApp: "dismissed by the app"
            case .cancelledByUser: "cancelled by the user"
            case .failed(let message): "failed: \(message)"
            }
        }
    }

    private var session: ASWebAuthenticationSession?
    private var anchor: ASPresentationAnchor?
    private var dismissing = false

    var isPresenting: Bool { session != nil }

    func present(_ url: URL, onClose: @escaping @MainActor (Outcome) -> Void) {
        guard session == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            onClose(.failed("there is no window to present the sheet in"))
            return
        }
        anchor = scene.keyWindow ?? UIWindow(windowScene: scene)
        dismissing = false
        // The scheme is never called; the session needs one to be created.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("ownterm")) { [weak self] _, error in
            let message = error.map { ($0 as? ASWebAuthenticationSessionError)?.code == .canceledLogin ? nil : $0.localizedDescription }
            Task { @MainActor in
                guard let self else { return }
                let dismissedByApp = self.dismissing
                self.session = nil
                self.dismissing = false
                if dismissedByApp {
                    onClose(.dismissedByApp)
                } else if let failure = message ?? nil {
                    onClose(.failed(failure))
                } else {
                    onClose(.cancelledByUser)
                }
            }
        }
        session.presentationContextProvider = self
        // Share Safari's cookies, so an identity provider the user is signed in to is not asked again.
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        if !session.start() {
            self.session = nil
            onClose(.failed("the sheet could not be presented"))
        }
    }

    func dismiss() {
        guard let session else { return }
        dismissing = true
        session.cancel()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let anchor else { preconditionFailure("the anchor is asked for only while a session is presented") }
        return anchor
    }
}
