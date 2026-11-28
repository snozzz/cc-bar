//! 各 AI 服务的适配器：读写 CLI 凭据、识别账号、查询额度。所有方法都是阻塞的，在后台线程调用。

pub mod antigravity;
pub mod claude;
pub mod codex;
pub mod google_login;
pub mod oauth_client;

use std::path::Path;

use crate::model::*;

pub trait Provider: Send + Sync {
    fn id(&self) -> ProviderId;

    /// CLI 当前正在使用的凭据；未登录返回 None
    fn read_live(&self) -> Option<Credential>;

    /// 识别凭据属于哪个账号
    fn identify(&self, c: &Credential) -> PResult<AccountIdentity>;

    /// 查询额度；若刷新了 token，返回新凭据（调用方负责保存）
    fn fetch_usage(&self, c: &Credential, is_live: bool) -> PResult<(UsageSnapshot, Option<Credential>)>;

    /// 把凭据写回 CLI，使其成为当前账号
    fn activate(&self, c: &Credential) -> PResult<()>;

    /// 用于判断「是否同一份 token」的指纹
    fn fingerprint(&self, c: &Credential) -> String;

    /// 保存前的整理（Claude：oauthAccount 与 token 不一致时重建）
    fn prepare(&self, c: Credential, _identity: &AccountIdentity) -> Credential {
        c
    }

    // MARK: 隔离登录：在临时配置目录运行官方登录命令，不触碰（也不会吊销）CLI 当前的登录

    /// (环境变量, 命令)
    fn isolated_login(&self, _dir: &Path) -> Option<(Vec<(String, String)>, String)> {
        None
    }
    fn read_isolated(&self, _dir: &Path) -> Option<Credential> {
        None
    }
    fn cleanup_isolated(&self, dir: &Path) {
        let _ = std::fs::remove_dir_all(dir);
    }

    // MARK: 工作区（目前仅 Codex）

    fn supports_workspaces(&self) -> bool {
        false
    }
    fn workspaces(&self, _c: &Credential) -> PResult<Vec<Workspace>> {
        Ok(vec![])
    }
    fn selected_workspace(&self, _c: &Credential) -> Option<String> {
        None
    }
    /// 查询其它工作区：只换请求头，绝不刷新 token
    fn fetch_workspace_usage(&self, _c: &Credential, _workspace: &str) -> PResult<UsageSnapshot> {
        Err(ProviderError::Other("不支持工作区".into()))
    }
    /// 切换到指定工作区后的凭据（refresh token 不变）
    fn select_workspace(&self, c: &Credential, _workspace: &str) -> PResult<Credential> {
        Ok(c.clone())
    }
}

pub fn user_agent() -> String {
    format!("cc-bar/{}", crate::util::VERSION)
}
