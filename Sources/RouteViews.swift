import SwiftUI

struct RouteListView: View {
    @ObservedObject var store: GatewayStore
    @State private var selected: RouteEditorTarget?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeading(title: "模型路由", subtitle: "为客户端提供 group/<ID> 聚合模型")
                if store.state.groups.isEmpty {
                    EmptyState(symbol: "arrow.triangle.branch", title: "还没有路由组", detail: "创建路由组，选择已配置模型并设定真实的主备或均摊策略。")
                }
                ForEach(store.state.groups) { group in
                    RouteGroupCard(store: store, group: group) {
                        selected = RouteEditorTarget(group: group, isNew: false)
                    }
                }
                Text("成员顺序用于顺序主备；轮询和低负载策略由网关运行时执行。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 30)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { createGroup() } label: { Label("新建", systemImage: "plus") }
                    .accessibilityLabel("新建路由组")
            }
        }
        .sheet(item: $selected) { target in
            NavigationStack {
                RouteGroupEditor(store: store, group: target.group, isNew: target.isNew)
            }.presentationDetents([.large]).presentationDragIndicator(.visible)
        }
    }
    private func createGroup() {
        selected = RouteEditorTarget(group: RouteGroup(name: "新路由组"), isNew: true)
    }
}

private struct RouteEditorTarget: Identifiable {
    let group: RouteGroup
    let isNew: Bool
    var id: String { (isNew ? "new-" : "edit-") + group.id }
}

private struct RouteGroupCard: View {
    @ObservedObject var store: GatewayStore
    let group: RouteGroup
    let edit: () -> Void
    private var current: RouteGroup { store.state.groups.first(where: { $0.id == group.id }) ?? group }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(current.name).font(.headline)
                    Text("group/\(current.id)").font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Toggle("启用路由", isOn: Binding(get: { current.enabled }, set: { value in
                    var changed = current; changed.enabled = value; store.saveGroup(changed)
                })).labelsHidden().tint(.green).accessibilityLabel("启用\(current.name)")
                Button(action: edit) { Image(systemName: "pencil") }.buttonStyle(.borderless)
                    .accessibilityLabel("编辑\(current.name)")
            }
            Label(current.strategy.rawValue, systemImage: "arrow.triangle.branch")
                .font(.subheadline.weight(.medium)).foregroundStyle(.indigo)
            if current.members.isEmpty {
                Text("暂无成员").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(current.members.prefix(4))) { member in
                    let provider = store.state.providers.first(where: { $0.id == member.providerID })
                    HStack(spacing: 8) {
                        Image(systemName: member.enabled ? "circle.fill" : "circle")
                            .font(.system(size: 7)).foregroundStyle(member.enabled ? .green : .secondary)
                        Text("\(provider?.name ?? "已删除供应商") / \(member.model)")
                            .font(.caption).lineLimit(1)
                        Spacer()
                    }
                }
                if current.members.count > 4 {
                    Text("另有 \(current.members.count - 4) 个成员")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.glassCard()
    }
}

struct RouteGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    @State private var group: RouteGroup
    let isNew: Bool
    @State private var showMemberPicker = false
    @State private var confirmDelete = false

    init(store: GatewayStore, group: RouteGroup, isNew: Bool) {
        self.store = store; _group = State(initialValue: group); self.isNew = isNew
    }

    var body: some View {
        Form {
            Section("路由组") {
                TextField("名称", text: $group.name)
                Toggle("启用路由", isOn: $group.enabled)
                Picker("策略", selection: $group.strategy) {
                    ForEach(RouteStrategy.allCases) { strategy in Text(strategy.rawValue).tag(strategy) }
                }
                Text(strategyDescription).font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                if group.members.isEmpty {
                    Text("选择一个或多个供应商模型。空组不会匹配任何模型。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(group.members) { member in
                    memberRow(member)
                }.onMove(perform: moveMembers)
                .onDelete(perform: deleteMembers)
                Button { showMemberPicker = true } label: {
                    Label("添加模型成员", systemImage: "plus.circle.fill")
                }
            } header: { Text("成员 · \(group.members.count)") }
            if !isNew {
                Section { Button("删除路由组", role: .destructive) { confirmDelete = true } }
            }
        }
        .navigationTitle(isNew ? "新建路由组" : "编辑路由组")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { group.name = group.name.trimmingCharacters(in: .whitespacesAndNewlines); store.saveGroup(group); dismiss() }
                    .disabled(group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
        }
        .sheet(isPresented: $showMemberPicker) {
            NavigationStack {
                RouteMemberPicker(store: store, existing: group.members) { member in
                    group.members.append(member); showMemberPicker = false
                }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .confirmationDialog("删除路由组？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除路由组", role: .destructive) { store.deleteGroup(group.id); dismiss() }
        }
    }

    private var strategyDescription: String {
        switch group.strategy {
        case .failover: return "按成员顺序尝试，遇到可用结果时返回。"
        case .roundRobin: return "在启用成员之间轮转起始顺序。"
        case .leastLoad: return "根据网关跟踪的活跃负载优先选择。"
        case .manual: return "按成员顺序尝试；当前 HTTP 网关没有单次请求选路字段。"
        }
    }
    @ViewBuilder private func memberRow(_ member: RouteMember) -> some View {
        let provider = store.state.providers.first(where: { $0.id == member.providerID })
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(member.model).font(.system(.subheadline, design: .monospaced))
                Text(provider?.name ?? "已删除供应商").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("启用成员", isOn: Binding(get: {
                group.members.first(where: { $0.id == member.id })?.enabled ?? false
            }, set: { enabled in
                guard let i = group.members.firstIndex(where: { $0.id == member.id }) else { return }
                group.members[i].enabled = enabled
            })).labelsHidden().accessibilityLabel("启用路由成员 \(member.model)")
        }
    }
    private func moveMembers(from source: IndexSet, to destination: Int) { group.members.move(fromOffsets: source, toOffset: destination) }
    private func deleteMembers(at offsets: IndexSet) { group.members.remove(atOffsets: offsets) }
}

private struct RouteMemberPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    let existing: [RouteMember]
    let choose: (RouteMember) -> Void

    var body: some View {
        List {
            if store.state.providers.filter({ !$0.models.isEmpty }).isEmpty {
                ContentUnavailableView("没有可选模型", systemImage: "square.stack.3d.up", description: Text("先在供应商页同步并手动加入模型。"))
            }
            ForEach(store.state.providers.filter { !$0.models.isEmpty }) { provider in
                Section {
                    ForEach(provider.models, id: \.self) { model in
                        let alreadyAdded = existing.contains { $0.providerID == provider.id && $0.model == model }
                        Button {
                            choose(RouteMember(providerID: provider.id, model: model))
                            dismiss()
                        } label: {
                            HStack {
                                Text(model).font(.system(.body, design: .monospaced))
                                Spacer()
                                if alreadyAdded {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                            }
                        }.disabled(alreadyAdded)
                    }
                } header: {
                    HStack {
                        Text(provider.name)
                        if !provider.enabled { Text("已停用").foregroundStyle(.orange) }
                    }
                }
            }
        }
        .navigationTitle("选择模型")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
    }
}
