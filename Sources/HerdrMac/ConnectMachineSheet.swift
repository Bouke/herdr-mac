import HerdrCore
import SwiftUI

/// Connect to Machine (⌘K), as the Finder's Connect to Server: an address to type, and below
/// it the machines disconnected here, the Macs on this network and the hosts in the ssh
/// config. Picking one fills in the address; a double-click connects.
struct ConnectMachineSheet: View {
    @Environment(HerdrStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Runs `hc` with these arguments in a new tab: for what asks the person something.
    let inTerminal: (_ title: String, _ args: [String]) -> Void

    @State private var nearby = NearbyMachines()
    @State private var hosts: [String] = []
    @State private var address = ""
    @State private var picked: Pick?
    /// The name a recent machine had, to connect it under again (its spaces keep their ids).
    @State private var name: String?
    /// The address a pick filled in: typing another one drops the pick's name.
    @State private var filled: String?
    @State private var connecting = false
    @State private var problem: String?

    enum Pick: Hashable { case recent(RecentMachine), nearby(String), host(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect to Machine").font(.headline)
            Text("Herdr reaches it over ssh. What runs there keeps running while this Mac sleeps or disconnects.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Address", text: $address, prompt: Text("user@host"))
                .onSubmit(connect)
                .onChange(of: address) { if address != filled { name = nil } }
            List(selection: $picked) {
                if !store.recentMachines.isEmpty {
                    Section("Recent") {
                        ForEach(store.recentMachines, id: \.self) { m in
                            row(m.name, m.target, "clock").tag(Pick.recent(m))
                                .contextMenu { Button("Remove from Recent") { store.forgetRecent(m) } }
                        }
                    }
                }
                Section("On This Network") {
                    if nearby.names.isEmpty {
                        Text("Macs with Remote Login on show here.").foregroundStyle(.secondary).selectionDisabled()
                    }
                    ForEach(nearby.names, id: \.self) { n in row(n, nil, "desktopcomputer").tag(Pick.nearby(n)) }
                }
                if !hosts.isEmpty {
                    Section("From Your ssh Config") {
                        ForEach(hosts, id: \.self) { h in row(h, nil, "server.rack").tag(Pick.host(h)) }
                    }
                }
            }
            .contextMenu(forSelectionType: Pick.self) { _ in } primaryAction: { _ in connect() }
            .frame(height: 240)
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if connecting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: connect).keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || connecting)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { nearby.start(); hosts = SSHConfig.hosts() }
        .onDisappear { nearby.stop() }
        .onChange(of: picked) { _, pick in fill(pick) }
    }

    private func row(_ title: String, _ detail: String?, _ symbol: String) -> some View {
        Label {
            HStack {
                Text(title)
                if let detail, detail != title { Text(detail).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: symbol) }
    }

    private func target(_ pick: Pick) -> String? {
        switch pick {
        case .recent(let m): m.target
        case .host(let h): h
        case .nearby: nil
        }
    }

    /// A picked machine's address in the field; a Mac on the network is looked up first.
    private func fill(_ pick: Pick?) {
        guard let pick else { return }
        problem = nil
        if let t = target(pick) {
            filled = t
            address = t
            if case .recent(let m) = pick { name = m.name }
            return
        }
        guard case .nearby(let n) = pick else { return }
        Task {
            let found = await NearbyMachines.target(of: n)
            guard picked == pick else { return }
            if let found { filled = found; address = found } else { problem = "\(n) didn't say where it is. Try again, or type its address." }
        }
    }

    /// Connects without asking anything (keys and a known host). When ssh needs the person
    /// (a password, a new host key) or herdr-core must be installed there, `hc machine add`
    /// runs in a tab to answer it, as herdr-app sends people to a terminal.
    private func connect() {
        let target = address.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, !connecting else { return }
        connecting = true
        problem = nil
        Task {
            defer { connecting = false }
            do {
                try await store.addMachine(target, name: name)
                dismiss()
            } catch let error as HcError where error.kind == "already_added" {
                problem = "\(target) is connected already."
            } catch let error as HcError where Self.needsPerson(error) {
                inTerminal("Connect to \(target)", ["machine", "add", target] + (name.map { ["--name", $0] } ?? []))
                dismiss()
            } catch {
                problem = "Couldn't connect to \(target): \(error)"
            }
        }
    }

    static func needsPerson(_ error: HcError) -> Bool {
        ["hc_missing", "incompatible", "login_needed", "auth_failed", "host_key"].contains(error.kind ?? "")
            || error.message.range(of: "password|passphrase|host key|permission denied|login", options: [.regularExpression, .caseInsensitive]) != nil
    }
}
