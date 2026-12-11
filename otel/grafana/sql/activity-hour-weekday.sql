-- otel/grafana/sql/activity-hour-weekday.sql: model turns by UTC weekday (rows) and hour (columns), a heatmap table.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_format(event_ts, '%a') AS weekday,
  count_if(hour(event_ts) = 0) AS "00",
  count_if(hour(event_ts) = 1) AS "01",
  count_if(hour(event_ts) = 2) AS "02",
  count_if(hour(event_ts) = 3) AS "03",
  count_if(hour(event_ts) = 4) AS "04",
  count_if(hour(event_ts) = 5) AS "05",
  count_if(hour(event_ts) = 6) AS "06",
  count_if(hour(event_ts) = 7) AS "07",
  count_if(hour(event_ts) = 8) AS "08",
  count_if(hour(event_ts) = 9) AS "09",
  count_if(hour(event_ts) = 10) AS "10",
  count_if(hour(event_ts) = 11) AS "11",
  count_if(hour(event_ts) = 12) AS "12",
  count_if(hour(event_ts) = 13) AS "13",
  count_if(hour(event_ts) = 14) AS "14",
  count_if(hour(event_ts) = 15) AS "15",
  count_if(hour(event_ts) = 16) AS "16",
  count_if(hour(event_ts) = 17) AS "17",
  count_if(hour(event_ts) = 18) AS "18",
  count_if(hour(event_ts) = 19) AS "19",
  count_if(hour(event_ts) = 20) AS "20",
  count_if(hour(event_ts) = 21) AS "21",
  count_if(hour(event_ts) = 22) AS "22",
  count_if(hour(event_ts) = 23) AS "23"
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.api_request'
GROUP BY date_format(event_ts, '%a'), day_of_week(event_ts)
ORDER BY day_of_week(event_ts)
