> The template's plain starter theme. Replace it from the athlete's design answers (interview Topic 9) before building pages: change `tokens.json`, this README and the matching CSS variables in the pages (`workout_cards/cards_page.html`, `injuries/tracker_page.html`, `integrations/system_map/`, `worker/src/app_page.html`, `worker/src/mail.ts`, `worker/src/pages.ts`, `worker/src/scoreboard.ts`, `worker/src/dash.ts`) and the app icon (`worker/scripts/build-icons.mjs`).

This is a deliberately neutral look: light and dark themes, one font, one accent color, rounded cards. It is there so everything is readable on day one, not to be kept. It is built to be read on a phone between sets.

## Content fundamentals

- **Voice: a calm coach.** Short declarative sentences. Numbers first. No hype words, no emoji.
- **Sentence case everywhere,** including buttons, tabs and section heads.
- **Write prescriptions as spec lines.** `5 x 5 @ 185 lb · 80% · RPE 7 · rest 2:30`. Separate fields with a middle dot. Always show the % of 1RM on main lifts. Per-side work reads `3 x 8/8`.
- **Name things the athlete's way,** and use the same name on every screen.

## Color

- Build every screen from `surface`, `page`, the ink tokens and one `accent`. Everything else is a signal.
- Small accent text uses `accent-strong`, never `accent`.
- `caution` marks drafts and previews. `go` marks saved and logged states. `danger` marks warning signs and errors. Each one always has a word beside it.
- Charts use `accent` first and `contrast` second.
- Never use `line` as the only edge of a control; controls use `line-strong`.
- Focus: a 2px solid `focus` ring, 2px offset, on every interactive element, in both themes.

## Type

- One family, Inter (SIL Open Font License). The Hub serves its own copy from `worker/src/fonts/`; the two coaching pages load it from Google Fonts. Emails fall back to system fonts.
- Set every load, rep scheme, time and percentage with `font-variant-numeric: tabular-nums` so columns line up.
- Keep running text under 65 characters a line.

## Layout and shape

- Phone first: one column, max width 560px, `space-4` side gutter and card padding, `space-4` between cards.
- Cards use `radius-card`, controls use `radius-control`, tags use `radius-pill`. No shadows: a `rule-hair` `line` edge separates objects.
- Rows are spec rows: exercise name in `body-strong`, prescription under it in `data` `ink-muted`, a `line` divider above each row.
- Tap targets are at least 44px tall.

## Iconography

- Use type instead of icons: `‹ Prev`, `Next ›`, `›` for drill-ins, `✓` for saved.
- Never use another company's logo, wordmark, name or tagline. The identity is the athlete's own.

## Surfaces built with this system

- **Workout cards page** (phone): top bar with Today / Week / Cycle tabs, day navigation, the workout card, the feedback card.
- **Injury tracker** (phone): top bar with Today / Check-in / Library / Log tabs, protocol cards with a phase stepper, drill rows with a video, return gates, a warning-signs block, a morning check-in and a pain chart (`danger` = worst, `ink` = at rest).
- **Plan email**: white body, the week range as the title, sessions as spec rows.
- **Hub dashboards**: `page` ground, `surface` panels, `accent` and `contrast` as the first two series colors, `ink-muted` axes.
