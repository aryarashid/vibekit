import Foundation
import Testing
@testable import VibeKitCore

private func v4(_ port: UInt16, _ address: String = "127.0.0.1") -> PortBinding { PortBinding(port: port, address: address, isIPv6: false) }
private func v6(_ port: UInt16, _ address: String = "::1", acceptsIPv4: Bool? = nil) -> PortBinding {
    PortBinding(port: port, address: address, isIPv6: true, acceptsIPv4: acceptsIPv4)
}

private func server(_ framework: Framework, _ ports: [PortBinding], directory: String? = nil) -> Server {
    Server(id: "s", pid: 1, rootPid: 1, listenerPids: [1], startDate: Date(), ports: ports, framework: framework,
           project: nil, processName: framework.name, executable: "/bin/x", command: "x", directory: directory, launch: nil)
}

@Suite("Primary ports")
struct PortSelectionTests {
    @Test func preferredWebUIPortComesFirst() {
        let ports = PortScanner.orderedPorts([v4(1025), v4(8025)], hints: [], preferred: Framework.mailpit.preferredPorts)
        #expect(ports.map(\.port) == [8025, 1025])
    }

    @Test func preferredPortsKeepTheirOrder() {
        let ports = PortScanner.orderedPorts([v4(9000), v4(9001), v4(1234)], hints: [], preferred: Framework.minio.preferredPorts)
        #expect(ports.map(\.port) == [9001, 9000, 1234])
    }

    @Test func argvHintBeatsPreferredPorts() {
        let ports = PortScanner.orderedPorts([v4(9000), v4(9001)], hints: ["minio", "server", "--port", "9000"],
                                             preferred: Framework.minio.preferredPorts)
        #expect(ports.map(\.port) == [9000, 9001])
    }

    @Test func withoutPreferencesPortsAscend() {
        #expect(PortScanner.orderedPorts([v4(5174), v4(5173)], hints: []).map(\.port) == [5173, 5174])
    }

    /// Separate IPv4 and IPv6 wildcard sockets on the same port (AirPlay Receiver, nginx, Docker) collapse into one
    /// dual-stack `::` binding regardless of socket order, and `127.0.0.1` deterministically beats `::1`.
    @Test func orderedPortsPreservesDualStackWildcardsAndPrefersIPv4LoopbackDeterministically() {
        let mergedForward = PortScanner.orderedPorts([v4(5000, "0.0.0.0"), v6(5000, "::", acceptsIPv4: false)], hints: [])
        let mergedReverse = PortScanner.orderedPorts([v6(5000, "::", acceptsIPv4: false), v4(5000, "0.0.0.0")], hints: [])
        #expect(mergedForward == [PortBinding(port: 5000, address: "::", isIPv6: true, acceptsIPv4: true)])
        #expect(mergedReverse == [PortBinding(port: 5000, address: "::", isIPv6: true, acceptsIPv4: true)])

        let loopbackV6First = PortScanner.orderedPorts([v6(5173, "::1", acceptsIPv4: false), v4(5173, "127.0.0.1")], hints: [])
        let loopbackV4First = PortScanner.orderedPorts([v4(5173, "127.0.0.1"), v6(5173, "::1", acceptsIPv4: false)], hints: [])
        #expect(loopbackV6First == [v4(5173, "127.0.0.1")])
        #expect(loopbackV4First == [v4(5173, "127.0.0.1")])
    }

    /// A debugger port answers only WebSocket requests, so it is never the page to open.
    @Test func anInspectorPortIsNeverThePage() {
        let named = PortScanner.orderedPorts([v4(43183), v4(43184)], hints: ["node", "--inspect=127.0.0.1:43183", "server.js"])
        #expect(named.map(\.port) == [43184, 43183])
        let separate = PortScanner.orderedPorts([v4(4000), v4(4001)], hints: ["node", "--inspect-brk", "--inspect-port", "4000", "server.js"])
        #expect(separate.map(\.port) == [4001, 4000])
        // The last port named wins, as in Node.
        let moved = PortScanner.orderedPorts([v4(43183), v4(43184)], hints: ["node", "--inspect=127.0.0.1:43183", "--inspect-port=43184", "s.js"])
        #expect(moved.map(\.port) == [43183, 43184])
        // --debug-port is Node's alias for --inspect-port.
        let alias = PortScanner.orderedPorts([v4(43183), v4(43184)], hints: ["node", "--inspect=127.0.0.1:43183", "--debug-port=43184", "s.js"])
        #expect(alias.map(\.port) == [43183, 43184])
        let aliasSeparate = PortScanner.orderedPorts([v4(4000), v4(4001)], hints: ["node", "--inspect", "--debug-port", "4000", "s.js"])
        #expect(aliasSeparate.map(\.port) == [4001, 4000])
        // Flags after the script name are the app's own arguments, not Node's.
        let appArgs = PortScanner.orderedPorts([v4(43183), v4(43184), v4(43185)],
                                               hints: ["node", "--inspect=43184", "server.js", "--inspect-port=43183"])
        #expect(appArgs.map(\.port) == [43183, 43185, 43184])
        #expect(PortScanner.orderedPorts([v4(9229), v4(10000)], hints: ["node", "server.js", "--inspect"]).map(\.port) == [9229, 10000])
        // --no-inspect turns the debugger off until a later flag turns it back on.
        let off = PortScanner.orderedPorts([v4(43183), v4(43184)], hints: ["node", "--inspect=127.0.0.1:43183", "--no-inspect", "server.js"])
        #expect(off.map(\.port) == [43183, 43184])
        let backOn = PortScanner.orderedPorts([v4(43183), v4(43184)],
                                              hints: ["node", "--inspect=127.0.0.1:43183", "--no-inspect", "--inspect-wait", "server.js"])
        #expect(backOn.map(\.port) == [43184, 43183])
        // An inline script (-e, -p) is an option's value, not the script name, so later options still count.
        let inline = PortScanner.orderedPorts([v4(43184), v4(43185)],
                                              hints: ["node", "--inspect=127.0.0.1:43184", "-e", "serve()", "--inspect-port=43185"])
        #expect(inline.map(\.port) == [43184, 43185])
        #expect(PortScanner.orderedPorts([v4(9229), v4(9300)], hints: ["node", "--env-file", ".env", "--inspect", "server.js"])
            .map(\.port) == [9300, 9229])
        #expect(PortScanner.orderedPorts([v4(9229), v4(9300)], hints: ["node", "-r", "dotenv/config", "--inspect", "server.js"])
            .map(\.port) == [9300, 9229])
        #expect(PortScanner.orderedPorts([v4(9229), v4(9300)], hints: ["/opt/homebrew/bin/deno", "run", "--inspect", "main.ts"])
            .map(\.port) == [9300, 9229])
        // --inspect-port alone only sets the port for a debugger that is not running, so the app may use it.
        let unused = PortScanner.orderedPorts([v4(43183), v4(43184)], hints: ["node", "--inspect-port=43183", "server.js"])
        #expect(unused.map(\.port) == [43183, 43184])
        // workerd under `wrangler dev` holds its inspector on 9229, below a higher app port.
        #expect(PortScanner.orderedPorts([v4(9229), v4(43185)], hints: ["workerd", "serve", "--inspector-addr=localhost:9229"])
            .map(\.port) == [43185, 9229])
        #expect(PortScanner.orderedPorts([v4(9229), v4(9300)], hints: ["node", "--inspect", "server.js"]).map(\.port) == [9300, 9229])
        // An app that serves on 9229 with no debugger in argv keeps it as its page.
        #expect(PortScanner.orderedPorts([v4(9229), v4(10000)], hints: ["node", "server.js"]).map(\.port) == [9229, 10000])
        // A debugger the argv names as the app port still comes first.
        #expect(PortScanner.orderedPorts([v4(9229), v4(43185)], hints: ["x", "--port", "9229"]).map(\.port) == [9229, 43185])
    }

    @Test func frameworksDeclareTheirWebUIs() {
        #expect(Framework.mailpit.preferredPorts == [8025])
        #expect(Framework.minio.preferredPorts == [9001, 9000])
        #expect(Framework.ngrok.preferredPorts == [4040])
        #expect(Framework.firebase.preferredPorts == [4000])
        #expect(Framework.qdrant.preferredPorts == [6333])
        #expect(Framework.clickhouse.preferredPorts == [8123])
        #expect(Framework.surreal.preferredPorts == [8000])
        #expect(Framework.localstack.preferredPorts == [4566])
        #expect(Framework.rabbitmq.preferredPorts == [15672])
        #expect(Framework.temporal.preferredPorts == [8233])
        #expect(Framework.vite.preferredPorts.isEmpty)
    }
}

@Suite("Port URLs")
struct PortURLTests {
    @Test func everyPortGetsItsOwnURL() {
        let s = server(.mailpit, [v4(8025, "0.0.0.0"), v4(1025)])
        #expect(s.localURL(for: 8025)?.absoluteString == "http://localhost:8025")
        #expect(s.localURL(for: 1025)?.absoluteString == "http://localhost:1025")
    }

    @Test func explicitLoopbackNamesTheAddressFamily() {
        let s = server(.vite, [v4(3000), v6(3001), v6(3002, "::", acceptsIPv4: false), v6(3003, "::", acceptsIPv4: true), v4(3004, "0.0.0.0")])
        #expect(s.localURL(for: 3000, explicitLoopback: true)?.absoluteString == "http://127.0.0.1:3000")
        #expect(s.localURL(for: 3001, explicitLoopback: true)?.absoluteString == "http://[::1]:3001")
        #expect(s.localURL(for: 3002, explicitLoopback: true)?.absoluteString == "http://[::1]:3002")
        #expect(s.localURL(for: 3003, explicitLoopback: true)?.absoluteString == "http://127.0.0.1:3003")
        #expect(s.localURL(for: 3004, explicitLoopback: true)?.absoluteString == "http://127.0.0.1:3004")
        #expect(s.localURL(for: 3001)?.absoluteString == "http://localhost:3001")
        #expect(s.host(for: v4(8080, "192.168.1.5"), explicitLoopback: true) == "192.168.1.5")
        #expect(s.host(for: v6(8080, "fe80::1%en0")) == "[fe80::1%25en0]")
    }

    /// A dual-stack `::` listener sharing a port with a `127.0.0.1` listener (e.g. Node beside Flask) is only reached
    /// on `[::1]`, because macOS delivers `127.0.0.1` to the more specific IPv4 socket. Against a `::1` peer, `127.0.0.1`
    /// reaches the dual-stack listener instead.
    @Test func peerAwareHostRoutesDualStackWildcardToTheUncontestedFamily() {
        let dualBinding = v6(3000, "::", acceptsIPv4: true)
        let ipv4Binding = v4(3000, "127.0.0.1")
        let ipv6Binding = v6(3000, "::1", acceptsIPv4: false)
        let dual = Server(id: "dual", pid: 1, rootPid: 1, listenerPids: [1], startDate: Date(), ports: [dualBinding],
                          framework: .next, project: nil, processName: "node", executable: "/bin/node", command: "next dev",
                          directory: nil, launch: nil)
        let ipv4Peer = Server(id: "v4", pid: 2, rootPid: 2, listenerPids: [2], startDate: Date(), ports: [ipv4Binding],
                              framework: .python, project: nil, processName: "python3", executable: "/usr/bin/python3",
                              command: "python3 -m http.server 3000", directory: nil, launch: nil)
        let ipv6Peer = Server(id: "v6", pid: 3, rootPid: 3, listenerPids: [3], startDate: Date(), ports: [ipv6Binding],
                              framework: .vite, project: nil, processName: "vite", executable: "/bin/node", command: "vite",
                              directory: nil, launch: nil)

        #expect(dual.localURL(for: dualBinding, among: [dual])?.absoluteString == "http://localhost:3000")

        let withV4 = [dual, ipv4Peer]
        #expect(dual.host(for: dualBinding, among: withV4) == "[::1]")
        #expect(dual.localURL(for: dualBinding, among: withV4)?.absoluteString == "http://[::1]:3000")
        #expect(ipv4Peer.host(for: ipv4Binding, among: withV4) == "127.0.0.1")
        #expect(ipv4Peer.localURL(for: ipv4Binding, among: withV4)?.absoluteString == "http://127.0.0.1:3000")

        let withV6 = [dual, ipv6Peer]
        #expect(dual.host(for: dualBinding, among: withV6) == "127.0.0.1")
        #expect(dual.localURL(for: dualBinding, among: withV6)?.absoluteString == "http://127.0.0.1:3000")
        #expect(ipv6Peer.host(for: ipv6Binding, among: withV6) == "[::1]")
        #expect(ipv6Peer.localURL(for: ipv6Binding, among: withV6)?.absoluteString == "http://[::1]:3000")
    }

    @Test func secureURL() {
        #expect(server(.vite, [v4(5173)]).localURL(for: 5173, secure: true)?.absoluteString == "https://localhost:5173")
    }

    @Test func connectionStringPortsKeepTheirScheme() {
        let pg = server(.postgres, [v4(5432)])
        #expect(pg.localURL(for: 5432)?.absoluteString == "postgresql://localhost:5432")
        #expect(pg.localURL?.absoluteString == "postgresql://localhost:5432")
    }

    @Test func rabbitMQManagementUIIsHTTPAndAMQPKeepsItsScheme() {
        let ports = PortScanner.orderedPorts([v4(5672), v4(15672)], hints: [], preferred: Framework.rabbitmq.preferredPorts)
        let s = server(.rabbitmq, ports)
        #expect(s.primaryPort == 15672)
        #expect(s.localURL?.absoluteString == "http://localhost:15672")
        #expect(s.localURL(for: 5672)?.absoluteString == "amqp://localhost:5672")
    }

    @Test func noURLForPlainListeners() {
        #expect(server(.stripe, [v4(1234)]).localURL(for: 1234) == nil)
        #expect(server(.tool, [v4(1234)]).localURL == nil)
    }

    @Test func browserAndDirectoryChecks() {
        #expect(server(.vite, [v4(5173)]).canOpenInBrowser)
        #expect(server(.mailpit, [v4(8025)]).canOpenInBrowser)
        #expect(!server(.postgres, [v4(5432)]).canOpenInBrowser)
        #expect(!server(.app, [v4(5000)]).canOpenInBrowser)
        #expect(server(.vite, [v4(5173)]).directoryExists)
        #expect(server(.vite, [v4(5173)], directory: NSTemporaryDirectory()).directoryExists)
        #expect(!server(.vite, [v4(5173)], directory: "/nonexistent/\(UUID().uuidString)").directoryExists)
    }

    @Test func newFieldsDefaultToNil() {
        let s = server(.vite, [v4(5173)])
        #expect(s.launcher == nil)
        #expect(s.containerName == nil)
    }
}
