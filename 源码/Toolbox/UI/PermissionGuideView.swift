import SwiftUI

struct PermissionGuideView: View {

  @ObservedObject var accessibilityService: AccessibilityService
  @State private var showScreenRecordingGuide = false

  var body: some View {
    VStack(spacing: 12) {
      glassCard {
        VStack(spacing: 12) {
          permissionRow(
            icon: accessibilityService.isAccessibilityTrusted ? "checkmark.circle.fill" : "xmark.circle.fill",
            iconColor: accessibilityService.isAccessibilityTrusted ? .green : .red,
            label: accessibilityService.isAccessibilityTrusted ? "辅助功能权限已开启" : "辅助功能权限未开启"
          )

          permissionRow(
            icon: accessibilityService.isScreenRecordingGranted ? "checkmark.circle.fill" : "xmark.circle.fill",
            iconColor: accessibilityService.isScreenRecordingGranted ? .green : .red,
            label: accessibilityService.isScreenRecordingGranted ? "屏幕录制权限已开启" : "屏幕录制权限未开启"
          )
        }
        .padding(16)
      }

      glassCard {
        VStack(spacing: 12) {
          Text("本应用需要辅助功能权限（拦截快捷键）和屏幕录制权限（获取窗口标题）才能正常工作。")
            .font(.system(size: 11))
            .foregroundColor(.white)
            .fixedSize(horizontal: false, vertical: true)

          VStack(spacing: 8) {
            Button(action: {
              accessibilityService.requestAccessibilityPermission()
            }) {
              Text(accessibilityService.isAccessibilityTrusted ? "辅助功能已授权" : "打开辅助功能设置")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .background(
              RoundedRectangle(cornerRadius: 8)
                .fill(accessibilityService.isAccessibilityTrusted
                      ? Color.green.opacity(0.2)
                      : Color.white.opacity(0.08))
            )
            .disabled(accessibilityService.isAccessibilityTrusted)

            Button(action: {
              accessibilityService.requestScreenRecordingPermission()
              if !accessibilityService.isScreenRecordingGranted {
                showScreenRecordingGuide = true
              }
            }) {
              Text(accessibilityService.isScreenRecordingGranted ? "屏幕录制已授权" : "打开屏幕录制设置")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .background(
              RoundedRectangle(cornerRadius: 8)
                .fill(accessibilityService.isScreenRecordingGranted
                      ? Color.green.opacity(0.2)
                      : Color.white.opacity(0.08))
            )
            .disabled(accessibilityService.isScreenRecordingGranted)

            if showScreenRecordingGuide && !accessibilityService.isScreenRecordingGranted {
              Text("请在打开的设置页面中点击左下角的「+」按钮，找到「工具箱」并勾选；若勾选后仍未生效，请退出工具箱后重新打开。")
                .font(.system(size: 11))
                .foregroundColor(.orange.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
            }

            Button(action: {
              accessibilityService.checkAccessibilityPermission()
              accessibilityService.checkScreenRecordingPermission()
            }) {
              Text("刷新检测")
                .font(.system(size: 11))
                .foregroundColor(.white)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(16)
      }
    }
  }

  private func permissionRow(icon: String, iconColor: Color, label: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: icon)
        .foregroundColor(iconColor)
        .font(.system(size: 14))
          Text(label)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
      Spacer()
    }
  }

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
}
