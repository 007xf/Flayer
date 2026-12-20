import SwiftUI
import UniformTypeIdentifiers

extension CloudService: Identifiable { var id: Self { self } }

/// A sheet of the same NAS/drive browser on both hosts. Visiting it never opens a browser:
/// only an explicit sign-in/Picker action may contact the provider. Configuration and sign-in are separate.
@MainActor
struct CloudHubSheet: View {
    let service: CloudService
    let accounts: CloudAccountsStore
    let preferences: FlayerPreferencesStore
    let refreshed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = CloudHubSheetState()

    private var configured: Bool { accounts.configuredServices.contains(service) }
    private var localAccounts: [CloudAccount] { accounts.accounts.filter { $0.service == service } }
    private var locked: Bool { CloudClientConfiguration(infoDictionary: Bundle.main.infoDictionary, developer: .init()).isConfigured(service) }
    private var busy: Bool { ui.task != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text(service.productName).font(.title2); Spacer(); Button(FL("关闭")) { dismiss() } }
            if ui.edits || !configured {
                Text(FL("本机 OAuth 配置")).font(.headline)
                TextField("Application (client) ID", text: $ui.clientID)
                    .onChange(of: ui.clientID) { _, new in if ui.imported?.id != new { ui.imported = nil } }
                if service == .googleDrive {
                    Button(FL("导入 Google 桌面客户端 JSON…")) { ui.importing = true }
                    Text(FL("只在此 Mac 使用。点保存后，可选的桌面客户端密钥存入钥匙串。")).font(.caption)
                } else {
                    Picker(FL("账户类型"), selection: $ui.tenantType) {
                        Text(FL("个人 Microsoft 账户")).tag("consumers")
                        Text(FL("工作或学校账户")).tag("organizations")
                        Text(FL("个人和组织账户")).tag("common")
                        Text(FL("单个组织")).tag("tenant")
                    }
                    if ui.tenantType == "tenant" { TextField("Directory (tenant) ID", text: $ui.tenantID) }
                    Text("Microsoft Entra · Mobile and desktop applications · http://localhost · Files.Read").font(.caption)
                }
                HStack {
                    Button(FL("保存本机配置")) { save() }.disabled(ui.clientID.isEmpty || busy || locked)
                    if configured { Button(FL("取消")) { ui.edits = false; ui.imported = nil; ui.message = nil } }
                }
            } else {
                Text(service == .googleDrive ? FL("仅列出你在 Google Drive 中选择的文件") : FL("以只读方式浏览 OneDrive")).font(.caption)
                Button(FL("添加账户…")) { perform { try await accounts.addAccount(service) } }.disabled(busy)
                if !locked { Button(FL("本机 OAuth 配置")) { ui.edits = true; ui.message = nil } }
                if !localAccounts.isEmpty {
                    FlayerScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(localAccounts) { account in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(account.displayName)
                                    if account.state == .needsSignIn { Text(FL("请重新登录")).font(.caption) }
                                    HStack {
                                        Button(FL("重新登录")) { perform { try await accounts.signInAgain(account) } }
                                        if service == .googleDrive {
                                            Button(FL("选择视频…")) { perform { try await accounts.pickGoogleVideos(account) } }
                                        }
                                        Button(FL("移除本机账户…"), role: .destructive) { ui.removing = account }
                                    }.disabled(busy)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: min(240, CGFloat(localAccounts.count * 76)))
                }
            }
            if busy {
                HStack { ProgressView().controlSize(.small); Button(FL("取消")) { ui.task?.cancel(); accounts.cancelSignIn() } }
            }
            if let text = ui.message { Text(text).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(22).frame(minWidth: 460)
        .onAppear {
            let local = preferences.value.cloudDeveloper
            ui.clientID = service == .oneDrive ? local.oneDriveClientID : local.googleClientID
            if UUID(uuidString: local.oneDriveAuthority) != nil { ui.tenantType = "tenant"; ui.tenantID = local.oneDriveAuthority }
            else { ui.tenantType = local.oneDriveAuthority }
        }
        .onDisappear { ui.task?.cancel(); if busy { accounts.cancelSignIn() } }
        .fileImporter(isPresented: $ui.importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let permitted = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                guard permitted else { throw CloudHubClient.Failure.invalid }
                let f = try FileHandle(forReadingFrom: url); defer { try? f.close() }
                let data = try f.read(upToCount: 64 * 1024 + 1) ?? Data()
                let parsed = try CloudHubClient.installedGoogle(data)
                ui.imported = parsed; ui.clientID = parsed.id; ui.message = nil
            } catch { if (error as NSError).code != NSUserCancelledError { ui.message = CloudHubClient.Failure.invalid.localizedDescription } }
        }
        .alert(FL("移除本机账户…"), isPresented: Binding(get: { ui.removing != nil }, set: { if !$0 { ui.removing = nil } }), presenting: ui.removing) { account in
            Button(FL("取消"), role: .cancel) {}
            Button(FL("移除本机账户…"), role: .destructive) { perform { _ = try await accounts.removeAccount(account); return nil } }
        } message: { _ in Text(FL("只移除此 Mac 保存的授权和列表，不会删除网盘文件。")) }
    }

    private func perform(_ body: @escaping @MainActor () async throws -> CloudGooglePickResult?) {
        guard ui.task == nil else { return }
        ui.message = nil
        ui.task = Task { @MainActor in
            defer { ui.task = nil; refreshed() }
            do { let result = try await body(); ui.message = result?.message }
            catch is CancellationError { }
            catch let failure as CloudSignInFailure { ui.message = failure.errorDescription }
            catch let failure as CloudError { ui.message = failure.errorDescription }
            catch { ui.message = CloudSignInFailure.network.errorDescription }
        }
    }

    private func save() {
        do {
            let authority = ui.tenantType == "tenant" ? ui.tenantID : ui.tenantType
            let client = try ui.imported ?? CloudHubClient.identifier(ui.clientID, service: service, microsoftAuthority: authority)
            try preferences.saveCloudClient(client)
            accounts.configurationDidChange()
            ui.imported = nil; ui.edits = false; ui.message = FL("本机配置已保存，请选择添加账户。")
        } catch let failure as CloudHubClient.Failure { ui.message = failure.errorDescription }
        catch let failure as CloudError { ui.message = failure.errorDescription }
        catch { ui.message = FL("无法保存本机配置") }
    }
}

@MainActor private final class CloudHubSheetState: ObservableObject {
    @Published var edits = false
    @Published var clientID = ""
    @Published var tenantType = "consumers"
    @Published var tenantID = ""
    @Published var importing = false
    @Published var imported: CloudHubClient?
    @Published var removing: CloudAccount?
    @Published var message: String?
    @Published var task: Task<Void, Never>?
}
