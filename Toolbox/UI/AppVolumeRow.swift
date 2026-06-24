// Copyright 2026 Toolbox. All rights reserved.
//
// AppVolumeRow.swift
// 单个应用的音量控制行

import SwiftUI

/// 单个应用的音量控制行
struct AppVolumeRow: View {

  let appName: String
  let appIcon: NSImage?
  @Binding var volume: Float

  var body: some View {
    HStack(spacing: 10) {
      appIconView
        .frame(width: 18, height: 18)

      Text(appName)
        .font(.system(size: 12))
        .foregroundColor(.white)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: 80, alignment: .leading)

      Slider(value: $volume, in: 0...1)
        .tint(.white.opacity(0.6))

      Text("\(Int(volume * 100))%")
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundColor(.white)
        .frame(width: 36, alignment: .trailing)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
  }

  @ViewBuilder
  private var appIconView: some View {
    if let icon = appIcon {
      Image(nsImage: icon)
        .resizable()
        .interpolation(.high)
        .aspectRatio(contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    } else {
      Image(systemName: "app.fill")
        .font(.system(size: 14))
        .foregroundColor(.white.opacity(0.3))
    }
  }
}
