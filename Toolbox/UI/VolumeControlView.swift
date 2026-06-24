// Copyright 2026 Toolbox. All rights reserved.
//
// VolumeControlView.swift
// 音量控制Pro 主视图

import SwiftUI

/// 音量控制Pro 主视图
struct VolumeControlView: View {

  @ObservedObject var audioService: AudioVolumeService

  private let rowHeight: CGFloat = 36
  private let maxVisibleRows = 8

  var body: some View {
    VStack(spacing: 12) {
      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("系统音量")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          SystemVolumeRow(systemVolume: audioService.systemVolume)
        }
      }

      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("应用音量")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 4)

          let apps = audioService.appDetector.audioApps
          if apps.isEmpty {
            emptyStateView
          } else {
            let visibleCount = min(apps.count, maxVisibleRows)
            ScrollView {
              VStack(spacing: 0) {
                ForEach(apps) { app in
                  AppVolumeRow(
                    appName: app.name,
                    appIcon: app.icon,
                    volume: Binding(
                      get: {
                        audioService.appDetector.audioApps.first(where: { $0.id == app.id })?.volume ?? app.volume
                      },
                      set: { newValue in
                        audioService.setAppVolume(pid: app.id, volume: newValue)
                      }
                    )
                  )
                }
              }
            }
            .frame(height: CGFloat(visibleCount) * rowHeight)
          }
        }
      }
    }
  }

  // MARK: - Glass Card

  private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    content()
      .background(
        RoundedRectangle(cornerRadius: 14)
          .fill(Color.black.opacity(0.4))
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
          )
      )
  }

  // MARK: - Empty State

  private var emptyStateView: some View {
    VStack(spacing: 8) {
      Image(systemName: "speaker.slash")
        .font(.system(size: 20))
        .foregroundColor(.white.opacity(0.2))
      Text("暂无应用使用音频")
        .font(.system(size: 12))
        .foregroundColor(.white.opacity(0.35))
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
  }
}
