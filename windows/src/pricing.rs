//! 价格表：内置兜底 + 每天从 LiteLLM 更新

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

use serde::{Deserialize, Serialize};

use crate::cost::Tokens;
use crate::util;

/// 每 token 美元价格
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct Price {
    pub input: f64,
    pub output: f64,
    pub cache_read: f64,
    pub cache_write: f64,
    pub cache_write_1h: f64,
}

impl Price {
    fn new(input: f64, output: f64, cache_read: f64, cache_write: f64, cache_write_1h: f64) -> Self {
        Price {
            input,
            output,
            cache_read: if cache_read > 0.0 { cache_read } else { input * 0.1 },
            cache_write: if cache_write > 0.0 { cache_write } else { input },
            cache_write_1h: if cache_write_1h > 0.0 { cache_write_1h } else { input * 2.0 },
        }
    }
    pub fn cost(&self, t: &Tokens) -> f64 {
        t.input as f64 * self.input
            + t.output as f64 * self.output
            + t.cache_read as f64 * self.cache_read
            + t.cache_write as f64 * self.cache_write
            + t.cache_write_1h as f64 * self.cache_write_1h
    }
}

#[derive(Serialize, Deserialize)]
struct Cached {
    fetched_at: f64,
    models: HashMap<String, Price>,
}

pub struct Pricing {
    inner: Mutex<Inner>,
}

struct Inner {
    table: HashMap<String, Price>,
    resolved: HashMap<String, Option<Price>>,
    updated_at: Option<f64>,
}

const REMOTE: &str = "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json";

fn cache_file() -> std::path::PathBuf {
    util::local_data().join("pricing.json")
}

pub fn shared() -> &'static Pricing {
    static P: OnceLock<Pricing> = OnceLock::new();
    P.get_or_init(|| {
        let mut table = HashMap::new();
        for (k, v) in crate::builtin_pricing::PER_MILLION {
            table.insert(k.to_string(), Price::new(v[0] / 1e6, v[1] / 1e6, v[2] / 1e6, v[3] / 1e6, v[4] / 1e6));
        }
        let mut updated_at = None;
        if let Some(c) = std::fs::read(cache_file()).ok().and_then(|b| serde_json::from_slice::<Cached>(&b).ok()) {
            table.extend(c.models);
            updated_at = Some(c.fetched_at);
        }
        Pricing { inner: Mutex::new(Inner { table, resolved: HashMap::new(), updated_at }) }
    })
}

impl Pricing {
    pub fn updated_at(&self) -> Option<f64> {
        self.inner.lock().unwrap().updated_at
    }

    /// 超过 24 小时则从 LiteLLM 拉取最新价格；返回是否有更新
    pub fn refresh_if_needed(&self) -> bool {
        if let Some(at) = self.updated_at() {
            if util::now() - at < 86400.0 {
                return false;
            }
        }
        let Ok(data) = crate::http::request("GET", REMOTE, &[("Accept", "*/*")], None) else { return false };
        let Some(json) = util::parse_obj(&data) else { return false };
        let mut models = HashMap::new();
        for (key, value) in json {
            if key.contains('/') {
                continue;
            }
            let Some(v) = value.as_object() else { continue };
            let (Some(input), Some(output)) = (util::f(v, "input_cost_per_token"), util::f(v, "output_cost_per_token")) else { continue };
            let k = key.to_lowercase();
            if !["claude", "gpt", "o1", "o3", "o4", "codex", "gemini"].iter().any(|p| k.starts_with(p)) {
                continue;
            }
            models.insert(k, Price::new(input, output,
                util::f(v, "cache_read_input_token_cost").unwrap_or(0.0),
                util::f(v, "cache_creation_input_token_cost").unwrap_or(0.0),
                util::f(v, "cache_creation_input_token_cost_above_1hr").unwrap_or(0.0)));
        }
        if models.len() <= 20 {
            return false;
        }
        let cached = Cached { fetched_at: util::now(), models };
        if let Ok(b) = serde_json::to_vec(&cached) {
            let _ = util::atomic_write(&cache_file(), &b);
        }
        let mut g = self.inner.lock().unwrap();
        g.table.extend(cached.models);
        g.resolved.clear();
        g.updated_at = Some(cached.fetched_at);
        true
    }

    /// 按模型名查价：精确 → 去除日期后缀 → 最长前缀
    pub fn price(&self, model: &str) -> Option<Price> {
        let mut g = self.inner.lock().unwrap();
        if let Some(hit) = g.resolved.get(model) {
            return *hit;
        }
        let r = lookup(&g.table, model);
        g.resolved.insert(model.to_string(), r);
        r
    }
}

fn lookup(table: &HashMap<String, Price>, model: &str) -> Option<Price> {
    let mut name = model.to_lowercase();
    if let Some(i) = name.rfind('/') {
        name = name[i + 1..].to_string();
    }
    name = name.replace("[1m]", "");
    if let Some(p) = table.get(&name) {
        return Some(*p);
    }
    let stripped = strip_date(&name);
    if let Some(p) = table.get(&stripped) {
        return Some(*p);
    }
    // 例如 gpt-6.2-sol-high → gpt-6.2-sol
    table
        .iter()
        .filter(|(k, _)| k.len() >= 5 && stripped.starts_with(k.as_str()))
        .max_by_key(|(k, _)| k.len())
        .map(|(_, p)| *p)
}

/// 去掉 -20250101 或 -2025-01-01 结尾
fn strip_date(s: &str) -> String {
    let b = s.as_bytes();
    let digits = |r: &[u8]| r.iter().all(|c| c.is_ascii_digit());
    if b.len() > 9 && b[b.len() - 9] == b'-' && digits(&b[b.len() - 8..]) {
        return s[..s.len() - 9].to_string();
    }
    if b.len() > 11 && b[b.len() - 11] == b'-' && b[b.len() - 6] == b'-' && b[b.len() - 3] == b'-'
        && digits(&b[b.len() - 10..b.len() - 6]) && digits(&b[b.len() - 5..b.len() - 3]) && digits(&b[b.len() - 2..])
    {
        return s[..s.len() - 11].to_string();
    }
    s.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_date_suffixes() {
        assert_eq!(strip_date("claude-sonnet-4-5-20250929"), "claude-sonnet-4-5");
        assert_eq!(strip_date("gpt-4o-2024-08-06"), "gpt-4o");
        assert_eq!(strip_date("gpt-6.2-sol"), "gpt-6.2-sol");
    }

    #[test]
    fn lookup_prefers_longest_prefix() {
        let mut t = HashMap::new();
        t.insert("gpt-6.2".to_string(), Price::new(1.0, 1.0, 0.0, 0.0, 0.0));
        t.insert("gpt-6.2-sol".to_string(), Price::new(2.0, 2.0, 0.0, 0.0, 0.0));
        assert_eq!(lookup(&t, "gpt-6.2-sol-high").unwrap().input, 2.0);
        assert_eq!(lookup(&t, "openai/GPT-6.2-SOL").unwrap().input, 2.0);
        assert!(lookup(&t, "unknown-model").is_none());
    }
}
