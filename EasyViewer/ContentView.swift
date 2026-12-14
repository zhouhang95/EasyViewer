//
//  ContentView.swift
//  EasyViewer
//
//  Created by ZhouHang on 2026/7/16.
//

import SwiftUI
import UniformTypeIdentifiers
import AppKit
import ImageIO
import Accelerate
import Vision

extension Notification.Name {
    static let easyViewerConvertCurrentFolderToJPG = Notification.Name("EasyViewerConvertCurrentFolderToJPG")
    static let easyViewerConvertCurrentFolderToHEIC = Notification.Name("EasyViewerConvertCurrentFolderToHEIC")
}

/// 已打开图片到窗口的映射：同一张图片只在一个窗口显示，重复打开时把原窗口置前。
/// 用弱引用持有窗口，窗口关闭后条目会在查询时自动清理。
final class OpenImageRegistry {
    static let shared = OpenImageRegistry()

    private final class WeakWindow {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    private let lock = NSLock()
    private var entries: [String: WeakWindow] = [:]

    static func canonicalKey(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// 该图片是否已在任意窗口打开（同时清理已失效的条目）。
    func isOpen(_ url: URL) -> Bool {
        let k = Self.canonicalKey(for: url)
        lock.lock()
        let holder = entries[k]
        let exists = holder?.window != nil
        if !exists { entries.removeValue(forKey: k) }
        lock.unlock()
        return exists
    }

    /// 查询图片已在哪个窗口打开（同时清理已失效的条目）。
    func window(for url: URL) -> NSWindow? {
        let k = Self.canonicalKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        let target = entries[k]?.window
        if target == nil { entries.removeValue(forKey: k) }
        return target
    }

    /// 把窗口置前并激活 App。
    func bringToFront(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    func register(_ url: URL, to window: NSWindow) {
        lock.lock()
        entries[Self.canonicalKey(for: url)] = WeakWindow(window)
        lock.unlock()
    }

    func unregister(_ url: URL, from window: NSWindow) {
        let k = Self.canonicalKey(for: url)
        lock.lock()
        if let holder = entries[k], holder.window === window || holder.window == nil {
            entries.removeValue(forKey: k)
        }
        lock.unlock()
    }
}

/// 转换过程的取消令牌：主线程设置取消，后台逐张检查后停止后续处理。
nonisolated final class ConversionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// 并发转换的计数与进度上报，锁内上报保证进度单调递增。
private nonisolated final class ConversionStats: @unchecked Sendable {
    enum Outcome {
        case converted, copied, skipped, failed
    }

    private let lock = NSLock()
    private let total: Int
    private let progress: @Sendable (Int, Int, String) -> Void
    private var completed = 0
    private var converted = 0
    private var copied = 0
    private var skipped = 0
    private var failed = 0

    init(total: Int, progress: @escaping @Sendable (Int, Int, String) -> Void) {
        self.total = total
        self.progress = progress
    }

    func finish(name: String, outcome: Outcome) {
        lock.lock()
        switch outcome {
        case .converted: converted += 1
        case .copied: copied += 1
        case .skipped: skipped += 1
        case .failed: failed += 1
        }
        completed += 1
        progress(completed, total, name)
        lock.unlock()
    }

    func snapshot() -> FolderJPGConverter.Summary {
        lock.lock()
        defer { lock.unlock() }
        return FolderJPGConverter.Summary(
            converted: converted, copied: copied, skipped: skipped, failed: failed
        )
    }
}

/// 同目录图片枚举与 JPG 批量转换共用同一份格式白名单。
private enum FolderJPGConverter {
    nonisolated static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "avif", "jxl", "heic", "heif", "hif"
    ]

    struct Summary: Sendable {
        let converted: Int
        let copied: Int
        let skipped: Int
        let failed: Int
    }

    struct ConversionError: Error, Sendable {
        let message: String
    }

    /// 输出目录与原文件夹同级，命名为 `<原文件夹名>_<suffix>`，避免污染原文件夹。
    nonisolated static func outputFolder(for folder: URL, suffix: String) -> URL {
        folder.deletingLastPathComponent()
            .appendingPathComponent(folder.lastPathComponent + "_" + suffix, isDirectory: true)
    }

    nonisolated static func convert(
        in folder: URL,
        progress: @escaping @Sendable (Int, Int, String) -> Void,
        cancellation: ConversionCancellation
    ) -> Result<Summary, ConversionError> {
        let manager = FileManager.default
        let jpegFolder = Self.outputFolder(for: folder, suffix: "jpeg")
        do {
            try manager.createDirectory(at: jpegFolder, withIntermediateDirectories: true, attributes: nil)
        } catch {
            return .failure(ConversionError(message: "创建 \(jpegFolder.lastPathComponent) 文件夹失败：\(error.localizedDescription)"))
        }

        let sources: [URL]
        do {
            let urls = try manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )
            sources = urls.filter { url in
                let ext = url.pathExtension.lowercased()
                guard FolderJPGConverter.supportedExtensions.contains(ext) else { return false }
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { lhs, rhs in
                lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }
        } catch {
            return .failure(ConversionError(message: "读取文件夹失败：\(error.localizedDescription)"))
        }

        progress(0, sources.count, "")
        let stats = ConversionStats(total: sources.count, progress: progress)
        DispatchQueue.concurrentPerform(iterations: sources.count) { index in
            guard !cancellation.isCancelled else { return }
            let fm = FileManager.default
            let source = sources[index]
            let ext = source.pathExtension.lowercased()
            let isOriginalJPEG = ext == "jpg" || ext == "jpeg"
            // 原有 JPEG 保留完整文件名（含 .jpeg 后缀）；其它格式统一输出为 .jpg。
            let targetName = isOriginalJPEG
                ? source.lastPathComponent
                : source.deletingPathExtension().lastPathComponent + ".jpg"
            let target = jpegFolder.appendingPathComponent(targetName)
            if fm.fileExists(atPath: target.path) {
                stats.finish(name: source.lastPathComponent, outcome: .skipped)
                return
            }
            if isOriginalJPEG {
                // 已经是 JPEG，直接复制，避免二次编码损失画质。
                do {
                    try fm.copyItem(at: source, to: target)
                    stats.finish(name: source.lastPathComponent, outcome: .copied)
                } catch {
                    stats.finish(name: source.lastPathComponent, outcome: .failed)
                }
                return
            }
            guard let image = orientedCGImage(from: source),
                  let destination = CGImageDestinationCreateWithURL(
                      target as CFURL, UTType.jpeg.identifier as CFString, 1, nil
                  ) else {
                stats.finish(name: source.lastPathComponent, outcome: .failed)
                return
            }
            CGImageDestinationAddImage(
                destination, image,
                [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
            )
            if CGImageDestinationFinalize(destination) {
                stats.finish(name: source.lastPathComponent, outcome: .converted)
            } else {
                try? fm.removeItem(at: target)
                stats.finish(name: source.lastPathComponent, outcome: .failed)
            }
        }
        return .success(stats.snapshot())
    }

    /// 与 HEIF 显示路径一致：按 EXIF 方向取主图，避免转换后照片躺倒。
    nonisolated static func orientedCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber else {
            return CGImageSourceCreateImageAtIndex(source, index, nil)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width.intValue, height.intValue)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, index, nil)
    }
}

/// 使用 ImageIO 把同目录图片转为 HEIC，输出到原文件夹同级的 `<原文件夹名>_heic` 文件夹。
private enum FolderHEICConverter {
    typealias Summary = FolderJPGConverter.Summary
    typealias ConversionError = FolderJPGConverter.ConversionError

    nonisolated private static let outputFolderName = "heic"
    nonisolated private static let heifExtensions: Set<String> = ["heic", "heif", "hif"]

    nonisolated static func convert(
        in folder: URL,
        progress: @escaping @Sendable (Int, Int, String) -> Void,
        cancellation: ConversionCancellation
    ) -> Result<Summary, ConversionError> {
        let manager = FileManager.default
        let heifFolder = FolderJPGConverter.outputFolder(for: folder, suffix: outputFolderName)
        do {
            try manager.createDirectory(at: heifFolder, withIntermediateDirectories: true, attributes: nil)
        } catch {
            return .failure(ConversionError(message: "创建 \(heifFolder.lastPathComponent) 文件夹失败：\(error.localizedDescription)"))
        }

        let sources: [URL]
        do {
            let urls = try manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )
            sources = urls.filter { url in
                let ext = url.pathExtension.lowercased()
                guard FolderJPGConverter.supportedExtensions.contains(ext) else { return false }
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { lhs, rhs in
                lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }
        } catch {
            return .failure(ConversionError(message: "读取文件夹失败：\(error.localizedDescription)"))
        }

        progress(0, sources.count, "")
        let stats = ConversionStats(total: sources.count, progress: progress)
        DispatchQueue.concurrentPerform(iterations: sources.count) { index in
            guard !cancellation.isCancelled else { return }
            let fm = FileManager.default
            let source = sources[index]
            let ext = source.pathExtension.lowercased()
            let isOriginalHEIF = heifExtensions.contains(ext)
            let targetName = isOriginalHEIF
                ? source.lastPathComponent
                : source.deletingPathExtension().lastPathComponent + ".heic"
            let target = heifFolder.appendingPathComponent(targetName)
            if fm.fileExists(atPath: target.path) {
                stats.finish(name: source.lastPathComponent, outcome: .skipped)
                return
            }
            if isOriginalHEIF {
                do {
                    try fm.copyItem(at: source, to: target)
                    stats.finish(name: source.lastPathComponent, outcome: .copied)
                } catch {
                    stats.finish(name: source.lastPathComponent, outcome: .failed)
                }
                return
            }
            guard let image = FolderJPGConverter.orientedCGImage(from: source),
                  let destination = CGImageDestinationCreateWithURL(
                      target as CFURL, UTType.heic.identifier as CFString, 1, nil
                  ) else {
                stats.finish(name: source.lastPathComponent, outcome: .failed)
                return
            }
            CGImageDestinationAddImage(
                destination, image,
                [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
            )
            if CGImageDestinationFinalize(destination) {
                stats.finish(name: source.lastPathComponent, outcome: .converted)
            } else {
                try? fm.removeItem(at: target)
                stats.finish(name: source.lastPathComponent, outcome: .failed)
            }
        }
        return .success(stats.snapshot())
    }
}

struct ContentView: View {
    @MainActor private static var hasWarmedUpFaceDetection = false

    private static let moveToTrashSound = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/dock/drag to trash.aif",
        byReference: true
    )

    @State private var droppedImage: NSImage?
    @State private var isTargeted = false
    @State private var currentURL: URL?
    @State private var folderImages: [URL] = []
    @State private var jumpsBetweenFolders = false
    @State private var deletionHistory: [TrashUndoBatch] = []
    @State private var showInfoPanel = false
    @State private var actualSize = false
    @State private var zoomAnchor: ZoomAnchor?
    @State private var showFocusPoints = false
    @State private var focusPoints: [CGPoint] = []
    @State private var resolvedFocusPoints: [CGPoint]?
    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var showsConversionDialog = false
    @State private var conversionDialogTitle = "转换图片为 JPG"
    @State private var conversionToken: ConversionCancellation?
    @State private var conversionCancelling = false
    @State private var conversionElapsed: TimeInterval = 0
    @State private var conversionTimerTask: Task<Void, Never>?
    @State private var conversionCompleted = 0
    @State private var conversionTotal = 0
    @State private var conversionCurrentName = ""
    @State private var conversionResultMessage: String?
    @State private var conversionErrorMessage: String?
    @State private var hostWindow: NSWindow?
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack {
            if let image = droppedImage {
                if actualSize {
                    // 1:1 像素显示，中键拖拽平移
                    PanScrollView(
                        image: image,
                        width: actualSizeWidth(image),
                        height: actualSizeHeight(image),
                        anchor: zoomAnchor,
                        focusPoints: showFocusPoints ? focusPoints : [],
                        onZoomOut: {
                            zoomAnchor = nil
                            actualSize = false
                        }
                    )
                } else {
                    FitImageView(image: image, focusPoints: showFocusPoints ? focusPoints : []) { anchor in
                        zoomAnchor = anchor
                        actualSize = true
                    }
                }
            } else {
                placeholderView
            }

            if showInfoPanel, !infoLines.isEmpty {
                infoPanel
            }

            if let toastMessage {
                VStack {
                    Spacer()
                    Text(toastMessage)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.78), in: Capsule())
                        .padding(.bottom, 28)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isTargeted ? Color.accentColor.opacity(0.1) : Color.clear)
        .overlay(
            Rectangle()
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                    lineWidth: isTargeted ? 3 : 1,
                    antialiased: true
                )
        )
        .overlay(
            FileDropZone(isTargeted: $isTargeted) { url in
                if !openImageIfNotAlreadyOpen(url, closeFreshWindowOnDuplicate: false) {
                    loadImage(from: url)
                }
            }
        )
        .background(WindowAccessor(window: $hostWindow))
        .onReceive(NotificationCenter.default.publisher(for: .easyViewerConvertCurrentFolderToJPG)) { note in
            // 多窗口时只处理菜单栏对应的前台窗口。
            guard (note.object as? NSWindow) === hostWindow else { return }
            convertCurrentFolderToJPG()
        }
        .onReceive(NotificationCenter.default.publisher(for: .easyViewerConvertCurrentFolderToHEIC)) { note in
            guard (note.object as? NSWindow) === hostWindow else { return }
            convertCurrentFolderToHEIC()
        }
        .background(
            CommandDeleteHandler(
                onCommandDelete: { moveCurrentImageToTrash() },
                onCommandUndo: { undoLastDeletion() }
            )
        )
        .background(
            CommandCopyHandler(
                onCommandCopy: { copyCurrentImageToPasteboard() },
                onOptionCommandCopy: { copyCurrentImagePathToPasteboard() }
            )
        )
        .background(
            InfoPanelMouseHandler {
                showInfoPanel.toggle()
            }
        )
        .background(
            MouseWheelNavigationHandler { delta in
                navigate(delta: delta > 0 ? 1 : -1)
            }
        )
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            navigate(delta: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            navigate(delta: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            navigate(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            navigate(delta: 1)
            return .handled
        }
        .onKeyPress(.pageUp) {
            navigate(delta: -1)
            return .handled
        }
        .onKeyPress(.pageDown) {
            navigate(delta: 1)
            return .handled
        }
        .onKeyPress("w") {
            navigate(delta: -1)
            return .handled
        }
        .onKeyPress("s") {
            navigate(delta: 1)
            return .handled
        }
        .onKeyPress("i") {
            showInfoPanel.toggle()
            return .handled
        }
        .onKeyPress("f") {
            toggleFocusPoints()
            return .handled
        }
        .onKeyPress(.tab) {
            jumpsBetweenFolders.toggle()
            showToast(jumpsBetweenFolders ? "文件夹跳转模式" : "文件夹循环模式")
            return .handled
        }
        .onKeyPress(.space) {
            toggleActualSize()
            return .handled
        }
        .onKeyPress(.escape) {
            if showsConversionDialog {
                if conversionResultMessage == nil && conversionErrorMessage == nil {
                    conversionCancelling = true
                    conversionToken?.cancel()
                }
            } else {
                NSApplication.shared.terminate(nil)
            }
            return .handled
        }
        .onAppear {
            isFocused = true
        }
        .onOpenURL { url in
            if !openImageIfNotAlreadyOpen(url, closeFreshWindowOnDuplicate: true) {
                loadImage(from: url)
            }
        }
        .onChange(of: currentURL) { oldURL, newURL in
            guard let window = hostWindow else { return }
            if let oldURL { OpenImageRegistry.shared.unregister(oldURL, from: window) }
            if let newURL { OpenImageRegistry.shared.register(newURL, to: window) }
        }
        .onChange(of: hostWindow) { _, newWindow in
            // hostWindow 由 WindowAccessor 异步写入，补注册以免漏掉首张图片。
            guard let newWindow, let url = currentURL else { return }
            OpenImageRegistry.shared.register(url, to: newWindow)
        }
        .sheet(isPresented: $showsConversionDialog) {
            VStack(alignment: .leading, spacing: 14) {
                Text(conversionDialogTitle)
                    .font(.headline)
                if let conversionErrorMessage {
                    Text(conversionErrorMessage)
                        .foregroundStyle(.red)
                } else if let conversionResultMessage {
                    Text(conversionResultMessage)
                } else {
                    Text(conversionCancelling
                         ? "正在取消…"
                         : (conversionTotal == 0 ? "准备转换…" : "正在处理：\(conversionCurrentName)"))
                    ProgressView(value: Double(conversionCompleted), total: Double(max(conversionTotal, 1)))
                    Text("\(conversionCompleted) / \(conversionTotal)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text("已用 \(formattedDuration(conversionElapsed))")
                        Spacer()
                        Text("预计总 \(conversionEstimateText)")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    if conversionResultMessage == nil && conversionErrorMessage == nil {
                        Button("取消") {
                            conversionCancelling = true
                            conversionToken?.cancel()
                        }
                    }
                    Button("确认") { showsConversionDialog = false }
                        .keyboardShortcut(.defaultAction)
                        .disabled(conversionResultMessage == nil && conversionErrorMessage == nil)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
        .interactiveDismissDisabled(conversionResultMessage == nil && conversionErrorMessage == nil)
        .navigationTitle(windowTitle)
    }

    private var windowTitle: String {
        guard let current = currentURL else { return "EasyViewer" }
        if folderImages.isEmpty {
            return "\(current.lastPathComponent) — \(current.deletingLastPathComponent().lastPathComponent)"
        }
        let index = (imageIndex(for: current).map { $0 + 1 }) ?? 0
        return "\(current.lastPathComponent) — (\(index) / \(folderImages.count)) — \(current.deletingLastPathComponent().lastPathComponent)"
    }

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(infoLines, id: \.self) { item in
                    GridRow {
                        Text(item.label)
                            .font(.system(.callout))
                        Text(item.value)
                            .font(.system(.title3, design: .monospaced))
                    }
                }
            }

            if let googleMapsURL {
                Button {
                    NSWorkspace.shared.open(googleMapsURL)
                } label: {
                    Label("在 Google 地图中打开", systemImage: "map")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 4)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 仅当图片含有完整 GPS 经纬度时生成 Google Maps 搜索链接。
    private var googleMapsURL: URL? {
        guard let url = currentURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let gps = properties["{GPS}"] as? [String: Any],
              var latitude = numberValue(gps["Latitude"]),
              var longitude = numberValue(gps["Longitude"]),
              latitude != 0, longitude != 0 else {
            return nil
        }

        switch (gps["LatitudeRef"] as? String)?.uppercased() {
        case "N": latitude = abs(latitude)
        case "S": latitude = -abs(latitude)
        default: break
        }
        switch (gps["LongitudeRef"] as? String)?.uppercased() {
        case "E": longitude = abs(longitude)
        case "W": longitude = -abs(longitude)
        default: break
        }

        var components = URLComponents(string: "https://www.google.com/maps/search/")
        components?.queryItems = [
            URLQueryItem(name: "api", value: "1"),
            URLQueryItem(name: "query", value: "\(latitude),\(longitude)")
        ]
        return components?.url
    }

    // 1:1 像素显示：实际像素 / 屏幕缩放因子（Retina 为 2）
    private func actualSizeWidth(_ image: NSImage) -> CGFloat {
        let rep = image.representations.first
        let pixels = rep?.pixelsWide ?? Int(image.size.width)
        let scale = NSScreen.main?.backingScaleFactor ?? 1
        return CGFloat(pixels) / scale
    }

    private func actualSizeHeight(_ image: NSImage) -> CGFloat {
        let rep = image.representations.first
        let pixels = rep?.pixelsHigh ?? Int(image.size.height)
        let scale = NSScreen.main?.backingScaleFactor ?? 1
        return CGFloat(pixels) / scale
    }

    // 浮层显示的信息行：尺寸 + EXIF（按指定顺序，缺字段跳过）
    private var infoLines: [InfoItem] {
        var lines: [InfoItem] = []
        if let image = droppedImage {
            let rep = image.representations.first
            let w = rep?.pixelsWide ?? Int(image.size.width)
            let h = rep?.pixelsHigh ?? Int(image.size.height)
            lines.append(InfoItem(label: "图片尺寸", value: "\(w) × \(h)"))
        }
        if let url = currentURL,
           let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            let value: String
            if fileSize >= 1_000_000 {
                value = String(format: "%.1f MB", Double(fileSize) / 1_000_000)
            } else {
                value = String(format: "%.1f KB", Double(fileSize) / 1_000)
            }
            lines.append(InfoItem(label: "图片大小", value: value))
        }
        lines.append(contentsOf: exifLines)
        return lines
    }

    // 读取 EXIF / 顶层 / GPS 属性，按固定顺序输出
    private var exifLines: [InfoItem] {
        guard let url = currentURL,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return [] }
        let exif = props["{Exif}"] as? [String: Any]
        let tiff = props["{TIFF}"] as? [String: Any]
        let gps = props["{GPS}"] as? [String: Any]
        let exifAux = props["{ExifAux}"] as? [String: Any]
        let xmpLens = CGImageSourceCopyMetadataAtIndex(src, 0, nil).flatMap {
            CGImageMetadataCopyStringValueWithPath($0, nil, "aux:Lens" as CFString) as String?
        }
        // print("[EasyViewer] props 所有 key: \(props.keys.sorted())")
        // print("[EasyViewer] {ExifAux} 所有 key: \(exifAux?.keys.sorted() ?? [])")
        // print("[EasyViewer] {Exif} 所有 key: \(exif?.keys.sorted() ?? [])")
        // print("[EasyViewer] {tiff} 所有 key: \(tiff?.keys.sorted() ?? [])")


        var lines: [InfoItem] = []
        // 相机品牌（在 {TIFF} 里）
        if let v = tiff?["Make"] as? String ?? props["Make"] as? String {
            lines.append(InfoItem(label: "相机品牌", value: v))
        }
        // 优先显示真实型号，仅在缺失时按原始像素尺寸推测。
        let cameraModel = CameraResolutionReference.displayModel(
            metadataModels: [tiff?["Model"] as? String, props["Model"] as? String],
            width: (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0,
            height: (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0
        )
        if let cameraModel {
            lines.append(InfoItem(label: "相机型号", value: cameraModel))
        }
        // 镜头品牌
        if let v = props["LensMake"] as? String ?? exif?["LensMake"] as? String {
            lines.append(InfoItem(label: "镜头品牌", value: v))
        }
        // 镜头型号（在 {Exif} 里）
        let exifLensModel = (exif?["LensModel"] as? String ?? props["LensModel"] as? String)
            .map { trimMetadataText($0.components(separatedBy: "|")[0]) }
        let hasLensModel = !(exifLensModel ?? "").isEmpty && exifLensModel != "----"
        if hasLensModel, let exifLensModel {
            lines.append(InfoItem(label: "镜头型号", value: exifLensModel))
        }
        // 型号缺失时才显示 Adobe XMP 镜头描述与镜头规格。
        if !hasLensModel, let v = xmpLens.map(trimMetadataText), !v.isEmpty, v != "----" {
            lines.append(InfoItem(label: "镜头描述", value: v))
        }
        // 镜头ID（在 {ExifAux} 里，可能是 Int 或其他类型）
        if let v = exifAux?["LensID"] {
            if String(describing: v) != "65535" {
                lines.append(InfoItem(label: "镜头ID", value: String(describing: v)))
            }
        }
        // 镜头规格
        if !hasLensModel,
           let v = (props["LensSpecification"] as? [Any]) ?? (exif?["LensSpecification"] as? [Any]), !v.isEmpty {
            lines.append(InfoItem(label: "镜头规格", value: formatLensSpec(v)))
        }
        // 创建时间使用 EXIF CreateDate（DateTimeDigitized）；ModifyDate 对应 TIFF DateTime。
        let createDate = (exif?["DateTimeDigitized"] as? String)
            ?? (exif?["DateTimeOriginal"] as? String)
            ?? (props["DateTime"] as? String)
        let modifyDate = tiff?["DateTime"] as? String
        if let createDate {
            lines.append(InfoItem(label: "创建时间", value: createDate))
        }
        if let modifyDate, modifyDate != createDate {
            lines.append(InfoItem(label: "修改时间", value: modifyDate))
        }
        // 曝光时间
        if let v = exif?["ExposureTime"] as? Double {
            if v > 0.0 {
                lines.append(InfoItem(label: "曝光时间", value: formatExposure(v)))
            }
        }
        // EXIF ExposureBiasValue (0x9204)，保留正负号，0 EV 也显示。
        if let bias = numberValue(exif?["ExposureBiasValue"]), bias.isFinite {
            lines.append(InfoItem(label: "曝光补偿", value: ExposureMetadata.compensation(bias)))
        }
        // 直接读取曝光程序，不根据快门、光圈或曝光补偿猜测自动/手动。
        if let program = (exif?["ExposureProgram"] as? NSNumber)?.intValue {
            let isSony = ((tiff?["Make"] as? String) ?? (props["Make"] as? String) ?? "")
                .lowercased().contains("sony")
            let value = program == 1 && isSony && sonyAutoISO(
                from: url, software: (tiff?["Software"] as? String) ?? "",
                model: (tiff?["Model"] as? String) ?? ""
            ) == true
                ? "ISO自动" : ExposureMetadata.program(program)
            lines.append(InfoItem(label: "曝光程序", value: value))
        }
        // 光圈值
        if let v = exif?["FNumber"] as? Double {
            if v > 0.0 {
                lines.append(InfoItem(label: "光圈值", value: String(format: "%.1f", v)))
            }

        }
        // ISO
        if let arr = exif?["ISOSpeedRatings"] as? [Any],
           let iso = arr.first as? Int {
            if iso > 0 {
                lines.append(InfoItem(label: "ISO", value: "\(iso)"))
            }
        } else if let v = exif?["ISOSpeed"] as? Int {
            if v > 0 {
                lines.append(InfoItem(label: "ISO", value: "\(v)"))
            }
        }
        // 闪光灯：bit0=1 表示触发
        if let v = exif?["Flash"] as? Int {
            lines.append(InfoItem(label: "闪光灯", value: (v & 0x01) != 0 ? "触发" : "未触发"))
        }
        // 焦距
        if let v = exif?["FocalLength"] as? Double {
            if v > 0.0 {
                lines.append(InfoItem(label: "焦距", value: "\(Int(v)) mm"))
            }

        }
        // 仅在与实际焦距不同时显示 35mm 等效焦距。
        if let focalLength = numberValue(exif?["FocalLength"]),
           let equivalentFocalLength = numberValue(exif?["FocalLenIn35mmFilm"]),
           focalLength > 0, equivalentFocalLength > 0,
           abs(equivalentFocalLength - focalLength) >= 1 {
            lines.append(InfoItem(
                label: "等效焦距",
                value: "\(trimNumber(equivalentFocalLength)) mm"
            ))
        }
        // Sony 将对焦位置保存在 MakerNote 的加密 Tag9402 中。FocusDistance2 是
        // ExifTool 基于该位置与 35mm 等效焦距计算出的组合字段，不是标准 EXIF 标签。
        let lensModel = trimMetadataText(
            (exif?["LensModel"] as? String) ?? (props["LensModel"] as? String) ?? ""
        )
        let hidesFocusDistance = lensModel.lowercased().hasPrefix("7artisans")
        let focalLength35mm = numberValue(exif?["FocalLenIn35mmFilm"])
            ?? numberValue(exif?["FocalLength"])
        let cameraMake = ((tiff?["Make"] as? String) ?? (props["Make"] as? String) ?? "").lowercased()
        let nikonMaker = props["{MakerNikon}"] as? [String: Any]
        let focusDistance: Double?
        if cameraMake.contains("nikon") {
            let serialNumber = numberValue(exif?["BodySerialNumber"])
                ?? numberValue(exifAux?["SerialNumber"])
            let shutterCount = numberValue(nikonMaker?["ShutterCount"])
            focusDistance = nikonFocusDistance(from: url, serialNumber: serialNumber, shutterCount: shutterCount)
        } else if let focalLength35mm {
            focusDistance = sonyFocusDistance2(from: url, focalLength35mm: focalLength35mm)
        } else {
            focusDistance = nil
        }
        if !hidesFocusDistance, let focusDistance, !focusDistance.isInfinite {
            lines.append(InfoItem(label: "对焦距离", value: String(format: "%.2f m", focusDistance)))
        }
        // Sony 将色温和 CreativeStyle 存储在 MakerNote 中，ImageIO 不会将其公开为属性。
        if cameraMake.contains("sony") {
            if let colorTemperature = sonyMakerNoteValue(from: url, tag: 0xb021) {
                let value = ColorTemperatureMetadata.display(
                    temperature: colorTemperature,
                    lightSource: (exif?["LightSource"] as? NSNumber)?.intValue
                )
                lines.append(InfoItem(label: "色温", value: value))
            }
            if let creativeStyle = sonyMakerNoteString(from: url, tag: 0xb020) {
                let value = creativeStyle.caseInsensitiveCompare("Off") == .orderedSame ? "图片配置文件" : creativeStyle
                lines.append(InfoItem(label: "创意外观", value: value))
            }
        }
        if cameraMake.contains("panasonic") {
            if let colorTemperature = panasonicMakerNoteValue(from: url, tag: 0x0044), colorTemperature > 0 {
                lines.append(InfoItem(label: "色温", value: "\(colorTemperature) K"))
            }
            if let photoStyle = panasonicMakerNoteValue(from: url, tag: 0x0089) {
                lines.append(InfoItem(label: "照片风格", value: panasonicPhotoStyleName(photoStyle)))
            }
        }
        // 任一坐标为 0 时视为无效 GPS，不显示经纬度。
        if let latitude = numberValue(gps?["Latitude"]),
           let longitude = numberValue(gps?["Longitude"]),
           latitude != 0, longitude != 0 {
            let latitudeRef = gps?["LatitudeRef"] as? String ?? ""
            let longitudeRef = gps?["LongitudeRef"] as? String ?? ""
            lines.append(InfoItem(label: "纬度", value: "\(latitude)\(latitudeRef)"))
            lines.append(InfoItem(label: "经度", value: "\(longitude)\(longitudeRef)"))
        }
        return lines
    }

    // 镜头规格：[最短焦, 最长焦, 最大光圈(短焦), 最大光圈(长焦)]
    private func formatLensSpec(_ spec: [Any]) -> String {
        let nums = spec.compactMap { ($0 as? Double) ?? ($0 as? Int).map(Double.init) }
        guard nums.count == 4 else {
            return spec.map { String(describing: $0) }.joined(separator: " / ")
        }
        // 定焦镜头（最短=最长）不显示变焦范围
        let focal = nums[0] == nums[1] ? "\(Int(nums[0]))mm" : "\(Int(nums[0]))-\(Int(nums[1]))mm"
        guard nums[2] > 0, nums[3] > 0 else { return focal }
        let aMin = String(format: "%.1f", nums[2])
        let aMax = String(format: "%.1f", nums[3])
        let aperture = nums[2] == nums[3] ? "F\(aMin)" : "F\(aMin)-\(aMax)"
        return "\(focal) \(aperture)"
    }

    private func formatExposure(_ t: Double) -> String {
        if t < 1 && t > 0 {
            return "1/\(Int((1.0 / t).rounded())) s"
        }
        return "\(trimNumber(t)) s"
    }

    private func trimNumber(_ v: Double) -> String {
        v == v.rounded() ? "\(Int(v))" : "\(v)"
    }

    private func trimMetadataText(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func toggleFocusPoints() {
        showFocusPoints.toggle()
        refreshFocusPoints()
    }

    /// 对焦框开关属于当前窗口；图片切换时仅更新该图的点位数据。
    private func refreshFocusPoints() {
        focusPoints = showFocusPoints
            ? (currentURL.flatMap(focusPoints(from:)) ?? [])
            : []
    }

    private func toggleActualSize() {
        guard !actualSize else {
            zoomAnchor = nil
            actualSize = false
            return
        }
        zoomAnchor = currentURL.flatMap(focusPointAnchor(for:))
        actualSize = true
    }

    /// Sony 的 MakerNote Y 坐标以图片顶部为原点，NSView 以底部为原点。
    private func focusPointAnchor(for url: URL) -> ZoomAnchor? {
        let points = focusPoints(from: url)
        guard !points.isEmpty else { return nil }
        let averageX = points.map(\.x).reduce(0, +) / CGFloat(points.count)
        let averageY = points.map(\.y).reduce(0, +) / CGFloat(points.count)
        return ZoomAnchor(
            imageFraction: CGPoint(x: averageX, y: 1 - averageY),
            viewFraction: CGPoint(x: 0.5, y: 0.5)
        )
    }

    /// 读取 Sony MakerNote 中的已使用对焦点，返回图片内的归一化坐标。
    private func sonyFocusPoints(from url: URL) -> [CGPoint]? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let orientation = imageOrientation(from: url)
        let tiffStart = exifRange.upperBound

        // FocusLocation（Tag2027）是基于整张照片像素尺寸的坐标。部分较新的机型会在
        // Tag202A 中写入与其焦平面区域尺寸不一致的 Y 坐标；优先使用前者可准确对应
        // 相机回放时显示的对焦位置。
        if let points = sonyFocusLocation(in: imageData, tiffStart: tiffStart) {
            return orientFocusPoints(points, orientation: orientation)
        }

        // 没有 FocusLocation 时，回退到 Tag202A 的焦平面对焦区域坐标。
        let marker = Data([0x2a, 0x20, 0x07, 0x00]) // Sony Tag202a, UNDEFINED
        var searchStart = tiffStart
        while let entryRange = imageData.range(of: marker, options: [], in: searchStart..<imageData.endIndex) {
            let entry = entryRange.lowerBound
            guard let byteCount = littleEndianUInt32(in: imageData, at: entry + 4),
                  let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8),
                  byteCount >= 6 else { return nil }
            let dataStart = tiffStart + Int(relativeOffset)
            let dataEnd = dataStart + Int(byteCount)
            guard dataStart >= tiffStart, dataEnd <= imageData.count else {
                searchStart = entry + 1
                continue
            }
            let pointCount = imageData[dataStart + 1]
            guard let areaWidth = littleEndianUInt16(in: imageData, at: dataStart + 2),
                  let areaHeight = littleEndianUInt16(in: imageData, at: dataStart + 4),
                  areaWidth > 0, areaHeight > 0 else { return nil }

            let availableCount = min(Int(pointCount), (Int(byteCount) - 6) / 4)
            let points = (0..<availableCount).compactMap { index -> CGPoint? in
                let offset = dataStart + 6 + index * 4
                guard let x = littleEndianUInt16(in: imageData, at: offset),
                      let y = littleEndianUInt16(in: imageData, at: offset + 2),
                      x != UInt16.max, y != UInt16.max else { return nil }
                return CGPoint(x: CGFloat(x) / CGFloat(areaWidth), y: CGFloat(y) / CGFloat(areaHeight))
            }
            if !points.isEmpty { return orientFocusPoints(points, orientation: orientation) }
            break // 跟踪/眼部 AF 不会写入静态点列表，改用 FocusLocation。
        }
        return nil
    }

    private func focusPoints(from url: URL) -> [CGPoint] {
        if let resolvedFocusPoints { return resolvedFocusPoints }
        let points: [CGPoint]
        if let recorded = recordedFocusPoints(from: url), !recorded.isEmpty {
            points = recorded
        } else {
            points = nearestFaceFocusPoint(from: url).map { [$0] } ?? []
        }
        resolvedFocusPoints = points
        return points
    }

    private func nearestFaceFocusPoint(from url: URL) -> CGPoint? {
        // 在已应用 EXIF 方向的缩略图上检测，竖中轴线与显示方向一致。
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(
                  source, CGImageSourceGetPrimaryImageIndex(source), [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 1600
                  ] as CFDictionary
              ) else { return nil }
        let request = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }

        // 多张脸时取置信度最高的，而不是最靠近画面中心的那张。
        let face = request.results?.max {
            $0.confidence < $1.confidence
        }
        guard let bounds = face?.boundingBox else { return nil }
        // Vision 的原点在左下，现有对焦点坐标的原点在左上。
        return CGPoint(x: bounds.midX, y: 1 - bounds.maxY + bounds.height / 3)
    }

    /// 读取目前支持的相机对焦点，坐标已转换为图片显示方向。
    private func recordedFocusPoints(from url: URL) -> [CGPoint]? {
        let make = cameraMake(from: url)
        if make.contains("panasonic") { return panasonicFocusPoints(from: url) }
        if make.contains("nikon") { return nikonFocusPoints(from: url) }
        if make.contains("canon") { return canonFocusPoints(from: url) }
        return fujifilmFocusPoints(from: url) ?? sonyFocusPoints(from: url)
    }

    private func cameraMake(from url: URL) -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return ""
        }
        let tiff = properties["{TIFF}"] as? [String: Any]
        return ((tiff?["Make"] as? String) ?? (properties["Make"] as? String) ?? "").lowercased()
    }

    /// Panasonic 将主 AF 区中心以 0 到 1 的归一化坐标写入 MakerNote Tag 0x004d。
    private func panasonicFocusPoints(from url: URL) -> [CGPoint]? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound
        let marker = Data([0x4d, 0x00, 0x05, 0x00, 0x02, 0x00, 0x00, 0x00])
        var searchStart = tiffStart
        while let range = imageData.range(of: marker, options: [], in: searchStart..<imageData.endIndex) {
            let entry = range.lowerBound
            guard let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8) else {
                searchStart = range.upperBound
                continue
            }
            let dataStart = tiffStart + Int(relativeOffset)
            guard dataStart >= tiffStart,
                  dataStart + 16 <= imageData.endIndex,
                  let xNumerator = littleEndianUInt32(in: imageData, at: dataStart),
                  let xDenominator = littleEndianUInt32(in: imageData, at: dataStart + 4),
                  let yNumerator = littleEndianUInt32(in: imageData, at: dataStart + 8),
                  let yDenominator = littleEndianUInt32(in: imageData, at: dataStart + 12),
                  xDenominator > 0, yDenominator > 0 else {
                searchStart = range.upperBound
                continue
            }
            let point = CGPoint(
                x: CGFloat(Double(xNumerator) / Double(xDenominator)),
                y: CGFloat(Double(yNumerator) / Double(yDenominator))
            )
            guard (0...1).contains(point.x), (0...1).contains(point.y) else {
                searchStart = range.upperBound
                continue
            }
            return orientFocusPoints([point], orientation: imageOrientation(from: url))
        }
        return nil
    }

    /// Panasonic 将多个拍摄参数作为 SHORT 值存放在 MakerNote IFD 中。
    private func panasonicMakerNoteValue(from url: URL, tag: UInt16) -> UInt16? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound
        let marker = Data([
            UInt8(tag & 0xff), UInt8(tag >> 8),
            0x03, 0x00, // SHORT
            0x01, 0x00, 0x00, 0x00 // 单个值
        ])
        guard let entryRange = imageData.range(of: marker, options: [], in: tiffStart..<imageData.endIndex) else {
            return nil
        }
        return littleEndianUInt16(in: imageData, at: entryRange.lowerBound + 8)
    }

    private func panasonicPhotoStyleName(_ value: UInt16) -> String {
        let names: [UInt16: String] = [
            0: "Auto", 1: "Standard", 2: "Vivid", 3: "Natural",
            4: "Monochrome", 5: "Scenery", 6: "Portrait", 8: "Cinelike D",
            9: "Cinelike V", 11: "L. Monochrome", 12: "Like709",
            15: "L. Monochrome D", 17: "V-Log", 18: "Cinelike D2"
        ]
        return names[value] ?? "Unknown (\(value))"
    }

    /// Canon EOS R 系列的 AFInfo2（MakerNote Tag 0x0026）保存了有效对焦点坐标与对焦状态位图。
    private func canonFocusPoints(from url: URL) -> [CGPoint]? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound
        let marker = Data([0x26, 0x00, 0x03, 0x00]) // CanonAFInfo2, SHORT
        var searchStart = tiffStart
        while let range = imageData.range(of: marker, options: [], in: searchStart..<imageData.endIndex) {
            let entry = range.lowerBound
            guard let valueCount = littleEndianUInt32(in: imageData, at: entry + 4),
                  let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8),
                  valueCount >= 16 else {
                searchStart = range.upperBound
                continue
            }
            let dataStart = tiffStart + Int(relativeOffset)
            let dataEnd = dataStart + Int(valueCount) * 2
            guard dataStart >= tiffStart, dataEnd <= imageData.endIndex,
                  let pointCount = littleEndianUInt16(in: imageData, at: dataStart + 4),
                  let validPointCount = littleEndianUInt16(in: imageData, at: dataStart + 6),
                  let imageWidth = littleEndianUInt16(in: imageData, at: dataStart + 12),
                  let imageHeight = littleEndianUInt16(in: imageData, at: dataStart + 14),
                  pointCount > 0, pointCount <= 5000,
                  validPointCount > 0, imageWidth > 0, imageHeight > 0 else {
                searchStart = range.upperBound
                continue
            }

            let count = Int(pointCount)
            let pointLimit = min(Int(validPointCount), count)
            let widthsOffset = dataStart + 16
            let heightsOffset = widthsOffset + count * 2
            let xOffset = heightsOffset + count * 2
            let yOffset = xOffset + count * 2
            let focusBitsOffset = yOffset + count * 2
            let focusBitsSize = ((count + 15) / 16) * 2
            guard focusBitsOffset + focusBitsSize <= dataEnd else {
                searchStart = range.upperBound
                continue
            }

            let focusedPoints = (0..<pointLimit).compactMap { index -> CGPoint? in
                guard let width = littleEndianInt16(in: imageData, at: widthsOffset + index * 2),
                      let height = littleEndianInt16(in: imageData, at: heightsOffset + index * 2),
                      let x = littleEndianInt16(in: imageData, at: xOffset + index * 2),
                      let y = littleEndianInt16(in: imageData, at: yOffset + index * 2),
                      width > 0, height > 0,
                      let word = littleEndianUInt16(in: imageData, at: focusBitsOffset + (index / 16) * 2),
                      (word & (UInt16(1) << UInt16(index % 16))) != 0 else {
                    return nil
                }
                // Canon EOS 的 AF 坐标以画面中心为原点，Y 轴向上为正。
                return CGPoint(
                    x: 0.5 + CGFloat(x) / CGFloat(imageWidth),
                    y: 0.5 - CGFloat(y) / CGFloat(imageHeight)
                )
            }
            if !focusedPoints.isEmpty {
                return orientFocusPoints(focusedPoints, orientation: imageOrientation(from: url))
            }
            searchStart = range.upperBound
        }
        return nil
    }

    /// Fujifilm 将已使用的对焦点像素坐标保存在 MakerNote Tag 0x1023（FocusPixel）。
    private func fujifilmFocusPoints(from url: URL) -> [CGPoint]? {
        guard let imageData = try? Data(contentsOf: url),
              imageData.range(of: Data("FUJIFILM".utf8)) != nil,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let imageWidth = numberValue(properties["PixelWidth"]),
              let imageHeight = numberValue(properties["PixelHeight"]),
              imageWidth > 0, imageHeight > 0 else {
            return nil
        }
        let marker = Data([0x23, 0x10, 0x03, 0x00, 0x02, 0x00, 0x00, 0x00])
        guard let range = imageData.range(of: marker) else { return nil }
        let entry = range.lowerBound
        guard let pointX = littleEndianUInt16(in: imageData, at: entry + 8),
              let pointY = littleEndianUInt16(in: imageData, at: entry + 10),
              Double(pointX) < imageWidth, Double(pointY) < imageHeight else {
            return nil
        }
        let point = CGPoint(
            x: CGFloat(Double(pointX) / imageWidth),
            y: CGFloat(Double(pointY) / imageHeight)
        )
        return orientFocusPoints([point], orientation: imageOrientation(from: url))
    }

    /// Nikon Z（Expeed 6，AFInfo2 03xx）将 AF 区域中心保存为相对 AF 图像的像素坐标。
    private func nikonFocusPoints(from url: URL) -> [CGPoint]? {
        guard let imageData = try? Data(contentsOf: url),
              imageData.range(of: Data("Nikon\0".utf8)) != nil else { return nil }

        for version in [Data("0300".utf8), Data("0301".utf8)] {
            var searchStart = imageData.startIndex
            while let range = imageData.range(of: version, options: [], in: searchStart..<imageData.endIndex) {
                let dataStart = range.lowerBound
                let dataEnd = dataStart + 0x36
                guard dataEnd <= imageData.endIndex,
                      imageData[dataStart + 7] == 1,
                      let imageWidth = littleEndianUInt16(in: imageData, at: dataStart + 0x2a),
                      let imageHeight = littleEndianUInt16(in: imageData, at: dataStart + 0x2c),
                      let pointX = littleEndianUInt16(in: imageData, at: dataStart + 0x2e),
                      let pointY = littleEndianUInt16(in: imageData, at: dataStart + 0x30),
                      imageWidth > 0, imageHeight > 0,
                      pointX < imageWidth, pointY < imageHeight else {
                    searchStart = range.upperBound
                    continue
                }
                let point = CGPoint(
                    x: CGFloat(pointX) / CGFloat(imageWidth),
                    y: CGFloat(pointY) / CGFloat(imageHeight)
                )
                return orientFocusPoints([point], orientation: imageOrientation(from: url))
            }
        }
        return nil
    }

    private func imageOrientation(from url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return 1
        }
        return Int(numberValue(properties["Orientation"]) ?? 1)
    }

    /// Sony 的 AF 坐标基于原始像素方向，需转换到 AppKit 实际显示的 EXIF 方向。
    private func orientFocusPoints(_ points: [CGPoint], orientation: Int) -> [CGPoint] {
        points.map { point in
            switch orientation {
            case 2: return CGPoint(x: 1 - point.x, y: point.y)
            case 3: return CGPoint(x: 1 - point.x, y: 1 - point.y)
            case 4: return CGPoint(x: point.x, y: 1 - point.y)
            case 5: return CGPoint(x: point.y, y: point.x)
            case 6: return CGPoint(x: 1 - point.y, y: point.x)
            case 7: return CGPoint(x: 1 - point.y, y: 1 - point.x)
            case 8: return CGPoint(x: point.y, y: 1 - point.x)
            default: return point
            }
        }
    }

    /// AF Tracking / Eye AF 的回退位置：宽、高、对焦点 X、对焦点 Y。
    private func sonyFocusLocation(in imageData: Data, tiffStart: Int) -> [CGPoint]? {
        let marker = Data([0x27, 0x20, 0x03, 0x00]) // Sony FocusLocation, SHORT[4]
        guard let entryRange = imageData.range(of: marker, options: [], in: tiffStart..<imageData.endIndex) else {
            return nil
        }
        let entry = entryRange.lowerBound
        guard let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8) else { return nil }
        let dataStart = tiffStart + Int(relativeOffset)
        guard let imageWidth = littleEndianUInt16(in: imageData, at: dataStart),
              let imageHeight = littleEndianUInt16(in: imageData, at: dataStart + 2),
              let pointX = littleEndianUInt16(in: imageData, at: dataStart + 4),
              let pointY = littleEndianUInt16(in: imageData, at: dataStart + 6),
              imageWidth > 0, imageHeight > 0,
              pointX != UInt16.max, pointY != UInt16.max else { return nil }
        return [CGPoint(x: CGFloat(pointX) / CGFloat(imageWidth), y: CGFloat(pointY) / CGFloat(imageHeight))]
    }

    private func numberValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    /// Nikon Z 系列的 FocusDistance 位于加密的 LensData0801 中。
    private func nikonFocusDistance(from url: URL, serialNumber: Double?, shutterCount: Double?) -> Double? {
        guard let serialNumber, let shutterCount,
              let imageData = try? Data(contentsOf: url) else { return nil }

        let marker = Data("0801".utf8)
        let searchStart = imageData.startIndex
        while let range = imageData.range(of: marker, options: [], in: searchStart..<imageData.endIndex) {
            let dataStart = range.lowerBound
            let dataEnd = dataStart + 108
            guard dataEnd <= imageData.endIndex else { return nil }

            var lensData = Array(imageData[dataStart..<dataEnd])
            nikonDecrypt(&lensData, serialNumber: UInt32(serialNumber), shutterCount: UInt32(shutterCount))
            // LensData0801 的 0x58 在无限远时为 0。
            if lensData[0x58] == 0 { return .infinity }
            let rawDistance = UInt16(lensData[0x4e]) | UInt16(lensData[0x4f]) << 8
            let distanceValue = Double(rawDistance) / 256.0
            guard rawDistance > 0 else { return nil }
            return pow(2.0, (distanceValue - 80.0) / 12.0)
        }
        return nil
    }

    private func nikonDecrypt(_ bytes: inout [UInt8], serialNumber: UInt32, shutterCount: UInt32) {
        let xlat = nikonTranslationTable
        let serialKey = Int(serialNumber & 0xff)
        let countKey = Int((shutterCount & 0xff) ^ ((shutterCount >> 8) & 0xff)
            ^ ((shutterCount >> 16) & 0xff) ^ ((shutterCount >> 24) & 0xff))
        let ci = Int(xlat[serialKey])
        var cj = Int(xlat[256 + countKey])
        var ck = 0x60
        for index in 4..<bytes.count {
            cj = (cj + ci * ck) & 0xff
            ck = (ck + 1) & 0xff
            bytes[index] ^= UInt8(cj)
        }
    }

    private var nikonTranslationTable: [UInt8] {
        let hex = "c1bf6d0d59c5139d83616b4fc77f3d3d5359e3c7e92f95a7951fdf7f2b29c70ddf07ef71893d133d3b13fb0d89c1651fb30d6b29e3fbefa36b477f9535a7474fc7f1599535112961f13db32b0d4389c19d9d8965f1e9dfbf3d7f5397e5e995171d3d8bfbc7e367a707f171a753b52989e52ba71729e94fc5656d6bef0d89492fb34353651d49a3138959ef6bef651d0b5913e34f9db329432b071d95595947fbe5e961472f357f177fef7f959571d3a30b71a3ad0b3bb5fba3bf4f831dade92f7165a3e507353d0db5e9e5473b9def35a3bfb3df53d397534971073561712f432f11df1797fb953b7f6bd325bfadc7c5c5b58bef2fd3076b25499525496d71c7a7bcc9ad91df85e5d478d517467c294c4d03e925681186b3bdf76f6122a226342abe1e4614689d4418c240f47e5f1bad0b94b667b40be1ea959c66dce75d6c05dad5df7aeff6db1f824cc06847a1bdee3950564adddfa5f8c6daca90ca01429d8b0c7343750594de24b38034e52cdc9b3fca3345d0db5ff552c321dae222726b3ed05ba8878c065d0fdd091993d0b9fc8b0f8460331c9b45f1f0a3943a1277334d4478283c9efd655716946bfb59d0c82236dbd2639843a1048786f7a626bbd6594dbf6a2eaa2befe678b64ee02fdc7cbe5719327e2ad0b8ba29003c527da8493b2deb2549faa3aa39a7c5a7501136fbc6674af5a512657eb0dfaf4eb3617f2f"
        return stride(from: 0, to: hex.count, by: 2).compactMap {
            UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)
        }
    }

    /// 读取 Sony MakerNote Tag 0x9402 中的 FocusPosition2（偏移 0x2d），并采用
    /// ExifTool 的 FocusDistance2 换算公式。仅适用于包含该 Sony 标签的 JPEG 文件。
    private func sonyFocusDistance2(from url: URL, focalLength35mm: Double) -> Double? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound

        // 在 Sony MakerNote IFD 中定位 Tag9402：tag=0x9402, type=UNDEFINED。
        let marker = Data([0x02, 0x94, 0x07, 0x00])
        var searchStart = tiffStart
        while let entryRange = imageData.range(of: marker, options: [], in: searchStart..<imageData.endIndex) {
            let entry = entryRange.lowerBound
            guard let byteCount = littleEndianUInt32(in: imageData, at: entry + 4),
                  let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8),
                  byteCount >= 46 else { return nil }
            let dataStart = tiffStart + Int(relativeOffset)
            let dataEnd = dataStart + Int(byteCount)
            guard dataStart >= tiffStart, dataEnd <= imageData.count else {
                searchStart = entry + 1
                continue
            }

            let position = Int(sonyDecipherByte(imageData[dataStart + 45])) // Tag9402 的 FocusPosition2
            guard position > 0 else { return nil }
            if position >= 255 { return .infinity }
            return (pow(2.0, Double(position) / 16.0 - 5.0) + 1.0) * focalLength35mm / 1000.0
        }
        return nil
    }

    /// Sony Tag9401 的 ISOInfo：按 ExifTool Sony.pm 的版本偏移读取。
    /// 仅确认 ISOSetting=0 时返回自动；不支持的结构返回 nil，不推测。
    private func sonyAutoISO(from url: URL, software: String, model: String) -> Bool? {
        guard let data = try? Data(contentsOf: url),
              let exifRange = data.range(of: Data([0x45, 0x78, 0x69, 0x66, 0, 0])) else { return nil }
        let base = exifRange.upperBound
        guard littleEndianUInt32(in: data, at: base) == 0x002a4949 else { return nil }
        func entry(_ tag: UInt16, inIFD offset: Int) -> Int? {
            guard let count = littleEndianUInt16(in: data, at: offset),
                  offset >= base, offset + 2 + Int(count) * 12 <= data.count else { return nil }
            for index in 0..<Int(count) {
                let position = offset + 2 + index * 12
                if littleEndianUInt16(in: data, at: position) == tag { return position }
            }
            return nil
        }
        guard let rootOffset = littleEndianUInt32(in: data, at: base + 4),
              let exifEntry = entry(0x8769, inIFD: base + Int(rootOffset)),
              let exifOffset = littleEndianUInt32(in: data, at: exifEntry + 8),
              let makerEntry = entry(0x927c, inIFD: base + Int(exifOffset)),
              let makerOffset = littleEndianUInt32(in: data, at: makerEntry + 8) else { return nil }
        let makerStart = base + Int(makerOffset)
        guard makerStart + 12 <= data.count,
              data.subdata(in: makerStart..<(makerStart + 8)) == Data("SONY DSC".utf8),
              let tagEntry = entry(0x9401, inIFD: makerStart + 12),
              littleEndianUInt16(in: data, at: tagEntry + 2) == 7,
              let count = littleEndianUInt32(in: data, at: tagEntry + 4), count > 0,
              let offset = littleEndianUInt32(in: data, at: tagEntry + 8) else { return nil }
        let start = base + Int(offset)
        guard start >= base, start + Int(count) <= data.count else { return nil }
        let version = Int(sonyDecipherByte(data[start]))
        let isoOffset: Int
        switch version {
        case 181: isoOffset = 0x03e2
        case 185, 186, 187: isoOffset = 0x03f4
        case 178: isoOffset = 0x044e
        case 198: isoOffset = 0x0453
        case 148: isoOffset = 0x0498
        case 167:
            isoOffset = software.hasPrefix("ILCE-7M4 v2") || software.hasPrefix("ILCE-7M4 v3") ? 0x049e : 0x049d
        case 160, 164:
            isoOffset = version == 164 && software.hasPrefix("ILCE-1 v2") ? 0x04a2 : 0x04a1
        case 152, 154: isoOffset = 0x04a2
        case 155: isoOffset = model.hasPrefix("ZV-1M2") ? 0x04ba : 0x04a2
        case 144, 146: isoOffset = 0x059d
        case 68: isoOffset = 0x0634
        case 73, 74: isoOffset = 0x0636
        case 78: isoOffset = 0x064c
        case 90: isoOffset = 0x0653
        case 93, 94: isoOffset = 0x0678
        case 100, 103: isoOffset = 0x06b8
        case 124, 125: isoOffset = 0x06de
        case 127, 128, 130: isoOffset = 0x06e7
        default: return nil
        }
        guard isoOffset + 5 <= Int(count) else { return nil }
        return sonyDecipherByte(data[start + isoOffset]) == 0
    }

    /// 读取 Sony MakerNote 中以 ASCII 形式保存的标签值。
    private func sonyMakerNoteString(from url: URL, tag: UInt16) -> String? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound
        let marker = Data([
            UInt8(tag & 0xff), UInt8(tag >> 8),
            0x02, 0x00 // ASCII
        ])
        guard let entryRange = imageData.range(of: marker, options: [], in: tiffStart..<imageData.endIndex),
              let byteCount = littleEndianUInt32(in: imageData, at: entryRange.lowerBound + 4),
              byteCount > 0 else {
            return nil
        }
        let entry = entryRange.lowerBound
        let dataStart: Int
        if byteCount <= 4 {
            dataStart = entry + 8
        } else {
            guard let relativeOffset = littleEndianUInt32(in: imageData, at: entry + 8) else { return nil }
            dataStart = tiffStart + Int(relativeOffset)
        }
        let dataEnd = dataStart + Int(byteCount)
        guard dataStart >= tiffStart, dataEnd <= imageData.count else { return nil }
        return String(data: imageData[dataStart..<dataEnd], encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
    }

    /// 读取 Sony MakerNote 中以 LONG 形式保存的标签值。
    private func sonyMakerNoteValue(from url: URL, tag: UInt16) -> UInt32? {
        guard let imageData = try? Data(contentsOf: url),
              let exifRange = imageData.range(of: Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00])) else {
            return nil
        }
        let tiffStart = exifRange.upperBound
        let marker = Data([
            UInt8(tag & 0xff), UInt8(tag >> 8),
            0x04, 0x00, // LONG
            0x01, 0x00, 0x00, 0x00 // 单个值
        ])
        guard let entryRange = imageData.range(of: marker, options: [], in: tiffStart..<imageData.endIndex) else {
            return nil
        }
        return littleEndianUInt32(in: imageData, at: entryRange.lowerBound + 8)
    }

    private func littleEndianUInt32(in data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return UInt32(data[offset])
            | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }

    private func littleEndianUInt16(in data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    private func littleEndianInt16(in data: Data, at offset: Int) -> Int16? {
        littleEndianUInt16(in: data, at: offset).map(Int16.init(bitPattern:))
    }

    /// Sony 0x9402 使用的字节替换密码。这里只需解密 FocusPosition2 所在的一个字节。
    private func sonyDecipherByte(_ byte: UInt8) -> UInt8 {
        let table: [UInt8] = [
            0,1,50,177,10,14,135,40,2,204,202,173,27,220,8,237,100,134,240,79,140,108,184,203,105,196,44,3,151,182,147,124,20,243,226,62,48,142,215,96,28,161,171,55,236,117,190,35,21,106,89,63,208,185,150,181,80,39,136,227,129,148,224,192,4,92,198,232,95,75,112,56,159,130,128,81,43,197,69,73,155,33,82,83,84,133,11,93,97,218,123,85,38,36,7,110,54,91,71,183,217,74,162,223,191,18,37,188,30,127,86,234,16,230,207,103,77,60,145,131,225,49,179,111,244,5,138,70,200,24,118,104,189,172,146,42,19,233,15,163,122,219,61,212,231,58,26,87,175,32,66,178,158,195,139,242,213,211,164,126,31,152,156,238,116,165,166,167,216,94,176,180,52,206,168,121,119,90,193,137,174,154,17,51,157,245,57,25,101,120,22,113,210,169,68,99,64,41,186,160,143,228,214,59,132,13,194,78,88,221,153,34,107,201,187,23,6,229,125,102,67,98,246,205,53,144,46,65,141,109,170,9,115,149,12,241,29,222,76,47,45,247,209,114,235,239,72,199,248,249,250,251,252,253,254,255
        ]
        return table[Int(byte)]
    }

    private var placeholderView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.plus")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text(currentURL == nil ? "将图片拖到此处" : "无法打开")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    /// 通过文件系统资源标识比较，兼容 Unicode 等价但文本不同的文件路径。
    private func imageIndex(for url: URL) -> Int? {
        let standardizedURL = url.standardizedFileURL
        if let index = folderImages.firstIndex(where: { $0.standardizedFileURL == standardizedURL }) {
            return index
        }
        guard let identifier = fileResourceIdentifier(for: url) else { return nil }
        return folderImages.firstIndex { candidate in
            fileResourceIdentifier(for: candidate)?.isEqual(identifier) == true
        }
    }

    private func fileResourceIdentifier(for url: URL) -> NSObject? {
        guard let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]) else {
            return nil
        }
        return values.fileResourceIdentifier as? NSObject
    }

    /// HEIF 容器可能包含缩略图和辅助图，读取主图并应用方向信息。
    private func decodedImage(from url: URL) -> NSImage? {
        let heifExtensions: Set<String> = ["heic", "heif", "hif"]
        if heifExtensions.contains(url.pathExtension.lowercased()),
           let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let index = CGImageSourceGetPrimaryImageIndex(source)
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
               let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
               let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(width.intValue, height.intValue)
                ]
                if let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    let result = NSImage(size: NSSize(width: image.width, height: image.height))
                    result.addRepresentation(bitmap)
                    return result
                }
            }
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let image = NSImage(data: data),
              image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil else { return nil }
        return image
    }

    /// 显式打开（Finder 打开 / 拖入）：同一张图片已打开时不再重复加载，把原窗口置前。
    /// 返回 true 表示调用方应放弃本次加载。
    @discardableResult
    private func openImageIfNotAlreadyOpen(_ url: URL, closeFreshWindowOnDuplicate: Bool) -> Bool {
        guard let existing = OpenImageRegistry.shared.window(for: url), existing !== hostWindow else {
            return false
        }
        // 外部打开会新建一个空窗口；重复时先关掉它，再把原来的窗口置前。
        // hostWindow 由 WindowAccessor 异步绑定，延后一拍再取，避免漏关空窗口。
        if closeFreshWindowOnDuplicate, currentURL == nil, droppedImage == nil {
            let original = existing
            let windowBinding = $hostWindow
            DispatchQueue.main.async {
                guard let fresh = windowBinding.wrappedValue, fresh !== original else { return }
                fresh.close()
            }
        }
        OpenImageRegistry.shared.bringToFront(existing)
        return true
    }

    private func loadImage(from url: URL) {
        let image = decodedImage(from: url)
        if image != nil, !Self.hasWarmedUpFaceDetection {
            Self.hasWarmedUpFaceDetection = true
            // 每个进程用首张成功打开的图片预热 Vision，结果不写入对焦点缓存。
            _ = nearestFaceFocusPoint(from: url)
        }
        droppedImage = image
        resolvedFocusPoints = nil
        currentURL = url
        refreshFocusPoints()
        loadFolder(for: url)
        isFocused = true
    }

    /// 将源文件放入剪贴板，让 Finder 粘贴时创建图片文件，而非仅粘贴位图数据。
    @discardableResult
    private func copyCurrentImageToPasteboard() -> Bool {
        guard let currentURL else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let didCopy = pasteboard.writeObjects([currentURL as NSURL])
        if didCopy {
            showToast("图片已复制")
        }
        return didCopy
    }

    /// 将当前图片的 POSIX 文件路径作为纯文本复制到剪贴板。
    @discardableResult
    private func copyCurrentImagePathToPasteboard() -> Bool {
        guard let currentURL else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let didCopy = pasteboard.setString(currentURL.path, forType: .string)
        if didCopy {
            showToast("图片路径已复制")
        }
        return didCopy
    }

    private func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    private func startConversionTimer() {
        conversionTimerTask?.cancel()
        conversionElapsed = 0
        let started = Date()
        conversionTimerTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                conversionElapsed = Date().timeIntervalSince(started)
            }
        }
    }

    private func stopConversionTimer() {
        conversionTimerTask?.cancel()
        conversionTimerTask = nil
    }

    private var conversionEstimateText: String {
        guard conversionTotal > 0, conversionCompleted > 0, conversionElapsed > 0 else {
            return "--:--"
        }
        let estimate = conversionElapsed / Double(conversionCompleted) * Double(conversionTotal)
        return formattedDuration(estimate)
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    private func applyConversionSummary(
        _ summary: FolderJPGConverter.Summary, folderName: String, cancelled: Bool = false
    ) {
        conversionCancelling = false
        stopConversionTimer()
        if cancelled {
            let done = summary.converted + summary.copied
            conversionResultMessage = done == 0
                ? "已取消，未处理图片"
                : "已取消，此前完成 \(done) 张（\(folderName) 文件夹）"
            return
        }
        if summary.converted == 0, summary.copied == 0,
           summary.skipped == 0, summary.failed == 0 {
            conversionResultMessage = "没有需要处理的图片"
        } else {
            var parts: [String] = []
            if summary.converted > 0 { parts.append("已转换 \(summary.converted) 张") }
            if summary.copied > 0 { parts.append("直接复制 \(summary.copied) 张") }
            if summary.skipped > 0 { parts.append("跳过 \(summary.skipped) 张（已存在）") }
            if summary.failed > 0 { parts.append("失败 \(summary.failed) 张") }
            conversionResultMessage = parts.joined(separator: "，") + "（\(folderName) 文件夹）"
        }
    }

    /// 菜单栏触发：把当前图片所在文件夹中的图片统一为 JPG 存入同级的 `<原文件夹名>_jpeg`；
    /// 非 JPG 转换，已有 JPG/JPEG 直接复制，RAW 不在白名单中因此跳过。
    private func convertCurrentFolderToJPG() {
        guard let currentURL else {
            showToast("请先打开一张图片")
            return
        }
        conversionDialogTitle = "转换图片为 JPG"
        conversionCompleted = 0
        conversionTotal = 0
        conversionCurrentName = ""
        conversionResultMessage = nil
        conversionErrorMessage = nil
        conversionCancelling = false
        let token = ConversionCancellation()
        conversionToken = token
        startConversionTimer()
        showsConversionDialog = true

        let folder = currentURL.deletingLastPathComponent()
        let outputFolderName = FolderJPGConverter.outputFolder(for: folder, suffix: "jpeg").lastPathComponent
        Task.detached(priority: .userInitiated) {
            let result = FolderJPGConverter.convert(in: folder, progress: { completed, total, name in
                Task { @MainActor in
                    self.conversionCompleted = completed
                    self.conversionTotal = total
                    self.conversionCurrentName = name
                }
            }, cancellation: token)
            await MainActor.run {
                switch result {
                case .failure(let error):
                    self.conversionCancelling = false
                    self.stopConversionTimer()
                    self.conversionErrorMessage = error.message
                case .success(let summary):
                    self.applyConversionSummary(summary, folderName: outputFolderName, cancelled: token.isCancelled)
                }
            }
        }
    }

    /// 菜单栏触发：把当前图片所在文件夹中的图片统一为 HEIC 存入同级的 `<原文件夹名>_heic`；
    /// 已有 HEIF/HEIC/HIF 直接复制，其它格式按 EXIF 方向转码为 .heic。
    private func convertCurrentFolderToHEIC() {
        guard let currentURL else {
            showToast("请先打开一张图片")
            return
        }
        conversionDialogTitle = "转换图片为 HEIC"
        conversionCompleted = 0
        conversionTotal = 0
        conversionCurrentName = ""
        conversionResultMessage = nil
        conversionErrorMessage = nil
        conversionCancelling = false
        let token = ConversionCancellation()
        conversionToken = token
        startConversionTimer()
        showsConversionDialog = true

        let folder = currentURL.deletingLastPathComponent()
        let outputFolderName = FolderJPGConverter.outputFolder(for: folder, suffix: "heic").lastPathComponent
        Task.detached(priority: .userInitiated) {
            let result = FolderHEICConverter.convert(in: folder, progress: { completed, total, name in
                Task { @MainActor in
                    self.conversionCompleted = completed
                    self.conversionTotal = total
                    self.conversionCurrentName = name
                }
            }, cancellation: token)
            await MainActor.run {
                switch result {
                case .failure(let error):
                    self.conversionCancelling = false
                    self.stopConversionTimer()
                    self.conversionErrorMessage = error.message
                case .success(let summary):
                    self.applyConversionSummary(summary, folderName: outputFolderName, cancelled: token.isCancelled)
                }
            }
        }
    }

    // 枚举同一文件夹下的所有图片，按文件名排序
    private func loadFolder(for url: URL) {
        let dir = url.deletingLastPathComponent()
        do {
            folderImages = try images(in: dir)
        } catch {
            print("[EasyViewer] 读取目录失败: \(error.localizedDescription)")
            folderImages = [url]
        }
    }

    private func images(in directory: URL) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey]
        )
        return urls.filter { url in
            FolderJPGConverter.supportedExtensions.contains(url.pathExtension.lowercased())
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted(by: finderNameOrder)
    }

    private func finderNameOrder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
    }

    private func jumpToSiblingFolder(from image: URL, forward: Bool) {
        let folder = image.deletingLastPathComponent().standardizedFileURL
        let parent = folder.deletingLastPathComponent()
        guard parent.path != folder.path,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
              ) else { return }
        let siblings = entries.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted(by: finderNameOrder)
        guard let index = siblings.firstIndex(where: { $0.standardizedFileURL.path == folder.path }) else { return }
        let candidates: [URL]
        if forward {
            // 先向后找可浏览的目录，到末尾后从第一个目录继续。
            candidates = Array(siblings.dropFirst(index + 1)) + Array(siblings.prefix(index + 1))
        } else {
            // 先向前找，到开头后从最后一个目录反向继续。
            candidates = Array(siblings.prefix(index).reversed())
                + Array(siblings.dropFirst(index).reversed())
        }
        for candidate in candidates {
            guard let images = try? images(in: candidate),
                  let target = forward ? images.first : images.last else { continue }
            folderImages = images
            displayNavigatedImage(at: target)
            return
        }
    }

    // 打印当前图片信息
    private func logStatus() {
        guard let current = currentURL else { return }
        print("[EasyViewer] 拖入图片: \(current.path)")
        if folderImages.isEmpty {
            print("[EasyViewer] 当前图片: \(current.lastPathComponent)")
        } else {
            let idx = (imageIndex(for: current).map { $0 + 1 }) ?? 0
            print("[EasyViewer] 当前图片: \(current.lastPathComponent) — 文件夹中第 \(idx) / \(folderImages.count) 张")
        }
    }

    // 切换到前/后一张图片，按当前模式处理目录边界。
    private func navigate(delta: Int) {
        guard let current = currentURL,
              let idx = imageIndex(for: current),
              !folderImages.isEmpty else { return }
        let count = folderImages.count
        let destination = idx + delta
        if jumpsBetweenFolders, !(0..<count).contains(destination) {
            jumpToSiblingFolder(from: current, forward: delta > 0)
            return
        }
        let next = (destination % count + count) % count
        displayNavigatedImage(at: folderImages[next])
    }

    private func displayNavigatedImage(at url: URL) {
        let image = decodedImage(from: url)
        resolvedFocusPoints = nil
        currentURL = url
        droppedImage = image
        if actualSize {
            zoomAnchor = focusPointAnchor(for: url)
        }
        refreshFocusPoints()
    }

    @discardableResult
    private func moveCurrentImageToTrash() -> Bool {
        guard let current = currentURL,
              let index = imageIndex(for: current) else { return false }
        let companionRAWs = matchingRawFiles(for: current)
        var batch = TrashUndoBatch(imageURL: current)
        do {
            try batch.trash(current)
        } catch {
            showToast("删除失败：\(error.localizedDescription)")
            return true
        }
        Self.moveToTrashSound?.play()
        var rawFailures = 0
        for rawURL in companionRAWs {
            do {
                try batch.trash(rawURL)
            } catch {
                rawFailures += 1
                print("[EasyViewer] 无法将配对 RAW 移到废纸篓 (\(rawURL.lastPathComponent)): \(error.localizedDescription)")
            }
        }
        deletionHistory.append(batch)
        showToast(rawFailures == 0 ? "图片已移到废纸篓" : "图片已删除，\(rawFailures) 个 RAW 删除失败")

        folderImages.remove(at: index)
        guard !folderImages.isEmpty else {
            resolvedFocusPoints = nil
            currentURL = nil
            droppedImage = nil
            focusPoints = []
            return true
        }

        // 删除后优先显示原位置的下一张；删除最后一张时显示前一张。
        let nextIndex = min(index, folderImages.count - 1)
        let nextURL = folderImages[nextIndex]
        guard let image = decodedImage(from: nextURL) else {
            resolvedFocusPoints = nil
            currentURL = nextURL
            droppedImage = nil
            return true
        }
        resolvedFocusPoints = nil
        currentURL = nextURL
        droppedImage = image
        if actualSize {
            zoomAnchor = focusPointAnchor(for: nextURL)
        }
        refreshFocusPoints()
        return true
    }

    private func undoLastDeletion() -> Bool {
        guard var batch = deletionHistory.popLast() else { return false }
        let errors = batch.restore()
        // 部分恢复失败时保留剩余项，下次 Command+Z 可重试，不丢失记录。
        if !batch.files.isEmpty {
            deletionHistory.append(batch)
        }
        if FileManager.default.fileExists(atPath: batch.imageURL.path),
           !batch.files.contains(where: { $0.originalURL == batch.imageURL }) {
            loadImage(from: batch.imageURL)
            if actualSize { zoomAnchor = focusPointAnchor(for: batch.imageURL) }
        }
        showToast(errors.isEmpty ? "已恢复 \(batch.imageURL.lastPathComponent)" : "恢复未完成：\(errors.joined(separator: "；"))")
        return true
    }

    private func matchingRawFiles(for imageURL: URL) -> [URL] {
        let rawExtensions: Set<String> = ["ARW", "NEF", "CR2", "CR3", "RAF", "RW2"]
        let baseName = imageURL.deletingPathExtension().lastPathComponent
        let directory = imageURL.deletingLastPathComponent()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { url in
            rawExtensions.contains(url.pathExtension.uppercased())
                && url.deletingPathExtension().lastPathComponent == baseName
        }
    }
}

// 每次删除是一组操作，记录废纸篓实际路径，避免同名文件导致恢复错误。
private struct TrashUndoBatch {
    struct FileRecord {
        let originalURL: URL
        let trashedURL: URL
    }

    let imageURL: URL
    var files: [FileRecord] = []

    mutating func trash(_ url: URL) throws {
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        if let destination {
            files.append(FileRecord(originalURL: url, trashedURL: destination as URL))
        }
    }

    mutating func restore() -> [String] {
        var remaining: [FileRecord] = []
        var errors: [String] = []
        for file in files {
            do {
                // moveItem 遇到同名文件会失败，不覆盖用户后来创建的文件。
                try FileManager.default.moveItem(at: file.trashedURL, to: file.originalURL)
            } catch {
                remaining.append(file)
                errors.append("\(file.originalURL.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        files = remaining
        return errors
    }
}

private enum ColorTemperatureMetadata {
    // EXIF LightSource 对照；只在未记录具体色温时使用光源名称。
    static func display(temperature: UInt32, lightSource: Int?) -> String {
        guard temperature == 0 else { return "\(temperature) K" }
        guard let lightSource, lightSource != 0 else { return "自动" }
        switch lightSource {
        case 1: return "日光"
        case 2: return "荧光灯"
        case 3: return "钨丝灯"
        case 4: return "闪光灯"
        case 9: return "晴天"
        case 10: return "阴天"
        case 11: return "阴影"
        case 12: return "日光色荧光灯"
        case 13: return "昼白色荧光灯"
        case 14: return "冷白色荧光灯"
        case 15: return "白色荧光灯"
        case 16: return "暖白色荧光灯"
        case 17: return "标准光源 A"
        case 18: return "标准光源 B"
        case 19: return "标准光源 C"
        case 20: return "D55"
        case 21: return "D65"
        case 22: return "D75"
        case 23: return "D50"
        case 24: return "ISO 摄影棚钨丝灯"
        case 255: return "其他光源"
        default: return "未知光源（\(lightSource)）"
        }
    }
}

private enum ExposureMetadata {
    static func compensation(_ value: Double) -> String {
        // 两位小数足以呈现常见的 1/3、2/3 档，避免有理数转换后的长尾。
        let rounded = (value * 100).rounded() / 100
        let text = String(format: "%.2f", rounded)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return "\(rounded > 0 ? "+" : "")\(rounded == 0 ? "0" : text) EV"
    }

    static func program(_ value: Int) -> String {
        switch value {
        case 0: return "未定义"
        case 1: return "手动"
        case 2: return "程序自动"
        case 3: return "光圈优先自动"
        case 4: return "快门优先自动"
        case 5: return "创意程序"
        case 6: return "运动程序"
        case 7: return "人像模式"
        case 8: return "风景模式"
        default: return "未知"
        }
    }


}

// Source: https://zhouhang95.github.io/toolbox/camera-res/index.html
// 分辨率只能提供候选型号。
private enum CameraResolutionReference {
    private static let entries: [(model: String, width: Int, height: Int)] = [
        ("A7M3[C]", 3936, 2624),
        ("A7M4[C]", 4608, 3072),
        ("A7R3[C]", 5168, 3448),
        ("EOS R6", 5472, 3648),
        ("5D2", 5616, 3744),
        ("5D3", 5760, 3840),
        ("Z5", 6016, 4016),
        ("Z6", 6048, 4024),
        ("ZF/Z63/Z52", 6048, 4032),
        ("A6700", 6192, 4128),
        ("6D2/EOS RP/A7R4[C]", 6240, 4160),
        ("A7R6[C]", 6528, 4352),
        ("5D4/EOS R", 6720, 4480),
        ("EOS R63", 6960, 4640),
        ("A7M4", 7008, 4672),
        ("K1/D810", 7360, 4912),
        ("A7R3", 7952, 5304),
        ("S1R2", 8144, 5424),
        ("EOS R5", 8192, 5464),
        ("Z7", 8256, 5504),
        ("GFX50", 8256, 6192),
        ("S1R", 8368, 5584),
        ("A1", 8640, 5760),
        ("5DS", 8688, 5792),
        ("A7R4", 9504, 6336),
        ("A7R6", 9984, 6656),
        ("GFX100", 11648, 8736)
    ]

    static func displayModel(metadataModels: [String?], width: Int, height: Int) -> String? {
        for model in metadataModels {
            if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return model
            }
        }
        guard width > 0, height > 0,
              let match = entries.first(where: {
                  ($0.width == width && $0.height == height)
                      || ($0.width == height && $0.height == width)
              }) else { return nil }
        return match.model
    }
}

private struct InfoItem: Hashable {
    let label: String
    let value: String
}

struct ZoomAnchor: Equatable {
    /// 点击像素在图片内的归一化坐标。
    let imageFraction: CGPoint
    /// 点击点在图片容器内的归一化坐标，用于保持它在窗口中的显示位置。
    let viewFraction: CGPoint
}

// NSScrollView 容器，支持鼠标中键拖拽平移
struct PanScrollView: NSViewRepresentable {
    let image: NSImage
    let width: CGFloat
    let height: CGFloat
    let anchor: ZoomAnchor?
    let focusPoints: [CGPoint]
    let onZoomOut: () -> Void

    func makeNSView(context: Context) -> PanScrollContainer {
        let scrollView = PanScrollContainer()
        scrollView.contentView = CenteredClipView()
        let imageView = ZoomableImageView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.onZoomOut = onZoomOut
        imageView.focusPoints = focusPoints
        scrollView.documentView = imageView
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.backgroundColor = .clear
        scrollView.usesPredominantAxisScrolling = false
        scrollView.configure(anchor: anchor, image: image)
        return scrollView
    }

    /// 图片小于可视区域时，仅在未铺满的方向上居中。
    final class CenteredClipView: NSClipView {
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
            var bounds = super.constrainBoundsRect(proposedBounds)
            guard let documentView else { return bounds }

            if documentView.frame.width < proposedBounds.width {
                bounds.origin.x = (documentView.frame.width - proposedBounds.width) / 2
            }
            if documentView.frame.height < proposedBounds.height {
                bounds.origin.y = (documentView.frame.height - proposedBounds.height) / 2
            }
            return bounds
        }
    }

    func updateNSView(_ nsView: PanScrollContainer, context: Context) {
        guard let imageView = nsView.documentView as? NSImageView else { return }
        imageView.image = image
        imageView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        if let imageView = imageView as? ZoomableImageView {
            imageView.onZoomOut = onZoomOut
            imageView.focusPoints = focusPoints
        }
        nsView.configure(anchor: anchor, image: image)
    }

    final class ZoomableImageView: NSImageView {
        var onZoomOut: () -> Void = {}
        var focusPoints: [CGPoint] = [] {
            didSet { needsDisplay = true }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            drawFocusPoints(focusPoints, in: bounds)
        }

        override func mouseUp(with event: NSEvent) {
            if event.buttonNumber == 0 {
                onZoomOut()
            } else {
                super.mouseUp(with: event)
            }
        }
    }

    final class PanScrollContainer: NSScrollView {
        private var lastPanPoint: NSPoint?
        var needsCentering = false
        private var pendingAnchor: ZoomAnchor?
        private var appliedAnchor: ZoomAnchor?
        private var appliedImage: NSImage?
        private var hasConfiguredAnchor = false

        func configure(anchor: ZoomAnchor?, image: NSImage) {
            guard !hasConfiguredAnchor || anchor != appliedAnchor || image !== appliedImage else { return }
            pendingAnchor = anchor
            appliedAnchor = anchor
            appliedImage = image
            hasConfiguredAnchor = true
            needsCentering = anchor == nil
            needsLayout = true
        }

        override func layout() {
            super.layout()
            if needsCentering {
                centerContent()
                needsCentering = false
            } else if let anchor = pendingAnchor {
                positionContent(at: anchor)
                pendingAnchor = nil
            }
            centerUndersizedAxes()
        }

        private func centerContent() {
            guard let docFrame = documentView?.frame else { return }
            let clipBounds = contentView.bounds
            contentView.scroll(to: NSPoint(
                x: (docFrame.width - clipBounds.width) / 2,
                y: (docFrame.height - clipBounds.height) / 2
            ))
        }

        private func centerUndersizedAxes() {
            guard let docFrame = documentView?.frame else { return }
            let clipBounds = contentView.bounds
            var origin = clipBounds.origin
            var needsAdjustment = false

            if docFrame.width < clipBounds.width {
                origin.x = (docFrame.width - clipBounds.width) / 2
                needsAdjustment = true
            }
            if docFrame.height < clipBounds.height {
                origin.y = (docFrame.height - clipBounds.height) / 2
                needsAdjustment = true
            }
            if needsAdjustment, origin != clipBounds.origin {
                contentView.scroll(to: origin)
            }
        }

        private func positionContent(at anchor: ZoomAnchor) {
            guard let docFrame = documentView?.frame else { return }
            let clipBounds = contentView.bounds
            let pointInDocument = NSPoint(
                x: docFrame.width * anchor.imageFraction.x,
                y: docFrame.height * anchor.imageFraction.y
            )
            let pointInClip = NSPoint(
                x: clipBounds.width * anchor.viewFraction.x,
                y: clipBounds.height * anchor.viewFraction.y
            )
            let maxX = max(0, docFrame.width - clipBounds.width)
            let maxY = max(0, docFrame.height - clipBounds.height)
            let origin = NSPoint(
                x: min(max(0, pointInDocument.x - pointInClip.x), maxX),
                y: min(max(0, pointInDocument.y - pointInClip.y), maxY)
            )
            contentView.scroll(to: origin)
        }

        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 {
                lastPanPoint = event.locationInWindow
                NSCursor.closedHand.push()
            } else {
                super.otherMouseDown(with: event)
            }
        }

        override func otherMouseDragged(with event: NSEvent) {
            guard event.buttonNumber == 2, let last = lastPanPoint else {
                super.otherMouseDragged(with: event)
                return
            }
            let current = event.locationInWindow
            let dx = current.x - last.x
            let dy = current.y - last.y
            let clip = contentView
            var origin = clip.bounds.origin
            origin.x -= dx
            origin.y -= dy
            // 限制在文档范围内
            if let docFrame = documentView?.frame {
                let maxX = max(0, docFrame.width - clip.bounds.width)
                let maxY = max(0, docFrame.height - clip.bounds.height)
                origin.x = min(max(0, origin.x), maxX)
                origin.y = min(max(0, origin.y), maxY)
            }
            clip.scroll(to: origin)
            lastPanPoint = current
        }

        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2 {
                lastPanPoint = nil
                NSCursor.pop()
            } else {
                super.otherMouseUp(with: event)
            }
        }

    }
}

// Fit 模式图片视图
struct FitImageView: NSViewRepresentable {
    let image: NSImage
    let focusPoints: [CGPoint]
    let onZoomIn: (ZoomAnchor) -> Void

    func makeNSView(context: Context) -> FitImageViewContainer {
        let view = FitImageViewContainer()
        let imageView = VImageImageView()
        imageView.sourceImage = image
        imageView.imageAlignment = .alignCenter
        imageView.autoresizingMask = [.width, .height]
        view.addSubview(imageView)
        view.imageView = imageView
        view.onZoomIn = onZoomIn
        view.focusPoints = focusPoints
        return view
    }

    func updateNSView(_ nsView: FitImageViewContainer, context: Context) {
        (nsView.imageView as? VImageImageView)?.sourceImage = image
        nsView.onZoomIn = onZoomIn
        nsView.focusPoints = focusPoints
    }

    /// 同步使用 Accelerate/vImage 高质量缩放，避免 Core Image 的 GPU 回读开销。
    final class VImageImageView: NSImageView {
        private var cachedSource: NSImage?
        private var cachedPixelSize: NSSize = .zero
        private var isLiveResizing = false
        private var needsPreviewRebuild = false

        var sourceImage: NSImage? {
            didSet {
                if sourceImage !== oldValue {
                    cachedSource = nil
                    cachedPixelSize = .zero
                }
                schedulePreviewRebuild()
            }
        }

        override func layout() {
            super.layout()
            schedulePreviewRebuild()
        }

        override func viewWillStartLiveResize() {
            super.viewWillStartLiveResize()
            isLiveResizing = true
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            isLiveResizing = false
            if needsPreviewRebuild {
                needsPreviewRebuild = false
                rebuildPreviewIfNeeded()
            }
        }

        private func schedulePreviewRebuild() {
            guard !isLiveResizing else {
                needsPreviewRebuild = true
                return
            }
            rebuildPreviewIfNeeded()
        }

        private func rebuildPreviewIfNeeded() {
            guard let sourceImage,
                  let cgImage = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  bounds.width > 0, bounds.height > 0,
                  sourceImage.size.width > 0, sourceImage.size.height > 0 else { return }
            let fitScale = min(bounds.width / sourceImage.size.width, bounds.height / sourceImage.size.height)
            let displaySize = NSSize(width: sourceImage.size.width * fitScale, height: sourceImage.size.height * fitScale)
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            let targetPixelSize = NSSize(width: ceil(displaySize.width * backingScale), height: ceil(displaySize.height * backingScale))
            guard targetPixelSize != cachedPixelSize || sourceImage !== cachedSource else { return }
            cachedSource = sourceImage
            cachedPixelSize = targetPixelSize

            guard targetPixelSize.width < CGFloat(cgImage.width),
                  targetPixelSize.height < CGFloat(cgImage.height),
                  let preview = vImagePreview(from: cgImage, targetPixelSize: targetPixelSize) else {
                image = sourceImage
                imageScaling = .scaleProportionallyUpOrDown
                return
            }
            image = NSImage(cgImage: preview, size: displaySize)
            imageScaling = .scaleNone
        }

        private func vImagePreview(from cgImage: CGImage, targetPixelSize: NSSize) -> CGImage? {
            guard cgImage.bitsPerComponent == 8,
                  cgImage.bitsPerPixel == 32,
                  let sourceData = cgImage.dataProvider?.data,
                  let sourceBytes = CFDataGetBytePtr(sourceData) else { return nil }
            var source = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: sourceBytes),
                height: vImagePixelCount(cgImage.height),
                width: vImagePixelCount(cgImage.width),
                rowBytes: cgImage.bytesPerRow
            )
            var destination = vImage_Buffer()
            let targetWidth = vImagePixelCount(targetPixelSize.width)
            let targetHeight = vImagePixelCount(targetPixelSize.height)
            guard vImageBuffer_Init(&destination, targetHeight, targetWidth, 32, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                return nil
            }
            defer { free(destination.data) }
            guard vImageScale_ARGB8888(&source, &destination, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError,
                  let destinationData = destination.data else { return nil }
            let data = Data(bytes: destinationData, count: destination.rowBytes * Int(targetHeight))
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: Int(targetWidth), height: Int(targetHeight),
                bitsPerComponent: cgImage.bitsPerComponent, bitsPerPixel: cgImage.bitsPerPixel,
                bytesPerRow: destination.rowBytes,
                space: cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: cgImage.bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: true, intent: cgImage.renderingIntent
            )
        }
    }

    final class FitImageViewContainer: NSView {
        var imageView: NSImageView?
        var onZoomIn: (ZoomAnchor) -> Void = { _ in }
        var focusPoints: [CGPoint] = [] {
            didSet { focusOverlay?.focusPoints = focusPoints }
        }
        private var focusOverlay: FocusPointOverlayView?

        override func mouseUp(with event: NSEvent) {
            guard event.buttonNumber == 0,
                  let imageView,
                  let image = imageView.image else {
                super.mouseUp(with: event)
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            let imageRect = displayedImageRect(for: image)
            guard imageRect.contains(point) else {
                super.mouseUp(with: event)
                return
            }
            let imageFraction = CGPoint(
                x: (point.x - imageRect.minX) / imageRect.width,
                y: (point.y - imageRect.minY) / imageRect.height
            )
            let viewFraction = CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)
            onZoomIn(ZoomAnchor(imageFraction: imageFraction, viewFraction: viewFraction))
        }

        private func displayedImageRect(for image: NSImage) -> NSRect {
            let imageSize = image.size
            guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
            let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            let size = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
            return NSRect(
                x: (bounds.width - size.width) / 2,
                y: (bounds.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
        }

        override func layout() {
            super.layout()
            if focusOverlay == nil {
                let overlay = FocusPointOverlayView(frame: bounds)
                overlay.autoresizingMask = [.width, .height]
                overlay.imageProvider = { [weak self] in self?.imageView?.image }
                overlay.focusPoints = focusPoints
                addSubview(overlay)
                focusOverlay = overlay
            }
        }

    }
}

private final class FocusPointOverlayView: NSView {
    var imageProvider: () -> NSImage? = { nil }
    var focusPoints: [CGPoint] = [] { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let image = imageProvider() else { return }
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let imageRect = NSRect(
            x: (bounds.width - imageSize.width * scale) / 2,
            y: (bounds.height - imageSize.height * scale) / 2,
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        drawFocusPoints(focusPoints, in: imageRect)
    }
}

private func drawFocusPoints(_ points: [CGPoint], in imageRect: NSRect) {
    guard !points.isEmpty else { return }
    NSColor.systemGreen.setStroke()
    for point in points {
        let center = NSPoint(
            x: imageRect.minX + point.x * imageRect.width,
            y: imageRect.minY + (1 - point.y) * imageRect.height
        )
        let size: CGFloat = 18
        let rect = NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
        let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
        path.lineWidth = 2
        path.stroke()
    }
}

// 使用 AppKit NSView 注册 .fileURL 拖拽类型，可靠获取 Finder 拖入的文件 URL
struct FileDropZone: NSViewRepresentable {
    @Binding var isTargeted: Bool
    var onDrop: (URL) -> Void

    final class Coordinator {
        var onEnter: () -> Void = {}
        var onExit: () -> Void = {}
        var onDrop: (URL) -> Void = { _ in }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DropView {
        let v = DropView()
        v.coordinator = context.coordinator
        return v
    }

    func updateNSView(_ nsView: DropView, context: Context) {
        let c = context.coordinator
        c.onEnter = { isTargeted = true }
        c.onExit = { isTargeted = false }
        c.onDrop = { url in onDrop(url) }
    }

    final class DropView: NSView {
        var coordinator: Coordinator?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            registerForDraggedTypes([.fileURL])
        }
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            registerForDraggedTypes([.fileURL])
        }

        // 作为覆盖层时不抢占点击、滚轮和缩放手势；Finder 拖拽进入时 AppKit 会以
        // leftMouseDragged 事件进行命中测试，此时返回自身以接收拖放。
        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .leftMouseDragged ? self : nil
        }

        private func firstImageURL(from board: NSPasteboard) -> URL? {
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            guard let urls = board.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else { return nil }
            return urls.first { url in
                if ["heic", "heif", "hif"].contains(url.pathExtension.lowercased()) { return true }
                guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
                return type.conforms(to: .image)
            }
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard firstImageURL(from: sender.draggingPasteboard) != nil else { return [] }
            coordinator?.onEnter()
            return .copy
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            return .copy
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            coordinator?.onExit()
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { coordinator?.onExit() }
            guard let url = firstImageURL(from: sender.draggingPasteboard) else { return false }
            coordinator?.onDrop(url)
            return true
        }
    }
}

/// 直接监听 AppKit 键盘事件，避免 ⌘⌫ 被系统菜单快捷键抢占。
struct CommandDeleteHandler: NSViewRepresentable {
    var onCommandDelete: () -> Bool
    var onCommandUndo: () -> Bool

    final class Coordinator {
        var handler: () -> Bool = { false }
        var undoHandler: () -> Bool = { false }
        var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.handler = onCommandDelete
        coordinator.undoHandler = onCommandUndo
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 6, modifiers == .command {
                return coordinator?.undoHandler() == true ? nil : event
            }
            guard event.keyCode == 51, modifiers.contains(.command),
                  coordinator?.handler() == true else { return event }
            return nil
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = onCommandDelete
        context.coordinator.undoHandler = onCommandUndo
    }
}

/// 直接监听 AppKit 键盘事件，确保 ⌘C 复制图片文件、⌥⌘C 复制图片路径。
struct CommandCopyHandler: NSViewRepresentable {
    var onCommandCopy: () -> Bool
    var onOptionCommandCopy: () -> Bool

    final class Coordinator {
        var handler: () -> Bool = { false }
        var optionHandler: () -> Bool = { false }
        var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.handler = onCommandCopy
        coordinator.optionHandler = onOptionCommandCopy
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            guard event.keyCode == 8, // C
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) else {
                return event
            }
            let handler = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.option)
                ? coordinator?.optionHandler
                : coordinator?.handler
            guard handler?() == true else { return event }
            return nil
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = onCommandCopy
        context.coordinator.optionHandler = onOptionCommandCopy
    }
}

/// 读取当前视图所在的 NSWindow，用于菜单栏动作只作用于前台窗口。
struct WindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?

    final class WindowReadView: NSView {
        var binding: Binding<NSWindow?>

        init(binding: Binding<NSWindow?>) {
            self.binding = binding
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            binding.wrappedValue = window
        }
    }

    func makeNSView(context: Context) -> WindowReadView {
        WindowReadView(binding: $window)
    }

    func updateNSView(_ nsView: WindowReadView, context: Context) {
        nsView.binding = $window
    }
}

/// 右键切换图片信息面板。
struct InfoPanelMouseHandler: NSViewRepresentable {
    var onRightClick: () -> Void

    final class Coordinator {
        var handler: () -> Void = {}
        var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.handler = onRightClick
        let view = NSView()
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseUp) { [weak coordinator, weak view] event in
            guard let coordinator, let window = view?.window, event.window === window else {
                return event
            }
            coordinator.handler()
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = onRightClick
    }
}

/// 仅使用传统鼠标滚轮翻图；触控板与 Magic Mouse 的精细滚动会原样交给系统处理。
struct MouseWheelNavigationHandler: NSViewRepresentable {
    var onWheel: (CGFloat) -> Void

    final class Coordinator {
        var handler: (CGFloat) -> Void = { _ in }
        var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.handler = onWheel
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak coordinator] event in
            guard !event.hasPreciseScrollingDeltas,
                  event.scrollingDeltaY != 0 else {
                return event
            }
            coordinator?.handler(event.scrollingDeltaY)
            return nil
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = onWheel
    }
}

#Preview {
    ContentView()
}
