// Signs rules.json for the remote feed with an Ed25519 key (separate from Sparkle's).
//   swift scripts/rules-sign.swift keygen ~/.config/diskwise/rules-signing.key   → prints the public key
//   swift scripts/rules-sign.swift sign   ~/.config/diskwise/rules-signing.key rules.json → writes rules.json.sig
//   swift scripts/rules-sign.swift pub    ~/.config/diskwise/rules-signing.key   → prints the public key
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: keygen|pub|sign KEYFILE [rules.json]"); exit(64) }
let keyURL = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)

switch args[1] {
case "keygen":
    guard !FileManager.default.fileExists(atPath: keyURL.path) else { print("refusing to overwrite \(keyURL.path)"); exit(1) }
    try FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let key = Curve25519.Signing.PrivateKey()
    try key.rawRepresentation.base64EncodedString().write(to: keyURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "pub", "sign":
    let raw = try String(contentsOf: keyURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: raw)!)
    if args[1] == "pub" { print(key.publicKey.rawRepresentation.base64EncodedString()); exit(0) }
    guard args.count >= 4 else { print("usage: sign KEYFILE rules.json"); exit(64) }
    let file = URL(fileURLWithPath: args[3])
    let sig = try key.signature(for: Data(contentsOf: file)).base64EncodedString()
    try sig.write(to: file.appendingPathExtension("sig"), atomically: true, encoding: .utf8)
    print("wrote \(file.lastPathComponent).sig")
default:
    print("unknown command"); exit(64)
}
