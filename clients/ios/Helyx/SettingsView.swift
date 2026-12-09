import SwiftUI

/// The server of the app: the address, the port, and the token of a local
/// server, or a pairing link of a remote one. With no settings, the app
/// starts here; a wrong address or link shows the text of the error that the
/// bindings threw (`docs/features/ios-app.md`, "The settings").
struct SettingsView: View {
    @EnvironmentObject private var store: Store
    @State private var address = ""
    @State private var port = ""
    @State private var token = ""
    @State private var link = ""
    @State private var failure: String?

    var body: some View {
        Form {
            Section("Server") {
                TextField("Address", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                TextField("Port", text: $port)
                    .keyboardType(.numberPad)
                // Not a password of an account: no offer to save it.
                SecureField("Token", text: $token)
                    .textContentType(.oneTimeCode)
            }
            Section {
                Button("Connect") { connect() }
            }
            Section {
                // A link is a one-time secret, as the token is.
                SecureField("helyx-pair:1:…", text: $link)
                    .textContentType(.oneTimeCode)
                Button("Pair") { pair() }
                    .disabled(link.isEmpty)
            } header: {
                Text("Pair with Link")
            } footer: {
                if case let .paired(name) = store.settings {
                    Text("Paired as \(name).")
                }
            }
            if store.settings != nil {
                Section {
                    Button("Cancel") { store.cancelSettings() }
                }
            }
            if let message = failure ?? store.notice {
                Section {
                    Text(message).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Server")
        .onAppear(perform: fill)
    }

    private func fill() {
        if case let .local(address, port, token) = store.settings {
            self.address = address
            self.port = String(port)
            self.token = token
        } else {
            address = "127.0.0.1"
            port = ""
            token = ""
        }
        link = ""
        failure = nil
    }

    private func pair() {
        failure = nil
        store.pair(link)
        link = ""
    }

    private func connect() {
        guard let number = UInt16(port), number != 0 else {
            failure = "the port is 1 to 65535"
            return
        }
        guard !address.isEmpty else {
            failure = "the address is an IP address"
            return
        }
        failure = nil
        store.use(
            ServerSettings(address: address, port: number, token: token)
        )
    }
}
