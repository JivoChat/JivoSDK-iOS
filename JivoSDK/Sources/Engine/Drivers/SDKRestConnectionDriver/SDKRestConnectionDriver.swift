//
//  SDKRestConnectionDriver.swift
//  JivoSDK
//
//  Created by Anton Karpushko on 05.08.2021.
//

import Foundation
import JMCodingKit

struct RestRequestResult {
    let url: URL
    let status: RestResponseStatus
    let body: JsonElement
}

class SDKRestConnectionDriver: IRestConnectionDriver {
    var failureCallback: ((HTTPURLResponse, TimeInterval?) -> Void)?
    
    private let urlSession: URLSession
    private let coder = JsonCoder()
    private var activeMutex = NSLock()
    private var activeRequests: [UUID: (task: URLSessionDataTask, behavior: RestConnectionBehavior)]
    
    init() {
        urlSession = URLSession(configuration: makePrimarySessionConfig())
        activeRequests = Dictionary()
    }
    
    func request(url: URL, options: RestRequestOptions, networkingHelper: INetworkingHelper, callback: ((Result<RestConnectionResult, RestConnectionFailure>) -> Void)?) {
        let query = options.query
            .reduce(JsonElement()) { buffer, item in
                buffer.merged(with: item)
            }
            .dictObject
            .mapValues { value in
                String(describing: value)
            }
            .dropLast(0)
        
        let components: URLComponents = {
            var c = URLComponents(string: url.absoluteString) ?? URLComponents()
            c.scheme = "https"
            c.jv_setQuery(mapping: Dictionary(uniqueKeysWithValues: Array(query)))
            return c
        }()
        
        guard let url = components.url, url.host?.isEmpty == false else {
            callback?(.failure(.invalidURL))
            return
        }
        
        let request: URLRequest = {
            var req = URLRequest(url: url)
            req.httpMethod = options.method.rawValue
            
            for header in networkingHelper.generateHeaders(auth: .omit, requestId: .auto, contentType: nil) {
                req.setValue(header.value, forHTTPHeaderField: header.key)
            }
            
            for header in options.headers {
                req.setValue(header.value, forHTTPHeaderField: header.key)
            }
            
            do {
                switch options.body {
                case .omit:
                    req.httpBody = nil
                case .simple(.object(let object)):
                    req.httpBody = object.dictObject
                        .map { item in
                            let value = String(describing: item.value)
                            return "\(item.key)=\(value.jv_escape() ?? value)"
                        }
                        .joined(separator: "&")
                        .data(using: .utf8)
                case .simple(.params(let params)):
                    let object = params.reduce(JsonElement()) { buffer, item in buffer.merged(with: item) }
                    req.httpBody = object.dictObject
                        .map { item in
                            let value = String(describing: item.value)
                            return "\(item.key)=\(value.jv_escape() ?? value)"
                        }
                        .joined(separator: "&")
                        .data(using: .utf8)
                case .json(.object(let object)):
                    if JSONSerialization.isValidJSONObject(object.dictObject) {
                        req.httpBody = try JSONSerialization.data(withJSONObject: object.dictObject)
                    } else {
                        journal {"Cannot serialize JsonElement into Data: the object is not a valid JSON"}
                    }
                case .json(.params(let params)):
                    let object = params
                        .reduce(JsonElement()) { buffer, item in buffer.merged(with: item) }
                        .dictObject
                    if JSONSerialization.isValidJSONObject(object) {
                        req.httpBody = try JSONSerialization.data(withJSONObject: object)
                    } else {
                        journal {"Cannot serialize JsonElement into Data: the object is not a valid JSON"}
                    }
                }
            }
            catch {
            }
            
            if let body = req.httpBody {
                req.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")
            }

            return req
        }()

        let operationID = UUID()
        let task = urlSession.dataTask(with: request) { [self] data, response, error in
            activeMutex.lock()
            let operation = activeRequests.removeValue(forKey: operationID)
            activeMutex.unlock()
            
            guard operation != nil else {
                return
            }

            let result: Result<RestConnectionResult, RestConnectionFailure>
            if let error = error as NSError? {
                switch (error.domain, error.code) {
                case (NSURLErrorDomain, NSURLErrorTimedOut): result = .failure(.timeout)
                case (NSURLErrorDomain, NSURLErrorCancelled): result = .failure(.cancelled)
                default: result = .failure(.transport(error))
                }
            }
            else if let response = response as? HTTPURLResponse {
                result = .success(RestConnectionResult(
                    url: response.url ?? url,
                    status: RestResponseStatus(rawValue: response.statusCode) ?? .unknown(response.statusCode),
                    headers: stringHeaders(for: response.allHeaderFields),
                    body: data.flatMap { coder.decode(binary: $0, encoding: .utf8) } ?? .null
                ))
            }
            else {
                result = .failure(.invalidResponse)
            }

            DispatchQueue.main.async { callback?(result) }
        }
        
        journal(layer: .network) {"Network: requesting\n\((request.url?.absoluteString).jv_orEmpty)"}
        
        activeMutex.lock()
        activeRequests[operationID] = (task, options.behavior)
        activeMutex.unlock()
        
        task.resume()
    }
    
    func upload(file: HTTPFileConfig, config: HTTPFileUploadConfig, callback: @escaping (HTTPUploadAck) -> Void) {
    }
    
    func upload(media: HTTPFileConfig, config: HTTPMediaUploadConfig, callback: @escaping (HTTPUploadAck) -> Void) {
    }
    
    func cancelActiveRequests() {
        activeMutex.lock()
        let tasks = activeRequests.values.map(\.task)
        activeMutex.unlock()
        
        tasks.forEach {
            $0.cancel()
        }
    }

    func cancelBackgroundRequests() {
        activeMutex.lock()
        let tasks = activeRequests.values.compactMap { operation -> URLSessionDataTask? in
            if case .ephemeral = operation.behavior { return operation.task }
            return nil
        }
        activeMutex.unlock()
        tasks.forEach { $0.cancel() }
    }
    
    private func handleRestRequestCompletion(
        url: URL,
        data: Data?,
        response: URLResponse?,
        error: Error?
    ) -> RestRequestResult {
        // A stub for compilability
        return RestRequestResult(
            url: URL(string: "")!,
            status: .badRequest,
            body: JsonElement.null
        )
    }
    
    private func stringHeaders(for anyTypeHeaders: [AnyHashable: Any]) -> [String: String] {
        let convertedHeaders = Dictionary<String, String>(
            uniqueKeysWithValues: anyTypeHeaders
                .compactMap { header in
                    guard
                        let key = header.0 as? String,
                        let value = header.1 as? String
                    else { return nil }
                    return (key: key, value: value)
                }
        )
        return convertedHeaders
    }
}

fileprivate func makePrimarySessionConfig() -> URLSessionConfiguration {
    if let config = URLSessionConfiguration.default.copy() as? URLSessionConfiguration {
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 20
        config.networkServiceType = .responsiveData
        return config
    }
    else {
        return URLSessionConfiguration.default
    }
}

fileprivate extension URLComponents {
    var query: [URLQueryItem] {
        get { queryItems ?? Array() }
        set { queryItems = newValue }
    }
}
