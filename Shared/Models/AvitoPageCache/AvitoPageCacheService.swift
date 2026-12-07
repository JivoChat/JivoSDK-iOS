//
//  AvitoPageCacheService.swift
//  App
//
//  Created by Julia Popova on 02.10.2025.
//  Copyright © 2025 JivoSite. All rights reserved.
//

import Foundation

struct AvitoPageData: Codable {
    let url: String
    let title: String
    let time: String?
    let clientID: Int64
    let widgetID: Int64
    let savedAt: Date
    
    init(url: String, title: String, time: String?, clientID: Int64, widgetID: Int64) {
        self.url = url
        self.title = title
        self.time = time
        self.clientID = clientID
        self.widgetID = widgetID
        self.savedAt = Date()
    }
    
    var URL: Foundation.URL? {
        return Foundation.URL(string: url)
    }
    
    var isValid: Bool {
        return !url.isEmpty && URL != nil && url.contains("avito.ru")
    }
    
    var uniqueID: String {
        return "\(clientID)_\(widgetID)"
    }
}

protocol IAvitoPageCacheService {
    func saveAvitoPage(url: String, title: String, time: String?, clientID: Int64, widgetID: Int64)
    func getAvitoPage(forClientID clientID: Int64, widgetID: Int64) -> AvitoPageData?
    func getAvitoPages(forClientID clientID: Int64) -> [AvitoPageData]
    func getAvitoPages(forWidgetID widgetID: Int64) -> [AvitoPageData]
    func getAllAvitoPages() -> [AvitoPageData]
    func getAvitoPageCount() -> Int
}

final class AvitoPageCacheService: IAvitoPageCacheService {
    static let shared = AvitoPageCacheService()
    
    private let userDefaults: UserDefaults
    private let cacheKey = "AvitoPageCache"

    private init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }
    
    // MARK: - Private Methods
    
    private func loadAllPages() -> [AvitoPageData] {
        journal {"[AVITO_CACHE] Loading all pages from UserDefaults"}
        
        guard let data = userDefaults.data(forKey: cacheKey) else {
            journal {"[AVITO_CACHE] No cached data found"}
            return []
        }
        
        do {
            let pages = try JSONDecoder().decode([AvitoPageData].self, from: data)
            journal {"[AVITO_CACHE] Loaded \(pages.count) pages from UserDefaults"}
            return pages
        } catch {
            journal {"[AVITO_CACHE] Failed to decode pages: \(error)"}
            return []
        }
    }
    
    private func saveAllPages(_ pages: [AvitoPageData]) {
        journal {"[AVITO_CACHE] Saving \(pages.count) pages to UserDefaults"}
        
        do {
            let data = try JSONEncoder().encode(pages)
            userDefaults.set(data, forKey: cacheKey)
            journal {"[AVITO_CACHE] Successfully saved pages to UserDefaults"}
            
            logAllPages(pages)
        } catch {
            journal {"[AVITO_CACHE] Failed to encode pages: \(error)"}
        }
    }
    
    private func logAllPages(_ pages: [AvitoPageData]) {
        journal {"[AVITO_CACHE] === LOGGING ALL \(pages.count) CACHED PAGES ==="}
        
        if pages.isEmpty {
            journal {"[AVITO_CACHE] No pages in cache"}
            return
        }
        
        for (index, page) in pages.enumerated() {
            journal {"   \(index + 1). [AVITO_CACHE] Unique ID: \(page.uniqueID)"}
            journal {"[AVITO_CACHE] Title: \(page.title)"}
            journal {"[AVITO_CACHE] URL: \(page.url)"}
            journal {"[AVITO_CACHE] Time: \(page.time ?? "nil")"}
            journal {"[AVITO_CACHE] Client ID: \(page.clientID)"}
            journal {"[AVITO_CACHE] Widget ID: \(page.widgetID)"}
            journal {"[AVITO_CACHE] Saved At: \(page.savedAt)"}
            journal {"[AVITO_CACHE] ---"}
        }
        
        journal {"[AVITO_CACHE] === END OF ALL CACHED PAGES ==="}
    }
    
    func saveAvitoPage(url: String, title: String, time: String?, clientID: Int64, widgetID: Int64) {
        getAllAvitoPages()
        
        guard url.contains("avito.ru") else {
            journal {"[AVITO_CACHE] Skipping non-avito URL: \(url)"}
            return
        }

        journal {"[AVITO_CACHE] Saving avito page:"}
        journal {"[AVITO_CACHE] Unique ID: \(clientID)_\(widgetID)"}
        journal {"[AVITO_CACHE] Title: \(title)"}
        journal {"[AVITO_CACHE] URL: \(url)"}
        journal {"[AVITO_CACHE] Time: \(time ?? "nil")"}
        journal {"[AVITO_CACHE] Client ID: \(clientID)"}
        journal {"[AVITO_CACHE] Widget ID: \(widgetID)"}

        let newPage = AvitoPageData(
            url: url,
            title: title,
            time: time,
            clientID: clientID,
            widgetID: widgetID
        )
        
        guard newPage.isValid else {
            journal {"[AVITO_CACHE] Invalid page data, skipping save"}
            return
        }

        var allPages = loadAllPages()
        
        if let existingIndex = allPages.firstIndex(where: { $0.clientID == clientID && $0.widgetID == widgetID }) {
            let oldPage = allPages[existingIndex]
            allPages[existingIndex] = newPage
            journal {"[AVITO_CACHE] Updated existing page for clientID: \(clientID), widgetID: \(widgetID)"}
            journal {"[AVITO_CACHE] Old: \(oldPage.title) - \(oldPage.url)"}
            journal {"[AVITO_CACHE] New: \(newPage.title) - \(newPage.url)"}
        } else {
            allPages.append(newPage)
            journal {"[AVITO_CACHE] Added new page to cache"}
        }
        
        journal {"[AVITO_CACHE] Total pages in cache: \(allPages.count)"}
        saveAllPages(allPages)
    }
    
    func getAvitoPage(forClientID clientID: Int64, widgetID: Int64) -> AvitoPageData? {
        journal {"[AVITO_CACHE] Getting page for clientID: \(clientID), widgetID: \(widgetID)"}
        
        let allPages = loadAllPages()
        let page = allPages.first { $0.clientID == clientID && $0.widgetID == widgetID }
        
        if let page = page {
            journal {"[AVITO_CACHE] Found page: \(page.title) - \(page.url)"}
        } else {
            journal {"[AVITO_CACHE] No page found for clientID: \(clientID), widgetID: \(widgetID)"}
        }
        
        return page
    }
    
    func getAvitoPages(forClientID clientID: Int64) -> [AvitoPageData] {
        journal {"[AVITO_CACHE] Getting pages for client ID: \(clientID)"}
        
        let allPages = loadAllPages()
        let filteredPages = allPages.filter { $0.clientID == clientID }
            .sorted { ($0.time ?? "") > ($1.time ?? "") }
        
        journal {"[AVITO_CACHE] Found \(filteredPages.count) pages for client \(clientID)"}
        filteredPages.forEach { page in
            journal {"[AVITO_CACHE] \(page.title) - \(page.url)"}
        }
        
        return filteredPages
    }
    
    func getAvitoPages(forWidgetID widgetID: Int64) -> [AvitoPageData] {
        journal {"[AVITO_CACHE] Getting pages for widget ID: \(widgetID)"}
        
        let allPages = loadAllPages()
        let filteredPages = allPages.filter { $0.widgetID == widgetID }
            .sorted { ($0.time ?? "") > ($1.time ?? "") }
        
        journal {"[AVITO_CACHE] Found \(filteredPages.count) pages for widget \(widgetID)"}
        filteredPages.forEach { page in
            journal {"[AVITO_CACHE] \(page.title) - \(page.url)"}
        }
        
        return filteredPages
    }
    
    func getAllAvitoPages() -> [AvitoPageData] {
        journal {"[AVITO_CACHE] Getting ALL avito pages"}
        
        let pages = loadAllPages()
            .sorted { ($0.time ?? "") > ($1.time ?? "") }
        
        journal {"[AVITO_CACHE] Total pages in UserDefaults: \(pages.count)"}
        return pages
    }
    
    func getAvitoPageCount() -> Int {
        journal {"[AVITO_CACHE] Getting total avito pages count"}
        
        let count = loadAllPages().count
        
        journal {"[AVITO_CACHE] Total avito pages count: \(count)"}
        return count
    }
}

extension AvitoPageCacheService {
    func processAvitoPageFromLogs(url: String, title: String, time: String?, clientID: Int64, widgetID: Int64) {
        guard url.contains("avito.ru") else { return }

        saveAvitoPage(
            url: url,
            title: title,
            time: time,
            clientID: clientID,
            widgetID: widgetID
        )
    }
}
