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
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
