//
//  SdkSessionManager.swift
//  JivoSDK
//
//  Created by Anton Karpushko on 14.09.2020.
//  Copyright © 2020 jivosite.mobile. All rights reserved.
//

import Foundation
import UIKit
import JWTDecode
import JMCodingKit
import Security

protocol ISdkSessionManager: ISdkManager {
    var delegate: JVSessionDelegate? { get set }
    func setPreferredServer(_ server: JVSessionServer)
    func setup(channelPath: String, userToken: String)
    func establishConnection()
    func restoreSessionConfiguration()
}

enum SdkSessionManagerStartupMode {
    case fresh
    case resume
    case reconnect
}

enum SdkSessionManagerStartUpBehavior {
    case newContext
    case previousContext
    case hasAnotherActiveContext
    case alreadyConnecting
}

enum SdkSessionManagerContactInfoAllowance {
    case anyField
    case allFields
}

struct SdkSessionUserIdentity: Equatable {
    let token: String
    let jwt: JWT?
    let payload: [String: AnyHashable]?
    let id: String?
    
    init(input: String) {
        jwt = try? decode(jwt: input)
        
        do {
            let info = try decode(jwt: input)
            token = input
            payload = info.body as? [String: AnyHashable]
            
            let idValue = info.body["id"]
            if idValue == nil {
                id = nil
            }
            else if let idValue = idValue as? String {
                id = idValue
            }
            else {
                assertionFailure("The client-specific 'id' key within JWT payload must have String value")
                id = nil
            }
        }
        catch {
            token = input
            payload = Dictionary()
            id = nil
        }
    }
    
    var isExpired: Bool {
        return jwt?.expired ?? false
    } 
    
    static func ==(lhs: Self, rhs: Self) -> Bool {
        if lhs.token == rhs.token {
            return true
        }
        else if lhs.payload == rhs.payload {
            return true
        }
        else {
            return false
        }
    }
}

extension PreferencesToken {
    static let contactInfoWasShownAt = Self.init(key: "contactInfoWasShownAt", hint: Date.self)
    static let contactInfoWasEverSent = Self.init(key: "contactInfoWasEverSent", hint: Bool.self)
}

extension KeychainToken {
    static let currentUserNamespace = Self.init(key: "currentUserNamespace", hint: String.self, accessing: .unlockedOnce)
}

struct SdkSessionConnectionContext {
    let requestID: UUID
    let userContextTurn: UUID
    let channelId: String
    let preferredStartupMode: SdkSessionManagerStartupMode
}
 
class SdkSessionManager: SdkManager, ISdkSessionManager {
    private enum StartUpState: Equatable {
        case notStarted
        case deferred(userContextTurn: UUID)
        case started(userContextTurn: UUID)
    }

    // Startup belongs to the current process/context, independently of config success.
    private var startUpState = StartUpState.notStarted
    private var preferredStartupMode = SdkSessionManagerStartupMode.fresh
    
    // At most one external recovery intent for the current user context.
    private var pendingConfigRequestTurn: UUID?
    // A new route must not reuse the old route's persisted resume path.
    private var needsRoutingPathInvalidation = false
    // Routing preference survives user-context changes; the latest request wins.
    private var pendingRoutingDomain: NetworkingDomain?
    
    private let jwtPolicy = SdkSessionJWTPolicy()
    private var isUpdatingPathWithoutPersistence = false
    private var applicationCanCommunicate = UIApplication.shared.applicationState.jv_canCommunicate
    
    // MARK: Constants
    
    private let HOST = 1443
    private let USER_TOKEN_JOIN_SEPARATOR = ":"
    
    // MARK: - Public properties
    
    weak var delegate: JVSessionDelegate?
    
    // MARK: - Private properties
    
    private let sessionContext: ISdkSessionContext
    private let clientContext: ISdkClientContext
    private let messagingContext: ISdkMessagingContext
    private let subStorage: ISdkSessionSubStorage

    private let networking: INetworking
    
    private let apnsService: ISdkApnsService
    private let preferencesDriver: IPreferencesDriver
    private let keychainDriver: IKeychainDriver
    private let reachabilityDriver: IReachabilityDriver
    
    private let uuidProvider: IUUIDProvider
    
    // MARK: - Init
    
    init(
        pipeline: SdkManagerPipeline,
        thread: JVIDispatchThread,
        proto: SdkSessionProto,
        sessionContext: ISdkSessionContext,
        clientContext: ISdkClientContext,
        messagingContext: ISdkMessagingContext,
        networking: INetworking,
        subStorage: ISdkSessionSubStorage,
        networkEventDispatcher: INetworkingEventDispatcher,
        apnsService: ISdkApnsService,
        preferencesDriver: IPreferencesDriver,
        keychainDriver: IKeychainDriver,
        reachabilityDriver: IReachabilityDriver,
        uuidProvider: IUUIDProvider
    ) {
        self.sessionContext = sessionContext
        self.clientContext = clientContext
        self.messagingContext = messagingContext
        self.networking = networking
        self.subStorage = subStorage
        
        self.apnsService = apnsService
        self.preferencesDriver = preferencesDriver
        self.keychainDriver = keychainDriver
        self.reachabilityDriver = reachabilityDriver
        
        self.uuidProvider = uuidProvider
    
        super.init(
            pipeline: pipeline,
            thread: thread,
            userContext: clientContext,
            proto: proto,
            networkEventDispatcher: networkEventDispatcher)
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationStateChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil)
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationStateChange),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil)
    }
    
    private var proto: ISdkSessionProto {
        return protoAny as! ISdkSessionProto
    }
    
    override func subscribe() {
        super.subscribe()
        
        sessionContext.eventSignal.attachObserver { [weak self] event in
            self?.handleSessionContextEvent(event)
        }
    }
    
    override func run() -> Bool {
        guard super.run()
        else {
            return false
        }
        
        // Other managers read the user scope in their run(), so this must happen first.
        if uuidProvider.isFirstRun {
            keychainDriver.userScope().clearAll()
        }
        
        reachabilityDriver.start()
        reachabilityDriver.addListener { [unowned self] mode in
            thread.async { [unowned self] in
                sessionContext.networkingState = mode

                switch mode {
                case .cell, .wifi:
                    journal(layer: .network) {"Network: \(mode.rawValue)"}
                    if Jivo.display.isOnscreen || needsConfigRecovery {
                        requestConfigRecovery()
                    }
                case .none:
                    journal {"Network: none"}
                }
            }
        }
        
        return true
    }
    
    // Must run synchronously after all managers have run, so every observer receives `.userIdentityChanged`.
    func restoreSessionConfiguration() {
        let scope = keychainDriver.userScope()
        
        guard let namespace = keychainDriver.retrieveAccessor(forToken: .currentUserNamespace).string,
              let channelId = scope.retrieveAccessor(forToken: .channelId).string,
              let token = scope.retrieveAccessor(forToken: .token).string
        else {
            // A legacy path without its credentials must never authorize a resume.
            _ = invalidateAuthorizingPath()
            return
        }

        let configuration = jwtPolicy.parse(widgetID: channelId, token: token)
        let identity = SdkSessionUserIdentity(input: configuration.token)
        
        guard configuration.token == token,
              constructPersonalNamespace(channelId: channelId, userIdentity: identity) == namespace
        else {
            _ = invalidateAuthorizingPath()
            journal(layer: .logic) { "Stored credentials are inconsistent; resume path discarded." }
            return
        }

        let siteId = scope.retrieveAccessor(forToken: .siteID).number ?? .zero
        let path = scope.retrieveAccessor(forToken: .connectionUrlPath).string
        let binding = scope.retrieveAccessor(forToken: .connectionAuthorizationHash).data

        clientContext.personalNamespace = namespace
        sessionContext.accountConfig = SdkClientAccountConfig(siteId: siteId, channelId: channelId)
        sessionContext.acceptConfiguration(configuration, changingUserContext: true)

        // Keep a verified path even when the stored JWT has expired. The common
        // connection gate still requires a non-expired latest accepted JWT.
        if let path = path, let binding = binding, binding == pathBinding(path, configuration: configuration) {
            setAuthorizingPathWithoutPersistence(path)
            preferredStartupMode = .resume
        }
        else {
            // Older SDKs did not record the path/credentials association. Keep the JWT,
            // but reconnect fresh instead of guessing which credentials produced the path.
            _ = invalidateAuthorizingPath()
            journal(layer: .logic) { "Stored resume path is absent or unverified; fresh credentials will be used." }
        }
    }

    private func setAuthorizingPathWithoutPersistence(_ path: String?) {
        isUpdatingPathWithoutPersistence = true
        defer {
            isUpdatingPathWithoutPersistence = false
        }
        
        sessionContext.authorizingPath = path
    }

    private func erasePersistedValue(_ token: KeychainToken, in scope: IKeychainDriver) -> Bool {
        scope.retrieveAccessor(forToken: token).erase()
        
        // KeychainSwift reports an absent item as a successful deletion on some versions
        // and errSecItemNotFound on others. Both leave the required empty state.
        if let failure = scope.lastOperationFailure {
            return failure == errSecItemNotFound
        }
        else {
            return true
        }
    }

    private func invalidateAuthorizingPath() -> Bool {
        setAuthorizingPathWithoutPersistence(nil)
        
        let scope = keychainDriver.userScope()
        
        guard erasePersistedValue(.connectionUrlPath, in: scope),
              erasePersistedValue(.connectionAuthorizationHash, in: scope)
        else {
            journal(layer: .logic) { "Failed to invalidate the stored resume path." }
            return false
        }
        
        journal(layer: .logic) { "Resume path invalidated in memory and storage." }
        return true
    }

    private func persistConfiguration(_ configuration: SdkSessionJWTPolicy.Configuration) -> Bool {
        let pathToRetain: String?
        if let previous = sessionContext.acceptedConfiguration, configuration.hasSameUserContext(as: previous),
           let path = sessionContext.authorizingPath, isStoredAuthorizingPath(path, configuration: previous) {
            pathToRetain = path
        }
        else {
            pathToRetain = nil
        }

        // Ordered writes, not a transaction. Retire the old binding before saving
        // credentials, then rebind only a verified path belonging to the same user.
        // A crash between writes may lose resume capability, but not mix users.
        guard invalidateAuthorizingPath() else {
            return false
        }
        
        let scope = keychainDriver.userScope()
        scope.retrieveAccessor(forToken: .channelId).string = configuration.widgetID
        
        guard scope.lastOperationFailure == nil else {
            journal(layer: .logic) { "Failed to persist the channel; configuration was not accepted." }
            return false
        }
        
        scope.retrieveAccessor(forToken: .token).string = configuration.token
        
        guard scope.lastOperationFailure == nil else {
            journal(layer: .logic) { "Failed to persist credentials; configuration was not accepted." }
            return false
        }

        if let path = pathToRetain {
            guard persistAuthorizingPath(path, configuration: configuration) else {
                return false
            }

            setAuthorizingPathWithoutPersistence(path)
        }
        
        return true
    }

    private func pathBinding(_ path: String, configuration: SdkSessionJWTPolicy.Configuration) -> Data? {
        // Length-safe serialization before hashing, rather than delimiter concatenation.
        guard let data = try? JSONEncoder().encode([configuration.widgetID, configuration.token, path]) else {
            return nil
        }
        
        return Data(data.base64EncodedString().jv_sha256())
    }

    private func isStoredAuthorizingPath(_ path: String, configuration: SdkSessionJWTPolicy.Configuration) -> Bool {
        let scope = keychainDriver.userScope()
        
        guard let binding = pathBinding(path, configuration: configuration) else {
            return false
        }

        return (
            scope.retrieveAccessor(forToken: .connectionUrlPath).string == path
            && scope.retrieveAccessor(forToken: .connectionAuthorizationHash).data == binding
        )
    }

    @discardableResult
    private func persistAuthorizingPath(_ path: String?, configuration: SdkSessionJWTPolicy.Configuration?) -> Bool {
        guard let path = path, let configuration = configuration,
              let binding = pathBinding(path, configuration: configuration)
        else {
            return invalidateAuthorizingPath()
        }

        let scope = keychainDriver.userScope()
        guard erasePersistedValue(.connectionAuthorizationHash, in: scope) else {
            setAuthorizingPathWithoutPersistence(nil)
            journal(layer: .logic) { "Failed to invalidate resume path metadata; path was not saved." }
            return false
        }
        
        scope.retrieveAccessor(forToken: .connectionUrlPath).string = path
        guard scope.lastOperationFailure == nil else {
            setAuthorizingPathWithoutPersistence(nil)
            journal(layer: .logic) { "Failed to persist the resume path." }
            return false
        }
        
        scope.retrieveAccessor(forToken: .connectionAuthorizationHash).data = binding
        guard scope.lastOperationFailure == nil else {
            setAuthorizingPathWithoutPersistence(nil)
            journal(layer: .logic) { "Failed to persist resume path metadata; resume is disabled." }
            return false
        }

        return true
    }

    private func requestRoutingDomain(_ domain: NetworkingDomain) {
        pendingRoutingDomain = domain
        applyPendingRoutingDomainIfPossible()
    }

    @discardableResult
    private func applyPendingRoutingDomainIfPossible() -> Bool {
        guard let domain = pendingRoutingDomain else {
            return true
        }

        // Do not mix a live attempt's payload/path with another route's config.
        guard sessionContext.currentConnection == nil,
              !networking.isConnected, !networking.isConnecting,
              !sessionContext.reached(connectionState: .connecting)
        else {
            return false
        }

        pendingRoutingDomain = nil
        let previousDomain = networking.primaryDomain
        networking.setPreferredDomain(domain)

        if networking.primaryDomain != previousDomain {
            // Retire the previous request before any callback can publish its endpoints.
            sessionContext.configRequestID = nil
            pendingConfigRequestTurn = nil
            needsRoutingPathInvalidation = true
            sessionContext.endpointConfig = nil
            setAuthorizingPathWithoutPersistence(nil)
            preferredStartupMode = .fresh
        }

        return true
    }

    private func continueAcceptedConfiguration(domain: NetworkingDomain?, applicationState: UIApplication.State) {
        if let domain = domain {
            requestRoutingDomain(domain)
        }

        ensureAcceptedConfigurationStartUp(canCommunicate: applicationState.jv_canCommunicate)
    }

    private func ensureAcceptedConfigurationStartUp(canCommunicate: Bool) {
        guard sessionContext.acceptedConfiguration != nil,
              let userContextTurn = sessionContext.userContextTurn
        else {
            return
        }

        // Presentation mode is independent of the one-time permission/config startup.
        // In particular, repeated setup after disconnect must not hide an existing chat.
        if sessionContext.currentConnection == nil,
           !networking.isConnected, !networking.isConnecting,
           !sessionContext.reached(connectionState: .connecting) {
            sessionContext.recentStartupMode = (
                sessionContext.numberOfResumes > 0 ? .resume : .fresh
            )
        }

        if startUpState == .started(userContextTurn: userContextTurn) {
            if canCommunicate {
                if needsConfigRecovery {
                    ensureConfigRequested()
                }
                _establishConnection()
            }
            return
        }

        guard canCommunicate else {
            startUpState = .deferred(userContextTurn: userContextTurn)
            return
        }

        // Publish before permission/config effects, including reentrant callbacks.
        startUpState = .started(userContextTurn: userContextTurn)
        
        if sessionContext.authorizingPath != nil {
            preferredStartupMode = .resume
        }
        
        _startUp_perform()
    }

    // MARK: - Public methods
    
    func setPreferredServer(_ server: JVSessionServer) {
        thread.async { [unowned self] in
            _setPreferredServer(server)
        }
    }
    
    private func _setPreferredServer(_ server: JVSessionServer) {
        switch server {
        case .auto:
            requestRoutingDomain(.auto)
        case .europe:
            requestRoutingDomain(.zone(.com))
        case .russia:
            requestRoutingDomain(.zone(.ru))
        case .asia:
            requestRoutingDomain(.zone(.com))
        default:
            requestRoutingDomain(.auto)
        }
    }
    
    func setup(channelPath: String, userToken: String) {
        let applicationState = UIApplication.shared.applicationState
        thread.async { [unowned self] in
            _setup(
                channelPath: channelPath,
                userToken: userToken,
                preferredMode: .resume,
                applicationState: applicationState)
        }
    }
    
    private func _setup(channelPath: String, userToken: String, preferredMode: SdkSessionManagerStartupMode, applicationState: UIApplication.State) {
        guard let endpointInfo = extractEndpointInfo(channelPath: channelPath) else {
            return
        }
        
        let candidate = jwtPolicy.parse(widgetID: endpointInfo.channelId, token: userToken)
        let decision = jwtPolicy.decide(candidate, replacing: sessionContext.acceptedConfiguration)

        switch decision.action {
        case .ignore:
            journal(layer: .logic) { decision.diagnostic }
            // Ignore the entire candidate, including its routing domain, not the setup request.
            ensureAcceptedConfigurationStartUp(canCommunicate: applicationState.jv_canCommunicate)
            return
        case .noChange:
            journal(layer: .logic) { decision.diagnostic }
            continueAcceptedConfiguration(domain: endpointInfo.domain, applicationState: applicationState)
            return
        case .rotateCredentials:
            // Accept even during connecting, without triggering user-context observers.
            guard persistConfiguration(decision.configuration) else { return }
            sessionContext.acceptConfiguration(decision.configuration, changingUserContext: false)
            if sessionContext.authorizingPath != nil {
                preferredStartupMode = .resume
            }

            journal(layer: .logic) { [credentialsTurn = sessionContext.credentialsTurn] in
                "\(decision.diagnostic) credentialsTurn=\(credentialsTurn?.uuidString ?? "missing")."
            }
            continueAcceptedConfiguration(domain: endpointInfo.domain, applicationState: applicationState)
            return
        case .changeUserContext:
            // Invalidate before any observer/pipeline can expose the next user context.
            startUpState = .notStarted
            sessionContext.invalidateUserContext()
            notifyPipeline(event: .turnInactive(.config + .connection + .artifacts))
            preferencesDriver.retrieveAccessor(forToken: .contactInfoWasShownAt).erase()
            preferencesDriver.retrieveAccessor(forToken: .contactInfoWasEverSent).erase()
        }

        let userIdentity = SdkSessionUserIdentity(input: decision.configuration.token)
        
        guard let meta = detectStartUpMeta(
            channelPath: channelPath,
            userIdentity: userIdentity,
            preferredMode: preferredMode)
        else {
            return
        }
        
        switch meta.behavior {
        case .alreadyConnecting:
            journal {"Connection to socket: already establishing"}
            return
        case .newContext, .previousContext:
            break
        case .hasAnotherActiveContext:
            sessionContext.connectionAllowance = .disallowed
            notifyPipeline(event: .turnInactive(.connection + .artifacts))
            _setup(channelPath: channelPath, userToken: userToken, preferredMode: .fresh, applicationState: applicationState)
            return
        }
        
        if let domain = meta.endpointInfo.domain {
            requestRoutingDomain(domain)
        }
        
        // Finish the old context before switching the persistence scope. Observers below
        // must see only the target namespace, including when returning to a previous user.
        keychainDriver.retrieveAccessor(forToken: .currentUserNamespace).string = meta.personalNamespace
        
        guard keychainDriver.lastOperationFailure == nil else {
            journal(layer: .logic) { "Failed to persist the user namespace; configuration was not accepted." }
            return
        }
        
        guard persistConfiguration(decision.configuration) else {
            return
        }

        let accountConfig = SdkClientAccountConfig(
            siteId: keychainDriver.userScope().retrieveAccessor(forToken: .siteID).number ?? .zero,
            channelId: meta.endpointInfo.channelId
        )
        
        clientContext.personalNamespace = meta.personalNamespace
        sessionContext.accountConfig = accountConfig
        sessionContext.authorizationState = .unknown
        sessionContext.acceptConfiguration(decision.configuration, changingUserContext: true)
        journal(layer: .logic) { decision.diagnostic }
        
        ensureAcceptedConfigurationStartUp(canCommunicate: applicationState.jv_canCommunicate)
    }
    
    private func _startUp_perform() {
        apnsService.requestForPermission(at: .sessionSetup)

        if sessionContext.raise(connectionState: .identifying) {
            ensureConfigRequested()
        }
        else {
            _establishConnection()
        }
    }
    
    private struct _StartUpMeta {
        let endpointInfo: _EndpointInfo
        let personalNamespace: String
        let behavior: SdkSessionManagerStartUpBehavior
    }
    
    private func detectStartUpMeta(channelPath: String, userIdentity: SdkSessionUserIdentity, preferredMode: SdkSessionManagerStartupMode) -> _StartUpMeta? {
        guard let endpointInfo = extractEndpointInfo(channelPath: channelPath)
        else {
            return nil
        }
        
        let personalNamespace = constructPersonalNamespace(
            channelId: endpointInfo.channelId,
            userIdentity: userIdentity)
        
        func _construct(behavior: SdkSessionManagerStartUpBehavior) -> _StartUpMeta {
            journal(layer: .logic) {"StartUp behavior[\(behavior)] for personalNamespace[\(personalNamespace)]"}
            return _StartUpMeta(endpointInfo: endpointInfo, personalNamespace: personalNamespace, behavior: behavior)
        }
        
        if let previousPersonalNamespace = clientContext.personalNamespace, personalNamespace != previousPersonalNamespace {
            return _construct(behavior: .hasAnotherActiveContext)
        }
        
        guard jv_not(networking.isConnecting) else {
            return _construct(behavior: .alreadyConnecting)
        }
        
        let previousAccessor = keychainDriver.retrieveAccessor(forToken: .currentUserNamespace)
        if personalNamespace == previousAccessor.string {
            return _construct(behavior: .previousContext)
        }
        else {
            return _construct(behavior: .newContext)
        }
    }
    
    struct _EndpointInfo {
        let domain: NetworkingDomain?
        let channelId: String
    }
    
    private func extractEndpointInfo(channelPath: String) -> _EndpointInfo? {
        let target = (
            channelPath.contains("/")
            ? channelPath.split(separator: "/").map(String.init)
            : Array()
        )
        
        let server = target.first
        let channelId = target.last ?? channelPath
        
        guard jv_not(channelId.isEmpty)
        else {
            return nil
        }
        
        if let server = server {
            if server.contains(".") {
                return _EndpointInfo(domain: .custom(server), channelId: channelId)
            }
            else {
                return _EndpointInfo(domain: .sandbox(server), channelId: channelId)
            }
        }
        else if target.isEmpty {
            return _EndpointInfo(domain: nil, channelId: channelId)
        }
        else {
            return _EndpointInfo(domain: .zone(.com), channelId: channelId)
        }
    }
    
    private func constructChannelNamespace(channelId: String) -> String {
        return "channel(\(channelId))"
    }
    
    private func constructChannelUserNamespace(channelId: String) -> String {
        return constructChannelNamespace(channelId: channelId) + ":user"
    }
    
    private func constructPersonalNamespace(channelId: String, userIdentity: SdkSessionUserIdentity) -> String {
        if let userId = userIdentity.id {
            return constructChannelUserNamespace(channelId: channelId) + "jwt(\(userId))"
        }
        else {
            return constructChannelUserNamespace(channelId: channelId) + "tmp(\(userIdentity.token))"
        }
    }
    
    // External events may request one follow-up attempt while a request is in flight.
    private func requestConfigRecovery() {
        guard let userContextTurn = sessionContext.userContextTurn else {
            return
        }
        
        pendingConfigRequestTurn = userContextTurn
        ensureConfigRequested()
    }
    
    // Internal prerequisite checks must not create an additional recovery intent.
    private func ensureConfigRequested() {
        guard applyPendingRoutingDomainIfPossible() else {
            return
        }

        guard let channelId = sessionContext.accountConfig?.channelId,
              let userContextTurn = sessionContext.userContextTurn
        else {
            journal {"Connection to socket: missing user context"}
            return
        }
        
        guard sessionContext.configRequestID == nil else {
            return
        }
        
        // Retain the need for a request if lifecycle or reachability blocks its start.
        pendingConfigRequestTurn = userContextTurn
        guard applicationCanCommunicate,
              reachabilityDriver.isReachable
        else {
            return
        }

        // Keep both config publication and connect blocked on a failed Keychain cleanup.
        // A later external recovery event can retry without repeating startup.
        if needsRoutingPathInvalidation {
            guard invalidateAuthorizingPath() else {
                return
            }
            
            needsRoutingPathInvalidation = false
        }

        let requestID = UUID()
        sessionContext.configRequestID = requestID
        pendingConfigRequestTurn = nil
        
        proto
            .contextual(object: SdkSessionConnectionContext(
                requestID: requestID,
                userContextTurn: userContextTurn,
                channelId: channelId,
                preferredStartupMode: .resume
            ))
            .requestConfig(channelId: channelId)
            .silent()
    }
    
    private var needsConfigRecovery: Bool {
        guard let turn = sessionContext.userContextTurn,
              startUpState == .started(userContextTurn: turn)
        else {
            return false
        }
        
        return (
            pendingConfigRequestTurn == turn
            || sessionContext.configRequestID != nil
            || sessionContext.endpointConfig == nil
            || (sessionContext.accountConfig?.siteId ?? 0) == 0
        )
    }

    private func finishConfigRequest(context: ProtoEventContext?, succeeded: Bool) {
        guard let request = context?.object as? SdkSessionConnectionContext,
              request.userContextTurn == sessionContext.userContextTurn,
              request.requestID == sessionContext.configRequestID
        else {
            return
        }
        
        sessionContext.configRequestID = nil
        
        if succeeded {
            pendingConfigRequestTurn = nil
        }
        else {
            let shouldRetry = pendingConfigRequestTurn == request.userContextTurn
            pendingConfigRequestTurn = request.userContextTurn
            
            guard shouldRetry else {
                return
            }
            
            // Run after the current event fan-out, never recursively from a terminal callback.
            thread.async { [weak self] in
                guard let self = self,
                      self.sessionContext.userContextTurn == request.userContextTurn,
                      self.pendingConfigRequestTurn == request.userContextTurn
                else {
                    return
                }
                
                self.ensureConfigRequested()
            }
        }
    }

    func establishConnection() {
        thread.async { [unowned self] in
            // An explicit UI/send request grants permission; config responses must not grant it.
            sessionContext.connectionAllowance = .allowed
            
            if needsConfigRecovery {
                requestConfigRecovery()
            }
            
            _establishConnection()
        }
    }
    
    private func _establishConnection() {
        guard applicationCanCommunicate,
              sessionContext.connectionAllowance == .allowed
        else {
            return
        }

        // Check before expiration: rotating to an expired JWT must not disturb a live attempt.
        guard sessionContext.currentConnection == nil,
              !networking.isConnected, !networking.isConnecting,
              !sessionContext.reached(connectionState: .connecting)
        else {
            return
        }

        guard applyPendingRoutingDomainIfPossible() else {
            return
        }

        if needsRoutingPathInvalidation {
            ensureConfigRequested()
            return
        }

        guard let configuration = sessionContext.acceptedConfiguration,
              let credentialsTurn = sessionContext.credentialsTurn
        else {
            return
        }

        guard !jwtPolicy.isExpired(configuration) else {
            journal(layer: .logic) { "Connection deferred: JWT expired; waiting for updated credentials; credentialsTurn=\(credentialsTurn)." }
            return
        }
        
        guard sessionContext.rejectedCredentialsTurn != credentialsTurn else {
            journal(layer: .logic) { "Connection deferred: credentials rejected; waiting for updated credentials; credentialsTurn=\(credentialsTurn)." }
            return
        }

        guard let accountConfig = sessionContext.accountConfig,
              accountConfig.channelId == configuration.widgetID,
              let endpointConfig = sessionContext.endpointConfig,
              accountConfig.siteId > .zero
        else {
            ensureConfigRequested()
            return
        }
        
        guard reachabilityDriver.isReachable else {
            journal {"Connection to socket: missing network"}
            sessionContext.connectionState = .searching
            return
        }
        
        func _connect(credentials: SdkSessionProtoLiveCredentials) -> Bool {
            let strategy: SdkSessionConnectionStrategy
            switch credentials {
            case .path:
                strategy = .resume
            case .ids:
                strategy = .login
            }

            // Recheck after path/Keychain selection, immediately before creating an attempt.
            guard !jwtPolicy.isExpired(configuration),
                  sessionContext.credentialsTurn == credentialsTurn,
                  sessionContext.rejectedCredentialsTurn != credentialsTurn,
                  sessionContext.raise(connectionState: .connecting),
                  let snapshot = sessionContext.beginConnection(strategy: strategy)
            else {
                return false
            }
            
            journal(layer: .logic) {
                "Connection admitted; connectionTurn=\(snapshot.connectionTurn); credentialsTurn=\(snapshot.credentialsTurn)."
            }
            
            let started = proto.connectToLive(
                host: endpointConfig.chatserverHost,
                port: endpointConfig.chatserverPort,
                credentials: credentials,
                connectionTurn: snapshot.connectionTurn)
            
            if !started {
                sessionContext.invalidateConnection()
                sessionContext.connectionState = .disconnected
            }
            
            return started
        }

        func _tryResume() -> Bool {
            guard let path = sessionContext.authorizingPath else {
                return false
            }
            
            guard isStoredAuthorizingPath(path, configuration: configuration)
            else {
                _ = invalidateAuthorizingPath()
                journal(layer: .logic) { "Resume path is unverified; using current credentials." }
                return false
            }

            journal(layer: .logic) { "Connection credentials selected: verified resume path." }
            return _connect(credentials: .path(path))
        }
        
        @discardableResult
        func _tryFresh() -> Bool {
            journal(layer: .logic) { "Connection credentials selected: latest accepted configuration." }
            return _connect(credentials: .ids(
                    siteId: accountConfig.siteId,
                    widgetId: configuration.widgetID,
                    userToken: configuration.token
                ))
        }
        
        switch preferredStartupMode {
        case .fresh:
            journal {"Session: wanted to start, performing Start"}
            _tryFresh()
        case .resume where _tryResume():
            journal(layer: .logic) {"Session: wanted to resume, performing Resume"}
        case .resume:
            journal(layer: .logic) {"Session: wanted to resume, performing Start"}
            _tryFresh()
        case .reconnect where _tryResume():
            journal(layer: .logic) {"Session: wanted to reconnect, performing Resume"}
        case .reconnect:
            journal(layer: .logic) {"Session: wanted to reconnect, performing Start"}
            _tryFresh()
        }
    }
    
    override func _handlePipeline(event: SdkManagerPipelineEvent) {
        switch event {
        case .turnActive:
            break
        case .turnInactive(let subsystems):
            _handlePipelineTurnInactiveEvent(subsystems: subsystems)
        }
    }
    
    private func _handlePipelineTurnInactiveEvent(subsystems: SdkManagerSubsystem) {
        if subsystems.contains(.config) {
            startUpState = .notStarted
            sessionContext.configRequestID = nil
            pendingConfigRequestTurn = nil
        }
        
        if subsystems.contains(.connection) {
            sessionContext.connectionAllowance = .disallowed
            sessionContext.invalidateConnection()
            networking.disconnect()
            sessionContext.authorizationState = .unknown
            sessionContext.connectionState = .disconnected
        }
        
        if subsystems.contains(.artifacts) {
            needsRoutingPathInvalidation = false
            sessionContext.invalidateUserContext()
            
            if let namespace = clientContext.personalNamespace {
                let clientIdBackup = keychainDriver.userScope().retrieveAccessor(forToken: .clientId).backup()
                defer {
                    clientIdBackup.restore()
                }
                
                let lastMessageIdBackup = keychainDriver.userScope().retrieveAccessor(forToken: .chatLastMessageId).backup()
                defer {
                    lastMessageIdBackup.restore()
                }
                
                let lastSeenMessageIdBackup = keychainDriver.userScope().retrieveAccessor(forToken: .lastSeenMessageId).backup()
                defer {
                    lastSeenMessageIdBackup.restore()
                }

                keychainDriver.clearNamespace(scopePrefix: namespace)
            }
            
            preferredStartupMode = .fresh
            sessionContext.reset()
        }
    }
    
    private func handleSessionContextEvent(_ event: SdkSessionContextEvent) {
        switch event {
        case .authorizingPathChanged(let path):
            if !isUpdatingPathWithoutPersistence {
                persistAuthorizingPath(path, configuration: sessionContext.acceptedConfiguration)
            }
        default:
            break
        }
    }
    
    // MARK: BaseManager methods
    
    override func handleProtoEvent(subject: IProtoEventSubject, context: ProtoEventContext?) {
        if let failure = subject as? ProtoRestFailure,
           failure.kindID == ProtoEventSubjectPayload.ConnectionConfig.kindId {
            finishConfigRequest(context: context, succeeded: false)
            return
        }

        switch subject as? SdkSessionProtoEventSubject {
        case .connectionConfig(let meta):
            handleConnectionConfig(meta: meta, context: context)
        default:
            break
        }
        
        switch subject as? SdkSessionProtoEventSubject {
        case .socketOpen:
            handleSocketOpenEvent()
        case .socketClose(.connection(let kind), let error):
            handleSocketClosedEvent(kind: kind, error: error)
        case .socketClose(.tokenExpired, _):
            handleTokenExpired(context: context)
        default:
            break
        }
    }
    
    override func handleProtoEvent(transaction: [NetworkingEventBundle]) {
        let meTransaction = transaction.filter { $0.payload.type == .session(.me) }
        handleMeTransaction(meTransaction)
    }
    
    private func handleConnectionConfig(meta: ProtoEventSubjectPayload.ConnectionConfig, context: ProtoEventContext?) {
        guard let requestContext = context?.object as? SdkSessionConnectionContext,
              requestContext.userContextTurn == sessionContext.userContextTurn,
              requestContext.requestID == sessionContext.configRequestID
        else {
            journal(layer: .logic) { "Config response dropped: user context is no longer current." }
            return
        }
        
        defer {
            finishConfigRequest(context: context, succeeded: meta.status == .success) 
        }

        guard meta.status == .success
        else {
            journal {"Failed getting the connection config with @status[\(meta.status)]"}
            return
        }
        
        journal(layer: .api) {"API: received config\n@response[\(meta.body)]"}
        let parts = meta.body.chatserverHost.split(separator: ":")
        let host = parts.first
        let port = parts.last.flatMap(String.init).flatMap(Int.init) ?? .zero
        
        guard let context = context?.object as? SdkSessionConnectionContext,
              let host = host.flatMap({ "wss://\($0)" })
        else {
            return
        }
        
        keychainDriver.userScope().retrieveAccessor(forToken: .endpoint).string = meta.body.chatserverHost
        keychainDriver.userScope().retrieveAccessor(forToken: .siteID).number = meta.body.siteId
        
        sessionContext.accountConfig = SdkClientAccountConfig(
            siteId: meta.body.siteId,
            channelId: context.channelId
        )
        
        sessionContext.endpointConfig = SdkSessionEndpointConfig(
            chatserverHost: host,
            chatserverPort: port,
            apiHost: "https://\(meta.body.apiHost)",
            filesHost: "https://\(meta.body.filesHost)"
        )
        
        clientContext.licensing = (
            meta.body.isLicensed == false
            ? .unlicensed
            : .licensed
        )
        
        preferredStartupMode = context.preferredStartupMode
        
        // _establishConnection would request config again for a missing siteId, without any bound.
        guard meta.body.siteId > .zero else {
            journal(layer: .logic) { "Config response has no siteId; connection is not started." }
            return
        }
        
        if pendingRoutingDomain != nil {
            // Finish the accepted config's fan-out before retiring its route.
            thread.async { [weak self] in
                self?._establishConnection()
            }
        }
        else {
            _establishConnection()
        }
    }
    
    // MARK: - Private methods
    
    private func extractUserToken(clientToken: String) throws -> String? {
        let parts = clientToken.components(separatedBy: USER_TOKEN_JOIN_SEPARATOR)
        
        guard jv_not(parts.isEmpty)
        else {
            throw IntegratorSideUserTokenParsingError.invalidInputDataFormat
        }
        
        return (
            parts.count >= 2
            ? parts.dropFirst().joined(separator: USER_TOKEN_JOIN_SEPARATOR)
            : nil
        )
    }
    
    // MARK: Proto event handling
    
    private func handleSocketOpenEvent() {
        sessionContext.raise(connectionState: .connected)
        sessionContext.numberOfResumes += 1
    }
    
    private func handleTokenExpired(context: ProtoEventContext?) {
        guard let snapshot = sessionContext.currentConnection,
              context?.connectionTurn == snapshot.connectionTurn,
              let userContextTurn = sessionContext.userContextTurn
        else {
            return
        }

        let rejectedCurrentJWT = (
            snapshot.strategy == .login
            && snapshot.credentialsTurn == sessionContext.credentialsTurn
        )

        if rejectedCurrentJWT {
            // A resume rejection says nothing about the latest JWT: it was not sent.
            // Only a failed login can reject that credentials revision.
            sessionContext.rejectedCredentialsTurn = snapshot.credentialsTurn
        }

        // This is still the current attempt. Retire its path (including one retained
        // across rotation or received from this socket) before allowing another login.
        let pathRemoved = invalidateAuthorizingPath()
        preferredStartupMode = .fresh
        journal(layer: .logic) {
            "Token Expired; strategy=\(snapshot.strategy); rejectedCurrentJWT=\(rejectedCurrentJWT); connectionTurn=\(snapshot.connectionTurn); credentialsTurn=\(snapshot.credentialsTurn); storedPathRemoved=\(pathRemoved)."
        }
        
        sessionContext.connectionState = .disconnected

        // The dispatcher must finish broadcasting close and invalidate the old snapshot first.
        // This is a single recovery opportunity, not a retry loop; the common gate checks
        // expiration/rejection and lifecycle again, using the latest accepted configuration.
        thread.async { [weak self] in
            guard let self = self,
                  self.sessionContext.userContextTurn == userContextTurn,
                  (snapshot.strategy == .resume || self.sessionContext.credentialsTurn != snapshot.credentialsTurn)
            else {
                return
            }
            
            self._establishConnection()
        }
    }

    private func handleSocketClosedEvent(kind: APIConnectionCloseCode, error: Error?) {
        sessionContext.connectionState = .disconnected
        
        switch (kind, sessionContext.authorizationState) {
//        case (.connectionBreak, .unknown):
//            sessionContext.authorizationState = .unavailable
        case (.blacklist, _):
            sessionContext.authorizationState = .unavailable
        case (.sanctions, _):
            sessionContext.authorizationState = .unavailable
        default:
            break
        }
    }
    
    private func handleMeTransaction(_ transaction: [NetworkingEventBundle]) {
        guard !transaction.isEmpty, sessionContext.currentConnection != nil else {
            return
        }
        
        sessionContext.authorizationState = .ready
        
        transaction.forEach { bundle in
            switch bundle.payload.subject as? SdkSessionProtoMeSubject {
            case .urlPath(let path):
                guard let snapshot = sessionContext.currentConnection,
                      bundle.context?.connectionTurn == snapshot.connectionTurn,
                      snapshot.credentialsTurn == sessionContext.credentialsTurn
                else {
                    journal(layer: .logic) { "Resume path ignored: connection credentials are no longer current." }
                    return
                }
                
                sessionContext.authorizingPath = path
            case .id(let id):
                if let clientId = clientContext.clientId, id != clientId {
                    notifyPipeline(event: .turnInactive(.communication))
                }
                
                clientContext.storeClientId(id, async: thread)
            default:
                break
            }
        }
    }
    
    @objc private func handleApplicationStateChange() {
        let canCommunicate = UIApplication.shared.applicationState.jv_canCommunicate
        thread.async { [unowned self] in
            applicationCanCommunicate = canCommunicate
            
            if canCommunicate {
                if let userContextTurn = sessionContext.userContextTurn,
                   startUpState == .deferred(userContextTurn: userContextTurn) {
                    journal(layer: .logic) {"Session: use the deferred startUp"}
                    ensureAcceptedConfigurationStartUp(canCommunicate: true)
                }
                else {
                    if needsConfigRecovery { requestConfigRecovery() }
                    _establishConnection()
                }
            }
        }
    }
}

private enum IntegratorSideUserTokenParsingError: Error {
    case invalidInputDataFormat
}
