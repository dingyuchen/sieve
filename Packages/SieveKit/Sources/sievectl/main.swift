import FilterKit
import Foundation

// Developer tool for building and inspecting DNS blocklists on a Mac.

//   sievectl dns --out FILE LIST ...              Build a DNS blocklist
//   sievectl lookup DNSFILE DOMAIN ...            Query a DNS blocklist

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func readText(_ path: String) -> String {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return String(decoding: data, as: UTF8.self)
}

func parseOut(_ args: inout [String]) -> String {
    guard let i = args.firstIndex(of: "--out"), i + 1 < args.count else { fail("missing --out") }
    let out = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return out
}

func dns(_ argv: [String]) throws {
    var args = argv
    let out = parseOut(&args)
    var builder = DNSBlocklistBuilder()
    for path in args { builder.add(listText: readText(path)) }
    let data = builder.build()
    try data.write(to: URL(fileURLWithPath: out))
    print("blocked domains \(builder.blockedCount), skipped lines \(builder.skipped), \(data.count / 1024) KB")
}

func lookup(_ args: [String]) throws {
    guard args.count >= 2 else { fail("usage: sievectl lookup DNSFILE DOMAIN ...") }
    let list = try DNSBlocklist(contentsOf: URL(fileURLWithPath: args[0]))
    for domain in args.dropFirst() { print("\(list.isBlocked(domain) ? "BLOCK" : "allow") \(domain)") }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    fail("usage: sievectl dns|lookup ...")
}
let rest = Array(arguments.dropFirst())
do {
    switch command {
    case "dns": try dns(rest)
    case "lookup": try lookup(rest)
    default: fail("unknown command \(command)")
    }
} catch {
    fail("error: \(error)")
}
