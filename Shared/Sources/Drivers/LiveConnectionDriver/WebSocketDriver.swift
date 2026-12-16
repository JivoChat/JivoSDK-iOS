//
//  WebSocketDriver.swift
//  App
//
//  Created by Anton Karpushko on 16.09.2021.
//  Copyright © 2021 JivoSite. All rights reserved.
//

import Foundation
import JMCodingKit
import JFWebSocket

class WebSocketDriver: ILiveConnectionDriver {
    var openHandler: ((JournalChild?, UUID?) -> Void)?
    var messageHandler: ((JournalChild?, UUID?, Any) -> Void)?
    var closeHandler: ((JournalChild?, UUID?, Int, String, Error?) -> Void)?
    
    var isConnecting: Bool {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        return webSocket?.readyState == .connecting
    }
    var isConnected: Bool {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        return webSocket?.readyState == .open
    }
    
    private let pingTimeInterval: TimeInterval
    private let pongTimeInterval: TimeInterval
    private let pingCharacter: Character
    private let pongCharacter: Character
    private let signToRemove: String?
    private let signToAppend: String?
    private let jsonPrivacyTool: JVJsonPrivacyTool
    
    private var rpcID = 0
    
    private var isOutgoingPackagesCaching = false
    private var isIncomingPackagesCaching: Bool {
        return incomingPackagesAccumulator != nil
    }
    
    private let jsonCoder = JsonCoder()
    private let websocketQueue: DispatchQueue
    private var webSocket: WebSocketVerbose?
    private let socketLock = NSRecursiveLock()
    private var outgoingPackagesAccumulator: AccumulatorTool<(JsonElement?, Data)>
    private var incomingPackagesAccumulator: TimedAccumulatorTool<String>?
    private weak var pingTimer: Timer?
    private weak var pongTimer: Timer?
    
    init(
        namespace: String,
        outgoingPackagesAccumulator: AccumulatorTool<(JsonElement?, Data)>,
        incomingPackagesAccumulator: TimedAccumulatorTool<String>? = nil,
        pingTimeInterval: TimeInterval,
        pongTimeInterval: TimeInterval,
        pingCharacter: Character,
        pongCharacter: Character,
        signToRemove: String? = nil,
        signToAppend: String? = nil,
        jsonPrivacyTool: JVJsonPrivacyTool
    ) {
        self.outgoingPackagesAccumulator = outgoingPackagesAccumulator
        self.incomingPackagesAccumulator = incomingPackagesAccumulator
        self.pingTimeInterval = pingTimeInterval
        self.pongTimeInterval = pongTimeInterval
        self.pingCharacter = pingCharacter
        self.pongCharacter = pongCharacter
        self.signToAppend = signToAppend
        self.signToRemove = signToRemove
        self.jsonPrivacyTool = jsonPrivacyTool
        
        websocketQueue = DispatchQueue(label: "\(namespace).networking.websocket-\(UUID().jv_shortString).queue")
    }
    
    deinit {
        invalidateTimers()
    }
    
    func pause() {
        websocketQueue.suspend()
    }
    
    func resume() {
        websocketQueue.resume()
    }
    
    func isCachingEnabled() -> Bool {
        return isOutgoingPackagesCaching
    }
    
    func startCaching() {
        isOutgoingPackagesCaching = true
    }
    
    func stopCaching(flush: Bool) {
        isOutgoingPackagesCaching = false
        
        if flush {
            let outgoingPackages = outgoingPackagesAccumulator.release()
            outgoingPackages.forEach { json, data in
                if let json = json {
                    webSocket?.chain?.journal(layer: .api, .full) { [p = jsonPrivacyTool] in "WebSocket: flush body=\(p.filter(json: json))"}
                }
                
                webSocket?.send(data)
            }
        }
    }
    
    func open(url: URL, withHeaders headers: [String: String], connectionTurn: UUID?) {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        disconnect()
        setupWebSocket(url: url, connectionTurn: connectionTurn)
        
        var urlRequest = URLRequest(url: url)
        headers.forEach { pair in
            urlRequest.setValue(pair.value, forHTTPHeaderField: pair.key)
        }
        
        webSocket?.open(request: urlRequest)
    }
    
    func send(json: JsonElement, supportsCaching: Bool) {
        guard let data = jsonCoder.encodeToBinary(json, encoding: .utf8) else { return }
        
        if isOutgoingPackagesCaching, supportsCaching {
            outgoingPackagesAccumulator.accumulate((json, data))
        }
        else {
            webSocket?.chain?.journal(layer: .api) { [p = jsonPrivacyTool] in "WebSocket: send body=\(p.filter(json: json))"}
            webSocket?.send(data)
            schedulePingTimer()
        }
    }
    
    func send(command: String, body: JsonElement, supportsCaching: Bool) {
        let payload = body.merged(with: ["name": command])
        guard
            let data = jsonCoder.encodeToBinary(payload, encoding: .utf8)
            else { return }
        
        if isOutgoingPackagesCaching, supportsCaching {
            outgoingPackagesAccumulator.accumulate((payload, data))
        }
        else {
            webSocket?.chain?.journal(layer: .api) { [p = jsonPrivacyTool] in "WebSocket: send body=\(p.filter(json: payload))"}
            webSocket?.send(data)
            schedulePingTimer()
        }
    }
    
    func call(method: String, params: JsonElement, supportsCaching: Bool) -> Int {
        rpcID += 1
        
        let payload = JsonElement(
            [
                "id": "\(rpcID)",
                "method": method,
                "params": params.dictObject
            ] as [String: Any]
        )
        
        guard
            let data = jsonCoder.encodeToBinary(payload, encoding: .utf8)
            else { return rpcID }
        
        if isOutgoingPackagesCaching, supportsCaching {
            outgoingPackagesAccumulator.accumulate((payload, data))
        }
        else {
            webSocket?.chain?.journal(layer: .api) { [p = jsonPrivacyTool] in "WebSocket: send body=\(p.filter(json: payload))"}
            webSocket?.send(data)
            schedulePingTimer()
        }
        
        return rpcID
    }
    
    func send(plain: String, supportsCaching: Bool) {
        guard let data = plain.data(using: .utf8) else { return }
        
        if isOutgoingPackagesCaching, supportsCaching {
            outgoingPackagesAccumulator.accumulate((nil, data))
        }
        else {
            webSocket?.send(data)
            schedulePingTimer()
        }
    }
    
    func close() {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        webSocket?.close()
        invalidateTimers()
    }
    
    func disconnect() {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        guard let socket = webSocket else {
            return
        }
        
        tearDown(socket)
        closeHandler?(socket.chain, socket.connectionTurn, 0, String(), nil)
    }

    private func tearDown(_ socket: WebSocketVerbose) {
        // Detach before closing: a queued callback must not tear down a replacement socket.
        webSocket = nil
        
        socket.event.open = { }
        socket.event.message = { _ in }
        socket.event.pong = { _ in }
        socket.event.end = { _, _, _, _ in }
        socket.close()
        invalidateTimers()
        
        incomingPackagesAccumulator?.removeAllAccumulatedItems()
        incomingPackagesAccumulator?.stop()
    }
    
    private func schedulePingTimer() {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        pingTimer?.invalidate()
        pingTimer = {
            let timer = Timer(timeInterval: pingTimeInterval, repeats: true) { [weak self] timer in
                self?.websocketQueue.async {
                    self?.pingTimerFired(timer)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }()
    }
    
    private func schedulePongTimer() {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        pongTimer?.invalidate()
        pongTimer = {
            let timer = Timer(timeInterval: pongTimeInterval, repeats: false) { [weak self] timer in
                self?.websocketQueue.async {
                    self?.pongTimerFired(timer)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }()
    }
    
    private func invalidateTimers() {
        pingTimer?.invalidate()
        pongTimer?.invalidate()
        pingTimer = nil
        pongTimer = nil
    }
    
    private func pingTimerFired(_ timer: Timer) {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        guard timer === pingTimer, isConnected else {
            return
        }
        
        webSocket?.send(String(pingCharacter).utf8)
    }
    
    private func pongTimerFired(_ timer: Timer) {
        socketLock.lock()
        defer {
            socketLock.unlock()
        }
        
        guard timer === pongTimer else {
            return
        }
        
        webSocket?.chain?.journal(layer: .network, .full) {"WebSocket: disconnect as no Pong arrived"}
        disconnect()
    }
    
    private func setupWebSocket(url: URL, connectionTurn: UUID?) {
        let chain = journal(layer: .api) {"WebSocket: setup for\n\(url.absoluteString)"}
        
        let socket = WebSocketVerbose()
        socket.chain = chain
        socket.connectionTurn = connectionTurn
        socket.eventQueue = websocketQueue
        webSocket = socket

        socket.event.open = { [weak self, weak socket] in
            guard let self = self else {
                return
            }
            
            self.socketLock.lock()
            defer {
                self.socketLock.unlock()
            }
            
            guard let socket = socket, self.webSocket === socket else {
                return
            }
            
            self.webSocketOpened(chain: chain, connectionTurn: connectionTurn)
        }

        socket.event.message = { [weak self, weak socket] message in
            guard let self = self else {
                return
            }
            
            self.socketLock.lock()
            defer {
                self.socketLock.unlock()
            }
            
            guard let socket = socket, self.webSocket === socket else {
                return
            }
            
            self.webSocketReceived(chain: chain, connectionTurn: connectionTurn, message: message)
        }

        socket.event.pong = { [weak self, weak socket] pong in
            guard let self = self else {
                return
            }
            
            self.socketLock.lock()
            defer {
                self.socketLock.unlock()
            }
            
            guard let socket = socket, self.webSocket === socket else {
                return
            }
            
            self.webSocketReceived(pong: pong)
        }

        socket.event.end = { [weak self, weak socket] code, reason, _, error in
            guard let self = self else {
                return
            }
            
            self.socketLock.lock()
            defer {
                self.socketLock.unlock()
            }
            
            guard let socket = socket, self.webSocket === socket else {
                return
            }
            
            self.tearDown(socket)
            self.closeHandler?(chain, connectionTurn, code, reason, error)
        }
    }
    
    private func webSocketOpened(chain: JournalChild, connectionTurn: UUID?) {
        incomingPackagesAccumulator?.releaseBlock = { [weak self] messages in
            self?.incomingPackagesAccumulatorReleased(chain: chain, connectionTurn: connectionTurn, withItems: messages)
        }
        
        incomingPackagesAccumulator?.removeAllAccumulatedItems()
        
        schedulePingTimer()
        schedulePongTimer()
        
        openHandler?(chain, connectionTurn)
    }
    
    private func webSocketReceived(chain: JournalChild, connectionTurn: UUID?, message: Any) {
        func _validateEnding(_ body: String) -> String {
            var mutatingBody = signToRemove.flatMap {
                return body.hasSuffix($0) ? String(body.dropLast($0.count)) : body
            } ?? body
            
            mutatingBody = signToAppend.flatMap {
                return !(mutatingBody.hasSuffix($0)) ? mutatingBody + $0 : mutatingBody
            } ?? mutatingBody
            
            return mutatingBody
        }
        
        schedulePongTimer()
        
        guard let message = message as? String else { return }
        
        if isIncomingPackagesCaching {
            incomingPackagesAccumulator?.accumulate(_validateEnding(message))
        } else {
            messageHandler?(chain, connectionTurn, _validateEnding(message))
        }
    }
    
    private func webSocketReceived(pong: Any) {
        schedulePongTimer()
    }
    
    private func incomingPackagesAccumulatorReleased(chain: JournalChild, connectionTurn: UUID?, withItems packages: [String]) {
        let accumulatedString = packages.joined()
        messageHandler?(chain, connectionTurn, accumulatedString)
    }
}
