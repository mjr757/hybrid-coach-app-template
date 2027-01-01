Chips are the one-tap answers on the feedback card.

- `button.hc-chip` inside a `role="group"` with an `aria-label`. The consumer provides the options and toggles `aria-pressed`; one chip per group is pressed.
- Idle: `surface-sunk` with a `line-strong` edge. Pressed: an `accent-strong` fill with `on-accent` text, bold. The pressed state is a fill change, not color alone.
- Numbers use tabular figures. `radius-control`, at least 44 x 44px, `space-2` apart.
- Use chips for scales (RPE 1-10, energy 1-5) and short choices (Fasted, Snack or Meal, Home, Gym, Hotel). Use an input for free text.
