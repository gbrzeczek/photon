// Photon's update key, an Ed25519 key pair. Sparkle installs only an update signed with the private key
// that matches the app's SUPublicEDKey. Plain Ed25519 through CryptoKit, as Sparkle's own tools use, so a
// release needs nothing else installed.
//
//   swift update-key.swift generate              a new private key and its public key, a line each
//   swift update-key.swift check <public-key>    fails unless the private key matches
//   swift update-key.swift sign <file> <public-key>
//                                                the file's signature, after checking it verifies
//
// check and sign take the private key from PHOTON_UPDATE_KEY: 32 bytes in base64, Sparkle's own format.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func privateKey(matching publicKey: String) -> Curve25519.Signing.PrivateKey {
    let text = (ProcessInfo.processInfo.environment["PHOTON_UPDATE_KEY"] ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { fail("PHOTON_UPDATE_KEY isn't set. See Distribution in docs/PLAN.md.") }
    guard let seed = Data(base64Encoded: text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    else { fail("PHOTON_UPDATE_KEY isn't 32 bytes in base64.") }
    guard !publicKey.isEmpty else {
        fail("SUPublicEDKey in Config/Info.plist is empty. Run scripts/release/make-update-key.sh once.")
    }
    guard key.publicKey.rawRepresentation.base64EncodedString() == publicKey else {
        fail("PHOTON_UPDATE_KEY doesn't match the app's SUPublicEDKey, so installed copies would refuse the update.")
    }
    return key
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("generate", 1):
    let key = Curve25519.Signing.PrivateKey()
    print(key.rawRepresentation.base64EncodedString())
    print(key.publicKey.rawRepresentation.base64EncodedString())
case ("check", 2):
    _ = privateKey(matching: arguments[1])
case ("sign", 3):
    let key = privateKey(matching: arguments[2])
    guard let data = FileManager.default.contents(atPath: arguments[1]) else { fail("can't read \(arguments[1]).") }
    guard let signature = try? key.signature(for: data), key.publicKey.isValidSignature(signature, for: data)
    else { fail("signing \(arguments[1]) failed.") }
    print(signature.base64EncodedString())
default:
    fail("usage: update-key.swift generate | check <public-key> | sign <file> <public-key>")
}
