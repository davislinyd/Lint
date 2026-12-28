#!/usr/bin/env python3
"""Summarize isolated evidence without copying raw diagnostics into the repository."""
import argparse
import collections
import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--study', type=pathlib.Path, default=ROOT / '.build/runtime-study')
args = parser.parse_args()
args.study = args.study.resolve()
args.study.relative_to(ROOT / '.build')
runs = {}
for path in sorted((args.study / 'results').glob('*/result.json')):
    run = json.loads(path.read_text())
    runs[path.parent.name] = run
lines = [
    '# 本機推論執行環境實測', '',
    '候選版本：llama.cpp v1.0.0 / b12359；基準：b11046。MLX Swift LM 3.32.3 / MLX Swift 0.32.3。', '',
    '這是整體部署配置比較；量化、template 與快取重用方式不同，不能把差異全部歸因於推論引擎。',
    '載入計時在模型驗證之後開始，通常已有檔案系統快取，不代表冷磁碟。背景記憶體與 swap 沒有重設。', '',
    '採用決策與限制見 [DECISION.md](DECISION.md)；語意人工複核見 [QUALITY_REVIEW.md](QUALITY_REVIEW.md)。', '',
    '## 延遲', '',
    '| 配置 | 輸入 | 次數 | 首內容 p50 / p95（秒） | 完整答案 p50 / p95（秒） |',
    '|---|---|---:|---:|---:|',
]
for name, run in runs.items():
    if run['phase'] != 'latency':
        continue
    for category, summary in run.get('summary', {}).items():
        display = name + ('（計時無效）' if run.get('validTiming') is False else '')
        lines.append(f"| {display} | {category} | {summary['count']} | {summary['firstTokenP50']:.3f} / {summary['firstTokenP95']:.3f} | {summary['p50']:.3f} / {summary['p95']:.3f} |")
lines += ['', 'p95 使用 nearest-rank；每類 10 次時等同最大值。首次請求另列，不混入穩態統計。', '',
          '## 首次請求與連續 100 次', '',
          '| 測試 | 首次首內容 / 完整答案（秒） | 連續請求數 | 完整答案 p50 / p95（秒） | footprint 首尾視窗變化（MiB） |',
          '|---|---:|---:|---:|---:|']
for name, run in runs.items():
    first = run.get('firstRequest')
    if not first:
        continue
    initial = f"{first['firstTokenSeconds']:.3f} / {first['seconds']:.3f}"
    summary = next(iter(run.get('summary', {}).values()), {}) if run['phase'] == 'soak' else {}
    steady = f"{summary['p50']:.3f} / {summary['p95']:.3f}" if summary else '—'
    growth = f"{run['soakFootprintGrowthBytes'] / 2**20:.2f}" if 'soakFootprintGrowthBytes' in run else '—'
    lines.append(f"| {name} | {initial} | {summary.get('count', '—')} | {steady} | {growth} |")
lines += ['', '## 資源與生命週期', '',
          '| 測試 | 新行程載入（秒） | 行程 footprint 峰值（MiB） | GPU 使用增量峰值（MiB） | 系統 wired 增量峰值（MiB） | swap 增量（MiB） | 狀態 |',
          '|---|---:|---:|---:|---:|---:|---|']
for name, run in runs.items():
    if run['phase'] in ['quality', 'stop-loading']:
        continue
    samples = run.get('memorySamples', [])
    wired = max((s['systemWiredBytes'] for s in samples), default=0) - (samples[0]['systemWiredBytes'] if samples else 0)
    swap = max((s['swapUsedMiB'] for s in samples), default=0) - (samples[0]['swapUsedMiB'] if samples else 0)
    gpu = 'n/a'
    if samples and 'gpuInUseBytes' in samples[0]:
        gpu = f"{(max(s['gpuInUseBytes'] for s in samples) - samples[0]['gpuInUseBytes']) / 2**20:.1f}"
    status = run.get('error') or ('計時無效' if run.get('validTiming') is False else '完成')
    thermal = sorted({s['thermalState'] for s in samples if s.get('thermalState') not in [None, 'unmeasured']})
    if thermal:
        status += ' / ' + ', '.join(thermal)
    lines.append(f"| {name} | {run.get('loadSeconds', 0):.3f} | {(run.get('peakPhysicalBytes') or 0) / 2**20:.1f} | {gpu} | {wired / 2**20:.1f} | {swap:.1f} | {status} |")
lines += ['', '資源每秒取樣一次，峰值是觀測最大值。Footprint、GPU、系統 wired 與 MLX allocator 互有重疊，不可相加；系統與 GPU 增量也可能含背景活動。', '',
          '## 取消、優先權與卸載', '',
          '| 測試 | 串流取消後恢復（秒） | 非串流取消後恢復（秒） | Lint 中斷外部請求 | 休眠／重載後答案（秒） | 休眠／卸載後 footprint：立即 / 5 秒（MiB） |',
          '|---|---:|---:|---|---:|---:|']
for name, run in runs.items():
    if run['phase'] != 'compat':
        continue
    def seconds(key):
        value = run.get(key, {}).get('seconds')
        return f'{value:.3f}' if value is not None else '—'
    residual = run.get('sleepMemory', {}).get('physicalBytes')
    residual = f'{residual / 2**20:.1f}' if residual is not None else '—'
    later = run.get('unloadedAfter5Seconds', {}).get('physicalBytes')
    residual += ' / ' + (f'{later / 2**20:.1f}' if later is not None else '—')
    lines.append(f"| {name} | {seconds('afterCancel')} | {seconds('afterNonStreamingCancel')} | {run.get('priorityProxy', '—')} | {seconds('afterSleep')} | {residual} |")
lines += ['', 'MLX 的 unloaded 事件與 allocator 清空不代表行程 footprint 已歸零；表中保留實際殘留。來源切換仍由既有 App 生命週期測試驗證，PoC 不具備正式替代資格。', '',
          '## 啟動途中停止', '',
          '| 測試 | readiness 前送出 SIGTERM | 停止耗時（秒） | 退出碼 |',
          '|---|---|---:|---:|']
for name, run in runs.items():
    stopped = run.get('stopLoading')
    if stopped:
        lines.append(f"| {name} | {stopped['beforeReady']} | {stopped['stopSeconds']:.3f} | {stopped['exitCode']} |")
lines += ['',
          '## 寫作品質', '', '| 測試 | 案例數 | 觸發檢查的案例數 | 請求失敗 | 檢查類型 |', '|---|---:|---:|---:|---|']
quality = {}
for run in runs.values():
    if run['phase'] != 'quality':
        continue
    for summary in run['results']:
        path = ROOT / '.build/eval' / (summary['label'] + '.json')
        data = json.loads(path.read_text())
        quality[summary['label']] = data
        counts = collections.Counter(f.split(':')[0] for r in data['results'] for f in r['failures'])
        errors = sum(r['output'].startswith('<<request failed') for r in data['results'])
        lines.append(f"| {summary['label']} | {len(data['results'])} | {sum(bool(r['failures']) for r in data['results'])} | {errors} | " + ', '.join(f'{k}: {v}' for k, v in sorted(counts.items())) + ' |')
lines += ['', '原 b11046 Qwen 0.3/r1 有主機中斷，驗收使用 awake 重驗；原 b12359 E4B t0 有傳輸失敗，驗收使用 close 修正後四輪。原始資料保留。',
          '自動檢查不能證明語意保真。採用前仍須逐筆檢視新增失敗與改變的答案。', '',
          '## 確定性比較新增的失敗案例', '']
review = {}
for model in ['e4b', 'qwen']:
    base = quality.get(f'b11046-{model}-t0-r0')
    for candidate in [f'b12359-{model}', f'b12359-{model}-close', f'mlx-{model}']:
        current = quality.get(candidate + '-t0-r0')
        if not base or not current:
            continue
        previous = {r['id']: r for r in base['results']}
        differences = []
        for row in current['results']:
            old = previous[row['id']]
            added = sorted(set(row['failures']) - set(old['failures']))
            if added:
                differences.append({'id': row['id'], 'input': row['input'], 'before': old['output'],
                                    'after': row['output'], 'addedFailures': added})
        review[candidate] = differences
        lines.append(f"- {candidate}: " + (', '.join(r['id'] for r in differences) or 'none') + '.')
lines += ['', '## 採用門檻', '',
          '- b12359：無新增重大功能或品質失敗；匹配工作負載的 p95 完整答案時間與記憶體各不得惡化超過 10%。',
          '- MLX：相較調校後的 b12359，p95 完整答案時間降低至少 20%，或記憶體降低至少 25%；另一項不得惡化超過 10%，且不得增加重大語意或文法錯誤。',
          '- 缺少測試、被中止的測試、尚未解決的品質退步或無法穩定歸因的資源差異，均不視為通過。', '',
          '改變的答案記錄於 `review.json`；完整原始證據保留於各測試的本機結果檔。', '']
(args.study / 'REPORT.md').write_text('\n'.join(lines))
(args.study / 'review.json').write_text(json.dumps(review, ensure_ascii=False, indent=2) + '\n')
print(args.study / 'REPORT.md')
