#!/usr/bin/env python3
"""从 LiteLLM 价格表生成内置兜底价格（Sources/CCBarCore/Cost/BuiltinPricing.swift）。
用法：python3 scripts/dev/gen-pricing.py [litellm.json]
"""
import json, re, sys, urllib.request

URL = "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
PREFIXES = ("claude-opus-", "claude-sonnet-", "claude-haiku-", "claude-fable-", "claude-3",
            "gpt-5", "gpt-6", "gpt-4.1", "o3", "o4-mini", "codex-")

src = sys.argv[1] if len(sys.argv) > 1 else None
data = json.load(open(src)) if src else json.load(urllib.request.urlopen(URL))
rows = []
for k, v in sorted(data.items()):
    if "/" in k or not isinstance(v, dict) or not k.startswith(PREFIXES):
        continue
    if re.search(r"-(\d{8}|\d{4}-\d{2}-\d{2})$", k) or any(x in k for x in ("healthcare", "law", "cyber", "audio", "realtime", "search", "image", "transcribe", "tts")):
        continue
    i, o = v.get("input_cost_per_token"), v.get("output_cost_per_token")
    if not i or not o:
        continue
    cr = v.get("cache_read_input_token_cost") or 0
    cw = v.get("cache_creation_input_token_cost") or 0
    cw1h = v.get("cache_creation_input_token_cost_above_1hr") or 0
    rows.append((k, i, o, cr, cw, cw1h))

def f(x): return f"{x * 1e6:g}"
out = ["// 自动生成：scripts/dev/gen-pricing.py（来源 LiteLLM），单位：美元 / 百万 token", "",
       "enum BuiltinPricing {", "    static let perMillion: [String: (Double, Double, Double, Double, Double)] = ["]
for k, i, o, cr, cw, cw1h in rows:
    out.append(f'        "{k}": ({f(i)}, {f(o)}, {f(cr)}, {f(cw)}, {f(cw1h)}),')
out += ["    ]", "}", ""]
open("Sources/CCBarCore/Cost/BuiltinPricing.swift", "w").write("\n".join(out))
print(f"{len(rows)} models")
