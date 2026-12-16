//
//  SdkNetworkingEventDispatcher.swift
//  JivoSDK
//
//  Created by Anton Karpushko on 16.02.2021.
//

import Foundation

protocol ISdkNetworkingEventDispatcherFactory {
    func build() -> INetworkingEventDispatcher
}

struct SdkNetworkingEventDispatcherFactory: ISdkNetworkingEventDispatcherFactory {
    let outputThread: JVIDispatchThread
    let parsingQueue: DispatchQueue
    let slicer: NetworkingSlicer
    let sessionContext: ISdkSessionContext
    
    func build() -> INetworkingEventDispatcher {
        let networkEventDispatcher = NetworkingEventDispatcher(
            outputThread: outputThread,
            parsingQueue: parsingQueue,
            slicer: slicer,
            acceptsSocketEvent: { [sessionContext] connectionTurn in
                if let connectionTurn = connectionTurn, sessionContext.ownsConnectionTurn(connectionTurn) {
                    return true
                }
                else {
                    journal(layer: .logic) {
                        "Socket event dropped: connection origin is no longer current; connectionTurn=\(connectionTurn?.uuidString ?? "missing")."
                    }
                    
                    return false
                }
            },
            didDeliverSocketClose: { [sessionContext] connectionTurn in
                if let connectionTurn = connectionTurn, sessionContext.ownsConnectionTurn(connectionTurn) {
                    sessionContext.invalidateConnection()
                }
            },
            acceptsRestEvent: { [sessionContext] context in
                guard let request = context?.object as? SdkSessionConnectionContext else {
                    return true
                }
                
                return (
                    request.userContextTurn == sessionContext.userContextTurn
                    && request.requestID == sessionContext.configRequestID
                )
            }
        )
        
        return networkEventDispatcher
    }
}

fileprivate extension ISdkSessionContext {
    func ownsConnectionTurn(_ connectionTurn: UUID) -> Bool {
        return (currentConnection?.connectionTurn == connectionTurn)
    } 
}
