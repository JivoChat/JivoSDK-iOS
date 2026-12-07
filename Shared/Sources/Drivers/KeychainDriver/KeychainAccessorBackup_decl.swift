//
//  KeychainAccessorBackup.swift
//  JivoSDK
//
//  Created by Stan Potemkin on 22.04.2026.
//

import Foundation

protocol IKeychainAccessorBackup: AnyObject {
    func restore()
}
