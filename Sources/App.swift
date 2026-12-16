import SwiftUI

@main
struct AllInApp: App {
    @StateObject private var store = GatewayStore()
    @State private var showSettings = false

    var body: some Scene {
        WindowGroup {
            ZStack {
                AppBackdrop()
                TabView {
                    TabRoot(title: "All In", store: store, showSettings: $showSettings) { HomeView(store: store) }
                        .tabItem { Label("首页", systemImage: "square.grid.2x2.fill") }
                    TabRoot(title: "接入", store: store, showSettings: $showSettings) { AccessView(store: store) }
                        .tabItem { Label("接入", systemImage: "point.3.connected.trianglepath.dotted") }
                    TabRoot(title: "供应商", store: store, showSettings: $showSettings) { ProviderListView(store: store) }
                        .tabItem { Label("供应商", systemImage: "server.rack") }
                    TabRoot(title: "路由", store: store, showSettings: $showSettings) { RouteListView(store: store) }
                        .tabItem { Label("路由", systemImage: "arrow.triangle.branch") }
                    TabRoot(title: "治理", store: store, showSettings: $showSettings) { GovernanceView(store: store) }
                        .tabItem { Label("治理", systemImage: "chart.bar.xaxis") }
                    TabRoot(title: "隐私", store: store, showSettings: $showSettings) { PrivacyView(store: store) }
                        .tabItem { Label("隐私", systemImage: "hand.raised.fill") }
                }
                .tint(.indigo)
                .sheet(isPresented: $showSettings) {
                    NavigationStack { SettingsView(store: store) }
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                }
            }
        }
    }
}

struct TabRoot<Content: View>: View {
    let title: String
    @ObservedObject var store: GatewayStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var showSettings: Bool
    let content: Content

    init(title: String, store: GatewayStore, showSettings: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self.title = title
        self.store = store
        self._showSettings = showSettings
        self.content = content()
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showSettings = true } label: {
                            Image(systemName: "slider.horizontal.3").fontWeight(.semibold)
                        }
                        .accessibilityLabel("设置")
                    }
                }
        }
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
    }
}
