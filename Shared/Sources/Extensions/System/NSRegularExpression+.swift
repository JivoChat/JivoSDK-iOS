//
//  NSRegularExpression.swift
//  JivoMobile
//
//  Created by Stan Potemkin on 09.09.2019.
//  Copyright © 2019 JivoSite. All rights reserved.
//

import Foundation

extension NSRegularExpression {
    static func jv_validateMediaLink(_ link: String) -> Bool {
        return doesMatch(value: link) {
            "^" +
            "https?://" +
            "(media|files)(-[^.]+)?\\." +
            "([^.]+\\.dev\\.)?" +
            "jivo(site|chat)?" +
            "(\\.[a-z]{2,3}){1,2}" +
            "/\\S+" +
            "$"
        }
    }
    
    private static func doesMatch(value: String, regexBuilder: () -> String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: regexBuilder()) else {
            return false
        }
        
        let range = NSMakeRange(0, value.utf16.count)
        if let _ = regex.firstMatch(in: value, range: range) {
            return true
        }
        else {
            return false
        }
    }
}
