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
    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?
    private var delegate: DownloadDelegate?
    private var continuation: CheckedContinuation<Void, Error>?
    private var requestID: UUID?
    private var isFinished = false

    func download(url: URL, to: URL) async throws {
        guard requestID == nil else {
            throw NSError(domain: "LiveContainer.Download", code: 1, userInfo: [NSLocalizedDescriptionKey: "A download is already in progress."])
        }

        let id = UUID()
        requestID = id
        isFinished = false
        cancelled = false
        downloadProgress = 0.0
        downloadedSize = 0
        totalSize = 0
        isDownloading = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation

            let delegate = DownloadDelegate(
                destinationURL: to,
                progressCallback: { [weak self] progress, downloaded, total in
                    Task { @MainActor [weak self] in
                        self?.receiveProgress(id: id, progress: progress, downloaded: downloaded, total: total)
                    }
                },
                completeCallback: { [weak self] result in
                    Task { @MainActor [weak self] in
                        self?.finish(id: id, result: result)
                    }
                }
            )
            self.delegate = delegate
            let bgConfig = URLSessionConfiguration.background(withIdentifier: "com.livecontainer.download.\(id.uuidString)")
            let session = URLSession(configuration: bgConfig, delegate: delegate, delegateQueue: .main)
            self.session = session
            let task = session.downloadTask(with: url)
            downloadTask = task
            task.resume()
        }
    }

    private func receiveProgress(id: UUID, progress: Float, downloaded: Int64, total: Int64) {
        guard requestID == id, !isFinished else { return }
        downloadProgress = progress
        downloadedSize = downloaded
        totalSize = total
    }

    private func finish(id: UUID, result: Result<Void, Error>) {
        guard requestID == id, !isFinished else { return }
        isFinished = true
        requestID = nil
        isDownloading = false
        downloadTask = nil
        session?.finishTasksAndInvalidate()
        session = nil
        delegate = nil

        let continuation = self.continuation
        self.continuation = nil
        switch result {
        case .success:
            continuation?.resume()
        case .failure(let error):
            if error is CancellationError {
                cancelled = true
            }
            continuation?.resume(throwing: error)
        }
    }

    func cancel() {
        guard let id = requestID, !isFinished else { return }
        cancelled = true
        downloadTask?.cancel()
        finish(id: id, result: .failure(CancellationError()))
    }
}

struct DownloadAlert : View {
    @StateObject var helper : DownloadHelper
    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
            VStack(spacing: LCTheme.s4) {
                HStack(spacing: LCTheme.s2) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(LCTheme.accent)
                    Text("lc.download.downloading".loc)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(LCTheme.label)
                }
                if helper.totalSize > 0 {
                    ProgressView(value: helper.downloadProgress, total: 1)
                        .tint(LCTheme.accent)
                    Text("\(formatBytes(helper.downloadedSize)) / \(formatBytes(helper.totalSize))")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(LCTheme.secondaryLabel)
                } else {
                    ProgressView()
                        .tint(LCTheme.accent)
                    Text(formatBytes(helper.downloadedSize))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(LCTheme.secondaryLabel)
                }
                Button(action: cancelDownload) {
                    Text("lc.common.cancel".loc)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LCTheme.destructive)
                        .padding(.horizontal, 20)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
            }
            .padding(LCTheme.s5)
            .frame(width: 300)
            .glassSurface(.rect(cornerRadius: LCTheme.cardRadius), tint: nil, interactive: false)
            .padding()
        }
        .accessibilityElement(children: .contain)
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
    @State var show = false
    
    public func body(content: Content) -> some View {

        ZStack {
            content
            if show {
                DownloadAlert(helper: helper)
                
            }
            
        }
        .onChange(of: helper.isDownloading) { _, newVal in
            withAnimation(.spring(duration: 0.3, bounce: 0)) {
                show = newVal
            }
        }
    }
}

class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let destinationURL: URL
    private let progressCallback: (Float, Int64, Int64) -> Void
    private let completeCallback: (Result<Void, Error>) -> Void
    private var completed = false

    init(destinationURL: URL,
         progressCallback: @escaping (Float, Int64, Int64) -> Void,
         completeCallback: @escaping (Result<Void, Error>) -> Void) {
        self.destinationURL = destinationURL
        self.progressCallback = progressCallback
        self.completeCallback = completeCallback
    }

    private func complete(_ result: Result<Void, Error>) {
        guard !completed else { return }
        completed = true
        completeCallback(result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            let expected = totalBytesExpectedToWrite
            let progress = min(max(Float(totalBytesWritten) / Float(expected), 0), 1)
            progressCallback(progress, totalBytesWritten, expected)
        } else {
            progressCallback(0, totalBytesWritten, 0)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            complete(.failure(NSError(domain: "LiveContainer.Download", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])))
            return
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            complete(.failure(NSError(domain: "LiveContainer.Download", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP Error: \(httpResponse.statusCode)"])))
            return
        }
        do {
            let fileManager = FileManager.default
            try fileManager.moveItem(at: location, to: destinationURL)
            complete(.success(Void()))
        } catch {
            complete(.failure(error))
        }
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            complete(.failure(error))
        } else {
            complete(.failure(NSError(domain: "LiveContainer.Download", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])))
        }
    }
}

extension View {
    public func downloadAlert(helper: DownloadHelper) -> some View {
        self.modifier(DownloadAlertModifier(helper: helper))
    }
}
