-- otel/grafana/sql/kpi-totals.sql: headline KPIs for the selected range.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
WITH m AS (
  SELECT metric_name, attr_type, point_value, session_id, run_id
  FROM otel_agent.metrics
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND aggregation_temporality = 'delta'
),
e AS (
  SELECT event_name, success, duration_ms, tool_name
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name IN ('claude_code.api_request', 'claude_code.tool_result')
)
SELECT
  (SELECT round(sum(point_value), 2) FROM m WHERE metric_name = 'claude_code.cost.usage') AS cost,
  (SELECT count(DISTINCT session_id) FROM m WHERE metric_name = 'claude_code.cost.usage') AS sessions,
  (SELECT count(*) FROM e WHERE event_name = 'claude_code.api_request') AS model_turns,
  (SELECT count(*) FROM e WHERE event_name = 'claude_code.tool_result') AS tool_calls,
  (SELECT coalesce(sum(point_value) FILTER (WHERE attr_type = 'cacheRead'), 0)
          / nullif(sum(point_value) FILTER (WHERE attr_type IN ('cacheRead', 'cacheCreation', 'input')), 0)
   FROM m WHERE metric_name = 'claude_code.token.usage') AS cache_hit_ratio,
  (SELECT approx_percentile(duration_ms, 0.95) / 1000.0 FROM e WHERE event_name = 'claude_code.api_request') AS p95_turn_seconds,
  -- known outcomes only: a NULL success is unknown, so it is neither a success nor a failure
  (SELECT CASE WHEN count_if(success IS NOT NULL) >= 20 THEN avg(CASE WHEN success THEN 1.0 WHEN NOT success THEN 0.0 END) END
   FROM e WHERE event_name = 'claude_code.tool_result') AS tool_success_ratio,
  (SELECT sum(point_value) FROM m WHERE metric_name = 'claude_code.lines_of_code.count' AND attr_type = 'added') AS lines_added,
  (SELECT sum(point_value) FROM m WHERE metric_name = 'claude_code.lines_of_code.count' AND attr_type = 'removed') AS lines_removed,
  (SELECT sum(point_value) FROM m WHERE metric_name = 'claude_code.commit.count') AS commits,
  (SELECT sum(point_value) FROM m WHERE metric_name = 'claude_code.pull_request.count') AS pull_requests
