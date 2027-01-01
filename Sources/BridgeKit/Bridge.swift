import COwnTermBridge

/// Entry point to the Go bridge. Transport and SSH implementations are added in milestone M1.
public enum Bridge {
    public struct ABIMismatch: Error, Equatable {
        public let header: Int32
        public let linked: Int32
    }

    /// Version string of the linked bridge.
    public static var version: String {
        String(cString: ownterm_bridge_version())
    }

    /// Throws if the linked Go archive was built from a different C API than this package.
    public static func checkABI() throws(ABIMismatch) {
        let linked = ownterm_bridge_abi_version()
        guard linked == OWNTERM_BRIDGE_ABI_VERSION else {
            throw ABIMismatch(header: OWNTERM_BRIDGE_ABI_VERSION, linked: linked)
        }
    }

    static func add(_ a: Int32, _ b: Int32) -> Int32 {
        ownterm_bridge_add(a, b)
    }
}
