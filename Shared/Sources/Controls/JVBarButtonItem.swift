//
//  JVBarButtonItem.swift
//  App
//
//  Created by Julia Popova on 7.11.25.
//

import UIKit

final class JVBarButtonItem: UIBarButtonItem {
    override init() {
        super.init()
        applySharedBackground()
    }

    @available(iOS 14.0, *)
    convenience init(title: String?, image: UIImage?, menu: UIMenu) {
        self.init(title: title, image: image, primaryAction: nil, menu: menu)
        applySharedBackground()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        applySharedBackground()
    }

    private func applySharedBackground() {
        if #available(iOS 26.0, *) {
            hidesSharedBackground = true
        }
    }
}


