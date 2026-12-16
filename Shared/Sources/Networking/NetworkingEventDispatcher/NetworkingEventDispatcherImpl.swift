//
//  NetworkingEventDispatcher.swift
//  JivoMobile
//
//  Created by Stan Potemkin on 15.09.2020.
//  Copyright © 2020 JivoSite. All rights reserved.
//

import Foundation
import JMCodingKit

final class NetworkingEventDispatcher: INetworkingEventDispatcher {
    private struct Item {
        weak var decoder: INetworkingEventDecoder?
        weak var handler: INetworkingEventHandler?
    }
    
    private let outputThread: JVIDispatchThread
    private let slicer: INetworkingSlicer?
    private let acceptsSocketEvent: ((UUID?) -> Bool)?
    private let didDeliverSocketClose: ((UUID?) -> Void)?
    private let acceptsRestEvent: ((ProtoEventContext?) -> Bool)?
    
    private let parsingQueue: DispatchQueue
    private var items = [Item]()
    
    init(
        outputThread: JVIDispatchThread,
        parsingQueue: DispatchQueue,
        slicer: INetworkingSlicer?,
        acceptsSocketEvent: ((UUID?) -> Bool)? = nil,
        didDeliverSocketClose: ((UUID?) -> Void)? = nil,
        acceptsRestEvent: ((ProtoEventContext?) -> Bool)? = nil
    ) {
        self.outputThread = outputThread
        self.parsingQueue = parsingQueue
        self.slicer = slicer
        self.acceptsSocketEvent = acceptsSocketEvent
        self.didDeliverSocketClose = didDeliverSocketClose
        self.acceptsRestEvent = acceptsRestEvent
        
        slicer?.signal.attachObserver { [weak self] events in
            self?.handleSlicedEvents(events)
        }
    }
    
    func attach(to signal: JVBroadcastTool<NetworkingEvent>) {
        let queue = parsingQueue
        signal.attachObserver { [unowned self] event in
            queue.async {
                self.handleNetworkEvent(event)
            }
        }
    }
    
    func register(decoder: INetworkingEventDecoder?, handler: INetworkingEventHandler) {
        let item = Item(decoder: decoder, handler: handler)
        items.append(item)
    }
    
    func unregister(handler: INetworkingEventHandler) {
        items.removeAll(where: { handler === $0.handler })
    }
    
    private func handleSlicedEvents(_ events: [NetworkingEventBundle]) {
        guard !events.isEmpty
        else {
            return
        }
        
        let handlers = items.compactMap(\.handler)
        if let acceptsSocketEvent = acceptsSocketEvent {
            // The SDK slicer emits on outputThread, including a synchronous terminal flush.
            for handler in handlers {
                guard events.allSatisfy({ acceptsSocketEvent($0.context?.connectionTurn) }) else { return }
                handler.handleProtoEvent(transaction: events)
            }
        }
        else {
            outputThread.async {
                handlers.forEach { $0.handleProtoEvent(transaction: events) }
            }
        }
    }
    
    private func handleNetworkEvent(_ event: NetworkingEvent) {
        if acceptsSocketEvent != nil, case .socket = event.subject {
            handleCorrelatedSocketEvent(event)
            return
        }
        
        switch event.subject {
        case .socket(.payload(.atom)):
            for decoder in items.compactMap(\.decoder) {
                guard let bundle = decoder.decodeToBundle(event: event.subject)
                else {
                    continue
                }
                
                let contextualBundle = NetworkingEventBundle(payload: bundle, context: event.context)
                slicer?.take(contextualBundle)
            }
        default:
            decodeAndHandle(networkEvent: event)
        }
    }

    private func handleCorrelatedSocketEvent(_ event: NetworkingEvent) {
        let decoders = items.compactMap(\.decoder)
        let handlers = items.compactMap(\.handler)
        let connectionTurn = event.context?.connectionTurn

        switch event.subject {
        case .socket(.payload(.atom)):
            let bundles = decoders
                .compactMap { $0.decodeToBundle(event: event.subject) }
                .map { NetworkingEventBundle(payload: $0, context: event.context) }
            
            outputThread.async { [weak self] in
                guard let self = self, self.acceptsSocketEvent?(connectionTurn) == true else { return }
                // Reject stale parser results before they can change the accumulator origin.
                bundles.forEach { self.slicer?.take($0) }
            }
        default:
            let subject = decoders.lazy
                .compactMap { $0.decodeToSubject(event: event.subject) }
                .first
            
            outputThread.async { [weak self] in
                guard let self = self, self.acceptsSocketEvent?(connectionTurn) == true else {
                    return
                }
                
                let isClose: Bool
                if case .socket(.close) = event.subject {
                    isClose = true
                }
                else {
                    isClose = false
                }
                
                if isClose {
                    // All preceding parser results have reached this serial output thread.
                    self.slicer?.flush()
                }
                
                if let subject = subject {
                    for handler in handlers {
                        guard self.acceptsSocketEvent?(connectionTurn) == true else { return }
                        handler.handleProtoEvent(subject: subject, context: event.context)
                    }
                }
                
                if isClose {
                    self.didDeliverSocketClose?(connectionTurn)
                }
            }
        }
    }

    private func decodeAndHandle(networkEvent: NetworkingEvent) {
        let subject: IProtoEventSubject?
        if case .rest(.failure(let kindID, _, let failure)) = networkEvent.subject {
            subject = ProtoRestFailure(kindID: kindID, failure: failure)
        }
        else {
            subject = items.compactMap(\.decoder)
                .lazy
                .compactMap { $0.decodeToSubject(event: networkEvent.subject) }
                .first
        }
        
        guard let subject = subject else {
            return
        }

        let handlers = items.compactMap(\.handler)
        outputThread.async { [self] in
            // Check once before fan-out: a handler may finish the accepted operation.
            if case .rest = networkEvent.subject,
               acceptsRestEvent?(networkEvent.context) == false {
                return
            }
            
            for handler in handlers {
                handler.handleProtoEvent(subject: subject, context: networkEvent.context)
            }
        }
    }
}
