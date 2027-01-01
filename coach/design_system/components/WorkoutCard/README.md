The workout card holds one day's session from date to finisher.

- `article.hc-card`: `surface`, a `line` edge, `radius-card`, `space-4` padding, `space-5` between blocks. No shadow.
- Opens with the date block: `div.hc-kicker` (cycle · week · phase) over `h2.hc-date` (`title`).
- Then tags (TopBar order: location first), the session name in `h2` style with its purpose in `body`, the "Why this session" text, and one section per block (warm-up, main lift, secondary, accessory, finisher, mobility) built from SpecRow.
- The feedback card that follows is a second `hc-card` holding Chips, inputs and the accent Save button.
- The consumer provides all text; the card never truncates. Sections stay in plan order.
