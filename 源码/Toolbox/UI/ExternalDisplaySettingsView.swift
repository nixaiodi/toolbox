// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplaySettingsView.swift
// 外接屏息屏设置页（DISPLAY-1）

import SwiftUI

/// 外接屏标签页
struct ExternalDisplaySettingsView: View {

  @ObservedObject var controller: ExternalDisplaySleepController

  var body: some View {
    VStack(spacing: 12) {
      displayCard
      actionCard
      compatibilityCard
      guideCard
    }
    .onAppear { controller.refreshNow() }
  }

  // MARK: - 显示器状态

  private var displayCard: some View {
    glassCard {
      VStack(spacing: 0) {
        HStack {
          sectionLabel("外接显示器")
          Spacer()
          Text(controller.hardwareAvailable ? "DDC 可用" : "仅遮黑")
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(controller.hardwareAvailable
              ? Color(red: 0.188, green: 0.82, blue: 0.345)
              : Color.white.opacity(0.45))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
              Capsule().fill(Color.white.opacity(0.07))
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)

        if controller.displays.isEmpty {
          HStack(spacing: 9) {
            Image(systemName: "display")
              .font(.system(size: 18))
              .foregroundColor(.white.opacity(0.3))
            Text("未连接外接显示器")
              .font(.system(size: 12))
              .foregroundColor(.white.opacity(0.55))
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 13)
        } else {
          ForEach(controller.displays) { display in
            HStack(spacing: 10) {
              Image(systemName: "display")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.5))
                .frame(width: 30, height: 30)
                .background(
                  RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(0.08))
                )
              VStack(alignment: .leading, spacing: 2) {
                Text(display.name)
                  .font(.system(size: 13))
                  .foregroundColor(.white)
                Text(display.resolutionText)
                  .font(.system(size: 10))
                  .foregroundColor(.white.opacity(0.55))
              }
              Spacer()
              Circle()
                .fill(controller.isSleeping ? Color.orange : Color.green)
                .frame(width: 6, height: 6)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
          }
        }
      }
    }
  }

  // MARK: - 主操作

  private var actionCard: some View {
    glassCard {
      VStack(spacing: 9) {
        Button(action: { controller.toggle() }) {
          HStack(spacing: 8) {
            Image(systemName: controller.isSleeping ? "sun.max.fill" : "moon.fill")
              .font(.system(size: 13))
            Text(controller.isSleeping ? "点亮外接屏" : "外接屏息屏")
              .font(.system(size: 13, weight: .semibold))
          }
          .foregroundColor(.white)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 10)
          .background(
            RoundedRectangle(cornerRadius: 10)
              .fill(actionColor.opacity(controller.canToggle ? 0.92 : 0.28))
          )
        }
        .buttonStyle(.plain)
        .disabled(!controller.canToggle)

        Text(controller.lastMessage ?? controller.blockedReason ?? (controller.isSleeping
          ? "内建屏继续工作；退出工具箱或休眠会自动点亮"
          : "只关外接屏，内建屏不受影响"))
          .font(.system(size: 10))
          .foregroundColor(controller.lastMessage == nil
            ? Color.white.opacity(0.5)
            : Color(red: 0.4, green: 0.8, blue: 1).opacity(0.85))
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 13)
    }
  }

  private var actionColor: Color {
    controller.isSleeping
      ? Color(red: 0.188, green: 0.82, blue: 0.345)
      : Color(red: 0.25, green: 0.55, blue: 0.95)
  }

  // MARK: - 兼容模式

  private var compatibilityCard: some View {
    glassCard {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text("兼容模式")
            .font(.system(size: 13))
            .foregroundColor(.white)
          Text("只遮黑，不发送 DDC 指令")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.55))
        }
        Spacer()
        GlassToggle(isOn: $controller.softwareOnly)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  // MARK: - 说明

  private var guideCard: some View {
    glassCard {
      VStack(alignment: .leading, spacing: 9) {
        sectionLabel("使用说明")
        guideRow(icon: "1", text: "「息屏」只影响外接屏，内建屏继续工作")
        guideRow(icon: "2", text: "支持 DDC 的显示器会硬件断电；不支持时自动用全黑窗口遮住")
        guideRow(icon: "3", text: "遮黑不省电（背光仍亮）；显示器不认指令时可勾选兼容模式")
        guideRow(icon: "4", text: "退出工具箱或 Mac 休眠前会自动点亮，不会留下黑屏")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 13)
    }
  }

  // MARK: - Builders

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

  private func sectionLabel(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .foregroundColor(.white)
      .textCase(.uppercase)
  }

  private func guideRow(icon: String, text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text(icon)
        .font(.system(size: 9, weight: .semibold))
        .foregroundColor(.white.opacity(0.7))
        .frame(width: 15, height: 15)
        .background(Circle().fill(Color.white.opacity(0.12)))
        .padding(.top, 2)

      Text(text)
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.78))
        .fixedSize(horizontal: false, vertical: true)

      Spacer(minLength: 0)
    }
  }
}
