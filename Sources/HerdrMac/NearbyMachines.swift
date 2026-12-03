import dnssd
import Foundation
import Network
import Observation
import SystemConfiguration

/// Macs on this network you can log in to: Remote Login announces itself by Bonjour
/// (`_ssh._tcp`). Looked for only while Connect to Machine is open.
@MainActor @Observable
final class NearbyMachines {
    /// Their names as they announce them ("Bouke’s MacBook Air"), this Mac left out.
    private(set) var names: [String] = []
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: "local."), using: .tcp)
        let me = SCDynamicStoreCopyComputerName(nil, nil) as String?
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            // One per interface (Wi-Fi, Ethernet): each name once.
            let found = Set(results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint, name != me { return name }
                return nil
            })
            MainActor.assumeIsolated { self?.names = found.sorted() }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// What ssh reaches an announced Mac by (`Boukes-MacBook-Air.local`, with `:port` when
    /// it isn't 22). Nil when it doesn't answer within a few seconds.
    static func target(of name: String) async -> String? {
        await withCheckedContinuation { done in
            let lookup = Lookup { done.resume(returning: $0) }
            lookup.start(name)
        }
    }

    /// One DNSServiceResolve, answered once (or given up on) on the main queue.
    private final class Lookup {
        private var ref: DNSServiceRef?
        private var answer: ((String?) -> Void)?
        /// Kept alive while it runs: the service holds only a pointer to it.
        @MainActor private static var lookups: [ObjectIdentifier: Lookup] = [:]

        init(_ answer: @escaping (String?) -> Void) { self.answer = answer }

        @MainActor func start(_ name: String) {
            Self.lookups[ObjectIdentifier(self)] = self
            let context = Unmanaged.passUnretained(self).toOpaque()
            let error = DNSServiceResolve(&ref, 0, 0, name, "_ssh._tcp", "local.", { _, _, _, error, _, host, port, _, _, context in
                guard let context else { return }
                let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
                var target = host.map { String(cString: $0) }.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
                let p = UInt16(bigEndian: port)
                if p != 22, let t = target { target = "\(t):\(p)" }
                MainActor.assumeIsolated { lookup.finish(error == kDNSServiceErr_NoError ? target : nil) }
            }, context)
            guard error == kDNSServiceErr_NoError, let ref else { return finish(nil) }
            DNSServiceSetDispatchQueue(ref, .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in finish(nil) }
        }

        @MainActor private func finish(_ target: String?) {
            guard let answer else { return }
            self.answer = nil
            if let ref { DNSServiceRefDeallocate(ref) }
            ref = nil
            answer(target)
            Self.lookups[ObjectIdentifier(self)] = nil
        }
    }
}
