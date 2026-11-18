//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI

public final class DownloadHelper : ObservableObject {
    @Published var downloadProgress : Float = 0.0
    @Published var downloadedSize : Int64 = 0
    @Published var totalSize : Int64 = 0
    @Published var isDownloading = false
    @Published var cancelled = false
    @Published var isMinimized = false
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: UnsafeContinuation<(), Never>?
    private var activeDownloadID: UUID?
    
    func download(url: URL, to: URL) async throws {
        var ansError: Error? = nil
        let downloadID = UUID()

        try await MainActor.run {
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
        }
        
        await withUnsafeContinuation { c in
            continuation = c
            
            let bgConfig = URLSessionConfiguration.background(withIdentifier: "com.livecontainer.download.\(UUID().uuidString)")
            let session = URLSession(configuration: bgConfig, delegate: DownloadDelegate(progressCallback: { progress, downloaded, total in
                Task{ await MainActor.run {
                    guard self.activeDownloadID == downloadID else { return }
                    self.downloadProgress = progress
                    self.downloadedSize = downloaded
                    self.totalSize = total
                }}
            }, completeCallback: {tempFileURL, error in
                // Completion and cancellation both run on the main delegate queue.
                // A cancelled/completed transfer must not resume its continuation again.
                guard self.activeDownloadID == downloadID, let pending = self.continuation else { return }
                self.continuation = nil
                Task{ await MainActor.run {
                    guard self.activeDownloadID == downloadID else { return }
                    self.isDownloading = false
                }}
                if let error {
                    print(error)
                    ansError = error
                }
                else if let tempFileURL {
                    do {
                        let fm = FileManager.default
                        print(to)
                        try fm.moveItem(at: tempFileURL, to: to)
                    } catch {
                        ansError = error
                    }
                }
                pending.resume()

            }), delegateQueue: .main)

            downloadTask = session.downloadTask(with: url)
            downloadTask?.resume()
        }
        if let ansError {
            throw ansError
        }
    }
    
    func cancel() {
        let pending = continuation
        continuation = nil
        activeDownloadID = nil
        cancelled = true
        downloadTask?.cancel()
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

    private func finish(_ session: URLSession, location: URL?, error: Error?) {
        guard !completed else { return }
        completed = true
        completeCallback(location, error)
        session.finishTasksAndInvalidate()
    }
    let progressCallback: (Float, Int64, Int64) -> Void
    let completeCallback: (URL?, Error?) -> Void

    init(progressCallback: @escaping (Float, Int64, Int64) -> Void,
         completeCallback: @escaping (URL?, Error?) -> Void) {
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
                finish(session, location: location, error: nil)
            } else {
                finish(session, location: nil, error: NSError(domain: "Download", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(statusCode): \(downloadTask.originalRequest?.url?.absoluteString ?? "")"]))
            }
        } else {
            finish(session, location: nil, error: NSError(domain: "Download", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }
        

    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(session, location: nil, error: error)
        } else {

        }
    }
}

extension View {
    public func downloadAlert(helper: DownloadHelper) -> some View {
        self.modifier(DownloadAlertModifier(helper: helper))
    }
}
