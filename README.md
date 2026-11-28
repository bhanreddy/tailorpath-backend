# TailorPath Backend

Modular monolith API and durable background job runner built with **Node.js**, **Express 5**, **TypeScript (strict)**, **Zod**, **OpenAPI 3.1**, and **Supabase PostgreSQL**.

## Commands

```bash
pnpm install
pnpm db:build-schema    # Generates schema.sql from supabase/migrations/
pnpm typecheck          # Strict TypeScript check
pnpm lint               # ESLint across src/ and tests/
pnpm test               # Vitest + Supertest + PGlite PostgreSQL tests
pnpm dev                # Start Express API locally on :4000
pnpm worker:dev         # Start background job processor
pnpm openapi:export     # Export openapi.json for frontend typegen
```

## Documentation

See `backend/docs/` for architecture, database design, API contracts, security, state machines, deployment, testing strategy, and implementation roadmap.
