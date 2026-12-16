//
//  SdkSessionContext.swift
//  SDK
//
//  Created by Stan Potemkin on 26.02.2023.
//

import Foundation
import JWTDecode

protocol ISdkSessionContext: AnyObject {
    var eventSignal: JVBroadcastTool<SdkSessionContextEvent> { get }
    var networkingState: ReachabilityMode { get set }
    var connectionAllowance: SdkSessionConnectionAllowance { get set }
    var connectionState: SdkSessionConnectionState { get set }
    var authorizationState: SessionAuthorizationState { get set }
    var authorizationStateSignal: JVBroadcastUniqueTool<SessionAuthorizationState> { get }
    var accountConfig: SdkClientAccountConfig? { get set }
    var endpointConfig: SdkSessionEndpointConfig? { get set }
    var rateConfig: JMTimelineRateConfig? { get set }
    var recentStartupMode: SdkSessionManagerStartupMode { get set }
    var recentStartupModeSignal: JVBroadcastUniqueTool<SdkSessionManagerStartupMode> { get }
    var numberOfResumes: Int { get set }
    var userIdentity: SdkSessionUserIdentity? { get }
    var localChatId: Int? { get }
    var authorizingPath: String? { get set }
    
    var acceptedConfiguration: SdkSessionJWTPolicy.Configuration? { get }
    func acceptConfiguration(_ configuration: SdkSessionJWTPolicy.Configuration, changingUserContext: Bool)
    
    var credentialsTurn: UUID? { get }
    var userContextTurn: UUID? { get }
    var rejectedCredentialsTurn: UUID? { get set }
    var configRequestID: UUID? { get set }
    
    var currentConnection: SdkSessionConnectionSnapshot? { get }
    func beginConnection(strategy: SdkSessionConnectionStrategy) -> SdkSessionConnectionSnapshot?
    func invalidateConnection()
    func invalidateUserContext()
    
    @discardableResult
    func raise(connectionState: SdkSessionConnectionState) -> Bool
    func reached(connectionState: SdkSessionConnectionState) -> Bool

    func reset()
}

extension PreferencesToken {
    static let accountConfig = PreferencesToken(key: "accountConfig", hint: SdkClientAccountConfig.self)
    static let endpointConfig = PreferencesToken(key: "endpointConfig", hint: SdkSessionEndpointConfig.self)
    static let rateConfig = PreferencesToken(key: "rateConfig", hint: JMTimelineRateConfig.self)
}

enum SdkSessionContextEvent {
    case networkingStateChanged(ReachabilityMode)
    case connectionStateChanged(SdkSessionConnectionState)
    case accountConfigChanged(SdkClientAccountConfig?)
    case userIdentityChanged(SdkSessionUserIdentity?)
    case authorizingPathChanged(String?)
}

enum SdkSessionConnectionAllowance {
    case allowed
    case disallowed
}

enum SdkSessionConnectionState: Int {
    case disconnected
    case searching
    case identifying
    case connecting
    case connected
}

enum SdkSessionConnectionStrategy {
    case login
    case resume
}

struct SdkSessionConnectionSnapshot {
    let credentialsTurn: UUID
    let connectionTurn: UUID
    let strategy: SdkSessionConnectionStrategy
}

struct SdkSessionEndpointConfig: Codable {
    let chatserverHost: String
    let chatserverPort: Int
    let apiHost: String
    let filesHost: String
}

final class SdkSessionContext: ISdkSessionContext {
    let eventSignal = JVBroadcastTool<SdkSessionContextEvent>()
    
    private let accountConfigAccessor: IPreferencesAccessor
    private let endpointConfigAccessor: IPreferencesAccessor
    private let rateConfigAccessor: IPreferencesAccessor
    
    init(accountConfigAccessor: IPreferencesAccessor, endpointConfigAccessor: IPreferencesAccessor, rateConfigAccessor: IPreferencesAccessor) {
        self.accountConfigAccessor = accountConfigAccessor
        self.endpointConfigAccessor = endpointConfigAccessor
        self.rateConfigAccessor = rateConfigAccessor
         
        accountConfig = accountConfigAccessor.accountConfig
        endpointConfig = endpointConfigAccessor.endpointConfig
        rateConfig = rateConfigAccessor.rateConfig
    }
    
    var networkingState = ReachabilityMode.none {
        didSet {
            eventSignal.broadcast(.networkingStateChanged(networkingState))
//            print("[DEBUG] SdkSessionContext.connectionState = \(connectionState)")
        }
    }

    var connectionAllowance = SdkSessionConnectionAllowance.disallowed {
        didSet {
            eventSignal.broadcast(.connectionStateChanged(connectionState))
//            print("[DEBUG] SdkSessionContext.connectionState = \(connectionState)")
        }
    }

    var connectionState = SdkSessionConnectionState.disconnected {
        didSet {
            eventSignal.broadcast(.connectionStateChanged(connectionState))
//            print("[DEBUG] SdkSessionContext.connectionState = \(connectionState)")
        }
    }

    let authorizationStateSignal = JVBroadcastUniqueTool<SessionAuthorizationState>()
    var authorizationState = SessionAuthorizationState.unknown {
        didSet {
            authorizationStateSignal.broadcast(authorizationState, async: .main)
        }
    }

    var accountConfig: SdkClientAccountConfig? {
        didSet {
            accountConfigAccessor.accountConfig = accountConfig
            eventSignal.broadcast(.accountConfigChanged(accountConfig))
        }
    }
    
    var endpointConfig: SdkSessionEndpointConfig? {
        didSet {
            endpointConfigAccessor.endpointConfig = endpointConfig
        }
    }
    
    var rateConfig: JMTimelineRateConfig? {
        didSet {
            rateConfigAccessor.rateConfig = rateConfig
        }
    }
    
    let recentStartupModeSignal = JVBroadcastUniqueTool<SdkSessionManagerStartupMode>()
    var recentStartupMode = SdkSessionManagerStartupMode.fresh {
        didSet {
            recentStartupModeSignal.broadcast(recentStartupMode, async: .main)
        }
    }
    
    var numberOfResumes = 0
    
    private(set) var userIdentity: SdkSessionUserIdentity?
    
    private(set) var localChatId: Int?
    
    var authorizingPath: String? {
        didSet {
            eventSignal.broadcast(.authorizingPathChanged(authorizingPath))
        }
    }
    
    private(set) var acceptedConfiguration: SdkSessionJWTPolicy.Configuration?
    func acceptConfiguration(_ configuration: SdkSessionJWTPolicy.Configuration, changingUserContext: Bool) {
        if changingUserContext {
            invalidateUserContext()
            userContextTurn = UUID()
        }
        
        let identity = SdkSessionUserIdentity(
            input: configuration.token
        )
        
        acceptedConfiguration = configuration
        userIdentity = identity
        localChatId = max(1, CRC32.encrypt(identity.id ?? identity.token))
        
        credentialsTurn = UUID()
        rejectedCredentialsTurn = nil

        if changingUserContext {
            eventSignal.broadcast(.userIdentityChanged(identity))
        }
    }
    
    private(set) var credentialsTurn: UUID?
    private(set) var userContextTurn: UUID?
    var rejectedCredentialsTurn: UUID?
    var configRequestID: UUID?

    private(set) var currentConnection: SdkSessionConnectionSnapshot?
    func beginConnection(strategy: SdkSessionConnectionStrategy) -> SdkSessionConnectionSnapshot? {
        guard let credentialsTurn = credentialsTurn else {
            return nil
        }
        
        let snapshot = SdkSessionConnectionSnapshot(
            credentialsTurn: credentialsTurn,
            connectionTurn: UUID(),
            strategy: strategy
        )
        
        currentConnection = snapshot
        
        return snapshot
    }

    func invalidateConnection() {
        currentConnection = nil
    }

    func invalidateUserContext() {
        invalidateConnection()
        userContextTurn = nil
        configRequestID = nil
    }

    @discardableResult
    func raise(connectionState value: SdkSessionConnectionState) -> Bool {
        if !reached(connectionState: value) {
            connectionState = value
            return true
        }
        else {
            return false
        }
    }
    
    func reached(connectionState value: SdkSessionConnectionState) -> Bool {
        if connectionState.rawValue >= value.rawValue {
            return true
        }
        else {
            return false
        }
    }
    
    func reset() {
        invalidateUserContext()
        authorizationState = .unknown
        accountConfig = nil
        endpointConfig = nil
        acceptedConfiguration = nil
        credentialsTurn = nil
        rejectedCredentialsTurn = nil
        userIdentity = nil
        localChatId = nil
        authorizingPath = nil
        numberOfResumes = 0
        eventSignal.broadcast(.userIdentityChanged(nil))
    }
}

extension IPreferencesAccessor {
    var accountConfig: SdkClientAccountConfig? {
        get {
            data.flatMap { try? JSONDecoder().decode(SdkClientAccountConfig.self, from: $0) }
        }
        set {
            data = try? JSONEncoder().encode(newValue)
        }
    }
    
    var endpointConfig: SdkSessionEndpointConfig? {
        get {
            data.flatMap { try? JSONDecoder().decode(SdkSessionEndpointConfig.self, from: $0) }
        }
        set {
            data = try? JSONEncoder().encode(newValue)
        }
    }
    
    var rateConfig: JMTimelineRateConfig? {
        get {
            data.flatMap { try? JSONDecoder().decode(JMTimelineRateConfig.self, from: $0) }
        }
        set {
            data = try? JSONEncoder().encode(newValue)
        }
    }
}
