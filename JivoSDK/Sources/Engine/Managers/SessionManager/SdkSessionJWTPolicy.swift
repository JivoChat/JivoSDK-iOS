//
//  SdkSessionJWTPolicy.swift
//  SDK
//

import Foundation
import CoreFoundation
import JWTDecode

/// Pure acceptance policy. It neither persists credentials nor starts connections.
struct SdkSessionJWTPolicy {
    enum Classification: String {
        case anonymous = "Anonymous identity."
        case signed = "Structurally suitable signed JWT; signature authenticity is not verified."
        case malformed = "Malformed JWT; normalized to anonymous."
        case missingSignature = "JWT signature is missing; normalized to anonymous."
        case unsignedAlgorithm = "Unsigned JWT algorithm; normalized to anonymous."
    }

    struct Configuration {
        let widgetID: String
        let classification: Classification
        let jwt: JWT?
        let id: String?

        /// Invalid input must not become an anonymous user's hidden identity.
        var token: String { jwt?.string ?? "" }
        var expiration: Date? { jwt?.expiresAt }

        fileprivate init(widgetID: String, classification: Classification, jwt: JWT? = nil) {
            self.widgetID = widgetID
            self.classification = classification
            self.jwt = jwt

            if let value = jwt?.body["id"] {
                if let value = value as? String {
                    id = value
                }
                else {
                    assertionFailure("The client-specific 'id' key within JWT payload must have String value")
                    id = nil
                }
            }
            else {
                id = nil
            }
        }

        /// Keep the existing iOS namespace inputs: widget, then String id or raw token.
        /// Do not use payload equality (or a hash of the namespace) as user equality.
        func hasSameUserContext(as other: Configuration) -> Bool {
            guard widgetID == other.widgetID else {
                return false
            }
            
            switch (id, other.id) {
            case let (.some(lhs), .some(rhs)):
                return lhs == rhs
            case (.none, .none):
                return token == other.token
            default:
                return false
            }
        }
    }

    enum Action {
        case noChange
        case ignore
        case rotateCredentials
        case changeUserContext
    }

    enum Reason: String {
        case initialConfiguration = "Initial configuration accepted."
        case userContextChanged = "User context changed; configuration accepted."
        case identicalCredentials = "Identical credentials; no change."
        case payloadChanged = "JWT payload changed; credentials accepted."
        case headerChanged = "JWT header changed without a payload change; update ignored."
        case signatureChanged = "JWT signature changed; credentials accepted."
        case serializationOnly = "Only JWT serialization changed; no change."
    }

    struct Decision {
        let action: Action
        let reason: Reason
        let configuration: Configuration
        let inputClassification: Classification
        let inputIsExpired: Bool

        /// Safe to log: contains no JWT, payload, signature, widget or user identifier.
        var diagnostic: String {
            var message = inputClassification.rawValue + " " + reason.rawValue
            
            if inputIsExpired {
                switch action {
                case .rotateCredentials, .changeUserContext:
                    message += " JWT accepted but expired; a new JWT is required for the next connection."
                case .noChange, .ignore:
                    message += " Input JWT is expired."
                }
            }
            
            return message
        }
    }

    private let now: () -> Date

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    func parse(widgetID: String, token: String?) -> Configuration {
        guard let token = token, !token.isEmpty else {
            return Configuration(widgetID: widgetID, classification: .anonymous)
        }

        // Delegate structural validation and Claim conversions to the installed JWTDecode.
        // In particular, header/payload must be objects and there must be exactly three parts.
        guard let jwt = try? decode(jwt: token) else {
            return Configuration(widgetID: widgetID, classification: .malformed)
        }
        
        if jwt.header["alg"] as? String == "none" {
            return Configuration(widgetID: widgetID, classification: .unsignedAlgorithm)
        }
        
        guard let signature = jwt.signature, !signature.isEmpty else {
            return Configuration(widgetID: widgetID, classification: .missingSignature)
        }
        
        return Configuration(widgetID: widgetID, classification: .signed, jwt: jwt)
    }

    /// Re-evaluate immediately before connecting; expiration is not an acceptance criterion.
    func isExpired(_ configuration: Configuration) -> Bool {
        guard let expiration = configuration.expiration else {
            return false
        }
        
        return expiration.compare(now()) != .orderedDescending
    }

    func decide(_ candidate: Configuration, replacing current: Configuration?) -> Decision {
        let expired = isExpired(candidate)
        func result(_ action: Action, _ reason: Reason, _ configuration: Configuration) -> Decision {
            return Decision(
                action: action,
                reason: reason,
                configuration: configuration,
                inputClassification: candidate.classification,
                inputIsExpired: expired
            )
        }

        guard let current = current else {
            return result(.changeUserContext, .initialConfiguration, candidate)
        }
        
        guard candidate.hasSameUserContext(as: current) else {
            return result(.changeUserContext, .userContextChanged, candidate)
        }
        
        guard candidate.token != current.token else {
            return result(.noChange, .identicalCredentials, current)
        }
        
        guard let incoming = candidate.jwt, let previous = current.jwt else {
            return result(.changeUserContext, .userContextChanged, candidate)
        }
        
        guard Self.jsonEqual(incoming.body, previous.body) else {
            return result(.rotateCredentials, .payloadChanged, candidate)
        }
        
        guard Self.jsonEqual(incoming.header, previous.header) else {
            return result(.ignore, .headerChanged, current)
        }
        
        guard incoming.signature == previous.signature else {
            return result(.rotateCredentials, .signatureChanged, candidate)
        }
        
        return result(.noChange, .serializationOnly, current)
    }

    /// Compare decoded JSON, not its serialization. Foundation has already normalized
    /// numeric representations; booleans must be distinguished by their CF type ID.
    private static func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        switch (lhs, rhs) {
        case let (lhs as [String: Any], rhs as [String: Any]):
            guard lhs.count == rhs.count else { return false }
            return lhs.allSatisfy { key, value in
                guard let other = rhs[key] else { return false }
                return jsonEqual(value, other)
            }
        case let (lhs as [Any], rhs as [Any]):
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { jsonEqual($0, $1) }
        case let (lhs as NSNumber, rhs as NSNumber):
            let lhsIsBoolean = CFGetTypeID(lhs) == CFBooleanGetTypeID()
            let rhsIsBoolean = CFGetTypeID(rhs) == CFBooleanGetTypeID()
            return lhsIsBoolean == rhsIsBoolean && lhs == rhs
        case let (lhs as String, rhs as String):
            return lhs == rhs
        case (_ as NSNull, _ as NSNull):
            return true
        default:
            return false
        }
    }
}
