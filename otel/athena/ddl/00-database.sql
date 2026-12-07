-- otel/athena/ddl/00-database.sql: the Glue database for agent-session telemetry
-- (#2710, ADR-0019 decision 3). otel/aws/foundation.yaml also creates it
-- (GlueDatabase), so the conversion role's policy can name it. IF NOT EXISTS
-- makes this a no-op once the stack is deployed.
CREATE DATABASE IF NOT EXISTS otel_agent
