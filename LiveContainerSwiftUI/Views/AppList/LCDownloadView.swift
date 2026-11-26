//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI

@MainActor
public final class DownloadHelper : ObservableObject {
    @Published var downloadProgress : Float = 0.0
    @Published var downloadedSize : Int64 = 0
    @Published var totalSize : Int64 = 0
    @Published var isDownloading = false
    @Published var cancelled = false
    @Published var isMinimized = false
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: UnsafeContinuation<Void, Error>?
    private var activeDownloadID: UUID?
    
    func download(url: URL, to: URL) async throws {
        let downloadID = UUID()

        guard !isDownloading else {
            throw NSError(domain: "Download", code: 1, userInfo: [NSLocalizedDescriptionKey: "Đang có một lượt tải. Hãy chờ hoàn tất hoặc hủy lượt tải hiện tại."])
        }
        cancelled = false
        isMinimized = false
        
        downloadProgress = 0.0
        downloadedSize = 0
        totalSize = 0
        
        isDownloading = true
        activeDownloadID = downloadID
        
        try await withUnsafeThrowingContinuation { c in
            continuation = c
            
            let bgConfig = URLSessionConfiguration.background(withIdentifier: "com.livecontainer.download.\(UUID().uuidString)")
            let delegate = DownloadDelegate(destinationURL: to, progressCallback: { [weak self] progress, downloaded, total in
                Task { @MainActor in
                    guard let self, self.activeDownloadID == downloadID else { return }
                    self.downloadProgress = progress
                    self.downloadedSize = downloaded
                    self.totalSize = total
                }
            }, completeCallback: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.activeDownloadID == downloadID, let pending = self.continuation else { return }
                    self.continuation = nil
                    self.downloadTask = nil
                    self.activeDownloadID = nil
                    self.isDownloading = false
                    if let error {
                        print(error)
                        pending.resume(throwing: error)
                    } else {
                        pending.resume()
                    }
                }
            })
            let session = URLSession(configuration: bgConfig, delegate: delegate, delegateQueue: .main)

            downloadTask = session.downloadTask(with: url)
            downloadTask?.resume()
        }
    }
    
    func cancel() {
        let pending = continuation
        continuation = nil
        activeDownloadID = nil
        cancelled = true
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        pending?.resume()
    }
}

struct DownloadAlert : View {
    @ObservedObject var helper : DownloadHelper
    var body: some View {
        ZStack {
            Color.black.opacity(0.2) // Semi-transparent grey background
                .edgesIgnoringSafeArea(.all) // Covers entire screen

            VStack {
                Text("lc.download.downloading".loc)
                    .font(.headline)
                    .padding(.top)

                ProgressView(value: helper.downloadProgress, total: 1)
                    .padding()

                Text("\(formatBytes(helper.downloadedSize)) / \(formatBytes(helper.totalSize))")
                    .font(.subheadline)
                    .padding(.bottom)

                HStack(spacing: 32) {
                    Button {
                        withAnimation { helper.isMinimized = true }
                    } label: {
                        Label("Thu gọn", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    Button(action: cancelDownload) {
                        Text("lc.common.cancel".loc)
                            .foregroundColor(.red)
                    }
                }
                .padding(.bottom)
            }
            .frame(width: 300)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(12)
            .shadow(radius: 10)
            .padding()
        }
    }
    
    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB] // Allow KB, MB, and GB
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
    
    func cancelDownload() {
        helper.cancel()
    }
}

public struct DownloadAlertModifier: ViewModifier {
    @ObservedObject var helper : DownloadHelper
    
    public func body(content: Content) -> some View {

        ZStack {
            content
            if helper.isDownloading && !helper.isMinimized {
                DownloadAlert(helper: helper)
                
            }
            
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if helper.isDownloading && helper.isMinimized {
                HStack(spacing: 16) {
                    Button {
                        withAnimation { helper.isMinimized = false }
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Image(systemName: "arrow.down.circle")
                                Text("lc.download.downloading".loc)
                                Spacer()
                                Text(helper.totalSize > 0 ? "\(Int(helper.downloadProgress * 100))%" : "…")
                                    .monospacedDigit()
                            }
                            ProgressView(value: helper.downloadProgress, total: 1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mở tiến độ tải")

                    Button(role: .destructive) {
                        helper.cancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                    }
                    .accessibilityLabel("lc.common.cancel".loc)
                }
                .font(.subheadline)
                .padding(12)
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
        }
    }
}

class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private var completed = false
    let destinationURL: URL
    let progressCallback: @Sendable (Float, Int64, Int64) -> Void
    let completeCallback: @Sendable (Error?) -> Void

    private func finish(_ session: URLSession, error: Error?) {
        guard !completed else { return }
        completed = true
        completeCallback(error)
        session.finishTasksAndInvalidate()
    }

    init(destinationURL: URL,
         progressCallback: @escaping @Sendable (Float, Int64, Int64) -> Void,
         completeCallback: @escaping @Sendable (Error?) -> Void) {
        self.destinationURL = destinationURL
        self.progressCallback = progressCallback
        self.completeCallback = completeCallback
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0 ? min(1, Float(totalBytesWritten) / Float(totalBytesExpectedToWrite)) : 0
        progressCallback(progress, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            let statusCode = httpResponse.statusCode

            // Check if the status code is in the 2xx range
            if (200...299).contains(statusCode) {
                do {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destinationURL.path) {
                        try fm.removeItem(at: destinationURL)
                    }
                    try fm.moveItem(at: location, to: destinationURL)
                    finish(session, error: nil)
                } catch {
                    finish(session, error: error)
                }
            } else {
                finish(session, error: NSError(domain: "Download", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(statusCode): \(downloadTask.originalRequest?.url?.absoluteString ?? "")"]))
            }
        } else {
            finish(session, error: NSError(domain: "Download", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(session, error: error)
        }
    }
}

extension View {
    public func downloadAlert(helper: DownloadHelper) -> some View {
        self.modifier(DownloadAlertModifier(helper: helper))
    }
}
