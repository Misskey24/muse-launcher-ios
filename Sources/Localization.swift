import Foundation

enum ThemeMode: String, Codable, CaseIterable {
    case system
    case light
    case dark
}

enum LanguageMode: String, Codable, CaseIterable {
    case system
    case zh
    case en
}

/// In-code bilingual string table (clean-room wording). Switching language
/// re-renders native UI immediately; the web page language follows iOS.
enum L10n {
    static func resolvedLanguage(_ mode: LanguageMode) -> LanguageMode {
        switch mode {
        case .zh, .en:
            return mode
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.lowercased().hasPrefix("zh") ? .zh : .en
        }
    }

    static func text(_ key: String, language: LanguageMode) -> String {
        guard let entry = table[key] else { return key }
        return resolvedLanguage(language) == .zh ? entry.zh : entry.en
    }

    private struct Entry {
        let zh: String
        let en: String
    }

    private static let table: [String: Entry] = [
        // Toolbar / navigation
        "back": Entry(zh: "后退", en: "Back"),
        "forward": Entry(zh: "前进", en: "Forward"),
        "reload": Entry(zh: "刷新", en: "Reload"),
        "open_in_safari": Entry(zh: "在 Safari 打开", en: "Open in Safari"),
        "settings": Entry(zh: "设置", en: "Settings"),
        "account_list": Entry(zh: "账号列表", en: "Accounts"),
        "return_to_claude": Entry(zh: "返回 Muse", en: "Back to Muse"),
        "external_site": Entry(zh: "外部网站", en: "External site"),
        // Account bar / list
        "add": Entry(zh: "添加", en: "Add"),
        "add_account": Entry(zh: "新增账号", en: "Add Account"),
        "edit_account": Entry(zh: "编辑账号", en: "Edit Account"),
        "delete_account": Entry(zh: "删除账号", en: "Delete Account"),
        "delete_account_title": Entry(zh: "删除这个账号？", en: "Delete this account?"),
        "delete_account_message": Entry(
            zh: "该账号的登录状态、Cookie 和网页数据都会被删除，此操作不可恢复。",
            en: "This account's sign-in state, cookies and web data will be deleted. This cannot be undone."
        ),
        "search_accounts": Entry(zh: "搜索名称或标签", en: "Search name or tag"),
        "no_matching_accounts": Entry(zh: "没有匹配的账号", en: "No matching accounts"),
        "logged_in": Entry(zh: "已登录", en: "Signed in"),
        "logged_out": Entry(zh: "未登录", en: "Signed out"),
        "login_unknown": Entry(zh: "登录状态未知", en: "Sign-in state unknown"),
        "empty_title": Entry(zh: "还没有账号", en: "No accounts yet"),
        "empty_message": Entry(
            zh: "添加一个账号，或从加密凭证文件导入。每个账号的登录状态互相隔离。",
            en: "Add an account, or import from an encrypted credential file. Each account's sign-in state is isolated."
        ),
        "import_from_file": Entry(zh: "从加密文件导入账号", en: "Import from credential file"),
        "reorder_hint": Entry(zh: "点「编辑」可拖动排序、滑动删除", en: "Tap Edit to reorder or swipe to delete"),
        // Account form
        "name": Entry(zh: "名称", en: "Name"),
        "name_placeholder": Entry(zh: "账号名称（最多 16 字）", en: "Account name (max 16 characters)"),
        "name_too_long": Entry(zh: "名称最多 16 个字", en: "Name is limited to 16 characters"),
        "avatar_text": Entry(zh: "文字头像", en: "Text avatar"),
        "avatar_text_placeholder": Entry(zh: "最多 2 字，留空用名称首字", en: "Up to 2 characters; blank uses the name initial"),
        "avatar_image": Entry(zh: "图片头像", en: "Image avatar"),
        "pick_image": Entry(zh: "从相册选择", en: "Choose from Photos"),
        "remove_image": Entry(zh: "移除图片", en: "Remove image"),
        "color": Entry(zh: "颜色", en: "Color"),
        "tags": Entry(zh: "标签", en: "Tags"),
        "tags_placeholder": Entry(zh: "逗号分隔，每条最多 8 字", en: "Comma separated, max 8 characters each"),
        "proxy": Entry(zh: "代理（跨端保留）", en: "Proxy (kept for other platforms)"),
        "proxy_placeholder": Entry(zh: "如 http://host:port，iOS 一期不生效", en: "e.g. http://host:port; not applied on iOS yet"),
        "force_proxy": Entry(zh: "强制代理（跨端保留）", en: "Force proxy (kept for other platforms)"),
        "cancel": Entry(zh: "取消", en: "Cancel"),
        "save": Entry(zh: "保存", en: "Save"),
        "delete": Entry(zh: "删除", en: "Delete"),
        "edit": Entry(zh: "编辑", en: "Edit"),
        "done": Entry(zh: "完成", en: "Done"),
        "ok": Entry(zh: "好", en: "OK"),
        // Settings
        "appearance": Entry(zh: "外观", en: "Appearance"),
        "theme": Entry(zh: "主题", en: "Theme"),
        "theme_system": Entry(zh: "跟随系统", en: "System"),
        "theme_light": Entry(zh: "日间", en: "Light"),
        "theme_dark": Entry(zh: "夜间", en: "Dark"),
        "language": Entry(zh: "界面语言", en: "Language"),
        "language_system": Entry(zh: "跟随系统", en: "System"),
        "language_zh": Entry(zh: "简体中文", en: "Simplified Chinese"),
        "language_en": Entry(zh: "English", en: "English"),
        "auto_approve": Entry(zh: "自动审批", en: "Auto-approve"),
        "auto_approve_off": Entry(zh: "关闭（L0）", en: "Off (L0)"),
        "auto_approve_l1": Entry(zh: "仅当前账号（L1）", en: "Current account only (L1)"),
        "auto_approve_note": Entry(
            zh: "自动点击 Muse 的权限审批卡片（永不点击拒绝类按钮）。更高档位需要后台保活，iOS 后台会冻结网页脚本，因此不支持。",
            en: "Automatically taps Muse permission approval cards (never taps deny buttons). Higher levels need background keep-alive, which iOS does not allow for web pages."
        ),
        "auto_approve_confirm_title": Entry(zh: "开启自动审批？", en: "Turn on auto-approve?"),
        "auto_approve_confirm_message": Entry(
            zh: "开启后，当前账号页面出现权限审批卡片时会自动点击允许类按钮。请确认这符合你的使用习惯。",
            en: "When on, permission approval cards on the current account page will be approved automatically. Make sure this matches how you want to work."
        ),
        "enable": Entry(zh: "开启", en: "Turn On"),
        "credentials": Entry(zh: "加密凭证", en: "Encrypted credentials"),
        "export_credentials": Entry(zh: "导出全部账号", en: "Export all accounts"),
        "import_credentials": Entry(zh: "导入账号", en: "Import accounts"),
        "credentials_note": Entry(
            zh: "导出文件（.musecred）包含账号资料与 muse.ai 登录 Cookie，与 Windows 版互通。请妥善保管文件和密码。",
            en: "The export file (.musecred) contains account profiles and muse.ai sign-in cookies, compatible with the Windows app. Keep the file and password safe."
        ),
        "updates": Entry(zh: "更新", en: "Updates"),
        "check_updates": Entry(zh: "检查更新", en: "Check for updates"),
        "checking": Entry(zh: "正在检查…", en: "Checking…"),
        "up_to_date": Entry(zh: "已是最新版本", en: "You are up to date"),
        "update_available": Entry(zh: "有新版本", en: "Update available"),
        "open_download_page": Entry(zh: "打开下载页", en: "Open download page"),
        "update_check_failed": Entry(zh: "检查失败，请稍后再试", en: "Check failed, please try again later"),
        "about": Entry(zh: "关于", en: "About"),
        "version": Entry(zh: "版本", en: "Version"),
        // Credential flows
        "export_password_title": Entry(zh: "设置导出密码", en: "Set export password"),
        "import_password_title": Entry(zh: "输入导入密码", en: "Enter import password"),
        "password": Entry(zh: "密码", en: "Password"),
        "password_again": Entry(zh: "再次输入密码", en: "Enter password again"),
        "password_min_length": Entry(zh: "密码至少 8 个字符", en: "Password must be at least 8 characters"),
        "password_mismatch": Entry(zh: "两次输入的密码不一致", en: "Passwords do not match"),
        "export": Entry(zh: "导出", en: "Export"),
        "import": Entry(zh: "导入", en: "Import"),
        "working": Entry(zh: "处理中…", en: "Working…"),
        "export_done": Entry(zh: "导出文件已生成", en: "Export file is ready"),
        "export_missing_login": Entry(
            zh: "以下账号没有抓到登录状态，导入后需要重新登录：",
            en: "These accounts had no sign-in state captured and will need to sign in again after import:"
        ),
        "import_done": Entry(zh: "导入完成", en: "Import complete"),
        "imported_count": Entry(zh: "已追加导入账号数：", en: "Accounts imported: "),
        "import_need_relogin": Entry(
            zh: "以下账号登录状态恢复失败，资料已保留，请手动重新登录：",
            en: "Sign-in state could not be restored for these accounts; profiles were kept, please sign in again:"
        ),
        "credential_error": Entry(zh: "密码错误或文件损坏", en: "Wrong password or corrupted file"),
        "credential_version_error": Entry(zh: "不支持此账号归档版本", en: "Unsupported credential archive version"),
        "no_accounts_to_export": Entry(zh: "没有可导出的账号", en: "No accounts to export"),
        // Persistence / recovery
        "recovered_notice": Entry(
            zh: "账号数据主文件损坏，已从备份恢复。损坏文件已留底保存。",
            en: "The main account data file was corrupted and has been restored from backup. The corrupted file was kept aside."
        ),
        "load_failed_title": Entry(zh: "账号数据无法读取", en: "Account data cannot be read"),
        "load_failed_message": Entry(
            zh: "主文件和备份都已损坏。为避免覆盖原有登录数据，应用已停止加载账号。损坏文件保留在应用数据目录中，可尝试手动修复后重启应用；或归档损坏文件后从空白开始（登录状态将丢失）。",
            en: "Both the main file and its backup are corrupted. To avoid overwriting existing sign-in data, account loading has stopped. Corrupted files are kept in the app data folder; fix them manually and relaunch, or archive them and start fresh (sign-in states will be lost)."
        ),
        "start_fresh": Entry(zh: "归档损坏文件并从空白开始", en: "Archive corrupted files and start fresh"),
        "save_failed": Entry(zh: "保存失败，修改未生效", en: "Save failed; changes were not applied")
    ]
}
