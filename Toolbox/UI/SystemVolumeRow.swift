// Copyright 2026 Toolbox. All rights reserved.
//
// SystemVolumeRow.swift
// 系统总音量控制行

import SwiftUI

/// 系统总音量控制行
struct SystemVolumeRow: View {

  @ObservedObject var systemVolume: SystemVolumeService

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: speakerIcon)
        .font(.system(size: 14))
        .foregroundColor(.white.opacity(0.5))
        .frame(width: 18)

      Slider(value: Binding(
        get: { Double(systemVolume.volume) },
        set: { systemVolume.setVolume(Float($0)) }
      ))
      .tint(.white.opacity(0.6))

      Text("\(Int(systemVolume.volume * 100))%")
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundColor(.white)
        .frame(width: 36, alignment: .trailing)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private var speakerIcon: String {
    if systemVolume.volume <= 0 {
      return "speaker.slash.fill"
    } else if systemVolume.volume < 0.33 {
      return "speaker.wave.1.fill"
    } else if systemVolume.volume < 0.67 {
      return "speaker.wave.2.fill"
    } else {
      return "speaker.wave.3.fill"
    }
  }
}
