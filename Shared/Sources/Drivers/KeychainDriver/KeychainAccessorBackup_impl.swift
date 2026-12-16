//
//  KeychainAccessorBackup_impl.swift
//  JivoSDK
//
//  Created by Stan Potemkin on 22.04.2026.
//

import Foundation

final class KeychainAccessorBackup: IKeychainAccessorBackup {
    private let accessor: IKeychainAccessor
    private let backupData: Data?
    
    internal init(accessor: IKeychainAccessor) {
        self.accessor = accessor
        backupData = accessor.data
    }
    
    func restore() {
        accessor.data = backupData
    }
}
