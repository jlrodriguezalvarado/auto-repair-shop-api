# Image retention after Mechanics deploy

- Plan date: 2026-12-23 (America/Caracas)
- Status: approved
- Repositories: auto-repair-shop-api
- Approved by: user ("ajustemoslo entonces, tanto el downtime como la limpieza de imagenes")
- Branch: `feature/image-retention-zero-downtime` from `develop`
- Merge target: `develop` after QA, only when authorized

## Context and outcome

Mechanics already rolls api/web. This adds pin retention and unused image cleanup after a healthy deploy.

## Scope

- `deploy/image-retention.sh`, hook in `deploy.sh`, previous pin + script upload.

## Acceptance criteria

- [ ] Retention runs only after a healthy deploy.
- [ ] No production prune/deploy in this task.
