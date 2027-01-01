The top bar is the band at the top of every page, holding the view tabs.

- Markup: `header.hc-bar` > optional `span.hc-bar__title` + `nav.hc-tabs` > `a.hc-tab`. The consumer provides the tab labels and hrefs and sets `aria-current="page"` on the active tab.
- The active tab gets a 3px `accent` underline (`rule-active`). Labels are `h3` in `ink`.
- Two to four tabs. The bar spans the full page width in both themes, on `surface` with a `line` bottom edge.
- Don't put buttons, icons or a logo in the bar.
