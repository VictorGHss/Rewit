#!/usr/bin/env python3
"""
Consolidador de métricas e gerador de relatórios (JSON + Markdown) para F2-DEPLOY-04.2.

Calcula deltas exatos entre snapshots `before` e `after` (sem reset global de
`pg_stat_statements`), analisa planos `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)`,
avalia picos de HikariCP/JVM/Outbox/RateLimiter e relaciona os resultados aos
decision gates documentados em `docs/roadmap/backend-roadmap.md §11`.
"""

from __future__ import annotations

import argparse
import datetime
import json
import re
import sys
from pathlib import Path
from typing import Any


PROM_LINE_RE = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{[^}]*\})?\s+([-+]?[0-9]*\.?[0-9]+(?:[eE][-+]?[0-9]+)?|[+-]?Inf|NaN)$"
)
LABEL_PAIR_RE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')


def parse_prometheus(path: Path) -> list[tuple[str, dict[str, str], float]]:
    if not path.is_file():
        return []
    series: list[tuple[str, dict[str, str], float]] = []
    for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        m = PROM_LINE_RE.match(line)
        if not m:
            continue
        name, raw_labels, raw_val = m.group(1), m.group(2), m.group(3)
        try:
            val = float(raw_val)
        except ValueError:
            continue
        labels: dict[str, str] = {}
        if raw_labels:
            for lm in LABEL_PAIR_RE.finditer(raw_labels[1:-1]):
                labels[lm.group(1)] = lm.group(2)
        series.append((name, labels, val))
    return series


def series_to_map(series: list[tuple[str, dict[str, str], float]]) -> dict[tuple[str, tuple[tuple[str, str], ...]], float]:
    out: dict[tuple[str, tuple[tuple[str, str], ...]], float] = {}
    for name, labels, val in series:
        out[(name, tuple(sorted(labels.items())))] = val
    return out


def parse_redis_info(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    data: dict[str, Any] = {"cmdstats": {}, "stats": {}, "memory": {}}
    section = "root"
    for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("#"):
            header = line.lstrip("#").strip().lower()
            if header in ("stats", "commandstats", "memory", "latency", "slowlog"):
                section = header
            continue
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        if section == "commandstats" and k.startswith("cmdstat_"):
            cmd = k[len("cmdstat_") :]
            kv: dict[str, float] = {}
            for part in v.split(","):
                if "=" in part:
                    pk, pv = part.split("=", 1)
                    try:
                        kv[pk] = float(pv)
                    except ValueError:
                        pass
            data["cmdstats"][cmd] = kv
        elif section == "stats":
            data["stats"][k] = v
        elif section == "memory":
            data["memory"][k] = v
    return data


def parse_explain_output(path: Path) -> list[dict[str, Any]]:
    if not path.is_file():
        return []
    text = path.read_text(encoding="utf-8", errors="replace")
    results: list[dict[str, Any]] = []
    pattern = re.compile(r"--QUERY_START:([A-Za-z0-9_]+)\n(.*?)\n--QUERY_END:\1", re.DOTALL)

    def walk_nodes(node: dict[str, Any], node_types: set[str], indexes: set[str]) -> None:
        nt = node.get("Node Type")
        if nt:
            node_types.add(str(nt))
        idx = node.get("Index Name")
        if idx:
            indexes.add(str(idx))
        for child in node.get("Plans", []) or []:
            walk_nodes(child, node_types, indexes)

    for m in pattern.finditer(text):
        qname = m.group(1)
        body = m.group(2).strip()
        entry: dict[str, Any] = {"query": qname, "parsed": False}
        try:
            parsed = json.loads(body)
            if isinstance(parsed, list) and parsed:
                root = parsed[0]
                plan = root.get("Plan", {})
                node_types: set[str] = set()
                indexes: set[str] = set()
                walk_nodes(plan, node_types, indexes)
                entry.update(
                    {
                        "parsed": True,
                        "planning_time_ms": round(float(root.get("Planning Time", 0.0)), 3),
                        "execution_time_ms": round(float(root.get("Execution Time", 0.0)), 3),
                        "actual_rows": int(plan.get("Actual Rows", 0)),
                        "node_types": sorted(node_types),
                        "indexes_used": sorted(indexes),
                        "has_seq_scan": "Seq Scan" in node_types,
                    }
                )
        except Exception as exc:
            entry["error"] = str(exc)
        results.append(entry)
    return results


def load_json_safe(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return {}


def parse_container_stats(sample_files: list[Path]) -> dict[str, dict[str, Any]]:
    """Extrai picos de CPU/Memória/I/O compatíveis com Docker (NDJSON) e Podman (JSON array)."""
    summary: dict[str, dict[str, Any]] = {}

    def pct_to_float(raw: Any) -> float:
        s = str(raw or "").strip().rstrip("%")
        try:
            return float(s)
        except ValueError:
            return 0.0

    for sf in sample_files:
        text = sf.read_text(encoding="utf-8", errors="replace").strip()
        if not text:
            continue
        entries: list[dict[str, Any]] = []
        try:
            parsed = json.loads(text)
            if isinstance(parsed, list):
                entries = [e for e in parsed if isinstance(e, dict)]
            elif isinstance(parsed, dict):
                entries = [parsed]
        except Exception:
            for line in text.splitlines():
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict):
                        entries.append(obj)
                except Exception:
                    continue
        for item in entries:
            name = str(item.get("Name") or item.get("name") or "unknown")
            cpu = pct_to_float(item.get("CPUPerc") or item.get("cpu_percent"))
            mem_usage = str(item.get("MemUsage") or item.get("mem_usage") or "n/d")
            mem_perc = pct_to_float(item.get("MemPerc") or item.get("mem_percent"))
            net_io = str(item.get("NetIO") or item.get("net_io") or "n/d")
            block_io = str(item.get("BlockIO") or item.get("block_io") or "n/d")
            cur = summary.setdefault(
                name,
                {"samples": 0, "peak_cpu_pct": 0.0, "peak_mem_pct": 0.0, "last_mem_usage": mem_usage, "last_net_io": net_io, "last_block_io": block_io},
            )
            cur["samples"] += 1
            if cpu >= cur["peak_cpu_pct"]:
                cur["peak_cpu_pct"] = round(cpu, 2)
            if mem_perc >= cur["peak_mem_pct"]:
                cur["peak_mem_pct"] = round(mem_perc, 2)
                cur["last_mem_usage"] = mem_usage
            cur["last_net_io"] = net_io
            cur["last_block_io"] = block_io
    return dict(sorted(summary.items()))


def compute_pg_deltas(before: dict[str, Any], after: dict[str, Any]) -> dict[str, Any]:
    b_map = {s["queryid"]: s for s in before.get("stat_statements", []) if "queryid" in s}
    deltas: list[dict[str, Any]] = []
    for row in after.get("stat_statements", []):
        qid = row.get("queryid")
        if not qid:
            continue
        prev = b_map.get(qid, {})
        d_calls = int(row.get("calls", 0)) - int(prev.get("calls", 0))
        d_total = float(row.get("total_exec_time_ms", 0.0)) - float(prev.get("total_exec_time_ms", 0.0))
        d_rows = int(row.get("rows", 0)) - int(prev.get("rows", 0))
        if d_calls <= 0:
            continue
        deltas.append(
            {
                "queryid": qid,
                "delta_calls": d_calls,
                "delta_total_exec_time_ms": round(d_total, 3),
                "delta_mean_exec_time_ms": round(d_total / d_calls, 3),
                "max_exec_time_ms": float(row.get("max_exec_time_ms", 0.0)),
                "delta_rows": d_rows,
                "query_sample": row.get("query_sample", ""),
            }
        )
    deltas.sort(key=lambda x: x["delta_total_exec_time_ms"], reverse=True)
    b_db = before.get("stat_database", {})
    a_db = after.get("stat_database", {})
    return {
        "cache_hit_ratio_after": a_db.get("cache_hit_ratio"),
        "delta_xact_commit": int(a_db.get("xact_commit", 0)) - int(b_db.get("xact_commit", 0)),
        "delta_xact_rollback": int(a_db.get("xact_rollback", 0)) - int(b_db.get("xact_rollback", 0)),
        "delta_deadlocks": int(a_db.get("deadlocks", 0)) - int(b_db.get("deadlocks", 0)),
        "delta_temp_files": int(a_db.get("temp_files", 0)) - int(b_db.get("temp_files", 0)),
        "locks_after": after.get("locks_summary", []),
        "activity_after": after.get("activity_by_state", []),
        "top_statements_delta": deltas[:15],
    }


def extract_hikari_and_rewit_metrics(
    before_series: list[tuple[str, dict[str, str], float]],
    after_series: list[tuple[str, dict[str, str], float]],
    sample_files: list[Path],
    duration_seconds: float,
) -> dict[str, Any]:
    b_map = series_to_map(before_series)
    a_map = series_to_map(after_series)

    pools: dict[str, dict[str, Any]] = {}
    for pool in ("rewit-app-pool", "rewit-media-pool", "rewit-mod-pool"):
        pools[pool] = {
            "peak_active": 0.0,
            "peak_pending": 0.0,
            "max_connections": 0.0,
            "delta_timeouts": 0.0,
            "delta_acquire_count": 0.0,
            "delta_acquire_sum_seconds": 0.0,
            "exercised": False,
        }

    all_snapshots = [before_series] + [parse_prometheus(p) for p in sample_files] + [after_series]
    peak_heap = 0.0
    peak_threads = 0.0
    min_rl_backend_avail = 1.0
    peak_outbox_pending = 0.0
    peak_outbox_oldest_age = 0.0

    for snap in all_snapshots:
        heap_sum = 0.0
        for name, labels, val in snap:
            pool = labels.get("pool")
            if pool in pools:
                if name == "hikaricp_connections_active":
                    pools[pool]["peak_active"] = max(pools[pool]["peak_active"], val)
                elif name == "hikaricp_connections_pending":
                    pools[pool]["peak_pending"] = max(pools[pool]["peak_pending"], val)
                elif name == "hikaricp_connections_max":
                    pools[pool]["max_connections"] = max(pools[pool]["max_connections"], val)
            if name == "jvm_memory_used_bytes" and labels.get("area") == "heap":
                heap_sum += val
            elif name == "jvm_threads_live_threads":
                peak_threads = max(peak_threads, val)
            elif name == "rewit_rate_limit_backend_available":
                min_rl_backend_avail = min(min_rl_backend_avail, val)
            elif name == "rewit_outbox_pending":
                peak_outbox_pending = max(peak_outbox_pending, val)
            elif name == "rewit_outbox_oldest_pending_age":
                peak_outbox_oldest_age = max(peak_outbox_oldest_age, val)
        peak_heap = max(peak_heap, heap_sum)

    for (name, ltuple), aval in a_map.items():
        labels = dict(ltuple)
        bval = b_map.get((name, ltuple), 0.0)
        delta = max(0.0, aval - bval)
        pool = labels.get("pool")
        if pool in pools:
            if name == "hikaricp_connections_timeout_total":
                pools[pool]["delta_timeouts"] += delta
            elif name == "hikaricp_connections_acquire_seconds_count":
                pools[pool]["delta_acquire_count"] += delta
            elif name == "hikaricp_connections_acquire_seconds_sum":
                pools[pool]["delta_acquire_sum_seconds"] += delta

    for pool, pdata in pools.items():
        pdata["delta_acquire_sum_seconds"] = round(pdata["delta_acquire_sum_seconds"], 6)
        # Um pool é considerado efetivamente exercitado quando teve aquisições acima do baseline de readiness/startup
        # ou quando conexões ativas foram observadas durante a carga.
        pdata["exercised"] = pdata["delta_acquire_count"] > 0 or pdata["peak_active"] > 0

    rate_limit_decisions: dict[str, float] = {}
    rate_limit_errors = 0.0
    outbox_deltas: dict[str, float] = {}
    gc_pause_count_delta = 0.0
    gc_pause_sum_delta = 0.0

    for (name, ltuple), aval in a_map.items():
        labels = dict(ltuple)
        delta = max(0.0, aval - b_map.get((name, ltuple), 0.0))
        if name == "rewit_rate_limit_decisions_total" and delta > 0:
            key = f"{labels.get('action','?')}:{labels.get('outcome','?')}:{labels.get('source','?')}"
            rate_limit_decisions[key] = rate_limit_decisions.get(key, 0.0) + delta
        elif name == "rewit_rate_limit_backend_errors_total":
            rate_limit_errors += delta
        elif name.startswith("rewit_outbox_") and name.endswith("_total"):
            outbox_deltas[name] = outbox_deltas.get(name, 0.0) + delta
        elif name == "jvm_gc_pause_seconds_count":
            gc_pause_count_delta += delta
        elif name == "jvm_gc_pause_seconds_sum":
            gc_pause_sum_delta += delta

    outbox_completed = outbox_deltas.get("rewit_outbox_messages_completed_total", 0.0)
    outbox_rate = round(outbox_completed / max(duration_seconds, 1.0), 3)

    return {
        "hikari_pools": pools,
        "rate_limit": {
            "min_backend_available": min_rl_backend_avail,
            "delta_backend_errors": rate_limit_errors,
            "decisions_delta": dict(sorted(rate_limit_decisions.items())),
        },
        "outbox": {
            "peak_pending": peak_outbox_pending,
            "peak_oldest_pending_age_seconds": peak_outbox_oldest_age,
            "counters_delta": dict(sorted(outbox_deltas.items())),
            "completed_msgs_per_sec": outbox_rate,
        },
        "jvm": {
            "peak_heap_mib": round(peak_heap / (1024 * 1024), 2),
            "peak_live_threads": peak_threads,
            "delta_gc_pauses": gc_pause_count_delta,
            "delta_gc_pause_seconds": round(gc_pause_sum_delta, 4),
        },
    }


def extract_k6_metrics(k6_summary: dict[str, Any]) -> dict[str, Any]:
    metrics = k6_summary.get("metrics", {})

    def metric_vals(mobj: Any) -> dict[str, Any]:
        if not isinstance(mobj, dict):
            return {}
        inner = mobj.get("values")
        return inner if isinstance(inner, dict) else mobj

    dur = metric_vals(metrics.get("http_req_duration"))
    reqs = metric_vals(metrics.get("http_reqs"))
    failed = metric_vals(metrics.get("http_req_failed"))

    def counter_val(mname: str) -> float:
        return float(metric_vals(metrics.get(mname)).get("count", 0))

    by_category: dict[str, dict[str, float]] = {}
    for mname, mobj in metrics.items():
        if mname.startswith("http_req_duration{category:"):
            cat = mname[len("http_req_duration{category:") :].rstrip("}")
            vals = metric_vals(mobj)
            by_category[cat] = {
                "p50_ms": round(float(vals.get("med", 0.0)), 2),
                "p95_ms": round(float(vals.get("p(95)", 0.0)), 2),
                "p99_ms": round(float(vals.get("p(99)", 0.0)), 2),
                "max_ms": round(float(vals.get("max", 0.0)), 2),
            }

    failed_rate = failed.get("rate", failed.get("value", 0.0))

    return {
        "total_requests": int(reqs.get("count", 0)),
        "requests_per_sec": round(float(reqs.get("rate", 0.0)), 2),
        "http_req_failed_rate": round(float(failed_rate), 5),
        "latency_ms": {
            "p50": round(float(dur.get("med", 0.0)), 2),
            "p95": round(float(dur.get("p(95)", 0.0)), 2),
            "p99": round(float(dur.get("p(99)", 0.0)), 2),
            "avg": round(float(dur.get("avg", 0.0)), 2),
            "max": round(float(dur.get("max", 0.0)), 2),
        },
        "status_counts": {
            "2xx": int(counter_val("rewit_http_2xx")),
            "4xx_non_429": int(counter_val("rewit_http_4xx_non_429")),
            "429": int(counter_val("rewit_http_429")),
            "5xx": int(counter_val("rewit_http_5xx")),
            "transport_or_timeout": int(counter_val("rewit_http_transport_errors")),
        },
        "custom_counters": {
            "retry_after_valid_429": int(counter_val("rewit_429_retry_after_valid")),
            "media_pool_ops": int(counter_val("rewit_media_pool_ops")),
            "mod_pool_ops": int(counter_val("rewit_mod_pool_ops")),
        },
        "by_category_ms": dict(sorted(by_category.items())),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Consolida telemetria e gera relatório F2-DEPLOY-04.2")
    parser.add_argument("--telemetry-dir", required=True)
    parser.add_argument("--k6-summary", required=True)
    parser.add_argument("--explain-file", required=True)
    parser.add_argument("--manifest-file", required=True)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--dataset", required=True)
    parser.add_argument("--seed", required=True)
    parser.add_argument("--duration-seconds", type=float, required=True)
    parser.add_argument("--media-enabled", default="false")
    parser.add_argument("--moderation-enabled", default="false")
    parser.add_argument("--json-out", required=True)
    parser.add_argument("--md-out", required=True)
    args = parser.parse_args()

    tdir = Path(args.telemetry_dir)
    k6_summary = load_json_safe(Path(args.k6_summary))
    manifest = load_json_safe(Path(args.manifest_file))
    pg_before = load_json_safe(tdir / "pg-before.json")
    pg_after = load_json_safe(tdir / "pg-after.json")
    prom_before = parse_prometheus(tdir / "prometheus-before.txt")
    prom_after = parse_prometheus(tdir / "prometheus-after.txt")
    sample_proms = sorted(tdir.glob("prometheus-sample-*.txt"))
    container_stat_files = sorted(tdir.glob("containers-*.json"))
    container_stats = parse_container_stats(container_stat_files)
    redis_before = parse_redis_info(tdir / "redis-before.txt")
    redis_after = parse_redis_info(tdir / "redis-after.txt")
    explain_plans = parse_explain_output(Path(args.explain_file))

    k6_data = extract_k6_metrics(k6_summary)
    pg_delta = compute_pg_deltas(pg_before, pg_after)
    app_metrics = extract_hikari_and_rewit_metrics(prom_before, prom_after, sample_proms, args.duration_seconds)

    # Avaliação frente aos Decision Gates documentados em docs/roadmap/backend-roadmap.md §11
    max_pg_mean = max((s["delta_mean_exec_time_ms"] for s in pg_delta["top_statements_delta"]), default=0.0)
    max_explain_ms = max((p.get("execution_time_ms", 0.0) for p in explain_plans if p.get("parsed")), default=0.0)
    outbox_rate = app_metrics["outbox"]["completed_msgs_per_sec"]

    redis_evalsha_after = redis_after.get("cmdstats", {}).get("evalsha", {})
    redis_evalsha_before = redis_before.get("cmdstats", {}).get("evalsha", {})
    redis_evalsha_calls = int(redis_evalsha_after.get("calls", 0) - redis_evalsha_before.get("calls", 0))
    redis_evalsha_usec_per_call = round(float(redis_evalsha_after.get("usec_per_call", 0.0)), 2)

    media_ops = k6_data["custom_counters"]["media_pool_ops"]
    mod_ops = k6_data["custom_counters"]["mod_pool_ops"]
    pool_coverage = {
        "rewit-app-pool": "exercitado (fluxo principal de leitura/escrita)",
        "rewit-media-pool": (
            f"exercitado ({media_ops} operações de ciclo de vida de mídia)"
            if media_ops > 0
            else "monitorado apenas (nenhuma operação @MediaLifecycleTransactional neste perfil)"
        ),
        "rewit-mod-pool": (
            f"exercitado ({mod_ops} operações administrativas de moderação)"
            if mod_ops > 0
            else "monitorado apenas (nenhuma operação @ModerationTransactional neste perfil)"
        ),
    }

    report: dict[str, Any] = {
        "generated_at_utc": datetime.datetime.now(tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "profile": args.profile,
        "dataset": args.dataset,
        "seed": args.seed,
        "duration_seconds": round(args.duration_seconds, 2),
        "dataset_counts": manifest.get("counts", {}),
        "k6": k6_data,
        "application": app_metrics,
        "pool_coverage": pool_coverage,
        "postgresql": pg_delta,
        "redis": {
            "evalsha_delta_calls": redis_evalsha_calls,
            "evalsha_usec_per_call": redis_evalsha_usec_per_call,
            "used_memory_human_after": redis_after.get("memory", {}).get("used_memory_human", "n/d"),
            "rejected_connections_after": redis_after.get("stats", {}).get("rejected_connections", "n/d"),
        },
        "containers": container_stats,
        "explain_plans": explain_plans,
        "decision_gates_roadmap_s11": {
            "redis_query_cache": {
                "documented_gate": "Latência p99 > 200ms no banco (backend-roadmap.md §11)",
                "observed_http_p99_ms": k6_data["latency_ms"]["p99"],
                "observed_max_pg_mean_ms": round(max_pg_mean, 3),
                "observed_max_pg_single_exec_ms": round(
                    max((s["max_exec_time_ms"] for s in pg_delta["top_statements_delta"]), default=0.0), 3
                ),
                "observed_max_explain_ms": round(max_explain_ms, 3),
                "methodology_note": (
                    "pg_stat_statements fornece mean_exec_time e max_exec_time, mas não p99 SQL nativo. "
                    "O HTTP p99 é medido ponta a ponta pelo k6; EXPLAIN ANALYZE mede execuções pontuais em transação READ ONLY. "
                    "A comparação abaixo é um indicador conservador de triagem, não p99 SQL nativo."
                ),
                "status": "ACIMA_DO_INDICADOR_INVESTIGAR" if max_explain_ms > 200.0 or max_pg_mean > 200.0 else "ABAIXO_DO_GATE_MANTER_SEM_CACHE",
            },
            "external_messaging_broker": {
                "documented_gate": "Outbox no PG > 5.000 msgs/s (backend-roadmap.md §11)",
                "observed_outbox_msgs_per_sec": outbox_rate,
                "observed_peak_pending": app_metrics["outbox"]["peak_pending"],
                "status": "ACIMA_DO_GATE_AVALIAR" if outbox_rate > 5000.0 else "ABAIXO_DO_GATE_MANTER_OUTBOX_PG",
            },
        },
    }

    Path(args.json_out).write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # Geração do relatório Markdown em PT-BR
    lines: list[str] = [
        f"# Relatório de Teste de Carga Rewit — Perfil `{args.profile}` (`{args.dataset}`)",
        "",
        f"- **Gerado em (UTC)**: `{report['generated_at_utc']}`",
        f"- **Perfil**: `{args.profile}` | **Dataset**: `{args.dataset}` | **Seed**: `{args.seed}` | **Duração medida**: `{report['duration_seconds']}s`",
        "",
        "## 1. Resumo HTTP (k6)",
        "",
        "| Métrica | Valor |",
        "| :--- | ---: |",
        f"| Total de requisições | `{k6_data['total_requests']}` |",
        f"| Throughput | `{k6_data['requests_per_sec']} req/s` |",
        f"| Latência p50 / p95 / p99 | `{k6_data['latency_ms']['p50']}ms` / `{k6_data['latency_ms']['p95']}ms` / `{k6_data['latency_ms']['p99']}ms` |",
        f"| HTTP 2xx / 4xx (exceto 429) / 429 / 5xx | `{k6_data['status_counts']['2xx']}` / `{k6_data['status_counts']['4xx_non_429']}` / `{k6_data['status_counts']['429']}` / `{k6_data['status_counts']['5xx']}` |",
        f"| Erros de transporte / timeouts | `{k6_data['status_counts']['transport_or_timeout']}` |",
        f"| Respostas 429 com `Retry-After >= 1` | `{k6_data['custom_counters']['retry_after_valid_429']}` |",
        "",
        "## 2. Pools HikariCP e Cobertura Real",
        "",
        "| Pool | Cobertura nesta rodada | Pico Active | Pico Pending | Timeouts (delta) | Aquisições (delta) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: |",
    ]
    for pname in ("rewit-app-pool", "rewit-media-pool", "rewit-mod-pool"):
        pd = app_metrics["hikari_pools"][pname]
        lines.append(
            f"| `{pname}` | {pool_coverage[pname]} | `{pd['peak_active']}` | `{pd['peak_pending']}` | `{pd['delta_timeouts']}` | `{pd['delta_acquire_count']}` |"
        )

    lines.extend(
        [
            "",
            "## 3. Rate Limiting (Redis TLS), Outbox e JVM",
            "",
            f"- **Rate Limit `backend_available` mínimo**: `{app_metrics['rate_limit']['min_backend_available']}` | **Erros de backend (delta)**: `{app_metrics['rate_limit']['delta_backend_errors']}`",
            f"- **Redis `EVALSHA` (delta chamadas / média µs)**: `{redis_evalsha_calls}` / `{redis_evalsha_usec_per_call} µs` | **Memória Redis**: `{report['redis']['used_memory_human_after']}`",
            f"- **Outbox**: pico `pending={app_metrics['outbox']['peak_pending']}`, idade máx `oldest_pending_age={app_metrics['outbox']['peak_oldest_pending_age_seconds']}s`, taxa drenada `{outbox_rate} msgs/s`",
            f"- **JVM**: pico heap `{app_metrics['jvm']['peak_heap_mib']} MiB`, pico threads `{app_metrics['jvm']['peak_live_threads']}`, pausas GC (delta) `{app_metrics['jvm']['delta_gc_pauses']}` (`{app_metrics['jvm']['delta_gc_pause_seconds']}s`)",
            "",
            "### Decisões de Rate Limit (delta)",
            "",
        ]
    )
    if app_metrics["rate_limit"]["decisions_delta"]:
        for k, v in app_metrics["rate_limit"]["decisions_delta"].items():
            lines.append(f"- `{k}`: `{int(v)}`")
    else:
        lines.append("- Nenhuma decisão registrada neste intervalo.")

    lines.extend(
        [
            "",
            "## 4. PostgreSQL (`pg_stat_statements` Delta e `EXPLAIN ANALYZE`)",
            "",
            f"- **Cache Hit Ratio**: `{pg_delta['cache_hit_ratio_after']}%` | **Commits (delta)**: `{pg_delta['delta_xact_commit']}` | **Rollbacks (delta)**: `{pg_delta['delta_xact_rollback']}` | **Deadlocks (delta)**: `{pg_delta['delta_deadlocks']}`",
            "",
            "### Planos `EXPLAIN (ANALYZE, BUFFERS)` (transação READ ONLY + ROLLBACK)",
            "",
            "| Consulta | Planejamento (ms) | Execução (ms) | Linhas | Índices utilizados | Seq Scan? |",
            "| :--- | ---: | ---: | ---: | :--- | :---: |",
        ]
    )
    for ep in explain_plans:
        idxs = ", ".join(ep.get("indexes_used", [])) or "*(nenhum)*"
        lines.append(
            f"| `{ep['query']}` | `{ep.get('planning_time_ms', 'n/d')}` | `{ep.get('execution_time_ms', 'n/d')}` | `{ep.get('actual_rows', 'n/d')}` | `{idxs}` | `{'SIM' if ep.get('has_seq_scan') else 'NÃO'}` |"
        )

    lines.extend(
        [
            "",
            "## 5. Recursos de Containers (CPU, Memória e I/O)",
            "",
            "| Container | Amostras | Pico CPU % | Pico Mem % | Uso Memória | Net I/O | Block I/O |",
            "| :--- | ---: | ---: | ---: | :--- | :--- | :--- |",
        ]
    )
    if container_stats:
        for cname, cs in container_stats.items():
            lines.append(
                f"| `{cname}` | `{cs['samples']}` | `{cs['peak_cpu_pct']}%` | `{cs['peak_mem_pct']}%` | `{cs['last_mem_usage']}` | `{cs['last_net_io']}` | `{cs['last_block_io']}` |"
            )
    else:
        lines.append("| *(sem amostras coletadas)* | `0` | `n/d` | `n/d` | `n/d` | `n/d` | `n/d` |")

    lines.extend(
        [
            "",
            "## 6. Relação com Decision Gates Documentados (`backend-roadmap.md §11`)",
            "",
            "| Gate Documentado | Critério Canônico | Observado (com distinção metodológica) | Situação |",
            "| :--- | :--- | :--- | :--- |",
            f"| **Cache em Redis** | `Latência p99 > 200ms no banco` | HTTP p99 (k6) `{k6_data['latency_ms']['p99']}ms`; SQL `pg_stat_statements` máx média `{round(max_pg_mean,3)}ms` / máx pontual `{report['decision_gates_roadmap_s11']['redis_query_cache']['observed_max_pg_single_exec_ms']}ms`; EXPLAIN pontual máx `{round(max_explain_ms,3)}ms` | `{report['decision_gates_roadmap_s11']['redis_query_cache']['status']}` |",
            f"| **Mensageria Externa** | `Outbox no PG > 5.000 msgs/s` | `{outbox_rate} msgs/s`, pico pending `{app_metrics['outbox']['peak_pending']}` | `{report['decision_gates_roadmap_s11']['external_messaging_broker']['status']}` |",
            "",
            "> *Nota metodológica: `pg_stat_statements` reporta `mean_exec_time` e `max_exec_time` (não p99 SQL nativo); o p99 HTTP é medido ponta a ponta pelo k6 e os planos `EXPLAIN (ANALYZE, BUFFERS)` refletem execuções individuais em transação `READ ONLY`. Nenhum novo SLA de produção foi definido neste relatório.*",
        ]
    )

    Path(args.md_out).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
