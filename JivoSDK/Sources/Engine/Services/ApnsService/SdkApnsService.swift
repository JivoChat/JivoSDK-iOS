//
//  SdkApnsService.swift
//  Pods
//
//  Created by Stan Potemkin on 21.08.2022.
//

import Foundation

protocol ISdkApnsService: AnyObject {
    var notificationsCallbacks: JVNotificationsCallbacks? { get set }
    func setAsking(moment: JVNotificationsPermissionAskingMoment)
    func requestForPermission(at moment: JVNotificationsPermissionAskingMoment)
}

final class SdkApnsService: ISdkApnsService {
    weak var notificationsCallbacks: JVNotificationsCallbacks?
    
    private let apnsDriver: IApnsDriver
    
    private enum PermissionFlow {
        case eligible
        case pendingIntro(UUID)
        case pendingSystem(UUID)
        case completed
    }

    // Permission state belongs to the service, not a user context, and is main-queue confined.
    private var askingMoment: JVNotificationsPermissionAskingMoment? = .sessionSetup
    private var permissionFlow: PermissionFlow = .eligible
    
    init(apnsDriver: IApnsDriver) {
        self.apnsDriver = apnsDriver
    }
    
    func setAsking(moment: JVNotificationsPermissionAskingMoment) {
        performOnMain { [self] in
            askingMoment = moment
            if case .completed = permissionFlow {
                permissionFlow = .eligible
            }
        }
    }

    func requestForPermission(at moment: JVNotificationsPermissionAskingMoment) {
        performOnMain { [self] in
            guard moment == askingMoment, case .eligible = permissionFlow else {
                return
            }

            let requestID = UUID()
            permissionFlow = .pendingIntro(requestID)
            
            let proceed: () -> Void = { [weak self] in
                self?.performOnMain { [weak self] in
                    self?.performDriverRequest(requestID: requestID)
                }
            }

            if let handler = notificationsCallbacks?.accessIntroHandler {
                handler(proceed)
            }
            else {
                proceed()
            }
        }
    }

    private func performDriverRequest(requestID: UUID) {
        guard case .pendingIntro(let activeID) = permissionFlow, activeID == requestID else {
            return
        }

        permissionFlow = .pendingSystem(requestID)
        askingMoment = nil

        journal(layer: .notifications) {"APNS: requesting system authorization"}
        apnsDriver.requestForPermission(allowConfiguring: false) { [weak self] _ in
            self?.performOnMain { [weak self] in
                guard let self = self,
                      case .pendingSystem(let activeID) = self.permissionFlow,
                      activeID == requestID else {
                    return
                }

                // Only explicit reconfiguration can enable another flow, never denial or error.
                if self.askingMoment == nil {
                    self.permissionFlow = .completed
                }
                else {
                    self.permissionFlow = .eligible
                }
            }
        }
    }

    private func performOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        }
        else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
