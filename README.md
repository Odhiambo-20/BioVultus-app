# BioVultus frontend

Flutter frontend scaffold using feature-first Clean Architecture.

## Structure

- `lib/app`: application bootstrap, routing, theme, and dependency injection
- `lib/core`: shared infrastructure and reusable widgets
- `lib/features`: isolated business features
- `test`: unit and widget tests
- `integration_test`: end-to-end device tests

Keep business rules in `domain`, external integrations in `data`, and UI code in
`presentation`. Do not put API calls directly inside widgets.
