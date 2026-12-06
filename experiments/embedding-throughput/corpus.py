# Ablation corpus: synthetic bilingual meeting passages tokenized with the model tokenizer.
# Usage: corpus.py TOKENIZER.json OUTPUT.json
# Mirrors the generator in EmbeddingThroughputBenchmarkTests: one hour of English and one hour
# of Chinese turns, windowed like SemanticSource.windows (30 s, 5 s gap, 1,000 characters),
# plus a title, long notes and a summary per meeting. Passages over 512 tokens are halved.
import json, random, sys
from tokenizers import Tokenizer

tok = Tokenizer.from_file(sys.argv[1]); tok.no_padding(); tok.no_truncation()
out = sys.argv[2]
rng = random.Random(7)
EN = ("team project schedule review budget design customer release plan update risk "
      "timeline feature test data report question decision action meeting next week "
      "estimate migration server client feedback priority owner draft document").split()
ZH = list("我们今天讨论项目进度预算设计客户发布计划更新风险时间功能测试数据报告问题决定行动会议下周估计迁移服务器反馈优先负责草稿文档需要确认安排")

def en(words):
    s = [rng.choice(EN) for _ in range(max(1, words))]
    s[0] = s[0].capitalize()
    return " ".join(s) + "."

def zh(chars):
    return "".join(rng.choice(ZH) for _ in range(max(1, chars))) + "。"

def meeting(lang, seconds=3600):
    segs, t = [], 0.0
    while t < seconds:
        d = rng.uniform(1.5, 12)
        text = en(round(d * 2.6)) if lang == "en" else zh(round(d * 4.5))
        segs.append((t, t + d, text))
        r = rng.random()
        t += d + (rng.uniform(0.1, 1.5) if r < .85 else rng.uniform(1.5, 5) if r < .95 else rng.uniform(5, 20))
    windows, cur = [], []
    for s in segs:
        if cur and (s[1] - cur[0][0] > 30 or s[0] - cur[-1][1] > 5 or sum(len(c[2]) for c in cur) + len(s[2]) > 1000):
            windows.append(" ".join(c[2] for c in cur)); cur = []
        cur.append(s)
    windows.append(" ".join(c[2] for c in cur))
    f = en if lang == "en" else zh
    notes = " ".join(f(14 if lang == "en" else 30) for _ in range(40))
    summary = " ".join(f(14 if lang == "en" else 30) for _ in range(80))
    return [f(5 if lang == "en" else 8), notes, summary] + windows

def parts(text):
    if len(tok.encode(text).ids) <= 512: return [text]
    m = len(text) // 2
    return parts(text[:m]) + parts(text[m:])

passages = [p for lang in ("en", "zh") for w in meeting(lang) for p in parts(w)]
items = [{"text": p, "ids": tok.encode(p).ids} for p in passages]
json.dump(items, open(out, "w"), ensure_ascii=False)
lens = sorted(len(i["ids"]) for i in items)
print(len(items), "passages; tokens p50", lens[len(lens)//2], "p90", lens[int(len(lens)*.9)], "max", lens[-1],
      "<=128:", sum(l <= 128 for l in lens), "<=256:", sum(l <= 256 for l in lens))
