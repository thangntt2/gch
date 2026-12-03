import Foundation
import GchCore
@preconcurrency import Network

/// Tiny HTTP/1.1 server for the push API. One request per connection.
final class PushServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let handler: Handler
    private let address: String
    private let queue = DispatchQueue(label: "gch.push-server")

    init(host: String, port: UInt16, handler: @escaping Handler) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw GchError("invalid port \(port)") }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        listener = try NWListener(using: parameters)
        self.handler = handler
        address = "\(host):\(port)"
    }

    func start(onStatus: @escaping @Sendable (ServerStatus) -> Void) {
        let address = address
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: onStatus(.listening(address))
            case .failed(let error): onStatus(.failed("\(address): \(error.localizedDescription)"))
            case .waiting(let error): onStatus(.failed("\(address): \(error.localizedDescription)"))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        // Drop connections that never send a full request.
        queue.asyncAfter(deadline: .now() + 10) { [weak connection] in connection?.cancel() }
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            do {
                if let request = try HTTPParser.parse(buffer) {
                    let handler = self.handler
                    Task {
                        let response = await handler(request)
                        self.send(response, on: connection)
                    }
                    return
                }
            } catch {
                return self.send(.error(400, error.localizedDescription), on: connection)
            }
            if isComplete || error != nil { return connection.cancel() }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.serialized(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
