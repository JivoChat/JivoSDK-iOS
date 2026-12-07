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

internal extension RemoteStorageSubDown {
    struct TaskContext {
        let originURL: URL
        let byteLimit: Int64?
        let query: RemoteStorageResourceQuery
        let localBinItem: CacheDriverItem
        let localMimeItem: CacheDriverItem
        let completionQueue: DispatchQueue
    }
    
    enum TaskResult {
        case success(url: URL, mime: String)
        case failure(error: RemoteStorageResourceRetrievingError)
    }
    
    final class SessionDelegate: NSObject, URLSessionDownloadDelegate {
        @AtomicMut private var taskContextMap: [Int: TaskContext]
        private let cacheDriver: ICacheDriver
        
        var callback: (TaskContext, TaskResult) -> Void = { _, _ in }
        
        init(
            taskContextMap: AtomicMut<[Int: TaskContext]>,
            cacheDriver: ICacheDriver
        ) {
            self._taskContextMap = taskContextMap.projectedValue
            self.cacheDriver = cacheDriver
        }
        
        internal func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard let context = taskContextMap[downloadTask.taskIdentifier] else {
                return
            }
            
            if let byteLimit = context.byteLimit, totalBytesWritten > byteLimit {
                $taskContextMap.removeValue(forKey: downloadTask.taskIdentifier)
                downloadTask.cancel()
                callback(context, .failure(error: .tooLarge))
            }
        }
        
        internal func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let context = $taskContextMap.removeValue(forKey: downloadTask.taskIdentifier)
            guard let context else {
                return
            }
            
            guard let localURL = cacheDriver.replace(item: context.localBinItem, sourceURL: location),
                  let response = downloadTask.response as? HTTPURLResponse, response.statusCode < 400
            else {
                callback(context, .failure(error: .notFound))
                return
            }
            
            let mime = response.mimeType ?? String()
            let mimeBin = mime.data(using: .utf8) ?? Data()
            cacheDriver.write(item: context.localMimeItem, data: mimeBin)
            
            callback(context, .success(url: localURL, mime: mime))
        }
        
        internal func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            // Если дошли досюда, а Task Context ещё существует,
            // то видимо успехом получение файла не завершилось
            
            let context = $taskContextMap.removeValue(forKey: task.taskIdentifier)
            if let context {
                callback(context, .failure(error: .notFound))
            }
        }
        
    }
}

fileprivate extension AtomicMut<[Int: RemoteStorageSubDown.TaskContext]> {
    // SP: Обёртка для удаления через одно Atomic обращение вместо двух
    @discardableResult
    func removeValue(forKey key: Int) -> RemoteStorageSubDown.TaskContext? {
        return mutate {
            $0.removeValue(forKey: key)
        }
    }
}
