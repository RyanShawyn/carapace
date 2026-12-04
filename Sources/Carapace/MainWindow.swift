import SwiftUI
import AppKit
import CarapaceCore

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private let state: AppState
    private var window: NSWindow?
    private var live = false

    private enum ToolbarID {
        static let toolbar = NSToolbar.Identifier("Carapace.MainToolbar")
        static let bell = NSToolbarItem.Identifier("Carapace.Bell")
        static let refresh = NSToolbarItem.Identifier("Carapace.Refresh")
        static let new = NSToolbarItem.Identifier("Carapace.New")
    }

    init(state: AppState) {
        self.state = state
        super.init()
    }

    func show(section: AppSection? = nil, positionId: Int64? = nil) {
        if let section { state.section = section }
        if let positionId {
            state.selectedPositionId = positionId
            state.positionTab = .plan
            state.section = .positions
        }
        if window == nil {
            let host = NSHostingController(rootView: MainWindowView(state: state))
            let w = NSWindow(contentViewController: host)
            w.title = "Carapace"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 1180, height: 760))
            w.minSize = NSSize(width: 980, height: 640)
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("CarapaceMainWindow")
            w.center()
            w.delegate = self
            installToolbar(on: w)
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if !live {
            live = true
            state.startLive()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { true }

    func windowWillClose(_ notification: Notification) {
        guard live else { return }
        live = false
        state.stopLive()
    }

    // MARK: - Toolbar

    /// SwiftUI 的 .toolbar 在 NSHostingController 托管的窗口里不会生效，
    /// 这里直接用 NSToolbar 装铃铛、刷新和新建菜单。
    private func installToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: ToolbarID.toolbar)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarID.bell, ToolbarID.refresh, .flexibleSpace, ToolbarID.new]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarID.bell, ToolbarID.refresh, .flexibleSpace, ToolbarID.new]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.bell:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "通知"
            item.paletteLabel = "通知"
            item.toolTip = "通知"
            let host = NSHostingView(rootView: ToolbarBellView(state: state))
            host.frame = NSRect(x: 0, y: 0, width: 34, height: 24)
            item.view = host
            return item
        case ToolbarID.refresh:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "刷新行情"
            item.paletteLabel = "刷新行情"
            item.toolTip = "刷新行情"
            item.image = NSImage(systemSymbolName: "arrow.clockwise",
                                 accessibilityDescription: "刷新行情")
            item.target = self
            item.action = #selector(refreshQuotes)
            return item
        case ToolbarID.new:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "新建"
            item.paletteLabel = "新建"
            item.toolTip = "新建持仓或添加观察"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新建")
            item.showsIndicator = true
            let menu = NSMenu()
            menu.addItem(toolbarMenuItem("新建持仓", action: #selector(newPosition)))
            menu.addItem(.separator())
            menu.addItem(toolbarMenuItem("添加观察", action: #selector(newWatch)))
            item.menu = menu
            return item
        default:
            return nil
        }
    }

    private func toolbarMenuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func refreshQuotes() { state.refresh() }

    @objc private func newPosition() {
        show()
        state.showIntake = true
    }

    @objc private func newWatch() {
        show()
        state.activeSheet = .watchEditor(nil)
    }
}

private struct ToolbarBellView: View {
    @ObservedObject var state: AppState

    var body: some View {
        Button {
            state.notifPanelOpen.toggle()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "bell")
                if state.unreadNotifications > 0 {
                    Text("\(state.unreadNotifications)")
                        .font(.system(size: 8, weight: .bold))
                        .padding(3)
                        .background(Theme.accent)
                        .foregroundStyle(.white)
                        .clipShape(Circle())
                        .offset(x: 7, y: -7)
                }
            }
            .frame(width: 28, height: 22)
        }
        .buttonStyle(.plain)
        .help("通知")
        .accessibilityLabel("通知")
    }
}

struct MainWindowView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            UpdateBannerHost(updater: state.updater)
            NavigationSplitView {
            List(selection: $state.section) {
                Section {
                    ForEach(AppSection.allCases) { section in
                        Label(section.title, systemImage: section.icon)
                            .tag(section)
                    }
                }
                            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 196, max: 230)
        } detail: {
            ZStack(alignment: .trailing) {
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                if state.notifPanelOpen {
                    NotificationPanelView(state: state)
                        .frame(width: 380)
                        .frame(maxHeight: .infinity)
                        .background(Theme.panel)
                        .overlay(alignment: .leading) { Divider() }
                        .shadow(color: .black.opacity(0.12), radius: 18, x: -6, y: 0)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .sheet(item: $state.activeSheet) { sheet in
            SheetHost(state: state, sheet: sheet)
        }
        .sheet(isPresented: $state.showIntake) {
            IntakeWizardView(state: state)
        }
        .sheet(isPresented: $state.showImport) {
            ImportWizardView(state: state)
        }
        .overlay(alignment: .bottom) {
            if let text = state.toastText {
                ToastView(text: text)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                            if state.toastText == text { state.toastText = nil }
                        }
                    }
            }
        }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch state.section {
        case .overview: OverviewView(state: state)
        case .positions: PositionsView(state: state)
        case .reviews: ReviewsView(state: state)
        case .settings: SettingsViewV5(state: state)
        }
    }
}

struct NotificationPanelView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text("通知").font(.system(size: 13, weight: .semibold))
                Text("\(state.unreadNotifications) 条未读").font(.system(size: 10)).foregroundStyle(Theme.muted)
                Spacer()
                Button("全部已读") {
                    try? state.store.markAllNotificationsRead()
                    state.loadV5()
                }
                .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Theme.accent)
                Button { state.notifPanelOpen = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).accessibilityLabel("关闭")
            }
            .padding(12)
            Divider()
            if state.notifications.isEmpty {
                EmptyState(icon: "bell", title: "没有通知", detail: "价格、复盘、草稿和记忆提醒会出现在这里。")
                    .padding(14)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(state.notifications) { n in
                            Button {
                                state.openNotification(n)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Circle().fill(n.readAt == nil ? Theme.accent : Color.clear)
                                        .frame(width: 6, height: 6).padding(.top, 5)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(n.title).font(.system(size: 11.5, weight: .semibold))
                                        if !n.body.isEmpty {
                                            Text(n.body).font(.system(size: 10.5)).foregroundStyle(Theme.muted)
                                        }
                                        Text(notificationKind(n.kind)).font(.system(size: 9)).foregroundStyle(Theme.faint)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func notificationKind(_ raw: String) -> String {
        switch raw {
        case "hit": return "价格"
        case "watch": return "观察"
        case "review": return "复盘"
        case "quote": return "行情"
        case "risk": return "仓位"
        case "draft": return "草稿"
        default: return raw
        }
    }
}
