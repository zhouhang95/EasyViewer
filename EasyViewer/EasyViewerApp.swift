//
//  EasyViewerApp.swift
//  EasyViewer
//
//  Created by ZhouHang on 2026/7/16.
//

import AppKit
import SwiftUI

@main
struct EasyViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .commands {
            CommandMenu("功能") {
                Button("转换当前文件夹图片为 JPG") {
                    NotificationCenter.default.post(
                        name: .easyViewerConvertCurrentFolderToJPG,
                        object: NSApplication.shared.keyWindow
                    )
                }
                Button("转换当前文件夹图片为 HEIC") {
                    NotificationCenter.default.post(
                        name: .easyViewerConvertCurrentFolderToHEIC,
                        object: NSApplication.shared.keyWindow
                    )
                }
            }
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
