import SwiftUI

struct ControlPanel: View {
    static let contentWidth: CGFloat = 384

    @ObservedObject var entry: EntryState
    @ObservedObject var mode: ModeCoordinator
    let enter: () -> Void
    let quit: () -> Void
    let requestAuthorization: (EventAuthorization) -> Void
    let resize: (CGSize) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("熄屏模式")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("内屏亮度降到零，键盘背光关闭，键盘暂时停用")
                Text("左右晃动鼠标，恢复亮度、键盘背光和输入")
            }
            .fixedSize(horizontal: false, vertical: true)

            status

            Divider()

            HStack {
                Button("退出应用", action: quit)
                Spacer()
                Button(ModeCoordinator.Phase.idle.entryTitle, action: enter)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!entry.canEnter(in: mode.phase))
            }
        }
        .padding(20)
        .frame(width: Self.contentWidth, alignment: .leading)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { geometry in
            geometry.size
        } action: { size in
            resize(size)
        }
    }

    @ViewBuilder
    private var status: some View {
        switch mode.phase {
        case .idle:
            availability
            if let message = mode.message {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .preparing, .restoring:
            ProgressView(mode.phase.entryTitle).controlSize(.small)
        case .waiting:
            Text(mode.phase.entryTitle).font(.callout)
        }
    }

    @ViewBuilder
    private var availability: some View {
        switch entry.availability {
        case .checking:
            ProgressView("正在检查可用性…").controlSize(.small)
        case .ready:
            EmptyView()
        case let .needsPermissions(permissions):
            ForEach(EventAuthorization.allCases.filter { permissions.contains($0) }, id: \.self) { permission in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(permission.name).font(.callout.weight(.medium))
                        Text(entry.requestedPermissions.contains(permission) ? "已向 macOS 请求授权。" : permission.purpose)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 14)
                    Button("授权…") { requestAuthorization(permission) }
                        .accessibilityLabel("授权\(permission.name)")
                }
            }
        case let .unavailable(reason):
            Text(reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
