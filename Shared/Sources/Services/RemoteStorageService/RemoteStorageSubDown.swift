//
//  RemoteStorageSubMediaDown.swift
//  App
//
//  Created by Stan Potemkin on 06.11.2021.
//  Copyright © 2021 JivoSite. All rights reserved.
//

import Foundation
import UIKit
import JMTimelineKit
import JMCodingKit
import Gzip
import SwiftMime

class RemoteStorageSubDown: IRemoteStorageServiceDown {
    let cacheDriver: ICacheDriver
    let cachingDirectory: String

    private let urlSessionDelegate: SessionDelegate
    private let urlSession: URLSession
    
    internal let resourceQueue = OperationQueue()
    
    @AtomicMut private var taskContextMap = [Int: TaskContext]()
    private var enqueuedResourceCallbacks: [RemoteStorageResourceQuery: [(RemoteStorageFileResource) -> Void]] // Кажется, что лучше было бы сделать один dictionary-кэш, в котором отслеживались бы все состояния выполнения запроса на получение медиа: и состояние "добавлено в очередь", и состояние "загружено". Состояния (значения dictionary) могли бы быть представлены в виде енума.
    
    init(cacheDriver: ICacheDriver, cachingDirectory: String) {
        self.cacheDriver = cacheDriver
        self.cachingDirectory = cachingDirectory
        self.enqueuedResourceCallbacks = Dictionary()
        
        let taskContextMap = AtomicMut<[Int: TaskContext]>(wrappedValue: .jv_empty)
        _taskContextMap = taskContextMap
        
        urlSessionDelegate = SessionDelegate(taskContextMap: taskContextMap, cacheDriver: cacheDriver)
        urlSession = URLSession(configuration: .default, delegate: urlSessionDelegate, delegateQueue: nil)
        
        resourceQueue.qualityOfService = .userInteractive
        resourceQueue.maxConcurrentOperationCount = 1
        
        urlSessionDelegate.callback = { [weak self] context, result in
            switch result {
            case .success(let url, let mime):
                self?.handleTaskSuccess(context: context, url: url, mime: mime)
            case .failure(let error):
                self?.handleTaskFailure(context: context, error: error)
            }
        }
    }
    
    func retrieveURL(endpoint: String?, originURL: URL, quality: RemoteStorageQuality, on completionQueue: DispatchQueue, completion: @escaping (URL?) -> Void) {
        preconditionFailure()
    }
    
    func retrieveCachedURL(originURL: URL, quality: RemoteStorageQuality) -> URL? {
        preconditionFailure()
    }
    
    func retrieveFile(endpoint: String?, originURL: URL, quality: RemoteStorageQuality, byteLimit: Int64?, caching: RemoteStorageCaching, on callbackQueue: DispatchQueue, callback: @escaping (RemoteStorageFileResource) -> Void) {
        resourceQueue.addOperation { [unowned self] in
            let query = RemoteStorageResourceQuery(url: originURL, quality: quality)
            
            if caching == .enabled, let wrapper = globalResourceCache.object(forKey: query.storableKey as NSString) {
                return callbackQueue.async {
                    callback(wrapper.resource)
                }
            }
            else if let callbacks = enqueuedResourceCallbacks[query] {
                enqueuedResourceCallbacks[query] = callbacks + [callback]
                return callbackQueue.async {
                    callback(.waiting)
                }
            }
            else {
                enqueuedResourceCallbacks[query] = [callback]
                callbackQueue.async {
                    callback(.waiting)
                }
            }
            
            if let wrapper = globalResourceCache.object(forKey: query.storableKey as NSString) {
                return callbackQueue.async {
                    callback(wrapper.resource)
                }
            }
            
            retrieveURL(endpoint: endpoint, originURL: originURL, quality: quality, on: callbackQueue) { [unowned self] signedURL in
                guard let signedURL = signedURL else {
                    return informOut(
                        query: query,
                        resource: .failure(error: .unableToSignURL),
                        on: callbackQueue)
                }
                
                resourceQueue.addOperation { [unowned self] in
                    retrieveResource(
                        query: query,
                        originURL: originURL,
                        signedURL: signedURL,
                        byteLimit: byteLimit,
                        on: callbackQueue,
                        completion: callback)
                }
            }
        }
    }
    
    func retrieveMeta(endpoint: String?, originURL: URL, caching: RemoteStorageCaching, on completionQueue: DispatchQueue, completion: @escaping (Result<RemoteStorageFileInfo, RemoteStorageFileInfoError>) -> Void) {
        preconditionFailure()
    }
    
    internal var filePolicy: RemoteStorageFilePurpose {
        return .origin
    }
    
    private func retrieveResource(query: RemoteStorageResourceQuery, originURL: URL, signedURL: URL, byteLimit: Int64?, on completionQueue: DispatchQueue, completion: @escaping (RemoteStorageFileResource) -> Void) {
        let localBinItem = CacheDriverItem(
            directoryName: cachingDirectory,
            hashing: originURL.absoluteString,
            ext: "bin"
        )
        
        let localMimeItem = CacheDriverItem(
            directoryName: cachingDirectory,
            hashing: originURL.absoluteString,
            ext: "mime"
        )
        
        if let localBinURL = cacheDriver.existingUrl(item: localBinItem), let mimeBin = cacheDriver.readData(item: localMimeItem) {
            let mime = String(data: mimeBin, encoding: .utf8) ?? String()
            handleResource(
                query: query,
                originURL: originURL,
                localURL: localBinURL,
                mime: mime,
                on: completionQueue)
        }
        else {
            let context = TaskContext(
                originURL: originURL,
                byteLimit: byteLimit,
                query: query,
                localBinItem: localBinItem,
                localMimeItem: localMimeItem,
                completionQueue: completionQueue
            )
            
            let task = urlSession.downloadTask(with: signedURL)
            $taskContextMap.mutate {
                $0[task.taskIdentifier] = context
            }
            
            task.delegate = urlSessionDelegate
            task.resume()
        }
    }
    
    private func handleResource(query: RemoteStorageResourceQuery, originURL: URL, localURL: URL, mime: String, on completionQueue: DispatchQueue) {
        if mime.hasPrefix("image/svg") {
            linkAndInform(
                query: query,
                mime: mime,
                originURL: originURL,
                localURL: localURL,
                kind: .svg,
                ext: "svg",
                completionQueue: completionQueue
            )
        }
        else if mime.hasPrefix("image/") {
            let data = (try? Data(contentsOf: localURL)) ?? Data()
            let image = UIImage(data: data) ?? UIImage()
            
            linkAndInform(
                query: query,
                mime: mime,
                originURL: originURL,
                localURL: localURL,
                kind: .image(image),
                ext: SwiftMime.ext(mime) ?? "jpeg",
                completionQueue: completionQueue
            )
        }
        else if mime.hasPrefix("video/") {
            linkAndInform(
                query: query,
                mime: mime,
                originURL: originURL,
                localURL: localURL,
                kind: .video,
                ext: SwiftMime.ext(mime) ?? "mp4",
                completionQueue: completionQueue
            )
        }
        else if mime.hasPrefix("audio/preview") {
            linkAndInform(
                query: query,
                mime: mime,
                originURL: originURL,
                localURL: localURL,
                kind: .binary,
                ext: "hex",
                completionQueue: completionQueue
            )
        }
    }
    
    private func linkAndInform(query: RemoteStorageResourceQuery, mime: String, originURL: URL, localURL: URL, kind: RemoteStorageFileKind, ext: String, completionQueue: DispatchQueue) {
        let aliasURL = localURL.deletingPathExtension().appendingPathExtension(ext)
        cacheDriver.link(aliasUrl: aliasURL, realUrl: localURL)
        
        let meta = RemoteStorageFileResource.ValueMeta(
            mime: mime,
            originUrl: originURL,
            localUrl: aliasURL,
            purpose: filePolicy
        )
        
        let resource = RemoteStorageFileResource.value(meta: meta, kind: kind)
        globalResourceCache.setObject(ResourceWrapper(resource: resource), forKey: query.storableKey as NSString)
        
        informOut(query: query, resource: resource, on: completionQueue)
    }
    
    private func informOut(query: RemoteStorageResourceQuery, resource: RemoteStorageFileResource, on callbackQueue: DispatchQueue) {
        let callbacks = enqueuedResourceCallbacks.removeValue(forKey: query) ?? Array()
        callbackQueue.async {
            for callback in callbacks {
                callback(resource)
            }
        }
    }
    
    private func handleTaskSuccess(context: TaskContext, url: URL, mime: String) {
        handleResource(
            query: context.query,
            originURL: context.originURL,
            localURL: url,
            mime: mime,
            on: context.completionQueue)
    }
    
    private func handleTaskFailure(context: TaskContext, error: RemoteStorageResourceRetrievingError) {
        switch error {
        case .tooLarge:
            globalResourceCache.setObject(
                ResourceWrapper(resource: .failure(error: .tooLarge)),
                forKey: context.query.storableKey as NSString)
        default:
            break
        }
        
        informOut(
            query: context.query,
            resource: .failure(error: error),
            on: context.completionQueue)
    }
}

fileprivate let globalResourceCache = NSCache<NSString, ResourceWrapper>()
@objc fileprivate final class ResourceWrapper: NSObject {
    var resource = RemoteStorageFileResource.waiting
    init(resource: RemoteStorageFileResource) { self.resource = resource }
}

internal struct RemoteStorageResourceQuery: Hashable {
    let url: URL
    let quality: RemoteStorageQuality
    
    var storableKey: String {
        return "\(url):\(quality)"
    }
}
