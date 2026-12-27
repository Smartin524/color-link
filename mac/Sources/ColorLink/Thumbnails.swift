import AppKit
import ColorLinkCore
import SwiftUI

/// 解码好的缩略图：在后台线程解码（不卡滚动），按像素算内存，最多约 150 MB
enum ThumbImages {
    private static let memo: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 150 << 20
        return c
    }()

    static func cached(_ key: String) -> NSImage? { memo.object(forKey: key as NSString) }

    static func decode(_ data: Data, for key: String) async -> NSImage? {
        let cg = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
        guard let cg else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        memo.setObject(image, forKey: key as NSString, cost: cg.width * cg.height * 4)
        return image
    }
}

/// 一张缩略图，撑满所在的格子；已经下载到这台 Mac 的左上角有个小对勾。面板和相册共用
struct MediaThumb: View {
    let item: MediaItem
    let markSize: CGFloat
    @EnvironmentObject private var link: LinkController
    @State private var image: NSImage?

    var body: some View {
        let key = link.mediaKey(item)
        Color.gray.opacity(0.13)
            .overlay {
                // 滚回来的格子直接用内存里解码好的图，不闪、不重新解码
                if let image = image ?? ThumbImages.cached(key) {
                    Image(nsImage: image).resizable().scaledToFill()
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .topLeading) {
                if link.isDownloaded(item) { downloadedMark }
            }
            .task(id: key) {
                image = ThumbImages.cached(key)
                guard image == nil, let cache = link.thumbs else { return }
                let data = if let c = link.client { await cache.data(for: item, client: c) } else { cache.stored(item) }
                guard let data, let decoded = await ThumbImages.decode(data, for: key), !Task.isCancelled else { return }
                withAnimation(.easeIn(duration: 0.15)) { image = decoded }
            }
    }

    private var downloadedMark: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: markSize, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.45))
            .shadow(color: .black.opacity(0.3), radius: 1)
            .padding(4)
            .help("已下载到这台 Mac")
    }
}
