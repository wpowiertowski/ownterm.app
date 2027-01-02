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
    private var onClose: (@MainActor (Outcome) -> Void)?
    /// Tells a late callback of an earlier session apart from the current one.
    private var presentation = 0

    var isPresenting: Bool { session != nil }

    func present(_ url: URL, onClose: @escaping @MainActor (Outcome) -> Void) {
        guard session == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            onClose(.failed("there is no window to present the sheet in"))
            return
        }
        anchor = scene.keyWindow ?? UIWindow(windowScene: scene)
        presentation += 1
        let presented = presentation
        // The scheme is never called; the session needs one to be created.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("ownterm")) { [weak self] _, error in
            let message = error.map { ($0 as? ASWebAuthenticationSessionError)?.code == .canceledLogin ? nil : $0.localizedDescription }
            Task { @MainActor in
                // Nothing to do if the app closed this sheet itself: `dismiss()` reported it.
                guard let self, self.session != nil, self.presentation == presented else { return }
                if let failure = message ?? nil {
                    self.close(.failed(failure))
                } else {
                    self.close(.cancelledByUser)
                }
            }
        }
        session.presentationContextProvider = self
        // Share Safari's cookies, so an identity provider the user is signed in to is not asked again.
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        self.onClose = onClose
        if !session.start() {
            close(.failed("the sheet could not be presented"))
        }
    }

    /// Closes the sheet from the app. The system does not call the session's completion
    /// handler after `cancel()` (seen on an iPhone in spike S1), so the outcome is reported
    /// from here and not from the handler.
    func dismiss() {
        guard let session else { return }
        session.cancel()
        close(.dismissedByApp)
    }

    private func close(_ outcome: Outcome) {
        let onClose = self.onClose
        session = nil
        self.onClose = nil
        onClose?(outcome)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let anchor else { preconditionFailure("the anchor is asked for only while a session is presented") }
        return anchor
    }
}
