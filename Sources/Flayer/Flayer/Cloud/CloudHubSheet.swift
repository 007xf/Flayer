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
    @Environment(\.roomInk) private var ink

    private var configured: Bool { accounts.configuredServices.contains(service) }
    private var localAccounts: [CloudAccount] { accounts.accounts.filter { $0.service == service } }
    private var locked: Bool { CloudClientConfiguration(infoDictionary: Bundle.main.infoDictionary, developer: .init()).isConfigured(service) }
    private var busy: Bool { ui.task != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            Text(service.productName).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if ui.edits || !configured { configuration } else { accountList }
            if busy {
                HStack(spacing: FlayerSpace.md) {
                    ProgressView().controlSize(.small)
                    FlayerPillButton(title: FL("取消"), style: .secondary, size: .compact) { ui.task?.cancel(); accounts.cancelSignIn() }
                }
            }
            if let text = ui.message {
                Text(text).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(FlayerSpace.xxl)
        .frame(minWidth: RoomMetrics.dialogWidth, idealWidth: RoomMetrics.dialogWidth)
        .background { Color(nsColor: ink.solid).ignoresSafeArea() }
        .flayerFamilyRoot(.room)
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

    // MARK: Parts

    private func caption(_ text: String) -> some View {
        Text(text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(FL("本机 OAuth 配置")).flayerFont(.roomCategory).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
            FlayerField(placeholder: "Application (client) ID", text: $ui.clientID)
                .onChange(of: ui.clientID) { _, new in if ui.imported?.id != new { ui.imported = nil } }
            if service == .googleDrive {
                FlayerPillButton(title: FL("导入 Google 桌面客户端 JSON…"), style: .secondary) { ui.importing = true }
                caption(FL("只在此 Mac 使用。点保存后，可选的桌面客户端密钥存入钥匙串。"))
            } else {
                FlayerChoiceRow(label: FL("账户类型"), selection: $ui.tenantType, items: [
                    FlayerSegmentItem(value: "consumers", title: FL("个人 Microsoft 账户")),
                    FlayerSegmentItem(value: "organizations", title: FL("工作或学校账户")),
                    FlayerSegmentItem(value: "common", title: FL("个人和组织账户")),
                    FlayerSegmentItem(value: "tenant", title: FL("单个组织")),
                ], preferPopup: true) {
                    Text(FL("账户类型")).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary)
                }
                if ui.tenantType == "tenant" { FlayerField(placeholder: "Directory (tenant) ID", text: $ui.tenantID) }
                caption("Microsoft Entra · Mobile and desktop applications · http://localhost · Files.Read")
            }
        }
    }

    private var accountList: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            caption(service == .googleDrive ? FL("仅列出你在 Google Drive 中选择的文件") : FL("以只读方式浏览 OneDrive"))
            if !localAccounts.isEmpty {
                FlayerScrollView {
                    LazyVStack(alignment: .leading, spacing: FlayerSpace.lg) {
                        ForEach(localAccounts) { account in row(account) }
                    }
                }
                .frame(maxHeight: min(280, CGFloat(localAccounts.count) * 92))
            }
        }
    }

    private func row(_ account: CloudAccount) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(account.displayName).flayerFont(.roomLine).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle).help(account.displayName)
            if account.state == .needsSignIn { Text(FL("请重新登录")).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.warningText) }
            FlayerFlowLayout(spacing: FlayerSpace.sm, lineSpacing: FlayerSpace.sm) {
                FlayerPillButton(title: FL("重新登录"), style: .secondary, size: .compact) { perform { try await accounts.signInAgain(account) } }
                if service == .googleDrive {
                    FlayerPillButton(title: FL("选择视频…"), style: .secondary, size: .compact) { perform { try await accounts.pickGoogleVideos(account) } }
                }
                FlayerPillButton(title: FL("移除本机账户…"), style: .destructive, size: .compact) { ui.removing = account }
            }
            .disabled(busy)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(account.displayName)
    }

    /// One row, as in every dialog: the main button at the far right.
    private var buttons: some View {
        FlayerFlowLayout(spacing: RoomMetrics.heroActionGap, lineSpacing: RoomMetrics.heroActionGap) {
            if ui.edits || !configured {
                if configured {
                    FlayerPillButton(title: FL("取消"), style: .secondary, size: .hero) { ui.edits = false; ui.imported = nil; ui.message = nil }
                }
                close
                FlayerPillButton(title: FL("保存本机配置"), style: .prominent, size: .hero, isEnabled: !ui.clientID.isEmpty && !busy && !locked) { save() }
            } else {
                if !locked { FlayerPillButton(title: FL("本机 OAuth 配置"), style: .secondary, size: .hero) { ui.edits = true; ui.message = nil } }
                close
                FlayerPillButton(title: FL("添加账户…"), style: .prominent, size: .hero, isEnabled: !busy) { perform { try await accounts.addAccount(service) } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var close: some View {
        FlayerPillButton(title: FL("关闭", context: "close"), style: .secondary, size: .hero, isCancel: true) { dismiss() }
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
