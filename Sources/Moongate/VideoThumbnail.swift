import AppKit
import Foundation
import ImageIO
import SwiftUI

/// 统一的视频缩略图内容视图。
///
/// 缩略图只会在视图出现在屏幕上后请求；离屏或 URL 改变时，网络与解码任务会被取消。
/// 成功的解码结果进入有数量和内存上限的 LRU 缓存，避免列表滚动反复创建图片对象，同时
/// 不让资料库规模直接转化为常驻内存。
@MainActor
struct VideoThumbnail: View {
    /// 缩略图 URL；为 nil 时直接显示 film 占位。
    let url: URL?
    /// 圆角半径，默认信息卡缩略图规格。
    var cornerRadius: CGFloat = Radius.thumbnailCard
    /// film 占位图标大小；默认 `.body`（等价于不设 font 的原生行为）。
    var placeholderFont: Font = .body
    /// 加载中 ProgressView 的控件尺寸。
    var progressControlSize: ControlSize = .small
    /// 已下载的视频文件；没有远程封面或远程封面取不到时，从这里截一帧当封面。
    var videoFileURL: URL? = nil
    /// 封面网格里几百个格子同时转圈太吵，那里只用安静的底色占位。
    var showsProgressWhileLoading = true

    @State private var thumbnailImage: NSImage?
    /// 当前图片是为哪个请求加载的；视图被复用时据此拒绝画出上一个视频的图。
    @State private var loadedRequest: ThumbnailCoverRequest?
    @State private var isFetching = false
    @State private var isVisible = false
    @State private var requestedCover: ThumbnailCoverRequest?
    @State private var loadTask: Task<Void, Never>?

    private var coverRequest: ThumbnailCoverRequest {
        ThumbnailCoverRequest(remoteURL: url, videoFileURL: videoFileURL)
    }

    /// 正在取图，或者视图刚换了输入、`onChange` 还没来得及发起请求。后一种情况
    /// 也算加载中，避免复用的格子在这一帧里先闪一下 film 占位。
    private var isLoading: Bool {
        isFetching || requestedCover != coverRequest
    }

    var body: some View {
        thumbnailContent
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // 极细描边让缩略图从背景「浮起」，light/dark 两种模式下都能形成清晰边界。
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: Stroke.hairline)
            )
            .onAppear {
                isVisible = true
                reload(for: coverRequest)
            }
            .onChange(of: coverRequest) { _, nextRequest in
                reload(for: nextRequest)
            }
            .onDisappear {
                isVisible = false
                loadTask?.cancel()
                loadTask = nil
            }
    }

    @ViewBuilder
    private var thumbnailContent: some View {
        if let thumbnailImage, ThumbnailCoverRequest.shows(loadedFor: loadedRequest, current: coverRequest) {
            // The caller sets the frame; the picture only fills it. A cover
            // that isn't 16:9 would otherwise size the view past its frame,
            // and the hairline would follow the overflowing edges.
            Color.clear
                .overlay {
                    Image(nsImage: thumbnailImage)
                        .resizable()
                        .scaledToFill()
                }
                .clipped()
        } else if isLoading, url != nil || videoFileURL != nil {
            // 有封面来源且加载中：轻量进度指示或安静底色，避免立刻闪现 film 占位。
            if showsProgressWhileLoading {
                Rectangle()
                    .fill(.quaternary)
                    .overlay(ProgressView().controlSize(progressControlSize))
            } else {
                Rectangle()
                    .fill(.quaternary)
            }
        } else {
            // 失败 / 无 URL：film 占位。
            Rectangle()
                .fill(.quaternary)
                .overlay(
                    Image(systemName: "film")
                        .font(placeholderFont)
                        .foregroundStyle(.tertiary)
                )
        }
    }

    /// Starts work only after the view is visible. The identity guard discards a
    /// late response from a recycled list row rather than briefly showing the
    /// previous video's image.
    private func reload(for request: ThumbnailCoverRequest) {
        loadTask?.cancel()
        loadTask = nil
        requestedCover = request
        isFetching = false
        if loadedRequest != request {
            thumbnailImage = nil
            loadedRequest = nil
        }

        let nextURL = request.memoryKey
        guard isVisible, let nextURL else { return }
        // Scrolled back into view with its picture still in place.
        if thumbnailImage != nil { return }

        if let cached = ThumbnailImageCache.shared.image(for: nextURL) {
            thumbnailImage = cached
            loadedRequest = request
            return
        }

        isFetching = true
        loadTask = Task { @MainActor [request, nextURL] in
            do {
                let decoded = try await ThumbnailImageLoader.loadCover(request)
                try Task.checkCancellation()
                guard ThumbnailCoverRequest.accepts(
                    completed: request, current: requestedCover, isVisible: isVisible, isCancelled: Task.isCancelled
                ) else { return }

                ThumbnailImageCache.shared.insert(decoded.image, for: nextURL)
                thumbnailImage = decoded.image
                loadedRequest = request
                isFetching = false
            } catch {
                // Cancellation is expected while a List recycles rows. A real
                // failure deliberately falls back to the same quiet film state
                // as a missing thumbnail, without introducing an error card.
                guard ThumbnailCoverRequest.accepts(
                    completed: request, current: requestedCover, isVisible: isVisible, isCancelled: Task.isCancelled
                ) else { return }
                isFetching = false
            }
        }
    }
}

/// A main-actor LRU cache because AppKit image objects are consumed by SwiftUI
/// on the main actor. The explicit limits make memory predictable even for a
/// 1,000-item library; the byte limit normally wins for large source images.
/// Covers are decoded to at most 640 px, about 0.9 MB for a 16:9 picture, so
/// the byte limit holds a grid of roughly 280 covers; the disk cache serves the
/// rest without the network. Memory pressure halves it.
private enum ThumbnailImageCacheLimit {
    static let entryCount = 400
    static let cost = 256 * 1024 * 1024
}

@MainActor
final class ThumbnailImageCache {
    static let shared: ThumbnailImageCache = {
        let cache = ThumbnailImageCache(
            maximumEntryCount: ThumbnailImageCacheLimit.entryCount,
            maximumCost: ThumbnailImageCacheLimit.cost
        )
        cache.shrinksUnderMemoryPressure()
        return cache
    }()

    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private struct Entry {
        let image: NSImage
        let cost: Int
    }

    private let entryCapacity: Int
    private let costCapacity: Int
    private var entries: [URL: Entry] = [:]
    private var leastRecentlyUsedFirst: [URL] = []
    private var currentCost = 0

    init(
        maximumEntryCount: Int = ThumbnailImageCacheLimit.entryCount,
        maximumCost: Int = ThumbnailImageCacheLimit.cost
    ) {
        entryCapacity = max(maximumEntryCount, 1)
        costCapacity = max(maximumCost, 1)
    }

    var entryCount: Int { entries.count }
    var totalCost: Int { currentCost }

    func image(for url: URL) -> NSImage? {
        guard let entry = entries[url] else { return nil }
        markAsMostRecentlyUsed(url)
        return entry.image
    }

    func insert(_ image: NSImage, for url: URL) {
        insert(image, for: url, cost: Self.estimatedCost(of: image))
    }

    func insert(_ image: NSImage, for url: URL, cost: Int) {
        if let replaced = entries.removeValue(forKey: url) {
            currentCost = max(currentCost - replaced.cost, 0)
            leastRecentlyUsedFirst.removeAll { $0 == url }
        }

        let normalizedCost = max(cost, 1)
        entries[url] = Entry(image: image, cost: normalizedCost)
        leastRecentlyUsedFirst.append(url)
        currentCost = Self.saturatingAdd(currentCost, normalizedCost)
        trimToCapacity()
    }

    private func markAsMostRecentlyUsed(_ url: URL) {
        leastRecentlyUsedFirst.removeAll { $0 == url }
        leastRecentlyUsedFirst.append(url)
    }

    /// Drops the least recently used images until at most `cost` remains.
    func trim(toCost cost: Int) {
        trim(entryLimit: entryCapacity, costLimit: max(cost, 0))
    }

    /// The system asks apps to give memory back; covers are cheap to reload
    /// from disk, so half of them go, and all of them when it is critical.
    private func shrinksUnderMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            let isCritical = source?.data.contains(.critical) == true
            MainActor.assumeIsolated {
                guard let self else { return }
                self.trim(toCost: isCritical ? 0 : self.currentCost / 2)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func trimToCapacity() {
        trim(entryLimit: entryCapacity, costLimit: costCapacity)
    }

    private func trim(entryLimit: Int, costLimit: Int) {
        while entries.count > entryLimit || currentCost > costLimit {
            guard let oldestURL = leastRecentlyUsedFirst.first else { return }
            leastRecentlyUsedFirst.removeFirst()
            guard let removed = entries.removeValue(forKey: oldestURL) else { continue }
            currentCost = max(currentCost - removed.cost, 0)
        }
    }

    private static func estimatedCost(of image: NSImage) -> Int {
        if let representation = image.representations.max(by: {
            estimatedByteCount(width: $0.pixelsWide, height: $0.pixelsHigh)
                < estimatedByteCount(width: $1.pixelsWide, height: $1.pixelsHigh)
        }) {
            return estimatedByteCount(width: representation.pixelsWide, height: representation.pixelsHigh)
        }
        return estimatedByteCount(
            width: Int(image.size.width.rounded(.up)),
            height: Int(image.size.height.rounded(.up))
        )
    }

    private static func estimatedByteCount(width: Int, height: Int) -> Int {
        let pixels = max(width, 1).multipliedReportingOverflow(by: max(height, 1))
        guard !pixels.overflow else { return .max }
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
        return bytes.overflow ? .max : max(bytes.partialValue, 1)
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        lhs > Int.max - rhs ? .max : lhs + rhs
    }
}

/// AppKit objects are constructed in a utility-priority task and become
/// immutable before the main actor consumes them. This wrapper keeps that
/// narrow handoff explicit rather than making the cache itself cross-actor.
final class ThumbnailDecodedImage: @unchecked Sendable {
    let image: NSImage

    init(_ image: NSImage) {
        self.image = image
    }
}

enum ThumbnailImageLoader {
    private enum LoadingError: Error {
        case unsuccessfulResponse
        case unsupportedImage
        case noSource
    }

    /// Large enough for the workbench preview, while capping a decoded source
    /// image before it can consume memory proportional to the original asset.
    private static let maximumDecodedPixelSize = 640

    static func loadImage(for url: URL) async throws -> ThumbnailDecodedImage {
        let data = try await fetchData(for: url)
        try Task.checkCancellation()
        let decoded = await Task.detached(priority: .utility) {
            autoreleasepool {
                Self.downsampledImage(from: data).map(ThumbnailDecodedImage.init)
            }
        }.value
        guard let decoded else { throw LoadingError.unsupportedImage }
        return decoded
    }

    /// A cover for one view: the remote picture from disk or the network,
    /// otherwise a frame of the downloaded video. Both are kept on disk, so
    /// the next launch needs neither the network nor a decoder.
    static func loadCover(
        _ request: ThumbnailCoverRequest,
        diskCache: CoverDiskCache = .shared,
        frameLimiter: CoverWorkLimiter = .frames
    ) async throws -> ThumbnailDecodedImage {
        var remoteFailure: Error?
        if let remoteURL = request.remoteURL {
            do {
                return try await loadRemoteCover(remoteURL, diskCache: diskCache)
            } catch {
                try Task.checkCancellation()
                remoteFailure = error
            }
        }
        if let videoFileURL = request.videoFileURL {
            return try await loadVideoFrameCover(videoFileURL, diskCache: diskCache, limiter: frameLimiter)
        }
        throw remoteFailure ?? LoadingError.noSource
    }

    static func loadRemoteCover(_ url: URL, diskCache: CoverDiskCache) async throws -> ThumbnailDecodedImage {
        // A picture that is already a local file needs no second copy.
        guard !url.isFileURL else { return try await loadImage(for: url) }

        let key = CoverCacheKey.remote(url)
        if let cached = await decodedCover(fromCache: diskCache, key: key) { return cached }

        let data = try await fetchData(for: url)
        try Task.checkCancellation()
        let image = await Task.detached(priority: .utility) {
            autoreleasepool { Self.downsampledCGImage(from: data).map(ThumbnailCGImage.init) }
        }.value
        guard let image else { throw LoadingError.unsupportedImage }
        return await keep(image, in: diskCache, key: key)
    }

    static func loadVideoFrameCover(
        _ fileURL: URL,
        diskCache: CoverDiskCache,
        limiter: CoverWorkLimiter = .frames
    ) async throws -> ThumbnailDecodedImage {
        let modifiedAt = try await Task.detached(priority: .utility) {
            let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw LoadingError.noSource }
            return values.contentModificationDate ?? .distantPast
        }.value
        let key = CoverCacheKey.videoFrame(fileURL: fileURL, modifiedAt: modifiedAt)
        if let cached = await decodedCover(fromCache: diskCache, key: key) { return cached }
        // A file AVFoundation cannot read fails the same way every time; a
        // replaced file has a new key and is tried again.
        guard !FailedFrames.shared.contains(key) else { throw LoadingError.noSource }

        let frame: ThumbnailCGImage
        do {
            frame = try await limiter.run {
                ThumbnailCGImage(try await VideoFrameGenerator.frame(from: fileURL))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            FailedFrames.shared.insert(key)
            throw error
        }
        try Task.checkCancellation()
        return await keep(frame, in: diskCache, key: key)
    }

    private static func fetchData(for url: URL) async throws -> Data {
        if url.isFileURL {
            return try await Task.detached(priority: .utility) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        let (receivedData, response) = try await URLSession.shared.data(for: request)
        if let response = response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            throw LoadingError.unsuccessfulResponse
        }
        return receivedData
    }

    private static func decodedCover(fromCache diskCache: CoverDiskCache, key: String) async -> ThumbnailDecodedImage? {
        guard let data = await diskCache.data(for: key) else { return nil }
        return await Task.detached(priority: .utility) {
            autoreleasepool { Self.downsampledImage(from: data).map(ThumbnailDecodedImage.init) }
        }.value
    }

    /// Writes the cover to disk and hands back the image to draw.
    private static func keep(_ image: ThumbnailCGImage, in diskCache: CoverDiskCache, key: String) async -> ThumbnailDecodedImage {
        let encoded = await Task.detached(priority: .utility) {
            CoverImageCodec.encode(image.image)
        }.value
        if let encoded { await diskCache.store(encoded, for: key) }
        return ThumbnailDecodedImage(NSImage(cgImage: image.image, size: .zero))
    }

    private static func downsampledImage(from data: Data) -> NSImage? {
        downsampledCGImage(from: data).map { NSImage(cgImage: $0, size: .zero) }
    }

    private static func downsampledCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDecodedPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// `CGImage` is immutable; this only carries it across tasks.
struct ThumbnailCGImage: @unchecked Sendable {
    let image: CGImage

    init(_ image: CGImage) {
        self.image = image
    }
}
